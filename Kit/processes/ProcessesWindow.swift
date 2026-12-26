//
//  ProcessesWindow.swift
//  Kit
//
//  The full process list: every process on the Mac in one table that can be searched,
//  sorted by any column, and used to quit a process.
//
//  This folder stands on its own (see Package.swift at the repo root), so nothing here
//  uses the rest of Kit.
//

import AppKit
import UniformTypeIdentifiers

/// Where the chosen filter is remembered between windows. The app uses its settings; a
/// test hands in a store of its own, so it never writes to anyone's settings.
public protocol ProcessFilterStore: AnyObject {
    var savedProcessFilter: String? { get set }
}

extension UserDefaults: ProcessFilterStore {
    public var savedProcessFilter: String? {
        get { self.string(forKey: "Processes_scope") }
        set { self.set(newValue, forKey: "Processes_scope") }
    }
}

/// The letter of a ⌘-shortcut: the key pressed with ⌘ and no other modifier, in lower case.
/// Read from the letter typed, not the key's place, so ⌘Q is Q on every keyboard layout (key
/// code 12 is A on a French one). Caps Lock is not a modifier here: with it on, ⌘Q still quits.
public func commandKey(_ event: NSEvent) -> String? {
    guard event.type == .keyDown,
          event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else { return nil }
    return event.charactersIgnoringModifiers?.lowercased()
}

/// ⌘Q and nothing else.
public func isQuitShortcut(_ event: NSEvent) -> Bool {
    return commandKey(event) == "q"
}

public final class ProcessesWindow: NSWindow, NSWindowDelegate {
    /// The saved size and place. The ".2" is the layout: a frame saved before the Disk column
    /// was sized for one column fewer, so it is left behind rather than squeezing this one
    /// (the first one, 780 points wide, was saved 2026-12-26). Bump it when columns change.
    private static let frameName = "com.langberg.Stats.Processes.WindowFrame.2"
    private static let size = NSSize(width: 870, height: 540)

    public var onClose: (() -> Void)?
    public let list: ProcessListViewController

    private let monitor: ProcessMonitor

    /// - Parameter store: where the chosen filter is remembered. nil remembers nothing.
    public init(monitor: ProcessMonitor = ProcessMonitor(), store: ProcessFilterStore? = UserDefaults.standard) {
        self.monitor = monitor
        self.list = ProcessListViewController(store: store)

        super.init(
            contentRect: NSRect(origin: .zero, size: ProcessesWindow.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        self.title = NSLocalizedString("Processes", comment: "")
        self.contentViewController = self.list
        self.setContentSize(ProcessesWindow.size)
        self.minSize = NSSize(width: 640, height: 320)
        self.isReleasedWhenClosed = false
        self.delegate = self
        // With no store the window remembers nothing, its frame included: a test or a
        // picture then always starts from the same window.
        if store == nil {
            self.center()
        } else {
            self.setFrameAutosaveName(ProcessesWindow.frameName)
            if !self.setFrameUsingName(ProcessesWindow.frameName) {
                self.center()
            }
        }

        self.monitor.onUpdate = { [weak self] entries in
            self?.list.show(entries)
        }
    }

    /// Shows the window and starts sampling. Sampling runs only while the window is open and
    /// not minimized: `top` costs real CPU, and nobody is looking at a closed list.
    public func open() {
        self.monitor.start()
        if self.isMiniaturized {
            self.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        self.makeKeyAndOrderFront(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        self.monitor.stop()
        self.list.clear()
        let onClose = self.onClose
        DispatchQueue.main.async {
            onClose?()
        }
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        self.monitor.stop()
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        self.monitor.start()
    }

    /// The app has no menu bar, so the shortcuts a menu would carry are handled here:
    /// Command-Q quits, Command-W closes, Command-M minimizes, Command-F goes to search.
    /// Matched by the letter typed, so they hold on every keyboard layout.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isQuitShortcut(event) {
            NSApp.terminate(nil)
            return true
        }
        switch commandKey(event) {
        case "w":
            self.performClose(nil)
            return true
        case "m":
            self.miniaturize(nil)
            return true
        case "f":
            self.list.focusSearch()
            return true
        default:
            break
        }
        return super.performKeyEquivalent(with: event)
    }
}

public final class ProcessListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    /// Replaced in tests. Returns what happened to the request.
    var quit: (ProcessIdentity, Bool) -> ProcessSignal.Outcome = ProcessSignal.quit

    /// The filter in force: all, mine, apps or system.
    public private(set) var scope: ProcessScope = .all
    /// The pids of the rows on show, in order.
    public var visiblePIDs: [Int] { self.rows.map { $0.pid } }

    private static let scopes: [(scope: ProcessScope, title: String, help: String)] = [
        (.all, "All", "Every process on this Mac"),
        (.mine, "Mine", "Processes you own"),
        (.apps, "Apps", "Apps that show in the Dock"),
        (.system, "System", "Processes that run under system and service accounts, such as root")
    ]

    private let store: ProcessFilterStore?
    private let currentUID = UInt32(getuid())

    private let searchField = NSSearchField()
    private let scopeControl = NSSegmentedControl()
    private let countLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let quitButton = NSButton()

    private var all: [ProcessEntry] = []
    private var rows: [ProcessEntry] = []
    private var loaded = false
    // The selection is a process, never a row number: rows move on every refresh.
    private var selected: ProcessIdentity?
    private var restoringSelection = false

    private var lastUpdate: TimeInterval?
    private var stallTimer: Timer?
    private let staleAfter: TimeInterval = 8

    private let icons = NSCache<NSString, NSImage>()
    private var fittedColumns = false

    private static let titles: [ProcessColumn: String] = [
        .name: "Process",
        .pid: "PID",
        .user: "User",
        .cpu: "CPU %",
        .memory: "Memory",
        .disk: "Disk",
        .threads: "Threads",
        .cpuTime: "CPU Time"
    ]
    private static let widths: [ProcessColumn: (min: CGFloat, width: CGFloat)] = [
        .name: (160, 236),
        .pid: (50, 62),
        .user: (70, 112),
        .cpu: (56, 62),
        .memory: (72, 84),
        .disk: (72, 84),
        .threads: (56, 62),
        .cpuTime: (72, 84)
    ]

    /// - Parameter store: where the chosen filter is remembered. nil remembers nothing.
    public init(store: ProcessFilterStore? = UserDefaults.standard) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        // A value this build does not know (an older or newer build wrote it) means All.
        if let saved = store?.savedProcessFilter, let scope = ProcessScope(rawValue: saved) {
            self.scope = scope
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - view

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 870, height: 540))

