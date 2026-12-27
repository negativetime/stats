//
//  ProcessList.swift
//  Kit
//
//  The process list's logic with no system calls in it: reading `top`, merging it with the
//  native sample, sorting, searching and formatting. Foundation only, so `swift test` at the
//  repo root runs its tests without the app.
//

import Foundation

// MARK: - top

/// One row of `top -l`, as printed.
public struct TopSample: Equatable {
    public let pid: Int
    public let ppid: Int
    public let user: String
    /// Percent of one core. nil in top's first frame, which has no interval to measure over.
    public let cpu: Double?
    /// Bytes of physical footprint. top rounds it to four digits.
    public let memory: UInt64?
    public let threads: Int?
    public let state: String
    /// Seconds of CPU time used so far.
    public let cpuTime: Double?
    /// The process name. top cuts it at 16 characters.
    public let command: String

    public init(pid: Int, ppid: Int, user: String, cpu: Double?, memory: UInt64?, threads: Int?, state: String, cpuTime: Double?, command: String) {
        self.pid = pid
        self.ppid = ppid
        self.user = user
        self.cpu = cpu
        self.memory = memory
        self.threads = threads
        self.state = state
        self.cpuTime = cpuTime
        self.command = command
    }
}

public struct TopFrame: Equatable {
    /// 0 for the first frame top printed.
    public let index: Int
    public let samples: [TopSample]
    /// Rows that could not be read. More than a few means top's format changed.
    public let unparsed: Int
    /// The header's "N total".
    public let expected: Int?

    public init(index: Int, samples: [TopSample], unparsed: Int = 0, expected: Int? = nil) {
        self.index = index
        self.samples = samples
        self.unparsed = unparsed
        self.expected = expected
    }
}

/// Reads the output of `top -l 0 -stats <TopFrameParser.stats>` one line at a time.
///
/// A frame is handed back as soon as its last row arrives: top's header says how many rows
/// follow. Waiting for the next frame's header instead would show every frame one interval late.
public struct TopFrameParser {
    /// The columns to ask top for. `command` is last because it is the only one with spaces in it.
    public static let stats = "pid,ppid,user,cpu,mem,threads,state,time,command"
    static let columns = ["PID", "PPID", "USER", "%CPU", "MEM", "#TH", "STATE", "TIME", "COMMAND"]

    private var index = 0
    private var expected: Int?
    private var inRows = false
    private var samples: [TopSample] = []
    private var unparsed = 0

    /// True when top's column line is not the one this parser asked for. Its rows are then
    /// counted as unparsed, never guessed at.
    public private(set) var formatMismatch = false

    public init() {}

    public mutating func consume(line: String) -> TopFrame? {
        if line.hasPrefix("Processes:") {
            // A frame still open here printed fewer rows than its header promised.
            let pending = self.inRows ? self.close() : nil
            self.expected = TopFrameParser.total(in: line)
            return pending
        }

        if !self.inRows {
            if line.hasPrefix("PID") {
                let columns = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                self.formatMismatch = columns != TopFrameParser.columns
                self.inRows = true
                self.samples = []
                self.unparsed = 0
            }
            return nil
        }

        if line.allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }) {
            return nil
        }

        if !self.formatMismatch, let sample = TopFrameParser.sample(from: line, firstFrame: self.index == 0) {
            self.samples.append(sample)
        } else {
            self.unparsed += 1
        }

        if let expected = self.expected, self.samples.count + self.unparsed >= expected {
            return self.close()
        }
        return nil
    }

    /// Call when top's output ends: hands back a frame that was still open.
    public mutating func finish() -> TopFrame? {
        return self.inRows ? self.close() : nil
    }

    private mutating func close() -> TopFrame {
        let frame = TopFrame(index: self.index, samples: self.samples, unparsed: self.unparsed, expected: self.expected)
        self.index += 1
        self.inRows = false
        self.expected = nil
        self.samples = []
        self.unparsed = 0
        return frame
    }

    static func total(in header: String) -> Int? {
        // "Processes: 1329 total, 4 running, ..."
        let parts = header.split(whereSeparator: { $0 == " " })
        guard parts.count >= 3, parts[2].hasPrefix("total") else { return nil }
        return Int(parts[1])
    }

    static func sample(from line: String, firstFrame: Bool) -> TopSample? {
        let parts = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 8, let pid = TopFrameParser.number(parts[0]) else { return nil }

        let command = parts.count > 8 ? parts[8].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return TopSample(
            pid: pid,
            ppid: TopFrameParser.number(parts[1]) ?? 0,
            user: String(parts[2]),
            cpu: firstFrame ? nil : Double(parts[3]),
            memory: TopFrameParser.bytes(parts[4]),
            threads: parts[5].split(separator: "/").first.flatMap { Int($0) },
            state: String(parts[6]),
            cpuTime: TopFrameParser.seconds(parts[7]),
            command: command
        )
    }

    /// "1234" and "1234*": top marks some pids with a trailing sign.
    static func number(_ text: Substring) -> Int? {
        let digits = text.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, text.dropFirst(digits.count).allSatisfy({ $0 == "*" || $0 == "+" || $0 == "-" }) else { return nil }
        return Int(digits)
    }

    /// "1366M+", "8960K", "12G", "0B": a trailing + or - only says which way it moved.
    static func bytes(_ text: Substring) -> UInt64? {
        var value = text
        if let last = value.last, last == "+" || last == "-" {
            value = value.dropLast()
        }
        guard let unit = value.last else { return nil }

        let shift: UInt64
        switch unit {
        case "B": shift = 0
        case "K": shift = 10
        case "M": shift = 20
        case "G": shift = 30
        case "T": shift = 40
        default: return UInt64(value)
        }
        guard let number = UInt64(value.dropLast()) else { return nil }
        return number << shift
    }

    /// "00:03.20" is minutes, seconds and hundredths. "29:31:41" is hours, minutes, seconds.
    static func seconds(_ text: Substring) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard parts.count == 2 || parts.count == 3, !parts.contains(nil) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }
}

