import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// `ask-user`: the line a session leaves for the user, and where it shows.
@MainActor
final class SessionAskTests: XCTestCase {
    private final class AlertSpy: NotificationPosting {
        var posted: [NotificationEvent] = []
        func post(_ event: NotificationEvent) { posted.append(event) }
    }

    private final class Front { var active = false }

    /// One project whose sessions' trackers take a prompt, the alerts the app posts, and
    /// whether the app is in front.
    @MainActor
    private final class Fixture {
        let root: URL
        let sessions: URL
        let repository: StateRepository
        let model: AppModel
        let alerts = AlertSpy()
        let front = Front()
        private let oldStateDirectory = ProcessInfo.processInfo.environment["COPILOT_PROJECTS_STATE_DIR"]

        /// The first session, which most tests ask from.
        var id: String { model.projects[0].sessions[0].id }

        init(_ titles: [String] = ["Asking"]) throws {
            _ = NSApplication.shared
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let sessions = root.appendingPathComponent("sessions")
            (self.root, self.sessions) = (root, sessions)
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            setenv("COPILOT_PROJECTS_STATE_DIR", root.path, 1)
            let made = titles.map { Session(title: $0, cwd: root.path) }
            let project = Project(
                id: "p1", name: "Alpha", cwd: root.path, sessions: made, selectedSessionId: made[0].id)
            repository = StateRepository(path: root.appendingPathComponent("state.json"))
            try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
            let live = Set(made.map(\.id))
            let front = front
            model = AppModel(
                stateRepository: repository,
                isAppActive: { front.active }, agentActivityDirectory: sessions, resumeMarkerDirectory: sessions,
                remotePromptLiveSessions: { _ in live },
                sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")),
                kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images"))
            )
            model.attach(notifications: alerts)
            model.setLiveAgentSessionsForTesting(live)
        }

        func close() {
            if let oldStateDirectory {
                setenv("COPILOT_PROJECTS_STATE_DIR", oldStateDirectory, 1)
            } else {
                unsetenv("COPILOT_PROJECTS_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: root)
        }

        func file(_ suffix: String) -> URL {
            sessions.appendingPathComponent("\(id).\(suffix)")
        }

        func session() -> Session { model.projects[0].sessions[0] }

        /// Runs `ask-user` as a session's terminal does: with a line, or with `--clear`.
        @discardableResult
        func askUser(_ line: String?, clear: Bool = false, on sessionId: String? = nil) -> ControlResponse {
            var request = ControlRequest(command: "ask-user")
            request.sessionId = sessionId ?? id
            request.text = line
            request.action = clear ? "clear" : nil
            return model.handle(request)
        }

        /// Publishes the session's tracker snapshot, idle and taking a send unless `change` says
        /// otherwise, and has the model read it. Any request the tracker was handed is gone, as
        /// when the tracker has taken it.
        func heartbeat(_ change: (inout AgentActivitySnapshot) -> Void = { _ in }) throws {
            var snapshot = AgentActivitySnapshot.tracker(processing: false, owner: id)
            snapshot.conversationEpoch = "epoch-1"
            snapshot.operationReceiptVersion = 1
            snapshot.workflow = RemoteSessionWorkflow(
                observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
                capabilities: ["session-send", "session-abort"], sendReady: true, restartRequested: false
            )
            change(&snapshot)
            for kind in ["session-send", "session-abort"] {
                try? FileManager.default.removeItem(at: file("\(kind).json"))
            }
            try model.publishTracker(snapshot, sessionId: id)
        }

        /// Waits until the app has handed an action to the session's tracker, runs `check` while
        /// whoever sent it still waits for the tracker's answer, then has the tracker go, so that
        /// the wait ends.
        func handedOver(
            _ kind: String = "session-send", then sending: Task<RemoteWorkflowActionResult, Never>,
            check: () -> Void = {}
        ) async throws {
            for _ in 0..<400 where !FileManager.default.fileExists(atPath: file("\(kind).json").path) {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: file("\(kind).json").path))
            check()
            try FileManager.default.removeItem(at: file("agent-activity.json"))
            _ = await sending.value
        }
    }

