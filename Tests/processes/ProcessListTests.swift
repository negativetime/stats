//
//  ProcessListTests.swift
//  Tests
//
//  The process list's logic. Runs two ways: in the Tests target of Stats.xcodeproj, and by
//  `swift test` at the repo root, which needs no app.
//
//  The fixture rows are real rows of `top -l` from macOS 27.3 with the user name changed.
//  To run the parser over a whole capture of your own:
//    STATS_TOP_CORPUS=/path/to/capture.txt swift test --filter Corpus
//

import XCTest
import AppKit
import Kit

private let columns = "PID    PPID  USER                  %CPU MEM    #TH    STATE    TIME     COMMAND         "

private func header(_ total: Int) -> [String] {
    return [
        "Processes: \(total) total, 4 running, 25 stuck, 1300 sleeping, 7950 threads ",
        "2026/12/25 13:48:00",
        "Load Avg: 14.77, 16.19, 14.47 ",
        "CPU usage: 39.45% user, 23.32% sys, 37.21% idle ",
        "SharedLibs: 1444M resident, 164M data, 151M linkedit.",
        "MemRegions: 1133328 total, 21G resident, 359M private, 6099M shared.",
        "PhysMem: 63G used (9412M wired, 15G compressor), 262M unused.",
        "VM: 662T vsize, 57G framework vsize, 14503(0) swapins, 93624(0) swapouts.",
        "Networks: packets: 92899538/106G in, 61178442/57G out.",
        "Disks: 159713993/3575G read, 110174286/2338G written.",
        "",
        columns
    ]
}

private let rows = [
    "26927  2502  josh                  89.2 1366M+ 41/1   running  29:31:41 cpptools        ",
    "1080   1     josh                  43.1 27M-   9      sleeping 46:31.69 cloudd          ",
    "0      0     root                  41.5 34M+   945/18 running  06:47:29 kernel_task     ",
    "680    1     _windowserver         22.1 796M+  25     sleeping 03:56:13 WindowServer    ",
    "941    1     _mds_stores           18.3 60M-   12     sleeping 93:02.66 mds_stores      ",
    "78204  1     josh                  11.7 902M+  25     stuck    01:49:15 bun             ",
    "7041   1     root                  9.0  2080K+ 4      sleeping 01:37.40 sysmond         ",
    "2564   1486  josh                  7.0  2909M+ 26     sleeping 44:44.88 Code Helper (Ren",
    "29907  1     josh                  0.4  45M+   13     sleeping 00:01.03 Disk Utility    ",
    "98259  1     josh                  0.0  8960K  6      sleeping 00:03.20 CommCenter      ",
    "21384  21103 josh                  0.0  6513K  13     sleeping 00:00.04 Google Chrome He",
    "1      0     root                  0.0  21M    4      sleeping 12:07.11 launchd         "
]

private func frames(_ lines: [String]) -> (frames: [TopFrame], parser: TopFrameParser) {
    var parser = TopFrameParser()
    var result: [TopFrame] = []
    for line in lines {
        if let frame = parser.consume(line: line) { result.append(frame) }
    }
    return (result, parser)
}

/// A test stops at its first failed check. Several tests read `samples[3]` right after
/// checking the count: with a rule broken on purpose (Tests/processes/mutants.json) the count
/// is wrong, and carrying on would crash the whole run where it should report one failure.
class StopAtFirstFailure: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }
}

final class TopParserTests: StopAtFirstFailure {
    func testReadsEveryColumnOfARealFrame() throws {
        let lines = header(rows.count) + rows + [""] + header(rows.count) + rows
        let second = try XCTUnwrap(frames(lines).frames.last)

        XCTAssertEqual(second.index, 1)
        XCTAssertEqual(second.samples.count, rows.count)
        XCTAssertEqual(second.unparsed, 0)
        XCTAssertEqual(second.expected, rows.count)

        let cpptools = second.samples[0]
        XCTAssertEqual(cpptools, TopSample(pid: 26927, ppid: 2502, user: "josh", cpu: 89.2, memory: 1366 << 20, threads: 41, state: "running", cpuTime: 29 * 3600 + 31 * 60 + 41, command: "cpptools"))

        let kernel = second.samples[2]
        XCTAssertEqual(kernel.pid, 0)
        XCTAssertEqual(kernel.user, "root")
        XCTAssertEqual(kernel.threads, 945)
        XCTAssertEqual(kernel.cpuTime, 6 * 3600 + 47 * 60 + 29)

        XCTAssertEqual(second.samples[3].user, "_windowserver")
        XCTAssertEqual(second.samples[3].memory, 796 << 20)
        XCTAssertEqual(second.samples[4].cpuTime ?? 0, 93 * 60 + 2.66, accuracy: 0.001)
        XCTAssertEqual(second.samples[6].memory, 2080 << 10)
        XCTAssertEqual(second.samples[9].memory, 8960 << 10)
        XCTAssertEqual(second.samples[9].cpuTime ?? 0, 3.2, accuracy: 0.001)
    }

    func testNameWithSpacesStaysWhole() throws {
        let second = try XCTUnwrap(frames(header(rows.count) + rows + header(rows.count) + rows).frames.last)
        XCTAssertEqual(second.samples.count, rows.count)
        XCTAssertEqual(second.samples[7].command, "Code Helper (Ren")
        XCTAssertEqual(second.samples[8].command, "Disk Utility")
        XCTAssertEqual(second.samples[10].command, "Google Chrome He")
    }

    func testFirstFrameHasNoCPU() {
        let result = frames(header(rows.count) + rows + header(rows.count) + rows).frames
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(result[0].samples.allSatisfy { $0.cpu == nil }, "top's first frame prints 0.0 for everything: it has measured nothing yet")
        XCTAssertEqual(result[1].samples.first?.cpu, 89.2)
    }

    func testFrameIsHandedBackOnItsLastRow() {
        var parser = TopFrameParser()
        var closedAt: Int?
        let lines = header(rows.count) + rows
        for (i, line) in lines.enumerated() where parser.consume(line: line) != nil {
            closedAt = i
        }
        XCTAssertEqual(closedAt, lines.count - 1, "the frame must not wait for the next frame's header")
    }

    func testShortFrameIsClosedByTheNextHeader() {
        // The header promises 12 rows and only 3 arrive.
        let lines = header(12) + Array(rows.prefix(3)) + header(rows.count) + rows
        let result = frames(lines).frames
        XCTAssertEqual(result.map { $0.samples.count }, [3, rows.count])
        XCTAssertEqual(result.map { $0.index }, [0, 1])
    }

    func testFinishHandsBackAnOpenFrame() {
        var parser = TopFrameParser()
        (header(12) + Array(rows.prefix(5))).forEach { XCTAssertNil(parser.consume(line: $0)) }
        XCTAssertEqual(parser.finish()?.samples.count, 5)
        XCTAssertNil(parser.finish(), "a frame is handed back once")
    }

    func testUnknownColumnsAreNeverGuessedAt() {
        var lines = header(2)
        lines[lines.count - 1] = "PID    COMMAND          %CPU TIME     #TH    MEM   "
        lines += ["680    WindowServer     22.1 03:56:13 25     796M+ ", "1      launchd          0.0  12:07.11 4      21M   "]
        let result = frames(lines)
        XCTAssertTrue(result.parser.formatMismatch)
        XCTAssertEqual(result.frames.first?.samples.count, 0)
        XCTAssertEqual(result.frames.first?.unparsed, 2)
    }

    func testAColumnLineThatMatchesClearsTheMismatch() {
        var bad = header(1)
        bad[bad.count - 1] = "PID    COMMAND"
        let result = frames(bad + ["680    WindowServer"] + header(rows.count) + rows)
        XCTAssertFalse(result.parser.formatMismatch)
        XCTAssertEqual(result.frames.last?.samples.count, rows.count)
    }