/// Cuts a byte stream into lines. A chunk from a pipe can end in the middle of a line, or in
/// the middle of one character, so nothing is decoded until its newline has arrived.
public struct LineSplitter {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) -> [String] {
        self.buffer.append(data)

        var lines: [String] = []
        var start = self.buffer.startIndex
        while let newline = self.buffer[start...].firstIndex(of: 0x0A) {
            lines.append(String(decoding: self.buffer[start..<newline], as: UTF8.self))
            start = self.buffer.index(after: newline)
        }
        self.buffer.removeSubrange(self.buffer.startIndex..<start)
        return lines
    }
}

// MARK: - the list

/// A pid alone does not name a process: the system hands a freed pid to a new one. The pid
/// with its start time does.
public struct ProcessIdentity: Hashable {
    public let pid: Int
    /// Microseconds since 1970 at which the process started.
    public let startMicros: Int64

    public init(pid: Int, startMicros: Int64) {
        self.pid = pid
        self.startMicros = startMicros
    }
}

/// What the system says about a process right now, before any rate is worked out.
public struct NativeProcess: Equatable {
    public struct Usage: Equatable {
        public let footprint: UInt64
        /// CPU time used since the process started, in nanoseconds.
        public let cpuNanos: UInt64
        public let threads: Int?
        /// Bytes this process has had the disk read and write since it started. A write that
        /// stays in memory and never reaches the disk is not counted (measured 2026-12-25).
        public let diskRead: UInt64
        public let diskWritten: UInt64

        public init(footprint: UInt64, cpuNanos: UInt64, threads: Int?, diskRead: UInt64 = 0, diskWritten: UInt64 = 0) {
            self.footprint = footprint
            self.cpuNanos = cpuNanos
            self.threads = threads
            self.diskRead = diskRead
            self.diskWritten = diskWritten
        }
    }

    public let identity: ProcessIdentity
    public let ppid: Int
    /// The account that owns the process.
    public let uid: UInt32
    public let user: String
    /// The kernel's short name for the process, 16 characters at most.
    public let comm: String
    public let name: String
    public let path: String?
    /// True for an app that shows in the Dock. Read fresh on every sample: an app can
    /// take its Dock icon away while it runs.
    public let isApp: Bool
    /// nil when macOS will not let this user read the process: it belongs to someone else.
    public let usage: Usage?
    /// The process macOS holds responsible for this one. nil for another user's process,
    /// which macOS will not say.
    public let responsiblePID: Int?
    /// The app's bundle when this process is a running app (in the Dock or the menu bar).
    public let bundlePath: String?

    public init(identity: ProcessIdentity, ppid: Int, uid: UInt32, user: String, comm: String, name: String, path: String?, isApp: Bool, usage: Usage?, responsiblePID: Int? = nil, bundlePath: String? = nil) {
        self.identity = identity
        self.ppid = ppid
        self.uid = uid
        self.user = user
        self.comm = comm
        self.name = name
        self.path = path
        self.isApp = isApp
        self.usage = usage
        self.responsiblePID = responsiblePID
        self.bundlePath = bundlePath
    }
}

// MARK: - nettop

