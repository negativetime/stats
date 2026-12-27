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
    /// nil until chosen: the list then groups.
    var savedProcessGrouping: Bool? { get set }
}

extension UserDefaults: ProcessFilterStore {
    public var savedProcessFilter: String? {
        get { self.string(forKey: "Processes_scope") }
        set { self.set(newValue, forKey: "Processes_scope") }
    }

    public var savedProcessGrouping: Bool? {
        get { self.object(forKey: "Processes_grouped") as? Bool }
        set { self.set(newValue, forKey: "Processes_grouped") }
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

/// Quits after asking, for a Quit button. A click on the popup's power button made the app
/// vanish with no word, which read as a crash (Josh, 2026-12-26: "seems to have crashed";
/// the log showed a button's terminate:, no crash). ⌘Q, typed on purpose, quits at once.
@discardableResult
public func quitStatsAfterAsking() -> Bool {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = NSLocalizedString("Quit Stats?", comment: "")
    alert.informativeText = NSLocalizedString("Its menu bar items go away until you open Stats again.", comment: "")
    alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
    alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "")).keyEquivalent = "\u{1b}"
    guard alert.runModal() == .alertFirstButtonReturn else { return false }
    NSApp.terminate(nil)
    return true
}

public final class ProcessesWindow: NSWindow, NSWindowDelegate {
    /// The saved size and place. The number is the layout: a frame saved for fewer columns is
    /// left behind rather than squeezing these (".3" was before the Last minute column, ".2"
    /// before Network, the first before Disk, 780 points wide). Bump it when columns change.
    private static let frameName = "com.langberg.Stats.Processes.WindowFrame.4"
    private static let size = NSSize(width: 1040, height: 540)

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

/// An outline row. NSOutlineView knows rows by object, so one node is kept per process and
/// per group for as long as it is shown: open groups and the selection survive a refresh.
final class ProcessOutlineNode: NSObject {
    enum Key: Hashable {
        case process(ProcessIdentity)
        case group(ProcessIdentity)
    }

    let key: Key
    var value: ProcessNode
    var children: [ProcessOutlineNode] = []

    init(key: Key, value: ProcessNode) {
        self.key = key
        self.value = value
    }
}

public final class ProcessListViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    /// Replaced in tests. Returns what happened to the request.
    var quit: (ProcessIdentity, Bool) -> ProcessSignal.Outcome = ProcessSignal.quit

    /// The filter in force: all, mine, apps or system.
    public private(set) var scope: ProcessScope = .all
    /// Whether helpers are grouped under their app.
    public private(set) var grouped: Bool = true
    /// The pids of the top-level rows on show, in order; a group gives its app's pid.
    public var visiblePIDs: [Int] { self.roots.map { $0.value.pid } }
    /// The CPU readings the Last minute column draws for a process, oldest first.
    public func historyValues(pid: Int) -> [Double?] {
        guard let entry = self.all.first(where: { $0.pid == pid }) else { return [] }
        return self.history.cpu(for: entry.identity)
    }

    /// How many processes the rows stand for, the ones inside groups included.
    public private(set) var shownProcessCount: Int = 0
    /// The groups on show, by their app's pid, with the pids grouped under each.
    public var visibleGroups: [Int: [Int]] {
        var groups: [Int: [Int]] = [:]
        for root in self.roots { if case .group(let group) = root.value { groups[group.pid] = group.members.map { $0.pid } } }
        return groups
    }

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
    private let groupButton = NSButton(checkboxWithTitle: NSLocalizedString("Group by app", comment: ""), target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "")
    private let outlineView = NSOutlineView()
    private let quitButton = NSButton()

    private var all: [ProcessEntry] = []
    private var roots: [ProcessOutlineNode] = []
    private var nodes: [ProcessOutlineNode.Key: ProcessOutlineNode] = [:]
    private var loaded = false
    // The selection is a process or a group, never a row number: rows move on every refresh.
    private var selected: ProcessOutlineNode.Key?
    // Groups the user opened, by their app. Kept while the app runs, so a refresh, a new sort
    // or a search and back leaves them open.
    private var expandedGroups = Set<ProcessIdentity>()
    private var rebuilding = false

