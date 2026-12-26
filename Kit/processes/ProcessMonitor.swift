//
//  ProcessMonitor.swift
//  Kit
//
//  Samples every process on the Mac for the process list window.
//
//  Two sources, because macOS only lets a user read the usage of their own processes:
//   - native calls, on every tick: the list of all processes, and exact CPU time, footprint
//     and thread count for this user's own. The whole pass took 9 ms for 1,800 processes.
//   - /usr/bin/top, which runs as root, streamed: the same figures for everyone else's
//     (WindowServer, kernel_task, mds). Its first frame took 8 to 10 s on a loaded Mac, which
//     is why the list is never made to wait for it.
//  Both were measured on macOS 27.3 (Apple M5 Pro), where top's MEM column and the native
//  footprint agreed to the megabyte and its TIME column matched the native CPU time.
//  Disk figures come from the native counters alone (top has no disk column), so other
//  users' processes show none. Network figures come from /usr/bin/nettop, run once a sample
//  (0.04 s for 84 processes with sockets, 2026-12-26); it reports every user's processes.
//

import AppKit
import Darwin
import os

enum ProcessProbe {
    struct Listed {
        let pid: Int
        let ppid: Int
        let uid: uid_t
        let startMicros: Int64
        let comm: String
    }

    /// Native CPU counters tick in mach time units, not nanoseconds: 125/3 ns each on Apple
    /// silicon. Reading them as nanoseconds shows every process at 1/42 of its real CPU.
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Every process on the system, or nil when the system would not say. nil is not "none":
    /// the caller keeps what it had.
    static func list() -> [Listed]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }

        // Room for processes that start between the two calls.
        let stride = MemoryLayout<kinfo_proc>.stride
        let capacity = size / stride + 128
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        size = capacity * stride
        // ENOMEM means more started than there was room for: what did fit is still good.
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 || errno == ENOMEM else { return nil }

        return buffer.prefix(size / stride).map { ProcessProbe.listed($0) }
    }

    static func startMicros(pid: Int) -> Int64? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, Int32(pid)]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, Int(info.kp_proc.p_pid) == pid else { return nil }
        return ProcessProbe.listed(info).startMicros
    }

    private static func listed(_ info: kinfo_proc) -> Listed {
        var name = info.kp_proc.p_comm
        let length = MemoryLayout.size(ofValue: name)
        let comm = withUnsafePointer(to: &name) {
            $0.withMemoryRebound(to: CChar.self, capacity: length) { String(cString: $0) }
        }
        let start = info.kp_proc.p_starttime
        return Listed(
            pid: Int(info.kp_proc.p_pid),
            ppid: Int(info.kp_eproc.e_ppid),
            uid: info.kp_eproc.e_ucred.cr_uid,
            startMicros: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec),
            comm: comm
        )
    }

    /// nil for a process that belongs to another user, and for one that has just exited.
    static func usage(pid: Int) -> NativeProcess.Usage? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid_t(pid), RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return nil }

        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let threads: Int? = proc_pidinfo(pid_t(pid), PROC_PIDTASKINFO, 0, &task, size) == size ? Int(task.pti_threadnum) : nil

        let ticks = info.ri_user_time &+ info.ri_system_time
        let nanos = Double(ticks) * Double(ProcessProbe.timebase.numer) / Double(max(ProcessProbe.timebase.denom, 1))
        return NativeProcess.Usage(
            footprint: info.ri_phys_footprint,
            cpuNanos: UInt64(nanos),
            threads: threads,
            diskRead: info.ri_diskio_bytesread,
            diskWritten: info.ri_diskio_byteswritten
        )
    }

    /// Works for other users' processes too, unlike the usage calls.
    static func path(pid: Int) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid_t(pid), &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private typealias ResponsibleFunction = @convention(c) (CInt) -> CInt
    /// macOS's record of which process is responsible for another (the one upstream's RAM
    /// module reads). Not in the public headers, so it is looked up by name; nil if it is gone.
    private static let responsibleFunction: ResponsibleFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -1), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    /// nil for another user's process: measured 2026-12-26, it answered for none of 294.
    static func responsiblePID(pid: Int) -> Int? {
        guard let function = ProcessProbe.responsibleFunction else { return nil }
        let result = function(CInt(pid))
        return result > 0 || (result == 0 && pid == 0) ? Int(result) : nil
    }

    /// nettop's rows by pid, or nil when it failed, took over two seconds, or printed other
    /// columns. Run on the sampling queue, so the limit keeps a stuck run from stalling it.
    static func network() -> [Int: NettopRow]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-P", "-L", "1", "-n", "-k", NettopParser.hiddenColumns]
        process.environment = ["LC_ALL": "C"]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        // Read while it runs: a full pipe would stop it.
        var output = Data()
        let reader = DispatchWorkItem { output = pipe.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global(qos: .utility).async(execute: reader)
        guard done.wait(timeout: .now() + 2) == .success else {
            process.terminate()
            return nil
        }
        guard reader.wait(timeout: .now() + 1) == .success, process.terminationStatus == 0 else { return nil }
        return NettopParser.parse(String(decoding: output, as: UTF8.self))
    }

    static func userName(uid: uid_t) -> String {
        guard let entry = getpwuid(uid), let name = entry.pointee.pw_name else { return "\(uid)" }
        return String(cString: name)
    }
}