/// One process in nettop's output: bytes received and sent over its sockets so far. Measured
/// 2026-12-26: the counts are exact (a known 10 MB/s over loopback read 10 MB/s each side), and
/// a process's total does not drop when one of its connections closes.
public struct NettopRow: Equatable {
    public let name: String
    public let bytesIn: UInt64
    public let bytesOut: UInt64

    public init(name: String, bytesIn: UInt64, bytesOut: UInt64) {
        self.name = name
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
    }
}

/// Reads `nettop -P -L 1 -n -k <hiddenColumns>`, which leaves bytes_in and bytes_out.
public enum NettopParser {
    /// The columns to leave out (the list upstream's Network module uses).
    public static let hiddenColumns = "time,interface,state,rx_dupe,rx_ooo,re-tx,rtt_avg,rcvsize,tx_win,tc_class,tc_mgt,cc_algo,P,C,R,W,arch"
    static let header = ",bytes_in,bytes_out,"

    /// Rows by pid, or nil when the output is not in the columns asked for: they are never
    /// read by position from a header this parser did not expect.
    public static func parse(_ output: String) -> [Int: NettopRow]? {
        var lines = output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == NettopParser.header else { return nil }
        lines.removeFirst()

        var rows: [Int: NettopRow] = [:]
        for line in lines {
            // "name.pid,in,out," with a trailing comma. Read from the right: a name may hold
            // commas and dots, the numbers never do.
            var text = Substring(line)
            if text.hasSuffix(",") { text = text.dropLast() }
            let fields = text.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3,
                  let bytesOut = UInt64(fields[fields.count - 1]),
                  let bytesIn = UInt64(fields[fields.count - 2]) else { continue }
            let label = fields[0..<(fields.count - 2)].joined(separator: ",")
            guard let dot = label.lastIndex(of: "."), let pid = Int(label[label.index(after: dot)...]), pid >= 0 else { continue }
            rows[pid] = NettopRow(name: String(label[..<dot]), bytesIn: bytesIn, bytesOut: bytesOut)
        }
        return rows
    }
}

/// One row of the process list.
public struct ProcessEntry: Equatable {
    public let identity: ProcessIdentity
    public let ppid: Int
    public let uid: UInt32
    public let user: String
    public let name: String
    public let path: String?
    /// True for an app that shows in the Dock.
    public let isApp: Bool
    /// Percent of one core. nil until two samples exist, or when nothing can read the process.
    public let cpu: Double?
    public let memory: UInt64?
    /// False when the figure came from top, which rounds to four digits.
    public let memoryIsExact: Bool
    public let threads: Int?
    public let cpuTime: Double?
    /// Bytes a second since the last sample. nil until two samples exist, and for another
    /// user's process: macOS gives disk figures for your own processes only, and top has none.
    public let diskReadRate: Double?
    public let diskWriteRate: Double?

    /// Bytes a second received and sent since the last sample, from nettop. Every user's
    /// processes have them; nil until two samples exist, or when nettop gave nothing.
    public let networkInRate: Double?
    public let networkOutRate: Double?

    /// Received and sent together: what the Network column shows. nil unless both are known.
    public var networkRate: Double? {
        guard let received = self.networkInRate, let sent = self.networkOutRate else { return nil }
        return received + sent
    }

    /// The process macOS holds responsible for this one (nil for another user's).
    public let responsiblePID: Int?
    /// The app's bundle when this process is a running app.
    public let bundlePath: String?

    /// Read and written together: what the Disk column shows. nil unless both are known.
    public var diskRate: Double? {
        guard let read = self.diskReadRate, let write = self.diskWriteRate else { return nil }
        return read + write
    }

    public var pid: Int { self.identity.pid }

    public init(identity: ProcessIdentity, ppid: Int, uid: UInt32, user: String, name: String, path: String?, isApp: Bool, cpu: Double?, memory: UInt64?, memoryIsExact: Bool, threads: Int?, cpuTime: Double?, diskReadRate: Double? = nil, diskWriteRate: Double? = nil, responsiblePID: Int? = nil, bundlePath: String? = nil, networkInRate: Double? = nil, networkOutRate: Double? = nil) {
        self.identity = identity
        self.ppid = ppid
        self.uid = uid
        self.user = user
        self.name = name
        self.path = path
        self.isApp = isApp
        self.cpu = cpu
        self.memory = memory
        self.memoryIsExact = memoryIsExact
        self.threads = threads
        self.cpuTime = cpuTime
        self.diskReadRate = diskReadRate
        self.diskWriteRate = diskWriteRate
        self.responsiblePID = responsiblePID
        self.bundlePath = bundlePath
        self.networkInRate = networkInRate
        self.networkOutRate = networkOutRate
    }
}

