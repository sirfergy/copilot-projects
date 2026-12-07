import Foundation
import CopilotProjectsCore
import CopilotProjectsProtocol

extension AppModel {
    /// Said by `ask-session`, and by the composer, of a question asked while another is in flight.
    static let anotherSideQuestion =
        "Another side question to this session is being answered. Try again when it has been."

    /// What the app says of a side question that Copilot did not answer, by its tracker's error code.
    private static let unansweredSideQuestions = [
        "no-answer": "Copilot gave no answer, or a newer question to this session replaced this one.",
        "unsupported-runtime": "This session's Copilot does not offer side questions.",
        "target-unavailable": "The session's tracker refused the question.",
        "receipt-timeout":
            "No answer in 120 seconds. A long session answers slowly, and a question that times out still costs.",
    ]

    /// `ask-session`: has a session's Copilot answer a side question, which reads the conversation and
    /// leaves it as it was, and answers with what Copilot said. `wait` is how long the tracker's receipt
    /// is waited for: 5 seconds less than the command's client waits, and 5 more than the tracker gives Copilot.
    func askSessionCommand(
        _ request: ControlRequest, pollInterval: Duration = .milliseconds(500),
        wait: Duration = .seconds(ControlClient.askSessionTimeout - 5)
    ) async -> ControlResponse {
        let sessionId = request.sessionId ?? ""
        if let refusal = automationRefusal(sessionId: sessionId, projectId: request.projectId) { return refusal }
        // An empty question costs model calls and gets no answer, and a question is as long as a prompt may be.
        guard let question = request.prompt,
              !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              question.utf8.count <= CLIMain.maximumPromptBytes else {
            return .failure(
                "ask-session takes a question of at most \(CLIMain.maximumPromptBytes) bytes", code: "bad-request")
        }
        // A parked session's Copilot is stopped, so the caller is told what to run first.
        guard parkedState(sessionId) == nil else {
            return .failure("The session is parked, so its Copilot cannot be asked. Run copilot-projects "
                + "unpark-session --session \(sessionId), then ask again.", code: "parked")
        }
        // A question is handed over on this Mac, where the tracker of a session on another host does not look.
        guard let location = locateIndex(sessionId),
              resolvedRemoteHost(for: projects[location.p].sessions[location.s]) == nil else {
            return .failure("Only a Copilot session on this Mac can be asked a side question.", code: "invalid")
        }
        let adapter = CLIOperationAdapter(
            activityDirectory: agentActivityDirectory, resumeMarkerDirectory: resumeMarkerDirectory)
        // The tracker says what it offers. It offers nothing while it has not read Copilot yet, is about
        // to restart it or cannot read it, and may offer this again.
        guard let snapshot = adapter.loadFreshSnapshot(sessionId: sessionId, now: { Date() }),
              let epoch = snapshot.remoteOperationProjection().conversationEpoch,
              snapshot.workflow?.capabilities.isEmpty != true else {
            return .failure("the session's tracker is not ready; try again", code: "busy")
        }
        let kind = CLISDKOperationKind.sessionSideQuestion
        guard snapshot.workflow?.capabilities.contains(kind.rawValue) == true else {
            // A tracker reloads only when its session is idle, so one from before an update is still there
            // while the session works. That session is told to ask again, and not to restart its work.
            let session = projects[location.p].sessions[location.s]
            guard session.status == .idle, !session.hasBackgroundWork,
                  !snapshot.foregroundTurnActive, !snapshot.scheduledTurnActive, snapshot.activeSubagents.isEmpty,
                  snapshot.runtimeActivity?.processing == false, !snapshot.hasPendingInput else {
                return .failure("The session's tracker does not offer side questions yet, and the session is "
                    + "working. After an update a tracker reloads by itself when its session is next idle: ask "
                    + "again then, and do not restart it.", code: "busy")
            }
            return .failure("Copilot in this session started before side questions were available, or does not "
                + "offer them. Run /restart in it first; a Copilot that still does not offer them after that "
                + "needs updating.", code: "invalid")
        }
        let operation = CLIOperationRequest(operationId: UUID().uuidString, conversationEpoch: epoch)
        // One handoff per session: a second question is refused while the first's is there.
        let handed = adapter.submitHostRequest(
            sessionId: sessionId, kind: kind, operation: operation, prompt: question)
        guard handed == .accepted else {
            return .failure(
                handed == .conflict ? Self.anotherSideQuestion : "the session's tracker is not ready; try again",
                code: "busy")
        }
        let receipt = await terminalReceipt(
            sessionId: sessionId, operation: operation, kind: kind.rawValue,
            pollInterval: pollInterval, adapter: adapter, wait: wait
        )
        guard receipt?.state == .applied else {
            return .failure(
                Self.unansweredSideQuestions[receipt?.errorCode ?? ""]
                    ?? "Couldn't confirm an answer: the session's tracker stopped answering, or its conversation changed.",
                code: (receipt?.state ?? .indeterminate).rawValue
            )
        }
        // The file holds the session's last answer, which is this request's only when it names it.
        struct Filed: Decodable { let operationId, answer: String }
        let file = agentActivityDirectory.appendingPathComponent("\(sessionId).side-answer.json")
        guard let filed = try? JSONDecoder().decode(Filed.self, from: Data(contentsOf: file)),
              filed.operationId == operation.operationId else {
            return .failure(
                "A newer side question's answer replaced this one before it was read. Ask again.", code: "rejected")
        }
        return .success(filed.answer)
    }

    /// The session's last side answer, when it was given in the conversation the session is in now.
    /// The file outlives `/clear`, `/new` and a restart, and names the conversation it was asked in.
    func lastSideAnswer(sessionId: String) -> (question: String, answer: String)? {
        struct Filed: Decodable { let copilotSessionId, question, answer: String }
        let file = agentActivityDirectory.appendingPathComponent("\(sessionId).side-answer.json")
        let adapter = CLIOperationAdapter(
            activityDirectory: agentActivityDirectory, resumeMarkerDirectory: resumeMarkerDirectory)
        guard let filed = try? JSONDecoder().decode(Filed.self, from: Data(contentsOf: file)),
              let snapshot = adapter.loadReceiptBoundSnapshot(sessionId: sessionId, now: { Date() }),
              filed.copilotSessionId == snapshot.copilotSessionId else { return nil }
        return (filed.question, filed.answer)
    }
}