        self.searchField.translatesAutoresizingMaskIntoConstraints = false
        self.searchField.placeholderString = NSLocalizedString("Name, user or PID", comment: "")
        self.searchField.setAccessibilityLabel(NSLocalizedString("Search processes", comment: ""))
        self.searchField.sendsSearchStringImmediately = true
        self.searchField.sendsWholeSearchString = false
        self.searchField.target = self
        self.searchField.action = #selector(self.searchChanged)

        self.scopeControl.translatesAutoresizingMaskIntoConstraints = false
        self.scopeControl.segmentCount = ProcessListViewController.scopes.count
        self.scopeControl.trackingMode = .selectOne
        for (index, item) in ProcessListViewController.scopes.enumerated() {
            self.scopeControl.setLabel(NSLocalizedString(item.title, comment: ""), forSegment: index)
            self.scopeControl.setToolTip(NSLocalizedString(item.help, comment: ""), forSegment: index)
        }
        self.scopeControl.selectedSegment = ProcessListViewController.scopes.firstIndex(where: { $0.scope == self.scope }) ?? 0
        self.scopeControl.target = self
        self.scopeControl.action = #selector(self.scopeChanged)
        self.scopeControl.setAccessibilityLabel(NSLocalizedString("Show", comment: ""))

        self.countLabel.translatesAutoresizingMaskIntoConstraints = false
        self.countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        self.countLabel.textColor = .secondaryLabelColor
        self.countLabel.alignment = .right
        self.countLabel.lineBreakMode = .byTruncatingTail
        self.countLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for column in ProcessColumn.allCases {
            self.tableView.addTableColumn(self.makeColumn(column))
        }
        self.tableView.dataSource = self
        self.tableView.delegate = self
        self.tableView.rowHeight = 22
        self.tableView.style = .fullWidth
        self.tableView.usesAlternatingRowBackgroundColors = true
        self.tableView.allowsMultipleSelection = false
        self.tableView.allowsEmptySelection = true
        self.tableView.allowsColumnReordering = false
        self.tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        self.tableView.sortDescriptors = [NSSortDescriptor(key: ProcessColumn.cpu.rawValue, ascending: false)]
        self.tableView.setAccessibilityLabel(NSLocalizedString("Processes", comment: ""))

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        self.tableView.menu = menu

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = self.tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        self.quitButton.translatesAutoresizingMaskIntoConstraints = false
        self.quitButton.title = NSLocalizedString("Quit Process…", comment: "")
        self.quitButton.bezelStyle = .rounded
        self.quitButton.target = self
        self.quitButton.action = #selector(self.quitSelected)
        self.quitButton.isEnabled = false

