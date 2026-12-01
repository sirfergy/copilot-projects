import Foundation
import CryptoKit
import CopilotProjectsCore
import CopilotProjectsProtocol

extension AppModel {
    private struct PendingQuestions: Encodable {
        let questions: [TrackedUserInput]
        let forms: [TrackedElicitation]
    }

    /// `questions` lists what a session's Copilot waits on as its tracker publishes it.
    /// `answer-question` answers one as the session's own card does, and answers with the
    /// tracker's receipt. `answer-child-questions` sets whether a session answers the
    /// questions of its child sessions.
    func questionCommand(
        _ request: ControlRequest, pollInterval: Duration = .milliseconds(500)
    ) async -> ControlResponse {
        let sessionId = request.sessionId ?? ""
        if let refusal = automationRefusal(sessionId: sessionId, projectId: request.projectId) { return refusal }
        if request.command == "answer-child-questions", let location = locateIndex(sessionId) {
            projects[location.p].sessions[location.s].answersChildQuestions = request.action != "off"
            save()
            return .success(code: request.action == "off" ? "off" : "on")
        }
        let adapter = CLIOperationAdapter(
            activityDirectory: agentActivityDirectory, resumeMarkerDirectory: resumeMarkerDirectory)
        // The snapshot an answer binds to: a disconnected tracker's list, or another Copilot's, is not read.
        guard let snapshot = adapter.loadReceiptBoundSnapshot(sessionId: sessionId, now: { Date() }) else {
            return .failure("the session's tracker is not ready", code: "busy")
        }
        let questions = snapshot.trackedUserInputs ?? [], forms = snapshot.trackedElicitations ?? []
        guard request.command == "answer-question" else {
            return Self.questionJSON(PendingQuestions(questions: questions, forms: forms)).map { .success($0) }
                ?? .failure("could not encode the session's questions")
        }
        let requestId = request.requestId ?? ""
        let isQuestion = questions.contains { $0.requestId == requestId }
        guard isQuestion || forms.contains(where: { $0.requestId == requestId }) else {
            return .failure("That question is no longer waiting for an answer.", code: "gone")
        }
        let result: RemoteWorkflowActionResult
        switch (isQuestion, request.action) {
        case (true, "choice"), (true, "text"):
            result = await performLocalUserInputAnswer(
                sessionId: sessionId,
                answer: RemoteUserInputAnswer(
                    requestId: requestId, answer: request.text ?? "", wasFreeform: request.action == "text"),
                pollInterval: pollInterval)
        case (false, "decline"):
            result = await performLocalElicitationAnswer(
                sessionId: sessionId, answer: RemoteElicitationAnswer(requestId: requestId, action: .decline),
                pollInterval: pollInterval)
        case (false, "values-file"):
            guard let values = try? JSONDecoder().decode(
                [String: RemoteJSONValue].self, from: Data((request.text ?? "").utf8)) else {
                return .failure("the values file must hold a JSON object", code: "bad-request")
            }
            result = await performLocalElicitationAnswer(
                sessionId: sessionId,
                answer: RemoteElicitationAnswer(requestId: requestId, action: .accept, content: values),
                pollInterval: pollInterval)
        default:
            return .failure(
                isQuestion ? "this question takes --choice or --text" : "this form takes --values-file or --decline",
                code: "bad-request")
        }
        if result.state == .applied { return .success(code: "applied") }
        return .failure(
            "\(result.message ?? "Copilot did not apply this answer.") See what the session asks with: "
                + "copilot-projects questions --session \(sessionId)", code: result.state.rawValue)
    }

    /// Steers a parent that answers its children's questions with each question in `snapshot`
    /// its conversation was not asked yet: the question, and the command that answers it.
    /// Returns whether all that `snapshot` waits on is questions the parent's Copilot took.
    func askParentToAnswer(
        _ snapshot: AgentActivitySnapshot, projectIndex pi: Int, sessionId: String, now: Date
    ) -> Bool {
        // A parked parent is not woken for a question, and answers none while it is parked.
        guard let parentId = projects[pi].effectiveParentSessionId(for: sessionId),
              let parent = projects[pi].sessions.first(where: { $0.id == parentId }),
              parent.answersChildQuestions, parent.parked == nil else { return false }
        let questions = snapshot.trackedUserInputs ?? [], forms = snapshot.trackedElicitations ?? []
        var pending: [(id: String, question: any Encodable, answer: String)] = questions.map {
            ($0.requestId, $0, "--choice TEXT\nTEXT is one of \"choices\". When \"allowFreeform\" is true, "
                + "--text TEXT gives another answer instead.")
        }
        // Values answer only a form, and a form is what the session's own card shows one for.
        pending += forms.filter { $0.remoteRequest().form != nil }.map {
            ($0.requestId, $0, "--values-file PATH\nPATH is a file that holds a JSON object with a value for each "
                + "property of \"schema\". To decline to answer, pass --decline in place of --values-file PATH.")
        }
        // A prompt's request id names the parent, its conversation and the question. So an app that
        // starts again does not ask twice, and another parent or a new conversation is asked again.
        let conversation = ownedActivity(parent)?.conversationEpoch ?? ""
        let requestIds = pending.map { ask in
            SHA256.hash(data: Data("\(parentId)\u{0}\(conversation)\u{0}\(sessionId)\u{0}\(ask.id)".utf8))
                .withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
        }
        var asked = (questionsAskedOfParent[sessionId] ?? [:]).filter { requestIds.contains($0.key) }
        var taken = true
        for (ask, requestId) in zip(pending, requestIds) {
            if let known = asked[requestId] {
                taken = taken && known
                continue
            }
            let id = "'" + ask.id.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let start = "Your child session \(sessionId) asks a question and waits for the answer. "
                + "You answer the questions of your child sessions, so "
            let answer = "To answer, run:\ncopilot-projects answer-question --session \(sessionId) "
                + "--request-id \(id) \(ask.answer)"
            // A question too long for a prompt, or with a character a prompt cannot hold, is read with the command.
            let prompt = Self.questionJSON(ask.question).map { "\(start)answer this one:\n\n\($0)\n\n\(answer)" }
                .flatMap { SessionInputValidation.isValidPrompt($0) ? $0 : nil }
                ?? "\(start)read this one with:\ncopilot-projects questions --session \(sessionId)\n\n\(answer)"
            let response = sendPullRequestsSessionPrompt(
                requestId: requestId, projectId: nil, sessionId: parentId, prompt: prompt, mode: .immediate, now: now)
            taken = taken && response.ok
            // The tracker's receipt and a refusal are final. A prompt its tracker has not answered
            // for yet, and a parent that is busy, are read again at the next status pass.
            if response.code != "queued" && response.code != "busy" { asked[requestId] = response.ok }
        }
        questionsAskedOfParent[sessionId] = asked.isEmpty ? nil : asked
        var others = snapshot
        (others.trackedUserInputs, others.trackedElicitations) = (nil, nil)
        return !others.hasPendingInput && pending.count == questions.count + forms.count && taken
    }

    private nonisolated static func questionJSON(_ value: some Encodable) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}