    func testBadRowIsCountedNotDropped() {
        let lines = header(3) + [rows[0], "garbage that is not a row", rows[1]]
        let frame = frames(lines).frames.first
        XCTAssertEqual(frame?.samples.map { $0.pid }, [26927, 1080])
        XCTAssertEqual(frame?.unparsed, 1)
    }

    func testFieldsTopMayPrintDifferently() {
        let lines = header(4) + header(4) + [
            "501*   1     josh                  1.5  12G    3      sleeping 00:00.10 marked pid      ",
            "502    1     josh                  2.5  0B     1/1    running  00:00.00 no memory       ",
            "503    1     josh                  N/A  N/A    N/A    zombie   N/A      odd fields      ",
            "504    1     josh                  0.1  512    2      sleeping 100:00:00 "
        ]
        let frame = frames(lines).frames.last
        XCTAssertEqual(frame?.samples.map { $0.pid }, [501, 502, 503, 504])
        XCTAssertEqual(frame?.samples[0].memory, 12 << 30)
        XCTAssertEqual(frame?.samples[1].memory, 0)
        XCTAssertNil(frame?.samples[2].cpu)
        XCTAssertNil(frame?.samples[2].memory)
        XCTAssertNil(frame?.samples[2].threads)
        XCTAssertNil(frame?.samples[2].cpuTime)
        XCTAssertEqual(frame?.samples[3].memory, 512)
        XCTAssertEqual(frame?.samples[3].cpuTime, 360_000)
        XCTAssertEqual(frame?.samples[3].command, "")
    }
}

final class LineSplitterTests: StopAtFirstFailure {
    func testLineCutAcrossChunksArrivesWhole() {
        var splitter = LineSplitter()
        XCTAssertEqual(splitter.append(Data("first\nsec".utf8)), ["first"])
        XCTAssertEqual(splitter.append(Data("ond\nthi".utf8)), ["second"])
        XCTAssertEqual(splitter.append(Data("rd\n".utf8)), ["third"])
        XCTAssertEqual(splitter.append(Data()), [])
    }

    func testCharacterCutAcrossChunksIsNotBroken() {
        let bytes = Array("café au lait\n".utf8)
        let cut = bytes.firstIndex(of: 0xC3)! + 1    // between the two bytes of "é"
        var splitter = LineSplitter()
        XCTAssertEqual(splitter.append(Data(bytes[..<cut])), [])
        XCTAssertEqual(splitter.append(Data(bytes[cut...])), ["café au lait"])
    }

    func testManyLinesInOneChunk() {
        var splitter = LineSplitter()
        XCTAssertEqual(splitter.append(Data("a\n\nb\nrest".utf8)), ["a", "", "b"])
        XCTAssertEqual(splitter.append(Data("\n".utf8)), ["rest"])
    }
}

private func native(_ pid: Int, start: Int64 = 1, comm: String = "proc", user: String = "josh", uid: UInt32 = 501, isApp: Bool = false, cpuNanos: UInt64? = nil, footprint: UInt64 = 0, threads: Int? = 1, diskRead: UInt64 = 0, diskWritten: UInt64 = 0) -> NativeProcess {
    return NativeProcess(
        identity: ProcessIdentity(pid: pid, startMicros: start),
        ppid: 1,
        uid: uid,
        user: user,
        comm: comm,
        name: comm,
        path: nil,
        isApp: isApp,
        usage: cpuNanos.map { NativeProcess.Usage(footprint: footprint, cpuNanos: $0, threads: threads, diskRead: diskRead, diskWritten: diskWritten) }
    )
}

private func top(_ samples: TopSample...) -> TopFrame {
    return TopFrame(index: 1, samples: samples)
}

private func sample(_ pid: Int, command: String, cpu: Double? = 22.1, memory: UInt64? = 796 << 20) -> TopSample {
    return TopSample(pid: pid, ppid: 1, user: "root", cpu: cpu, memory: memory, threads: 25, state: "sleeping", cpuTime: 100, command: command)
}

final class ProcessMergerTests: StopAtFirstFailure {
    func testCPUIsTheShareOfOneCoreUsedSinceTheLastSample() {
        var merger = ProcessMerger()
        let first = merger.merge([native(10, cpuNanos: 1_000_000_000)], at: 100, top: nil)
        XCTAssertNil(first[0].cpu, "one sample is not a rate")

        let second = merger.merge([native(10, cpuNanos: 2_000_000_000, footprint: 5 << 20, threads: 7)], at: 102, top: nil)
        XCTAssertEqual(second[0].cpu ?? -1, 50, accuracy: 0.0001, "1 s of CPU in 2 s of clock is half a core")
        XCTAssertEqual(second[0].memory, 5 << 20)
        XCTAssertTrue(second[0].memoryIsExact)
        XCTAssertEqual(second[0].threads, 7)
        XCTAssertEqual(second[0].cpuTime, 2)
    }

