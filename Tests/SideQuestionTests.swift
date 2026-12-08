import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
import CopilotProjectsUI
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

        // A question is as long as a prompt may be, and one that cannot be asked is never sent.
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
    /// How a failure ends for a session on another host, whose answer may still arrive.
    private static let look = " Look in the session's answer file, which /ask on its own in the composer shows, "
        + "before asking again."

    /// One session whose tracker offers side questions, with its files in a temporary directory.
    @MainActor
    private final class Fixture {
        let root: URL
        let sessions: URL
        let model: AppModel
        /// The conversation the session's tracker says it is in.
        let conversation: String
        /// The receipts the tracker still holds of requests it finished before the question.
        var finished: [TrackedOperationReceipt] = []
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
            conversation = copilot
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
        func ask(
            _ request: ControlRequest, every interval: Duration = .milliseconds(5), wait: Duration = .seconds(30),
            takeUp: Duration = .seconds(15)
        ) async -> ControlResponse {
            await model.askSessionCommand(request, pollInterval: interval, wait: wait, takeUp: takeUp)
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
            try publish(receipt: state, errorCode, of: handed)
            return handed
        }

        /// Plays the tracker taking the question up: it says so, and keeps the handoff while Copilot answers.
        func takeUp() async throws {
            try publish(receipt: .accepted, nil, of: try await handedOver())
        }

        func publish(receipt state: RemoteOperationState, _ errorCode: String?, of handed: [String: Any]) throws {
            try publish {
                $0.operationReceipts = finished + [TrackedOperationReceipt(
                    operationId: handed["operationId"] as? String, conversationEpoch: "epoch-1",
                    kind: SideQuestionTests.kind, state: state,
                    updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
                    errorCode: errorCode, payloadFingerprint: handed["payloadFingerprint"] as? String
                )]
            }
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
            // Copilot takes longer than the default 3 seconds the command line waits for an answer.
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
            ["operationId": $0, "answer": "Not yet: two tests fail."]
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

        // An empty question costs model calls and gets no answer, and a question is as long as a prompt may be.
        for question in [nil, "", " \n", String(repeating: "a", count: 8_193)] {
            response = await refusal(f.request(question))
            XCTAssertEqual(response.code, "bad-request", question ?? "nil")
        }

        // A parked session stays parked: its Copilot is stopped, and a question does not start it.
        f.model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        response = await refusal(f.request())
        XCTAssertEqual(response.code, "parked")
        XCTAssertEqual(f.model.parkedState(f.id), .parked)
        f.model.projects[0].sessions[0].parked = nil

        // A tracker whose reading is old may come back, so the caller is told to try again.
        try f.publish(at: Date().addingTimeInterval(-60))
        response = await refusal(f.request())
        XCTAssertEqual(response.code, "busy")

        // So is one that offers nothing for now: it has not read Copilot yet, is about to restart it,
        // or cannot read it.
        let notReady = "the session's tracker is not ready; try again"
        try f.publish { $0.workflow?.capabilities = [] }
        response = await refusal(f.request())
        XCTAssertEqual([response.code, response.error], ["busy", notReady])

        // One that offers other requests and not this one will not until its Copilot is restarted. That is
        // said only for a session the app finds settled idle, by the check its own /restart uses: Copilot
        // is alive and idle, though a schedule waits.
        f.model.setLiveAgentSessionsForTesting([f.id])
        try f.publish {
            $0.workflow?.capabilities = ["session-send"]
            $0.schedules = [TrackedSchedule(
                id: 1, intervalMs: 600_000, cron: nil, tz: nil, at: nil, prompt: "Check", recurring: true,
                displayPrompt: nil, nextRunAt: "")]
        }
        response = await refusal(f.request())
        XCTAssertEqual(response.code, "invalid")
        XCTAssertEqual(
            response.error,
            "Copilot in this session started before side questions were available, or does not offer them. "
                + "Run /restart in it first; a Copilot that still does not offer them after that needs updating."
        )
        let notIdle = "The session's tracker does not offer side questions yet, and the app does not find the "
            + "session idle. After an update a tracker reloads by itself when its session is next idle: ask again "
            + "then, and do not restart it."
        // On another host a restart loads the tracker that host holds, which may be an older one than this
        // app's. So the caller is told to update that one before the restart.
        f.model.projects[0].sessions[0].hostId = "builder.example"
        response = await refusal(f.request())
        XCTAssertEqual(response.code, "invalid")
        XCTAssertEqual(
            response.error,
            "This session runs on another host, and its tracker there does not offer side questions. Update the "
                + "tracker on that host, then run /restart in the session; a Copilot that still does not offer "
                + "them after that needs updating."
        )
        // One that is not found idle is told what a session on this Mac is.
        try f.publish { $0.foregroundTurnActive = true }
        response = await refusal(f.request())
        XCTAssertEqual([response.code, response.error], ["busy", notIdle])
        try f.publish { $0.foregroundTurnActive = false }
        f.model.projects[0].sessions[0].hostId = nil
        // Anywhere else the session is working, or its tracker from before an update has not been idle to
        // reload: the caller is told to ask again then, and not to restart a working session.
        let subagent = TrackedSubagent(id: "sub-1", name: "explore", description: "", model: nil)
        let working: [(Bool) throws -> Void] = [
            { on in try f.publish { $0.foregroundTurnActive = on } },
            { on in try f.publish { $0.scheduledTurnActive = on } },
            { on in try f.publish { $0.runtimeActivity?.processing = on } },
            { on in try f.publish { if on { $0.runtimeActivity?.processing = nil } } },
            { on in try f.publish { $0.activeSubagents = on ? [subagent] : [] } },
            { on in try f.publish { $0.pendingPermissionRequestIds = on ? ["a-request"] : [] } },
            // What the app knows of the session counts too: background work is work.
            { on in f.model.projects[0].sessions[0].status = on ? .running : .idle },
            { on in f.model.projects[0].sessions[0].backgroundAgentsActive = on },
            // So do a reading of Copilot's activity that is old, a Copilot whose process is gone, and a
            // snapshot without the workflow part.
            { on in try f.publish { if on { $0.runtimeActivity?.observedAtMilliseconds = 0 } } },
            { on in f.model.setLiveAgentSessionsForTesting(on ? [] : [f.id]) },
            { on in
                try f.publish {
                    $0.workflow = on ? nil : RemoteSessionWorkflow(
                        observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
                        capabilities: ["session-send"], sendReady: true, restartRequested: false)
                }
            },
        ]
        for (index, set) in working.enumerated() {
            try set(true)
            response = await refusal(f.request())
            XCTAssertEqual([response.code, response.error], ["busy", notIdle], "\(index)")
            try set(false)
        }
        try f.publish { $0.workflow?.capabilities = ["session-send", Self.kind] }

        // A tracker in another conversation than the one the session is marked with is between two.
        let marker = try Data(contentsOf: f.file("copilot-session"))
        try Data("another-conversation".utf8).write(to: f.file("copilot-session"))
        response = await refusal(f.request())
        XCTAssertEqual([response.code, response.error], ["busy", notReady])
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

    func testASessionOnAnotherHostIsAskedAndAnsweredAsOneOnThisMacIs() async throws {
        let f = try Fixture()
        f.model.projects[0].sessions[0].hostId = "builder.example"
        async let asked = f.ask(f.request())
        let handed = try await f.answer(.applied) { ["operationId": $0, "answer": "Not yet: two tests fail."] }
        let response = await asked
        XCTAssertEqual([response.text, response.error], ["Not yet: two tests fail.", nil])
        XCTAssertEqual(handed["action"] as? [String: String], ["kind": Self.kind, "prompt": "Are we done?"])
    }

    func testAQuestionTheTrackerDoesNotTakeUpIsTakenBack() async throws {
        let f = try Fixture()
        // Nothing says that the question was taken up: the tracker is stuck, or what mirrors the files of a
        // session on another host does not carry the question to it.
        var response = await f.ask(f.request(), wait: .seconds(3), takeUp: .milliseconds(100))
        XCTAssertEqual([response.code, response.text], ["rejected", nil])
        XCTAssertEqual(response.error, "The session's tracker did not take the question, so it was taken back. Ask again.")
        // Left there, it would be asked whenever a tracker found it, and the next question would be refused.
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.handoff.path))
        // For a session on another host only this Mac's copy is taken back: one that what mirrors its
        // files had carried there may still be answered, so the caller is sent to the answer file first.
        f.model.projects[0].sessions[0].hostId = "builder.example"
        response = await f.ask(f.request(), wait: .seconds(3), takeUp: .milliseconds(100))
        XCTAssertEqual(response.code, "rejected")
        XCTAssertEqual(
            response.error,
            "The session's tracker did not take the question in time, so it was taken back on this Mac. What "
                + "mirrors the session's files may not carry side questions yet. If it had carried this one, the "
                + "session's host may still answer it." + Self.look
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.handoff.path))
        f.model.projects[0].sessions[0].hostId = nil

        // A tracker that says it has taken the question up is waited for past that limit. It says so among
        // the receipts of the requests it finished before, of which it holds 64: as many as the app's view
        // of a tracker's receipts keeps, with the finished ones first.
        let earlier = Int64(Date().timeIntervalSince1970 * 1_000) - 1_000
        f.finished = (0..<64).map {
            TrackedOperationReceipt(
                operationId: "earlier-\($0)", conversationEpoch: "epoch-1", kind: "session-send", state: .applied,
                updatedAtMilliseconds: earlier, errorCode: nil, payloadFingerprint: nil)
        }
        async let asked = f.ask(f.request("And now?"), takeUp: .milliseconds(500))
        try await f.takeUp()
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.handoff.path), "a question being answered was taken back")
        try await f.answer(.applied) { ["operationId": $0, "answer": "Now, yes."] }
        response = await asked
        XCTAssertEqual([response.text, response.error], ["Now, yes.", nil])

        // The tracker gives Copilot its time from when it takes the question up, so its last word is waited
        // for from then: a question taken up when that wait would be over, counted from the handoff, is answered.
        async let late = f.ask(f.request("And late?"), wait: .milliseconds(500), takeUp: .seconds(5))
        let handed = try await f.handedOver()
        try await Task.sleep(for: .milliseconds(700))
        try f.publish(receipt: .accepted, nil, of: handed)
        try await Task.sleep(for: .milliseconds(200))
        try await f.answer(.applied) { ["operationId": $0, "answer": "Late, and answered."] }
        response = await late
        XCTAssertEqual([response.text, response.error], ["Late, and answered.", nil])
    }

    func testAQuestionWhoseWaitEndsWithoutTheTrackersLastWordIsTakenBackWhileItsFileNamesIt() async throws {
        let f = try Fixture()
        let unconfirmed = "Couldn't confirm an answer: the session's tracker stopped answering, or its conversation changed."
        // Taken up, and then nothing more: the tracker stopped, or the way to its host is cut. It is waited
        // for as long as the caller says, and no longer: not the 20 seconds any other request is given.
        let began = ContinuousClock.now
        async let asked = f.ask(f.request(), wait: .milliseconds(600), takeUp: .milliseconds(300))
        try await f.takeUp()
        var response = await asked
        XCTAssertEqual([response.code, response.error], ["indeterminate", unconfirmed])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.handoff.path))
        XCTAssertLessThan(began.duration(to: .now), .seconds(5))

        // The last word of a session on another host may only be late on its way, and its host may still
        // answer: the caller is sent to the answer file before it pays for the same question again.
        f.model.projects[0].sessions[0].hostId = "builder.example"
        async let there = f.ask(f.request(), wait: .milliseconds(300), takeUp: .milliseconds(300))
        try await f.takeUp()
        response = await there
        XCTAssertEqual([response.code, response.error], [
            "indeterminate",
            "Couldn't confirm an answer: the session's tracker took the question, and then its word stopped "
                + "reaching this Mac from the session's host, or its conversation changed. Copilot may still "
                + "answer there." + Self.look,
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.handoff.path))
        f.model.projects[0].sessions[0].hostId = nil

        // A file that names another question by then is that question's, and is left as it is.
        async let again = f.ask(f.request(), wait: .milliseconds(600), takeUp: .milliseconds(300))
        try await f.takeUp()
        let another = Data(#"{"operationId":"another-question","conversationEpoch":"epoch-1"}"#.utf8)
        try another.write(to: f.handoff)
        response = await again
        XCTAssertEqual([response.code, response.error], ["indeterminate", unconfirmed])
        XCTAssertEqual(try Data(contentsOf: f.handoff), another)
        try FileManager.default.removeItem(at: f.handoff)
    }

    func testAnAnswerThatComesAfterItsReceiptIsLookedForAgainOnlyForASessionOnAnotherHost() async throws {
        let f = try Fixture()
        /// Plays a receipt that is here before its answer, which follows 300 ms later or, with nil, never.
        func receipt(thenAnswer answer: String?) async throws {
            let handed = try await f.answer(.applied)
            guard let answer else { return }
            try await Task.sleep(for: .milliseconds(300))
            try JSONSerialization.data(withJSONObject: ["operationId": handed["operationId"], "answer": answer])
                .write(to: f.answer)
        }

        // On this Mac the tracker files the answer before the receipt. A file that does not name the request
        // was replaced, and the caller is told at once.
        async let here = f.ask(f.request(), every: .milliseconds(100))
        try await receipt(thenAnswer: "Too late.")
        var response = await here
        XCTAssertEqual([response.code, response.error], [
            "rejected", "A newer side question's answer replaced this one before it was read. Ask again.",
        ])

        // What mirrors the files of a session on another host brings them one after another, and the answer
        // can be the later one. The file still holds the earlier answer when the receipt is here. The
        // session's marker alone names its host.
        try Data("builder.example".utf8).write(to: f.file("remote-host"))
        async let there = f.ask(f.request(), every: .milliseconds(100))
        try await receipt(thenAnswer: "Not yet: two tests fail.")
        response = await there
        XCTAssertEqual([response.text, response.error], ["Not yet: two tests fail.", nil])

        // An answer that does not come ends the command after its looks.
        let began = ContinuousClock.now
        async let never = f.ask(f.request(), every: .milliseconds(20))
        try await receipt(thenAnswer: nil)
        response = await never
        XCTAssertEqual([response.code, response.text], ["rejected", nil])
        XCTAssertEqual(
            response.error,
            "Couldn't confirm the answer: Copilot answered, but its answer has not reached this Mac from the "
                + "session's host, or a newer side question's answer replaced it. It may still arrive." + Self.look
        )
        XCTAssertLessThan(began.duration(to: .now), .seconds(5))
    }

    func testAQuestionCopilotDoesNotAnswerSaysWhy() async throws {
        let f = try Fixture()
        let outcomes: [(RemoteOperationState, String?, String)] = [
            (.rejected, "no-answer", "Copilot gave no answer, or a newer question to this session replaced this one."),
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
    }

    func testTheLastAnswerIsReadOnlyForTheConversationTheSessionIsIn() throws {
        let f = try Fixture()
        XCTAssertNil(f.model.lastSideAnswer(sessionId: f.id), "nothing is filed yet")
        func file(conversation: String) throws {
            try JSONSerialization.data(withJSONObject: [
                "operationId": "an-earlier-request", "copilotSessionId": conversation,
                "question": "Are we done?", "answer": "Not yet.", "askedAt": "2026-12-06T00:00:00Z",
            ]).write(to: f.answer)
        }
        try file(conversation: f.conversation)
        let last = try XCTUnwrap(f.model.lastSideAnswer(sessionId: f.id))
        XCTAssertEqual([last.question, last.answer], ["Are we done?", "Not yet."])
        // After /clear, /new or a restart into another conversation the file is still there, and is not
        // an answer about the conversation the session is in.
        try file(conversation: UUID().uuidString)
        XCTAssertNil(f.model.lastSideAnswer(sessionId: f.id))
        // Between two conversations the session is marked with one while its tracker's last reading,
        // still fresh, names the other.
        try file(conversation: f.conversation)
        let marker = try Data(contentsOf: f.file("copilot-session"))
        try Data("another-conversation".utf8).write(to: f.file("copilot-session"))
        XCTAssertNil(f.model.lastSideAnswer(sessionId: f.id))
        try marker.write(to: f.file("copilot-session"))
        XCTAssertNotNil(f.model.lastSideAnswer(sessionId: f.id))
        // A tracker that has stopped publishing does not say which conversation the session is in.
        try f.publish(at: Date().addingTimeInterval(-60))
        XCTAssertNil(f.model.lastSideAnswer(sessionId: f.id))
    }

    func testTheComposerAsksAsTheCommandDoesAndReopensTheAnswerOfThisConversation() async throws {
        let f = try Fixture()
        let composer = f.model.sessionPromptComposer(sessionId: f.id)
        let operation = AgentOperationProjection(conversationEpoch: "epoch-1", support: .receipts, receipts: [])
        @MainActor func run(_ draft: String) async {
            composer.prompt = draft
            await composer.send(workflow: nil, operation: operation) { _ in
                XCTFail("a side question was sent as a message")
                return RemoteWorkflowActionResult(state: .applied)
            }
        }
        async let asked: Void = run("/ask Are we done?")
        let handed = try await f.answer(.applied) { [conversation = f.conversation] in
            ["operationId": $0, "copilotSessionId": conversation, "question": "Are we done?",
             "answer": "Not yet: two tests fail."]
        }
        await asked
        // The question went to the tracker as the command's does, and nothing went to the session as a message.
        XCTAssertEqual(handed["action"] as? [String: String], ["kind": Self.kind, "prompt": "Are we done?"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("session-send.json").path))
        let answered = DesktopSessionPromptComposer.SidePanel.answered(
            question: "Are we done?", answer: "Not yet: two tests fail.")
        XCTAssertEqual(composer.sidePanel, answered)

        // Closed, the answer is reopened from the file by the command on its own.
        composer.closeSidePanel()
        await run("/btw")
        XCTAssertEqual(composer.sidePanel, answered)

        // A session that cannot be asked says why in the panel, in the command's own words.
        f.model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        await run("/ask And now?")
        XCTAssertEqual(composer.sidePanel, .failed(
            question: "And now?",
            reason: "The session is parked, so its Copilot cannot be asked. Run copilot-projects unpark-session "
                + "--session \(f.id), then ask again."
        ))
    }

    // MARK: - A remote client's question

    /// The question as a remote client's request brings it: under the client's own id for it, and the
    /// conversation of the session as the client showed it.
    private func remoteAsk(
        _ f: Fixture, _ question: String = "Are we done?", conversation: String = "epoch-1"
    ) async -> RemoteSideQuestionResult {
        let host: any SessionHost = RemoteModelBridge(model: f.model)
        return await host.askSideQuestion(
            sessionId: f.id, question: question,
            operation: CLIOperationRequest(operationId: "client-1", conversationEpoch: conversation))
    }

    func testARemoteClientsQuestionAskedAgainIsPutToCopilotOnceAndGetsTheSameAnswer() async throws {
        let f = try Fixture()
        let host: any SessionHost = RemoteModelBridge(model: f.model)
        XCTAssertTrue(host.supportsSideQuestions)
        let answered = RemoteSideQuestionResult.answered("Not yet: two tests fail.")

        // The tracker takes the question up. The client asks again while Copilot answers and the host
        // still waits for the first ask, as it does after a client's request has ended.
        async let first = remoteAsk(f)
        let handed = try await f.handedOver()
        XCTAssertEqual(handed["operationId"] as? String, "client-1")
        XCTAssertEqual(handed["conversationEpoch"] as? String, "epoch-1")
        try await f.takeUp()
        let pending = try Data(contentsOf: f.handoff)
        async let second = remoteAsk(f)
        // By now the second has been to the tracker's files: it does not wait before it goes there.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try Data(contentsOf: f.handoff), pending, "the question was handed over again")
        try await f.answer(.applied) { ["operationId": $0, "answer": "Not yet: two tests fail."] }
        let both = await [first, second]
        XCTAssertEqual(both, [answered, answered])

        // Asked once more when the answer is filed, it is read from the file and nothing is handed over.
        async let third = remoteAsk(f)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.handoff.path), "the question was handed over again")
        let again = await third
        XCTAssertEqual(again, answered)
    }

    func testARemoteClientsOperationSentWithAnotherQuestionIsRefusedAndNotGivenTheFirstAnswer() async throws {
        let f = try Fixture()
        let refused = RemoteSideQuestionResult.refused(code: "busy", reason: AppModel.anotherSideQuestion)
        // The id of a question that is waiting for the tracker comes again with another question.
        async let first = remoteAsk(f)
        _ = try await f.handedOver()
        let pending = try Data(contentsOf: f.handoff)
        let during = await remoteAsk(f, "And now?")
        XCTAssertEqual(during, refused)
        XCTAssertEqual(try Data(contentsOf: f.handoff), pending, "the first question's handoff was changed")
        try await f.answer(.applied) { ["operationId": $0, "answer": "Not yet: two tests fail."] }
        let answer = await first
        XCTAssertEqual(answer, .answered("Not yet: two tests fail."))
        // It comes once more when the first is answered: that answer is not another question's.
        let after = await remoteAsk(f, "And now?")
        XCTAssertEqual(after, refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.handoff.path), "the other question was handed over")
    }

    func testARemoteClientsQuestionAboutAConversationTheSessionHasLeftIsRefusedAndNotHandedOver() async throws {
        let f = try Fixture()
        // The client still shows the session as it was before its conversation changed.
        let refused = await remoteAsk(f, conversation: "epoch-0")
        XCTAssertEqual(refused, .refused(
            code: "conversation-changed", reason: "the session is no longer in the conversation the question names"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.handoff.path), "the tracker was asked")
    }

    func testARemoteClientsQuestionNeverBecomesAPrompt() async throws {
        let f = try Fixture()
        async let asked = remoteAsk(f)
        // The tracker is handed the question under the host's own kind, as the command's is, and the
        // session is handed no prompt.
        let handed = try await f.answer(.applied) { ["operationId": $0, "answer": "Not yet: two tests fail."] }
        XCTAssertEqual(handed["kind"] as? String, Self.kind)
        XCTAssertEqual(handed["action"] as? [String: String], ["kind": Self.kind, "prompt": "Are we done?"])
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: f.file("session-send.json").path),
            "the question was sent as a prompt")
        let answer = await asked
        XCTAssertEqual(answer, .answered("Not yet: two tests fail."))
        // No session action is a side question, so what carries a client's prompt cannot carry one.
        for name in [Self.kind, RemoteSideQuestionContract.controlType] {
            XCTAssertNil(RemoteSessionActionKind(rawValue: name), name)
        }
    }
}