    private let send = RemoteSessionAction(kind: .send, prompt: "Take the flag", mode: .immediate)

    private func operation() -> CLIOperationRequest {
        CLIOperationRequest(operationId: UUID().uuidString, conversationEpoch: "epoch-1")
    }

    // MARK: - the command

    func testAskUserSetsReplacesAndClearsASessionsLineAndRefusesWhatIsNoLine() throws {
        XCTAssertTrue(CLIMain.isCommand("ask-user"))
        let f = try Fixture()
        defer { f.close() }
        XCTAssertNil(f.session().ask)

        // Set, and replaced by the next one. The command answers with the line it kept.
        XCTAssertEqual(f.askUser("Pick the rollout: a flag or a ramp").text, "Pick the rollout: a flag or a ramp")
        XCTAssertEqual(f.session().ask, "Pick the rollout: a flag or a ramp")
        XCTAssertTrue(f.askUser("Merge now or after the release").ok)
        XCTAssertEqual(f.session().ask, "Merge now or after the release")

        // One line: several, and runs of blanks, come out joined by single spaces.
        XCTAssertEqual(f.askUser("  Which name:\n\talpha  or\r\nbeta \n").text, "Which name: alpha or beta")
        XCTAssertEqual(f.session().ask, "Which name: alpha or beta")

        // A control character is a blank too: none reaches a terminal, and `list-status` keeps
        // the session on one row.
        XCTAssertEqual(
            f.askUser("Pick\u{1B}[31m the\u{07} rollout:\u{1C}a flag\u{7F}or\u{9B}a ramp").text,
            "Pick [31m the rollout: a flag or a ramp")
        XCTAssertEqual(
            f.model.handle(ControlRequest(command: "list-status")).text,
            "Alpha/Asking  idle [unread] — Asks you: Pick [31m the rollout: a flag or a ramp  \(f.id)")

        // At most 200 characters, and no blank left where it was cut.
        let long = String(repeating: "word ", count: 60)
        let kept = String(repeating: "word ", count: 40).dropLast()
        XCTAssertEqual(kept.count, 199)
        XCTAssertEqual(f.askUser(long).text, String(kept))
        XCTAssertEqual(f.askUser(String(repeating: "x", count: 201)).text, String(repeating: "x", count: 200))

        // A missing or blank line is refused, and what stands stays.
        XCTAssertTrue(f.askUser("Pick the rollout").ok)
        for blank in [nil, "", " \n\t ", "\u{1B}\u{07}"] {
            XCTAssertEqual(f.askUser(blank).code, "bad-request", "\(blank ?? "nil")")
        }
        XCTAssertEqual(f.session().ask, "Pick the rollout")

        // A session the app does not have is refused.
        XCTAssertEqual(f.askUser("Pick the rollout", on: "no-such-session").error, "no target session")

        // Cleared, and clearing again is no error. A clear that comes with a line is a clear.
        XCTAssertTrue(f.askUser(nil, clear: true).ok)
        XCTAssertNil(f.session().ask)
        XCTAssertTrue(f.askUser(nil, clear: true).ok)
        XCTAssertNil(f.session().ask)
        XCTAssertTrue(f.askUser("Pick the rollout").ok)
        XCTAssertNil(f.askUser("Pick the rollout", clear: true).text)
        XCTAssertNil(f.session().ask)
    }