    func testEightBusyThreadsReadEightHundredPercent() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, cpuNanos: 0)], at: 0, top: nil)
        let entries = merger.merge([native(10, cpuNanos: 16_000_000_000)], at: 2, top: nil)
        XCTAssertEqual(entries[0].cpu ?? -1, 800, accuracy: 0.0001)
    }

    func testANewProcessOnAnOldPidDoesNotInheritItsCounter() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, start: 1, cpuNanos: 9_000_000_000)], at: 100, top: nil)
        // Same pid, later start time: a different process, with a small counter of its own.
        let entries = merger.merge([native(10, start: 2, cpuNanos: 9_500_000_000)], at: 102, top: nil)
        XCTAssertNil(entries[0].cpu)
    }

    func testCounterThatWentBackwardsGivesNoRate() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, cpuNanos: 5_000_000_000)], at: 100, top: nil)
        XCTAssertNil(merger.merge([native(10, cpuNanos: 4_000_000_000)], at: 102, top: nil)[0].cpu)
    }

    func testAProcessThatLeftAndCameBackStartsOver() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, cpuNanos: 1_000_000_000)], at: 100, top: nil)
        _ = merger.merge([], at: 102, top: nil)
        let entries = merger.merge([native(10, cpuNanos: 3_000_000_000)], at: 104, top: nil)
        XCTAssertNil(entries[0].cpu, "its old counter was measured over a gap it was not seen in")
    }

    func testTopFillsInAProcessThisUserMayNotRead() {
        var merger = ProcessMerger()
        let entries = merger.merge([native(680, comm: "WindowServer", user: "_windowserver")], at: 100, top: top(sample(680, command: "WindowServer")))
        XCTAssertEqual(entries[0].cpu, 22.1)
        XCTAssertEqual(entries[0].memory, 796 << 20)
        XCTAssertFalse(entries[0].memoryIsExact, "top rounds, and the row must say so")
        XCTAssertEqual(entries[0].threads, 25)
        XCTAssertEqual(entries[0].cpuTime, 100)
    }

    func testTopNeverOverridesAnExactReading() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, comm: "bun", cpuNanos: 0)], at: 0, top: nil)
        let entries = merger.merge([native(10, comm: "bun", cpuNanos: 1_000_000_000, footprint: 123)], at: 1, top: top(sample(10, command: "bun", cpu: 7, memory: 999)))
        XCTAssertEqual(entries[0].cpu ?? -1, 100, accuracy: 0.0001)
        XCTAssertEqual(entries[0].memory, 123)
    }

    func testTopRowForAnotherProcessOnTheSamePidIsIgnored() {
        var merger = ProcessMerger()
        let entries = merger.merge([native(680, comm: "sshd", user: "root")], at: 100, top: top(sample(680, command: "WindowServer")))
        XCTAssertNil(entries[0].cpu)
        XCTAssertNil(entries[0].memory)
    }

    func testNamesCutAtSixteenCharactersStillMatch() {
        var merger = ProcessMerger()
        let entries = merger.merge([native(5, comm: "com.apple.WebKit", user: "root")], at: 100, top: top(sample(5, command: "com.apple.WebKit")))
        XCTAssertEqual(entries[0].cpu, 22.1)

        let shorter = merger.merge([native(6, comm: "Code Helper (Renderer)", user: "root")], at: 102, top: top(sample(6, command: "Code Helper (Ren")))
        XCTAssertEqual(shorter[0].cpu, 22.1)
    }

    func testDiskRateIsBytesPerSecondSinceTheLastSample() {
        var merger = ProcessMerger()
        let first = merger.merge([native(10, cpuNanos: 0, diskRead: 5 << 20, diskWritten: 7 << 20)], at: 100, top: nil)
        XCTAssertNil(first[0].diskReadRate, "one sample is not a rate")
        XCTAssertNil(first[0].diskRate)

        // 1 MB read and 3 MB written in 2 s.
        let second = merger.merge([native(10, cpuNanos: 0, diskRead: 6 << 20, diskWritten: 10 << 20)], at: 102, top: nil)
        XCTAssertEqual(second[0].diskReadRate ?? -1, Double(1 << 19), accuracy: 0.001)
        XCTAssertEqual(second[0].diskWriteRate ?? -1, Double(3 << 19), accuracy: 0.001)
        XCTAssertEqual(second[0].diskRate ?? -1, Double(2 << 20), accuracy: 0.001, "the column shows read and written together")
    }

    func testAQuietProcessReadsZeroNotUnknown() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, cpuNanos: 0, diskRead: 9, diskWritten: 9)], at: 100, top: nil)
        XCTAssertEqual(merger.merge([native(10, cpuNanos: 0, diskRead: 9, diskWritten: 9)], at: 102, top: nil)[0].diskRate, 0)
    }

    func testANewProcessOnAnOldPidStartsItsDiskRateOver() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, start: 1, cpuNanos: 0, diskRead: 1 << 30, diskWritten: 0)], at: 100, top: nil)
        let entries = merger.merge([native(10, start: 2, cpuNanos: 0, diskRead: (1 << 30) + (1 << 20), diskWritten: 0)], at: 102, top: nil)
        XCTAssertNil(entries[0].diskRate, "another process's counter says nothing about this one")
    }

    func testDiskCounterThatWentBackwardsGivesNoRate() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, cpuNanos: 0, diskRead: 500, diskWritten: 500)], at: 100, top: nil)
        let entries = merger.merge([native(10, cpuNanos: 0, diskRead: 400, diskWritten: 600)], at: 102, top: nil)
        XCTAssertNil(entries[0].diskReadRate)
        XCTAssertNil(entries[0].diskRate, "half a reading is not shown as the whole")
        XCTAssertEqual(entries[0].diskWriteRate ?? -1, 50, accuracy: 0.001)
    }

    func testTopGivesNoDiskFigures() {
        var merger = ProcessMerger()
        _ = merger.merge([native(680, comm: "WindowServer", user: "_windowserver")], at: 100, top: top(sample(680, command: "WindowServer")))
        let entries = merger.merge([native(680, comm: "WindowServer", user: "_windowserver")], at: 102, top: top(sample(680, command: "WindowServer")))
        XCTAssertNotNil(entries[0].cpu, "top fills in the CPU")
        XCTAssertNil(entries[0].diskRate, "but top has no disk column, and nothing is made up")
    }

    func testNetworkRateIsBytesPerSecondSinceTheLastSample() {
        var merger = ProcessMerger()
        let first = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 100, top: nil, network: [10: NettopRow(name: "curl", bytesIn: 1000, bytesOut: 100)])
        XCTAssertNil(first[0].networkRate, "one sample is not a rate")
        let second = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 102, top: nil, network: [10: NettopRow(name: "curl", bytesIn: 21_000, bytesOut: 4_100)])
        XCTAssertEqual(second[0].networkInRate ?? -1, 10_000, accuracy: 0.001)
        XCTAssertEqual(second[0].networkOutRate ?? -1, 2_000, accuracy: 0.001)
        XCTAssertEqual(second[0].networkRate ?? -1, 12_000, accuracy: 0.001, "the column shows received and sent together")
    }

    func testAFirstNetworkReadingIsNotARate() {
        // nettop gave nothing last time (it failed or timed out), so there is no earlier count:
        // dividing the process's whole total by two seconds would show a spike that never was.
        var merger = ProcessMerger()
        _ = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 100, top: nil, network: nil)
        let entries = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 102, top: nil, network: [10: NettopRow(name: "curl", bytesIn: 1 << 30, bytesOut: 1 << 20)])
        XCTAssertNil(entries[0].networkInRate)
        XCTAssertNil(entries[0].networkRate)
    }

    func testAProcessNettopDoesNotListHasNoTraffic() {
        var merger = ProcessMerger()
        let entries = merger.merge([native(10, cpuNanos: 0)], at: 100, top: nil, network: [:])
        XCTAssertEqual(entries[0].networkRate, 0, "nettop lists every process with a socket; one it leaves out has none")
    }

    func testWithoutANettopSampleThereIsNoFigure() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 100, top: nil, network: [10: NettopRow(name: "curl", bytesIn: 0, bytesOut: 0)])
        XCTAssertNil(merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 102, top: nil, network: nil)[0].networkRate)
    }

    func testOtherUsersProcessesGetNetworkFigures() {
        // nettop reports every user's processes, unlike the disk counters.
        var merger = ProcessMerger()
        _ = merger.merge([native(300, comm: "mDNSResponder", user: "_mdnsresponder", uid: 65)], at: 100, top: nil, network: [300: NettopRow(name: "mDNSResponder", bytesIn: 500, bytesOut: 500)])
        let entries = merger.merge([native(300, comm: "mDNSResponder", user: "_mdnsresponder", uid: 65)], at: 102, top: nil, network: [300: NettopRow(name: "mDNSResponder", bytesIn: 900, bytesOut: 700)])
        XCTAssertEqual(entries[0].networkRate ?? -1, 300, accuracy: 0.001)
        XCTAssertNil(entries[0].diskRate)
    }

    func testANewProcessOnAnOldPidStartsItsNetworkRateOver() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, start: 1, comm: "curl", cpuNanos: 0)], at: 100, top: nil, network: [10: NettopRow(name: "curl", bytesIn: 1 << 30, bytesOut: 0)])
        let entries = merger.merge([native(10, start: 2, comm: "curl", cpuNanos: 0)], at: 102, top: nil, network: [10: NettopRow(name: "curl", bytesIn: (1 << 30) + 10, bytesOut: 0)])
        XCTAssertNil(entries[0].networkRate)
    }

    func testANettopRowForAnotherProgramOnThePidIsNotUsed() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 100, top: nil, network: [10: NettopRow(name: "curl", bytesIn: 0, bytesOut: 0)])
        let entries = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 102, top: nil, network: [10: NettopRow(name: "sshd", bytesIn: 5000, bytesOut: 0)])
        XCTAssertNil(entries[0].networkRate, "a row with another program's name is not this process's: no figure rather than a wrong one")
    }

    func testANetworkCounterThatWentDownGivesNoRate() {
        var merger = ProcessMerger()
        _ = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 100, top: nil, network: [10: NettopRow(name: "curl", bytesIn: 500, bytesOut: 500)])
        let entries = merger.merge([native(10, comm: "curl", cpuNanos: 0)], at: 102, top: nil, network: [10: NettopRow(name: "curl", bytesIn: 100, bytesOut: 900)])
        XCTAssertNil(entries[0].networkRate)
        XCTAssertEqual(entries[0].networkOutRate ?? -1, 200, accuracy: 0.001)
    }

    func testOwnerAndAppFlagAreCarriedToTheRow() {
        var merger = ProcessMerger()
        let entries = merger.merge([native(10, uid: 501, isApp: true), native(11, user: "root", uid: 0)], at: 100, top: nil)
        XCTAssertEqual(entries.map { $0.uid }, [501, 0])
        XCTAssertEqual(entries.map { $0.isApp }, [true, false])
    }

    func testWithNoTopFrameAnUnreadableProcessHasNoFigures() {
        var merger = ProcessMerger()
        let entries = merger.merge([native(680, comm: "WindowServer", user: "_windowserver")], at: 100, top: nil)
        XCTAssertEqual(entries.count, 1, "it is still listed")
        XCTAssertNil(entries[0].cpu)
        XCTAssertNil(entries[0].memory)
        XCTAssertNil(entries[0].threads)
        XCTAssertNil(entries[0].cpuTime)
    }
}

