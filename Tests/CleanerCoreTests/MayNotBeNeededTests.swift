import Foundation
import Testing
@testable import CleanerCore

@Suite struct MayNotBeNeededTests {
    let day: TimeInterval = 86_400

    // MARK: Test simulator clones

    @Test func testClonesAreDeletedWithSimctlFromTheirOwnSet() throws {
        let home = try TestHome()
        try home.file("Library/Developer/XCTestDevices/AAA/data/app.db", bytes: 1_000_000)
        try home.file("Library/Developer/XCTestDevices/BBB/data/app.db", bytes: 1_000_000)
        let context = ScanContext(home: home.url, projectLocations: [], runsSystemCommands: false)

        let item = try #require(XcodeScanner.testClonesItem(context))
        let set = home.path("Library/Developer/XCTestDevices").path
        #expect(item.action == .command(executable: "/usr/bin/xcrun", arguments: ["simctl", "--set", set, "delete", "all"]))
        #expect(item.safety == .safe)
        #expect(item.detail == "2 clones from parallel test runs")
        #expect(item.mayNotBeNeeded == "left over from test runs")
        #expect(item.size >= 2_000_000)
    }

    @Test func noTestClonesNoItem() throws {
        let home = try TestHome()
        let context = ScanContext(home: home.url, projectLocations: [], runsSystemCommands: false)
        #expect(XcodeScanner.testClonesItem(context) == nil)
    }

    // MARK: Simulators you stopped using

    @Test func simulatorsUnusedForThreeMonthsAreOffered() throws {
        let now = Date()
        let old = SimulatorDevice(udid: "OLD", name: "iPhone 15", isAvailable: true, runtimeIdentifier: "iOS-17-5", state: "Shutdown", lastUsed: now - 120 * day)
        let recent = SimulatorDevice(udid: "NEW", name: "iPhone 17", isAvailable: true, runtimeIdentifier: "iOS-27-0", state: "Shutdown", lastUsed: now - 10 * day)
        let neverOpened = SimulatorDevice(udid: "NIL", name: "iPad mini", isAvailable: true, runtimeIdentifier: "iOS-27-0", state: "Shutdown")
        var booted = old
        booted.udid = "RUN"
        booted.state = "Booted"
        var unavailable = old
        unavailable.udid = "GONE"
        unavailable.isAvailable = false

        let unused = XcodeScanner.unusedSimulators([recent, booted, old, neverOpened, unavailable], now: now)
        #expect(unused.map(\.udid) == ["OLD"])

        let home = try TestHome()
        try home.file("Library/Developer/CoreSimulator/Devices/OLD/data/x", bytes: 1_000_000)
        let context = ScanContext(home: home.url, projectLocations: [], runsSystemCommands: false)
        let item = try #require(XcodeScanner.unusedSimulatorsItem(unused, context: context))
        #expect(item.action == .command(executable: "/usr/bin/xcrun", arguments: ["simctl", "delete", "OLD"]))
        #expect(item.safety == .review)
        #expect(item.costLevel == .dataLoss)
        #expect(item.detail == "iPhone 15")
        #expect(item.mayNotBeNeeded == "not opened in 3 months")
        #expect(XcodeScanner.unusedSimulatorsItem([], context: context) == nil)
    }

    // MARK: Captures

    func git(_ dir: URL, _ arguments: [String]) throws {
        let output = try CommandRunner.run("/usr/bin/git", ["-C", dir.path] + arguments)
        #expect(output.status == 0, "git \(arguments.joined(separator: " ")): \(output.stderr)")
    }

    /// A file of `bytes` changed `age` ago.
    func file(_ relative: String, in home: TestHome, bytes: Int = 1_000_000, age: TimeInterval) throws {
        let url = try home.file(relative, bytes: bytes)
        try FileManager.default.setAttributes([.modificationDate: Date() - age], ofItemAtPath: url.path)
    }

    @Test func findsOlderCapturePassesAndUntouchedRendersThatGitIgnores() throws {
        let home = try TestHome()
        let repo = try home.folder("dev/game")
        try home.file("dev/game/.gitignore", contents: "captures/\nout/\nrenders/\nlogs/\nnode_modules/\n")
        try home.file("dev/game/package.json", contents: "{}")
        try git(repo, ["init", "-q", "-b", "main"])

        // A series: pass1 is older than pass2, which is still being worked on.
        try file("dev/game/captures/pass1/take.avi", in: home, bytes: 2_000_000, age: 2 * day)
        try file("dev/game/captures/pass2/take.avi", in: home, bytes: 2_000_000, age: 0)
        // Frames nobody touched for two months.
        try file("dev/game/out/frame-001.png", in: home, age: 60 * day)
        try file("dev/game/out/frame-002.png", in: home, age: 60 * day)
        try file("dev/game/out/frame-003.png", in: home, age: 60 * day)
        // Recent renders, old logs that aren't media, and dependencies: none of them are listed.
        try file("dev/game/renders/final.mov", in: home, bytes: 3_000_000, age: 0)
        try file("dev/game/logs/run.log", in: home, bytes: 3_000_000, age: 60 * day)
        try file("dev/game/node_modules/pkg/logo.png", in: home, bytes: 3_000_000, age: 60 * day)

        let repositories = CaptureFolders.repositories(holding: [repo], home: home.url)
        #expect(repositories.map(\.path) == [repo.standardizedFileURL.path])
        let captures = CaptureFolders.find(inRepositories: repositories, minimumSize: 2_000_000, seriesMemberSize: 1_000_000)
        let byName = Dictionary(uniqueKeysWithValues: captures.map { ($0.url.lastPathComponent, $0) })
        #expect(Set(byName.keys) == ["pass1", "out"])
        #expect(byName["pass1"]?.mayNotBeNeeded() == "a newer capture, pass2, is next to it")
        #expect(byName["out"]?.mediaFiles == 3)
        #expect(byName["out"]?.mayNotBeNeeded()?.hasPrefix("unchanged since ") == true)

        let out = try #require(byName["out"])
        let context = ScanContext(home: home.url, projectLocations: [home.path("dev")], runsSystemCommands: true)
        let item = LargeFilesScanner().captureItem(out, context: context)
        #expect(item.safety == .personal)
        #expect(item.action == .moveToTrash([out.url]))
        #expect(item.detail == "Captures · ~/dev/game")
        #expect(item.mayNotBeNeeded == out.mayNotBeNeeded())
    }

    @Test func aFolderThatIsMostlyNotMediaIsNoCapture() throws {
        let home = try TestHome()
        try file("dev/x/exports/data.bin", in: home, bytes: 4_000_000, age: 60 * day)
        try file("dev/x/exports/thumb.png", in: home, bytes: 100_000, age: 60 * day)
        #expect(CaptureFolders.captures(in: home.path("dev/x/exports"), minimumSize: 1_000_000, seriesMemberSize: 1_000_000).isEmpty)
    }
}
