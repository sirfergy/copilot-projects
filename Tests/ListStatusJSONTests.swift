import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// `list-status --json`: each session's facts as one JSON document, beside the table.
@MainActor
final class ListStatusJSONTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!

    private let earlier = "2026-12-05T21:02:11.000Z"
    private let later = "2026-12-05T21:03:00.000Z"

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func owner(_ number: Int) -> String { "aaaaaaaa-0000-4000-8000-00000000000\(number)" }

    private func request(_ command: String, action: String? = nil, session: String? = nil, text: String? = nil)
        -> ControlRequest {
        var request = ControlRequest(command: command)
        request.action = action
        request.sessionId = session
        request.text = text
        return request
    }

    /// What a tracker lists between turns, in a turn when `turn` is true, or in a scheduled prompt's turn when
    /// `scheduled` is, with the `capabilities` of its workflow.
    private func reading(
        _ owner: String, turn: Bool = false, scheduled: Bool = false, capabilities: [String], age: TimeInterval = 1
    ) -> AgentActivitySnapshot {
        var snapshot = AgentActivitySnapshot.tracker(
            processing: turn || scheduled, scheduled: scheduled, age: age, owner: owner)
        snapshot.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64((Date().timeIntervalSince1970 - 1) * 1_000),
            capabilities: capabilities, sendReady: !turn)
        return snapshot
    }

    /// The sessions of a document, by id.
    private func sessions(in response: ControlResponse) throws -> [String: NSDictionary] {
        let text = try XCTUnwrap(response.text)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let sessions = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        return Dictionary(uniqueKeysWithValues: sessions.map { ($0["id"] as? String ?? "", $0 as NSDictionary) })
    }

    /// Two projects whose sessions differ in every fact the document reports.
    private func startFleet() throws {
        func session(_ id: String, _ title: String, host: String? = nil, parent: String? = nil) -> Session {
            Session(id: id, title: title, cwd: root.path, hostId: host, parentSessionId: parent)
        }
        let fleet = [
            session("lead", "Lead"), session("child", "Child", parent: "lead"), session("older", "Older tracker"),
            session("parked", "Parked"), session("gone", "Gone"), session("deaf", "Lost tracker"),
            session("nested", "Other Copilot"),
        ]
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [
            Project(id: "fleet", name: "Fleet", cwd: root.path, sessions: fleet),
            Project(
                id: "ops", name: "Ops", cwd: root.path, sessions: [session("remote", "Remote", host: "build-host")]),
        ], selectedProjectId: nil))
        model = AppModel(
            stateRepository: repository, isAppActive: { false },
            agentActivityDirectory: root, resumeMarkerDirectory: root, availableHostsProvider: { [.local] },
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")))
        model.setLiveAgentSessionsForTesting(["lead", "child", "older", "parked", "deaf", "nested"])

        // In a turn in autopilot, with a subagent, a schedule, a known context and one prompt in its queue.
        var lead = reading(owner(1), turn: true, capabilities: [RemotePendingMessage.capability])
        lead.mode = "autopilot"
        lead.activeSubagents = [TrackedSubagent(id: "agent", name: "explore", description: "Search", model: nil)]
        lead.schedules = [TrackedSchedule(
            id: 1, intervalMs: 900_000, cron: nil, tz: nil, at: nil, prompt: "Look again", recurring: true,
            displayPrompt: nil, nextRunAt: later)]
        lead.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64((Date().timeIntervalSince1970 - 1) * 1_000),
            capabilities: [RemotePendingMessage.capability], sendReady: false,
            contextTokens: 81_234, contextTokenLimit: 200_000,
            pendingMessages: [RemotePendingMessage(messageId: "m1", text: "Next", mode: .enqueue)])
        try model.publishTracker(lead, sessionId: "lead")
        XCTAssertTrue(model.handle(request("set-pull-requests", session: "lead", text: "owner/repo#12")).ok)
        model.projects[0].sessions[0].markedUnread = true

        // Waits on a question, a form asked before it and a permission request, which the app alerts the user of and
        // so marks unread; its queue is listed and empty.
        var child = reading(owner(2), turn: true, capabilities: [RemotePendingMessage.capability])
        child.mode = "interactive"
        child.trackedUserInputs = [TrackedUserInput(
            requestId: "question", question: "Which?", choices: [], allowFreeform: true, requestedAt: later)]
        child.trackedElicitations = [TrackedElicitation(
            requestId: "form", message: "Which one?", mode: nil, url: nil, schema: nil, elicitationSource: nil,
            requestedAt: earlier, toolCallId: "call")]
        child.pendingPermissionRequestIds = ["permission"]
        try model.publishTracker(child, sessionId: "child")

        // In a scheduled prompt's turn. Its tracker names no mode, lists questions but neither forms nor permission
        // requests nor a queue, and knows no context size.
        var older = reading(owner(3), scheduled: true, capabilities: [RemoteSessionActionKind.send.rawValue])
        (older.trackedElicitations, older.pendingPermissionRequestIds) = (nil, nil)
        try model.publishTracker(older, sessionId: "older")

        // Parked while the app still holds its tracker's last reading.
        try model.publishTracker(
            reading(owner(4), capabilities: [RemotePendingMessage.capability]), sessionId: "parked")
        model.projects[0].sessions[3].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)

        // Its Copilot is gone: the heartbeat is too old to be a reading. Its saved parent is no session of its project.
        try model.publishTracker(
            reading(owner(5), capabilities: [RemotePendingMessage.capability], age: 60), sessionId: "gone")
        model.projects[0].sessions[4].parentSessionId = "remote"

        // Its tracker lost its connection to Copilot and goes on publishing the turn and the question it last saw.
        var deaf = reading(owner(6), turn: true, capabilities: [RemotePendingMessage.capability])
        deaf.error = "Connection is closed."
        deaf.trackedUserInputs = [TrackedUserInput(
            requestId: "last", question: "Deploy?", choices: [], allowFreeform: true, requestedAt: earlier)]
        try model.publishTracker(deaf, sessionId: "deaf")

        // Its tracker file is written by another Copilot than the one the session's marker names.
        try model.publishTracker(
            reading(owner(7), turn: true, capabilities: [RemotePendingMessage.capability]), sessionId: "nested",
            tabOwner: owner(8))

        // Never ran Copilot: its marker names none.
        try Data("\n".utf8).write(to: root.appendingPathComponent("remote.copilot-session"))
    }

    func testTheDocumentHoldsEachSessionsFactsAndLeavesOutWhatTheAppDoesNotKnow() throws {
        try startFleet()
        // One session left the user a line with `ask-user`.
        model.projects[0].sessions[3].ask = "Pick the rollout: a flag or a ramp"

        let response = model.handle(request("list-status", action: "json"))
        XCTAssertTrue(response.ok)
        let text = try XCTUnwrap(response.text)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(Array(document.keys), ["sessions"])
        let sessions = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        XCTAssertEqual(
            sessions.map { $0["id"] as? String },
            ["lead", "child", "older", "parked", "gone", "deaf", "nested", "remote"])
        func facts(_ id: String) -> NSDictionary {
            (sessions.first { $0["id"] as? String == id } ?? [:]) as NSDictionary
        }
        let fleet = ["id": "fleet", "name": "Fleet"]

        XCTAssertEqual(facts("lead"), [
            "id": "lead", "title": "Lead", "project": fleet, "host": "local", "status": "running", "unread": true,
            "pullRequests": ["owner/repo#12"], "copilotSessionId": owner(1),
            "mode": "autopilot", "foregroundTurnActive": true, "scheduledTurnActive": false, "activeSubagentCount": 1,
            "scheduleCount": 1, "openQuestionCount": 0, "openPermissionCount": 0, "queuedPromptCount": 1,
            "contextTokens": 81_234, "contextTokenLimit": 200_000,
        ] as NSDictionary)
        XCTAssertEqual(facts("child"), [
            "id": "child", "title": "Child", "project": fleet, "parentSessionId": "lead", "host": "local",
            "status": "waiting", "unread": true, "pullRequests": [String](), "copilotSessionId": owner(2),
            "mode": "interactive", "foregroundTurnActive": true, "scheduledTurnActive": false, "activeSubagentCount": 0,
            "scheduleCount": 0, "openQuestionCount": 2, "openPermissionCount": 1, "oldestQuestionAt": earlier,
            "queuedPromptCount": 0,
        ] as NSDictionary)
        // A count is absent, not 0, where the tracker does not list what it counts.
        XCTAssertEqual(facts("older"), [
            "id": "older", "title": "Older tracker", "project": fleet, "host": "local", "status": "idle",
            "unread": false, "pullRequests": [String](), "copilotSessionId": owner(3),
            "foregroundTurnActive": false, "scheduledTurnActive": true, "activeSubagentCount": 0, "scheduleCount": 0,
        ] as NSDictionary)
        // A parked session, and one whose Copilot is gone, carry nothing a tracker says.
        XCTAssertEqual(facts("parked"), [
            "id": "parked", "title": "Parked", "project": fleet, "host": "local", "status": "idle",
            "parked": "parked", "ask": "Pick the rollout: a flag or a ramp", "unread": false,
            "pullRequests": [String](), "copilotSessionId": owner(4),
        ] as NSDictionary)
        XCTAssertEqual(facts("gone"), [
            "id": "gone", "title": "Gone", "project": fleet, "host": "local", "status": "idle",
            "unread": false, "pullRequests": [String](), "copilotSessionId": owner(5),
        ] as NSDictionary)
        // Nor does one whose tracker no longer hears its Copilot, or whose file another Copilot writes.
        XCTAssertEqual(facts("deaf"), [
            "id": "deaf", "title": "Lost tracker", "project": fleet, "host": "local", "status": "idle",
            "unread": false, "pullRequests": [String](), "copilotSessionId": owner(6),
        ] as NSDictionary)
        XCTAssertEqual(facts("nested"), [
            "id": "nested", "title": "Other Copilot", "project": fleet, "host": "local", "status": "idle",
            "unread": false, "pullRequests": [String](), "copilotSessionId": owner(8),
        ] as NSDictionary)

        // Asked once every reading has gone stale, the document carries nothing a tracker says.
        let stale = try XCTUnwrap(model.listStatusJSON(now: Date().addingTimeInterval(16)).text)
        for key in [
            "mode", "foregroundTurnActive", "scheduledTurnActive", "activeSubagentCount", "scheduleCount",
            "openQuestionCount", "openPermissionCount", "oldestQuestionAt", "queuedPromptCount", "contextTokens",
            "contextTokenLimit",
        ] {
            XCTAssertTrue(text.contains("\"\(key)\":"), key)
            XCTAssertFalse(stale.contains("\"\(key)\":"), key)
        }

        // One line, keys in order, slashes as they are.
        XCTAssertFalse(text.contains("\n"))
        XCTAssertTrue(text.contains(#""pullRequests":["owner/repo#12"]"#), text)
        XCTAssertTrue(text.hasSuffix(
            #"{"host":"build-host","id":"remote","project":{"id":"ops","name":"Ops"},"#
                + #""pullRequests":[],"status":"idle","title":"Remote","unread":false}]}"#), text)
    }

    func testAReadingIsOfTheCopilotTheSessionsMarkerNamesWhenTheAnswerIsAsked() throws {
        try startFleet()
        let fleet = ["id": "fleet", "name": "Fleet"]

        // A reading that names no Copilot is not the reading of the one recorded for the session, in a session
        // with a marker and in one whose marker names none.
        var unnamed = reading(owner(3), turn: true, capabilities: [RemotePendingMessage.capability])
        unnamed.copilotSessionId = nil
        try model.publishTracker(unnamed, sessionId: "older", tabOwner: owner(3))
        try model.publishTracker(unnamed, sessionId: "remote")

        // Copilot is exited in one session and another Copilot takes a second one over. The app has not scanned
        // since, so it still holds what each session's tracker said last.
        try FileManager.default.removeItem(at: root.appendingPathComponent("lead.copilot-session"))
        try Data(owner(9).utf8).write(to: root.appendingPathComponent("child.copilot-session"))

        let sessions = try sessions(in: model.listStatusJSON())
        XCTAssertEqual(sessions["older"], [
            "id": "older", "title": "Older tracker", "project": fleet, "host": "local", "status": "idle",
            "unread": false, "pullRequests": [String](), "copilotSessionId": owner(3),
        ] as NSDictionary)
        XCTAssertEqual(sessions["remote"], [
            "id": "remote", "title": "Remote", "project": ["id": "ops", "name": "Ops"], "host": "build-host",
            "status": "idle", "unread": false, "pullRequests": [String](),
        ] as NSDictionary)
        XCTAssertEqual(sessions["lead"], [
            "id": "lead", "title": "Lead", "project": fleet, "host": "local", "status": "running", "unread": true,
            "pullRequests": ["owner/repo#12"],
        ] as NSDictionary)
        XCTAssertEqual(sessions["child"], [
            "id": "child", "title": "Child", "project": fleet, "parentSessionId": "lead", "host": "local",
            "status": "waiting", "unread": true, "pullRequests": [String](), "copilotSessionId": owner(9),
        ] as NSDictionary)
    }

    func testAWorkspaceTheAppCouldNotLoadIsNotPrintedAsAnEmptyOne() throws {
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try Data("{".utf8).write(to: repository.path)
        model = AppModel(
            stateRepository: repository, isAppActive: { false },
            agentActivityDirectory: root, resumeMarkerDirectory: root, availableHostsProvider: { [.local] },
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")))

        for command in ["list-status", "list-hosts"] {
            let document = model.handle(request(command, action: "json"))
            XCTAssertFalse(document.ok, command)
            XCTAssertEqual(document.code, "unavailable", command)
            XCTAssertNil(document.text, command)
        }
        // The table and the list of hosts answer as they did.
        XCTAssertEqual(model.handle(request("list-status")).text, "(no sessions)")
        XCTAssertEqual(model.handle(request("list-hosts")).text, "local  [local]  This Mac")

        // Nor is a workspace whose saved closes could not be recovered: its list may hold sessions that were closed.
        try startFleet()
        model.stateLoadFailure = "Could not recover session closes"
        XCTAssertEqual(model.handle(request("list-status", action: "json")).code, "unavailable")
        XCTAssertEqual(model.handle(request("list-hosts", action: "json")).code, "unavailable")
    }

    func testWithoutTheActionTheTableIsWhatItWas() throws {
        try startFleet()

        XCTAssertEqual(model.handle(request("list-status")).text, """
            Fleet/Lead  running [unread]  lead
            Fleet/Child  waiting [unread]  child
            Fleet/Older tracker  idle  older
            Fleet/Parked  idle — Parked  parked
            Fleet/Gone  idle  gone
            Fleet/Lost tracker  idle  deaf
            Fleet/Other Copilot  idle  nested
            Ops/Remote  idle  remote
            """)
    }

    func testCLIAsksForTheDocumentOnlyWithTheFlag() throws {
        let socketPath = root.appendingPathComponent("control.sock").path
        var received: [ControlRequest] = []
        let server = ControlServer(socketPath: socketPath) { request in
            received.append(request)
            return .success()
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }
        var environment = ProcessInfo.processInfo.environment
        environment["COPILOT_PROJECTS_SOCKET"] = socketPath

        let cases: [([String], String, String?)] = [
            (["list-status"], "list-status", nil), (["list-status", "--json"], "list-status", "json"),
            (["ls", "--json"], "list-status", "json"),
            (["list-hosts"], "list-hosts", nil), (["list-hosts", "--json"], "list-hosts", "json"),
            (["hosts", "--json"], "list-hosts", "json"),
        ]
        for (arguments, command, action) in cases {
            XCTAssertEqual(CLIMain.run(arguments, environment: environment), 0)
            XCTAssertEqual(received.last?.command, command)
            XCTAssertEqual(received.last?.action, action, arguments.joined(separator: " "))
        }
        XCTAssertEqual(received.count, cases.count)
    }
}