    func testTheCommandLineSendsTheLineOrTheClearForTheSessionItRunsIn() throws {
        let f = try Fixture()
        defer { f.close() }
        let socketPath = f.root.appendingPathComponent("control.sock").path
        var received: [ControlRequest] = []
        let server = ControlServer(socketPath: socketPath) { request in
            received.append(request)
            return .success()
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }
        let environment = ["COPILOT_PROJECTS_SOCKET": socketPath, "COPILOT_PROJECTS_SESSION": "here"]

        XCTAssertEqual(CLIMain.run(["ask-user", "Pick the rollout: a flag or a ramp"], environment: environment), 0)
        XCTAssertEqual(received.last?.command, "ask-user")
        XCTAssertEqual(received.last?.sessionId, "here")
        XCTAssertEqual(received.last?.text, "Pick the rollout: a flag or a ramp")
        XCTAssertNil(received.last?.action)

        // Words given apart are one line, and --session names another session.
        XCTAssertEqual(CLIMain.run(["ask-user", "--session", "there", "Which", "name"], environment: environment), 0)
        XCTAssertEqual(received.last?.sessionId, "there")
        XCTAssertEqual(received.last?.text, "Which name")

        XCTAssertEqual(CLIMain.run(["ask-user", "--clear"], environment: environment), 0)
        XCTAssertEqual(received.last?.sessionId, "here")
        XCTAssertEqual(received.last?.action, "clear")
        XCTAssertEqual(received.last?.text, "")

        XCTAssertEqual(CLIMain.run(["ask-user", "--clear", "--session", "there"], environment: environment), 0)
        XCTAssertEqual(received.last?.sessionId, "there")
        XCTAssertEqual(received.last?.action, "clear")

        // The parser's own `--`: not a documented way to give a line.
        XCTAssertEqual(CLIMain.run(["ask-user", "--", "--steer or queue?"], environment: environment), 0)
        XCTAssertEqual(received.last?.text, "--steer or queue?")
        XCTAssertNil(received.last?.action)
        XCTAssertEqual(received.count, 5)

        // Refused before the app is asked: neither a line nor --clear, both, and any flag but
        // --session, which would take a word of the line as its value or name no session.
        for refused in [
            ["ask-user"],
            ["ask-user", "Pick the rollout", "--clear"],
            ["ask-user", "Use", "--steer", "or", "queue"],
            ["ask-user", "--clear=keep or drop?"],
            ["ask-user", "--sesion", "there", "Which name"],
        ] {
            XCTAssertEqual(CLIMain.run(refused, environment: environment), 2, refused.joined(separator: " "))
        }
        XCTAssertEqual(received.count, 5)
    }

    // MARK: - where it is kept

    func testAnAskIsSavedWithItsSessionAndLeavesNothingInTheFileOnceCleared() throws {
        let f = try Fixture(["Asking", "Quiet"])
        defer { f.close() }
        f.askUser("Pick the rollout: a flag or a ramp")

        guard case .loaded(let saved) = f.repository.load() else { return XCTFail("Expected saved state to load") }
        XCTAssertEqual(saved.projects[0].sessions.map(\.ask), ["Pick the rollout: a flag or a ramp", nil])
        // The app started again shows it, with no tracker read yet.
        let relaunched = AppModel(
            stateRepository: f.repository, isAppActive: { false },
            agentActivityDirectory: f.sessions, resumeMarkerDirectory: f.sessions,
            sessionCreationLedger: SessionCreationLedger(url: f.root.appendingPathComponent("ledger.json")),
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: f.root.appendingPathComponent("images"))
        )
        XCTAssertEqual(relaunched.projects[0].sessions[0].attention, .asks)
        XCTAssertEqual(relaunched.remoteWorkspaceSnapshot().projects[0].sessions[0].ask, "Pick the rollout: a flag or a ramp")