    private var lastUpdate: TimeInterval?
    private var stallTimer: Timer?
    private let staleAfter: TimeInterval = 8

    private let icons = NSCache<NSString, NSImage>()
    private var fittedColumns = false

    /// CPU readings per process for the Last minute column: 30 samples, one every 2 s.
    private static let historyLength = 30
    private static let historyColumn = NSUserInterfaceItemIdentifier("history")
    private var history = ProcessHistory(capacity: ProcessListViewController.historyLength)

    private static let titles: [ProcessColumn: String] = [
        .name: "Process",
        .pid: "PID",
        .user: "User",
        .cpu: "CPU %",
        .memory: "Memory",
        .disk: "Disk",
        .network: "Network",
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
        .network: (72, 84),
        .threads: (56, 62),
        .cpuTime: (72, 84)
    ]

    /// - Parameter store: where the chosen filter and grouping are remembered. nil remembers nothing.
    public init(store: ProcessFilterStore? = UserDefaults.standard) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        // A value this build does not know (an older or newer build wrote it) means All.
        if let saved = store?.savedProcessFilter, let scope = ProcessScope(rawValue: saved) {
            self.scope = scope
        }
        self.grouped = store?.savedProcessGrouping ?? true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - view

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1040, height: 540))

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

        self.groupButton.translatesAutoresizingMaskIntoConstraints = false
        self.groupButton.state = self.grouped ? .on : .off
        self.groupButton.target = self
        self.groupButton.action = #selector(self.groupingChanged)
        self.groupButton.toolTip = NSLocalizedString("Show each app's helper processes inside the app, with its totals", comment: "")

        self.countLabel.translatesAutoresizingMaskIntoConstraints = false
        self.countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        self.countLabel.textColor = .secondaryLabelColor
        self.countLabel.alignment = .right
        self.countLabel.lineBreakMode = .byTruncatingTail
        self.countLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for column in ProcessColumn.allCases {
            let tableColumn = self.makeColumn(column)
            self.outlineView.addTableColumn(tableColumn)
            if column == .name {
                self.outlineView.outlineTableColumn = tableColumn
            }
            if column == .cpu {
                // Not sortable: it is a picture of the CPU column over time.
                let sparkline = NSTableColumn(identifier: ProcessListViewController.historyColumn)
                sparkline.title = NSLocalizedString("Last minute", comment: "")
                sparkline.headerToolTip = NSLocalizedString("CPU over the last minute, newest on the right", comment: "")
                sparkline.minWidth = 60
                sparkline.width = 76
                self.outlineView.addTableColumn(sparkline)
            }
        }
        self.outlineView.dataSource = self
        self.outlineView.delegate = self
        self.outlineView.rowHeight = 22
        self.outlineView.indentationPerLevel = 16
        self.outlineView.style = .fullWidth
        self.outlineView.usesAlternatingRowBackgroundColors = true
        self.outlineView.allowsMultipleSelection = false
        self.outlineView.allowsEmptySelection = true
        self.outlineView.allowsColumnReordering = false
        self.outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        self.outlineView.sortDescriptors = [NSSortDescriptor(key: ProcessColumn.cpu.rawValue, ascending: false)]
        self.outlineView.setAccessibilityLabel(NSLocalizedString("Processes", comment: ""))

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        self.outlineView.menu = menu

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = self.outlineView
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

        [self.searchField, self.scopeControl, self.groupButton, self.countLabel, scrollView, line, self.quitButton].forEach { root.addSubview($0) }

        NSLayoutConstraint.activate([
            self.searchField.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            self.searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            self.searchField.widthAnchor.constraint(equalToConstant: 220),

            self.scopeControl.centerYAnchor.constraint(equalTo: self.searchField.centerYAnchor),
            self.scopeControl.leadingAnchor.constraint(equalTo: self.searchField.trailingAnchor, constant: 12),

            self.groupButton.centerYAnchor.constraint(equalTo: self.searchField.centerYAnchor),
            self.groupButton.leadingAnchor.constraint(equalTo: self.scopeControl.trailingAnchor, constant: 14),

            self.countLabel.centerYAnchor.constraint(equalTo: self.searchField.centerYAnchor),
            self.countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: self.groupButton.trailingAnchor, constant: 12),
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
        if !self.fittedColumns, self.outlineView.enclosingScrollView?.contentSize.width ?? 0 > 0 {
            self.fittedColumns = true
            self.outlineView.sizeToFit()
        }
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        self.view.window?.makeFirstResponder(self.outlineView)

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
        self.history.record(entries)
        self.all = entries
        self.loaded = true
        self.lastUpdate = ProcessInfo.processInfo.systemUptime
        self.rearrange()
    }

    public func clear() {
        _ = self.view
        self.history = ProcessHistory(capacity: ProcessListViewController.historyLength)
        self.all = []
        self.loaded = false
        self.lastUpdate = nil
        self.selected = nil
        self.rearrange()
    }

    public func setSearch(_ text: String) {
        _ = self.view
        self.searchField.stringValue = text
        self.rearrange()
    }

    /// Changes the filter, as a click on the control does, and remembers it.
    public func setScope(_ scope: ProcessScope) {
        _ = self.view
        self.scopeControl.selectedSegment = ProcessListViewController.scopes.firstIndex(where: { $0.scope == scope }) ?? 0
        self.apply(scope)
    }

    /// Groups helpers under their app or not, as the checkbox does, and remembers it.
    public func setGrouped(_ grouped: Bool) {
        _ = self.view
        self.groupButton.state = grouped ? .on : .off
        self.applyGrouping(grouped)
    }

    /// Opens the group of the app with this pid, as a click on its triangle does.
    public func expandGroup(pid: Int) {
        _ = self.view
        guard let node = self.roots.first(where: { $0.value.pid == pid && !$0.children.isEmpty }) else { return }
        self.outlineView.expandItem(node)
    }

    private func apply(_ scope: ProcessScope) {
        self.scope = scope
        self.store?.savedProcessFilter = scope.rawValue
        self.rearrange()
    }

    private func applyGrouping(_ grouped: Bool) {
        self.grouped = grouped
        self.store?.savedProcessGrouping = grouped
        self.rearrange()
    }

    @objc private func scopeChanged() {
        let index = self.scopeControl.selectedSegment
        guard ProcessListViewController.scopes.indices.contains(index) else { return }
        self.apply(ProcessListViewController.scopes[index].scope)
    }

    @objc private func groupingChanged() {
        self.applyGrouping(self.groupButton.state == .on)
    }

    /// Selects the row of this pid: a plain process first, else the group its app heads.
    public func select(pid: Int) {
        _ = self.view
        if let node = self.nodes.values.first(where: { if case .process(let id) = $0.key { return id.pid == pid } else { return false } }), self.outlineView.row(forItem: node) >= 0 {
            self.selected = node.key
        } else {
            self.selected = self.roots.first(where: { $0.value.pid == pid })?.key
        }
        self.rearrange()
    }

    public func focusSearch() {
        self.view.window?.makeFirstResponder(self.searchField)
    }

    private var sorting: (column: ProcessColumn, ascending: Bool) {
        guard let descriptor = self.outlineView.sortDescriptors.first,
              let column = descriptor.key.flatMap({ ProcessColumn(rawValue: $0) }) else {
            return (.cpu, false)
        }
        return (column, descriptor.ascending)
    }

    private var searching: Bool {
        return !self.searchField.stringValue.allSatisfy { $0.isWhitespace }
    }

    private func rearrange() {
        let sorting = self.sorting
        let tree = ProcessTable.arrangeTree(
            self.all,
            grouped: self.grouped,
            scope: self.scope,
            currentUID: self.currentUID,
            search: self.searchField.stringValue,
            by: sorting.column,
            ascending: sorting.ascending
        )

        // Reuse the node of every row still shown, so the outline keeps it.
        var next: [ProcessOutlineNode.Key: ProcessOutlineNode] = [:]
        func node(_ key: ProcessOutlineNode.Key, _ value: ProcessNode) -> ProcessOutlineNode {
            let node = self.nodes[key] ?? ProcessOutlineNode(key: key, value: value)
            node.value = value
            node.children = []
            next[key] = node
            return node
        }
        self.roots = tree.map { item in
            switch item {
            case .process(let entry):
                return node(.process(entry.identity), item)
            case .group(let group):
                let parent = node(.group(group.identity), item)
                parent.children = group.members.map { node(.process($0.identity), .process($0)) }
                return parent
            }
        }
        self.nodes = next
        self.shownProcessCount = tree.reduce(0) { $0 + $1.pids.count }

        self.rebuilding = true
        self.outlineView.reloadData()
        // A search opens every group it found something in, without changing which groups
        // stay open once it is cleared.
        for root in self.roots where !root.children.isEmpty {
            if case .group(let id) = root.key, self.searching || self.expandedGroups.contains(id) {
                self.outlineView.expandItem(root)
            }
        }
        if let selected = self.selected, let node = self.nodes[selected], case let row = self.outlineView.row(forItem: node), row >= 0 {
            self.outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            // Gone, hidden by the search or the filter, or inside a closed group. A process
            // that cannot be seen must not stay armed for Quit.
            self.outlineView.deselectAll(nil)
            self.selected = nil
        }
        self.rebuilding = false

        self.updateStatus()
    }

    private var selectedNode: ProcessOutlineNode? {
        guard let selected = self.selected, let node = self.nodes[selected], self.outlineView.row(forItem: node) >= 0 else { return nil }
        return node
    }

    private func updateStatus() {
        self.quitButton.isEnabled = (self.selectedNode?.value.pid ?? 0) > 1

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
        if self.shownProcessCount == self.all.count {
            self.countLabel.stringValue = String(format: NSLocalizedString("%d processes", comment: ""), self.all.count)
        } else {
            self.countLabel.stringValue = String(format: NSLocalizedString("%d of %d processes", comment: ""), self.shownProcessCount, self.all.count)
        }
    }

    @objc private func searchChanged() {
        self.rearrange()
    }

    // MARK: - outline

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? ProcessOutlineNode else { return self.roots.count }
        return node.children.count
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? ProcessOutlineNode else { return self.roots[index] }
        return node.children[index]
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        return !((item as? ProcessOutlineNode)?.children.isEmpty ?? true)
    }

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if tableColumn?.identifier == ProcessListViewController.historyColumn, let node = item as? ProcessOutlineNode {
            let cell = (outlineView.makeView(withIdentifier: ProcessListViewController.historyColumn, owner: self) as? SparklineCellView)
                ?? SparklineCellView(identifier: ProcessListViewController.historyColumn)
            let values: [Double?]
            switch node.value {
            case .process(let entry): values = self.history.cpu(for: entry.identity)
            case .group(let group): values = self.history.cpu(forGroup: group.members)
            }
            cell.show(values, capacity: ProcessListViewController.historyLength)
            return cell
        }
        guard let tableColumn, let column = ProcessColumn(rawValue: tableColumn.identifier.rawValue), let node = item as? ProcessOutlineNode else {
            return nil
        }
        let cell = (outlineView.makeView(withIdentifier: tableColumn.identifier, owner: self) as? NSTableCellView) ?? self.makeCell(column)
        let row = node.value.row
        var exact = true
        var entry: ProcessEntry?
        var group: ProcessGroup?
        switch node.value {
        case .process(let value):
            entry = value
            exact = value.memoryIsExact
        case .group(let value):
            group = value
            exact = value.memoryIsExact
        }

        cell.toolTip = nil
        switch column {
        case .name:
            if let group {
                cell.textField?.stringValue = "\(group.name) (\(group.members.count))"
                cell.imageView?.image = self.icon(forPath: group.head.path)
                cell.toolTip = String(format: NSLocalizedString("%@ and the processes that belong to it: figures are their totals", comment: ""), group.name)
            } else if let entry {
                cell.textField?.stringValue = entry.name
                cell.imageView?.image = self.icon(forPath: entry.path)
                cell.toolTip = entry.path ?? entry.name
            }
        case .pid:
            cell.textField?.stringValue = "\(row.pid)"
        case .user:
            cell.textField?.stringValue = row.user
        case .cpu:
            cell.textField?.stringValue = ProcessFormat.cpu(row.cpu)
        case .memory:
            cell.textField?.stringValue = ProcessFormat.memory(row.memory, exact: exact)
            if row.memory != nil && !exact {
                cell.toolTip = NSLocalizedString("Rounded. macOS gives exact figures only for your own processes.", comment: "")
            }
        case .disk:
            cell.textField?.stringValue = ProcessFormat.rate(row.diskRate)
            if let entry, let read = entry.diskReadRate, let write = entry.diskWriteRate {
                cell.toolTip = String(
                    format: NSLocalizedString("Read %@, written %@", comment: ""),
                    ProcessFormat.rate(read), ProcessFormat.rate(write)
                )
            } else if row.memory != nil && !exact {
                cell.toolTip = NSLocalizedString("macOS gives disk figures only for your own processes.", comment: "")
            }
        case .network:
            cell.textField?.stringValue = ProcessFormat.rate(row.networkRate)
            if let entry, let received = entry.networkInRate, let sent = entry.networkOutRate {
                cell.toolTip = String(
                    format: NSLocalizedString("Received %@, sent %@", comment: ""),
                    ProcessFormat.rate(received), ProcessFormat.rate(sent)
                )
            }
        case .threads:
            cell.textField?.stringValue = row.threads.map { "\($0)" } ?? ProcessFormat.missing
        case .cpuTime:
            cell.textField?.stringValue = ProcessFormat.cpuTime(row.cpuTime)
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
    private func icon(forPath path: String?) -> NSImage {
        let bundle = path.flatMap { ProcessNaming.appBundlePath(forExecutable: $0) } ?? ""
        if let cached = self.icons.object(forKey: bundle as NSString) {
            return cached
        }
        let image = bundle.isEmpty ? NSWorkspace.shared.icon(for: .unixExecutable) : NSWorkspace.shared.icon(forFile: bundle)
        image.size = NSSize(width: 16, height: 16)
        self.icons.setObject(image, forKey: bundle as NSString)
        return image
    }

    public func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        self.rearrange()
    }

    public func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !self.rebuilding else { return }
        self.selected = (self.outlineView.item(atRow: self.outlineView.selectedRow) as? ProcessOutlineNode)?.key
        self.updateStatus()
    }

    public func outlineViewItemDidExpand(_ notification: Notification) {
        guard !self.rebuilding, let node = notification.userInfo?["NSObject"] as? ProcessOutlineNode, case .group(let id) = node.key else { return }
        self.expandedGroups.insert(id)
    }

    public func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !self.rebuilding, let node = notification.userInfo?["NSObject"] as? ProcessOutlineNode, case .group(let id) = node.key else { return }
        self.expandedGroups.remove(id)
        // The selection may have been inside: it is gone from view, so it is no longer armed.
        if let selected = self.selected, self.nodes[selected].map({ self.outlineView.row(forItem: $0) < 0 }) ?? true {
            self.selected = nil
        }
        self.updateStatus()
    }

    // MARK: - actions

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // A right click acts on the row under the pointer, so select it first: the menu's
        // actions and the Quit button then mean the same process.
        let row = self.outlineView.clickedRow
        guard row >= 0, let node = self.outlineView.item(atRow: row) as? ProcessOutlineNode else { return }
        self.outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        self.selected = node.key

        let quit = NSMenuItem(title: NSLocalizedString("Quit Process…", comment: ""), action: #selector(self.quitSelected), keyEquivalent: "")
        quit.target = self
        quit.isEnabled = node.value.pid > 1
        menu.addItem(quit)

        let reveal = NSMenuItem(title: NSLocalizedString("Show in Finder", comment: ""), action: #selector(self.revealSelected), keyEquivalent: "")
        reveal.target = self
        reveal.isEnabled = self.revealPath(node) != nil
        menu.addItem(reveal)
    }

    /// A group shows its app; a process shows its program.
    private func revealPath(_ node: ProcessOutlineNode) -> String? {
        switch node.value {
        case .process(let entry): return entry.path
        case .group(let group): return group.head.bundlePath ?? group.head.path
        }
    }

    @objc private func revealSelected() {
        guard let node = self.selectedNode, let path = self.revealPath(node) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func quitSelected() {
        // The process is captured here, by identity. The list goes on refreshing behind the
        // question, and the answer must apply to the process that was asked about. Quitting a
        // group quits its app; its helpers close with it.
        guard let node = self.selectedNode, node.value.pid > 1, let window = self.view.window else { return }
        let target: ProcessEntry
        var helpers = 0
        switch node.value {
        case .process(let entry):
            target = entry
        case .group(let group):
            target = group.head
            helpers = group.members.count - 1
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: NSLocalizedString("Quit “%@”?", comment: ""), target.name)
        if helpers > 0 {
            alert.informativeText = String(
                format: NSLocalizedString("PID %d, owned by %@. The %d processes grouped under it usually close with it. Force Quit closes it at once, and anything unsaved in it is lost.", comment: ""),
                target.pid, target.user, helpers
            )
        } else {
            alert.informativeText = String(
                format: NSLocalizedString("PID %d, owned by %@. Force Quit closes it at once, and anything unsaved in it is lost.", comment: ""),
                target.pid, target.user
            )
        }
        alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Force Quit", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "")).keyEquivalent = "\u{1b}"

        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: self?.finishQuit(target, force: false)
            case .alertSecondButtonReturn: self?.finishQuit(target, force: true)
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

/// A cell holding a sparkline. It follows the row's selection, so the line stays visible on
/// the blue of a selected row.
final class SparklineCellView: NSTableCellView {
    private let sparkline = SparklineView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        self.sparkline.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.sparkline)
        NSLayoutConstraint.activate([
            self.sparkline.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: 3),
            self.sparkline.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -3),
            self.sparkline.topAnchor.constraint(equalTo: self.topAnchor, constant: 4),
            self.sparkline.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -4)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { self.sparkline.emphasized = self.backgroundStyle == .emphasized }
    }

    func show(_ values: [Double?], capacity: Int) {
        self.sparkline.capacity = capacity
        self.sparkline.values = values
        let summary = Sparkline.summary(values)
        self.toolTip = NSLocalizedString("CPU: ", comment: "") + summary
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.image)
        self.setAccessibilityLabel(NSLocalizedString("CPU over the last minute", comment: ""))
        self.setAccessibilityValue(summary)
    }
}

