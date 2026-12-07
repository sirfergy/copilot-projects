import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// `ask-session` as the command line sends it.
final class AskSessionCommandLineTests: XCTestCase {
    func testTheCommandLineSendsTheQuestionAndRefusesOneItCannotSend() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketPath = root.appendingPathComponent("control.sock").path
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var received: [ControlRequest] = []
        var nextResponse = ControlResponse.success("An answer")
        let server = ControlServer(socketPath: socketPath) { request in
            received.append(request)
            return nextResponse
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }
        var environment = ProcessInfo.processInfo.environment
        environment["COPILOT_PROJECTS_SOCKET"] = socketPath

        XCTAssertTrue(CLIMain.isCommand("ask-session"))
        let ask = ["ask-session", "--session", "s1", "--question", "Are we done?"]
        XCTAssertEqual(CLIMain.run(ask + ["--project", "p1"], environment: environment), 0)
        XCTAssertEqual(received.last?.command, "ask-session")
        XCTAssertEqual(received.last?.sessionId, "s1")
        XCTAssertEqual(received.last?.projectId, "p1")
        XCTAssertEqual(received.last?.prompt, "Are we done?")
        // The longest question is as long as the longest prompt.
        let longest = String(repeating: "a", count: 8_192)
        XCTAssertEqual(CLIMain.run(["ask-session", "--session", "s1", "--question", longest], environment: environment), 0)
        XCTAssertEqual(received.last?.prompt, longest)

        // A refusal the caller can act on has its own exit; a question Copilot did not answer is 1.
        let exits: [(String, Int32)] = [
            ("busy", 8), ("parked", 9), ("invalid", 7), ("gone", 4), ("rejected", 1), ("indeterminate", 1),
        ]
        for (code, status) in exits {
            nextResponse = .failure("refused", code: code)
            XCTAssertEqual(CLIMain.run(ask, environment: environment), status, code)
        }

        // The app drops a request that is too long without an answer, so such a question is never sent.
        let sent = received.count
        let unsendable: [[String]] = [
            ["ask-session", "--question", "Are we done?"],
            ["ask-session", "--session", "s1"],
            ["ask-session", "--session", "s1", "--question", ""],
            ["ask-session", "--session", "s1", "--question", " \n"],
            ["ask-session", "--session", "s1", "--question", longest + "a"],
            ["ask-session", "--session", "s1", "--project", "", "--question", "Are we done?"],
            ask + ["--steer"],
            ask + ["extra"],
        ]
        for arguments in unsendable {
            XCTAssertEqual(CLIMain.run(arguments, environment: environment), 2, arguments.prefix(4).joined(separator: " "))
        }
        XCTAssertEqual(received.count, sent, "a question that cannot be asked is never sent")
    }
}

/// `ask-session` in the app: a side question to a session's Copilot, and the answer its tracker files.
@MainActor
final class SideQuestionTests: XCTestCase {
    private static let kind = CLISDKOperationKind.sessionSideQuestion.rawValue

    /// One session whose tracker offers side questions, with its files in a temporary directory.
    @MainActor
    private final class Fixture {
        let root: URL
        let sessions: URL
        let model: AppModel
        private var snapshot: AgentActivitySnapshot

        var id: String { model.projects[0].sessions[0].id }
        var handoff: URL { file("\(SideQuestionTests.kind).json") }
        var answer: URL { file("side-answer.json") }

        func file(_ suffix: String) -> URL { sessions.appendingPathComponent("\(id).\(suffix)") }