        // A session that asks nothing has no key in the file, before an ask and after a clear.
        func keys() throws -> [[String]] {
            let state = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(contentsOf: f.root.appendingPathComponent("state.json"))) as? [String: Any])
            let projects = try XCTUnwrap(state["projects"] as? [[String: Any]])
            return try XCTUnwrap(projects[0]["sessions"] as? [[String: Any]]).map { $0.keys.filter { $0 == "ask" } }
        }
        XCTAssertEqual(try keys(), [["ask"], []])
        f.askUser(nil, clear: true)
        XCTAssertEqual(try keys(), [[], []])
    }

    // MARK: - the row, the order and what is served

    private typealias Case = (
        name: String, apply: (inout Session) -> Void, kind: RemoteSessionAttention.Kind?, label: String, asks: Bool
    )

    func testEachCaseOfASessionThatAsksShowsOrdersAndIsServedAsTheTableSays() throws {
        let line = "Pick the rollout: a flag or a ramp"
        let now = ISO8601DateFormatter().string(from: Date())
        func activity(_ change: (inout AgentActivitySnapshot) -> Void) -> AgentActivitySnapshot {
            var snapshot = AgentActivitySnapshot(
                schemaVersion: 1, updatedAt: now, foregroundTurnActive: false, scheduledTurnActive: false,
                activeSubagents: [], schedules: [], idleGeneration: 1, lastIdleAborted: false,
                lastIdleTurnKind: nil, error: nil
            )
            change(&snapshot)
            return snapshot
        }
        let cases: [Case] = [
            ("asks", { _ in }, .asks, "Asks you", true),
            // A form already open: the wait comes first, and the line stays.
            ("a form open", {
                $0.agentActivity = activity {
                    $0.trackedUserInputs = [TrackedUserInput(
                        requestId: "q", question: "Proceed?", choices: ["Yes"], allowFreeform: false,
                        requestedAt: now, agentId: nil)]
                }
            }, .waiting, "Waiting for input", true),
            // A failed request comes first too.
            ("a failed request", {
                $0.agentActivity = activity { $0.lastTurnError = TrackedTurnError(message: "429") }
            }, .failed, "Request failed", true),
            // Whatever the status: a tick, a report or Copilot going on by itself is a turn, and
            // the session is ordered and counted as asking while the row says that it runs.
            ("a turn running", { $0.status = .running }, .asks, "Running", true),
            ("a scheduled turn open", {
                $0.agentActivity = activity { $0.scheduledTurnActive = true }
                $0.scheduledTurnActive = true
            }, .asks, "Asks you", true),
            // Above a finished turn and an unread mark.
            ("finished", { $0.finishedUnseen = true }, .asks, "Asks you", true),
            ("unread", { $0.markedUnread = true }, .asks, "Asks you", true),
            // In autopilot: no rule of its own.
            ("autopilot", { $0.agentActivity = activity { $0.mode = "autopilot" } }, .asks, "Asks you", true),
            // Parked: the row says so, and it is ordered as an ask.
            ("parked", { $0.parked = ParkedSession(state: .parked, sinceMilliseconds: 1) }, .asks, "Parked", true),
            ("on another host", { $0.hostId = "elsewhere" }, .asks, "Asks you", true),
            // Without an ask, as before.
            ("finished, no ask", { $0.finishedUnseen = true }, .ready, "Finished", false),
            ("idle, no ask", { _ in }, nil, "Idle", false),
        ]
        let f = try Fixture(cases.map(\.name))
        defer { f.close() }
        for (index, entry) in cases.enumerated() {
            if entry.asks { f.model.projects[0].sessions[index].ask = line }
            entry.apply(&f.model.projects[0].sessions[index])
        }
        // No tracker file is read: every reading is as stale or as absent as the case made it.
        f.model.reconcileStatus(now: Date())

        let published = f.model.remoteWorkspaceSnapshot().projects[0].sessions
        for (index, entry) in cases.enumerated() {
            let local = f.model.projects[0].sessions[index]
            XCTAssertEqual(local.attention, entry.kind, entry.name)
            XCTAssertEqual(local.attentionLabel, entry.label, entry.name)
            XCTAssertEqual(local.ask, entry.asks ? line : nil, entry.name)
            XCTAssertEqual(published[index].attention, entry.kind.map(RemoteSessionAttention.init), entry.name)
            XCTAssertEqual(published[index].ask, entry.asks ? line : nil, entry.name)
            XCTAssertEqual(FleetActivityKind.asks.matches(local), entry.asks, entry.name)
        }
        XCTAssertEqual(f.model.totalAsks, cases.filter(\.asks).count)

        // An ask is visited with a failure: after a wait, before a finished turn.
        XCTAssertEqual(RemoteSessionAttention(.asks).rank, 1)
    }

    func testTheKindAndTheLineAreServedAndAbsentWhenNothingIsAsked() throws {
        let f = try Fixture(["Asking", "Quiet"])
        defer { f.close() }
        f.model.projects[0].sessions[0].ask = "Pick the rollout: a flag or a ramp"
        let sessions = f.model.remoteWorkspaceSnapshot().projects[0].sessions
        let served = try sessions.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) as? [String: Any])
        }
        XCTAssertEqual(served[0]["attention"] as? NSDictionary, ["kind": "asks", "rank": 1])
        XCTAssertEqual(served[0]["ask"] as? String, "Pick the rollout: a flag or a ramp")
        XCTAssertNil(served[1]["attention"])
        XCTAssertNil(served[1]["ask"])
        // A reader gets the line back from what was served.
        let read = try JSONDecoder().decode(RemoteSessionSnapshot.self, from: JSONEncoder().encode(sessions[0]))
        XCTAssertEqual(read.ask, "Pick the rollout: a flag or a ramp")
    }

    func testTheRowSaysTheAskAndAutopilotTogetherAndIsDrawnAgainWhenTheLineChanges() throws {
        var session = Session(title: "Row", cwd: "/tmp")
        session.ask = "Pick the rollout: a flag or a ramp"
        session.agentActivity = AgentActivitySnapshot(
            schemaVersion: 1, updatedAt: ISO8601DateFormatter().string(from: Date()), foregroundTurnActive: false,
            scheduledTurnActive: false, activeSubagents: [], schedules: [], idleGeneration: 1,
            lastIdleAborted: false, lastIdleTurnKind: nil, error: nil, mode: "autopilot"
        )
        func row(_ session: Session) -> SessionRow {
            SessionRow(session: session, isActive: false, onSelect: {}, onClose: {})
        }
        XCTAssertEqual(row(session).stateLabel, "Asks you")
        XCTAssertEqual(
            row(session).accessibilityStatus(nowMilliseconds: 0),
            "Asks you, Ask: Pick the rollout: a flag or a ramp, Autopilot")

        // While a turn runs the state is Running, with the turn's time, and the line follows.
        var running = session
        running.status = .running
        running.runningStartedAtMilliseconds = 1_000
        let elapsed = try XCTUnwrap(
            RemotePullRequestsContract.formattedElapsedDuration(fromMilliseconds: 1_000, nowMilliseconds: 126_000))
        XCTAssertEqual(
            row(running).accessibilityStatus(nowMilliseconds: 126_000),
            "Running \(elapsed), Ask: Pick the rollout: a flag or a ramp, Autopilot")

        var other = session
        other.ask = "Merge now or after the release"
        XCTAssertFalse(row(session) == row(other))
        other.ask = nil
        XCTAssertFalse(row(session) == row(other))
        XCTAssertEqual(row(other).accessibilityStatus(nowMilliseconds: 0), "Idle, Autopilot")

        // The mark adds orange to the row, and the line's text, in the label's color, adds none:
        // the orange does not grow with the line.
        var short = session
        short.ask = "W"
        let mark = try orangePixels(row(short).frame(width: 220))
        XCTAssertGreaterThan(mark, try orangePixels(row(other).frame(width: 220)) + 10)
        XCTAssertEqual(try orangePixels(row(session).frame(width: 220)), mark)

        // The line is drawn under the name, so the row is a line taller.
        func height(_ session: Session) -> CGFloat {
            NSHostingView(rootView: row(session).frame(width: 220)).fittingSize.height
        }
        XCTAssertGreaterThan(height(session), height(other) + 10)
    }

    func testTheStatusBarCountsASessionThatAsksWhereItSaidAllIdle() throws {
        let f = try Fixture(["Asking", "Failed"])
        defer { f.close() }
        func bar() -> (width: CGFloat, takesClicks: Bool) {
            let host = NSHostingView(rootView: FleetStatusBar(model: f.model))
            let window = NSWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 40),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            func marked(_ view: NSView) -> Bool { view is FleetStatusBarMarkerView || view.subviews.contains(where: marked) }
            return (host.fittingSize.width, marked(host))
        }
        let idle = bar()
        XCTAssertFalse(idle.takesClicks)

        // What one count looks like: a failed request's.
        f.model.projects[0].sessions[1].agentActivity = AgentActivitySnapshot(
            schemaVersion: 1, updatedAt: ISO8601DateFormatter().string(from: Date()), foregroundTurnActive: false,
            scheduledTurnActive: false, activeSubagents: [], schedules: [], idleGeneration: 1,
            lastIdleAborted: false, lastIdleTurnKind: nil, error: nil, lastTurnError: TrackedTurnError(message: "429")
        )
        XCTAssertEqual(f.model.totalFailed, 1)
        let failed = bar()
        f.model.projects[0].sessions[1].agentActivity = nil

        // One session that asks: one count like it, in place of "all idle", and it takes a click.
        f.model.projects[0].sessions[0].ask = "Pick the rollout: a flag or a ramp"
        let asking = bar()
        XCTAssertEqual(asking.width, failed.width, accuracy: 8)
        XCTAssertNotEqual(asking.width, idle.width, accuracy: 8)
        XCTAssertTrue(asking.takesClicks)
    }

    func testTheProjectColumnCountsASessionThatAsksWhereItSaidIdle() throws {
        var asking = Session(title: "asking", cwd: "/tmp")
        asking.ask = "Pick the rollout: a flag or a ramp"
        var failed = Session(title: "failed", cwd: "/tmp")
        failed.agentActivity = .tracker(processing: false)
        failed.agentActivity?.lastTurnError = TrackedTurnError(message: "429")
        var running = Session(title: "running", cwd: "/tmp")
        running.status = .running
        let idle = Project(name: "P", cwd: "/tmp", sessions: [Session(title: "idle", cwd: "/tmp")])
        func project(_ sessions: [Session]) -> Project {
            var project = idle
            project.sessions = sessions
            return project
        }
        XCTAssertEqual(ProjectRow.activityDescriptions(for: idle), [])
        XCTAssertEqual(ProjectRow.activityDescriptions(for: project([asking])), ["1 asking"])
        // With the failed sessions, before the running ones.
        XCTAssertEqual(
            ProjectRow.activityDescriptions(for: project([running, asking, failed, asking])),
            ["1 failed", "2 asking", "1 running"])

        // The row is drawn again when a session of the project asks, with the ask's mark where
        // it said "idle".
        XCTAssertNotEqual(ProjectRow(project: idle), ProjectRow(project: project([asking])))
        XCTAssertEqual(try orangePixels(ProjectRow(project: idle).frame(width: 176)), 0)
        XCTAssertGreaterThan(try orangePixels(ProjectRow(project: project([asking])).frame(width: 176)), 10)
    }

    /// How much of a view is drawn in the orange of an ask's mark, in the light appearance.
    private func orangePixels(_ view: some View) throws -> Int {
        let renderer = ImageRenderer(content: view.background(Color.white).environment(\.colorScheme, .light))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        var count = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.redComponent > 0.8, (0.35...0.75).contains(color.greenComponent), color.blueComponent < 0.35 {
                    count += 1
                }
            }
        }
        return count
    }

    func testAChildThatAsksShowsOnItsOwnRowUnderACollapsedParent() throws {
        let f = try Fixture(["Parent", "Other child", "Child"])
        defer { f.close() }
        for child in [1, 2] { f.model.projects[0].sessions[child].parentSessionId = f.id }
        // Another session is on screen, so neither child shows for being selected.
        func shown() -> [String] { f.model.projects[0].sessionDisplayItems(expandedParentIds: []).map(\.session.title) }
        XCTAssertEqual(shown(), ["Parent"])

        f.model.projects[0].sessions[2].ask = "Which name"
        XCTAssertEqual(shown(), ["Parent", "Child"])
        // The ask is the child's: its parent's row does not take it.
        XCTAssertEqual(f.model.projects[0].sessions.map(\.attention), [nil, nil, .asks])
    }

    func testListStatusCarriesTheAskWhereAScriptReadsAStatusText() throws {
        let f = try Fixture(["Asking", "Unread and asking", "Parked and asking", "Parked", "Quiet"])
        defer { f.close() }
        let ids = f.model.projects[0].sessions.map(\.id)
        f.model.projects[0].sessions[0].ask = "Pick the rollout: a flag or a ramp"
        f.model.projects[0].sessions[1].ask = "Merge now or after the release"
        f.model.projects[0].sessions[1].markedUnread = true
        f.model.projects[0].sessions[2].ask = "Which name"
        f.model.projects[0].sessions[2].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        f.model.projects[0].sessions[3].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)

        // These are the lines the in-repository reader's own test reads.
        XCTAssertEqual(f.model.handle(ControlRequest(command: "list-status")).text?.components(separatedBy: "\n"), [
            "Alpha/Asking  idle — Asks you: Pick the rollout: a flag or a ramp  \(ids[0])",
            "Alpha/Unread and asking  idle [unread] — Asks you: Merge now or after the release  \(ids[1])",
            "Alpha/Parked and asking  idle — Parked; asks you: Which name  \(ids[2])",
            "Alpha/Parked  idle — Parked  \(ids[3])",
            "Alpha/Quiet  idle  \(ids[4])",
        ])
    }

    // MARK: - what clears it and what does not

    func testAScheduledTickAReportAndCopilotGoingOnByItselfLeaveTheAskStanding() throws {
        let f = try Fixture()
        defer { f.close() }
        try f.heartbeat()
        f.askUser("Pick the rollout: a flag or a ramp")

        // A schedule's tick.
        try f.heartbeat { $0.scheduledTurnActive = true }
        XCTAssertTrue(f.session().scheduledTurnActive)
        XCTAssertEqual(f.session().ask, "Pick the rollout: a flag or a ramp")
        // A message typed in the terminal, a report, or Copilot going on in autopilot: a
        // foreground turn, which the app cannot tell from the user's answer.
        try f.heartbeat {
            $0.foregroundTurnActive = true
            $0.runtimeActivity?.processing = true
            $0.mode = "autopilot"
        }
        XCTAssertEqual(f.session().status, .running)
        XCTAssertEqual(f.session().ask, "Pick the rollout: a flag or a ramp")
        // The turn over, and the tracker gone quiet.
        try f.heartbeat()
        XCTAssertEqual(f.session().status, .idle)
        try FileManager.default.removeItem(at: f.file("agent-activity.json"))
        f.model.refreshAgentActivitySnapshots()
        XCTAssertNil(f.session().agentActivity)
        XCTAssertEqual(f.session().attention, .asks)
    }

    func testTheUsersMessageFromTheTranscriptComposerClearsTheAskAndNoSendTheAppCannotTellIsTheUsersDoes() async throws {
        let f = try Fixture()
        defer { f.close() }
        let bridge: any SessionHost = RemoteModelBridge(model: f.model)
        // The composer's own send, which marks a message as the user's, and the path it shares
        // with the app's other callers, which mark nothing.
        func local(_ action: RemoteSessionAction, fromComposer: Bool) -> Task<RemoteWorkflowActionResult, Never> {
            Task {
                fromComposer
                    ? await f.model.performComposerAction(sessionId: f.id, action: action, expectedConversationEpoch: nil)
                    : await f.model.performLocalSessionAction(
                        sessionId: f.id, action: action, pollInterval: .milliseconds(10))
            }
        }

        // Not marked: the app hands the message over, and the ask stands.
        try f.heartbeat()
        f.askUser("Pick the rollout: a flag or a ramp")
        try await f.handedOver(then: local(send, fromComposer: false))
        XCTAssertEqual(f.session().ask, "Pick the rollout: a flag or a ramp")

        // From the composer, and not a message.
        try f.heartbeat()
        try await f.handedOver("session-abort", then: local(RemoteSessionAction(kind: .abort), fromComposer: true))
        XCTAssertEqual(f.session().ask, "Pick the rollout: a flag or a ramp")

        // A message from a client connected through remote access.
        try f.heartbeat()
        XCTAssertEqual(bridge.performSessionAction(sessionId: f.id, action: send, operation: operation()), .accepted)
        XCTAssertEqual(f.session().ask, "Pick the rollout: a flag or a ramp")

        // A prompt another session or a script sends.
        try f.heartbeat()
        XCTAssertTrue(f.model.sendPullRequestsSessionPrompt(
            requestId: UUID(), projectId: nil, sessionId: f.id, prompt: "Report: the run is green"
        ).ok)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("session-send.json").path))
        XCTAssertEqual(f.session().ask, "Pick the rollout: a flag or a ramp")

        // A message from the composer: cleared as the app accepts it, while Copilot's answer is
        // still awaited, and it stays cleared when that answer never comes.
        try f.heartbeat()
        try await f.handedOver(then: local(send, fromComposer: true)) { XCTAssertNil(f.session().ask) }
        XCTAssertNil(f.session().ask)

        // One the app does not accept: the tracker's folder takes no file.
        try f.heartbeat()
        f.askUser("Which name")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.sessions.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.sessions.path) }
        let refused = await local(send, fromComposer: true).value
        XCTAssertEqual(refused.state, .rejected)
        XCTAssertEqual(f.session().ask, "Which name")
    }

    func testCopilotExitingInTheTabAsItDoesAtARestartLeavesTheAskStanding() throws {
        let f = try Fixture()
        defer { f.close() }
        try f.heartbeat()
        f.askUser("Pick the rollout: a flag or a ramp")

        // Copilot reports a restart as the same exit, and comes back idle: it would not ask again.
        f.model.sessionEnded(sessionId: f.id, copilotSessionId: f.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("copilot-session").path))
        XCTAssertEqual(f.session().ask, "Pick the rollout: a flag or a ramp")
    }

    // MARK: - the alert

    func testANewAskAlertsAsNotifyDoesAndTheSameLineAgainOrAClearDoesNot() throws {
        let f = try Fixture()
        defer { f.close() }

        // An ask where none stood.
        f.askUser("Pick the rollout: a flag or a ramp")
        XCTAssertEqual(f.alerts.posted.count, 1)
        let first = try XCTUnwrap(f.alerts.posted.first)
        XCTAssertEqual(first.title, "Asks you")
        XCTAssertEqual(first.body, "Pick the rollout: a flag or a ramp")
        XCTAssertEqual(first.subtitle, "Alpha · Asking")
        XCTAssertEqual([first.projectId, first.sessionId], ["p1", f.id])
        XCTAssertNil(first.kind)
        // The app is not in front: the session is marked unread, as `notify` marks it.
        XCTAssertFalse(first.isTargetVisible)
        XCTAssertTrue(f.session().hasUnread)

        // The same line again, as a tick that repeats its ask sends it.
        f.askUser("Pick the rollout:  a flag or a ramp\n")
        XCTAssertEqual(f.alerts.posted.count, 1)
        // A line that differs from the one that stands.
        f.askUser("Merge now or after the release")
        XCTAssertEqual(f.alerts.posted.map(\.body), ["Pick the rollout: a flag or a ramp", "Merge now or after the release"])
        // A clear.
        f.askUser(nil, clear: true)
        XCTAssertEqual(f.alerts.posted.count, 2)
        // The line that stood before the clear is new again.
        f.askUser("Merge now or after the release")
        XCTAssertEqual(f.alerts.posted.count, 3)

        // The session on screen: the alert says so, which keeps the Mac's banner back, and
        // the session is not marked unread.
        f.model.projects[0].sessions[0].hasUnread = false
        f.front.active = true
        f.askUser("Which name")
        XCTAssertEqual(f.alerts.posted.count, 4)
        XCTAssertEqual(f.alerts.posted.last?.isTargetVisible, true)
        XCTAssertFalse(f.session().hasUnread)
    }
}