final class SparklineView: NSView {
    var values: [Double?] = [] { didSet { self.needsDisplay = true } }
    var capacity = 30
    var emphasized = false { didSet { self.needsDisplay = true } }

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let width = self.bounds.width
        let height = self.bounds.height
        guard width > 2, height > 2 else { return }
        let color = self.emphasized ? NSColor.white : NSColor.controlAccentColor

        // The floor, so an idle process reads as a flat line rather than nothing.
        let floor = NSBezierPath()
        floor.move(to: NSPoint(x: 0, y: 0.5))
        floor.line(to: NSPoint(x: width, y: 0.5))
        (self.emphasized ? NSColor.white.withAlphaComponent(0.35) : NSColor.separatorColor).setStroke()
        floor.lineWidth = 1
        floor.stroke()

        for line in Sparkline.lines(self.values, capacity: self.capacity) {
            let points = line.map { NSPoint(x: CGFloat($0.x) * (width - 1) + 0.5, y: CGFloat($0.y) * (height - 1.5) + 0.75) }
            guard let first = points.first, let last = points.last else { continue }
            if points.count == 1 {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: first.x - 1, y: first.y - 1, width: 2, height: 2)).fill()
                continue
            }
            let area = NSBezierPath()
            area.move(to: NSPoint(x: first.x, y: 0))
            points.forEach { area.line(to: $0) }
            area.line(to: NSPoint(x: last.x, y: 0))
            area.close()
            color.withAlphaComponent(self.emphasized ? 0.3 : 0.18).setFill()
            area.fill()

            let stroke = NSBezierPath()
            stroke.move(to: first)
            points.dropFirst().forEach { stroke.line(to: $0) }
            stroke.lineWidth = 1.2
            stroke.lineJoinStyle = .round
            color.setStroke()
            stroke.stroke()
        }
    }
}