private func entry(_ pid: Int, _ name: String, user: String = "josh", uid: UInt32 = 501, isApp: Bool = false, cpu: Double? = nil, memory: UInt64? = nil, path: String? = nil, diskRead: Double? = nil, diskWrite: Double? = nil, threads: Int? = nil, exact: Bool = true, responsible: Int? = nil, bundle: String? = nil, ppid: Int = 1, netIn: Double? = nil, netOut: Double? = nil) -> ProcessEntry {
    return ProcessEntry(identity: ProcessIdentity(pid: pid, startMicros: 1), ppid: ppid, uid: uid, user: user, name: name, path: path, isApp: isApp, cpu: cpu, memory: memory, memoryIsExact: exact, threads: threads, cpuTime: nil, diskReadRate: diskRead, diskWriteRate: diskWrite, responsiblePID: responsible, bundlePath: bundle, networkInRate: netIn, networkOutRate: netOut)
}

final class ProcessTableTests: StopAtFirstFailure {
    private let list = [
        entry(30, "Finder", cpu: 1.5, memory: 400),
        entry(10, "kernel_task", user: "root", cpu: nil, memory: nil),
        entry(20, "bun", cpu: 80, memory: 900),
        entry(40, "WindowServer", user: "_windowserver", cpu: 22, memory: 100),
        entry(50, "Café Helper", cpu: 1.5, memory: 300, path: "/Applications/Café.app/Contents/MacOS/Café Helper")
    ]

    private func pids(_ search: String = "", by column: ProcessColumn, ascending: Bool) -> [Int] {
        return ProcessTable.arrange(self.list, search: search, by: column, ascending: ascending).map { $0.pid }
    }

    func testSortsByCPUWithTheBusiestFirst() {
        XCTAssertEqual(self.pids(by: .cpu, ascending: false), [20, 40, 30, 50, 10])
    }

    func testARowWithNoValueGoesLastBothWays() {
        XCTAssertEqual(self.pids(by: .cpu, ascending: true).last, 10)
        XCTAssertEqual(self.pids(by: .cpu, ascending: false).last, 10)
        XCTAssertEqual(self.pids(by: .memory, ascending: true), [40, 50, 30, 20, 10])
    }

    func testEqualRowsKeepPidOrderBothWays() throws {
        // 30 and 50 both use 1.5: their order must not flip with the sort direction.
        let down = self.pids(by: .cpu, ascending: false)
        let up = self.pids(by: .cpu, ascending: true)
        XCTAssertLessThan(try XCTUnwrap(down.firstIndex(of: 30)), try XCTUnwrap(down.firstIndex(of: 50)))
        XCTAssertLessThan(try XCTUnwrap(up.firstIndex(of: 30)), try XCTUnwrap(up.firstIndex(of: 50)))
    }

    func testSortsByDiskWithTheBusiestFirstAndUnknownLast() {
        let list = [entry(1, "a", diskRead: 0, diskWrite: 0), entry(2, "b"), entry(3, "c", diskRead: 100, diskWrite: 900), entry(4, "d", diskRead: 600, diskWrite: 0)]
        XCTAssertEqual(ProcessTable.arrange(list, search: "", by: .disk, ascending: false).map { $0.pid }, [3, 4, 1, 2])
        XCTAssertEqual(ProcessTable.arrange(list, search: "", by: .disk, ascending: true).map { $0.pid }, [1, 4, 3, 2])
    }

    func testSortsByNetworkWithTheBusiestFirstAndUnknownLast() {
        let list = [entry(1, "a", netIn: 0, netOut: 0), entry(2, "b"), entry(3, "c", netIn: 100, netOut: 900), entry(4, "d", netIn: 600, netOut: 0)]
        XCTAssertEqual(ProcessTable.arrange(list, search: "", by: .network, ascending: false).map { $0.pid }, [3, 4, 1, 2])
    }

    func testSortsByNameIgnoringCase() {
        XCTAssertEqual(self.pids(by: .name, ascending: true), [20, 50, 30, 10, 40])
        XCTAssertEqual(self.pids(by: .name, ascending: false), [40, 10, 30, 50, 20])
    }

    func testSortsByPidAsANumber() {
        let mixed = [entry(100, "a"), entry(9, "b"), entry(20, "c")]
        XCTAssertEqual(ProcessTable.arrange(mixed, search: "", by: .pid, ascending: true).map { $0.pid }, [9, 20, 100])
    }

    func testSearchMatchesNameWithoutCaseOrAccents() {
        XCTAssertEqual(self.pids("WINDOW", by: .pid, ascending: true), [40])
        XCTAssertEqual(self.pids("cafe", by: .pid, ascending: true), [50])
    }

    func testSearchMatchesUser() {
        XCTAssertEqual(self.pids("root", by: .pid, ascending: true), [10])
    }

    func testEveryWordMustMatch() {
        XCTAssertEqual(self.pids("josh helper", by: .pid, ascending: true), [50])
        XCTAssertEqual(self.pids("josh nothing", by: .pid, ascending: true), [])
    }

    func testDigitsMatchThePidFromItsStart() {
        XCTAssertEqual(self.pids("4", by: .pid, ascending: true), [40])
        XCTAssertEqual(self.pids("0", by: .pid, ascending: true), [], "10, 20 and 30 end in 0 but do not start with it")
    }

    func testPathIsSearchedOnlyWithASlash() {
        XCTAssertEqual(self.pids("Applications", by: .pid, ascending: true), [], "a plain word would match every app on the Mac")
        XCTAssertEqual(self.pids("/Applications", by: .pid, ascending: true), [50])
    }

    func testBlankSearchShowsEverything() {
        XCTAssertEqual(self.pids("   ", by: .pid, ascending: true), [10, 20, 30, 40, 50])
    }
}

/// Lines as /usr/bin/nettop printed them on macOS 27.3, 2026-12-26: "name.pid,bytes in,bytes out,".
final class NettopParserTests: StopAtFirstFailure {
    private let sample = """
        ,bytes_in,bytes_out,
        launchd.1,0,0,
        syslogd.642,0,1645,
        apsd.650,177595,670453,
        com.apple.WebKit.Networking.3071,9482113,120443,
        Python.48599,0,59768832,
        """

    func testReadsEveryRow() throws {
        let rows = try XCTUnwrap(NettopParser.parse(self.sample))
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows[650], NettopRow(name: "apsd", bytesIn: 177595, bytesOut: 670453))
        XCTAssertEqual(rows[1], NettopRow(name: "launchd", bytesIn: 0, bytesOut: 0))
        XCTAssertEqual(rows[48599]?.bytesOut, 59768832)
    }

    func testANameWithDotsKeepsThemAndThePidIsAfterTheLast() throws {
        let rows = try XCTUnwrap(NettopParser.parse(self.sample))
        XCTAssertEqual(rows[3071]?.name, "com.apple.WebKit.Networking")
    }

    func testANameWithACommaStaysWhole() throws {
        let rows = try XCTUnwrap(NettopParser.parse(",bytes_in,bytes_out,\nOdd, Name.77,5,6,\n"))
        XCTAssertEqual(rows[77], NettopRow(name: "Odd, Name", bytesIn: 5, bytesOut: 6))
    }

    func testABadLineIsSkippedNotGuessed() throws {
        let rows = try XCTUnwrap(NettopParser.parse(",bytes_in,bytes_out,\nno pid here,1,2,\nok.5,x,2,\ngood.9,3,4,\n"))
        XCTAssertEqual(Array(rows.keys), [9])
    }

    func testOtherColumnsMeanTheFormatChanged() {
        XCTAssertNil(NettopParser.parse("time,,interface,state,bytes_in,bytes_out,\nlaunchd.1,x,y,z,0,0,\n"), "never read columns by position from a header it did not ask for")
        XCTAssertNil(NettopParser.parse(""))
    }
}