/// `/ask` and `/btw` in the transcript composer, with a stand-in for the session's Copilot.
@MainActor
final class ComposerSideQuestionTests: XCTestCase {
    private typealias Composer = DesktopSessionPromptComposer
    private let operation = AgentOperationProjection(conversationEpoch: "epoch-1", support: .receipts, receipts: [])

    private func workflow(tokens: Int? = nil, capabilities: [String] = ["session-send"]) -> RemoteSessionWorkflow {
        RemoteSessionWorkflow(
            observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000), capabilities: capabilities,
            sendReady: true, contextTokens: tokens
        )
    }

    /// What a composer asked. A question is answered at once, or with `holds` waits for the test's
    /// answer, so that a test can look at the composer while Copilot answers.
    @MainActor
    private final class Copilot {
        var questions: [String] = []
        var waiting: [CheckedContinuation<ControlResponse, Never>] = []
        /// The outcome of a message sent with `message`, which waits for the test too.
        var outcome: CheckedContinuation<RemoteWorkflowActionResult, Never>?
        private let holds: Bool

        init(holds: Bool = false) {
            self.holds = holds
        }

        func composer(attachmentStore: RemoteAttachmentStore = RemoteAttachmentStore()) -> Composer {
            let composer = Composer(sessionId: UUID().uuidString, attachmentStore: attachmentStore)
            composer.ask = { [self] question in
                questions.append(question)
                guard holds else { return .success("Not expected.") }
                return await withCheckedContinuation { self.waiting.append($0) }
            }
            return composer
        }

        func answer(_ response: ControlResponse) {
            guard !waiting.isEmpty else { return XCTFail("Copilot has no question to answer") }
            waiting.removeFirst().resume(returning: response)
        }
    }

    private func run(_ draft: String, in composer: Composer, workflow: RemoteSessionWorkflow? = nil) async {
        composer.prompt = draft
        await composer.send(workflow: workflow ?? self.workflow(), operation: operation) { _ in
            XCTFail("a side question was sent as a message")
            return RemoteWorkflowActionResult(state: .applied)
        }
    }

    /// Sends "Carry on" as a message, which then waits for the outcome the test gives it.
    private func message(in composer: Composer, of copilot: Copilot) async -> Task<Void, Never> {
        composer.prompt = "Carry on"
        let sent = Task {
            await composer.send(workflow: workflow(), operation: operation) { _ in
                await withCheckedContinuation { copilot.outcome = $0 }
            }
        }
        for _ in 0..<10_000 where copilot.outcome == nil { await Task.yield() }
        XCTAssertNotNil(copilot.outcome, "the message was not sent")
        return sent
    }

    /// The question the panel shows while Copilot answers, counted from when it was asked.
    private func asking(_ composer: Composer) -> String? {
        guard case .asking(let question, let since) = composer.sidePanel else { return nil }
        XCTAssertLessThan(abs(since.timeIntervalSinceNow), 5)
        return question
    }

    private func asked(_ copilot: Copilot) async {
        for _ in 0..<10_000 where copilot.waiting.isEmpty { await Task.yield() }
        XCTAssertEqual(copilot.waiting.count, 1, "the question did not reach Copilot")
    }

    func testAskAndBtwAreCommandsOnTheirOwnOrWithAQuestion() {
        for draft in ["/ask What now?", "/btw What now?", " /ASK  What now? \n"] {
            let parsed = ComposerSlashCommand.parse(draft)
            XCTAssertEqual(parsed?.command.asksSideQuestion, true, draft)
            XCTAssertEqual(parsed?.argument, "What now?", draft)
        }
        for draft in ["/ask", "/btw "] {
            let parsed = ComposerSlashCommand.parse(draft)
            XCTAssertEqual(parsed?.command.asksSideQuestion, true, draft)
            XCTAssertEqual(parsed?.argument, "", draft)
        }
        // A longer word is a message, and the other commands ask nothing.
        XCTAssertNil(ComposerSlashCommand.parse("/asking for a friend"))
        XCTAssertEqual(ComposerSlashCommand.parse("/restart")?.command.asksSideQuestion, false)
        XCTAssertEqual(ComposerSlashCommand.suggestions(for: "/a").map(\.title), ["/autopilot", "/ask <question>"])
        // /btw runs and is not offered: it is another name for /ask.
        XCTAssertEqual(ComposerSlashCommand.suggestions(for: "/b"), [])
    }

    func testAQuestionIsAskedWithoutAMessageAndItsAnswerStaysByTheComposerUntilItIsClosed() async {
        let copilot = Copilot(holds: true)
        let composer = copilot.composer()
        let first = Task { await run(" /ask  Are we done? ", in: composer) }
        await asked(copilot)
        // While Copilot answers, the question shows and the field is free for the next message.
        XCTAssertEqual(asking(composer), "Are we done?")
        XCTAssertEqual(composer.prompt, "")
        XCTAssertNil(composer.statusMessage)
        composer.prompt = "Carry on"
        XCTAssertTrue(composer.canSend(workflow: workflow(), operation: operation))
        // A second question waits for the first, in the command's words, and so does the command on its
        // own: the panel is the question's until it is answered.
        for draft in ["/btw And now?", "/ask"] {
            composer.prompt = draft
            XCTAssertEqual(composer.slashCommandBlockedReason, AppModel.anotherSideQuestion, draft)
            XCTAssertFalse(composer.canSend(workflow: workflow(), operation: operation), draft)
        }
        composer.prompt = "Carry on"

        copilot.answer(.success("Not yet: two tests fail."))
        await first.value
        XCTAssertEqual(composer.sidePanel, .answered(question: "Are we done?", answer: "Not yet: two tests fail."))
        XCTAssertEqual(composer.prompt, "Carry on", "the next message is left as it was typed")
        XCTAssertEqual(copilot.questions, ["Are we done?"])

        // The next answer replaces it, and closing puts it away.
        let second = Task { await run("/btw And now?", in: composer) }
        await asked(copilot)
        XCTAssertEqual(asking(composer), "And now?")
        copilot.answer(.success("Done."))
        await second.value
        XCTAssertEqual(composer.sidePanel, .answered(question: "And now?", answer: "Done."))
        XCTAssertNotNil(composer.closeSidePanelOnEscape)
        composer.closeSidePanel()
        XCTAssertNil(composer.sidePanel)
        XCTAssertNil(composer.closeSidePanelOnEscape, "without a panel Escape stays the field's own")
        // Closed while Copilot answers, it opens again with the answer, which was asked for.
        let third = Task { await run("/ask Sure?", in: composer) }
        await asked(copilot)
        composer.closeSidePanel()
        copilot.answer(.success("Sure."))
        await third.value
        XCTAssertEqual(composer.sidePanel, .answered(question: "Sure?", answer: "Sure."))
    }

    private let parked = "The session is parked, so its Copilot cannot be asked."
    private var notAnswered: Composer.SidePanel { .failed(question: "Are we done?", reason: parked) }

    func testAQuestionThatIsNotAnsweredStaysInThePanelWithTheReasonAndOutOfTheField() async {
        let copilot = Copilot(holds: true)
        let composer = copilot.composer()
        let refused = Task { await run("/ask Are we done?", in: composer) }
        await asked(copilot)
        copilot.answer(.failure(parked, code: "parked"))
        await refused.value
        XCTAssertEqual(composer.sidePanel, notAnswered)
        XCTAssertEqual(notAnswered.title, "/ask Are we done?")
        XCTAssertEqual(notAnswered.copied, "/ask Are we done?", "Copy takes it, to be pasted and asked again")
        XCTAssertEqual(notAnswered.announcement, parked, "VoiceOver is told why")
        XCTAssertNil(composer.statusMessage, "the status line is a message's")
        XCTAssertEqual(composer.prompt, "", "a question writes the field once, when it empties it")
        XCTAssertFalse(composer.isAsking)

        // Asked again, the panel is the new question's, and a message typed meanwhile stays as typed.
        let again = Task { await run("/ask Are we done?", in: composer) }
        await asked(copilot)
        XCTAssertEqual(asking(composer), "Are we done?")
        composer.prompt = "Carry on"
        copilot.answer(.failure(parked, code: "parked"))
        await again.value
        XCTAssertEqual(composer.prompt, "Carry on")
        XCTAssertEqual(composer.sidePanel, notAnswered)
    }

    func testAQuestionThatFailsLeavesAMessageItsFieldAndItsStatusLine() async {
        let copilot = Copilot(holds: true)
        let composer = copilot.composer()
        // The question fails while a message waits for its outcome: the field and the status line are
        // the message's, and the panel says why.
        var question = Task { await run("/ask Are we done?", in: composer) }
        await asked(copilot)
        var sent = await message(in: composer, of: copilot)
        let waiting = composer.statusMessage
        XCTAssertNotNil(waiting)
        copilot.answer(.failure(parked, code: "parked"))
        await question.value
        XCTAssertEqual(composer.sidePanel, notAnswered)
        XCTAssertEqual(composer.prompt, "")
        XCTAssertEqual(composer.statusMessage, waiting)
        // Refused, the message returns alone: sent again, it cannot carry the question into the conversation.
        copilot.outcome?.resume(returning: RemoteWorkflowActionResult(state: .rejected))
        copilot.outcome = nil
        await sent.value
        XCTAssertEqual(composer.prompt, "Carry on")
        XCTAssertEqual(composer.sidePanel, notAnswered)

        // The other order: the message ends unconfirmed first, and the question's failure leaves what
        // the composer says of it.
        question = Task { await run("/ask Are we done?", in: composer) }
        await asked(copilot)
        sent = await message(in: composer, of: copilot)
        copilot.outcome?.resume(returning: RemoteWorkflowActionResult(state: .indeterminate, operationId: "a-message"))
        await sent.value
        let unconfirmed = composer.statusMessage
        XCTAssertNotNil(unconfirmed)
        copilot.answer(.failure(parked, code: "parked"))
        await question.value
        XCTAssertEqual(composer.statusMessage, unconfirmed)
        XCTAssertEqual(composer.prompt, "Carry on")
        XCTAssertEqual(composer.sidePanel, notAnswered)
    }

    func testTheCommandOnItsOwnReopensTheLastAnswerOrSaysWhatToType() async {
        let copilot = Copilot()
        let composer = copilot.composer()
        composer.lastSideAnswer = { ("Are we done?", "Not yet.") }
        await run("/ask", in: composer)
        XCTAssertEqual(composer.sidePanel, .answered(question: "Are we done?", answer: "Not yet."))
        XCTAssertEqual(composer.prompt, "")
        // With no answer for this conversation the panel's place says so.
        composer.lastSideAnswer = { nil }
        await run("/btw", in: composer)
        XCTAssertEqual(composer.sidePanel, .noAnswer)
        XCTAssertEqual(composer.prompt, "")
        XCTAssertTrue(copilot.questions.isEmpty, "reopening asks Copilot nothing")
    }

    func testASideQuestionTakesNoAttachmentsAndTheDraftKeepsItsTextAndAttachments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The store waits for the test's look, so the file is still being attached when the test looks.
        let storing = expectation(description: "the file is being stored")
        let looked = DispatchSemaphore(value: 0)
        let copilot = Copilot()
        let composer = copilot.composer(attachmentStore: RemoteAttachmentStore(sessionsDirectory: root) { _ in
            storing.fulfill()
            _ = looked.wait(timeout: .now() + 3)
        })
        let attaching = workflow(
            capabilities: RemoteSessionActionKind.allCases.map(\.rawValue) + [RemoteAttachmentContract.fileCapability])
        let note = root.appendingPathComponent("note.md")
        try Data("# Note\n".utf8).write(to: note)
        // A file still being attached is not on the draft yet, and the question waits for it all the same.
        composer.prompt = "/ask Are we done?"
        let attach = Task { await composer.attachFiles([note], workflow: attaching, operation: operation) }
        await fulfillment(of: [storing], timeout: 3)
        XCTAssertTrue(composer.isAttaching && composer.attachments.isEmpty)
        XCTAssertEqual(composer.slashCommandBlockedReason, ComposerSlashCommand.askTakesNoAttachments)
        looked.signal()
        await attach.value
        XCTAssertEqual(composer.attachments.count, 1)

        for draft in ["/ask Are we done?", "/btw"] {
            composer.prompt = draft
            XCTAssertEqual(composer.slashCommandBlockedReason, ComposerSlashCommand.askTakesNoAttachments, draft)
            XCTAssertFalse(composer.canSend(workflow: attaching, operation: operation), draft)
            // Run anyway, the draft and its attachment stay and Copilot is asked nothing.
            await run(draft, in: composer, workflow: attaching)
            XCTAssertEqual(composer.prompt, draft)
            XCTAssertEqual(composer.attachments.count, 1, draft)
            XCTAssertNil(composer.sidePanel, draft)
        }
        XCTAssertTrue(copilot.questions.isEmpty)
    }

    func testAQuestionTooLongToAskIsRefusedBeforeTheFieldIsEmptied() async {
        let copilot = Copilot()
        let composer = copilot.composer()
        let limit = SessionInputValidation.maximumPromptBytes
        composer.prompt = "/ask " + String(repeating: "a", count: limit)
        XCTAssertNil(composer.slashCommandBlockedReason)
        let draft = "/ask " + String(repeating: "a", count: limit + 1)
        composer.prompt = draft
        XCTAssertEqual(composer.slashCommandBlockedReason, ComposerSlashCommand.askTooLong)
        XCTAssertFalse(composer.canSend(workflow: workflow(), operation: operation))
        await run(draft, in: composer)
        XCTAssertEqual(composer.prompt, draft)
        XCTAssertNil(composer.sidePanel)
        XCTAssertTrue(copilot.questions.isEmpty)
    }

    func testTheComposerSaysWhatAQuestionReadsOnlyWhenTheTrackerHasCounted() {
        let composer = Copilot().composer()
        composer.prompt = "/ask Are we done?"
        XCTAssertEqual(
            composer.sideQuestionCost(workflow: workflow(tokens: 30_574)),
            "Copilot reads the session's context again to answer: about \(30_574.formatted()) tokens."
        )
        // No count, no line: before a conversation's first turn and after a tracker restart there is none.
        XCTAssertNil(composer.sideQuestionCost(workflow: workflow()))
        XCTAssertNil(composer.sideQuestionCost(workflow: nil))
        // Only a question reads the conversation.
        for draft in ["/ask", "Are we done?", "/rename Are we done?"] {
            composer.prompt = draft
            XCTAssertNil(composer.sideQuestionCost(workflow: workflow(tokens: 30_574)), draft)
        }
    }

    func testThePanelSaysWhatToTypeWhenThereIsNoAnswerAndCopiesAnAnswer() {
        XCTAssertEqual(Composer.SidePanel.asking(question: "Are we done?", since: Date()).title, "/ask Are we done?")
        XCTAssertEqual(
            Composer.SidePanel.noAnswer.title, "No side answer in this conversation yet. Type /ask and a question.")
        // Copy takes an answer; there is nothing to take while Copilot answers or when there is no answer.
        XCTAssertEqual(Composer.SidePanel.answered(question: "Are we done?", answer: "Not yet.").copied, "Not yet.")
        XCTAssertNil(Composer.SidePanel.asking(question: "Are we done?", since: Date()).copied)
        XCTAssertNil(Composer.SidePanel.noAnswer.copied)
        // VoiceOver is told that there is an answer, not the answer, or that there is none to reopen, and
        // nothing while Copilot answers.
        XCTAssertEqual(
            Composer.SidePanel.answered(question: "Are we done?", answer: "Not yet.").announcement,
            "Copilot answered the side question")
        XCTAssertNil(Composer.SidePanel.asking(question: "Are we done?", since: Date()).announcement)
        XCTAssertEqual(Composer.SidePanel.noAnswer.announcement, Composer.SidePanel.noAnswer.title)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        SideAnswerView.copy("Not yet.", to: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Not yet.")
    }

    @available(*, deprecated, message: "sets an attribute of the app with AppKit's older accessibility calls")
    func testTheComposerDrawsThePanelAndWhatAQuestionReadsAndEscapeOrCloseClosesThePanel() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -16_000, y: -16_000, width: 420, height: 360),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.makeFirstResponder(nil)
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        let copilot = Copilot(holds: true)
        let composer = copilot.composer()
        composer.lastSideAnswer = { ("Are we done?", "**Not yet.**") }
        await run("/ask", in: composer)
        composer.prompt = "Carry on"
        let host = NSHostingView(rootView: TranscriptPromptComposerView(
            composer: composer, workflow: workflow(tokens: 30_574), operation: operation,
            workflowProvider: nil, operationProvider: nil,
            onAction: { _ in RemoteWorkflowActionResult(state: .applied) }, onPreview: { _ in }
        ).environment(\.controlActiveState, .key))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 360)
        window.contentView = host
        window.orderBack(nil)
        func pump() async {
            for _ in 0..<8 {
                CFRunLoopRunInMode(.defaultMode, 0, false)
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
        }
        func fields(in view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(fields)
        }
        await pump()
        let field = try XCTUnwrap(fields(in: host).first)
        XCTAssertTrue(window.makeFirstResponder(field))
        await pump()
        // The panel is still there after the view has redrawn, and the composer is taller by it.
        XCTAssertNotNil(composer.sidePanel)
        // The answer is drawn as Copilot's replies are, in text that can be selected, and in a scroll view
        // of its own, short as it is, so that selecting in it stays in it.
        let answers = MarkdownSelectableTextView.peerSelectableTextViews(in: host)
        XCTAssertEqual(answers.map(\.string), ["Not yet."])
        let scrollView = try XCTUnwrap(answers.first?.enclosingScrollView)
        XCTAssertLessThan(scrollView.frame.height, 60, "a short answer's scroll view is as tall as its text")
        let heightWithPanel = host.fittingSize.height
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
        await pump()
        XCTAssertNil(composer.sidePanel)
        XCTAssertEqual(composer.prompt, "Carry on")
        let height = host.fittingSize.height
        XCTAssertLessThan(height, heightWithPanel)
        // A long answer has the panel grow to its limit and scroll there.
        composer.lastSideAnswer = { ("Are we done?", Array(repeating: "Not yet.", count: 400).joined(separator: "\n")) }
        await run("/ask", in: composer)
        composer.prompt = "Carry on"
        await pump()
        XCTAssertEqual(
            host.fittingSize.height - height, heightWithPanel - height + SideAnswerView.maxHeight, accuracy: 30)
        // Close in the panel closes it too.
        let restore = assistiveClient()
        defer { restore() }
        await pump()
        XCTAssertNotNil(accessibilityElement(under: host, labelled: "Copy"), "the composer's Copy is named plainly")
        let close = try XCTUnwrap(accessibilityElement(under: host, labelled: "Close"))
        _ = close.perform(NSSelectorFromString("accessibilityPerformPress"))
        await pump()
        XCTAssertNil(composer.sidePanel)
        // A question in the field adds the line that says what it reads.
        composer.prompt = "/ask Are we done?"
        await pump()
        XCTAssertGreaterThan(host.fittingSize.height, height)
        // With no answer to reopen, the panel is one line. While Copilot answers, and when it has not, a
        // second line says so.
        composer.lastSideAnswer = { nil }
        await run("/ask", in: composer)
        composer.prompt = "Carry on"
        await pump()
        let oneLine = host.fittingSize.height
        let question = Task { await run("/ask Are we done?", in: composer) }
        await asked(copilot)
        composer.prompt = "Carry on"
        await pump()
        XCTAssertGreaterThan(host.fittingSize.height, oneLine)
        copilot.answer(.failure(parked, code: "parked"))
        await question.value
        await pump()
        XCTAssertEqual(composer.sidePanel, notAnswered)
        XCTAssertGreaterThan(host.fittingSize.height, oneLine)
    }
}
