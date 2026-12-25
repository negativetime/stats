// swift-tools-version:5.9
//
// Not how the app is built: that is Stats.xcodeproj. This package holds only the process
// list (Kit/processes), which stands on its own, so that `swift test` at the repo root runs
// its tests without starting the app, and `swift run ProcessesPreview` draws its window to
// a picture or samples the real system from a terminal.

import PackageDescription

let package = Package(
    name: "StatsProcesses",
    platforms: [.macOS(.v12)],
    targets: [
        .target(name: "Kit", path: "Kit/processes"),
        .executableTarget(name: "ProcessesPreview", dependencies: ["Kit"], path: "Tests/processes-preview"),
        // mutants.json is for revert-proof: each entry breaks one rule and a test must go red.
        .testTarget(name: "ProcessTests", dependencies: ["Kit"], path: "Tests/processes", exclude: ["mutants.json"])
    ]
)