private func at(_ pid: Int, start: Int64 = 1, cpu: Double?) -> ProcessEntry {
    return ProcessEntry(identity: ProcessIdentity(pid: pid, startMicros: start), ppid: 1, uid: 501, user: "josh", name: "p\(pid)", path: nil, isApp: false, cpu: cpu, memory: nil, memoryIsExact: true, threads: nil, cpuTime: nil)
}

final class ProcessHistoryTests: StopAtFirstFailure {
    func testHistoryKeepsTheLastReadings() {
        var history = ProcessHistory(capacity: 3)
        for value in [1.0, 2, 3, 4, 5] { history.record([at(10, cpu: value)]) }
        XCTAssertEqual(history.cpu(for: ProcessIdentity(pid: 10, startMicros: 1)), [3, 4, 5])
    }

    func testANewProcessOnAnOldPidStartsEmpty() {
        var history = ProcessHistory(capacity: 5)
        history.record([at(10, start: 1, cpu: 50)])
        history.record([at(10, start: 2, cpu: 7)])
        XCTAssertEqual(history.cpu(for: ProcessIdentity(pid: 10, startMicros: 2)), [7])
        XCTAssertEqual(history.cpu(for: ProcessIdentity(pid: 10, startMicros: 1)), [])
    }

    func testAProcessThatIsGoneIsForgotten() {
        // Otherwise every short-lived process the Mac ever ran would stay in memory.
        var history = ProcessHistory(capacity: 5)
        history.record([at(10, cpu: 1), at(11, cpu: 2)])
        history.record([at(11, cpu: 3)])
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.cpu(for: ProcessIdentity(pid: 10, startMicros: 1)), [])
    }

    func testAnUnknownReadingIsAGapNotZero() {
        var history = ProcessHistory(capacity: 5)
        for value in [5.0, nil, 7] { history.record([at(10, cpu: value)]) }
        XCTAssertEqual(history.cpu(for: ProcessIdentity(pid: 10, startMicros: 1)), [5, nil, 7])
    }

    func testAGroupAddsItsMembersAlignedAtTheNewestReading() {
        var history = ProcessHistory(capacity: 5)
        history.record([at(10, cpu: 1)])
        history.record([at(10, cpu: 2)])
        history.record([at(10, cpu: 3), at(11, cpu: 10)])   // 11 started late
        XCTAssertEqual(history.cpu(forGroup: [at(10, cpu: 3), at(11, cpu: 10)]), [1, 2, 13])
    }

    func testAGroupHasAGapOnlyWhereNoMemberIsKnown() {
        var history = ProcessHistory(capacity: 5)
        history.record([at(10, cpu: nil), at(11, cpu: nil)])
        history.record([at(10, cpu: nil), at(11, cpu: 4)])
        XCTAssertEqual(history.cpu(forGroup: [at(10, cpu: nil), at(11, cpu: 4)]), [nil, 4])
    }
}

final class SparklineTests: StopAtFirstFailure {
    func testTheScaleIsOneCoreAtLeast() {
        XCTAssertEqual(Sparkline.ceiling([0.5, 2, nil]), 100, "a quiet process draws near the floor, not as a full-height wiggle")
        XCTAssertEqual(Sparkline.ceiling([]), 100)
    }

    func testABusyProcessKeepsItsShape() {
        XCTAssertEqual(Sparkline.ceiling([300, 650, 400]), 650, "600% is not clipped to the top")
    }

    func testTheNewestReadingIsAtTheRightEdge() throws {
        let lines = Sparkline.lines([10, 20, 30], capacity: 3)
        let points = try XCTUnwrap(lines.first)
        XCTAssertEqual(points.map { $0.x }, [0, 0.5, 1])
        XCTAssertEqual(points.last?.y ?? -1, 0.3, accuracy: 0.0001)
    }

    func testAShortHistoryStartsPartWay() throws {
        let points = try XCTUnwrap(Sparkline.lines([50, 50], capacity: 5).first)
        XCTAssertEqual(points.map { $0.x }, [0.75, 1], "two readings fill the last quarter of the width, not all of it")
    }

    func testAGapBreaksTheLine() {
        let lines = Sparkline.lines([10, nil, 30, 40], capacity: 4)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines.map { $0.count }, [1, 2])
    }

    func testHeightsStayInsideTheCell() {
        let points = Sparkline.lines([650, 100, 0], capacity: 3).flatMap { $0 }
        XCTAssertTrue(points.allSatisfy { $0.y >= 0 && $0.y <= 1 })
        XCTAssertEqual(points.first?.y, 1)
    }

    func testTheTooltipSaysNowAndPeak() {
        XCTAssertEqual(Sparkline.summary([10, nil, 45, 12.3]), "now 12.3%, peak 45.0% over the last minute")
        XCTAssertEqual(Sparkline.summary([nil, nil]), "no readings yet")
    }
}

final class ProcessScopeTests: StopAtFirstFailure {
    private let me: UInt32 = 501
    private let nobody: UInt32 = 4_294_967_294

    private lazy var list = [
        entry(1, "launchd", user: "root", uid: 0),
        entry(680, "WindowServer", user: "_windowserver", uid: 88, cpu: 20),
        entry(700, "last system account", user: "_last", uid: 499),
        entry(710, "runs as nobody", user: "nobody", uid: self.nobody),
        entry(900, "Finder", uid: 501, isApp: true, cpu: 1),
        entry(901, "Code", uid: 501, isApp: true, cpu: 30),
        entry(902, "Code Helper (Renderer)", uid: 501, cpu: 50),
        entry(903, "bun", uid: 501, cpu: 5),
        entry(950, "someone else's shell", user: "guest", uid: 503),
        entry(951, "first ordinary account", user: "admin", uid: 500),
        entry(960, "an installer's service", user: "_BGMXPCHelper", uid: 502)
    ]

    private func pids(_ scope: ProcessScope, search: String = "", by column: ProcessColumn = .pid, ascending: Bool = true) -> [Int] {
        return ProcessTable.arrange(self.list, scope: scope, currentUID: self.me, search: search, by: column, ascending: ascending).map { $0.pid }
    }

    func testAllShowsEverything() {
        XCTAssertEqual(self.pids(.all).count, self.list.count)
    }

    func testMineIsWhatThisUserOwns() {
        XCTAssertEqual(self.pids(.mine), [900, 901, 902, 903])
    }

    func testMineFollowsTheCurrentUser() {
        let guest = ProcessTable.arrange(self.list, scope: .mine, currentUID: 503, search: "", by: .pid, ascending: true)
        XCTAssertEqual(guest.map { $0.pid }, [950])
    }

    func testAppsAreDockAppsOnly() {
        XCTAssertEqual(self.pids(.apps), [900, 901], "a helper inside an app is not an app")
    }

    func testSystemIsTheAccountsMacOSRunsAs() {
        XCTAssertEqual(self.pids(.system), [1, 680, 700, 710, 960])
    }

    func testSystemStopsWhereOrdinaryAccountsStart() {
        // macOS gives people uid 500 and up. Account 499 is the last one it keeps for itself.
        XCTAssertTrue(ProcessScope.system.includes(self.list[2], currentUID: self.me))
        XCTAssertFalse(ProcessScope.system.includes(self.list[9], currentUID: self.me))
    }

    func testNobodyIsASystemAccountDespiteItsHugeUid() {
        XCTAssertTrue(ProcessScope.system.includes(self.list[3], currentUID: self.me))
        XCTAssertFalse(ProcessScope.mine.includes(self.list[3], currentUID: self.me))
    }