public enum ProcessSignal {
    public enum Outcome: Equatable {
        case sent
        /// The process had already exited.
        case gone
        /// The pid now belongs to a different process. Nothing was sent.
        case changed
        /// It belongs to another user.
        case notPermitted
        /// kernel_task and launchd are never signalled.
        case refused
        case failed(Int32)
    }

    /// Asks a process to quit, or kills it when `force` is set. Nothing is sent unless the pid
    /// still belongs to the process that was started at `identity.startMicros`: the row the
    /// user clicked may be seconds old, and a pid can be handed to a new process.
    public static func quit(_ identity: ProcessIdentity, force: Bool) -> Outcome {
        guard identity.pid > 1 else { return .refused }
        guard let start = ProcessProbe.startMicros(pid: identity.pid) else { return .gone }
        guard start == identity.startMicros else { return .changed }

        // An app gets what its own Quit menu item sends, so it can ask about unsaved work.
        if !force, let app = NSRunningApplication(processIdentifier: pid_t(identity.pid)), app.activationPolicy != .prohibited {
            return app.terminate() ? .sent : .failed(0)
        }

        if kill(pid_t(identity.pid), force ? SIGKILL : SIGTERM) == 0 { return .sent }
        switch errno {
        case ESRCH: return .gone
        case EPERM: return .notPermitted
        default: return .failed(errno)
        }
    }
}

/// Call `start` and `stop` on the main thread. `onUpdate` is called on the main thread, and
/// never after `stop` has returned.
public final class ProcessMonitor {
    public var onUpdate: (([ProcessEntry]) -> Void)?

    /// The pid of the running `top`, for tests.
    public var topProcessIdentifier: Int32? {
        return self.queue.sync { self.top?.isRunning == true ? self.top?.processIdentifier : nil }
    }

    private struct Named {
        let comm: String
        let name: String
        let path: String?
    }

    private static let maxTopRestarts = 5

    private let interval: TimeInterval
    private let topInterval: Int
    private let log = Logger(subsystem: "com.langberg.Stats", category: "Processes")
    private let queue = DispatchQueue(label: "com.langberg.Stats.ProcessMonitor", qos: .utility)

    // Main thread only. An update sampled under an older run is dropped at delivery.
    private var delivering = 0

    // Everything below belongs to `queue`.
    private var run = 0
    private var timer: DispatchSourceTimer?
    private var merger = ProcessMerger()
    private var names: [ProcessIdentity: Named] = [:]
    private var users: [uid_t: String] = [:]

    private var top: Process?
    private var topOutput: FileHandle?
    private var splitter = LineSplitter()
    private var parser = TopFrameParser()
    private var topFrame: TopFrame?
    private var topFrameTime: Double?
    private var topRestarts = 0
    private var reportedMismatch = false

    /// - Parameters:
    ///   - interval: seconds between native samples.
    ///   - topInterval: seconds between top's. Longer, because each of its samples cost
    ///     about half a second of CPU with 1,300 processes running.
    public init(interval: TimeInterval = 2, topInterval: Int = 5) {
        self.interval = interval
        self.topInterval = topInterval
    }

    deinit {
        self.timer?.cancel()
        self.endTop()
    }

    public var isRunning: Bool {
        return self.queue.sync { self.timer != nil }
    }

    public func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !self.isRunning else { return }

        self.delivering += 1
        let run = self.delivering
        self.queue.sync {
            self.run = run
            self.merger = ProcessMerger()
            self.topRestarts = 0

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: self.interval, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.sample(run: run) }
            timer.resume()
            self.timer = timer

