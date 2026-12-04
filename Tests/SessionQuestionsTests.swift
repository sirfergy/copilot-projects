import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// The scripted question commands, and a parent session that is sent its children's questions.
@MainActor
final class SessionQuestionsTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private final class AlertSpy: NotificationPosting {
        var events: [NotificationEvent] = []
        var onPost: ((NotificationEvent) -> Void)?
        func post(_ event: NotificationEvent) {
            events.append(event)
            onPost?(event)
        }
    }

    private struct SendHandoff: Decodable {
        let operationId: String
        let payloadFingerprint: String
        let action: RemoteSessionAction
    }

    private var model: AppModel!
    private var alerts: AlertSpy!
    /// Each session's Copilot, the conversation it is in, and the receipts its tracker lists.
    private var owners: [String: String] = [:]
    private var conversations: [String: String] = [:]
    private var receipts: [String: [TrackedOperationReceipt]] = [:]

    /// Starts an app instance over the saved sessions, in the background, with every Copilot running.
    /// `terminal` is what a session's terminal shows, for a question Copilot handles there.
    private func startApp(
        _ sessions: [Session], terminal: ((String) -> RemoteElicitationTerminalTarget?)? = nil
    ) throws {
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        if !FileManager.default.fileExists(atPath: root.appendingPathComponent("state.json").path) {
            try repository.save(PersistedState(
                projects: [Project(name: "Fleet", cwd: root.path, sessions: sessions)], selectedProjectId: nil))
        }
        model = AppModel(
            stateRepository: repository,
            permissionNotificationDelayNanoseconds: 1_000_000,
            elicitationReplyRetryDelaysNanoseconds: [],
            isAppActive: { false },
            agentActivityDirectory: root, resumeMarkerDirectory: root, remoteElicitationTarget: terminal,
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json"))
        )
        model.setLiveAgentSessionsForTesting(Set(sessions.map(\.id)))
        alerts = AlertSpy()
        model.attach(notifications: alerts)
    }

    /// What a session's tracker lists in the middle of a turn, or between turns when `turn` is false: a
    /// tracker that takes answers and, unless `sends` is false, prompts. `ready` is false for one that holds a
    /// request it does not list. `transition` is when its foreground turn last began or ended, for a tracker
    /// that knows, and `age` is that of its heartbeat.
    private func snapshot(
        _ session: Session, questions: [TrackedUserInput] = [], forms: [TrackedElicitation] = [],
        permissions: [String] = [], sends: Bool = true, ready: Bool = true, turn: Bool = true,
        transition: Date? = nil, age: TimeInterval = 1
    ) -> AgentActivitySnapshot {
        let now = Date()
        let owner = owners[session.id] ?? UUID().uuidString.lowercased()
        owners[session.id] = owner
        var snapshot = AgentActivitySnapshot.tracker(
            processing: turn, age: age, permissions: permissions, owner: owner, at: now)
        snapshot.foregroundTransitionAt = transition?.formatted(
            Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        snapshot.trackedUserInputs = questions
        snapshot.trackedElicitations = forms
        snapshot.conversationEpoch = conversations[session.id] ?? "epoch"
        snapshot.operationReceiptVersion = 1
        snapshot.operationReceipts = receipts[session.id] ?? []
        snapshot.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64((now.timeIntervalSince1970 - 1) * 1_000),
            capabilities: sends ? [RemoteSessionActionKind.send.rawValue] : [],
            sendReady: ready && questions.isEmpty && forms.isEmpty && permissions.isEmpty, limitsKnown: true)
        return snapshot
    }

    /// Publishes that snapshot, and the app scans it.
    private func publish(
        _ session: Session, questions: [TrackedUserInput] = [], forms: [TrackedElicitation] = [],
        permissions: [String] = [], turn: Bool = true, transition: Date? = nil
    ) throws {
        try model.publishTracker(
            snapshot(
                session, questions: questions, forms: forms, permissions: permissions, turn: turn,
                transition: transition),
            sessionId: session.id)
    }

    private func status(_ session: Session) -> SessionStatus? {
        model.projects[0].sessions.first { $0.id == session.id }?.status
    }

    /// The notifications that ask the user for an answer, in order. A session's Finished alert, which a
    /// parent's turn posts when it ends, is not one.
    private var asks: [NotificationEvent] { alerts.events.filter { $0.kind != .completed } }

    /// A question Copilot asks with fixed choices, as it can for a consent of its own.
    private func question(_ id: String) -> TrackedUserInput {
        TrackedUserInput(
            requestId: id, question: "Allow this skill?", choices: ["Allow once", "Decline"], allowFreeform: false,
            requestedAt: Date().ISO8601Format())
    }

    /// A form as Copilot's question tool asks one: it names its tool call and no source.
    private func form(_ id: String) -> TrackedElicitation {
        TrackedElicitation(
            requestId: id, message: "Which one?", mode: nil, url: nil,
            schema: .object([
                "type": .string("object"), "required": .array([.string("pick")]),
                "properties": .object(["pick": .object([
                    "type": .string("string"), "enum": .array([.string("a"), .string("b")]),
                ])]),
            ]),
            elicitationSource: nil, requestedAt: Date().ISO8601Format(), toolCallId: "call-\(id)")
    }

    /// A form that a tool such as an MCP server asks for carries that tool as its source, whatever else
    /// its request names.
    private func toolForm(_ id: String) -> TrackedElicitation {
        var form = form(id)
        form.elicitationSource = "server"
        return form
    }

    private func file(_ session: Session, _ name: String) -> URL {
        root.appendingPathComponent("\(session.id).\(name).json")
    }

    /// The ledger is written by replacing its file, so the file's number tells whether it was written.
    private func ledgerFile() throws -> UInt64 {
        try XCTUnwrap(FileManager.default.attributesOfItem(
            atPath: root.appendingPathComponent("ledger.json").path)[.systemFileNumber] as? UInt64)
    }

    private func hasPrompt(_ session: Session) -> Bool {
        FileManager.default.fileExists(atPath: file(session, "session-send").path)
    }

    /// The session's tracker takes the prompt handed to it and lists its receipt, in a turn unless `turn` is false.
    @discardableResult
    private func takePrompt(
        _ session: Session, _ state: RemoteOperationState = .applied, turn: Bool = true
    ) throws -> SendHandoff {
        let url = file(session, "session-send")
        let handed = try JSONDecoder().decode(SendHandoff.self, from: Data(contentsOf: url))
        try FileManager.default.removeItem(at: url)
        receipts[session.id, default: []].append(TrackedOperationReceipt(
            operationId: handed.operationId, conversationEpoch: conversations[session.id] ?? "epoch",
            kind: CLISDKOperationKind.sessionSend.rawValue, state: state,
            updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
            errorCode: state == .rejected ? "target-unavailable" : nil,
            payloadFingerprint: handed.payloadFingerprint))
        try publish(session, turn: turn)
        return handed
    }

    private func command(
        _ name: String, session: String, requestId: String? = nil, action: String? = nil, text: String? = nil
    ) -> ControlRequest {
        var request = ControlRequest(command: name)
        request.sessionId = session
        request.requestId = requestId
        request.action = action
        request.text = text
        return request
    }

    func testCLISendsTheQuestionCommandsAndRefusesMalformedOnes() throws {
        for name in ["questions", "answer-question", "answer-child-questions"] {
            XCTAssertTrue(CLIMain.isCommand(name), name)
        }
        let socketPath = root.appendingPathComponent("control.sock").path
        var received: [ControlRequest] = []
        var nextResponse = ControlResponse.success("{}")
        let server = ControlServer(socketPath: socketPath) { request in
            received.append(request)
            return nextResponse
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }
        var environment = ProcessInfo.processInfo.environment
        environment["COPILOT_PROJECTS_SOCKET"] = socketPath
        let values = root.appendingPathComponent("values.json")
        try Data(#"{"pick":"a"}"#.utf8).write(to: values)
        // A request holds each quote as two bytes, so this file makes one that is larger than the app reads.
        let large = root.appendingPathComponent("large.json")
        try Data(repeating: UInt8(ascii: "\""), count: 40_000).write(to: large)

        XCTAssertEqual(CLIMain.run(["questions", "--session", "s1", "--project", "p1"], environment: environment), 0)
        XCTAssertEqual(received.last?.command, "questions")
        XCTAssertEqual(received.last?.sessionId, "s1")
        XCTAssertEqual(received.last?.projectId, "p1")
        XCTAssertNil(received.last?.requestId)
        XCTAssertNil(received.last?.action)
        XCTAssertEqual(CLIMain.run(["questions", "--session", "s1", "--request-id", "q1"], environment: environment), 0)
        XCTAssertEqual(received.last?.requestId, "q1")
        // After `=` an id is taken whole, whatever it begins with. A steer names its request that way.
        XCTAssertEqual(
            CLIMain.run(["questions", "--session", "s1", "--request-id=--request-id=q2"], environment: environment), 0)
        XCTAssertEqual(received.last?.requestId, "--request-id=q2")

        // Each kind of answer names itself, and a values file is sent as its text.
        let answerQuestion = ["answer-question", "--session", "s1", "--request-id", "q1"]
        let answers: [(flags: [String], action: String, text: String)] = [
            (["--values-file", values.path], "values-file", #"{"pick":"a"}"#),
            (["--decline"], "decline", ""),
        ]
        for answer in answers {
            XCTAssertEqual(CLIMain.run(answerQuestion + answer.flags, environment: environment), 0)
            XCTAssertEqual(received.last?.command, "answer-question")
            XCTAssertEqual(received.last?.requestId, "q1")
            XCTAssertEqual(received.last?.action, answer.action)
            XCTAssertEqual(received.last?.text, answer.text)
        }

        // A values file that makes a request of exactly the limit is sent, and one byte more is refused.
        let empty = command("answer-question", session: "s1", requestId: "q1", action: "values-file", text: "")
        let room = try Wire.maximumRequestBytes - (Wire.encodeLine(empty).count - 1)
        let padded = root.appendingPathComponent("padded.json")
        for (bytes, status) in [(room, Int32(0)), (room + 1, 2)] {
            let before = received.count
            try Data(repeating: UInt8(ascii: "1"), count: bytes).write(to: padded)
            XCTAssertEqual(
                CLIMain.run(answerQuestion + ["--values-file", padded.path], environment: environment), status)
            XCTAssertEqual(received.count, before + (status == 0 ? 1 : 0), "\(bytes)")
        }

        XCTAssertEqual(CLIMain.run(["answer-child-questions", "--session", "s1"], environment: environment), 0)
        XCTAssertEqual(received.last?.command, "answer-child-questions")
        XCTAssertNil(received.last?.action)
        XCTAssertEqual(CLIMain.run(["answer-child-questions", "--session", "s1", "--off"], environment: environment), 0)
        XCTAssertEqual(received.last?.action, "off")

        // A question that is no longer waiting and a parked session have their own exit codes.
        for (code, status) in [("gone", Int32(4)), ("parked", 9), ("rejected", 1)] {
            nextResponse = .failure("refused", code: code)
            XCTAssertEqual(CLIMain.run(answerQuestion + ["--decline"], environment: environment), status)
        }

        let sent = received.count
        for args in [
            ["questions"],
            ["questions", "--session", "s1", "--request-id"],
            ["answer-question", "--session", "s1", "--decline"],
            answerQuestion,
            answerQuestion + ["--values-file", values.path, "--decline"],
            answerQuestion + ["--values-file"],
            answerQuestion + ["--decline", "now"],
            answerQuestion + ["--values-file", root.appendingPathComponent("missing.json").path],
            answerQuestion + ["--values-file", large.path],
            // The command answers a form only, so it takes no choice and no text.
            answerQuestion + ["--choice", "Allow once"],
            answerQuestion + ["--text", "Yes"],
            ["answer-child-questions"],
            ["answer-child-questions", "--session", "s1", "--off", "now"],
        ] {
            XCTAssertEqual(CLIMain.run(args, environment: environment), 2, args.joined(separator: " "))
        }
        XCTAssertEqual(received.count, sent, "a malformed command reaches no app")
    }

    func testQuestionsAreListedAndAFormIsAnsweredThroughTheAppsChecksForAnAnswer() async throws {
        let session = Session(title: "Worker", cwd: root.path)
        try startApp([session])
        let questions = [question("consent")]
        let links = ["link", "other-link"].map {
            var link = form($0)
            link.mode = "url"
            link.url = "https://example.com/sign-in"
            return link
        }
        let forms = [form("form"), form("unwanted"), form("strict"), toolForm("tool")] + links
        try publish(session, questions: questions, forms: forms)

        struct Listing: Decodable {
            let questions: [TrackedUserInput]
            let forms: [TrackedElicitation]
        }
        let listed = await model.questionCommand(command("questions", session: session.id))
        let listing = try JSONDecoder().decode(Listing.self, from: Data((listed.text ?? "").utf8))
        XCTAssertEqual(listing.questions, questions)
        XCTAssertEqual(listing.forms, forms)

        // With a request id only the entry of that id is listed, beside whatever else is open: a form, a
        // question, or nothing for an id that is not open. Such a reply holds the lists alone, not the setting.
        let entries: [(id: String, questions: [String], forms: [String])] = [
            ("form", [], ["form"]), ("consent", ["consent"], []), ("closed", [], []),
        ]
        for entry in entries {
            let one = await model.questionCommand(command("questions", session: session.id, requestId: entry.id))
            XCTAssertEqual(one.text?.contains("answersChildQuestions"), false, entry.id)
            let narrowed = try JSONDecoder().decode(Listing.self, from: Data((one.text ?? "").utf8))
            XCTAssertEqual(narrowed.questions.map(\.requestId), entry.questions, entry.id)
            XCTAssertEqual(narrowed.forms.map(\.requestId), entry.forms, entry.id)
        }

        // Each answer reaches the tracker as a card's does, and the command answers with the receipt.
        let outcomes: [(id: String, action: String, text: String?, handed: String, state: RemoteOperationState,
                        code: String)] = [
            ("form", "values-file", #"{"pick":"a"}"#, "accept", .applied, "applied"),
            ("unwanted", "decline", nil, "decline", .rejected, "rejected"),
        ]
        var open = forms
        for outcome in outcomes {
            let request = command(
                "answer-question", session: session.id, requestId: outcome.id, action: outcome.action,
                text: outcome.text)
            // A task made here starts on the main actor; the loop yields until it has written its handoff.
            let answer = Task { await model.questionCommand(request, pollInterval: .milliseconds(5)) }
            let file = file(session, "elicitation-response")
            for _ in 0..<20 where !FileManager.default.fileExists(atPath: file.path) { await Task.yield() }
            let handed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            XCTAssertEqual(handed["requestId"] as? String, outcome.id)
            XCTAssertEqual(handed["action"] as? String, outcome.handed, outcome.id)
            if outcome.action == "values-file" {
                XCTAssertEqual(handed["content"] as? [String: String], ["pick": "a"])
            }
            try FileManager.default.removeItem(at: file)
            receipts[session.id] = [TrackedOperationReceipt(
                operationId: handed["operationId"] as? String, conversationEpoch: "epoch",
                kind: CLISDKOperationKind.answerElicitation.rawValue, state: outcome.state,
                updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000), errorCode: nil,
                payloadFingerprint: handed["payloadFingerprint"] as? String)]
            // The tracker takes an answered question off its list before it publishes the receipt.
            open.removeAll { $0.requestId == outcome.id }
            try publish(session, questions: questions, forms: open)
            let response = await answer.value
            XCTAssertEqual(response.code, outcome.code, outcome.id)
            XCTAssertEqual(response.ok, outcome.state == .applied, outcome.id)
        }

        // What Copilot asks with choices or for a typed answer, as for a consent of its own, is answered in
        // the session: the command refuses its id whatever the answer. So is a form a parent is not told of:
        // here one that names a source, as a tool's does, and a question that opens a link. The command
        // refuses values that are not a JSON object too.
        let refusals: [(id: String, action: String, text: String?)] = [
            ("consent", "choice", "Allow once"), ("consent", "decline", nil),
            ("tool", "values-file", #"{"pick":"a"}"#), ("tool", "decline", nil),
            ("link", "decline", nil), ("other-link", "values-file", #"{"pick":"a"}"#),
            ("strict", "values-file", "[1]"),
        ]
        for (id, action, text) in refusals {
            let refused = await model.questionCommand(
                command("answer-question", session: session.id, requestId: id, action: action, text: text),
                pollInterval: .milliseconds(5))
            XCTAssertEqual(refused.code, "bad-request", "\(id) \(action)")
            XCTAssertEqual(refused.error?.contains("answered in the session"), id != "strict", id)
        }
        // Values the form does not take are refused by the app's checks.
        let unfit = await model.questionCommand(
            command("answer-question", session: session.id, requestId: "strict", action: "values-file", text: "{}"))
        XCTAssertEqual(unfit.code, "rejected")
        XCTAssertEqual(
            unfit.error,
            "The answer could not be sent. See what the session asks with: "
                + "copilot-projects questions --session \(session.id) --request-id='strict'")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(session, "elicitation-response").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(session, "user-input-response").path))

        // The user answered first, so the question is gone from the list.
        try publish(session, questions: questions)
        let late = await model.questionCommand(
            command("answer-question", session: session.id, requestId: "strict", action: "decline"))
        XCTAssertEqual(late.code, "gone")
        XCTAssertEqual(late.error, "The session lists no open question of that id.")

        // A tracker that lost its connection republishes its last list. It is not read: nothing in it can be answered.
        var disconnected = AgentActivitySnapshot.tracker(
            processing: true, error: "Connection is closed.", question: "Deploy?", owner: owners[session.id]!)
        disconnected.operationReceiptVersion = 1
        try model.publishTracker(disconnected, sessionId: session.id)
        let blind = await model.questionCommand(command("questions", session: session.id))
        XCTAssertEqual(blind.code, "busy")
        XCTAssertNil(blind.text)
        let missing = await model.questionCommand(command("questions", session: "missing"))
        XCTAssertEqual(missing.code, "gone")
    }

    func testAFormCopilotHandlesInItsTerminalIsListedAndNotAnswered() async throws {
        let session = Session(title: "Worker", cwd: root.path)
        var asked = form("synthetic::durable-ask-user::call")
        asked.message = "Rerun failed jobs?"
        asked.mode = "terminal-default"
        asked.elicitationSource = "durable-ask-user"
        asked.toolCallId = nil
        asked.schema = .object([
            "x-copilot-projects-terminal-default": .bool(true),
            "properties": .object(["rerun": .object(["type": .string("boolean"), "default": .bool(true)])]),
        ])
        var returns = 0
        // The terminal shows the question as the app requires before it presses Return for a person.
        try startApp([session]) { _ in
            RemoteElicitationTerminalTarget(
                isAtLiveBottom: true,
                screen: RemoteTerminalScreen(
                    sessionId: session.id, cols: 80, rows: 4, scrollMode: .terminal, historyStartLine: 0,
                    firstLine: 0, liveTopLine: 0, reset: true,
                    lines: ["Copilot needs information.", "Rerun failed jobs?", "❯ Yes", "  No"]),
                sendEnter: {
                    returns += 1
                    return true
                })
        }
        try publish(session, forms: [asked])
        let listed = await model.questionCommand(command("questions", session: session.id))
        XCTAssertEqual(listed.text?.contains(asked.requestId), true)

        // An answer given in the terminal counts as the user's own. So the command refuses the form's id as it
        // refuses a question's, its default included, and presses no key.
        for (action, text) in [("values-file", #"{"rerun":true}"#), ("decline", nil)] as [(String, String?)] {
            let refused = await model.questionCommand(command(
                "answer-question", session: session.id, requestId: asked.requestId, action: action, text: text))
            XCTAssertEqual(refused.code, "bad-request", action)
            XCTAssertEqual(refused.error, "That question is answered in the session, not by this command.")
        }
        XCTAssertEqual(returns, 0)
    }

    func testAParentThatAnswersItsChildrensQuestionsIsSentEachOnceAndTheChildGoesOnWaiting() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        let second = Session(title: "Second worker", cwd: root.path, parentSessionId: parent.id)
        try startApp([parent, child, second])
        // A tracker lists a question as it first read it, so each is one value here. Every text of the
        // first is marked, to show that the parent is steered with none of it.
        var first = form("first")
        first.message = "marked message"
        first.schema = .object(["type": .string("object"), "properties": .object(["marked-key": .object([
            "type": .string("string"), "title": .string("marked title"), "description": .string("marked text"),
            "enum": .array([.string("marked choice"), .string("marked other")]),
        ])])])
        let pick = form("pick"), other = form("other")
        try publish(parent)

        // A parent that does not answer for its children is sent nothing.
        try publish(child, forms: [first])
        XCTAssertEqual(status(child), .waiting)
        XCTAssertFalse(hasPrompt(parent))
        try publish(child)
        alerts.events.removeAll()

        // The parent's setting is shown with its questions. It is saved with the session, and only while it is set.
        let on = await model.questionCommand(command("answer-child-questions", session: parent.id))
        XCTAssertEqual(on.code, "on")
        let shown = await model.questionCommand(command("questions", session: parent.id))
        XCTAssertEqual(shown.text, #"{"answersChildQuestions":true,"forms":[],"questions":[]}"#)
        let state = try JSONSerialization.jsonObject(
            with: Data(contentsOf: root.appendingPathComponent("state.json"))) as? [String: Any]
        let saved = try XCTUnwrap((state?["projects"] as? [[String: Any]])?.first?["sessions"] as? [[String: Any]])
        XCTAssertEqual(saved.map { $0["answersChildQuestions"] as? Bool }, [true, nil, nil])

        // What Copilot asks with choices or for a typed answer, as it can for a consent of its own, stays
        // with the user. So does a form that names a source, as one that a tool such as an MCP server asks
        // for does, and a form that names no tool call: here one of the shape of an extension's
        // confirmation, one of the shape of a consent that Copilot asks as a form, and one whose tool call
        // id is empty. The card shows each as a form. The child waits for the user and the parent is sent
        // nothing.
        var confirmation = form("confirmation"), consent = form("share"), empty = form("empty")
        confirmation.toolCallId = nil
        confirmation.schema = .object([
            "type": .string("object"), "required": .array([.string("confirmed")]),
            "properties": .object(["confirmed": .object(["type": .string("boolean"), "default": .bool(true)])]),
        ])
        consent.toolCallId = nil
        consent.schema = .object([
            "type": .string("object"), "required": .array([.string("share")]),
            "properties": .object(["share": .object([
                "type": .string("string"), "title": .string("Share this?"), "default": .string("no"),
                "oneOf": .array([
                    .object(["const": .string("no"), "title": .string("No")]),
                    .object(["const": .string("yes"), "title": .string("Yes, and don't ask again")]),
                ]),
            ])]),
        ])
        empty.toolCallId = ""
        let kept = [toolForm("tool"), confirmation, consent, empty]
        XCTAssertTrue(kept.allSatisfy { $0.remoteRequest().form != nil })
        try publish(child, questions: [question("consent")], forms: kept)
        XCTAssertEqual(status(child), .waiting)
        XCTAssertFalse(hasPrompt(parent))
        // The command answers what a parent is told of, so it refuses each of these forms as it refuses the
        // question, and hands the child's tracker nothing.
        for id in kept.map(\.requestId) {
            let refused = await model.questionCommand(
                command("answer-question", session: child.id, requestId: id, action: "decline"),
                pollInterval: .milliseconds(5))
            XCTAssertEqual(refused.code, "bad-request", id)
            XCTAssertEqual(refused.error, "That question is answered in the session, not by this command.", id)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(child, "elicitation-response").path))
        try publish(child)
        alerts.events.removeAll()

        // The parent is steered to the question: the steer holds the commands that read it and answer it,
        // and no text of the question. The parent's tracker holds one prompt at a time, so the second
        // child's question is sent at a later pass. Until the tracker has taken that prompt the app asks
        // it for nothing, so the ledger is not written again.
        try publish(child, forms: [first])
        let ledger = try ledgerFile()
        try publish(second, forms: [pick])
        XCTAssertEqual(try ledgerFile(), ledger)
        let asked = try takePrompt(parent)
        XCTAssertEqual(asked.action.mode, .immediate)
        let prompt = try XCTUnwrap(asked.action.prompt)
        XCTAssertTrue(prompt.hasPrefix("Your child session \(child.id) asks a question"), prompt)
        XCTAssertTrue(prompt.contains("so read this one with:\n"
            + "copilot-projects questions --session \(child.id) --request-id='first'\n\n"), prompt)
        XCTAssertFalse(prompt.contains("marked"), prompt)
        XCTAssertTrue(prompt.contains(
            "copilot-projects answer-question --session \(child.id) --request-id='first' --values-file PATH"), prompt)
        XCTAssertTrue(prompt.hasSuffix("pass --decline in place of --values-file PATH.\n"
            + "Only that request is yours: the session's other questions stay with the user."), prompt)
        // Once the app holds its record of a prompt it asks the send nothing more for it, so the ledger
        // is not written again when the parent's tracker lists the receipt.
        let handed = try ledgerFile()
        let formPrompt = try XCTUnwrap(takePrompt(parent).action.prompt)
        XCTAssertTrue(formPrompt.contains(
            "copilot-projects answer-question --session \(second.id) --request-id='pick' --values-file PATH"),
            formPrompt)
        XCTAssertEqual(try ledgerFile(), handed)

        // Each child goes on waiting, with its mark and in the count, and its card is the user's to answer.
        // While the parent has its question it asks the user for nothing: no notification and no unread mark,
        // from when the parent's tracker is handed the prompt, and for a question that waits behind that prompt.
        XCTAssertEqual(status(child), .waiting)
        XCTAssertEqual(model.projects[0].sessions[1].attention, .waiting)
        XCTAssertEqual(model.projects[0].waitingCount, 2)
        XCTAssertTrue(alerts.events.isEmpty)
        XCTAssertFalse(model.projects[0].sessions[2].isUnread)

        // A question the parent's Copilot took is not sent again.
        try publish(child, forms: [first])
        XCTAssertFalse(hasPrompt(parent))

        // Neither is one whose prompt the parent's tracker refused. The parent does not have that question,
        // so the session notifies the user of it.
        try publish(second, forms: [pick, other])
        XCTAssertTrue(alerts.events.isEmpty)
        try takePrompt(parent, .rejected)
        XCTAssertEqual(alerts.events.map(\.sessionId), [second.id])
        XCTAssertEqual(alerts.events.map(\.kind), [.elicitation])
        XCTAssertTrue(model.projects[0].sessions[2].isUnread)
        try publish(second, forms: [pick, other])
        XCTAssertFalse(hasPrompt(parent))

        // A question that opens a link is answered in the session, so it is not sent.
        var link = form("link")
        link.mode = "url"
        link.url = "https://example.com/sign-in"
        try publish(second, forms: [link])
        XCTAssertFalse(hasPrompt(parent))
        try publish(second)

        // An app that starts again while the question waits finds the prompt in its ledger,
        // also when the parent's tracker no longer lists the receipt.
        receipts[parent.id] = []
        try startApp([parent, child, second])
        try publish(parent)
        try publish(child, forms: [first])
        XCTAssertFalse(hasPrompt(parent))

        // A new conversation of the parent has not seen the question, so it is sent again.
        conversations[parent.id] = "next-conversation"
        try publish(parent)
        XCTAssertEqual(try takePrompt(parent).action.prompt, prompt)
    }

    func testAChildNotifiesTheUserOnceItsParentNoLongerHasItsQuestion() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        // A worker for each case, so that a notification of one case does not count in the next.
        let workers = (0..<8).map { Session(title: "Worker \($0)", cwd: root.path, parentSessionId: parent.id) }
        try startApp([parent] + workers)
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        /// The worker asks a question and the parent's tracker takes the prompt for it.
        func ask(_ worker: Session) throws {
            try publish(worker, forms: [form(worker.id)])
            try takePrompt(parent)
        }
        var notified: [String] = []
        /// The worker has notified the user by now, and since the last case no other session has.
        func notifies(_ worker: Session, line: UInt = #line) {
            notified.append(worker.id)
            XCTAssertEqual(asks.compactMap(\.sessionId), notified, line: line)
        }

        // An idle parent has the question from when its tracker is handed the prompt, which starts its turn:
        // its last turn ended before the prompt, at a time its tracker may not know. The user who answers
        // first was asked for nothing.
        try publish(parent, turn: false)
        try publish(workers[0], forms: [form("answered")])
        try publish(parent, turn: false, transition: Date().addingTimeInterval(-60))
        try takePrompt(parent)
        try publish(workers[0])
        XCTAssertTrue(asks.isEmpty)

        // A parent has the question while its turn goes on, also past the prompt: its tracker notes when each
        // step of a turn begins. A parent that ends its turn with the question open no longer has it: the
        // session notifies then.
        try ask(workers[0])
        try publish(parent, transition: Date().addingTimeInterval(1))
        XCTAssertTrue(asks.isEmpty)
        try publish(parent, turn: false, transition: Date().addingTimeInterval(2))
        notifies(workers[0])
        XCTAssertEqual(asks.map(\.kind), [.elicitation])
        // What the parent does later does not take the question back: its next turn, and the end of that
        // turn, notify no one.
        try publish(parent)
        try publish(parent, turn: false, transition: Date().addingTimeInterval(3))
        XCTAssertEqual(asks.count, 1)
        try publish(parent)

        // A prompt whose outcome the parent's tracker does not know did not reach the parent's Copilot,
        // as far as the app can tell: the question is the user's.
        try publish(workers[1], forms: [form(workers[1].id)])
        XCTAssertEqual(asks.count, 1)
        try takePrompt(parent, .indeterminate)
        notifies(workers[1])

        // While the app has no reading of the parent, the last answer stands. For a wait that begins then
        // with another question the answer is that the parent has nothing, whatever it had of an earlier wait.
        try ask(workers[2])
        try ask(workers[3])
        try publish(workers[3])
        try model.publishTracker(snapshot(parent, age: 20), sessionId: parent.id)
        XCTAssertNil(model.projects[0].sessions[0].agentActivity)
        XCTAssertEqual(asks.count, 2)
        try publish(workers[3], forms: [form("again")])
        notifies(workers[3])
        // A wait that was interrupted and resumes with the same question is not one that begins: with no
        // reading of the parent, that question stays with the parent.
        try publish(workers[2])
        try publish(workers[2], forms: [form(workers[2].id)])
        XCTAssertEqual(asks.count, 3)
        // A parent whose Copilot is gone has no question.
        model.setLiveAgentSessionsForTesting(Set(workers.map(\.id)))
        model.reconcileStatus(now: Date())
        notifies(workers[2])
        model.setLiveAgentSessionsForTesting(Set(([parent] + workers).map(\.id)))
        // A parent that can be told of a question the user was notified of is still told, and can answer first.
        try publish(parent)
        XCTAssertTrue(try XCTUnwrap(takePrompt(parent).action.prompt).contains("--request-id='again'"))

        // Neither has a parked parent, one that no longer answers its children's questions, or a session
        // that is no longer the parent.
        try ask(workers[4])
        model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        model.reconcileStatus(now: Date())
        notifies(workers[4])
        model.projects[0].sessions[0].parked = nil

        try ask(workers[5])
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id, action: "off"))
        model.reconcileStatus(now: Date())
        notifies(workers[5])
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))

        try ask(workers[6])
        XCTAssertEqual(asks.count, 6)
        _ = model.setParentSession(projectId: nil, sessionId: workers[6].id, parentSessionId: nil)
        model.reconcileStatus(now: Date())
        notifies(workers[6])

        // A parent that waits itself is handed no prompt, so the question is the user's at once.
        try publish(parent, permissions: ["permission"])
        try publish(workers[7], forms: [form(workers[7].id)])
        XCTAssertFalse(hasPrompt(parent))
        notifies(workers[7])
    }

    func testAChildNotifiesTheUserOfWhatItsParentIsNotToldOf() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let workers = (0..<4).map { Session(title: "Worker \($0)", cwd: root.path, parentSessionId: parent.id) }
        try startApp([parent] + workers)
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        try publish(parent)
        // Each worker asks a question that the parent has.
        let forms = workers.map { form($0.id) }
        for (worker, form) in zip(workers, forms) {
            try publish(worker, forms: [form])
            try takePrompt(parent)
        }
        XCTAssertTrue(alerts.events.isEmpty)

        // A permission request is the user's. One that is approved by itself comes and goes within its
        // delay, and the question, which the parent still has, notifies no one. One that stays up notifies
        // as a permission request does, not as the question.
        let posted = expectation(description: "the second worker's permission alert")
        alerts.onPost = { if $0.kind == .permission { posted.fulfill() } }
        try publish(workers[0], forms: [forms[0]], permissions: ["approved"])
        try publish(workers[0], forms: [forms[0]])
        try publish(workers[1], forms: [forms[1]], permissions: ["asked"])
        // The test waits for the second worker's alert. The first worker's delay began before that one's, and
        // nothing orders the two timers: a notification the first worker posted later would go unseen here.
        await fulfillment(of: [posted], timeout: 5)
        XCTAssertEqual(asks.compactMap(\.sessionId), [workers[1].id])
        XCTAssertEqual(asks.map(\.kind), [.permission])

        // So is a question that Copilot asks with choices, and a form that a parent is not told of: each
        // notifies as a question when it joins the question the parent has, which the parent keeps.
        try publish(workers[2], questions: [question("consent")], forms: [forms[2]])
        try publish(workers[3], forms: [forms[3], toolForm("tool")])
        XCTAssertEqual(asks.compactMap(\.sessionId), [workers[1].id, workers[2].id, workers[3].id])
        XCTAssertEqual(asks.map(\.kind), [.permission, .elicitation, .elicitation])

        // Once the permission request is answered the parent has all that the session waits on again. So it
        // has once the user has answered a question with choices that was the user's: the third worker's next
        // heartbeat lists the form alone. Each of the three notifies of its question when the parent's turn
        // ends. The fourth worker's notification names the form the parent has, the older of its two, so it
        // still stands, and the worker does not notify again.
        try publish(workers[1], forms: [forms[1]])
        try model.publishTracker(snapshot(workers[2], forms: [forms[2]], age: 0), sessionId: workers[2].id)
        try publish(parent, turn: false, transition: Date().addingTimeInterval(1))
        XCTAssertEqual(asks.compactMap(\.sessionId), [1, 2, 3, 0, 1, 2].map { workers[$0].id })
        XCTAssertEqual(asks.dropFirst().map(\.kind), Array(repeating: StatusNotificationKind.elicitation, count: 5))
    }

    func testAPermissionRequestThatGoesBeforeTheParentsTurnEndsLeavesOneNotificationOfTheQuestion() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        try startApp([parent, child])
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        try publish(parent)
        let asked = form("asked")
        try publish(child, forms: [asked])
        try takePrompt(parent)

        // A permission request comes and goes, and then the parent's turn ends, all within the request's
        // delay. The session notifies of its question at the turn's end. What was scheduled for the request
        // went when the session asked the user for nothing again, so the request's timer posts nothing more.
        try publish(child, forms: [asked], permissions: ["approved"])
        try publish(child, forms: [asked])
        try publish(parent, turn: false, transition: Date().addingTimeInterval(1))
        XCTAssertEqual(asks.compactMap(\.sessionId), [child.id])
        // The test waits for the alert of a request of the parent's own. The child's delay began before that
        // one's, and nothing orders the two timers: a notification the child posted later would go unseen here.
        let posted = expectation(description: "the parent's permission alert")
        alerts.onPost = { if $0.kind == .permission { posted.fulfill() } }
        try publish(parent, permissions: ["asked"])
        await fulfillment(of: [posted], timeout: 5)
        XCTAssertEqual(asks.compactMap(\.sessionId), [child.id, parent.id])
        XCTAssertEqual(asks.map(\.kind), [.elicitation, .permission])
    }

    func testAChildNotifiesOfAQuestionItsParentGivesUpWhileItWaitsOnTheUserForSomethingElse() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let workers = (0..<4).map { Session(title: "Worker \($0)", cwd: root.path, parentSessionId: parent.id) }
        let busy = Session(title: "Busy orchestrator", cwd: root.path)
        let late = Session(title: "Late worker", cwd: root.path, parentSessionId: busy.id)
        let told = Session(title: "Told worker", cwd: root.path, parentSessionId: busy.id)
        try startApp([parent] + workers + [busy, late, told])
        for answering in [parent, busy] {
            _ = await model.questionCommand(command("answer-child-questions", session: answering.id))
        }
        try publish(parent)
        let forms = workers.map { form($0.id) }
        let choice = question("consent")
        // The third worker asks a question with choices first, which is the user's and notifies. The parent is
        // then handed each worker's form.
        try publish(workers[2], questions: [choice])
        for (worker, form) in zip(workers, forms) {
            try publish(worker, questions: worker.id == workers[2].id ? [choice] : [], forms: [form])
            try takePrompt(parent)
        }
        // The first and the fourth worker go on to ask for a permission, and the second asks a question with
        // choices, which notifies.
        try publish(workers[0], forms: [forms[0]], permissions: ["asked"])
        try publish(workers[1], questions: [choice], forms: [forms[1]])
        try publish(workers[3], forms: [forms[3]], permissions: ["asked"])
        XCTAssertEqual(asks.compactMap(\.sessionId), [workers[2].id, workers[1].id])

        // The fourth worker's permission request is answered while the app has no reading of the parent: the
        // parent still has that worker's form, as far as the app can tell.
        try model.publishTracker(snapshot(parent, age: 20), sessionId: parent.id)
        try publish(workers[3], forms: [forms[3]])
        XCTAssertEqual(asks.count, 2)
        // The reading returns, and the parent's turn has ended. The first worker notifies of its question
        // though it still waits on the user for a permission, and so does the fourth. The other two each have
        // a notification of a question up, so the user is asked already.
        try publish(parent, turn: false, transition: Date().addingTimeInterval(1))
        XCTAssertEqual(asks.compactMap(\.sessionId), [2, 1, 0, 3].map { workers[$0].id })
        // Once the user has answered a worker's question with choices, the worker's next heartbeat lists the
        // form alone, which the parent has given up: the worker notifies of it.
        for worker in [1, 2] {
            try model.publishTracker(
                snapshot(workers[worker], forms: [forms[worker]], age: 0), sessionId: workers[worker].id)
        }
        XCTAssertEqual(asks.compactMap(\.sessionId), [2, 1, 0, 3, 1, 2].map { workers[$0].id })
        XCTAssertEqual(asks.map(\.kind), Array(repeating: StatusNotificationKind.elicitation, count: 6))

        // A form that joins a wait which has asked the user posts nothing, as without the setting, when its
        // parent cannot be handed it: the parent never had it. Another worker's form that the parent cannot
        // be handed notifies, as the first prompt of its wait.
        try publish(busy, permissions: ["own"])
        try publish(late, permissions: ["asked"])
        try publish(late, forms: [form("late")], permissions: ["asked"])
        try publish(told, forms: [form("told")])
        XCTAssertFalse(hasPrompt(busy))
        XCTAssertEqual(asks.compactMap(\.sessionId).dropFirst(6), [told.id])
        // The parent takes both forms once it can. It then answers the one that joined the permission request,
        // while that worker asks a question with choices: the form is not given up, and the question is one
        // more prompt of a wait that has asked the user. So is a question that the other worker goes on to
        // ask: its notification of the form still stands, though the parent has the form now.
        try publish(busy)
        try takePrompt(busy)
        try takePrompt(busy)
        try publish(late, questions: [choice], permissions: ["asked"])
        try publish(told, questions: [choice], forms: [form("told")])
        XCTAssertEqual(asks.count, 7)
    }

    func testAParentThatLeavesItsTurnUnheardNoLongerHasTheQuestion() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        try startApp([parent, child])
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        let earlier = Date().addingTimeInterval(-60)
        try publish(parent, transition: earlier)
        try publish(child, forms: [form("asked")])
        try takePrompt(parent)
        XCTAssertTrue(asks.isEmpty)
        // A tracker that hears no event of the turn ends it at its second idle reading running, and leaves the
        // time of the last transition as it was: here from before the prompt.
        try publish(parent, turn: false, transition: earlier)
        XCTAssertEqual(asks.compactMap(\.sessionId), [child.id])
    }

    func testAPromptHandedOverAsTheParentsTurnEndsStaysWithTheParent() async throws {
        let parents = (0..<2).map { Session(title: "Orchestrator \($0)", cwd: root.path) }
        let children = parents.map { Session(title: "Worker", cwd: root.path, parentSessionId: $0.id) }
        try startApp(parents + children)
        for parent in parents {
            _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
            try publish(parent)
        }
        // Another prompt lies in the parent's file, so the form waits behind it.
        try Data("{}".utf8).write(to: file(parents[0], "session-send"))
        try publish(children[0], forms: [form("asked")])
        // That prompt goes and the parent's turn ends. No scan has read either when a status pass hands the
        // form over: the app's reading still shows the parent in its turn.
        try FileManager.default.removeItem(at: file(parents[0], "session-send"))
        try JSONEncoder().encode(snapshot(parents[0], turn: false))
            .write(to: file(parents[0], "agent-activity"), options: .atomic)
        model.reconcileStatus(now: Date())
        XCTAssertTrue(hasPrompt(parents[0]))
        // A pass with no scan before it still holds that reading. The next scan reads the idle parent. No
        // reading showed it in a turn with the prompt applied, so it has not begun the turn the prompt
        // starts, and it has the question.
        model.reconcileStatus(now: Date())
        try model.publishTracker(snapshot(parents[0], turn: false, age: 0), sessionId: parents[0].id)
        XCTAssertTrue(asks.isEmpty)
        // Its tracker applies the prompt and has not heard the turn begin yet: the parent still has it.
        try takePrompt(parents[0], turn: false)
        XCTAssertTrue(asks.isEmpty)

        // The other parent's tracker has heard no event of its turn's end. It accepts the prompt, and a
        // heartbeat written after the hand-over still shows the turn. The next ends it, and the parent has
        // the question in the same way.
        try publish(children[1], forms: [form("asked")])
        try takePrompt(parents[1], .accepted)
        try model.publishTracker(snapshot(parents[1], age: 0), sessionId: parents[1].id)
        try model.publishTracker(snapshot(parents[1], turn: false, age: 0), sessionId: parents[1].id)
        XCTAssertTrue(asks.isEmpty)
    }

    func testAFormTheParentGivesUpIsToldFromTheSessionsOtherForms() async throws {
        let parents = (0..<3).map { Session(title: "Orchestrator \($0)", cwd: root.path) }
        let children = parents.map { Session(title: "Worker", cwd: root.path, parentSessionId: $0.id) }
        try startApp(parents + children)
        let first = form("first"), second = form("second"), choice = question("consent")
        for (parent, child) in zip(parents, children) {
            _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
            try publish(parent)
            try publish(child, forms: [first])
        }
        // The parent has a form of a session that also waits on the user for a permission request. A second
        // form joins, which the parent cannot be handed: it waits itself by then. The parent still has the
        // first, wherever the tracker lists it, so none is given up, and the second is one more prompt of a
        // wait that has asked the user.
        try takePrompt(parents[0])
        try publish(children[0], forms: [first], permissions: ["asked"])
        try publish(parents[0], permissions: ["own"])
        try publish(children[0], forms: [second, first], permissions: ["asked"])
        XCTAssertTrue(asks.isEmpty)

        // The parent answers its form while a notification of a question with choices is up, and a form
        // joins that it cannot be handed. Once the user has answered the question with choices no form is
        // given up: the parent never had the one that is left.
        try takePrompt(parents[1])
        try publish(children[1], questions: [choice], forms: [first])
        try publish(children[1], questions: [choice])
        try publish(parents[1], permissions: ["own"])
        try publish(children[1], questions: [choice], forms: [second])
        try model.publishTracker(snapshot(children[1], forms: [second], age: 0), sessionId: children[1].id)
        XCTAssertEqual(asks.compactMap(\.sessionId), [children[1].id])

        // The parent's tracker refuses the prompt for one form, which notifies. The parent is handed a second
        // form and ends its turn. Once the user has answered the first form, the session notifies of the
        // second, which the parent has given up.
        try takePrompt(parents[2], .rejected)
        try publish(children[2], forms: [first, second])
        try takePrompt(parents[2])
        try publish(parents[2], turn: false, transition: Date().addingTimeInterval(1))
        XCTAssertEqual(asks.compactMap(\.sessionId), [children[1].id, children[2].id])
        try model.publishTracker(snapshot(children[2], forms: [second], age: 0), sessionId: children[2].id)
        XCTAssertEqual(asks.compactMap(\.sessionId), [children[1].id, children[2].id, children[2].id])
    }

    func testAQuestionWhosePromptTheAppCannotRecordIsTheUsers() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        try startApp([parent, child])
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        try publish(parent)
        // The app cannot read its ledger, so it sends nothing: it could not tell a prompt it had sent before.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("ledger.json"), withIntermediateDirectories: false)
        try publish(child, forms: [form("asked")])
        XCTAssertFalse(hasPrompt(parent))
        XCTAssertEqual(asks.compactMap(\.sessionId), [child.id])
    }

    func testAPermissionRequestsTimerPostsNoNotificationOfAQuestionTheParentHas() async throws {
        let parents = (0..<3).map { Session(title: "Orchestrator \($0)", cwd: root.path) }
        let children = parents.map { Session(title: "Worker", cwd: root.path, parentSessionId: $0.id) }
        let other = Session(title: "Other", cwd: root.path)
        try startApp(parents + children + [other])
        let asked = form("asked")
        for (parent, child) in zip(parents, children) {
            _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
            try publish(parent)
            try publish(child, forms: [asked])
            try takePrompt(parent)
        }
        /// The child's permission request leaves its tracker's file, or `permissions` join it there, and no scan
        /// reads that before the timer of the child's earlier request. The test waits for the alert of a
        /// request of another session. The child's delay began before that one's, and nothing orders the two
        /// timers: a notification the child posted later would go unseen here.
        func permissionGoesUnscanned(_ child: Session, permissions: [String] = []) async throws {
            let posted = expectation(description: "the other session's permission alert")
            alerts.onPost = { if $0.kind == .permission, $0.sessionId == other.id { posted.fulfill() } }
            try publish(other)
            try publish(other, permissions: ["asked"])
            try JSONEncoder().encode(snapshot(child, forms: [asked], permissions: permissions))
                .write(to: file(child, "agent-activity"), options: .atomic)
            await fulfillment(of: [posted], timeout: 5)
        }

        // The parent has the question, so the timer of a request that went posts nothing for it. The session
        // notifies when the parent's turn ends.
        try publish(children[0], forms: [asked], permissions: ["approved"])
        try await permissionGoesUnscanned(children[0])
        XCTAssertEqual(asks.compactMap(\.sessionId), [other.id])
        try publish(parents[0], turn: false, transition: Date().addingTimeInterval(1))
        XCTAssertEqual(asks.compactMap(\.sessionId), [other.id, children[0].id])
        XCTAssertEqual(asks.map(\.kind), [.permission, .elicitation])

        // A question with choices that joined as the request went is the user's, whatever the parent has: the
        // request's timer posts the notification of it, as it does without the setting.
        try publish(children[1], forms: [asked], permissions: ["approved"])
        let notified = expectation(description: "the notification of the question with choices")
        alerts.onPost = { if $0.kind == .elicitation, $0.sessionId == children[1].id { notified.fulfill() } }
        try JSONEncoder().encode(snapshot(children[1], questions: [question("consent")], forms: [asked]))
            .write(to: file(children[1], "agent-activity"), options: .atomic)
        await fulfillment(of: [notified], timeout: 5)

        // A request that went leaves the parent with all the session asks, and what was scheduled for the
        // request goes with it. So its timer posts nothing for a second request that no scan has read yet.
        try publish(children[2], forms: [asked], permissions: ["approved"])
        try publish(children[2], forms: [asked])
        let posted = asks.count
        try await permissionGoesUnscanned(children[2], permissions: ["second"])
        XCTAssertEqual(asks.compactMap(\.sessionId).dropFirst(posted), [other.id])
    }

    func testAPermissionRequestsTimerNotifiesOfAQuestionThoughAnOlderNotificationStands() async throws {
        let alone = Session(title: "Worker", cwd: root.path)
        try startApp([alone])
        // The session notifies of a question that its tracker lists under an id it cannot follow. The app's
        // record of that notification stands until the turn ends, also once the question is answered.
        try publish(alone, questions: [question(NotificationReplyResolver.syntheticRequestPrefix + "call")])
        try publish(alone)
        XCTAssertEqual(asks.map(\.kind), [.elicitation])
        // Later in that turn a permission request comes and goes within its delay, and a question joins, with
        // no scan between. The request's timer posts the question's notification all the same.
        try publish(alone, permissions: ["approved"])
        let notified = expectation(description: "the notification of the question that joined")
        alerts.onPost = { if $0.kind == .elicitation { notified.fulfill() } }
        try JSONEncoder().encode(snapshot(alone, questions: [question("consent")]))
            .write(to: file(alone, "agent-activity"), options: .atomic)
        await fulfillment(of: [notified], timeout: 5)
    }

    func testWhatJoinsAWaitOnABudgetDecisionIsOneMorePromptOfThatWait() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let alone = Session(title: "Alone", cwd: root.path)
        let waits = [alone, Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)]
        let other = Session(title: "Other", cwd: root.path)
        try startApp([parent, other] + waits)
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        try publish(parent)
        /// The session waits on a budget decision, and on what joins it.
        func decides(_ session: Session, questions: [TrackedUserInput] = [], permissions: [String] = []) throws {
            var waiting = snapshot(session, questions: questions, permissions: permissions)
            waiting.workflow = RemoteSessionWorkflow(
                observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000), capabilities: [], sendReady: false,
                budgetRequest: RemoteBudgetRequest(requestId: "budget", maxAiCredits: 30, usedAiCredits: 31))
            try model.publishTracker(waiting, sessionId: session.id)
        }
        // A wait on a budget decision has asked the user, with the notification of the budget. It lists no form,
        // so no parent has anything of it, with the setting or without. A question that joins it is one more
        // prompt of that wait, and so is a permission request.
        for session in waits {
            try decides(session)
            try decides(session, questions: [question("consent")])
            try decides(session)
            try decides(session, permissions: ["asked"])
        }
        // The test waits for the alert of a request of another session. The delay of each request above began
        // before that one's, and nothing orders the timers: a notification posted later would go unseen here.
        let posted = expectation(description: "the other session's permission alert")
        alerts.onPost = { if $0.kind == .permission, $0.sessionId == other.id { posted.fulfill() } }
        try publish(other)
        try publish(other, permissions: ["asked"])
        await fulfillment(of: [posted], timeout: 5)
        XCTAssertEqual(asks.compactMap(\.sessionId), waits.map(\.id) + [other.id])
    }

    func testAQuestionItsParentHadWhenTheAppQuitNotifiesOnceTheParentNoLongerHasIt() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        let second = Session(title: "Second worker", cwd: root.path, parentSessionId: parent.id)
        let third = Session(title: "Third worker", cwd: root.path, parentSessionId: parent.id)
        try startApp([parent, child, second, third])
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        try publish(parent)
        // The parent has the first worker's question. Its tracker refused the prompt for the second
        // worker's and does not know the outcome of the third worker's, and those two notified the user.
        try publish(child, forms: [form("asked")])
        try takePrompt(parent)
        try publish(second, forms: [form("refused")])
        try takePrompt(parent, .rejected)
        try publish(third, forms: [form("unknown")])
        try takePrompt(parent, .indeterminate)
        XCTAssertEqual(alerts.events.map(\.sessionId), [second.id, third.id])

        // The app starts again and holds the prompts only in its ledger. The parent's turn ended meanwhile, and
        // its tracker offers no send yet. The first pass of an app that starts notifies no one: it asks the
        // send what the parent was sent, and leaves each of those questions with the parent.
        try startApp([parent, child, second, third])
        model.launchScanPending = true
        try model.publishTracker(
            snapshot(parent, sends: false, turn: false, transition: Date().addingTimeInterval(1)),
            sessionId: parent.id)
        XCTAssertEqual(status(child), .waiting)
        XCTAssertTrue(alerts.events.isEmpty)
        // The next pass finds that the parent has none of them, and each session notifies. The other two
        // workers notify once more: a prompt can also be refused while the app is not running.
        model.reconcileStatus(now: Date())
        XCTAssertEqual(asks.compactMap(\.sessionId), [child.id, second.id, third.id])

        // An app that starts with no reading of the parent, whose Copilot is gone or not, cannot tell what the
        // parent has. Its first pass carries each wait as the parent's, and the pass that finds the parent
        // gone notifies: once more of a question that had notified before the app quit.
        for goneAtTheStart in [true, false] {
            try startApp([parent, child, second, third])
            model.launchScanPending = true
            if goneAtTheStart { model.setLiveAgentSessionsForTesting([child.id, second.id, third.id]) }
            try model.publishTracker(snapshot(parent, age: 20), sessionId: parent.id)
            XCTAssertTrue(alerts.events.isEmpty)
            // A parent that was gone at the start is found gone at the next pass, the other one later.
            model.reconcileStatus(now: Date())
            XCTAssertEqual(asks.compactMap(\.sessionId), goneAtTheStart ? [child.id, second.id, third.id] : [])
            model.setLiveAgentSessionsForTesting([child.id, second.id, third.id])
            model.reconcileStatus(now: Date())
            XCTAssertEqual(asks.compactMap(\.sessionId), [child.id, second.id, third.id])
        }
    }

    func testAfterTheAppStartsAgainTheParentHasOnlyAQuestionWhosePromptItsTrackerWasHanded() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        try startApp([parent, child])
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        try publish(parent)
        try publish(child, forms: [form("asked")])
        let ledger = root.appendingPathComponent("ledger.json")
        let queued = try String(contentsOf: ledger, encoding: .utf8)
        try takePrompt(parent)
        /// The app starts again with the parent in its turn, and the pass after its first one runs.
        func startAgain() throws {
            try startApp([parent, child])
            model.launchScanPending = true
            try publish(parent)
            XCTAssertTrue(alerts.events.isEmpty)
            model.reconcileStatus(now: Date())
        }
        // The parent's tracker lists that it took the prompt, so the app's record of it says delivered: the
        // parent has the question.
        try startAgain()
        XCTAssertTrue(alerts.events.isEmpty)
        // An app that quit after it saved the prompt's record and before it handed the prompt over left the
        // record pending. A record that an earlier start of the app saved as rejected says so, also when the
        // tracker no longer lists the receipt. The parent has neither question.
        receipts[parent.id] = []
        for state in ["pending", "rejected"] {
            try queued.replacingOccurrences(of: "\"queued\"", with: "\"\(state)\"")
                .write(to: ledger, atomically: true, encoding: .utf8)
            try startAgain()
            XCTAssertEqual(asks.compactMap(\.sessionId), [child.id], state)
        }
    }

    func testARefusedSendIsNotFollowedByAnAskForTheNextForm() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        try startApp([parent, child])
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        try publish(parent)
        // The parent's Copilot takes the prompt for one form and the app starts again. It then holds that
        // prompt only in its ledger, and asking the send for it writes the ledger.
        let taken = form("taken")
        try publish(child, forms: [taken])
        try takePrompt(parent)
        try publish(child)
        try startApp([parent, child])
        try publish(parent)
        // Of the two forms ahead of it one is sent. By the next status passes the parent's tracker is not
        // ready, and then offers no send, which the app has not scanned, so the send refuses the other as busy
        // and then as one that takes no prompt. Each time the app asks for nothing more.
        try publish(child, forms: [form("sent"), form("refused"), taken])
        XCTAssertTrue(alerts.events.isEmpty)
        try FileManager.default.removeItem(at: file(parent, "session-send"))
        for reading in [snapshot(parent, ready: false), snapshot(parent, sends: false)] {
            try JSONEncoder().encode(reading).write(to: file(parent, "agent-activity"), options: .atomic)
            let ledger = try ledgerFile()
            model.reconcileStatus(now: Date())
            XCTAssertEqual(try ledgerFile(), ledger)
            XCTAssertFalse(hasPrompt(parent))
        }
        // The parent was not handed that form, so the session notifies the user, once.
        XCTAssertEqual(alerts.events.map(\.sessionId), [child.id])
    }

    func testASettingThatCouldNotBeSavedIsRefusedAndStaysAsItWas() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        try startApp([parent])
        try publish(parent)
        // A folder in the place of the state file, so the workspace cannot be saved.
        let state = root.appendingPathComponent("state.json")
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        let unsaved = await model.questionCommand(command("answer-child-questions", session: parent.id))
        XCTAssertEqual(unsaved.code, "persistence-unavailable")
        XCTAssertEqual(unsaved.error, "The workspace could not be saved, so the setting is as it was.")
        let shown = await model.questionCommand(command("questions", session: parent.id))
        XCTAssertEqual(shown.text, #"{"answersChildQuestions":false,"forms":[],"questions":[]}"#)
    }

    func testAParentIsSentAQuestionWhenItCanTakeIt() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        let stepparent = Session(title: "Second orchestrator", cwd: root.path)
        try startApp([parent, child, stepparent])
        for session in [parent, stepparent] {
            _ = await model.questionCommand(command("answer-child-questions", session: session.id))
        }
        let asking = form("asking")

        // A parent with no Copilot running takes no prompt. Neither does one whose reading takes no send
        // now, because its tracker offers none yet or holds a request it does not list. The app asks nothing
        // for such a parent, so it reads nothing for it: not the file that takes a send by now. Once the app
        // has scanned that file, the parent is sent the question.
        try publish(child, forms: [asking])
        XCTAssertFalse(hasPrompt(parent))
        for reading in [snapshot(parent, sends: false), snapshot(parent, ready: false)] {
            try model.publishTracker(reading, sessionId: parent.id)
            try JSONEncoder().encode(snapshot(parent)).write(to: file(parent, "agent-activity"), options: .atomic)
            model.reconcileStatus(now: Date())
            XCTAssertFalse(hasPrompt(parent))
        }
        model.refreshAgentActivitySnapshots()
        XCTAssertTrue(hasPrompt(parent))

        try takePrompt(parent)

        // A parent that waits for the user is busy. It is sent the question once it no longer waits.
        try publish(parent, permissions: ["permission"])
        try publish(child, forms: [asking, form("while-busy")])
        XCTAssertFalse(hasPrompt(parent))
        try publish(parent)
        XCTAssertTrue(try XCTUnwrap(takePrompt(parent).action.prompt).contains("--request-id='while-busy'"))

        // The parent's tracker holds one prompt when the child asks again. The tracker takes that prompt and
        // the parent starts a new conversation, and a status pass runs before the app has scanned either. The
        // next prompt was made for the old conversation, so it is not sent into the new one: the new one is
        // asked once.
        try publish(child, forms: [asking, form("held"), form("at-the-change")])
        try FileManager.default.removeItem(at: file(parent, "session-send"))
        conversations[parent.id] = "next-conversation"
        try JSONEncoder().encode(snapshot(parent)).write(to: file(parent, "agent-activity"), options: .atomic)
        model.reconcileStatus(now: Date())
        XCTAssertFalse(hasPrompt(parent))
        model.refreshAgentActivitySnapshots()
        for id in ["asking", "held", "at-the-change"] {
            XCTAssertTrue(try XCTUnwrap(takePrompt(parent).action.prompt).contains("--request-id='\(id)'"))
        }
        XCTAssertFalse(hasPrompt(parent))

        // A parked parent is not woken, and is sent nothing while it is parked.
        model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        try publish(child, forms: [asking, form("while-parked")])
        XCTAssertEqual(model.parkedState(parent.id), .parked)
        let listing = await model.questionCommand(command("questions", session: parent.id))
        XCTAssertEqual(listing.code, "parked")
        XCTAssertFalse(hasPrompt(parent))
        model.projects[0].sessions[0].parked = nil
        try publish(child, forms: [asking, form("while-parked")])
        XCTAssertTrue(try XCTUnwrap(takePrompt(parent).action.prompt).contains("--request-id='while-parked'"))

        // With the setting off, nothing is sent.
        let off = await model.questionCommand(command("answer-child-questions", session: parent.id, action: "off"))
        XCTAssertEqual(off.code, "off")
        try publish(child, forms: [asking, form("after-off")])
        XCTAssertFalse(hasPrompt(parent))

        // Grouped under another parent that answers, in a conversation of the same name, the question
        // is sent to that parent.
        conversations[stepparent.id] = "next-conversation"
        try publish(stepparent)
        _ = model.setParentSession(projectId: nil, sessionId: child.id, parentSessionId: stepparent.id)
        try publish(child, forms: [asking])
        XCTAssertTrue(try XCTUnwrap(takePrompt(stepparent).action.prompt).contains("--request-id='asking'"))

        // The setting is not saved once it is off.
        _ = await model.questionCommand(command("answer-child-questions", session: stepparent.id, action: "off"))
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("state.json"), encoding: .utf8)
            .contains("answersChildQuestions"))
    }
}