/// What a row shows, whether it is one process or an app with its helpers.
public protocol ProcessRow {
    var pid: Int { get }
    var name: String { get }
    var user: String { get }
    var cpu: Double? { get }
    var memory: UInt64? { get }
    var diskRate: Double? { get }
    var networkRate: Double? { get }
    var threads: Int? { get }
    var cpuTime: Double? { get }
}

extension ProcessEntry: ProcessRow {}

/// An app and the processes that belong to it, its own included. Its figures are the totals
/// of its members: of what is known, and nil only when nothing is.
public struct ProcessGroup: ProcessRow {
    public let head: ProcessEntry
    public let members: [ProcessEntry]
    public let cpu: Double?
    public let memory: UInt64?
    public let memoryIsExact: Bool
    public let diskRate: Double?
    public let networkRate: Double?
    public let threads: Int?
    public let cpuTime: Double?

    public var identity: ProcessIdentity { self.head.identity }
    public var pid: Int { self.head.pid }
    public var name: String { self.head.name }
    public var user: String { self.head.user }

    public init(head: ProcessEntry, members: [ProcessEntry]) {
        self.head = head
        self.members = members
        self.cpu = ProcessGroup.total(members.map { $0.cpu })
        self.memory = ProcessGroup.total(members.map { $0.memory })
        self.memoryIsExact = members.allSatisfy { $0.memory == nil || $0.memoryIsExact }
        self.diskRate = ProcessGroup.total(members.map { $0.diskRate })
        self.networkRate = ProcessGroup.total(members.map { $0.networkRate })
        self.threads = ProcessGroup.total(members.map { $0.threads })
        self.cpuTime = ProcessGroup.total(members.map { $0.cpuTime })
    }

    private static func total<T: AdditiveArithmetic>(_ values: [T?]) -> T? {
        let known = values.compactMap { $0 }
        return known.isEmpty ? nil : known.reduce(.zero, +)
    }
}

/// A row of the grouped list.
public enum ProcessNode {
    case process(ProcessEntry)
    case group(ProcessGroup)

    public var row: ProcessRow {
        switch self {
        case .process(let entry): return entry
        case .group(let group): return group
        }
    }

    public var pid: Int { self.row.pid }

    /// The processes the row stands for.
    public var pids: [Int] {
        switch self {
        case .process(let entry): return [entry.pid]
        case .group(let group): return group.members.map { $0.pid }
        }
    }
}

/// Turns samples into rows. It keeps the previous CPU counter of every process so it can
/// work out a rate, and drops the counter of any process that is gone.
public struct ProcessMerger {
    /// The counters seen for a process last time. Each kind is kept only when it was read:
    /// another user's process has network counters (from nettop) but no CPU or disk ones.
    private struct Counters {
        var cpuNanos: UInt64?
        var diskRead: UInt64?
        var diskWritten: UInt64?
        var networkIn: UInt64?
        var networkOut: UInt64?
    }

    private var previous: [ProcessIdentity: Counters] = [:]
    private var previousTime: Double?

    public init() {}

    /// - Parameters:
    ///   - time: seconds on a clock that only moves forward.
    ///   - top: the latest frame from top, or nil when there is none fresh enough to use.
    ///   - network: nettop's rows by pid, read with this sample, or nil when nettop gave none.
    ///     nettop lists every process that has a socket, so one it leaves out had no traffic.
    public mutating func merge(_ processes: [NativeProcess], at time: Double, top: TopFrame?, network: [Int: NettopRow]? = nil) -> [ProcessEntry] {
        let interval = self.previousTime.map { time - $0 }
        var fromTop: [Int: TopSample] = [:]
        top?.samples.forEach { fromTop[$0.pid] = $0 }

        var counters: [ProcessIdentity: Counters] = [:]
        var entries: [ProcessEntry] = []
        entries.reserveCapacity(processes.count)

        for process in processes {
            var cpu: Double?
            var memory: UInt64?
            var exact = false
            var threads: Int?
            var cpuTime: Double?
            var diskRead: Double?
            var diskWrite: Double?
            var networkIn: Double?
            var networkOut: Double?
            let before = interval.flatMap { $0 > 0 ? self.previous[process.identity] : nil }
            var now = Counters()

            if let network {
                if let row = network[process.identity.pid] {
                    // A row under another program's name is another process on a reused pid.
                    if ProcessMerger.sameProcess(comm: process.comm, command: row.name) {
                        now.networkIn = row.bytesIn
                        now.networkOut = row.bytesOut
                        if let interval {
                            networkIn = ProcessMerger.rate(from: before?.networkIn, to: row.bytesIn, over: interval)
                            networkOut = ProcessMerger.rate(from: before?.networkOut, to: row.bytesOut, over: interval)
                        }
                    }
                } else {
                    networkIn = 0
                    networkOut = 0
                }
            }

            if let usage = process.usage {
                if let interval {
                    cpu = ProcessMerger.rate(from: before?.cpuNanos, to: usage.cpuNanos, over: interval).map { $0 / 1_000_000_000 * 100 }
                    diskRead = ProcessMerger.rate(from: before?.diskRead, to: usage.diskRead, over: interval)
                    diskWrite = ProcessMerger.rate(from: before?.diskWritten, to: usage.diskWritten, over: interval)
                }
                now.cpuNanos = usage.cpuNanos
                now.diskRead = usage.diskRead
                now.diskWritten = usage.diskWritten
                memory = usage.footprint
                exact = true
                threads = usage.threads
                cpuTime = Double(usage.cpuNanos) / 1_000_000_000
            } else if let sample = fromTop[process.identity.pid], ProcessMerger.sameProcess(comm: process.comm, command: sample.command) {
                cpu = sample.cpu
                memory = sample.memory
                threads = sample.threads
                cpuTime = sample.cpuTime
            }
            counters[process.identity] = now

            entries.append(ProcessEntry(
                identity: process.identity,
                ppid: process.ppid,
                uid: process.uid,
                user: process.user,
                name: process.name,
                path: process.path,
                isApp: process.isApp,
                cpu: cpu,
                memory: memory,
                memoryIsExact: exact,
                threads: threads,
                cpuTime: cpuTime,
                diskReadRate: diskRead,
                diskWriteRate: diskWrite,
                responsiblePID: process.responsiblePID,
                bundlePath: process.bundlePath,
                networkInRate: networkIn,
                networkOutRate: networkOut
            ))
        }

        self.previous = counters
        self.previousTime = time
        return entries
    }