        init() throws {
            _ = NSApplication.shared
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let sessions = root.appendingPathComponent("sessions")
            (self.root, self.sessions) = (root, sessions)
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let session = Session(title: "Asked", cwd: root.path)
            let project = Project(name: "Side questions", cwd: root.path, sessions: [session])
            let repository = StateRepository(path: root.appendingPathComponent("state.json"))
            try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
            model = AppModel(
                stateRepository: repository,
                isAppActive: { false }, agentActivityDirectory: sessions, resumeMarkerDirectory: sessions,
                kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images"))
            )
            let copilot = UUID().uuidString
            try Data(copilot.utf8).write(to: sessions.appendingPathComponent("\(session.id).copilot-session"))
            snapshot = AgentActivitySnapshot(
                schemaVersion: 1, updatedAt: "", foregroundTurnActive: false, scheduledTurnActive: false,
                activeSubagents: [], schedules: [], idleGeneration: 0, lastIdleAborted: false,
                lastIdleTurnKind: nil, error: nil, pendingPermissionRequestIds: [],
                copilotSessionId: copilot, conversationEpoch: "epoch-1", operationReceiptVersion: 1,
                operationReceipts: [],
                workflow: RemoteSessionWorkflow(
                    observedAtMilliseconds: 0, capabilities: ["session-send", SideQuestionTests.kind],
                    sendReady: true, restartRequested: false
                )
            )
            try publish()
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// Writes the tracker's reading as of `now`, after `change`.
        func publish(at now: Date = Date(), _ change: (inout AgentActivitySnapshot) -> Void = { _ in }) throws {
            let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
            snapshot.updatedAt = now.ISO8601Format(.init(includingFractionalSeconds: true))
            snapshot.workflow?.observedAtMilliseconds = milliseconds
            snapshot.runtimeActivity = RuntimeActivitySnapshot(processing: false, observedAtMilliseconds: milliseconds)
            change(&snapshot)
            try JSONEncoder().encode(snapshot).write(to: file("agent-activity.json"))
        }

        func request(
            _ question: String? = "Are we done?", session: String? = nil, project: String? = nil
        ) -> ControlRequest {
            var request = ControlRequest(command: "ask-session")
            request.sessionId = session ?? id
            request.projectId = project
            request.prompt = question
            return request
        }

        /// Asks as the command does, with a short wait so that a question nobody answers ends the test soon.
        func ask(_ request: ControlRequest, wait: Duration = .seconds(30)) async -> ControlResponse {
            await model.askSessionCommand(request, pollInterval: .milliseconds(5), wait: wait)
        }

        /// The question handed to the tracker, once it has been.
        func handedOver() async throws -> [String: Any] {
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !FileManager.default.fileExists(atPath: handoff.path) {
                guard ContinuousClock.now < deadline else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(2))
            }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: handoff)) as? [String: Any])
        }

        /// Plays the session's tracker: takes the question once it is handed over, files what `filing`
        /// makes of the request's id, and answers with a receipt. Returns the question as it was handed.
        @discardableResult
        func answer(
            _ state: RemoteOperationState, _ errorCode: String? = nil,
            filing: ((String) -> [String: String])? = nil
        ) async throws -> [String: Any] {
            let handed = try await handedOver()
            let operationId = try XCTUnwrap(handed["operationId"] as? String)
            if let filing {
                try JSONSerialization.data(withJSONObject: filing(operationId)).write(to: answer)
            }
            try FileManager.default.removeItem(at: handoff)
            try publish {
                $0.operationReceipts = [TrackedOperationReceipt(
                    operationId: operationId, conversationEpoch: "epoch-1", kind: SideQuestionTests.kind,
                    state: state, updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
                    errorCode: errorCode, payloadFingerprint: handed["payloadFingerprint"] as? String
                )]
            }
            return handed
        }
    }

    /// What `body` writes to standard output.
    private func standardOutput(during body: () async throws -> Void) async rethrows -> String {
        fflush(stdout)
        let saved = dup(STDOUT_FILENO)
        let pipe = Pipe()
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        var restored = false
        func restore() {
            guard !restored else { return }
            restored = true
            fflush(stdout)
            dup2(saved, STDOUT_FILENO)
            close(saved)
        }
        defer { restore() }
        try await body()
        // The pipe ends once nothing holds its writing end.
        restore()
        try? pipe.fileHandleForWriting.close()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    func testTheCommandPrintsOnlyTheAnswerAndWaitsLongerForItThanForAnyOtherRequest() async throws {
        let f = try Fixture()
        let socketPath = "/tmp/cp-\(UUID().uuidString.prefix(8)).sock"
        XCTAssertTrue(f.model.startServer(socketPath: socketPath))
        defer { f.model.stopServer() }
        var environment = ProcessInfo.processInfo.environment
        environment["COPILOT_PROJECTS_SOCKET"] = socketPath

        var exit: Int32 = -1
        let printed = try await standardOutput {
            // The client blocks on the socket while the model answers on the main actor.
            let client = Task.detached { [environment, id = f.id] in
                CLIMain.run(["ask-session", "--session", id, "--question", "Are we done?"], environment: environment)
            }
            _ = try await f.handedOver()
            // Copilot takes longer than the 3 seconds the command line waits for any other answer.
            try await Task.sleep(for: .milliseconds(3_300))
            try await f.answer(.applied) { ["operationId": $0, "answer": "Not yet: two tests fail."] }
            exit = await client.value
        }
        XCTAssertEqual(exit, 0)
        XCTAssertEqual(printed, "Not yet: two tests fail.\n")
    }

    func testAnAnswerIsGivenOnlyForTheRequestThatAskedAndTheSessionIsHandedNoPrompt() async throws {
        let f = try Fixture()
        f.model.setAsk("Pick the rollout", sessionId: f.id)

        async let asked = f.ask(f.request())
        let handed = try await f.answer(.applied) {
            ["operationId": $0, "answer": "Not yet: two tests fail.", "state": "turn"]
        }
        let response = await asked
        XCTAssertTrue(response.ok)
        XCTAssertEqual([response.text, response.error], ["Not yet: two tests fail.", nil])
        // The tracker is handed the question under the host's own kind, as one operation.
        XCTAssertEqual(handed["kind"] as? String, Self.kind)
        XCTAssertEqual(handed["action"] as? [String: String], ["kind": Self.kind, "prompt": "Are we done?"])
        // No prompt went to the session, and the line it asks the user with still stands.
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("session-send.json").path))
        XCTAssertEqual(f.model.projects[0].sessions[0].ask, "Pick the rollout")
        // Other clients are offered neither the question nor its receipt.
        f.model.refreshAgentActivitySnapshots(now: Date())
        let wire = try XCTUnwrap(f.model.remoteWorkspaceSnapshot().projects.flatMap(\.sessions).first { $0.id == f.id })
        XCTAssertEqual(wire.workflow?.capabilities, ["session-send"])
        XCTAssertEqual(wire.operationReceipts ?? [], [])

        // The file still holds that answer. A later request whose own answer is not on file gets none.
        async let later = f.ask(f.request("And now?"))
        try await f.answer(.applied)
        let unanswered = await later
        XCTAssertFalse(unanswered.ok)
        XCTAssertEqual([unanswered.code, unanswered.text], ["rejected", nil])
        XCTAssertEqual(unanswered.error, "A newer side question's answer replaced this one before it was read. Ask again.")
    }

    func testAQuestionThatCannotBeAskedIsRefusedWithItsReasonAndNothingIsHandedOver() async throws {
        let f = try Fixture()
        func refusal(_ request: ControlRequest, _ line: UInt = #line) async -> ControlResponse {
            let response = await f.ask(request, wait: .milliseconds(200))
            XCTAssertFalse(response.ok, line: line)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.handoff.path), "the tracker was asked", line: line)
            return response
        }

        var response = await refusal(f.request(session: "missing"))
        XCTAssertEqual(response.code, "gone")
        response = await refusal(f.request(project: "elsewhere"))
        XCTAssertEqual(response.code, "conflict")

        // Copilot asks its model four times over an empty question, and a request that is too long gets no reply.
        for question in [nil, "", " \n", String(repeating: "a", count: 8_193)] {
            response = await refusal(f.request(question))
            XCTAssertEqual(response.code, "bad-request", question ?? "nil")
        }

        // A parked session stays parked: handing it a request would start its Copilot.
        f.model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        response = await refusal(f.request())
        XCTAssertEqual(response.code, "parked")
        XCTAssertEqual(f.model.parkedState(f.id), .parked)
        f.model.projects[0].sessions[0].parked = nil

        // A session on another host, whether the session or only its marker says so.
        let elsewhere = "Only a Copilot session on this Mac can be asked a side question."
        f.model.projects[0].sessions[0].hostId = "builder.example"
        response = await refusal(f.request())
        XCTAssertEqual([response.code, response.error], ["invalid", elsewhere])
        f.model.projects[0].sessions[0].hostId = nil
        try Data("builder.example".utf8).write(to: f.file("remote-host"))
        response = await refusal(f.request())
        XCTAssertEqual([response.code, response.error], ["invalid", elsewhere])
        try FileManager.default.removeItem(at: f.file("remote-host"))

        // A tracker whose reading is old may come back, so the caller is told to try again.
        try f.publish(at: Date().addingTimeInterval(-60))
        response = await refusal(f.request())
        XCTAssertEqual(response.code, "busy")

        // One that does not offer the question will not until its Copilot is restarted.
        try f.publish { $0.workflow?.capabilities = ["session-send"] }
        response = await refusal(f.request())
        XCTAssertEqual(response.code, "invalid")
        XCTAssertEqual(
            response.error,
            "Copilot in this session started before side questions were available, or does not offer them. "
                + "Run /restart in it first."
        )
        try f.publish { $0.workflow?.capabilities = ["session-send", Self.kind] }

        // A tracker in another conversation than the one the session is marked with is between two.
        let marker = try Data(contentsOf: f.file("copilot-session"))
        try Data("another-conversation".utf8).write(to: f.file("copilot-session"))
        response = await refusal(f.request())
        XCTAssertEqual([response.code, response.error], ["busy", "the session's tracker is not ready; try again"])
        try marker.write(to: f.file("copilot-session"))

        // While one question is being answered a second is refused, and the first is left as it is.
        let pending = Data(#"{"operationId":"first-question","conversationEpoch":"epoch-1"}"#.utf8)
        try pending.write(to: f.handoff)
        let second = await f.ask(f.request(), wait: .milliseconds(200))
        XCTAssertEqual(second.code, "busy")
        XCTAssertEqual(second.error, "Another side question to this session is being answered. Try again when it has been.")
        XCTAssertEqual(try Data(contentsOf: f.handoff), pending)
        // A park waits for it too.
        let adapter = CLIOperationAdapter(activityDirectory: f.sessions, resumeMarkerDirectory: f.sessions)
        XCTAssertTrue(adapter.hasPendingHandoff(sessionId: f.id))
    }

    func testAQuestionCopilotDoesNotAnswerSaysWhy() async throws {
        let f = try Fixture()
        let outcomes: [(RemoteOperationState, String?, String)] = [
            (.rejected, "replaced", "A newer question to this session's Copilot replaced this one."),
            (.rejected, "no-answer", "Copilot gave no answer."),
            (.rejected, "unsupported-runtime", "This session's Copilot does not offer side questions."),
            (.rejected, "target-unavailable", "The session's tracker refused the question."),
            (.indeterminate, "receipt-timeout",
             "No answer in 120 seconds. A long session answers slowly, and a question that times out still costs."),
            (.indeterminate, "rpc-indeterminate",
             "Couldn't confirm an answer: the session's tracker stopped answering, or its conversation changed."),
        ]
        for (state, code, said) in outcomes {
            async let asked = f.ask(f.request())
            try await f.answer(state, code)
            let response = await asked
            XCTAssertFalse(response.ok, said)
            XCTAssertEqual([response.code, response.error, response.text], [state.rawValue, said, nil])
        }
        // A tracker that takes the question and then says nothing is waited for as long as the caller
        // says, and no longer: not the 20 seconds any other request is given.
        let began = ContinuousClock.now
        async let asked = f.ask(f.request(), wait: .milliseconds(300))
        _ = try await f.handedOver()
        let response = await asked
        XCTAssertEqual(response.code, "indeterminate")
        XCTAssertEqual(response.error, outcomes[5].2)
        XCTAssertLessThan(began.duration(to: .now), .seconds(5))
    }

    func testEndingASessionRemovesItsQuestionAndItsAnswer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let oldStateDirectory = ProcessInfo.processInfo.environment["COPILOT_PROJECTS_STATE_DIR"]
        setenv("COPILOT_PROJECTS_STATE_DIR", root.path, 1)
        defer {
            if let oldStateDirectory {
                setenv("COPILOT_PROJECTS_STATE_DIR", oldStateDirectory, 1)
            } else {
                unsetenv("COPILOT_PROJECTS_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: root)
        }
        let id = UUID().uuidString
        // The question as it is handed over, the answer, and an answer whose writer was stopped mid-write.
        let files = ["\(Self.kind).json", "side-answer.json", "side-answer.json.4242.tmp"].map {
            sessions.appendingPathComponent("\(id).\($0)")
        }
        for file in files { try Data("{}".utf8).write(to: file) }
        SessionArtifacts.removeFiles(sessionId: id)
        let left: [String] = files.filter { FileManager.default.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
        XCTAssertEqual(left, [])
    }
}