    func testAServiceAccountAboveFiveHundredIsSystem() {
        // Real case: Background Music installs _BGMXPCHelper as uid 502, beside the people.
        XCTAssertTrue(ProcessScope.system.includes(self.list[10], currentUID: self.me))
        XCTAssertFalse(ProcessScope.system.includes(self.list[8], currentUID: self.me), "a person in the same uid range is not")
    }

    func testAnotherPersonsProcessIsNeitherMineNorSystem() {
        XCTAssertFalse(self.pids(.mine).contains(950))
        XCTAssertFalse(self.pids(.system).contains(950))
        XCTAssertTrue(self.pids(.all).contains(950))
    }

    func testNoProcessIsBothMineAndSystem() {
        XCTAssertTrue(Set(self.pids(.mine)).isDisjoint(with: self.pids(.system)))
    }

    func testSearchNarrowsInsideTheFilter() {
        XCTAssertEqual(self.pids(.mine, search: "code"), [901, 902])
        XCTAssertEqual(self.pids(.apps, search: "code"), [901])
        XCTAssertEqual(self.pids(.system, search: "code"), [])
    }

    func testSortStillAppliesInsideTheFilter() {
        XCTAssertEqual(self.pids(.mine, by: .cpu, ascending: false), [902, 901, 903, 900])
    }

    func testFilterDefaultsToAll() {
        XCTAssertEqual(ProcessTable.arrange(self.list, search: "", by: .pid, ascending: true).count, self.list.count)
    }
}

private func key(_ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags, type: NSEvent.EventType = .keyDown) -> NSEvent {
    return NSEvent.keyEvent(
        with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
    )!
}

final class QuitShortcutTests: StopAtFirstFailure {
    func testCommandQQuits() {
        XCTAssertTrue(isQuitShortcut(key("q", code: 12, .command)))
    }

    func testCommandQQuitsWithCapsLockOn() {
        // Caps Lock sends a capital Q and sets its own flag: neither may stop the quit.
        XCTAssertTrue(isQuitShortcut(key("Q", code: 12, [.command, .capsLock])))
    }

    func testOtherModifiersDoNotQuit() {
        XCTAssertFalse(isQuitShortcut(key("q", code: 12, [.command, .shift])), "⌘⇧Q is another shortcut")
        XCTAssertFalse(isQuitShortcut(key("q", code: 12, [.command, .option])))
        XCTAssertFalse(isQuitShortcut(key("q", code: 12, [.command, .control])))
        XCTAssertFalse(isQuitShortcut(key("q", code: 12, [])), "Q alone types a Q")
    }

    func testTheLetterCountsNotTheKey() {
        // On a French keyboard the key in Q's place types A, and Q sits where A is (key code 0).
        XCTAssertFalse(isQuitShortcut(key("a", code: 12, .command)))
        XCTAssertTrue(isQuitShortcut(key("q", code: 0, .command)))
    }

    func testOtherLettersAndKeyUpDoNotQuit() {
        XCTAssertFalse(isQuitShortcut(key("w", code: 13, .command)))
        XCTAssertFalse(isQuitShortcut(key("q", code: 12, .command, type: .keyUp)))
        XCTAssertEqual(commandKey(key("W", code: 13, [.command, .capsLock])), "w")
    }
}

/// Shapes seen on the Mac mini 2026-12-26: VS Code's helpers live inside its bundle; Safari's
/// web pages run in a WebKit service (.xpc) that macOS records as Safari's; a shell and an
/// extension run from VS Code are recorded as VS Code's too, but are not its helpers.
final class ProcessGroupingTests: StopAtFirstFailure {
    private let code = "/Applications/Visual Studio Code.app"
    private let safari = "/Applications/Safari.app"
    private let chrome = "/Applications/Google Chrome.app"
    private let xcode = "/Applications/Xcode.app"
    private var chromeHelper: String { self.chrome + "/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Aperitif).app" }
    private var simulator: String { self.xcode + "/Contents/Developer/Applications/Simulator.app" }