    /// Units a second between two readings of a counter that only goes up. nil when it went
    /// down, which means the reading cannot be trusted.
    private static func rate(from before: UInt64?, to now: UInt64, over interval: Double) -> Double? {
        guard let before, interval > 0, now >= before else { return nil }
        return Double(now - before) / interval
    }

    /// top's frame is a few seconds old, so its pid may now belong to another process. Both
    /// names are cut at 16 characters, by different code, so one may be a prefix of the other.
    static func sameProcess(comm: String, command: String) -> Bool {
        return comm.hasPrefix(command) || command.hasPrefix(comm)
    }
}

/// Which processes the list shows.
public enum ProcessScope: String, CaseIterable {
    case all, mine, apps, system

    /// System means an account that is not a person's. macOS keeps the accounts below 500
    /// for itself (root is 0, WindowServer's is 88) and gives people 500 and up. `nobody` is
    /// one of its own too, with the highest uid there is. An installer can add a service
    /// account above 500: those are named with a leading underscore, as macOS names its own
    /// (measured 2026-12-25: Background Music's _BGMXPCHelper is uid 502).
    private static let firstOrdinaryUID: UInt32 = 500
    private static let nobody: UInt32 = 4_294_967_294

    public func includes(_ entry: ProcessEntry, currentUID: UInt32) -> Bool {
        switch self {
        case .all: return true
        case .mine: return entry.uid == currentUID
        case .apps: return entry.isApp
        case .system: return entry.uid < ProcessScope.firstOrdinaryUID || entry.uid == ProcessScope.nobody || entry.user.hasPrefix("_")
        }
    }
}

public enum ProcessColumn: String, CaseIterable {
    case name, pid, user, cpu, memory, disk, network, threads, cpuTime
}

public enum ProcessTable {
    /// The rows to show: those inside the filter that also match the search, in order. A row
    /// with no value in the sorted column goes last whichever way the sort runs. Equal rows
    /// keep pid order, so the list does not shuffle between refreshes.
    public static func arrange(_ entries: [ProcessEntry], scope: ProcessScope = .all, currentUID: UInt32 = 0, search: String, by column: ProcessColumn, ascending: Bool) -> [ProcessEntry] {
        let tokens = search.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let shown = entries.filter { scope.includes($0, currentUID: currentUID) && (tokens.isEmpty || ProcessTable.matches($0, tokens: tokens)) }
        return ProcessTable.sorted(shown, by: column, ascending: ascending)
    }

