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
    /// `takeUp` is how long the tracker has to say that it took the question up.
    func askSessionCommand(
        _ request: ControlRequest, pollInterval: Duration = .milliseconds(500),
        wait: Duration = .seconds(ControlClient.askSessionTimeout - 5), takeUp: Duration = .seconds(15)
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
        // The files of a session on another host are mirrored: its tracker reads and writes them there.
        let elsewhere = locateIndex(sessionId).map {
            resolvedRemoteHost(for: projects[$0.p].sessions[$0.s]) != nil
        } ?? false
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
            // while the session works. Run /restart is said only for a session the app finds settled idle, by
            // the check its own /restart uses: there a restart stops no work. Anywhere else, ask again.
            guard let workflow = snapshot.workflow, sessionIsSettledIdle(
                sessionId: sessionId, snapshot: snapshot, workflow: workflow, now: Date(), allowingSchedules: true
            ) else {
                return .failure("The session's tracker does not offer side questions yet, and the app does not "
                    + "find the session idle. After an update a tracker reloads by itself when its session is "
                    + "next idle: ask again then, and do not restart it.", code: "busy")
            }
            // On another host a restart loads the tracker that host holds, which may be an older one.
            guard !elsewhere else {
                return .failure("This session runs on another host, and its tracker there does not offer side "
                    + "questions. Update the tracker on that host, then run /restart in the session; a Copilot that "
                    + "still does not offer them after that needs updating.", code: "invalid")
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
        // The tracker says that it has taken a question up before it asks Copilot. One that it has not taken
        // up in `takeUp` is taken back: left there it would be asked whenever a tracker found it, with nobody
        // waiting for the answer, and until then the next question would be refused.
        let ends = ContinuousClock.now.advanced(by: wait)
        var receipt = await terminalReceipt(
            sessionId: sessionId, operation: operation, kind: kind.rawValue,
            pollInterval: pollInterval, adapter: adapter, wait: takeUp, orTakenUp: true
        )
        guard receipt != nil else {
            adapter.takeBack(sessionId: sessionId, kind: kind, operation: operation)
            // Only this Mac's copy is taken back: one already carried to another host may be answered there.
            return .failure(
                elsewhere
                    ? "The session's tracker did not take the question in time, so it was taken back on this Mac. "
                        + "What mirrors the session's files may not carry side questions yet. If it had carried "
                        + "this one, the session's host may still answer it: look in the session's answer file "
                        + "before asking again."
                    : "The session's tracker did not take the question, so it was taken back. Ask again; for a "
                        + "session on another host, what mirrors its files may not carry side questions yet.",
                code: "rejected")
        }
        if receipt?.state.isTerminal != true {
            // The clock counts on while this Mac sleeps, so the time left can be less than none.
            receipt = await terminalReceipt(
                sessionId: sessionId, operation: operation, kind: kind.rawValue, pollInterval: pollInterval,
                adapter: adapter, wait: max(.zero, ContinuousClock.now.duration(to: ends))
            )
        }
        guard receipt?.state == .applied else {
            // Without the tracker's last word its handoff may still be there.
            if receipt == nil { adapter.takeBack(sessionId: sessionId, kind: kind, operation: operation) }
            return .failure(
                Self.unansweredSideQuestions[receipt?.errorCode ?? ""]
                    ?? "Couldn't confirm an answer: the session's tracker stopped answering, or its conversation changed.",
                code: (receipt?.state ?? .indeterminate).rawValue
            )
        }
        // The file holds the session's last answer, which is this request's only when it names it.
        struct Filed: Decodable { let operationId, answer: String }
        let file = agentActivityDirectory.appendingPathComponent("\(sessionId).side-answer.json")
        func answer() -> String? {
            guard let filed = try? JSONDecoder().decode(Filed.self, from: Data(contentsOf: file)),
                  filed.operationId == operation.operationId else { return nil }
            return filed.answer
        }
        var answered = answer()
        // On this Mac the tracker files the answer before the receipt, so a file that does not name the
        // request was replaced. The files of a session on another host come one after another, and the
        // answer can come after the receipt that speaks of it: it is looked for again.
        var looks = elsewhere ? 5 : 0
        while answered == nil, looks > 0 {
            looks -= 1
            try? await ContinuousClock().sleep(until: .now.advanced(by: pollInterval))
            answered = answer()
        }
        guard let answered else {
            return .failure(
                elsewhere
                    ? "Couldn't confirm the answer: Copilot answered, but its answer has not reached this Mac from "
                        + "the session's host, or a newer side question's answer replaced it. It may still arrive "
                        + "in the session's answer file, which /ask on its own in the composer shows: look there "
                        + "before asking again."
                    : "A newer side question's answer replaced this one before it was read. Ask again.",
                code: "rejected")
        }
        return .success(answered)
    }

    /// The session's last side answer, when it was given in the conversation the session is in now.
    /// The file outlives `/clear`, `/new` and a restart, and names the conversation it was asked in.
    func lastSideAnswer(sessionId: String) -> (question: String, answer: String)? {
        struct Filed: Decodable { let copilotSessionId, question, answer: String }
        let file = agentActivityDirectory.appendingPathComponent("\(sessionId).side-answer.json")
        guard let filed = try? JSONDecoder().decode(Filed.self, from: Data(contentsOf: file)),
              let snapshot = receiptBoundSnapshot(sessionId: sessionId, now: { Date() }),
              filed.copilotSessionId == snapshot.copilotSessionId else { return nil }
        return (filed.question, filed.answer)
    }
}