    private lazy var list: [ProcessEntry] = [
        entry(1, "launchd", user: "root", uid: 0, exact: false),
        entry(680, "WindowServer", user: "_windowserver", uid: 88, cpu: 22, memory: 700, exact: false),
        entry(100, "Code", isApp: true, cpu: 3, memory: 100, path: code + "/Contents/MacOS/Electron", diskRead: 1, diskWrite: 1, threads: 30, responsible: 100, bundle: code),
        entry(101, "Code Helper (Renderer)", cpu: 40, memory: 500, path: code + "/Contents/Frameworks/Code Helper (Renderer).app/Contents/MacOS/Code Helper (Renderer)", diskRead: 2, diskWrite: 2, threads: 20, responsible: 100, netIn: 1, netOut: 2),
        entry(102, "Code Helper (Plugin)", cpu: 20, memory: 300, path: code + "/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)", diskRead: 0, diskWrite: 4, threads: 10, responsible: 100, netIn: 4, netOut: 0),
        entry(103, "zsh", cpu: 0, memory: 5, path: "/bin/zsh", responsible: 100),
        entry(104, "cpptools", cpu: 90, memory: 900, path: "/Users/josh/.vscode/extensions/ms-vscode.cpptools-1.2/bin/cpptools", responsible: 100),
        entry(200, "Safari", isApp: true, cpu: 1, memory: 200, path: safari + "/Contents/MacOS/Safari", responsible: 200, bundle: safari),
        entry(201, "Safari Web Content", cpu: 10, memory: 400, path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent", responsible: 200),
        entry(300, "Finder", isApp: true, cpu: 2, memory: 300, path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", responsible: 300, bundle: "/System/Library/CoreServices/Finder.app"),
        entry(400, "Dropbox", cpu: 0.5, memory: 150, path: "/Applications/Dropbox.app/Contents/MacOS/Dropbox", responsible: 400, bundle: "/Applications/Dropbox.app"),
        entry(401, "Dropbox Helper", cpu: 0.2, memory: 60, path: "/Applications/Dropbox.app/Contents/Frameworks/Dropbox Helper.app/Contents/MacOS/Dropbox Helper", responsible: 400),
        entry(500, "Updater", cpu: 0.1, memory: 10, path: "/Applications/Gone.app/Contents/MacOS/Updater", responsible: 500),
        // Chrome started by another program: macOS records its helpers against that program.
        entry(600, "Google Chrome", isApp: true, cpu: 0.3, memory: 90, path: chrome + "/Contents/MacOS/Google Chrome", responsible: 950, bundle: chrome),
        entry(601, "Google Chrome Helper", cpu: 0.2, memory: 40, path: chrome + "/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper", responsible: 950),
        // Chrome's helpers are running apps of their own, nested in Chrome's bundle.
        entry(602, "Google Chrome Helper (Aperitif)", cpu: 0.2, memory: 50, path: chromeHelper + "/Contents/MacOS/Google Chrome Helper (Aperitif)", responsible: 950, bundle: chromeHelper, ppid: 600),
        // Its GPU helper calls itself responsible for itself; Chrome is its parent.
        entry(603, "Google Chrome Helper (Aperitif GPU)", cpu: 0.2, memory: 50, path: chrome + "/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Aperitif GPU).app/Contents/MacOS/Google Chrome Helper (Aperitif GPU)", responsible: 603, ppid: 600),
        // Simulator is a Dock app inside Xcode's bundle: it keeps a group of its own.
        entry(800, "Simulator", isApp: true, cpu: 0.1, memory: 100, path: simulator + "/Contents/MacOS/Simulator", responsible: 800, bundle: simulator),
        entry(801, "Simulator Helper", cpu: 0.1, memory: 10, path: simulator + "/Contents/Resources/Simulator Helper", responsible: 800, ppid: 800),
        // A compiler that lives in Xcode's bundle, run from VS Code's terminal.
        entry(700, "Xcode", isApp: true, cpu: 0.4, memory: 800, path: xcode + "/Contents/MacOS/Xcode", responsible: 700, bundle: xcode),
        entry(701, "swift-frontend", cpu: 0.1, memory: 300, path: xcode + "/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend", responsible: 100),
        // Another user's helper inside an app: macOS will not say who started it.
        entry(402, "Dropbox Updater", user: "root", uid: 0, memory: 20, path: "/Applications/Dropbox.app/Contents/Resources/Updater", exact: false)
    ]

    private func tree(scope: ProcessScope = .all, search: String = "", by column: ProcessColumn = .cpu, ascending: Bool = false) -> [ProcessNode] {
        return ProcessTable.arrangeTree(self.list, scope: scope, currentUID: 501, search: search, by: column, ascending: ascending)
    }

    private func group(_ nodes: [ProcessNode], _ head: Int) -> ProcessGroup? {
        for node in nodes { if case .group(let g) = node, g.head.pid == head { return g } }
        return nil
    }

    private func loose(_ nodes: [ProcessNode]) -> [Int] {
        return nodes.compactMap { if case .process(let p) = $0 { return p.pid } else { return nil } }
    }

    func testHelpersInsideTheAppBundleGroupUnderTheApp() throws {
        let g = try XCTUnwrap(self.group(self.tree(), 100))
        XCTAssertEqual(Set(g.members.map { $0.pid }), [100, 101, 102])
    }

    func testAServiceMacOSStartedForTheAppGroupsUnderIt() throws {
        let g = try XCTUnwrap(self.group(self.tree(), 200), "Safari's web pages run in WebKit's service, outside Safari's bundle")
        XCTAssertEqual(Set(g.members.map { $0.pid }), [200, 201])
    }

    func testAProgramRunFromTheAppIsNotItsHelper() {
        // macOS records the shell and the extension as VS Code's, but they are not part of it.
        let rows = self.loose(self.tree())
        XCTAssertTrue(rows.contains(103))
        XCTAssertTrue(rows.contains(104))
    }

    func testAnAppWithNoHelpersIsAPlainRow() {
        XCTAssertNil(self.group(self.tree(), 300))
        XCTAssertTrue(self.loose(self.tree()).contains(300))
    }

    func testAMenuBarAppHeadsAGroupToo() throws {
        let g = try XCTUnwrap(self.group(self.tree(), 400))
        XCTAssertEqual(Set(g.members.map { $0.pid }), [400, 401, 402], "its root updater too: macOS will not say who started another user's process")
    }

    func testAHelperStartedByTheAppsLauncherIsTheAppsToo() throws {
        let g = try XCTUnwrap(self.group(self.tree(), 600), "macOS records Chrome's helpers against whatever started Chrome")
        XCTAssertTrue(g.members.contains { $0.pid == 601 })
    }

    func testAHelperThatIsItselfAnAppGroupsUnderTheOuterApp() throws {
        // Seen 2026-12-26: each Chrome helper headed a group of one, and Chrome's held 2 of 7.
        let g = try XCTUnwrap(self.group(self.tree(), 600))
        XCTAssertTrue(g.members.contains { $0.pid == 602 })
        XCTAssertNil(self.group(self.tree(), 602))
    }

    func testAHelperStartedDirectlyByTheAppIsTheAppsToo() throws {
        let g = try XCTUnwrap(self.group(self.tree(), 600))
        XCTAssertTrue(g.members.contains { $0.pid == 603 }, "it names itself responsible, but Chrome is its parent")
        XCTAssertEqual(Set(g.members.map { $0.pid }), [600, 601, 602, 603])
    }

    func testANestedDockAppHeadsItsOwnGroup() throws {
        let g = try XCTUnwrap(self.group(self.tree(), 800), "Simulator lives inside Xcode but is an app of its own")
        XCTAssertEqual(Set(g.members.map { $0.pid }), [800, 801])
    }

    func testAToolInsideAnAppStartedByAnotherAppIsNotItsHelper() {
        // Xcode's bundle holds the compilers; one run from VS Code's terminal is not Xcode's.
        XCTAssertNil(self.group(self.tree(), 700))
        XCTAssertTrue(self.loose(self.tree()).contains(701))
    }

    func testAHelperWhoseAppIsNotRunningStaysAPlainRow() {
        XCTAssertTrue(self.loose(self.tree()).contains(500))
    }

    func testEveryProcessIsListedExactlyOnce() {
        let pids = self.tree().flatMap { $0.pids }
        XCTAssertEqual(pids.count, self.list.count)
        XCTAssertEqual(Set(pids), Set(self.list.map { $0.pid }))
    }

    func testAGroupShowsTheTotalsOfItsMembers() throws {
        let g = try XCTUnwrap(self.group(self.tree(), 100))
        XCTAssertEqual(g.cpu ?? -1, 63, accuracy: 0.0001)
        XCTAssertEqual(g.memory, 900)
        XCTAssertTrue(g.memoryIsExact)
        XCTAssertEqual(g.threads, 60)
        XCTAssertEqual(g.diskRate ?? -1, 10, accuracy: 0.0001)
        XCTAssertEqual(g.networkRate ?? -1, 7, accuracy: 0.0001, "3 + 4 sent by two helpers; the third shows nothing")
        XCTAssertEqual(g.name, "Code")
        XCTAssertEqual(g.pid, 100, "a group's pid is its app's")
    }

    func testAGroupTotalCountsWhatIsKnown() {
        let partial = ProcessGroup(head: entry(1, "a", cpu: 5, memory: 10, exact: true), members: [entry(1, "a", cpu: 5, memory: 10), entry(2, "b", cpu: nil, memory: 20, exact: false)])
        XCTAssertEqual(partial.cpu, 5)
        XCTAssertEqual(partial.memory, 30)
        XCTAssertFalse(partial.memoryIsExact, "one rounded member makes the total rounded")
        let unknown = ProcessGroup(head: entry(1, "a"), members: [entry(1, "a"), entry(2, "b")])
        XCTAssertNil(unknown.cpu, "nothing known is no figure, not zero")
        XCTAssertNil(unknown.memory)
    }

    func testGroupsSortAmongProcessesByTheirTotals() {
        let order = self.tree().map { $0.pid }
        XCTAssertEqual(Array(order.prefix(4)), [104, 100, 680, 200], "cpptools 90, then VS Code's 63 in all, WindowServer 22, Safari's 11")
    }

    func testMembersAreSortedInsideTheirGroup() throws {
        let g = try XCTUnwrap(self.group(self.tree(), 100))
        XCTAssertEqual(g.members.map { $0.pid }, [101, 102, 100])
        let byName = try XCTUnwrap(self.group(self.tree(by: .name, ascending: true), 100))
        XCTAssertEqual(byName.members.map { $0.pid }, [100, 102, 101])
    }

    func testTheFilterJudgesAGroupByItsApp() throws {
        let apps = self.tree(scope: .apps)
        XCTAssertEqual(Set(apps.map { $0.pid }), [100, 200, 300, 600, 700, 800], "Dock apps; Dropbox lives in the menu bar")
        XCTAssertEqual(try XCTUnwrap(self.group(apps, 100)).members.count, 3, "its helpers come with it")
        XCTAssertTrue(self.tree(scope: .system).allSatisfy { if case .process = $0 { return true } else { return false } })
    }

    func testSearchingForTheAppKeepsTheWholeGroup() throws {
        let g = try XCTUnwrap(self.group(self.tree(search: "safari"), 200))
        XCTAssertEqual(g.members.count, 2)
    }

    func testSearchingForAHelperKeepsOnlyTheMatchingMembers() throws {
        let nodes = self.tree(search: "renderer")
        XCTAssertEqual(nodes.count, 1)
        let g = try XCTUnwrap(self.group(nodes, 100), "the helper is shown inside its app")
        XCTAssertEqual(g.members.map { $0.pid }, [101])
        XCTAssertEqual(g.cpu ?? -1, 40, accuracy: 0.0001, "the total is of what is shown")
    }

    func testSearchMatchingNothingInAGroupDropsIt() {
        XCTAssertNil(self.group(self.tree(search: "zsh"), 100))
        XCTAssertEqual(self.loose(self.tree(search: "zsh")), [103])
    }

    func testUngroupedIsTheFlatList() {
        let flat = ProcessTable.arrangeTree(self.list, grouped: false, scope: .all, currentUID: 501, search: "", by: .cpu, ascending: false)
        XCTAssertEqual(flat.map { $0.pid }, ProcessTable.arrange(self.list, search: "", by: .cpu, ascending: false).map { $0.pid })
    }
}

final class ProcessFormatTests: StopAtFirstFailure {
    func testCPU() {
        XCTAssertEqual(ProcessFormat.cpu(89.24), "89.2")
        XCTAssertEqual(ProcessFormat.cpu(0), "0.0")
        XCTAssertEqual(ProcessFormat.cpu(800), "800.0")
        XCTAssertEqual(ProcessFormat.cpu(nil), "–")
        XCTAssertEqual(ProcessFormat.cpu(.nan), "–")
    }

    func testExactMemoryGetsDecimals() {
        XCTAssertEqual(ProcessFormat.memory(512, exact: true), "512 B")
        XCTAssertEqual(ProcessFormat.memory(960 << 10, exact: true), "960 KB")
        XCTAssertEqual(ProcessFormat.memory(1 << 20, exact: true), "1.0 MB")
        XCTAssertEqual(ProcessFormat.memory(UInt64(128.4 * 1_048_576), exact: true), "128.4 MB")
        XCTAssertEqual(ProcessFormat.memory(UInt64(8.133 * 1_073_741_824), exact: true), "8.13 GB")
        XCTAssertEqual(ProcessFormat.memory(nil, exact: true), "–")
    }

    func testMemoryFromTopKeepsTopsPrecision() {
        XCTAssertEqual(ProcessFormat.memory(2080 << 10, exact: false), "2080 KB")
        XCTAssertEqual(ProcessFormat.memory(796 << 20, exact: false), "796 MB")
        XCTAssertEqual(ProcessFormat.memory(5932 << 20, exact: false), "5932 MB")
        XCTAssertEqual(ProcessFormat.memory(12 << 30, exact: false), "12 GB", "top printed 12G: showing 12.00 GB would claim digits it never had")
        XCTAssertEqual(ProcessFormat.memory(0, exact: false), "0 B")
    }

    func testDiskRate() {
        XCTAssertEqual(ProcessFormat.rate(0), "0 B/s")
        XCTAssertEqual(ProcessFormat.rate(512), "512 B/s")
        XCTAssertEqual(ProcessFormat.rate(1024), "1 KB/s")
        XCTAssertEqual(ProcessFormat.rate(300 * 1024), "300 KB/s")
        XCTAssertEqual(ProcessFormat.rate(74 * 1_048_576), "74.0 MB/s")
        XCTAssertEqual(ProcessFormat.rate(1.5 * 1_073_741_824), "1.50 GB/s")
        XCTAssertEqual(ProcessFormat.rate(nil), "–")
        XCTAssertEqual(ProcessFormat.rate(-5), "–", "a negative rate is a bug, not a figure")
        XCTAssertEqual(ProcessFormat.rate(.infinity), "–")
    }

    func testCPUTime() {
        XCTAssertEqual(ProcessFormat.cpuTime(3.2), "0:03.20")
        XCTAssertEqual(ProcessFormat.cpuTime(93 * 60 + 2.66), "1:33:02")
        XCTAssertEqual(ProcessFormat.cpuTime(59 * 60 + 59.99), "59:59.99")
        XCTAssertEqual(ProcessFormat.cpuTime(106_301), "29:31:41")
        XCTAssertEqual(ProcessFormat.cpuTime(nil), "–")
        XCTAssertEqual(ProcessFormat.cpuTime(-1), "–")
    }
}

final class ProcessNamingTests: StopAtFirstFailure {
    func testHelperGetsTheOuterApp() {
        XCTAssertEqual(
            ProcessNaming.appBundlePath(forExecutable: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Renderer).app/Contents/MacOS/Code Helper (Renderer)"),
            "/Applications/Visual Studio Code.app"
        )
        XCTAssertEqual(ProcessNaming.appBundlePath(forExecutable: "/System/Applications/Utilities/Disk Utility.app/Contents/MacOS/Disk Utility"), "/System/Applications/Utilities/Disk Utility.app")
    }

    func testAppBundlePathsGoInnermostFirst() {
        // Simulator lives inside Xcode: its helpers belong to Simulator before Xcode.
        XCTAssertEqual(
            ProcessNaming.appBundlePaths(forExecutable: "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator"),
            ["/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app", "/Applications/Xcode.app"]
        )
        XCTAssertEqual(ProcessNaming.appBundlePaths(forExecutable: "/usr/libexec/sysmond"), [])
    }

    func testPlainProgramHasNoApp() {
        XCTAssertNil(ProcessNaming.appBundlePath(forExecutable: "/usr/libexec/sysmond"))
        XCTAssertNil(ProcessNaming.appBundlePath(forExecutable: "/Users/josh/my.apparatus/tool"))
    }

    func testNameOrder() {
        XCTAssertEqual(ProcessNaming.displayName(appName: "Visual Studio Code", path: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron", comm: "Electron"), "Visual Studio Code")
        XCTAssertEqual(ProcessNaming.displayName(appName: nil, path: "/usr/libexec/SetStoreUpdateService", comm: "SetStoreUpdateSe"), "SetStoreUpdateService", "the file name is whole, the kernel's name is cut at 16")
        XCTAssertEqual(ProcessNaming.displayName(appName: "", path: nil, comm: "kernel_task"), "kernel_task")
        XCTAssertEqual(ProcessNaming.displayName(appName: nil, path: "", comm: ""), "?")
    }
}

final class CorpusTests: StopAtFirstFailure {
    /// Every row of a real capture must be read, and every frame must hold as many rows as
    /// its header says. Skipped unless STATS_TOP_CORPUS names a capture.
    func testEveryRowOfARealCaptureIsRead() throws {
        guard let path = ProcessInfo.processInfo.environment["STATS_TOP_CORPUS"] else {
            throw XCTSkip("set STATS_TOP_CORPUS to a file holding the output of: top -l 3 -stats \(TopFrameParser.stats)")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))

        var splitter = LineSplitter()
        var parser = TopFrameParser()
        var result: [TopFrame] = []
        // Feed it in awkward chunks, as a pipe would.
        var offset = 0
        while offset < data.count {
            let end = min(offset + 4099, data.count)
            for line in splitter.append(data.subdata(in: offset..<end)) {
                if let frame = parser.consume(line: line) { result.append(frame) }
            }
            offset = end
        }
        if let frame = parser.finish() { result.append(frame) }

        XCTAssertFalse(parser.formatMismatch)
        XCTAssertGreaterThanOrEqual(result.count, 2, "a capture needs two frames or more")
        for frame in result {
            XCTAssertEqual(frame.unparsed, 0, "frame \(frame.index)")
            XCTAssertEqual(frame.samples.count, frame.expected, "frame \(frame.index): rows against the header's total")
            XCTAssertGreaterThan(frame.samples.count, 50)
            XCTAssertTrue(frame.samples.contains { $0.pid == 1 && $0.command == "launchd" })
            XCTAssertTrue(frame.samples.allSatisfy { $0.memory != nil && $0.threads != nil && $0.cpuTime != nil })
            XCTAssertEqual(frame.samples.allSatisfy { $0.cpu == nil }, frame.index == 0)
            XCTAssertEqual(Set(frame.samples.map { $0.pid }).count, frame.samples.count, "a pid appears once per frame")
        }
        print("corpus: \(result.count) frames, \(result.map { $0.samples.count }) rows")
    }
}
