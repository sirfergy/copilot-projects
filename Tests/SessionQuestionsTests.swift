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
        func post(_ event: NotificationEvent) { events.append(event) }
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
            elicitationReplyRetryDelaysNanoseconds: [],
            isAppActive: { false },
            agentActivityDirectory: root, resumeMarkerDirectory: root, remoteElicitationTarget: terminal,
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json"))
        )
        model.setLiveAgentSessionsForTesting(Set(sessions.map(\.id)))
        alerts = AlertSpy()
        model.attach(notifications: alerts)
    }

    /// What a session's tracker lists in the middle of a turn: a tracker that takes answers and, unless
    /// `sends` is false, prompts. `ready` is false for one that holds a request it does not list.
    private func snapshot(
        _ session: Session, questions: [TrackedUserInput] = [], forms: [TrackedElicitation] = [],
        permissions: [String] = [], sends: Bool = true, ready: Bool = true
    ) -> AgentActivitySnapshot {
        let now = Date()
        let owner = owners[session.id] ?? UUID().uuidString.lowercased()
        owners[session.id] = owner
        var snapshot = AgentActivitySnapshot.tracker(processing: true, permissions: permissions, owner: owner, at: now)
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
        permissions: [String] = []
    ) throws {
        try model.publishTracker(
            snapshot(session, questions: questions, forms: forms, permissions: permissions),
            sessionId: session.id)
    }

    private func status(_ session: Session) -> SessionStatus? {
        model.projects[0].sessions.first { $0.id == session.id }?.status
    }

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

    /// The session's tracker takes the prompt handed to it and lists its receipt.
    @discardableResult
    private func takePrompt(_ session: Session, _ state: RemoteOperationState = .applied) throws -> SendHandoff {
        let url = file(session, "session-send")
        let handed = try JSONDecoder().decode(SendHandoff.self, from: Data(contentsOf: url))
        try FileManager.default.removeItem(at: url)
        receipts[session.id, default: []].append(TrackedOperationReceipt(
            operationId: handed.operationId, conversationEpoch: conversations[session.id] ?? "epoch",
            kind: CLISDKOperationKind.sessionSend.rawValue, state: state,
            updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
            errorCode: state == .rejected ? "target-unavailable" : nil,
            payloadFingerprint: handed.payloadFingerprint))
        try publish(session)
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

        // The child goes on waiting for the user, with its mark and its notification, also once the
        // parent's Copilot has taken the question.
        XCTAssertEqual(status(child), .waiting)
        XCTAssertEqual(model.projects[0].sessions[1].attention, .waiting)
        XCTAssertEqual(model.projects[0].waitingCount, 2)
        XCTAssertEqual(alerts.events.map(\.sessionId), [child.id, second.id])

        // A question the parent's Copilot took is not sent again.
        try publish(child, forms: [first])
        XCTAssertFalse(hasPrompt(parent))

        // Neither is one whose prompt the parent's tracker refused.
        try publish(second, forms: [pick, other])
        try takePrompt(parent, .rejected)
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
        // Of the two forms ahead of it one is sent. By the next status pass the parent's tracker takes no
        // prompt, which the app has not scanned, so the send refuses the other. The app asks for nothing more.
        try publish(child, forms: [form("sent"), form("refused"), taken])
        try FileManager.default.removeItem(at: file(parent, "session-send"))
        try JSONEncoder().encode(snapshot(parent, ready: false))
            .write(to: file(parent, "agent-activity"), options: .atomic)
        let ledger = try ledgerFile()
        model.reconcileStatus(now: Date())
        XCTAssertEqual(try ledgerFile(), ledger)
        XCTAssertFalse(hasPrompt(parent))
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
