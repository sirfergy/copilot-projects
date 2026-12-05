import Foundation
import CryptoKit
import CopilotProjectsCore
import CopilotProjectsProtocol

extension AppModel {
    private struct PendingQuestions: Encodable {
        let questions: [TrackedUserInput]
        let forms: [TrackedElicitation]
        let answersChildQuestions: Bool?
    }

    /// `questions` lists what a session's Copilot waits on as its tracker publishes it, and says whether the
    /// session answers the questions of its child sessions unless the command names a request.
    /// `answer-question` answers a form that a parent can be told of, through the app's checks for an answer. It
    /// answers `rejected` when the app's checks refuse the answer, and otherwise with the tracker's receipt, or with
    /// `indeterminate` when its wait for one ends.
    /// `answer-child-questions` sets whether a session answers the questions of its child sessions.
    func questionCommand(
        _ request: ControlRequest, pollInterval: Duration = .milliseconds(500)
    ) async -> ControlResponse {
        let sessionId = request.sessionId ?? ""
        if let refusal = automationRefusal(sessionId: sessionId, projectId: request.projectId) { return refusal }
        if request.command == "answer-child-questions", let location = locateIndex(sessionId) {
            let before = projects[location.p].sessions[location.s].answersChildQuestions
            projects[location.p].sessions[location.s].answersChildQuestions = request.action != "off"
            // A setting that is not saved is lost when the app starts again, so the command does not report it.
            do { try persistWorkspace() }
            catch {
                NSLog("copilot-projects: failed to save workspace state: \(error)")
                projects[location.p].sessions[location.s].answersChildQuestions = before
                return .failure(
                    "The workspace could not be saved, so the setting is as it was.", code: "persistence-unavailable")
            }
            return .success(code: request.action == "off" ? "off" : "on")
        }
        // A parked session's Copilot is stopped. Its tracker would never be ready, so the answer says why.
        guard parkedState(sessionId) == nil else {
            return .failure("The session is parked, so it has no open questions.", code: "parked")
        }
        // The snapshot an answer binds to: a disconnected tracker's list, or another Copilot's, is not read.
        guard let snapshot = receiptBoundSnapshot(sessionId: sessionId, now: { Date() }) else {
            return .failure("the session's tracker is not ready", code: "busy")
        }
        let questions = snapshot.trackedUserInputs ?? [], forms = snapshot.trackedElicitations ?? []
        guard request.command == "answer-question" else {
            // A parent reads a child's question by its id. That reply holds no setting: it would be the child's.
            let only = request.requestId
            return Self.sortedJSON(PendingQuestions(
                questions: questions.filter { only == nil || $0.requestId == only },
                forms: forms.filter { only == nil || $0.requestId == only },
                answersChildQuestions: only != nil ? nil : projects.flatMap(\.sessions).contains {
                    $0.id == sessionId && $0.answersChildQuestions
                })).map { .success($0) }
                ?? .failure("could not encode the session's questions")
        }
        let requestId = request.requestId ?? ""
        let form = forms.first { $0.requestId == requestId }
        guard form?.parentMayAnswer == true else {
            // What Copilot asks with choices or for a typed answer, as it can for a consent, stays with the user.
            // So does every form a parent cannot be told of. One of them is what Copilot asks in its terminal,
            // where an answer counts as the user's own.
            return form != nil || questions.contains { $0.requestId == requestId }
                ? .failure("That question is answered in the session, not by this command.", code: "bad-request")
                : .failure("The session lists no open question of that id.", code: "gone")
        }
        var answer = RemoteElicitationAnswer(requestId: requestId, action: .decline)
        if request.action == "values-file" {
            guard let values = try? JSONDecoder().decode(
                [String: RemoteJSONValue].self, from: Data((request.text ?? "").utf8)) else {
                return .failure("the values file must hold a JSON object", code: "bad-request")
            }
            answer = RemoteElicitationAnswer(requestId: requestId, action: .accept, content: values)
        } else if request.action != "decline" {
            return .failure("a form takes --values-file or --decline", code: "bad-request")
        }
        let result = await performLocalElicitationAnswer(
            sessionId: sessionId, answer: answer, pollInterval: pollInterval)
        if result.state == .applied { return .success(code: "applied") }
        return .failure(
            "\(result.message ?? "Copilot did not apply this answer.") See what the session asks with: "
                + "copilot-projects questions --session \(sessionId) --request-id="
                + TerminalController.shellSingleQuote(requestId), code: result.state.rawValue)
    }

