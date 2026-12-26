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

    public init(identity: ProcessIdentity, ppid: Int, uid: UInt32, user: String, comm: String, name: String, path: String?, isApp: Bool, usage: Usage?) {
        self.identity = identity
        self.ppid = ppid
        self.uid = uid
        self.user = user
        self.comm = comm
        self.name = name
        self.path = path
        self.isApp = isApp
        self.usage = usage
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

    /// Read and written together: what the Disk column shows. nil unless both are known.
    public var diskRate: Double? {
        guard let read = self.diskReadRate, let write = self.diskWriteRate else { return nil }
        return read + write
    }

    public var pid: Int { self.identity.pid }

    public init(identity: ProcessIdentity, ppid: Int, uid: UInt32, user: String, name: String, path: String?, isApp: Bool, cpu: Double?, memory: UInt64?, memoryIsExact: Bool, threads: Int?, cpuTime: Double?, diskReadRate: Double? = nil, diskWriteRate: Double? = nil) {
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
    }
}

/// Turns samples into rows. It keeps the previous CPU counter of every process so it can
/// work out a rate, and drops the counter of any process that is gone.
public struct ProcessMerger {
    private struct Counters {
        let cpuNanos: UInt64
        let diskRead: UInt64
        let diskWritten: UInt64
    }

    private var previous: [ProcessIdentity: Counters] = [:]
    private var previousTime: Double?

    public init() {}

    /// - Parameters:
    ///   - time: seconds on a clock that only moves forward.
    ///   - top: the latest frame from top, or nil when there is none fresh enough to use.
    public mutating func merge(_ processes: [NativeProcess], at time: Double, top: TopFrame?) -> [ProcessEntry] {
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

            if let usage = process.usage {
                if let before = self.previous[process.identity], let interval, interval > 0 {
                    cpu = ProcessMerger.rate(from: before.cpuNanos, to: usage.cpuNanos, over: interval).map { $0 / 1_000_000_000 * 100 }
                    diskRead = ProcessMerger.rate(from: before.diskRead, to: usage.diskRead, over: interval)
                    diskWrite = ProcessMerger.rate(from: before.diskWritten, to: usage.diskWritten, over: interval)
                }
                counters[process.identity] = Counters(cpuNanos: usage.cpuNanos, diskRead: usage.diskRead, diskWritten: usage.diskWritten)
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
                diskWriteRate: diskWrite
            ))
        }

        self.previous = counters
        self.previousTime = time
        return entries
    }

    /// Units a second between two readings of a counter that only goes up. nil when it went
    /// down, which means the reading cannot be trusted.
    private static func rate(from before: UInt64, to now: UInt64, over interval: Double) -> Double? {
        guard now >= before else { return nil }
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
    case name, pid, user, cpu, memory, disk, threads, cpuTime
}

public enum ProcessTable {
    /// The rows to show: those inside the filter that also match the search, in order. A row
    /// with no value in the sorted column goes last whichever way the sort runs. Equal rows
    /// keep pid order, so the list does not shuffle between refreshes.
    public static func arrange(_ entries: [ProcessEntry], scope: ProcessScope = .all, currentUID: UInt32 = 0, search: String, by column: ProcessColumn, ascending: Bool) -> [ProcessEntry] {
        let tokens = search.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let shown = entries.filter { scope.includes($0, currentUID: currentUID) && (tokens.isEmpty || ProcessTable.matches($0, tokens: tokens)) }

        return shown.sorted { a, b in
            switch ProcessTable.compare(a, b, by: column) {
            case .first: return true
            case .second: return false
            case .ordered(let result):
                if result == .orderedSame { return a.pid < b.pid }
                return ascending ? result == .orderedAscending : result == .orderedDescending
            }
        }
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

    private static func compare(_ a: ProcessEntry, _ b: ProcessEntry, by column: ProcessColumn) -> Order {
        switch column {
        case .name: return .ordered(a.name.localizedStandardCompare(b.name))
        case .user: return .ordered(a.user.localizedStandardCompare(b.user))
        case .pid: return .ordered(ProcessTable.order(a.pid, b.pid))
        case .cpu: return ProcessTable.orderOptional(a.cpu, b.cpu)
        case .memory: return ProcessTable.orderOptional(a.memory, b.memory)
        case .disk: return ProcessTable.orderOptional(a.diskRate, b.diskRate)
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

    /// The app's own name when it has one, else the program's file name, else the kernel's
    /// short name. The short name comes last because it is cut at 16 characters.
    public static func displayName(appName: String?, path: String?, comm: String) -> String {
        if let appName, !appName.isEmpty { return appName }
        if let path, let file = path.split(separator: "/").last, !file.isEmpty { return String(file) }
        return comm.isEmpty ? "?" : comm
    }
}