    /// The rows to show with each app's helpers grouped under it.
    ///
    /// A process belongs to a running app (in the Dock or the menu bar) when it lives inside
    /// that app's bundle, the innermost running app's first, and was started by the app or by
    /// whatever started the app (macOS records Chrome's helpers against Chrome's launcher), or
    /// has the app as its parent, or is another user's, which macOS will not say. Inside the bundle alone is not enough:
    /// Xcode's bundle holds the compilers every build on the Mac runs (measured 2026-12-26:
    /// 270 processes landed in Xcode's group, a terminal's swift-frontend among them).
    /// It also belongs when it is a service (an .xpc bundle) macOS started for the app:
    /// Safari's web pages run in WebKit's service, outside Safari's bundle. A program merely
    /// run from an app, such as a shell in VS Code's terminal, stays a row of its own: macOS
    /// calls VS Code responsible for it, but it is not part of VS Code. An app with nothing
    /// else belonging to it is a plain row.
    ///
    /// The filter judges a group by its app, and the group comes whole. A search keeps a group
    /// whole when it matches the app, else only its matching members, and drops it when none
    /// match. A group's figures are the totals of the members shown.
    public static func arrangeTree(_ entries: [ProcessEntry], grouped: Bool = true, scope: ProcessScope = .all, currentUID: UInt32 = 0, search: String, by column: ProcessColumn, ascending: Bool) -> [ProcessNode] {
        guard grouped else {
            return ProcessTable.arrange(entries, scope: scope, currentUID: currentUID, search: search, by: column, ascending: ascending).map { .process($0) }
        }
        let tokens = search.split(whereSeparator: { $0.isWhitespace }).map(String.init)

        // The heads: running apps. Two running from one bundle: the lower pid heads it.
        var headByBundle: [String: Int] = [:]
        var headByPID: [Int: Int] = [:]
        for (index, entry) in entries.enumerated() {
            guard let bundle = entry.bundlePath else { continue }
            if let other = headByBundle[bundle], entries[other].pid < entry.pid { continue }
            headByBundle[bundle] = index
        }
        // A running app nested in another running app's bundle is that app's helper: each of
        // Chrome's helpers is an app of its own (seen 2026-12-26: Chrome's group held 2 of its 7
        // processes). A Dock app nested in another, such as Simulator inside Xcode, keeps its own.
        let bundles = Set(headByBundle.keys)
        for (bundle, index) in Array(headByBundle) where !entries[index].isApp {
            if bundles.contains(where: { $0 != bundle && bundle.hasPrefix($0 + "/") }) {
                headByBundle[bundle] = nil
            }
        }
        for index in headByBundle.values {
            headByPID[entries[index].pid] = index
        }

        var members: [Int: [ProcessEntry]] = [:]
        var loose: [ProcessEntry] = []
        for (index, entry) in entries.enumerated() {
            if headByPID[entry.pid] == index {
                members[index, default: []].append(entry)
            } else if let head = ProcessTable.head(of: entry, in: entries, headByBundle: headByBundle, headByPID: headByPID) {
                members[head, default: []].append(entry)
            } else {
                loose.append(entry)
            }
        }

        var nodes: [ProcessNode] = []
        for entry in loose where scope.includes(entry, currentUID: currentUID) && (tokens.isEmpty || ProcessTable.matches(entry, tokens: tokens)) {
            nodes.append(.process(entry))
        }
        for (index, all) in members {
            let head = entries[index]
            guard scope.includes(head, currentUID: currentUID) else { continue }
            let shown = tokens.isEmpty || ProcessTable.matches(head, tokens: tokens) ? all : all.filter { ProcessTable.matches($0, tokens: tokens) }
            if shown.isEmpty { continue }
            if all.count == 1 {
                nodes.append(.process(head))
            } else {
                nodes.append(.group(ProcessGroup(head: head, members: ProcessTable.sorted(shown, by: column, ascending: ascending))))
            }
        }
        return ProcessTable.sorted(nodes, by: column, ascending: ascending) { $0.row }
    }

    /// The running app a process belongs to, if any.
    private static func head(of entry: ProcessEntry, in entries: [ProcessEntry], headByBundle: [String: Int], headByPID: [Int: Int]) -> Int? {
        guard let path = entry.path else { return nil }
        for bundle in ProcessNaming.appBundlePaths(forExecutable: path) {
            guard let index = headByBundle[bundle] else { continue }
            let head = entries[index]
            // Started by someone else: not the app's, unless the app is its parent.
            if let responsible = entry.responsiblePID, responsible != head.pid, responsible != head.responsiblePID, entry.ppid != head.pid {
                continue
            }
            return index
        }
        if path.contains(".xpc/"), let responsible = entry.responsiblePID, responsible != entry.pid {
            return headByPID[responsible]
        }
        return nil
    }

    private static func sorted<T>(_ items: [T], by column: ProcessColumn, ascending: Bool, row: (T) -> ProcessRow) -> [T] {
        return items.sorted { a, b in
            let ra = row(a), rb = row(b)
            switch ProcessTable.compare(ra, rb, by: column) {
            case .first: return true
            case .second: return false
            case .ordered(let result):
                if result == .orderedSame { return ra.pid < rb.pid }
                return ascending ? result == .orderedAscending : result == .orderedDescending
            }
        }
    }

