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
        guard let snapshot = adapter.loadFreshSnapshot(sessionId: sessionId, now: { Date() }) else {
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
        // With no operation the tracker was handed nothing: the answer does not fit the question,
        // the question was answered meanwhile, or another answer is on its way. A receipt is final.
        guard result.operationId != nil else {
            return .failure(
                "\(result.message ?? "The answer could not be sent.") Check it against the question: "
                    + "copilot-projects questions --session \(sessionId)", code: "invalid")
        }
        return .failure(result.message ?? "Copilot did not apply this answer.", code: result.state.rawValue)
    }

    /// Steers a parent that answers its children's questions with each question in `snapshot`
    /// it was not asked yet: the question, and the command that answers it. Returns whether
    /// all that `snapshot` waits on is questions the parent's session took.
    func askParentToAnswer(
        _ snapshot: AgentActivitySnapshot, projectIndex pi: Int, sessionId: String, now: Date
    ) -> Bool {
        guard let parentId = projects[pi].effectiveParentSessionId(for: sessionId),
              projects[pi].sessions.contains(where: { $0.id == parentId && $0.answersChildQuestions }) else {
            return false
        }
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
        var asked = (questionsAskedOfParent[sessionId] ?? [:]).filter { id, _ in pending.contains { $0.id == id } }
        for ask in pending where asked[ask.id] == nil {
            let id = "'" + ask.id.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let start = "Your child session \(sessionId) asks a question and waits for the answer. "
                + "You answer the questions of your child sessions, so "
            let answer = "To answer, run:\ncopilot-projects answer-question --session \(sessionId) "
                + "--request-id \(id) \(ask.answer)"
            // A question too long for a prompt, or with a character a prompt cannot hold, is read with the command.
            let prompt = Self.questionJSON(ask.question).map { "\(start)answer this one:\n\n\($0)\n\n\(answer)" }
                .flatMap { SessionInputValidation.isValidPrompt($0) ? $0 : nil }
                ?? "\(start)read this one with:\ncopilot-projects questions --session \(sessionId)\n\n\(answer)"
            // The request id comes from the question's, so an app that starts again does not ask twice.
            let requestId = SHA256.hash(data: Data("\(parentId)\u{0}\(sessionId)\u{0}\(ask.id)".utf8))
                .withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
            let response = sendPullRequestsSessionPrompt(
                requestId: requestId, projectId: nil, sessionId: parentId, prompt: prompt, mode: .immediate, now: now)
            // A parent that is busy, as one that waits for the user is, is asked again at the next status pass.
            if response.ok || response.code != "busy" { asked[ask.id] = response.ok }
        }
        questionsAskedOfParent[sessionId] = asked.isEmpty ? nil : asked
        var others = snapshot
        (others.trackedUserInputs, others.trackedElicitations) = (nil, nil)
        return !others.hasPendingInput && pending.count == questions.count + forms.count
            && pending.allSatisfy { asked[$0.id] == true }
    }

    private nonisolated static func questionJSON(_ value: some Encodable) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}