            // One early sample, so the CPU column fills in under a second, not after a full interval.
            self.queue.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.sample(run: run) }

            self.beginTop(run: run)
        }
    }

    public func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        self.delivering += 1
        self.queue.sync {
            self.run = 0
            self.timer?.cancel()
            self.timer = nil
            self.endTop()
            self.names = [:]
        }
    }

    // MARK: - native

    private func sample(run: Int) {
        guard run == self.run, let listed = ProcessProbe.list() else { return }
        let now = ProcessInfo.processInfo.systemUptime

        // Asked on every sample and never kept: an app can show or hide its Dock icon while
        // it runs (this one does), so a remembered answer would go stale. Apps in the Dock or
        // the menu bar head groups; only Dock apps count for the Apps filter.
        var dockApps = Set<Int>()
        var appBundles: [Int: String] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy != .prohibited {
            let pid = Int(app.processIdentifier)
            if app.activationPolicy == .regular {
                dockApps.insert(pid)
            }
            if let bundle = app.bundleURL?.path {
                appBundles[pid] = bundle
            }
        }

        var names: [ProcessIdentity: Named] = [:]
        names.reserveCapacity(listed.count)
        var processes: [NativeProcess] = []
        processes.reserveCapacity(listed.count)

        for item in listed {
            let identity = ProcessIdentity(pid: item.pid, startMicros: item.startMicros)

            // A cached name is only good while the kernel's own name for the pid is the one
            // it was cached under: a process becomes another program without changing its pid.
            let named: Named
            if let cached = self.names[identity], cached.comm == item.comm {
                named = cached
            } else {
                let path = ProcessProbe.path(pid: item.pid)
                let appName = NSRunningApplication(processIdentifier: pid_t(item.pid))?.localizedName
                named = Named(comm: item.comm, name: ProcessNaming.displayName(appName: appName, path: path, comm: item.comm), path: path)
            }
            names[identity] = named

            let user: String
            if let cached = self.users[item.uid] {
                user = cached
            } else {
                user = ProcessProbe.userName(uid: item.uid)
                self.users[item.uid] = user
            }

            processes.append(NativeProcess(
                identity: identity,
                ppid: item.ppid,
                uid: item.uid,
                user: user,
                comm: item.comm,
                name: named.name,
                path: named.path,
                isApp: dockApps.contains(item.pid),
                usage: ProcessProbe.usage(pid: item.pid),
                responsiblePID: ProcessProbe.responsiblePID(pid: item.pid),
                bundlePath: appBundles[item.pid]
            ))
        }
        // Rebuilt from this sample alone, so the names of exited processes go with them.
        self.names = names

        // An old frame is worse than none: it would show a quiet process as busy.
        let fresh = self.topFrameTime.map { now - $0 <= Double(self.topInterval) * 3 } ?? false
        let entries = self.merger.merge(processes, at: now, top: fresh ? self.topFrame : nil, network: ProcessProbe.network())

        DispatchQueue.main.async { [weak self] in
            guard let self, run == self.delivering else { return }
            self.onUpdate?(entries)
        }
    }

    // MARK: - top

    private func beginTop(run: Int) {
        guard run == self.run, self.top == nil else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/top")
        process.arguments = ["-l", "0", "-s", "\(self.topInterval)", "-stats", TopFrameParser.stats]
        // top prints numbers the way the user's region writes them. The parser reads one way.
        process.environment = ["LC_ALL": "C"]

        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let output = pipe.fileHandleForReading
        output.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.queue.async { self?.consume(data, run: run) }
        }
        process.terminationHandler = { [weak self] ended in
            self?.queue.async { self?.topEnded(ended, run: run) }
        }

        self.splitter = LineSplitter()
        self.parser = TopFrameParser()
        do {
            try process.run()
        } catch {
            output.readabilityHandler = nil
            self.log.error("top did not start: \(error.localizedDescription, privacy: .public)")
            return
        }
        self.top = process
        self.topOutput = output
    }

    private func endTop() {
        self.topOutput?.readabilityHandler = nil
        try? self.topOutput?.close()
        self.topOutput = nil
        if let top = self.top, top.isRunning {
            top.terminate()
        }
        self.top = nil
        self.topFrame = nil
        self.topFrameTime = nil
    }

    private func consume(_ data: Data, run: Int) {
        guard run == self.run else { return }
        for line in self.splitter.append(data) {
            guard let frame = self.parser.consume(line: line) else { continue }

            if frame.samples.isEmpty {
                if !self.reportedMismatch {
                    self.reportedMismatch = true
                    self.log.error("top's output is not in the expected columns: \(frame.unparsed) rows unread")
                }
                continue
            }
            self.topFrame = frame
            self.topFrameTime = ProcessInfo.processInfo.systemUptime
            self.topRestarts = 0
        }
    }

    /// top is meant to run until it is stopped. If it dies while the list is open, other
    /// users' rows would go blank for good, so it is started again, a few times at most.
    private func topEnded(_ ended: Process, run: Int) {
        guard run == self.run, self.top === ended else { return }
        self.topOutput?.readabilityHandler = nil
        try? self.topOutput?.close()
        self.topOutput = nil
        self.top = nil

        guard self.topRestarts < ProcessMonitor.maxTopRestarts else {
            self.log.error("top keeps exiting: other users' processes will show no figures")
            return
        }
        self.topRestarts += 1
        self.log.notice("top exited with \(ended.terminationStatus), starting it again")
        self.queue.asyncAfter(deadline: .now() + .seconds(self.topRestarts)) { [weak self] in
            self?.beginTop(run: run)
        }
    }
}
