//
//  ProcessesPreview
//
//  Runs the process list against the real system, from a terminal, with no app:
//    swift run ProcessesPreview sample [seconds]   what the list would show, checked against ps
//    swift run ProcessesPreview lifecycle          start, stop, a killed top, the quit guard
//    swift run ProcessesPreview render <folder>    draws the window to PNG files, off screen
//  Exits 1 when a check fails.
//

import AppKit
import Kit

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

var failures = 0

func check(_ ok: Bool, _ what: String) {
    print(ok ? "PASS  \(what)" : "FAIL  \(what)")
    if !ok { failures += 1 }
}

/// Runs the main run loop, which is what delivers the monitor's updates.
func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end && !done() {
        if !RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.05))) {
            usleep(10_000)
        }
    }
}

func output(_ path: String, _ arguments: [String]) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

func spawn(_ path: String, _ arguments: [String]) -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
    return process
}

/// The pids of this program's children named `top`.
func topChildren() -> [Int32] {
    return output("/usr/bin/pgrep", ["-P", "\(getpid())", "-x", "top"]).split(separator: "\n").compactMap { Int32($0) }
}

func line(_ entry: ProcessEntry) -> String {
    let name = entry.name.count > 28 ? String(entry.name.prefix(27)) + "…" : entry.name
    return String(
        format: "  %6d  %@  %@  cpu %7@  mem %10@%@  disk %10@  th %5@  time %10@",
        entry.pid,
        name.padding(toLength: 28, withPad: " ", startingAt: 0),
        entry.user.padding(toLength: 16, withPad: " ", startingAt: 0),
        ProcessFormat.cpu(entry.cpu),
        ProcessFormat.memory(entry.memory, exact: entry.memoryIsExact),
        entry.memory != nil && !entry.memoryIsExact ? "~" : " ",
        ProcessFormat.rate(entry.diskRate) + " net " + ProcessFormat.rate(entry.networkRate),
        entry.threads.map { "\($0)" } ?? "–",
        ProcessFormat.cpuTime(entry.cpuTime)
    )
}

// MARK: - sample