        let line = NSBox()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.boxType = .separator

        [self.searchField, self.scopeControl, self.countLabel, scrollView, line, self.quitButton].forEach { root.addSubview($0) }

        NSLayoutConstraint.activate([
            self.searchField.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            self.searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            self.searchField.widthAnchor.constraint(equalToConstant: 220),

            self.scopeControl.centerYAnchor.constraint(equalTo: self.searchField.centerYAnchor),
            self.scopeControl.leadingAnchor.constraint(equalTo: self.searchField.trailingAnchor, constant: 12),

            self.countLabel.centerYAnchor.constraint(equalTo: self.searchField.centerYAnchor),
            self.countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: self.scopeControl.trailingAnchor, constant: 12),
            self.countLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: self.searchField.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: line.topAnchor),

            line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: self.quitButton.topAnchor, constant: -10),

            self.quitButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            self.quitButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        self.view = root
        self.updateStatus()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        // Once, when the table first has a width: the Process column takes up the slack, so
        // every column is in view without scrolling sideways.
        if !self.fittedColumns, self.tableView.enclosingScrollView?.contentSize.width ?? 0 > 0 {
            self.fittedColumns = true
            self.tableView.sizeToFit()
        }
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        self.view.window?.makeFirstResponder(self.tableView)

        // If samples stop arriving the list would sit there looking live. Say so instead.
        self.stallTimer?.invalidate()
        self.stallTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.updateStatus()
        }
    }

    public override func viewDidDisappear() {
        super.viewDidDisappear()
        self.stallTimer?.invalidate()
        self.stallTimer = nil
    }

    private func makeColumn(_ column: ProcessColumn) -> NSTableColumn {
        let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
        tableColumn.title = NSLocalizedString(ProcessListViewController.titles[column] ?? "", comment: "")
        if let size = ProcessListViewController.widths[column] {
            tableColumn.minWidth = size.min
            tableColumn.width = size.width
        }
        // First click on a figure shows the largest first. Names and pids start at the top.
        let startsAscending = column == .name || column == .user || column == .pid
        tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: startsAscending)
        tableColumn.headerCell.alignment = ProcessListViewController.isFigure(column) ? .right : .left
        return tableColumn
    }

    private static func isFigure(_ column: ProcessColumn) -> Bool {
        return column != .name && column != .user
    }

    // MARK: - data

    /// Shows a new sample. Rows are matched to the old selection by process, so the
    /// highlighted process stays highlighted wherever the sort moves it.
    public func show(_ entries: [ProcessEntry]) {
        _ = self.view    // loads it; loadViewIfNeeded() needs macOS 14
        self.all = entries
        self.loaded = true
        self.lastUpdate = ProcessInfo.processInfo.systemUptime
        self.rearrange()
    }

    public func clear() {
        _ = self.view    // loads it; loadViewIfNeeded() needs macOS 14
        self.all = []
        self.loaded = false
        self.lastUpdate = nil
        self.selected = nil
        self.rearrange()
    }

    public func setSearch(_ text: String) {
        _ = self.view    // loads it; loadViewIfNeeded() needs macOS 14
        self.searchField.stringValue = text
        self.rearrange()
    }

    /// Changes the filter, as a click on the control does, and remembers it.
    public func setScope(_ scope: ProcessScope) {
        _ = self.view
        self.scopeControl.selectedSegment = ProcessListViewController.scopes.firstIndex(where: { $0.scope == scope }) ?? 0
        self.apply(scope)
    }

    private func apply(_ scope: ProcessScope) {
        self.scope = scope
        self.store?.savedProcessFilter = scope.rawValue
        self.rearrange()
    }

    @objc private func scopeChanged() {
        let index = self.scopeControl.selectedSegment
        guard ProcessListViewController.scopes.indices.contains(index) else { return }
        self.apply(ProcessListViewController.scopes[index].scope)
    }

    public func select(pid: Int) {
        _ = self.view    // loads it; loadViewIfNeeded() needs macOS 14
        self.selected = self.rows.first(where: { $0.pid == pid })?.identity
        self.rearrange()
    }

    public func focusSearch() {
        self.view.window?.makeFirstResponder(self.searchField)
    }

    private var sorting: (column: ProcessColumn, ascending: Bool) {
        guard let descriptor = self.tableView.sortDescriptors.first,
              let column = descriptor.key.flatMap({ ProcessColumn(rawValue: $0) }) else {
            return (.cpu, false)
        }
        return (column, descriptor.ascending)
    }

    private func rearrange() {
        let sorting = self.sorting
        self.rows = ProcessTable.arrange(
            self.all,
            scope: self.scope,
            currentUID: self.currentUID,
            search: self.searchField.stringValue,
            by: sorting.column,
            ascending: sorting.ascending
        )

        self.restoringSelection = true
        self.tableView.reloadData()
        if let selected = self.selected, let row = self.rows.firstIndex(where: { $0.identity == selected }) {
            self.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            // Gone, or hidden by the search or the filter. A hidden process must not stay armed for Quit.
            self.tableView.deselectAll(nil)
            self.selected = nil
        }
        self.restoringSelection = false

        self.updateStatus()
    }

    private var selectedEntry: ProcessEntry? {
        guard let selected = self.selected else { return nil }
        return self.rows.first(where: { $0.identity == selected })
    }

    private func updateStatus() {
        self.quitButton.isEnabled = (self.selectedEntry?.pid ?? 0) > 1

        self.countLabel.textColor = .secondaryLabelColor
        guard self.loaded else {
            self.countLabel.stringValue = NSLocalizedString("Loading…", comment: "")
            return
        }
        if let lastUpdate = self.lastUpdate, ProcessInfo.processInfo.systemUptime - lastUpdate > self.staleAfter {
            self.countLabel.stringValue = NSLocalizedString("Not updating", comment: "")
            self.countLabel.textColor = .systemRed
            return
        }
        if self.rows.count == self.all.count {
            self.countLabel.stringValue = String(format: NSLocalizedString("%d processes", comment: ""), self.all.count)
        } else {
            self.countLabel.stringValue = String(format: NSLocalizedString("%d of %d processes", comment: ""), self.rows.count, self.all.count)
        }
    }

    @objc private func searchChanged() {
        self.rearrange()
    }

    // MARK: - table

    public func numberOfRows(in tableView: NSTableView) -> Int {
        return self.rows.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = ProcessColumn(rawValue: tableColumn.identifier.rawValue), self.rows.indices.contains(row) else {
            return nil
        }
        let entry = self.rows[row]
        let cell = (tableView.makeView(withIdentifier: tableColumn.identifier, owner: self) as? NSTableCellView) ?? self.makeCell(column)

        cell.toolTip = nil
        switch column {
        case .name:
            cell.textField?.stringValue = entry.name
            cell.imageView?.image = self.icon(for: entry)
            cell.toolTip = entry.path ?? entry.name
        case .pid:
            cell.textField?.stringValue = "\(entry.pid)"
        case .user:
            cell.textField?.stringValue = entry.user
        case .cpu:
            cell.textField?.stringValue = ProcessFormat.cpu(entry.cpu)
        case .memory:
            cell.textField?.stringValue = ProcessFormat.memory(entry.memory, exact: entry.memoryIsExact)
            if entry.memory != nil && !entry.memoryIsExact {
                cell.toolTip = NSLocalizedString("Rounded. macOS gives exact figures only for your own processes.", comment: "")
            }
        case .disk:
            cell.textField?.stringValue = ProcessFormat.rate(entry.diskRate)
            if let read = entry.diskReadRate, let write = entry.diskWriteRate {
                cell.toolTip = String(
                    format: NSLocalizedString("Read %@, written %@", comment: ""),
                    ProcessFormat.rate(read), ProcessFormat.rate(write)
                )
            } else if entry.memory != nil && !entry.memoryIsExact {
                cell.toolTip = NSLocalizedString("macOS gives disk figures only for your own processes.", comment: "")
            }
        case .threads:
            cell.textField?.stringValue = entry.threads.map { "\($0)" } ?? ProcessFormat.missing
        case .cpuTime:
            cell.textField?.stringValue = ProcessFormat.cpuTime(entry.cpuTime)
        }
        return cell
    }

    private func makeCell(_ column: ProcessColumn) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = NSUserInterfaceItemIdentifier(column.rawValue)

        let figure = ProcessListViewController.isFigure(column)
        let text = NSTextField(labelWithString: "")
        text.translatesAutoresizingMaskIntoConstraints = false
        text.font = figure ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 12)
        text.alignment = figure ? .right : .left
        text.lineBreakMode = .byTruncatingTail
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cell.addSubview(text)
        cell.textField = text

        var constraints = [
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: figure ? -6 : -2)
        ]
        if column == .name {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            image.imageScaling = .scaleProportionallyDown
            image.setAccessibilityElement(false)
            cell.addSubview(image)
            cell.imageView = image
            constraints += [
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16),
                image.heightAnchor.constraint(equalToConstant: 16),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6)
            ]
        } else {
            constraints.append(text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }

    /// A helper buried inside an app gets that app's icon. Icons are kept per app, not per
    /// process: a browser's forty helpers share one.
    private func icon(for entry: ProcessEntry) -> NSImage {
        let bundle = entry.path.flatMap { ProcessNaming.appBundlePath(forExecutable: $0) } ?? ""
        if let cached = self.icons.object(forKey: bundle as NSString) {
            return cached
        }
        let image = bundle.isEmpty ? NSWorkspace.shared.icon(for: .unixExecutable) : NSWorkspace.shared.icon(forFile: bundle)
        image.size = NSSize(width: 16, height: 16)
        self.icons.setObject(image, forKey: bundle as NSString)
        return image
    }

    public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        self.rearrange()
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !self.restoringSelection else { return }
        let row = self.tableView.selectedRow
        self.selected = self.rows.indices.contains(row) ? self.rows[row].identity : nil
        self.updateStatus()
    }

    // MARK: - actions

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // A right click acts on the row under the pointer, so select it first: the menu's
        // actions and the Quit button then mean the same process.
        let row = self.tableView.clickedRow
        guard self.rows.indices.contains(row) else { return }
        self.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        guard let entry = self.selectedEntry else { return }

        let quit = NSMenuItem(title: NSLocalizedString("Quit Process…", comment: ""), action: #selector(self.quitSelected), keyEquivalent: "")
        quit.target = self
        quit.isEnabled = entry.pid > 1
        menu.addItem(quit)

        let reveal = NSMenuItem(title: NSLocalizedString("Show in Finder", comment: ""), action: #selector(self.revealSelected), keyEquivalent: "")
        reveal.target = self
        reveal.isEnabled = entry.path != nil
        menu.addItem(reveal)
    }

    @objc private func revealSelected() {
        guard let path = self.selectedEntry?.path else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func quitSelected() {
        // The process is captured here, by identity. The list goes on refreshing behind the
        // question, and the answer must apply to the process that was asked about.
        guard let entry = self.selectedEntry, entry.pid > 1, let window = self.view.window else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: NSLocalizedString("Quit “%@”?", comment: ""), entry.name)
        alert.informativeText = String(
            format: NSLocalizedString("PID %d, owned by %@. Force Quit closes it at once, and anything unsaved in it is lost.", comment: ""),
            entry.pid, entry.user
        )
        alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Force Quit", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "")).keyEquivalent = "\u{1b}"

        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: self?.finishQuit(entry, force: false)
            case .alertSecondButtonReturn: self?.finishQuit(entry, force: true)
            default: break
            }
        }
    }

    private func finishQuit(_ entry: ProcessEntry, force: Bool) {
        let quoted = String(format: NSLocalizedString("“%@”", comment: ""), entry.name)

        switch self.quit(entry.identity, force) {
        case .sent:
            break
        case .gone, .changed:
            self.inform(String(format: NSLocalizedString("%@ had already quit.", comment: ""), quoted), "")
        case .notPermitted:
            self.inform(
                String(format: NSLocalizedString("%@ was not quit.", comment: ""), quoted),
                String(format: NSLocalizedString("It belongs to %@. Stats can only quit your own processes.", comment: ""), entry.user)
            )
        case .refused:
            self.inform(String(format: NSLocalizedString("%@ was not quit.", comment: ""), quoted), NSLocalizedString("macOS cannot run without it.", comment: ""))
        case .failed(let code):
            self.inform(
                String(format: NSLocalizedString("%@ did not quit.", comment: ""), quoted),
                code == 0 ? NSLocalizedString("It turned the request down. Force Quit closes it without asking.", comment: "") : String(cString: strerror(code))
            )
        }
    }

    private func inform(_ message: String, _ detail: String) {
        guard let window = self.view.window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.beginSheetModal(for: window, completionHandler: nil)
    }
}