    private static func sorted(_ entries: [ProcessEntry], by column: ProcessColumn, ascending: Bool) -> [ProcessEntry] {
        return ProcessTable.sorted(entries, by: column, ascending: ascending) { $0 }
    }

    public static func matches(_ entry: ProcessEntry, search: String) -> Bool {
        return ProcessTable.matches(entry, tokens: search.split(whereSeparator: { $0.isWhitespace }).map(String.init))
    }

    /// Every word must match. A word matches the name or the user anywhere, the pid from its
    /// start, and the path only when the word has a slash in it: otherwise "app" would match
    /// every process that lives in an .app.
    private static func matches(_ entry: ProcessEntry, tokens: [String]) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return tokens.allSatisfy { token in
            if entry.name.range(of: token, options: options) != nil { return true }
            if entry.user.range(of: token, options: options) != nil { return true }
            if token.allSatisfy({ $0.isASCII && $0.isNumber }), String(entry.pid).hasPrefix(token) { return true }
            if token.contains("/"), let path = entry.path, path.range(of: token, options: options) != nil { return true }
            return false
        }
    }

    private enum Order {
        case first, second
        case ordered(ComparisonResult)
    }

    private static func compare(_ a: ProcessRow, _ b: ProcessRow, by column: ProcessColumn) -> Order {
        switch column {
        case .name: return .ordered(a.name.localizedStandardCompare(b.name))
        case .user: return .ordered(a.user.localizedStandardCompare(b.user))
        case .pid: return .ordered(ProcessTable.order(a.pid, b.pid))
        case .cpu: return ProcessTable.orderOptional(a.cpu, b.cpu)
        case .memory: return ProcessTable.orderOptional(a.memory, b.memory)
        case .disk: return ProcessTable.orderOptional(a.diskRate, b.diskRate)
        case .network: return ProcessTable.orderOptional(a.networkRate, b.networkRate)
        case .threads: return ProcessTable.orderOptional(a.threads, b.threads)
        case .cpuTime: return ProcessTable.orderOptional(a.cpuTime, b.cpuTime)
        }
    }

    private static func orderOptional<T: Comparable>(_ a: T?, _ b: T?) -> Order {
        switch (a, b) {
        case (nil, nil): return .ordered(.orderedSame)
        case (nil, _): return .second
        case (_, nil): return .first
        case (let a?, let b?): return .ordered(ProcessTable.order(a, b))
        }
    }

    private static func order<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }
}

// MARK: - history

/// The last few CPU readings of every process, for the sparklines. Kept by identity, so a new
/// process on a reused pid starts empty, and dropped for a process that is gone, so the store
/// cannot grow with every short-lived process the Mac has run.
public struct ProcessHistory {
    public let capacity: Int
    private var readings: [ProcessIdentity: [Double?]] = [:]

    public init(capacity: Int = 30) {
        self.capacity = max(1, capacity)
    }

    /// How many processes have a history.
    public var count: Int { self.readings.count }

    /// Adds one sample. A process not in it is forgotten.
    public mutating func record(_ entries: [ProcessEntry]) {
        var next: [ProcessIdentity: [Double?]] = [:]
        next.reserveCapacity(entries.count)
        for entry in entries {
            var list = self.readings[entry.identity] ?? []
            list.append(entry.cpu)
            if list.count > self.capacity {
                list.removeFirst(list.count - self.capacity)
            }
            next[entry.identity] = list
        }
        self.readings = next
    }

    /// Oldest first. nil for a reading that was not known: a gap, not zero.
    public func cpu(for identity: ProcessIdentity) -> [Double?] {
        return self.readings[identity] ?? []
    }

    /// The members' readings added up, lined up at the newest: a member that started late adds
    /// only to the recent end. nil where no member's reading was known.
    public func cpu(forGroup members: [ProcessEntry]) -> [Double?] {
        let lists = members.map { self.cpu(for: $0.identity) }
        let length = lists.map { $0.count }.max() ?? 0
        return (0..<length).map { index in
            var total: Double?
            for list in lists {
                let position = index - (length - list.count)
                // Both bounds, so a slip in the alignment above reads nothing rather than past the
                // end: the first mutant run crashed the whole suite there instead of failing a test.
                if position >= 0, position < list.count, let value = list[position] {
                    total = (total ?? 0) + value
                }
            }
            return total
        }
    }
}

/// The geometry of a sparkline, kept apart from drawing so it can be tested.
public enum Sparkline {
    public struct Point: Equatable {
        public let x: Double
        public let y: Double
    }