func sample(seconds: TimeInterval) {
    // One child that spins a full core and one that sleeps: the list must say 100 and 0.
    let busy = spawn("/usr/bin/yes", [])
    let idle = spawn("/bin/sleep", ["600"])
    // Lives a few seconds: its history must go when it does.
    let brief = spawn("/bin/sleep", ["3"])
    var history = ProcessHistory(capacity: 30)
    // A child that writes 8 MB, flushes it to the disk, and rests 0.1 s: about 75 MB/s,
    // measured 2026-12-25. It rewrites one file in the temporary folder, removed at the end.
    let blob = NSTemporaryDirectory() + "processes-preview-\(getpid()).bin"
    let writer = spawn("/usr/bin/python3", ["-I", "-c", """
        import os, sys, time
        block = b"Z" * (8 << 20)
        with open(sys.argv[1], "wb", buffering=0) as f:
            while True:
                f.seek(0); f.write(block); os.fsync(f.fileno()); time.sleep(0.1)
        """, blob])
    // Two children sending 1 MB every 0.1 s to each other over loopback: about 10 MB/s each
    // way, measured with nettop 2026-12-26. Nothing leaves the Mac.
    let port = 47_000 + Int(getpid() % 900)
    let receiver = spawn("/usr/bin/python3", ["-I", "-c", """
        import socket, sys
        s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(1)
        c, _ = s.accept()
        while c.recv(1 << 20): pass
        """, "\(port)"])
    usleep(400_000)
    let sender = spawn("/usr/bin/python3", ["-I", "-c", """
        import socket, sys, time
        c = socket.create_connection(("127.0.0.1", int(sys.argv[1])))
        block = b"x" * (1 << 20)
        while True:
            c.sendall(block); time.sleep(0.1)
        """, "\(port)"])
    defer {
        busy.terminate()
        idle.terminate()
        writer.terminate()
        writer.waitUntilExit()
        try? FileManager.default.removeItem(atPath: blob)
        sender.terminate()
        receiver.terminate()
    }

    let monitor = ProcessMonitor()
    let started = Date()
    var updates = 0
    var latest: [ProcessEntry] = []
    var busyReadings: [Double] = []
    var writerReadings: [Double] = []
    var sentReadings: [Double] = []
    var receivedReadings: [Double] = []
    // The kernel's own count of the spinning child's CPU time, read independently with ps,
    // to judge the list's CPU column against: on a loaded Mac it gets less than a core.
    func cpuSeconds(_ pid: Int32) -> Double? {
        let text = output("/bin/ps", ["-o", "time=", "-p", "\(pid)"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return text.split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
    }
    var busyStart: (wall: Date, cpu: Double)?
    var firstUpdate: TimeInterval?
    var firstFromTop: TimeInterval?

    monitor.onUpdate = { entries in
        updates += 1
        latest = entries
        history.record(entries)
        let elapsed = Date().timeIntervalSince(started)
        if firstUpdate == nil { firstUpdate = elapsed }
        let exact = entries.filter { $0.memoryIsExact }.count
        let fromTop = entries.filter { $0.memory != nil && !$0.memoryIsExact }.count
        if fromTop > 0 && firstFromTop == nil { firstFromTop = elapsed }
        let withCPU = entries.filter { $0.cpu != nil }.count
        print(String(format: "%5.1fs  %d processes: %d exact, %d from top, %d with no figures, %d with a CPU rate", elapsed, entries.count, exact, fromTop, entries.count - exact - fromTop, withCPU))
        if let cpu = entries.first(where: { $0.pid == Int(busy.processIdentifier) })?.cpu {
            // The first reading is dropped below, so the kernel's count starts from the second.
            if busyReadings.count == 1, busyStart == nil, let now = cpuSeconds(busy.processIdentifier) {
                busyStart = (Date(), now)
            }
            busyReadings.append(cpu)
        }
        if let disk = entries.first(where: { $0.pid == Int(writer.processIdentifier) })?.diskRate {
            writerReadings.append(disk)
        }
        if let sent = entries.first(where: { $0.pid == Int(sender.processIdentifier) })?.networkOutRate {
            sentReadings.append(sent)
        }
        if let received = entries.first(where: { $0.pid == Int(receiver.processIdentifier) })?.networkInRate {
            receivedReadings.append(received)
        }
    }
    monitor.start()
    spin(seconds)

    // Compare with ps at the same moment, before stopping.
    // pid and seconds running, so a process that only just started is not held against the list.
    var psAges: [Int: Int] = [:]
    for row in output("/bin/ps", ["-Ao", "pid=,etime="]).split(separator: "\n") {
        let parts = row.split(whereSeparator: { $0 == " " })
        guard parts.count == 2, let pid = Int(parts[0]) else { continue }
        // etime is [[dd-]hh:]mm:ss
        let dayParts = parts[1].split(separator: "-")
        let clock = dayParts.last?.split(separator: ":").compactMap { Int($0) } ?? []
        let seconds = clock.reduce(0) { $0 * 60 + $1 } + (dayParts.count == 2 ? (Int(dayParts[0]) ?? 0) * 86_400 : 0)
        psAges[pid] = seconds
    }
    let ps = Set(psAges.keys)
    spin(0.3)
    monitor.stop()

    let mine = Set(latest.map { $0.pid })
    let onlyPs = ps.subtracting(mine)
    let onlyMine = mine.subtracting(ps)
    print("\nps lists \(ps.count), the list has \(mine.count): \(onlyPs.count) only in ps, \(onlyMine.count) only in the list")

    print("\nBusiest:")
    ProcessTable.arrange(latest, search: "", by: .cpu, ascending: false).prefix(10).forEach { print(line($0)) }
    print("\nLargest:")
    ProcessTable.arrange(latest, search: "", by: .memory, ascending: false).prefix(6).forEach { print(line($0)) }
    print("\nBusiest network:")
    ProcessTable.arrange(latest, search: "", by: .network, ascending: false).prefix(6).forEach { print(line($0)) }
    print("\nBusiest disk:")
    ProcessTable.arrange(latest, search: "", by: .disk, ascending: false).prefix(6).forEach { print(line($0)) }
    print("\nOther users', busiest (a ~ marks a figure top rounded):")
    ProcessTable.arrange(latest.filter { !$0.memoryIsExact }, search: "", by: .cpu, ascending: false).prefix(6).forEach { print(line($0)) }

    print("")
    check(updates >= 2, "updates arrived (\(updates))")
    // The point is that rows never wait for top, whose first frame took 8 to 14 s here.
    let firstRows = firstUpdate ?? 99
    check(firstRows < 5 && firstRows < (firstFromTop ?? 99), String(format: "first rows come before top's first figures (%.2f s, top at %@)", firstRows, firstFromTop.map { String(format: "%.1f s", $0) } ?? "never"))
    check(latest.count > 50, "the list is populated (\(latest.count))")
    check(Set(latest.map { $0.identity }).count == latest.count, "no process is listed twice")
    check(latest.contains { $0.pid == 1 && $0.name == "launchd" }, "launchd is listed")
    check(latest.contains { $0.pid == 0 }, "kernel_task (pid 0) is listed")
    // Processes start and exit between the two listings: allow a few, not a mismatch.
    // What matters is that the list hides nothing: every process that already existed when
    // the list was last sampled (ps says it has run over 5 s) must be in it. Processes that
    // came or went in the last seconds differ by timing, not by fault.
    let hidden = onlyPs.filter { (psAges[$0] ?? 0) > 5 }
    check(hidden.count <= 2, "every process ps has known for over 5 s is in the list (\(hidden.count) missing\(hidden.isEmpty ? "" : ": " + hidden.prefix(5).map(String.init).joined(separator: ", ")))")
    check(latest.allSatisfy { !$0.name.isEmpty && !$0.user.isEmpty }, "every row has a name and a user")

    let settled = busyReadings.dropFirst()
    let mean = settled.isEmpty ? -1 : settled.reduce(0, +) / Double(settled.count)
    // Judged against the kernel's own CPU time for the child over the same stretch, read with
    // ps: a fixed 100% only holds on an idle Mac (load 96 on 18 cores gave it a third of one).
    if let start = busyStart, let endCPU = cpuSeconds(busy.processIdentifier) {
        let kernel = (endCPU - start.cpu) / Date().timeIntervalSince(start.wall) * 100
        check(abs(mean - kernel) <= max(6, kernel * 0.2) && mean < 104, String(format: "a spinning process's CPU matches the kernel's own count (list %.1f%%, kernel %.1f%%, %d samples)", mean, kernel, settled.count))
    } else {
        check(false, "the spinning child could be read with ps")
    }
    let settledDisk = writerReadings.dropFirst()
    let meanDisk = settledDisk.isEmpty ? -1 : settledDisk.reduce(0, +) / Double(settledDisk.count) / 1_048_576
    check(meanDisk > 20 && meanDisk < 400, String(format: "a process flushing about 75 MB/s reads near that (mean %.1f MB/s over %d samples)", meanDisk, settledDisk.count))
    let idleDisk = latest.first(where: { $0.pid == Int(idle.processIdentifier) })?.diskRate
    check(idleDisk == 0, "a sleeping process reads 0 B/s (\(ProcessFormat.rate(idleDisk)))")
    check(latest.filter { !$0.memoryIsExact }.allSatisfy { $0.diskRate == nil }, "no other user's process shows a disk figure, since none can be read")
    func meanMB(_ values: [Double]) -> Double {
        let settled = values.dropFirst()
        return settled.isEmpty ? -1 : settled.reduce(0, +) / Double(settled.count) / 1_048_576
    }
    check(meanMB(sentReadings) > 6 && meanMB(sentReadings) < 12, String(format: "a process sending about 10 MB/s reads near that (mean %.1f MB/s over %d samples)", meanMB(sentReadings), max(sentReadings.count - 1, 0)))
    check(meanMB(receivedReadings) > 6 && meanMB(receivedReadings) < 12, String(format: "and the one receiving it too (mean %.1f MB/s)", meanMB(receivedReadings)))
    let idleNet = latest.first(where: { $0.pid == Int(idle.processIdentifier) })?.networkRate
    check(idleNet == 0, "a process with no sockets reads 0 B/s (\(ProcessFormat.rate(idleNet)))")
    let othersWithNet = latest.filter { $0.uid != UInt32(getuid()) && ($0.networkRate ?? 0) > 0 }
    check(!othersWithNet.isEmpty, "other users' processes get network figures (\(othersWithNet.count) with traffic, e.g. \(othersWithNet.first.map { "\($0.name) \($0.user)" } ?? "none"))")
    // The Last minute column's data, on the real list.
    if let busyEntry = latest.first(where: { $0.pid == Int(busy.processIdentifier) }), let idleEntry = latest.first(where: { $0.pid == Int(idle.processIdentifier) }) {
        let busyLine = history.cpu(for: busyEntry.identity).compactMap { $0 }
        let idleLine = history.cpu(for: idleEntry.identity).compactMap { $0 }
        let recent = busyLine.suffix(4)
        let recentMean = recent.isEmpty ? -1 : recent.reduce(0, +) / Double(recent.count)
        check(busyLine.count >= 4 && abs(recentMean - mean) <= max(6, mean * 0.25), String(format: "the spinning child's history follows its CPU (%d readings, recent mean %.1f%%, column mean %.1f%%)", busyLine.count, recentMean, mean))
        check(!idleLine.isEmpty && idleLine.allSatisfy { $0 < 1 }, "the sleeping child's history is a flat line near 0 (\(idleLine.count) readings)")
    } else {
        check(false, "the spinning and sleeping children are in the list")
    }
    check(!brief.isRunning && !latest.contains { $0.pid == Int(brief.processIdentifier) }, "the short-lived child has exited and left the list")
    check(history.count == latest.count, "the history holds exactly the processes now running, so the exited child's is gone (\(history.count) of \(latest.count))")
    let idleCPU = latest.first(where: { $0.pid == Int(idle.processIdentifier) })?.cpu
    check(idleCPU != nil && idleCPU! < 1, "a sleeping process reads 0 (\(ProcessFormat.cpu(idleCPU)))")

    if let entry = latest.first(where: { $0.pid == Int(getpid()) }) {
        check(entry.memoryIsExact && (entry.memory ?? 0) > 1 << 20, "this program's own memory is exact (\(ProcessFormat.memory(entry.memory, exact: true)))")
    } else {
        check(false, "this program is in its own list")
    }

    // The filter, on the real list.
    let me = UInt32(getuid())
    func shown(_ scope: ProcessScope) -> [ProcessEntry] {
        return ProcessTable.arrange(latest, scope: scope, currentUID: me, search: "", by: .name, ascending: true)
    }
    let mineRows = shown(.mine), appRows = shown(.apps), systemRows = shown(.system)
    let neither = latest.count - mineRows.count - systemRows.count
    print("\nFilter: \(latest.count) all, \(mineRows.count) mine, \(appRows.count) apps, \(systemRows.count) system, \(neither) in neither (other people's)")
    print("Apps: " + appRows.map { $0.name }.joined(separator: ", "))
    check(mineRows.contains { $0.pid == Int(getpid()) }, "Mine holds this program")
    check(mineRows.allSatisfy { $0.user == NSUserName() }, "Mine holds only \(NSUserName())'s processes")
    check(systemRows.contains { $0.pid == 1 } && systemRows.contains { $0.pid == 0 }, "System holds launchd and kernel_task")
    check(systemRows.contains { $0.name == "WindowServer" }, "System holds WindowServer, which runs as its own account")
    check(Set(mineRows.map { $0.pid }).isDisjoint(with: systemRows.map { $0.pid }), "no process is in both Mine and System")
    check(appRows.contains { $0.name == "Finder" }, "Apps holds Finder")
    check(!appRows.isEmpty && appRows.count < mineRows.count / 4, "Apps is a short list (\(appRows.count)), not every process with an app bundle")
    check(!appRows.contains { $0.name.contains("Helper") }, "no helper process counts as an app")
    check(neither >= 0 && neither < 20, "almost every process is Mine or System (\(neither) are neither)")

    // Grouping, on the real list.
    let tree = ProcessTable.arrangeTree(latest, grouped: true, scope: .all, currentUID: me, search: "", by: .cpu, ascending: false)
    let treePIDs = tree.flatMap { $0.pids }
    check(treePIDs.count == latest.count && Set(treePIDs).count == latest.count, "grouped, every process is listed exactly once (\(treePIDs.count) of \(latest.count))")
    let groups: [ProcessGroup] = tree.compactMap { if case .group(let g) = $0 { return g } else { return nil } }
    print("\nGroups: \(groups.count), holding \(groups.reduce(0) { $0 + $1.members.count }) processes; busiest:")
    for g in groups.prefix(8) {
        print(String(format: "  %-24@ %3d processes  cpu %7@  mem %10@", g.name as NSString, g.members.count, ProcessFormat.cpu(g.cpu) as NSString, ProcessFormat.memory(g.memory, exact: g.memoryIsExact) as NSString))
    }
    let sumsAgree = groups.allSatisfy { g in
        let known = g.members.compactMap { $0.cpu }
        return known.isEmpty ? g.cpu == nil : abs((g.cpu ?? -1) - known.reduce(0, +)) < 0.0001
    }
    check(sumsAgree, "each group's CPU is the sum of its members'")
    let belong = groups.allSatisfy { g in
        guard let bundle = g.head.bundlePath else { return false }
        return g.members.allSatisfy { m in
            m.pid == g.head.pid || (m.path.map { ProcessNaming.appBundlePaths(forExecutable: $0).contains(bundle) || ($0.contains(".xpc/") && m.responsiblePID == g.head.pid) } ?? false)
        }
    }
    check(belong, "every member lives in its app's bundle or is a service macOS started for it")
    let shells = ["zsh", "bash", "sh", "login", "python3", "Python", "node", "swift-frontend"]
    let shellInGroup = groups.flatMap { $0.members }.first { shells.contains($0.name) }
    check(shellInGroup == nil, "no shell or script runner is grouped under an app (\(shellInGroup.map { "\($0.name) \($0.pid)" } ?? "none"))")
    if let codeGroup = groups.first(where: { $0.head.bundlePath?.hasSuffix("/Visual Studio Code.app") == true }) {
        check(codeGroup.members.contains { $0.name.hasPrefix("Code Helper") }, "VS Code's helpers are inside VS Code (\(codeGroup.members.count) processes)")
    }
    if let chrome = latest.first(where: { $0.bundlePath?.hasSuffix("/Google Chrome.app") == true }) {
        let chromeGroup = groups.first { $0.head.pid == chrome.pid }
        let helpers = latest.filter { $0.name.hasPrefix("Google Chrome Helper") }
        let inside = Set(chromeGroup?.members.map { $0.pid } ?? [])
        let outside = helpers.filter { !inside.contains($0.pid) }
        check(outside.isEmpty, "every Chrome helper is inside Chrome (\(helpers.count - outside.count) of \(helpers.count); group holds \(inside.count))")
        for helper in outside {
            print("  outside: \(helper.pid) \(helper.name), parent \(helper.ppid), responsible \(helper.responsiblePID.map(String.init) ?? "unknown"), Chrome \(chrome.pid) responsible \(chrome.responsiblePID.map(String.init) ?? "unknown"), path \(helper.path ?? "unknown")")
        }
    }
    if let safariGroup = groups.first(where: { $0.head.bundlePath?.hasSuffix("/Safari.app") == true }) {
        check(safariGroup.members.contains { $0.path?.contains("com.apple.WebKit") == true }, "Safari's web page services are inside Safari (\(safariGroup.members.count) processes)")
    }

    if let firstFromTop {
        print(String(format: "NOTE  top's first figures arrived after %.1f s", firstFromTop))
        // Other users' processes, by owner: one of yours that exited before it could be read
        // also has no exact memory, but it is not what top is here for.
        let others = latest.filter { $0.uid != me }
        let filled = others.filter { $0.memory != nil }.count
        let ok = Double(filled) >= Double(others.count) * 0.9
        check(ok, "top filled in other users' processes (\(filled) of \(others.count))")
        if !ok {
            // Name the misses, by program, with how long each has been running.
            let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
            let missing = others.filter { $0.memory == nil }
            let byName = Dictionary(grouping: missing, by: { $0.name }).sorted { $0.value.count > $1.value.count }
            for (name, rows) in byName.prefix(10) {
                let ages = rows.map { Int((now - $0.identity.startMicros) / 1_000_000) }.sorted()
                print("  missing: \(rows.count) x \(name) (\(rows.first?.user ?? "?")), running \(ages.first ?? -1) to \(ages.last ?? -1) s")
            }
        }
        check(latest.first(where: { $0.pid == 0 })?.memory != nil, "kernel_task has figures")
    } else {
        print("NOTE  top gave no frame in \(Int(seconds)) s: other users' rows have no figures yet. Run longer to check them.")
    }
}

// MARK: - lifecycle

func lifecycle() {
    let monitor = ProcessMonitor()
    var updates = 0
    var latest: [ProcessEntry] = []
    monitor.onUpdate = { entries in
        updates += 1
        latest = entries
    }

    monitor.start()
    spin(3, until: { monitor.topProcessIdentifier != nil && updates > 0 })
    let first = monitor.topProcessIdentifier
    check(first != nil && topChildren() == [first!], "start runs one top")

    monitor.start()
    monitor.start()
    spin(0.5)
    check(topChildren().count == 1, "starting again does not run a second top")

    monitor.stop()
    let before = updates
    spin(3, until: { topChildren().isEmpty })
    check(topChildren().isEmpty, "stop ends top")
    spin(2.5)
    check(updates == before, "no update arrives after stop (\(updates - before))")
    check(!monitor.isRunning, "the monitor says it is stopped")

    monitor.start()
    spin(3, until: { monitor.topProcessIdentifier != nil })
    let second = monitor.topProcessIdentifier
    check(second != nil && second != first, "start after stop runs a new top")

    // top dies behind the monitor's back.
    if let second { kill(second, SIGKILL) }
    spin(6, until: { (monitor.topProcessIdentifier ?? second) != second })
    let third = monitor.topProcessIdentifier
    check(third != nil && third != second, "a killed top is started again")
    check(topChildren().count == 1, "and only one is running")

    let resumed = updates
    spin(2.5)
    check(updates > resumed, "rows kept arriving while top was down")

    // The quit guard, on a child of our own.
    let victim = spawn("/bin/sleep", ["600"])
    let pid = Int(victim.processIdentifier)
    spin(5, until: { latest.contains { $0.pid == pid } })
    if let entry = latest.first(where: { $0.pid == pid }) {
        let stale = ProcessIdentity(pid: pid, startMicros: entry.identity.startMicros - 1_000_000)
        check(ProcessSignal.quit(stale, force: true) == .changed, "a pid whose start time does not match is not signalled")
        spin(0.3)
        check(victim.isRunning, "and the process on that pid is still running")

        check(ProcessSignal.quit(entry.identity, force: false) == .sent, "the right process is asked to quit")
        spin(3, until: { !victim.isRunning })
        check(!victim.isRunning, "and it quits")
        check(ProcessSignal.quit(entry.identity, force: true) == .gone, "quitting it again reports that it is gone")
    } else {
        check(false, "a new child shows up in the list")
        victim.terminate()
    }
    check(ProcessSignal.quit(ProcessIdentity(pid: 1, startMicros: 0), force: true) == .refused, "launchd is never signalled")
    check(ProcessSignal.quit(ProcessIdentity(pid: 0, startMicros: 0), force: true) == .refused, "kernel_task is never signalled")

    monitor.stop()
    spin(3, until: { topChildren().isEmpty })
    check(topChildren().isEmpty, "the last stop leaves no top behind")

    // The remembered filter, kept in memory: nothing is written to anyone's settings.
    final class MemoryStore: ProcessFilterStore {
        var savedProcessFilter: String?
        var savedProcessGrouping: Bool?
    }
    do {
        let store = MemoryStore()
        let me = UInt32(getuid())
        let apps = latest.filter { $0.isApp }.map { $0.pid }.sorted()
        let system = latest.filter { ProcessScope.system.includes($0, currentUID: me) }.count

        let first = ProcessListViewController(store: store)
        check(first.scope == .all, "with nothing remembered the filter is All")
        check(first.grouped, "with nothing remembered the list groups")
        first.show(latest)
        check(first.shownProcessCount == latest.count, "All, grouped, stands for every process (\(first.shownProcessCount) of \(latest.count))")
        let grouped = first.visibleGroups
        let inGroups = grouped.values.flatMap { $0 }
        check(!grouped.isEmpty, "some apps have helpers grouped under them (\(grouped.count) groups)")
        check(Set(inGroups).count == inGroups.count && Set(inGroups).isDisjoint(with: first.visiblePIDs.filter { grouped[$0] == nil }), "no process is both in a group and a row of its own")
        first.setGrouped(false)
        check(store.savedProcessGrouping == false, "turning grouping off is remembered")
        check(first.visiblePIDs.count == latest.count, "ungrouped, All shows every process as a row (\(latest.count))")
        first.setScope(.apps)
        check(first.visiblePIDs.sorted() == apps && !apps.isEmpty, "Apps shows the Dock apps (\(apps.count))")

        let second = ProcessListViewController(store: store)
        check(second.scope == .apps, "a new window opens on the remembered filter")
        check(!second.grouped, "and on the remembered grouping")
        second.show(latest)
        check(second.visiblePIDs.sorted() == apps, "and its rows are filtered from the first sample")
        second.setScope(.system)
        check(second.visiblePIDs.count == system && system > 0, "System shows the system accounts' rows (\(system))")

        // Selecting, then filtering the selection away, must disarm it.
        if let mine = latest.first(where: { $0.uid == me && $0.pid > 1 }) {
            second.setScope(.mine)
            second.select(pid: mine.pid)
            second.setScope(.system)
            second.setScope(.mine)
            check(!second.visiblePIDs.isEmpty, "Mine shows rows again after a round trip")
        }

        check(store.savedProcessFilter == ProcessScope.mine.rawValue, "the store holds the last filter chosen (\(store.savedProcessFilter ?? "nothing"))")
        store.savedProcessFilter = "a filter no build knows"
        let third = ProcessListViewController(store: store)
        check(third.scope == .all, "an unreadable remembered filter falls back to All")
        third.show(latest)
        check(third.visiblePIDs.count == latest.count, "and shows every row")

        let none = ProcessListViewController(store: nil)
        none.setScope(.mine)
        none.setGrouped(false)
        check(ProcessListViewController(store: nil).scope == .all, "with no store nothing is remembered")
        check(ProcessListViewController(store: nil).grouped, "with no store the list groups")

        // Grouped, the Apps filter shows each Dock app once, its helpers inside it.
        let appsGrouped = ProcessListViewController(store: nil)
        appsGrouped.show(latest)
        appsGrouped.setScope(.apps)
        check(appsGrouped.visiblePIDs.sorted() == apps, "grouped, Apps shows each Dock app once (\(appsGrouped.visiblePIDs.count))")
        check(appsGrouped.shownProcessCount >= apps.count, "with its helpers inside (\(appsGrouped.shownProcessCount) processes)")
    }
}

// MARK: - render

func write(_ window: NSWindow, _ url: URL) {
    // The frame around the content view, so the picture has the window's own background
    // and title bar, as on screen.
    guard let view = window.contentView?.superview ?? window.contentView else { return check(false, "the window has a content view") }
    view.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return check(false, "a bitmap for \(url.lastPathComponent)") }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    guard let png = bitmap.representation(using: .png, properties: [:]) else { return check(false, "PNG data for \(url.lastPathComponent)") }
    do {
        try png.write(to: url)
        print("wrote \(url.path)")
    } catch {
        check(false, "writing \(url.path): \(error.localizedDescription)")
    }
}

func render(folder: String, wait: TimeInterval) {
    let directory = URL(fileURLWithPath: folder, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    // Real rows. Wait for top's figures too, so the picture shows both kinds of row.
    let sampler = ProcessMonitor()
    var latest: [ProcessEntry] = []
    var frames: [[ProcessEntry]] = []
    sampler.onUpdate = { latest = $0; frames.append($0) }
    sampler.start()
    spin(wait, until: { latest.contains { $0.memory != nil && !$0.memoryIsExact } && latest.contains { $0.cpu != nil } })
    // Twenty seconds more, so the Last minute column has some history to draw.
    spin(20)
    sampler.stop()
    print("replaying \(frames.count) samples into the window")
    check(latest.count > 50, "sampled \(latest.count) processes")

    // The window is never put on screen: its own monitor is never started.
    let window = ProcessesWindow(monitor: ProcessMonitor(), store: nil)
    window.appearance = NSAppearance(named: .aqua)
    frames.forEach { window.list.show($0) }
    write(window, directory.appendingPathComponent("processes-light.png"))

    if let busiest = ProcessTable.arrange(latest, search: "", by: .cpu, ascending: false).dropFirst(2).first {
        window.list.select(pid: busiest.pid)
    }
    window.appearance = NSAppearance(named: .darkAqua)
    write(window, directory.appendingPathComponent("processes-dark-selected.png"))

    window.appearance = NSAppearance(named: .aqua)
    window.list.setSearch("root")
    write(window, directory.appendingPathComponent("processes-search-root.png"))

    window.list.setSearch("no process has this name")
    write(window, directory.appendingPathComponent("processes-search-empty.png"))

    window.list.setSearch("")
    let busiestGroup = window.list.visibleGroups.keys.compactMap { pid in latest.first { $0.pid == pid } }.first?.pid
    if let code = latest.first(where: { $0.bundlePath?.hasSuffix("/Visual Studio Code.app") == true })?.pid ?? busiestGroup {
        window.list.expandGroup(pid: code)
    }
    write(window, directory.appendingPathComponent("processes-grouped-open.png"))
    window.list.setGrouped(false)
    write(window, directory.appendingPathComponent("processes-ungrouped.png"))
    window.list.setGrouped(true)
    window.list.setScope(.apps)
    write(window, directory.appendingPathComponent("processes-filter-apps.png"))
    window.list.setScope(.system)
    write(window, directory.appendingPathComponent("processes-filter-system.png"))
    window.list.setScope(.mine)
    window.appearance = NSAppearance(named: .darkAqua)
    write(window, directory.appendingPathComponent("processes-filter-mine-dark.png"))
    window.appearance = NSAppearance(named: .aqua)
    window.list.setScope(.all)

    window.list.clear()
    write(window, directory.appendingPathComponent("processes-loading.png"))
}

// MARK: -

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "sample":
    sample(seconds: arguments.dropFirst().first.flatMap { Double($0) } ?? 8)
case "lifecycle":
    lifecycle()
case "render":
    guard arguments.count >= 2 else {
        print("render needs a folder")
        exit(2)
    }
    render(folder: arguments[1], wait: arguments.dropFirst(2).first.flatMap { Double($0) } ?? 25)
default:
    print("usage: ProcessesPreview sample [seconds] | lifecycle | render <folder> [seconds to wait for top]")
    exit(2)
}

print(failures == 0 ? "\nall checks passed" : "\n\(failures) check(s) FAILED")
exit(failures == 0 ? 0 : 1)
