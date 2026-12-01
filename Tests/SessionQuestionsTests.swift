import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// The scripted question commands, and a parent session that answers its children's questions.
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

    /// An app instance over the saved sessions, in the background, with every Copilot running.
    private func makeModel(_ sessions: [Session]) throws -> (model: AppModel, alerts: AlertSpy) {
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        if !FileManager.default.fileExists(atPath: root.appendingPathComponent("state.json").path) {
            try repository.save(PersistedState(
                projects: [Project(name: "Fleet", cwd: root.path, sessions: sessions)], selectedProjectId: nil))
        }
        let model = AppModel(
            stateRepository: repository,
            elicitationReplyRetryDelaysNanoseconds: [],
            isAppActive: { false },
            agentActivityDirectory: root, resumeMarkerDirectory: root,
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json"))
        )
        model.setLiveAgentSessionsForTesting(Set(sessions.map(\.id)))
        let alerts = AlertSpy()
        model.attach(notifications: alerts)
        return (model, alerts)
    }

    /// What a tracker that takes answers and prompts publishes in the middle of a turn.
    private func tracker(
        owner: String, questions: [TrackedUserInput] = [], forms: [TrackedElicitation] = [],
        permissions: [String] = [], receipts: [TrackedOperationReceipt] = []
    ) -> AgentActivitySnapshot {
        let now = Date()
        var snapshot = AgentActivitySnapshot.tracker(processing: true, permissions: permissions, owner: owner, at: now)
        snapshot.trackedUserInputs = questions
        snapshot.trackedElicitations = forms
        snapshot.operationReceiptVersion = 1
        snapshot.operationReceipts = receipts
        snapshot.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000) - 1_000,
            capabilities: [RemoteSessionActionKind.send.rawValue], sendReady: true, limitsKnown: true)
        return snapshot
    }

    private func question(_ id: String, _ text: String = "Deploy?") -> TrackedUserInput {
        TrackedUserInput(
            requestId: id, question: text, choices: ["Yes", "No"], allowFreeform: false,
            requestedAt: Date().ISO8601Format())
    }

    private func form(_ id: String) -> TrackedElicitation {
        TrackedElicitation(
            requestId: id, message: "Which one?", mode: nil, url: nil,
            schema: .object([
                "type": .string("object"), "required": .array([.string("pick")]),
                "properties": .object(["pick": .object([
                    "type": .string("string"), "enum": .array([.string("a"), .string("b")]),
                ])]),
            ]),
            elicitationSource: nil, requestedAt: Date().ISO8601Format())
    }

    private func handoff(_ sessionId: String, _ name: String) -> URL {
        root.appendingPathComponent("\(sessionId).\(name).json")
    }

    /// The prompt handed to a session's tracker, which this takes as the tracker would.
    private func takeSend(_ sessionId: String) throws -> SendHandoff {
        let url = handoff(sessionId, "session-send")
        let handed = try JSONDecoder().decode(SendHandoff.self, from: Data(contentsOf: url))
        try FileManager.default.removeItem(at: url)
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

        XCTAssertEqual(CLIMain.run(["questions", "--session", "s1", "--project", "p1"], environment: environment), 0)
        XCTAssertEqual(received.last?.command, "questions")
        XCTAssertEqual(received.last?.sessionId, "s1")
        XCTAssertEqual(received.last?.projectId, "p1")
        XCTAssertNil(received.last?.action)

        // Each kind of answer names itself, and a values file is sent as its text.
        let answerQuestion = ["answer-question", "--session", "s1", "--request-id", "q1"]
        let answers: [(flags: [String], action: String, text: String)] = [
            (["--choice", "Yes"], "choice", "Yes"),
            (["--text", "Use the other one"], "text", "Use the other one"),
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

        XCTAssertEqual(CLIMain.run(["answer-child-questions", "--session", "s1"], environment: environment), 0)
        XCTAssertEqual(received.last?.command, "answer-child-questions")
        XCTAssertNil(received.last?.action)
        XCTAssertEqual(CLIMain.run(["answer-child-questions", "--session", "s1", "--off"], environment: environment), 0)
        XCTAssertEqual(received.last?.action, "off")

        // A question that is no longer waiting, and an answer that does not fit it, have their own exit codes.
        for (code, status) in [("gone", Int32(4)), ("invalid", 7)] {
            nextResponse = .failure("refused", code: code)
            XCTAssertEqual(CLIMain.run(answerQuestion + ["--decline"], environment: environment), status)
        }

        let sent = received.count
        for args in [
            ["questions"],
            ["questions", "--session", "s1", "--request-id", "q1"],
            ["answer-question", "--session", "s1", "--choice", "Yes"],
            answerQuestion,
            answerQuestion + ["--choice", "Yes", "--decline"],
            answerQuestion + ["--choice"],
            answerQuestion + ["--decline", "now"],
            answerQuestion + ["--values-file", root.appendingPathComponent("missing.json").path],
            ["answer-child-questions"],
            ["answer-child-questions", "--session", "s1", "--off", "now"],
        ] {
            XCTAssertEqual(CLIMain.run(args, environment: environment), 2, args.joined(separator: " "))
        }
        XCTAssertEqual(received.count, sent, "a malformed command reaches no app")
    }

    func testQuestionsAreListedAndAnsweredAsTheSessionsCardAnswersThem() async throws {
        let session = Session(title: "Worker", cwd: root.path)
        let model = try makeModel([session]).model
        let owner = UUID().uuidString.lowercased()
        var snapshot = tracker(
            owner: owner, questions: [question("ask"), question("other")],
            forms: [form("form"), form("unwanted"), form("strict")])
        try model.publishTracker(snapshot, sessionId: session.id)

        struct Listing: Decodable {
            let questions: [TrackedUserInput]
            let forms: [TrackedElicitation]
        }
        let listed = await model.questionCommand(command("questions", session: session.id))
        let listing = try JSONDecoder().decode(Listing.self, from: Data((listed.text ?? "").utf8))
        XCTAssertEqual(listing.questions, snapshot.trackedUserInputs)
        XCTAssertEqual(listing.forms, snapshot.trackedElicitations)

        // Each answer reaches the tracker as the card's does, and the command answers with the receipt.
        let outcomes: [(id: String, action: String, text: String?, file: String, kind: CLISDKOperationKind,
                        handed: [String: String], state: RemoteOperationState, code: String)] = [
            ("ask", "choice", "Yes", "user-input-response", .answerUserInput, ["answer": "Yes"], .applied, "applied"),
            ("form", "values-file", #"{"pick":"a"}"#, "elicitation-response", .answerElicitation,
             ["action": "accept"], .applied, "applied"),
            ("unwanted", "decline", nil, "elicitation-response", .answerElicitation,
             ["action": "decline"], .rejected, "rejected"),
        ]
        for outcome in outcomes {
            let request = command(
                "answer-question", session: session.id, requestId: outcome.id, action: outcome.action,
                text: outcome.text)
            // A task made here starts on the main actor, so one yield lets it write its handoff.
            let answer = Task { await model.questionCommand(request, pollInterval: .milliseconds(5)) }
            let file = handoff(session.id, outcome.file)
            for _ in 0..<20 where !FileManager.default.fileExists(atPath: file.path) { await Task.yield() }
            let handed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            XCTAssertEqual(handed["requestId"] as? String, outcome.id)
            for (key, value) in outcome.handed { XCTAssertEqual(handed[key] as? String, value, outcome.id) }
            if outcome.action == "values-file" {
                XCTAssertEqual(handed["content"] as? [String: String], ["pick": "a"])
            }
            try FileManager.default.removeItem(at: file)
            snapshot.operationReceipts = [TrackedOperationReceipt(
                operationId: handed["operationId"] as? String, conversationEpoch: "epoch",
                kind: outcome.kind.rawValue, state: outcome.state,
                updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000), errorCode: nil,
                payloadFingerprint: handed["payloadFingerprint"] as? String)]
            try model.publishTracker(snapshot, sessionId: session.id)
            let response = await answer.value
            XCTAssertEqual(response.code, outcome.code, outcome.id)
            XCTAssertEqual(response.ok, outcome.state == .applied, outcome.id)
        }

        // An answer of the other kind, and values that are not a JSON object, are refused before the tracker.
        let malformed = [
            command("answer-question", session: session.id, requestId: "other", action: "decline"),
            command("answer-question", session: session.id, requestId: "form", action: "choice", text: "a"),
            command("answer-question", session: session.id, requestId: "form", action: "values-file", text: "[1]"),
        ]
        for request in malformed {
            let refused = await model.questionCommand(request)
            XCTAssertEqual(refused.code, "bad-request", request.action ?? "")
        }
        // Values the form does not take, and a choice the question does not offer, go through the card's checks.
        let unfit = [
            command("answer-question", session: session.id, requestId: "strict", action: "values-file", text: "{}"),
            command("answer-question", session: session.id, requestId: "other", action: "choice", text: "Maybe"),
        ]
        for request in unfit {
            let refused = await model.questionCommand(request)
            XCTAssertEqual(refused.code, "invalid", request.requestId ?? "")
            XCTAssertEqual(
                refused.error,
                "The answer could not be sent. Check it against the question: "
                    + "copilot-projects questions --session \(session.id)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: handoff(session.id, "elicitation-response").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: handoff(session.id, "user-input-response").path))

        // The user answered first, so the question is gone from the list.
        snapshot.trackedUserInputs = []
        try model.publishTracker(snapshot, sessionId: session.id)
        let late = await model.questionCommand(
            command("answer-question", session: session.id, requestId: "other", action: "choice", text: "Yes"))
        XCTAssertEqual(late.code, "gone")
        XCTAssertEqual(late.error, "That question is no longer waiting for an answer.")

        try model.removeTracker(sessionId: session.id)
        let blind = await model.questionCommand(command("questions", session: session.id))
        XCTAssertEqual(blind.code, "busy")
        let missing = await model.questionCommand(command("questions", session: "missing"))
        XCTAssertEqual(missing.code, "gone")
    }

    func testAParentThatAnswersItsChildrensQuestionsIsAskedOnceAndTheyDoNotWaitForTheUser() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        let second = Session(title: "Second worker", cwd: root.path, parentSessionId: parent.id)
        let owners = [parent, child, second].reduce(into: [String: String]()) {
            $0[$1.id] = UUID().uuidString.lowercased()
        }
        var (model, alerts) = try makeModel([parent, child, second])
        func status(_ session: Session) -> SessionStatus? {
            model.projects[0].sessions.first { $0.id == session.id }?.status
        }
        func publish(
            _ session: Session, questions: [TrackedUserInput] = [], forms: [TrackedElicitation] = [],
            permissions: [String] = [], receipts: [TrackedOperationReceipt] = []
        ) throws {
            try model.publishTracker(
                tracker(owner: owners[session.id]!, questions: questions, forms: forms,
                        permissions: permissions, receipts: receipts),
                sessionId: session.id)
        }
        let sent = handoff(parent.id, "session-send")
        // A tracker lists a question as it first read it, so each is one value here.
        let first = question("first"), pick = form("pick")
        try publish(parent)

        // A child of a parent that does not answer for it waits for the user, as it always has.
        try publish(child, questions: [first])
        XCTAssertEqual(status(child), .waiting)
        XCTAssertEqual(alerts.events.map(\.kind), [.elicitation])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent.path))
        try publish(child)
        model.markSessionRead(sessionId: child.id)
        alerts.events.removeAll()

        // The parent's setting is saved with the session, and only while it is set.
        let on = await model.questionCommand(command("answer-child-questions", session: parent.id))
        XCTAssertEqual(on.code, "on")
        let state = try JSONSerialization.jsonObject(
            with: Data(contentsOf: root.appendingPathComponent("state.json"))) as? [String: Any]
        let saved = try XCTUnwrap((state?["projects"] as? [[String: Any]])?.first?["sessions"] as? [[String: Any]])
        XCTAssertEqual(saved.map { $0["answersChildQuestions"] as? Bool }, [true, nil, nil])

        // The question is steered into the parent with the command that answers it, and the child does not wait.
        try publish(child, questions: [first])
        XCTAssertEqual(status(child), .running)
        XCTAssertNil(model.projects[0].sessions[1].attention)
        XCTAssertEqual(model.projects[0].waitingCount, 0)
        XCTAssertTrue(alerts.events.isEmpty)
        let asked = try JSONDecoder().decode(SendHandoff.self, from: Data(contentsOf: sent))
        XCTAssertEqual(asked.action.mode, .immediate)
        let prompt = try XCTUnwrap(asked.action.prompt)
        XCTAssertTrue(prompt.hasPrefix("Your child session \(child.id) asks a question"), prompt)
        XCTAssertTrue(prompt.contains(#""question":"Deploy?""#), prompt)
        XCTAssertTrue(prompt.contains(#""choices":["Yes","No"]"#), prompt)
        XCTAssertTrue(prompt.contains(
            "copilot-projects answer-question --session \(child.id) --request-id 'first' --choice TEXT"), prompt)

        // The parent's tracker has not taken that prompt yet, so the next one is refused as busy. The
        // second child waits for the user until the parent takes its question, at a later pass.
        try publish(second, forms: [pick])
        XCTAssertEqual(status(second), .waiting)
        XCTAssertEqual(try takeSend(parent.id).operationId, asked.operationId)
        try publish(second, forms: [pick])
        XCTAssertEqual(status(second), .running)
        let formPrompt = try XCTUnwrap(takeSend(parent.id).action.prompt)
        XCTAssertTrue(formPrompt.contains(#""message":"Which one?""#), formPrompt)
        XCTAssertTrue(formPrompt.contains(
            "copilot-projects answer-question --session \(second.id) --request-id 'pick' --values-file PATH"),
            formPrompt)
        try publish(second)

        // A question that was handed over is not handed over again.
        try publish(child, questions: [first])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent.path))
        XCTAssertEqual(status(child), .running)

        // A permission request is not the parent's to answer, so the child waits for the user.
        try publish(child, questions: [first], permissions: ["permission"])
        XCTAssertEqual(status(child), .waiting)
        try publish(child, questions: [first])
        XCTAssertEqual(status(child), .running)

        // Neither is a question with no form to fill in, such as one that opens a link.
        var link = form("link")
        link.mode = "url"
        link.url = "https://example.com/sign-in"
        try publish(second, forms: [link])
        XCTAssertEqual(status(second), .waiting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent.path))
        try publish(second)

        // An app that starts again while the question waits finds the prompt in its ledger.
        let delivered = TrackedOperationReceipt(
            operationId: asked.operationId, conversationEpoch: "epoch",
            kind: CLISDKOperationKind.sessionSend.rawValue, state: .applied,
            updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000), errorCode: nil,
            payloadFingerprint: asked.payloadFingerprint)
        (model, alerts) = try makeModel([parent, child, second])
        try publish(parent, receipts: [delivered])
        try publish(child, questions: [first])
        XCTAssertEqual(status(child), .running)
        XCTAssertTrue(alerts.events.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent.path))

        // A question too long for a prompt is read with the command.
        try publish(second, questions: [question("long", String(repeating: "x", count: 9_000))])
        let longPrompt = try XCTUnwrap(takeSend(parent.id).action.prompt)
        XCTAssertTrue(longPrompt.contains("copilot-projects questions --session \(second.id)"), longPrompt)
        XCTAssertTrue(longPrompt.contains("--request-id 'long' --choice TEXT"), longPrompt)
        XCTAssertFalse(longPrompt.contains("xxxx"))
    }

    func testAParentThatCannotTakeAQuestionLeavesItToTheUser() async throws {
        let parent = Session(title: "Orchestrator", cwd: root.path)
        let child = Session(title: "Worker", cwd: root.path, parentSessionId: parent.id)
        let owners = [parent.id: UUID().uuidString.lowercased(), child.id: UUID().uuidString.lowercased()]
        let (model, alerts) = try makeModel([parent, child])
        var childStatus: SessionStatus? { model.projects[0].sessions.first { $0.id == child.id }?.status }
        func publish(_ session: Session, questions: [TrackedUserInput] = [], permissions: [String] = []) throws {
            try model.publishTracker(
                tracker(owner: owners[session.id]!, questions: questions, permissions: permissions),
                sessionId: session.id)
        }
        let sent = handoff(parent.id, "session-send")
        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))

        // A parent that waits for the user takes no prompt. It is asked once it no longer waits.
        try publish(parent, permissions: ["permission"])
        try publish(child, questions: [question("while-waiting")])
        XCTAssertEqual(childStatus, .waiting)
        XCTAssertEqual(alerts.events.map(\.sessionId), [child.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent.path))
        try publish(parent)
        XCTAssertEqual(childStatus, .running)
        _ = try takeSend(parent.id)
        try publish(child)
        alerts.events.removeAll()

        // A parked parent refuses the prompt. That question stays with the user, also once the parent is back.
        model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        try publish(child, questions: [question("while-parked")])
        XCTAssertEqual(childStatus, .waiting)
        XCTAssertEqual(alerts.events.map(\.sessionId), [child.id])
        model.projects[0].sessions[0].parked = nil
        try publish(child, questions: [question("while-parked")])
        XCTAssertEqual(childStatus, .waiting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent.path))
        try publish(child)
        alerts.events.removeAll()

        // A question the parent took waits for the user again when the parent stops answering, or is closed.
        let handedOver = question("handed-over")
        try publish(child, questions: [handedOver])
        XCTAssertEqual(childStatus, .running)
        _ = try takeSend(parent.id)
        let off = await model.questionCommand(command("answer-child-questions", session: parent.id, action: "off"))
        XCTAssertEqual(off.code, "off")
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("state.json"), encoding: .utf8)
            .contains("answersChildQuestions"))
        try publish(child, questions: [handedOver])
        XCTAssertEqual(childStatus, .waiting)
        XCTAssertEqual(alerts.events.map(\.sessionId), [child.id])

        _ = await model.questionCommand(command("answer-child-questions", session: parent.id))
        try publish(child, questions: [handedOver])
        XCTAssertEqual(childStatus, .running)
        model.closeSession(projectId: model.projects[0].id, sessionId: parent.id)
        try publish(child, questions: [handedOver])
        XCTAssertEqual(childStatus, .waiting)
        XCTAssertEqual(alerts.events.map(\.sessionId), [child.id, child.id])
    }
}