    /// The top of the scale: one core (100%) or the highest reading, whichever is larger, so a
    /// quiet process draws near the floor and a busy one keeps its shape instead of clipping.
    public static func ceiling(_ values: [Double?]) -> Double {
        return max(100, values.compactMap { $0 }.max() ?? 0)
    }

    /// Lines to draw, x and y from 0 to 1: the newest reading at the right edge, a short history
    /// starting part way across, and a gap wherever a reading was not known.
    public static func lines(_ values: [Double?], capacity: Int) -> [[Point]] {
        guard capacity > 1, !values.isEmpty else { return [] }
        let top = Sparkline.ceiling(values)
        let offset = capacity - values.count
        var lines: [[Point]] = []
        var current: [Point] = []
        for (index, value) in values.enumerated() {
            guard let value else {
                if !current.isEmpty { lines.append(current) }
                current = []
                continue
            }
            let x = Double(index + offset) / Double(capacity - 1)
            current.append(Point(x: x, y: min(1, max(0, value / top))))
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    /// For the tooltip.
    public static func summary(_ values: [Double?]) -> String {
        let known = values.compactMap { $0 }
        guard let peak = known.max(), let now = values.last(where: { $0 != nil }) ?? nil else {
            return "no readings yet"
        }
        return String(format: "now %.1f%%, peak %.1f%% over the last minute", now, peak)
    }
}

public enum ProcessFormat {
    public static let missing = "–"

    public static func cpu(_ percent: Double?) -> String {
        guard let percent, percent.isFinite else { return ProcessFormat.missing }
        return String(format: "%.1f", max(percent, 0))
    }

    /// An exact figure gets decimals. A figure from top keeps top's own precision: four digits
    /// in the unit top printed, so "12G" reads "12 GB" and never "12.00 GB".
    public static func memory(_ bytes: UInt64?, exact: Bool) -> String {
        guard let bytes else { return ProcessFormat.missing }
        let kb = Double(bytes) / 1024
        let mb = kb / 1024
        let gb = mb / 1024

        if !exact {
            if bytes < 1024 { return "\(bytes) B" }
            if kb < 10_000 { return String(format: "%.0f KB", kb) }
            if mb < 10_000 { return String(format: "%.0f MB", mb) }
            return String(format: "%.0f GB", gb)
        }

        if bytes < 1024 { return "\(bytes) B" }
        if mb < 1 { return String(format: "%.0f KB", kb) }
        if gb < 1 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", gb)
    }

    /// Bytes a second, in the same units as the Memory column.
    public static func rate(_ bytesPerSecond: Double?) -> String {
        guard let value = bytesPerSecond, value.isFinite, value >= 0 else { return ProcessFormat.missing }
        let kb = value / 1024
        let mb = kb / 1024
        if value < 1024 { return String(format: "%.0f B/s", value) }
        if mb < 1 { return String(format: "%.0f KB/s", kb) }
        if mb < 1024 { return String(format: "%.1f MB/s", mb) }
        return String(format: "%.2f GB/s", mb / 1024)
    }

    /// "1:23.45" under an hour, "29:31:41" from an hour up.
    public static func cpuTime(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return ProcessFormat.missing }
        let hundredths = Int((seconds * 100).rounded(.down))
        let whole = hundredths / 100
        if whole >= 3600 {
            return String(format: "%d:%02d:%02d", whole / 3600, (whole % 3600) / 60, whole % 60)
        }
        return String(format: "%d:%02d.%02d", whole / 60, whole % 60, hundredths % 100)
    }
}

public enum ProcessNaming {
    /// The app a program belongs to: the outermost .app in its path, so a helper buried in
    /// an app's Frameworks folder gets that app's icon.
    public static func appBundlePath(forExecutable path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[path.startIndex..<range.lowerBound]) + ".app"
    }

    /// Every app bundle a program lives inside, innermost first: a helper app nested in an
    /// app gives its own bundle, then the app's.
    public static func appBundlePaths(forExecutable path: String) -> [String] {
        var bundles: [String] = []
        var searchFrom = path.startIndex
        while let range = path.range(of: ".app/", range: searchFrom..<path.endIndex) {
            bundles.append(String(path[path.startIndex..<range.lowerBound]) + ".app")
            searchFrom = range.upperBound
        }
        return bundles.reversed()
    }

    /// The app's own name when it has one, else the program's file name, else the kernel's
    /// short name. The short name comes last because it is cut at 16 characters.
    public static func displayName(appName: String?, path: String?, comm: String) -> String {
        if let appName, !appName.isEmpty { return appName }
        if let path, let file = path.split(separator: "/").last, !file.isEmpty { return String(file) }
        return comm.isEmpty ? "?" : comm
    }
}
