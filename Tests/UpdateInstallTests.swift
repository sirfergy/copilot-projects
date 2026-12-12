import AppKit
import Combine
import SwiftUI
import XCTest
import CopilotProjectsCore
@testable import CopilotProjectsHost

/// What one install meets, in a folder whose path has spaces and a backslash: the installed
/// app with a helper app, the app of the release, stand-ins for the tools, and processes that
/// run as the app's executables. Nothing here is a real app, and nothing outside the folder is touched.
private final class StandIns: @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("update install \\t \(UUID().uuidString)")
    let app: URL
    /// The app as the release's disk image holds it.
    let release: URL
    let folder: URL
    let result: URL
    let tools: URL
    /// A stand-in session server: a process named dtach, which has a child. It is the app's
    /// when its command names a socket in `sessions`.
    let server: URL
    let sessions: URL
    private let lock = NSLock()
    private var called: [[String]] = []
    private var returned: [[String]] = []
    private var started: (helpers: [String], values: [String: String])?
    private(set) var installer: Process?
    /// What hdiutil says when it cannot open the image, and whether the image holds the app.
    var hdiutilFails: String?
    var imageHoldsTheApp = true
    /// Whether the eject is refused or does not come to an end, and whether the one by force after it is refused.
    var ejectIsRefused = false
    var ejectTakesTooLong = false
    var forcedEjectIsRefused = false
    private let helperProgram: String
    /// How a helper app's process is started: one that stops when it is asked to, or, where
    /// the helper's program is a shell, one that does not.
    private var helperArguments: String {
        helperProgram == "/bin/sh" ? "-c 'trap \"\" TERM; while :; do sleep 1; done'" : "300"
    }
    /// Whether starting the installer runs the script, is only written down, or fails.
    var runsTheInstaller = true
    var installerDoesNotStart = false
    /// Called as the installer is started.
    var whenStarted: () -> Void = {}
    /// The process the installer is told is the app, where it is not the one that runs as the app's executable.
    var process: pid_t?

    var main: String { app.appendingPathComponent("Contents/MacOS/sample-app").path }
    var helper: String { app.appendingPathComponent("Contents/Helpers/Sample Helper.app/Contents/MacOS/sample-helper").path }
    var staged: URL { folder.appendingPathComponent("Update.app") }
    var backup: URL { folder.appendingPathComponent("Previous.app") }
    /// The tools that were run, each with its arguments, in order.
    var calls: [[String]] { lock.withLock { called } }
    /// The tools that have returned or thrown, each with its arguments, in the order they did.
    var returns: [[String]] { lock.withLock { returned } }
    /// What the installer was started with, when it has been.
    var launched: (helpers: [String], values: [String: String])? { lock.withLock { started } }

    init(helperProgram: String = "/bin/sleep") throws {
        app = root.appendingPathComponent("Apps folder/Sample App.app")
        release = root.appendingPathComponent("Release/Copilot Projects.app")
        folder = root.appendingPathComponent("stage folder")
        result = root.appendingPathComponent("update-result")
        tools = root.appendingPathComponent("tools")
        server = root.appendingPathComponent("dtach")
        sessions = root.appendingPathComponent("sessions")
        self.helperProgram = helperProgram
        try Self.makeApp(at: app, marker: "old", version: "2026.12.10.1", helperProgram: helperProgram)
        try Self.makeApp(at: release, marker: "new", version: "2026.12.11.2", helperProgram: helperProgram)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: tools.appendingPathComponent("child").path, withDestinationPath: "/bin/sleep")
        try FileManager.default.createSymbolicLink(atPath: server.path, withDestinationPath: "/bin/sh")
        let record = root.path
        let scripts = [
            // The two tools accept a copy only when they are asked as the installer has to ask.
            "codesign": """
            [ "$1 $2 $3 $4 $5" = '--verify --deep --strict -R =identifier "test.sample-app"' ] && exit 0
            echo "stand-in codesign: asked $*"
            exit 1
            """,
            "codesign-bad": "echo 'stand-in codesign: invalid signature'\nexit 1",
            "codesign-loses-the-servers": "kill -KILL $(cat '\(record)/servers')\nsleep 0.3\nexit 0",
            "spctl": """
            [ "$1 $2 $3 $4" = '--assess --type execute --verbose=2' ] || { echo "stand-in spctl: asked $*"; exit 1; }
            echo accepted
            echo 'source=Notarized Developer ID'
            """,
            "spctl-unnotarized": "printf '%s: accepted\\n' \"$5\"\necho 'source=Developer ID'",
            "spctl-rejects": "printf '%s: rejected\\n' \"$5\"\necho 'source=Notarized Developer ID'\nexit 3",
            // Asked for a new instance of the app, as it has to be where another copy runs. What
            // it was given, whether the installer's result was there yet, and the app started
            // as its executable unless the copy says it does not start. A copy whose open
            // fails has started all the same, and its helper app with it.
            "open": """
            [ "$1" = -n ] || { echo "stand-in open: asked $*"; exit 1; }
            shift
            env > '\(record)/open.env'
            printf '%s\\n' "$1" >> '\(record)/opened'
            [ -e '\(result.path)' ] && echo yes >> '\(record)/result-at-open' || echo no >> '\(record)/result-at-open'
            [ -e "$1/Contents/no-start" ] || ( "$1/Contents/MacOS/sample-app" 300 >/dev/null 2>&1 & )
            if [ -e "$1/Contents/open-fails" ]; then
                ( "$1/Contents/Helpers/Sample Helper.app/Contents/MacOS/sample-helper" \(helperArguments) >/dev/null 2>&1 & )
                sleep 0.4; echo 'stand-in open: could not open'; exit 1
            fi
            """,
        ]
        for (name, body) in scripts {
            let tool = tools.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)\n".write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
    }

    /// A stand-in app: its executable is a link to a program that waits, so that a process
    /// can run as it, and `marker` tells one copy from another.
    static func makeApp(
        at url: URL, marker: String, version: String, identifier: String = "test.sample-app",
        repository: String? = "sample/workspace", minimumSystem: String? = nil, helperProgram: String? = "/bin/sleep",
        executable: String = "sample-app"
    ) throws {
        func bundle(_ url: URL, executable: String, program: String, identifier: String, notes: String?) throws {
            let contents = url.appendingPathComponent("Contents")
            for folder in ["MacOS", "Resources"] {
                try FileManager.default.createDirectory(at: contents.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            try FileManager.default.createSymbolicLink(
                atPath: contents.appendingPathComponent("MacOS/\(executable)").path, withDestinationPath: program)
            var info = [
                "CFBundleIdentifier": identifier, "CFBundleExecutable": executable,
                "CFBundleShortVersionString": version, "CFBundleVersion": version,
            ]
            if let minimumSystem { info["LSMinimumSystemVersion"] = minimumSystem }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            if let notes {
                let document: [String: Any] = [
                    "schemaVersion": 1, "repository": notes, "version": version, "build": version,
                    "sourceRevision": String(repeating: "a", count: 40),
                    "markdown": "## Fixes\n\n- A fix", "plainText": "Fixes\n\n- A fix",
                ]
                try JSONSerialization.data(withJSONObject: document)
                    .write(to: contents.appendingPathComponent("Resources/release-notes.json"))
            }
        }
        try bundle(url, executable: executable, program: "/bin/sleep", identifier: identifier, notes: repository)
        try Data(marker.utf8).write(to: url.appendingPathComponent("Contents/which"))
        if let helperProgram {
            try bundle(
                url.appendingPathComponent("Contents/Helpers/Sample Helper.app"), executable: "sample-helper",
                program: helperProgram, identifier: identifier + ".helper", notes: nil)
        }
    }

    /// Which copy is at the installed path.
    var installed: String? {
        try? String(contentsOf: app.appendingPathComponent("Contents/which"), encoding: .utf8)
    }

    /// An installer for these stand-ins. hdiutil and diskutil are played here, by putting
    /// the release's app at the mount point and taking it away; ditto and the script are real.
    func install(
        limits: (quit: Int, helper: Int, settle: Int, start: Int) = (2, 2, 0, 3), codesign: String = "codesign",
        spctl: String = "spctl"
    ) -> UpdateInstall {
        UpdateInstall(
            app: app, process: process ?? pids(of: main).first ?? 0, result: result, sessions: sessions, limits: limits,
            tools: (tools.appendingPathComponent(codesign).path, tools.appendingPathComponent(spctl).path,
                    tools.appendingPathComponent("open").path),
            tool: { [self] path, arguments, values in
                lock.withLock { called.append([path] + arguments) }
                defer { lock.withLock { returned.append([path] + arguments) } }
                switch (path, arguments[0]) {
                case ("/usr/bin/hdiutil", "attach"):
                    if let hdiutilFails { return (1, hdiutilFails) }
                    if imageHoldsTheApp {
                        try FileManager.default.copyItem(
                            at: release, to: URL(fileURLWithPath: arguments.last!).appendingPathComponent("Copilot Projects.app"))
                    }
                    return (0, "")
                case ("/usr/sbin/diskutil", "eject"), ("/usr/bin/hdiutil", "detach"):
                    if path == "/usr/sbin/diskutil", ejectTakesTooLong {
                        throw UpdateFailure("diskutil took too long and was stopped.")
                    }
                    if path == "/usr/sbin/diskutil" ? ejectIsRefused : forcedEjectIsRefused {
                        return (1, "stand-in \(URL(fileURLWithPath: path).lastPathComponent): the volume is in use")
                    }
                    try? FileManager.default.removeItem(
                        at: URL(fileURLWithPath: arguments[1]).appendingPathComponent("Copilot Projects.app"))
                    return (0, "")
                default:
                    return try await UpdateInstall.runTool(path, arguments, values)
                }
            },
            requirement: { "identifier \"test.sample-app\"" },
            folder: { [self] _ in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                return folder
            },
            launch: { [self] script, helpers, values in
                if installerDoesNotStart { throw UpdateFailure("The installer could not be started.") }
                lock.withLock { started = (helpers, values) }
                whenStarted()
                if runsTheInstaller { installer = try UpdateInstall.startDetached(script, helpers, values) }
            })
    }

    /// Starts the helper app's process.
    func runHelper() throws {
        try run(helper, helperArguments)
    }

    /// Starts a process that runs as `path` and is no child of the test's: it is started
    /// in the background of a shell that then ends.
    func run(_ path: String, _ arguments: String = "300") throws {
        let before = pids(of: path).count
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "\"$0\" \(arguments) >/dev/null 2>&1 &", path]
        try shell.run()
        shell.waitUntilExit()
        let limit = Date().addingTimeInterval(5)
        while pids(of: path).count == before, Date() < limit { usleep(20_000) }
    }

    /// The ids of the processes that were started as `path`, or as anything under it.
    func pids(of path: String, orUnderIt: Bool = false) -> [pid_t] {
        let ps = Process()
        let output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axww", "-o", "pid=,comm="]
        ps.standardOutput = output
        try? ps.run()
        let listed = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        ps.waitUntilExit()
        return listed.split(separator: "\n").compactMap { line in
            let line = line.drop { $0 == " " }
            guard let space = line.firstIndex(of: " "), let pid = pid_t(line[..<space]) else { return nil }
            let name = line[line.index(after: space)...]
            return name == path || (orUnderIt && name.hasPrefix(path)) ? pid : nil
        }
    }

    /// What the installer wrote for the app to read.
    var written: [String: String] {
        let text = (try? String(contentsOf: result, encoding: .utf8)) ?? ""
        return Dictionary(uniqueKeysWithValues: text.split(separator: "\n").compactMap { line in
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return pair.count == 2 ? (String(pair[0]), String(pair[1])) : nil
        })
    }

    /// What the stand-in open wrote down, a line each time it was run.
    func record(_ name: String) -> [String] {
        ((try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    func remove() {
        pids(of: root.path, orUnderIt: true).forEach { kill($0, SIGKILL) }
        _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.deletingLastPathComponent().path)
        try? FileManager.default.removeItem(at: root)
    }
}

final class UpdateInstallTests: XCTestCase {
    private var world: StandIns!
    private let github = GitHubStandIn()

    override func setUpWithError() throws {
        world = try StandIns()
        github.answer = { _ in (200, latestRelease()) }
    }

    override func tearDown() {
        world.remove()
    }

    /// The app and, unless it is left out, its helper run; the release is staged, the installer
    /// is started and, unless the app `quits` not, the app ends. Returns when the script has.
    private func install(
        limits: (quit: Int, helper: Int, settle: Int, start: Int) = (2, 2, 0, 3), codesign: String = "codesign",
        spctl: String = "spctl", quits: Bool = true, helperRuns: Bool = true, meanwhile: () async throws -> Void = {}
    ) async throws {
        try world.run(world.main)
        if helperRuns { try world.runHelper() }
        let installer = world.install(limits: limits, codesign: codesign, spctl: spctl)
        let staged = try await installer.stage(sampleUpdate, from: github.check()) {}
        try installer.start(staged)
        if quits { world.pids(of: world.main).forEach { kill($0, SIGTERM) } }
        try await meanwhile()
        let script = try XCTUnwrap(world.installer)
        while script.isRunning { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// The installer left neither the copy it was given nor itself.
    private func assertNothingIsLeft(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.staged.path), "the staged copy", file: file, line: line)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: world.folder.appendingPathComponent("install").path), "the script",
            file: file, line: line)
    }

    // MARK: - the installer, run for real against stand-ins

    func testTheInstallerSwapsTheCopyInOpensItAndLeavesNothing() async throws {
        try await install(limits: (2, 2, 1, 3)) {
            // What reaches the children of an app that quits does not stop the installer. It is
            // sent once the helper app is gone: the script is then past the line that ignores
            // the signals, in its wait before it moves the bundle.
            let limit = Date().addingTimeInterval(5)
            while !self.world.pids(of: self.world.helper).isEmpty, Date() < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            let script = try XCTUnwrap(self.world.installer).processIdentifier
            for signal in [SIGHUP, SIGINT, SIGTERM] { kill(script, signal) }
        }
        XCTAssertEqual(world.written, ["status": "installed", "version": "2026.12.11.2", "lost": "0", "reason": ""])
        XCTAssertEqual(world.installed, "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.app.appendingPathComponent("Update.app").path), "not moved inside")
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path), "its folder is gone, and the previous version with it")
        XCTAssertEqual(world.record("opened"), [world.app.path])
        XCTAssertEqual(world.pids(of: world.main).count, 1, "the new version runs as the installed executable")
        XCTAssertEqual(world.pids(of: world.helper), [], "the helper app was sent TERM and is gone")
        // The app is opened with none of what the installer was given, or of what this test runs with.
        let given = world.record("open.env").compactMap { $0.split(separator: "=").first.map(String.init) }
        XCTAssertEqual(Set(given).intersection(["APP", "MAIN", "RESULT", "REQUIREMENT", "CODESIGN", "XCTestConfigurationFilePath"]), [])
        XCTAssertTrue(given.contains("HOME"))
        XCTAssertEqual(world.record("result-at-open"), ["no"], "a success is written once the new version runs")
    }

    func testAnAppThatDoesNotQuitIsLeftAsItIs() async throws {
        try await install(quits: false)
        XCTAssertEqual(world.written["status"], "failed")
        XCTAssertEqual(world.written["reason"], "Copilot Projects did not quit, so nothing was changed.")
        XCTAssertEqual(world.installed, "old")
        XCTAssertEqual(world.pids(of: world.main).count, 1, "it still runs")
        XCTAssertEqual(world.pids(of: world.helper).count, 1, "and so does its helper app, which was sent nothing")
        XCTAssertEqual(world.record("opened"), [])
        assertNothingIsLeft()
    }

    func testTheResultIsPutInPlaceWholeAndNotWrittenIntoTheFileThatWasThere() async throws {
        // The app may read the result at any moment. A second name for the file that is
        // there stands for a reader that has it open.
        try Data().write(to: world.result)
        let held = world.root.appendingPathComponent("held by a reader")
        try FileManager.default.linkItem(at: world.result, to: held)
        try await install(quits: false)
        XCTAssertEqual(world.written["status"], "failed")
        XCTAssertEqual(try Data(contentsOf: held), Data(), "the file that was there was replaced, not written into")
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.result.path + ".new"))
    }

    func testAHelperAppThatDoesNotStopIsNotKilledAndTheAppIsOpenedAgain() async throws {
        world.remove()
        world = try StandIns(helperProgram: "/bin/sh")
        try await install()
        XCTAssertEqual(world.written["reason"], "A helper app of Copilot Projects did not quit, so nothing was changed.")
        XCTAssertEqual(world.installed, "old")
        XCTAssertEqual(world.pids(of: world.helper).count, 1, "it was sent TERM, never KILL")
        XCTAssertEqual(world.record("opened"), [world.app.path])
        XCTAssertEqual(world.record("result-at-open"), ["yes"], "a failure is written before an app is opened")
        assertNothingIsLeft()
    }

    func testAnAppOrAHelperThatRunsAgainBeforeTheSwapEndsTheInstall() async throws {
        // The app is back while the installer waits before it moves the bundle.
        try await install(limits: (2, 2, 2, 3)) {
            try await Task.sleep(for: .milliseconds(700))
            try self.world.run(self.world.main)
        }
        let again = "Copilot Projects or one of its helper apps started again before the update could be installed, "
            + "so nothing was changed."
        XCTAssertEqual(world.written["reason"], again)
        XCTAssertEqual(world.installed, "old")
        XCTAssertEqual(world.record("opened"), [], "it runs: nothing is opened")
        assertNothingIsLeft()

        // Only a helper is back: the app itself is opened again.
        world.remove()
        world = try StandIns()
        try await install(limits: (2, 2, 2, 3)) {
            try await Task.sleep(for: .milliseconds(700))
            try self.world.run(self.world.helper)
        }
        XCTAssertEqual(world.written["reason"], again)
        XCTAssertEqual(world.installed, "old")
        XCTAssertEqual(world.record("opened"), [world.app.path])
        assertNothingIsLeft()
    }

    func testSomethingWhereThePreviousVersionIsToBeKeptRefusesTheInstallAndTheAppIsOpenedAgain() async throws {
        // A rename onto a folder that exists would move the app into it.
        try FileManager.default.createDirectory(at: world.backup.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try await install()
        XCTAssertEqual(world.written["status"], "failed")
        XCTAssertEqual(world.written["reason"], "The installed app could not be moved aside, so nothing was changed.")
        XCTAssertEqual(world.installed, "old")
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.main), "the app is where it was, whole")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: world.backup.path), ["Contents"], "and not inside what was there")
        XCTAssertEqual(world.record("opened"), [world.app.path])
        XCTAssertEqual(world.pids(of: world.main).count, 1)
        assertNothingIsLeft()
    }

    func testACopyThatFailsItsChecksOnceInstalledIsTakenOutAndThePreviousVersionOpened() async throws {
        // The signature is checked before the app quits and again on what was installed: the
        // stand-in passes the first time and fails the second.
        for tool in ["codesign", "spctl"] {
            // Gatekeeper's words name the copy, whose path has a backslash here: they are given as they are.
            let words = tool == "codesign"
                ? "stand-in codesign: invalid signature" : "\(world.app.path): accepted source=Developer ID"
            let turns = world.root.appendingPathComponent("turns")
            try "#!/bin/sh\necho turn >> '\(turns.path)'\n[ \"$(wc -l < '\(turns.path)')\" -lt 2 ] && exec '\(world.tools.path)/\(tool)' \"$@\"\nexec '\(world.tools.path)/\(tool == "codesign" ? "codesign-bad" : "spctl-unnotarized")' \"$@\"\n"
                .write(to: world.tools.appendingPathComponent("second-\(tool)"), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: world.tools.appendingPathComponent("second-\(tool)").path)
            try await install(codesign: tool == "codesign" ? "second-codesign" : "codesign", spctl: tool == "spctl" ? "second-spctl" : "spctl")
            XCTAssertEqual(
                world.written["reason"],
                "The installed copy did not pass its checks: \(words). The previous version was put back.", tool)
            XCTAssertEqual(world.installed, "old", tool)
            XCTAssertEqual(world.record("opened"), [world.app.path], tool)
            XCTAssertEqual(world.record("result-at-open"), ["yes"], tool)
            XCTAssertEqual(world.pids(of: world.main).count, 1, tool)
            XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path), "\(tool): the folder and the copy are gone")
            world.remove()
            world = try StandIns()
        }
    }

    func testANewVersionThatDoesNotStartOrCannotBeOpenedIsTakenOut() async throws {
        try Data().write(to: world.release.appendingPathComponent("Contents/no-start"))
        try await install()
        XCTAssertEqual(world.written["reason"], "The new version did not start. The previous version was put back.")
        XCTAssertEqual(world.installed, "old")
        XCTAssertEqual(world.record("opened"), [world.app.path, world.app.path], "the new version, then the previous one")
        XCTAssertEqual(world.pids(of: world.main).count, 1)
        assertNothingIsLeft()

        // open fails, though the new version has started: its process is stopped first, which
        // it could not be if it had been given the installer's ignored signals.
        world.remove()
        world = try StandIns()
        try Data().write(to: world.release.appendingPathComponent("Contents/open-fails"))
        try await install()
        XCTAssertEqual(
            world.written["reason"],
            "The new version could not be opened: stand-in open: could not open. The previous version was put back.")
        XCTAssertEqual(world.installed, "old")
        XCTAssertEqual(world.pids(of: world.main).count, 1, "the previous version's, alone")
        XCTAssertEqual(world.pids(of: world.helper), [], "the helper app the new version started was stopped as well")
        assertNothingIsLeft()
    }

    func testAHelperAppTheNewVersionStartedThatDoesNotStopKeepsThePreviousVersionAside() async throws {
        // The bundle a process runs from is not moved: the helper is sent TERM, waited for, and never sent KILL.
        world.remove()
        world = try StandIns(helperProgram: "/bin/sh")
        try Data().write(to: world.release.appendingPathComponent("Contents/open-fails"))
        try await install(helperRuns: false)
        XCTAssertEqual(
            world.written["reason"],
            "The new version could not be opened: stand-in open: could not open. "
                + "The previous version could not be put back; it is kept at \(world.backup.path).")
        XCTAssertEqual(world.pids(of: world.helper).count, 1)
        XCTAssertEqual(world.installed, "new", "what is at the installed path is whole")
        XCTAssertEqual(
            try String(contentsOf: world.backup.appendingPathComponent("Contents/which"), encoding: .utf8), "old")
        XCTAssertEqual(world.record("opened"), [world.app.path], "nothing is opened over a helper that runs")
    }

    func testAPreviousVersionThatCannotBePutBackIsKeptAndNamed() async throws {
        try Data().write(to: world.release.appendingPathComponent("Contents/no-start"))
        let apps = world.app.deletingLastPathComponent().path
        try await install {
            // Once the previous version has been moved aside, nothing can be moved in or out of the app's folder.
            let limit = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: self.world.backup.path), Date() < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            while self.world.installed != "new", Date() < limit { try await Task.sleep(for: .milliseconds(20)) }
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: apps)
        }
        XCTAssertEqual(
            world.written["reason"],
            "The new version did not start. The previous version could not be put back; it is kept at \(world.backup.path).")
        XCTAssertEqual(
            try String(contentsOf: world.backup.appendingPathComponent("Contents/which"), encoding: .utf8), "old")
        XCTAssertEqual(world.installed, "new", "what is at the installed path is whole")
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.main))
    }

    func testASessionServerOfTheAppThatEndsDuringTheInstallIsCountedAndAnotherProgramsIsNot() async throws {
        // Two servers: the socket of one is in the app's sessions folder, the other's elsewhere.
        for socket in [world.sessions.path + "/one.dtach", world.root.path + "/elsewhere/other.dtach"] {
            try world.run(world.server.path, "-c '\"\(world.tools.path)/child\" 300 & wait' sh '\(socket)'")
        }
        let servers = world.pids(of: world.server.path)
        XCTAssertEqual(servers.count, 2)
        try servers.map(String.init).joined(separator: " ")
            .write(to: world.root.appendingPathComponent("servers"), atomically: true, encoding: .utf8)
        // Both end after the installer has counted the servers, while the copy's signature is
        // checked on what was installed.
        let turns = world.root.appendingPathComponent("turns")
        try "#!/bin/sh\necho turn >> '\(turns.path)'\n[ \"$(wc -l < '\(turns.path)')\" -lt 2 ] && exit 0\nexec '\(world.tools.path)/codesign-loses-the-servers'\n"
            .write(to: world.tools.appendingPathComponent("second-codesign"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: world.tools.appendingPathComponent("second-codesign").path)
        try await install(codesign: "second-codesign")
        XCTAssertEqual(world.written["status"], "installed")
        XCTAssertEqual(world.pids(of: world.server.path), [], "both ended")
        XCTAssertEqual(world.written["lost"], "1", "the app's own")
    }

    // MARK: - staging the copy

    func testStagingRunsTheToolsInOrderAndLeavesTheCopyAndTheInstaller() async throws {
        try world.run(world.main)
        let staged = try await world.install().stage(sampleUpdate, from: github.check()) {}
        let folder = world.folder.path
        XCTAssertEqual(world.calls, [
            ["/usr/bin/hdiutil", "attach", "\(folder)/Copilot-Projects-2026.12.11.2.dmg", "-readonly", "-nobrowse",
             "-mountpoint", "\(folder)/image"],
            ["/usr/bin/ditto", "\(folder)/image/Copilot Projects.app", "\(folder)/Update.app"],
            ["/usr/sbin/diskutil", "eject", "\(folder)/image"],
            ["/bin/sh", "\(folder)/install", "verify", "\(folder)/Update.app"],
            ["/bin/sh", "\(folder)/install", "alone"],
        ])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["Update.app", "install"])
        XCTAssertEqual(github.downloads.count, 1)
        XCTAssertEqual(staged.values, [
            "APP": world.app.path, "MAIN": world.main, "APP_PID": "\(try XCTUnwrap(world.pids(of: world.main).first))",
            "STAGED": "\(folder)/Update.app", "BACKUP": "\(folder)/Previous.app", "RESULT": world.result.path,
            "SESSIONS": world.sessions.path,
            "VERSION": "2026.12.11.2", "REQUIREMENT": "identifier \"test.sample-app\"",
            "QUIT_LIMIT": "2", "HELPER_LIMIT": "2", "SETTLE": "0", "START_LIMIT": "3",
            "CODESIGN": "\(world.tools.path)/codesign", "SPCTL": "\(world.tools.path)/spctl", "OPEN": "\(world.tools.path)/open",
        ])
        // What the app itself gives the installer: time for an app with many sessions to
        // quit, and for a new version that is slow to appear.
        let own = UpdateInstall()
        XCTAssertEqual([own.limits.quit, own.limits.helper, own.limits.settle, own.limits.start], [600, 10, 5, 30])
    }

    func testACopyThatIsNotTheRunningAppsNextVersionIsRefusedAndNothingIsLeft() async throws {
        /// Why staging a release whose app is `made` this way fails, and that it leaves nothing.
        /// Each is staged in a folder of its own, as the app's are.
        func refusal(
            codesign: String = "codesign", spctl: String = "spctl", _ made: (URL) throws -> Void = { _ in },
            line: UInt = #line
        ) async throws -> String? {
            world.remove()
            world = try StandIns()
            try world.run(world.main)
            try FileManager.default.removeItem(at: world.release)
            try made(world.release)
            do {
                _ = try await world.install(codesign: codesign, spctl: spctl).stage(sampleUpdate, from: github.check()) {}
                try FileManager.default.removeItem(at: world.folder)
                return nil
            } catch {
                XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path), "the folder is removed", line: line)
                XCTAssertEqual(world.calls.last { $0[0] == "/usr/sbin/diskutil" }?[1], "eject", "the image was ejected", line: line)
                return error.localizedDescription
            }
        }
        let next = "2026.12.11.2"
        var reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: next) }
        XCTAssertNil(reason)
        reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: next, identifier: "test.another-app") }
        XCTAssertEqual(reason, "The new copy is not this app: its bundle identifier differs.")
        reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: next, repository: nil) }
        XCTAssertEqual(reason, "The new copy names no publisher that this version can read.")
        // Notes of a kind this version does not know are the copy's to answer for, not this app's.
        reason = try await refusal { release in
            try StandIns.makeApp(at: release, marker: "new", version: next)
            let notes = release.appendingPathComponent("Contents/Resources/release-notes.json")
            let later = try String(contentsOf: notes, encoding: .utf8).replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2")
            XCTAssertTrue(later.contains("\"schemaVersion\":2"))
            try later.write(to: notes, atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(reason, "The new copy names no publisher that this version can read.")
        reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: next, repository: "sample/elsewhere") }
        XCTAssertEqual(reason, "The new copy was published by sample/elsewhere, not by sample/workspace.")
        // GitHub's names do not differ by case, and a release names its publisher as it was typed.
        reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: next, repository: "Sample/WorkSpace") }
        XCTAssertNil(reason, "the same publisher in another case")
        reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: "2026.12.11.1") }
        XCTAssertEqual(reason, "The new copy is version 2026.12.11.1, not 2026.12.11.2.")
        reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: next, minimumSystem: "999.0") }
        XCTAssertEqual(reason, "Copilot Projects 2026.12.11.2 needs macOS 999.0 or later.")
        // The installer knows the new version by the path the running one was started as.
        reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: next, executable: "another-app") }
        XCTAssertEqual(reason, "The new copy does not run as sample-app, so this version of Copilot Projects can’t install it.")
        reason = try await refusal { try StandIns.makeApp(at: $0, marker: "new", version: next, minimumSystem: "11.0") }
        XCTAssertNil(reason, "a minimum this Mac meets")
        reason = try await refusal(codesign: "codesign-bad") { try StandIns.makeApp(at: $0, marker: "new", version: next) }
        XCTAssertEqual(reason, "The new copy did not pass its checks: stand-in codesign: invalid signature")
        reason = try await refusal(spctl: "spctl-unnotarized") { try StandIns.makeApp(at: $0, marker: "new", version: next) }
        XCTAssertEqual(reason, "The new copy did not pass its checks: \(world.staged.path): accepted\nsource=Developer ID")
        // Gatekeeper rejects a copy though it calls its source notarized.
        reason = try await refusal(spctl: "spctl-rejects") { try StandIns.makeApp(at: $0, marker: "new", version: next) }
        XCTAssertEqual(
            reason, "The new copy did not pass its checks: \(world.staged.path): rejected\nsource=Notarized Developer ID")
        // An installed app that does not say what it runs as could not be watched by the installer.
        reason = try await refusal { release in
            try StandIns.makeApp(at: release, marker: "new", version: next)
            let info = self.world.app.appendingPathComponent("Contents/Info.plist")
            let named = NSMutableDictionary(contentsOf: info)!
            named.removeObject(forKey: "CFBundleExecutable")
            named.write(to: info, atomically: true)
        }
        XCTAssertEqual(reason, "This copy of Copilot Projects does not name its executable.")
    }

    func testTheRequirementReadFromTheRunningCodeIsOneTheRealCodesignHoldsCodeTo() async throws {
        // Under the tests the running code is the test runner's. Its requirement, read as the app
        // reads its own, is a text the real codesign takes: the runner satisfies it, other code does not.
        guard let requirement = try? UpdateInstall.ownRequirement() else {
            throw XCTSkip("the code that runs the tests has no signature to read a requirement from")
        }
        // A runner signed with no identity has the hash of the one slice that runs as its requirement,
        // so codesign is asked about that slice: by itself it holds each slice of the file to it.
        let codesign = world.tools.appendingPathComponent("codesign-of-this-slice")
        try "#!/bin/sh\nexec /usr/bin/codesign -a \"$(uname -m)\" \"$@\"\n".write(to: codesign, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codesign.path)
        let script = world.root.appendingPathComponent("install")
        try UpdateInstall.script.write(to: script, atomically: true, encoding: .utf8)
        func verified(_ path: String) async throws -> Int32 {
            try await UpdateInstall.runTool("/bin/sh", [script.path, "verify", path], [
                "CODESIGN": codesign.path, "SPCTL": world.tools.appendingPathComponent("spctl").path,
                "REQUIREMENT": requirement,
            ]).status
        }
        let runner = try await verified(try XCTUnwrap(Bundle.main.executablePath))
        XCTAssertEqual(runner, 0, requirement)
        let other = try await verified("/bin/ls")
        XCTAssertNotEqual(other, 0, "code that is not the runner's does not satisfy it")
    }

    func testAToolThatFailsIsReportedInItsOwnWords() async throws {
        try world.run(world.main)
        /// Why staging fails.
        func reason() async -> String? {
            do {
                _ = try await world.install().stage(sampleUpdate, from: github.check()) {}
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        world.hdiutilFails = "hdiutil: attach failed - image not recognized"
        var why = await reason()
        XCTAssertEqual(why, "The disk image could not be opened: hdiutil: attach failed - image not recognized")
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path))
        // The image holds no such app: ditto, which is the real one here, says so, and the image is ejected all the same.
        world.hdiutilFails = nil
        world.imageHoldsTheApp = false
        why = await reason()
        XCTAssertTrue(try XCTUnwrap(why).hasPrefix("Copilot Projects could not be copied out of the disk image: ditto: "), why ?? "")
        XCTAssertEqual(world.calls.last?.prefix(2), ["/usr/sbin/diskutil", "eject"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path))
        // A download that fails is the download's reason.
        world.imageHoldsTheApp = true
        github.image = { _ in (500, [:], Data()) }
        why = await reason()
        XCTAssertEqual(why, "GitHub answered HTTP 500 for the download of Copilot-Projects-2026.12.11.2.dmg.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path))
        // The app's own runner gives what a tool wrote to either stream: these tools say why on the error stream.
        let ran = try await UpdateInstall.runTool("/bin/sh", ["-c", "echo said; echo why >&2; exit 3"], [:])
        XCTAssertEqual(ran.status, 3)
        XCTAssertEqual(ran.output, "said\nwhy\n")
        // A tool that does not finish is stopped, and that is said of it by name.
        do {
            _ = try await UpdateInstall.runTool("/bin/sleep", ["30"], [:], timeout: 0.2)
            XCTFail("sleep finished")
        } catch {
            XCTAssertEqual(error.localizedDescription, "sleep took too long and was stopped.")
        }
    }

    func testAnEjectThatIsRefusedOrDoesNotEndIsMadeByForce() async throws {
        for refused in [true, false] {
            world.remove()
            world = try StandIns()
            try world.run(world.main)
            world.ejectIsRefused = refused
            world.ejectTakesTooLong = !refused
            _ = try await world.install().stage(sampleUpdate, from: github.check()) {}
            let mount = world.folder.path + "/image"
            XCTAssertEqual(
                world.calls.filter { ["eject", "detach"].contains($0[1]) },
                [["/usr/sbin/diskutil", "eject", mount], ["/usr/bin/hdiutil", "detach", mount, "-force"]], "\(refused)")
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: world.folder.path).sorted(), ["Update.app", "install"],
                "the image and its mount point are gone")
        }
        // Refused by force as well: that is said in the tool's words, and nothing is left.
        world.remove()
        world = try StandIns()
        try world.run(world.main)
        world.ejectIsRefused = true
        world.forcedEjectIsRefused = true
        do {
            _ = try await world.install().stage(sampleUpdate, from: github.check()) {}
            XCTFail("staged")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The disk image could not be ejected: stand-in hdiutil: the volume is in use")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path))
    }

    func testAnAppThatIsNotListedAsItsOwnExecutableIsRefusedBeforeAnythingIsStopped() async throws {
        // The app was started through a link to its bundle. Processes are listed by the path
        // they were started as, so the installer could not tell what runs from the bundle.
        let link = world.root.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: world.app)
        let started = link.appendingPathComponent("Contents/MacOS/sample-app").path
        try world.run(started)
        try world.runHelper()
        world.process = world.pids(of: started).first
        do {
            _ = try await world.install().stage(sampleUpdate, from: github.check()) {}
            XCTFail("staged")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                "Copilot Projects can’t find itself running as \(world.main), so it can’t replace itself. "
                    + "Open it from the Finder, then install the update.")
        }
        XCTAssertEqual(world.pids(of: started).count, 1)
        XCTAssertEqual(world.pids(of: world.helper).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path))
    }

    func testAnotherCopyRunningFromTheAppIsRefusedBeforeAnythingIsStopped() async throws {
        try world.run(world.main)
        try world.runHelper()
        let installer = world.install()
        // An instance with its own state: it has no updater, and runs as the same executable.
        try world.run(world.main)
        do {
            _ = try await installer.stage(sampleUpdate, from: github.check()) {}
            XCTFail("staged")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                "Another copy of Copilot Projects is running from this app. Quit it, then install the update.")
        }
        XCTAssertEqual(world.pids(of: world.main).count, 2)
        XCTAssertEqual(world.pids(of: world.helper).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path))
        XCTAssertNil(world.launched)
    }

    // MARK: - the choice

    /// A checker whose installer stages for real against the stand-ins and writes down
    /// what it would start the installer with.
    @MainActor
    private func checker(codesign: String = "codesign") throws -> UpdateChecker {
        _ = NSApplication.shared
        try world.run(world.main)
        try world.runHelper()
        world.runsTheInstaller = false
        return UpdateChecker(check: github.check(), installer: world.install(codesign: codesign))
    }

    @MainActor
    func testTheChoiceDownloadsVerifiesStartsTheInstallerAndThenQuits() async throws {
        let checker = try checker()
        var phases: [UpdateChecker.Phase?] = []
        let watching = checker.$phase.sink { phases.append($0) }
        defer { watching.cancel() }
        var quits = 0
        await checker.checkAndAnswer(
            present: { _ in .alertFirstButtonReturn }, open: { _ in XCTFail("nothing is opened") },
            quit: {
                quits += 1
                XCTAssertNotNil(self.world.launched, "the installer is started before the app quits")
            })
        XCTAssertEqual(phases, [nil, .downloading, .verifying, .installing])
        XCTAssertEqual(phases.compactMap { $0?.rawValue }, ["Downloading update…", "Verifying update…", "Installing update…"])
        XCTAssertEqual(quits, 1)
        let launched = try XCTUnwrap(world.launched)
        XCTAssertEqual(launched.helpers, [world.helper], "each helper app in the bundle, by its executable")
        XCTAssertEqual(launched.values["VERSION"], "2026.12.11.2")
        XCTAssertEqual(github.requests.count, 1, "the latest release is read once: the choice installs what the alert named")
    }

    @MainActor
    func testTheQuitIsAskedForWhereTheMainQueueAndTheMainActorAreStillServed() async throws {
        let checker = try checker()
        // What the app does when it is asked to quit: it answers "later", and replies from a
        // task of the main actor, while AppKit runs the run loop until that reply.
        let served = NSCountedSet()
        await checker.checkAndAnswer(
            present: { _ in .alertFirstButtonReturn }, open: { _ in },
            quit: {
                DispatchQueue.main.async { served.add("a block of the main queue") }
                Task { @MainActor in served.add("a task of the main actor") }
                let limit = Date().addingTimeInterval(2)
                while served.count < 2, Date() < limit { CFRunLoopRunInMode(.defaultMode, 0.01, true) }
            })
        XCTAssertEqual(served.count, 2, "the app's reply to the quit can run")
    }

    @MainActor
    func testTheInstallerIsStartedOnlyWhereTheQuitIsAskedForAtOnce() async throws {
        let checker = try checker()
        // The installer waits a limited time for the quit, from its own start: nothing the main
        // queue holds may come between the two.
        let events = NSMutableArray()
        world.whenStarted = {
            events.add("the installer is started")
            DispatchQueue.main.async { events.add("the main queue's next job") }
        }
        // What a dialog opened from a menu item does while it is up: it runs the run loop in the
        // modal panel's mode, where the main queue is served and the quit, which waits for the
        // default mode, is not asked for. This one comes up at the choice. It is dismissed a
        // second after the last step of the staging returned, or once the installer started under
        // it: the second is what such a start is given to show, and the order does not hang on it.
        let dialog: @MainActor () -> Void = {
            func run(for seconds: TimeInterval, until done: () -> Bool) {
                let limit = Date().addingTimeInterval(seconds)
                while !done(), Date() < limit {
                    CFRunLoopRunInMode(CFRunLoopMode(RunLoop.Mode.modalPanel.rawValue as CFString), 0.01, true)
                }
            }
            run(for: 10) { self.world.returns.last?.last == "alone" }
            XCTAssertEqual(self.world.returns.last?.last, "alone", "the staging ends while the dialog is up")
            run(for: 1) { events.count > 0 }
            XCTAssertEqual(checker.phase, .verifying, "the line still reads “Verifying update…” while the install waits")
            events.add("the dialog is dismissed")
        }
        await checker.checkAndAnswer(
            present: { _ in
                Task { await onRunLoop(dialog) }
                return .alertFirstButtonReturn
            },
            open: { _ in }, quit: { events.add("the quit is asked for") })
        XCTAssertEqual(events as? [String], [
            "the dialog is dismissed", "the installer is started", "the quit is asked for", "the main queue's next job",
        ])
    }

    @MainActor
    func testAFailureBeforeTheQuitSaysWhyAndOffersTheReleasesPage() async throws {
        let checker = try checker(codesign: "codesign-bad")
        var shown: [[String]] = []
        var opened: [URL] = []
        await checker.checkAndAnswer(
            present: { alert in
                shown.append([alert.messageText, alert.informativeText] + alert.buttons.map(\.title))
                // The offer is taken; the failure's second button is the release's page.
                return shown.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
            },
            open: { opened.append($0) }, quit: { XCTFail("the app does not quit") })
        XCTAssertEqual(shown.last, [
            "Couldn’t Install Copilot Projects 2026.12.11.2",
            "The new copy did not pass its checks: stand-in codesign: invalid signature", "OK", "Open Release Page",
        ])
        XCTAssertEqual(opened, [sampleUpdate.page])
        XCTAssertNil(checker.phase, "the line is the offer again")
        XCTAssertNil(world.launched)
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path))
    }

    @MainActor
    func testAnInstallerThatDoesNotStartLeavesNothingAndTheAppDoesNotQuit() async throws {
        let checker = try checker()
        world.installerDoesNotStart = true
        var said: [String] = []
        await checker.checkAndAnswer(
            present: { alert in
                said.append(alert.informativeText)
                return .alertFirstButtonReturn
            },
            open: { _ in }, quit: { XCTFail("the app does not quit") })
        XCTAssertEqual(said.last, "The installer could not be started.")
        XCTAssertNil(checker.phase, "the line is the offer again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.folder.path), "the copy and the installer are gone")
    }

    @available(*, deprecated, message: "sets an attribute of the app with AppKit's older accessibility calls")
    @MainActor
    func testWhileAnInstallRunsTheLineSaysSoAndNothingCanBeChosen() async throws {
        let checker = try checker()
        var chosen = 0
        let host = NSHostingView(rootView: UpdateIndicator(updates: checker) { chosen += 1 })
        host.frame = NSRect(x: 0, y: 0, width: 152, height: 40)
        let restore = assistiveClient()
        defer { restore() }
        var alerts = 0
        let choose = {
            await checker.checkAndAnswer(present: { _ in alerts += 1; return .alertFirstButtonReturn }, open: { _ in }, quit: {})
        }
        /// What the line gives an assistive client, once the view has been drawn again.
        func drawn() -> [String] {
            for _ in 0..<8 {
                CFRunLoopRunInMode(.defaultMode, 0, false)
                host.layoutSubtreeIfNeeded()
            }
            return accessibilityTexts(under: host)
        }
        await choose()
        XCTAssertEqual(checker.phase, .installing)
        XCTAssertEqual(drawn(), ["Installing update…"])
        let line = try XCTUnwrap(accessibilityElement(under: host, labelled: "Installing update…"))
        _ = line.perform(NSSelectorFromString("accessibilityPerformPress"))
        XCTAssertEqual(chosen, 0, "the line is no button while an install runs")
        await choose()
        XCTAssertEqual(alerts, 1, "and the menu item does nothing")
    }

    // MARK: - what the installer wrote

    @MainActor
    func testWhatTheInstallerWroteIsReadOnceAndSaid() async {
        _ = NSApplication.shared
        let checker = UpdateChecker(check: github.check(), installer: world.install())
        /// What is shown for a result the installer wrote, and that the result is gone after.
        func shown(for written: String?) async -> [String] {
            if let written { try? written.write(to: world.result, atomically: true, encoding: .utf8) }
            var shown: [String] = []
            await checker.reportLastInstall(present: { alert in
                shown = [alert.messageText, alert.informativeText]
                return .alertFirstButtonReturn
            })
            XCTAssertFalse(FileManager.default.fileExists(atPath: world.result.path), written ?? "nothing")
            return shown
        }
        var said = await shown(for: "status=failed\nversion=2026.12.11.2\nlost=0\nreason=The new version did not start. The previous version was put back.\n")
        XCTAssertEqual(said, [
            "Copilot Projects 2026.12.11.2 Wasn’t Installed", "The new version did not start. The previous version was put back.",
        ])
        said = await shown(for: "status=installed\nversion=2026.12.11.2\nlost=2\nreason=\n")
        XCTAssertEqual(said, ["Copilot Projects Was Updated", "2 sessions stopped running during the update."])
        said = await shown(for: "status=installed\nversion=2026.12.11.2\nlost=1\nreason=\n")
        XCTAssertEqual(said, ["Copilot Projects Was Updated", "1 session stopped running during the update."])
        // An install that cost nothing, a file that is not the installer's, and no file: nothing is said.
        for written in ["status=installed\nversion=2026.12.11.2\nlost=0\nreason=\n", "not a result", nil] {
            said = await shown(for: written)
            XCTAssertEqual(said, [], written ?? "nothing")
        }
    }

    @MainActor
    func testTheResultIsReadAtLaunchAndWithEachScheduledCheck() async throws {
        _ = NSApplication.shared
        let checker = UpdateChecker(check: github.check(), installer: world.install())
        let failed = "status=failed\nversion=2026.12.11.2\nlost=0\nreason=first\n"
        try failed.write(to: world.result, atomically: true, encoding: .utf8)
        let both = expectation(description: "the result at launch, and the one written after it")
        both.expectedFulfillmentCount = 2
        var said: [String] = []
        var checksBefore: [Int] = []
        checker.start(after: .milliseconds(50), every: .seconds(3600), present: { alert in
            said.append(alert.informativeText)
            checksBefore.append(self.github.requests.count)
            // The installer writes a success only after the new version has launched.
            if said.count == 1 {
                try? "status=installed\nversion=2026.12.11.2\nlost=1\nreason=\n".write(to: self.world.result, atomically: true, encoding: .utf8)
            }
            both.fulfill()
            return .alertFirstButtonReturn
        })
        await fulfillment(of: [both], timeout: 10)
        XCTAssertEqual(said, ["first", "1 session stopped running during the update."])
        XCTAssertEqual(checksBefore, [0, 0], "at launch, and then before the first check asks GitHub")
    }

    @MainActor
    func testAnAppThatHasAskedToQuitForAnInstallLeavesTheResultToTheNextLaunch() async throws {
        let checker = try checker()
        var said: [String] = []
        let present: UpdateChecker.Present = { alert in
            said.append(alert.informativeText)
            return .alertFirstButtonReturn
        }
        // The installer gives up on an app that takes too long to quit, and says so.
        let gaveUp = "Copilot Projects did not quit, so nothing was changed."
        await checker.checkAndAnswer(
            present: present, open: { _ in },
            quit: {
                try? "status=failed\nversion=2026.12.11.2\nlost=0\nreason=\(gaveUp)\n"
                    .write(to: self.world.result, atomically: true, encoding: .utf8)
            })
        XCTAssertEqual(checker.phase, .installing)
        // The app still waits to quit when a scheduled check comes due. No alert comes up in
        // an app in that state, so the result is not taken from where it is.
        said = []
        let asked = github.requests.count
        checker.start(after: .milliseconds(50), every: .seconds(3600), present: present)
        let limit = Date().addingTimeInterval(10)
        while github.requests.count == asked, Date() < limit { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(github.requests.count, asked, "the scheduled check came due, after its read")
        XCTAssertEqual(said, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.result.path))
        // The next launch reads it, once, and says it.
        let next = UpdateChecker(check: github.check(), installer: world.install())
        await next.reportLastInstall(present: present)
        XCTAssertEqual(said, [gaveUp])
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.result.path))
    }
}