    /// Steers a parent that answers its children's questions for each form in `snapshot` that names a tool call
    /// and no source and that the session's own card shows as a form, with the commands that read it and answer
    /// it. The session goes on waiting for the user. Returns the request ids of those forms that the parent
    /// has. With no reading of the parent to tell by it returns nil, but on the first pass of an app that
    /// starts again it leaves each such form with the parent.
    func askParentToAnswer(
        _ snapshot: AgentActivitySnapshot, projectIndex pi: Int, sessionId: String, live: Set<String>?, now: Date
    ) -> Set<String>? {
        // A parked parent is not woken for a question.
        guard let parentId = projects[pi].effectiveParentSessionId(for: sessionId),
              let parent = projects[pi].sessions.first(where: { $0.id == parentId }),
              parent.answersChildQuestions, parent.parked == nil else { return [] }
        // The rest of what the session asks stays with the user.
        let forms = snapshot.parentForms
        // A parent whose Copilot or tracker is gone, by the rule that sets its own status, answers no question,
        // and one the app has no reading of has no conversation to send a question into. The first pass of an
        // app that starts again alerts no one. So where it cannot tell what the parent has, it carries the
        // forms as the parent's, and the next pass that finds the parent without one of them alerts.
        let carried = launchScanPending ? Set(forms.map(\.requestId)) : nil
        let gone = live?.contains(parentId) == false || parent.trackerWarning != nil
        guard Self.trackerOnly(ownedActivity(parent), held: parent.status, gone: gone, now: now).state != .gone
        else { return carried ?? [] }
        guard let activity = ownedActivity(parent), let conversation = activity.conversationEpoch
        else { return carried }
        // The parent has a form that its tracker was handed and did not refuse while it is in a foreground turn,
        // whichever turn. Until a status pass has seen it in one with the prompt applied, a parent that is idle
        // since before the prompt has it too: it has not begun the turn the prompt starts. After, a parent in no
        // turn has given the form up, whatever the time of its last transition: a tracker that hears no event of
        // a turn ends it and leaves that time as it was. The first pass of an app that starts again leaves each
        // form whose record the send gave it with the parent: a prompt can be refused, or a turn end, while the
        // app is not running.
        func parentHas(_ requestId: UUID) -> Bool {
            guard let sent = sentPullRequestsPrompts[requestId] else { return false }
            let receipt = activity.operationReceipts?.first { $0.operationId == requestId.uuidString }?.state
            let refused = receipt == .rejected || receipt == .indeterminate
            // An app that quit before it handed the prompt over left its record pending.
            let handed = sent.state == .queued || sent.state == .delivered
            let sentAt = Int64(sent.createdAt.timeIntervalSince1970 * 1_000)
            // Only a reading that lists the prompt as applied shows the parent in a turn with it. Before, the
            // turn a reading shows may have ended: a pass with no scan before it holds an older reading, and a
            // tracker that hears no event of a turn's end still shows the turn for two heartbeats.
            if activity.foregroundTurnActive, receipt == .applied { questionsSeenInTurn.insert(requestId) }
            return launchScanPending || handed && !refused && (activity.foregroundTurnActive
                || !questionsSeenInTurn.contains(requestId) && activity.foregroundTransitionMilliseconds ?? 0 <= sentAt)
        }
        // The parent's tracker takes one prompt at a time and keeps its file until its receipt. Asking
        // the send while the file is there writes the ledger and sends nothing.
        let slot = SessionArtifacts.cliOperationHandoffURL(
            sessionId: parentId, suffix: "\(CLISDKOperationKind.sessionSend.rawValue).json",
            sessionsDirectory: agentActivityDirectory).path
        // Every form is judged: one that the parent cannot be sent leaves it the forms it has.
        var held: Set<String> = []
        var takesPrompts = true
        for form in forms {
            // The request id names the parent, its conversation and the question, and the send keeps a record
            // of each id. So a form is sent once, and again to another parent or a new conversation. The send is
            // asked for it until the app holds that record, and once by an app that starts again: the ledger answers.
            let named = "\(parentId)\u{0}\(conversation)\u{0}\(sessionId)\u{0}\(form.requestId)"
            let requestId = SHA256.hash(data: Data(named.utf8)).withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
            // For a prompt it holds a record of, the send only looks up how it ended, in the parent's file.
            // An outcome that stays unknown would be read again at every status pass.
            guard sentPullRequestsPrompts[requestId] == nil else {
                if parentHas(requestId) { held.insert(form.requestId) }
                continue
            }
            // The send refuses a parent that waits itself or whose tracker takes no send now, after it has read
            // the parent's file. The app's reading tells that here, at every status pass, with no read. The first
            // pass of an app that starts again goes on all the same: the send tells it what the parent was sent,
            // unless another prompt lies in the parent's file. Like any pass it asks no more once the send has
            // refused a form, so it leaves no form listed after that one with the parent.
            guard takesPrompts, launchScanPending || parent.status != .waiting && !parent.hasPendingInput
                && activity.workflow.map({ $0.supports(.send, at: now) && $0.sendReady }) == true else { continue }
            // A form behind the prompt in the slot is sent at a later pass: it is on its way to the parent.
            guard !FileManager.default.fileExists(atPath: slot) else {
                held.insert(form.requestId)
                continue
            }
            let id = TerminalController.shellSingleQuote(form.requestId)
            // The steer holds no text of the question. The parent reads it with the command, so it reaches
            // the parent's Copilot as a command's output and not as a message of the user's.
            let commands = "Your child session \(sessionId) asks a question and waits for the answer. "
                + "You answer the questions of your child sessions, so read this one with:\n"
                + "copilot-projects questions --session \(sessionId) --request-id=\(id)\n\nTo answer, run:\n"
                + "copilot-projects answer-question --session \(sessionId) --request-id=\(id) --values-file PATH\n"
            let prompt = commands
                + "PATH is a file that holds a JSON object with a value for each required property of \"schema\", "
                + "and for any other property you answer. To decline to answer, pass --decline in place of "
                + "--values-file PATH.\nOnly that request is yours: the session's other questions stay with the user."
            let response = sendPullRequestsSessionPrompt(
                requestId: requestId, projectId: nil, sessionId: parentId, prompt: prompt, mode: .immediate,
                expectedConversationEpoch: conversation, now: now)
            // A parent that takes no prompt now refuses the next form too.
            takesPrompts = response.code != "busy" && response.code != "no-copilot"
            if parentHas(requestId) { held.insert(form.requestId) }
        }
        return held
    }

    /// One line of JSON with its keys in order, as the commands that answer a script print it.
    nonisolated static func sortedJSON(_ value: some Encodable) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}

extension AgentActivitySnapshot {
    /// The forms the snapshot lists that a parent can be told of.
    var parentForms: [TrackedElicitation] { (trackedElicitations ?? []).filter(\.parentMayAnswer) }
    /// Whether every question the snapshot lists is one of the forms `held`. Any other is the user's.
    func asksOnly(_ held: Set<String>) -> Bool {
        trackedUserInputs?.isEmpty != false && (trackedElicitations ?? []).allSatisfy { held.contains($0.requestId) }
    }
}

private extension TrackedElicitation {
    /// Whether a parent can be told of the form and `answer-question` answers it: it names a tool call and no source,
    /// as a question Copilot asks with its question tool does, and the session's own card shows it as a form.
    /// Every other form stays with the user.
    var parentMayAnswer: Bool { elicitationSource == nil && toolCallId?.isEmpty == false && remoteRequest().form != nil }
}
