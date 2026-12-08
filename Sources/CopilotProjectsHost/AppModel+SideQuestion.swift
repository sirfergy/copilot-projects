import SwiftUI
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

    /// How a failure ends for a session on another host, whose answer may still arrive.
    private static let lookInAnswerFile = " Look in the session's answer file, which /ask on its own in the "
        + "composer shows, before asking again."

    /// `ask-session`: has a session's Copilot answer a side question, which reads the conversation and
    /// leaves it as it was, and answers with what Copilot said. `takeUp` is how long the tracker has to say
    /// that it took the question up, and `wait` how long it then has for its last word: 5 seconds more than
    /// it gives Copilot. `ControlClient.askSessionTimeout` covers both.
    ///
    /// `asked` is a remote client's own operation for the question: its id, and the conversation of the
    /// session as the client showed it. While the tracker keeps what became of an operation it took up,
    /// the same operation asked again with the same question is not handed over again: it waits with the
    /// first while that is being answered, and reads its outcome afterwards. The session's state is
    /// looked at before the operation, and the answer file holds the session's last answer only, which
    /// is why `SessionHost.askSideQuestion` says when asking again reads the answer. Without `asked` the
    /// question is a new operation in the conversation the session is in.
    func askSessionCommand(
        _ request: ControlRequest, operation asked: CLIOperationRequest? = nil,
        pollInterval: Duration = .milliseconds(500),
        wait: Duration = .seconds(125), takeUp: Duration = .seconds(15)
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
        let operation = asked ?? CLIOperationRequest(operationId: UUID().uuidString, conversationEpoch: epoch)
        // One handoff per session: a second question is refused while the first's is there.
        let handed = adapter.submitHostRequest(
            sessionId: sessionId, kind: kind, operation: operation, prompt: question)
        // A client's question names the conversation its row showed, which the session may have left.
        if asked != nil, handed == .epochMismatch {
            return .failure(
                "the session is no longer in the conversation the question names", code: "conversation-changed")
        }
        guard handed == .accepted else {
            return .failure(
                handed == .conflict ? Self.anotherSideQuestion : "the session's tracker is not ready; try again",
                code: "busy")
        }
        // The tracker says that it has taken a question up before it asks Copilot. One that it has not taken
        // up in `takeUp` is taken back: left there it would be asked whenever a tracker found it, with nobody
        // waiting for the answer, and until then the next question would be refused.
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
                        + "this one, the session's host may still answer it." + Self.lookInAnswerFile
                    : "The session's tracker did not take the question, so it was taken back. Ask again.",
                code: "rejected")
        }
        if receipt?.state.isTerminal != true {
            // The tracker counts Copilot's time from when it took the question up, and so is this wait.
            receipt = await terminalReceipt(
                sessionId: sessionId, operation: operation, kind: kind.rawValue, pollInterval: pollInterval,
                adapter: adapter, wait: wait
            )
        }
        guard receipt?.state == .applied else {
            // Without the tracker's last word its handoff may still be there.
            if receipt == nil { adapter.takeBack(sessionId: sessionId, kind: kind, operation: operation) }
            // The last word of a session on another host may only be late, and its host may still answer.
            if receipt == nil, elsewhere {
                return .failure("Couldn't confirm an answer: the session's tracker took the question, and then its "
                    + "word stopped reaching this Mac from the session's host, or its conversation changed. Copilot "
                    + "may still answer there." + Self.lookInAnswerFile, code: "indeterminate")
            }
            return .failure(
                Self.unansweredSideQuestions[receipt?.errorCode ?? ""]
                    ?? "Couldn't confirm an answer: the session's tracker stopped answering, or its conversation changed.",
                code: (receipt?.state ?? .indeterminate).rawValue
            )
        }
        // The file holds the session's last answer, which is this request's only when it names it. On this
        // Mac the tracker files the answer before the receipt, so a file that does not name the request was
        // replaced. The files of a session on another host come one after another, and the answer can come
        // after the receipt that speaks of it: it is looked for again.
        struct Filed: Decodable { let operationId, answer: String }
        let file = agentActivityDirectory.appendingPathComponent("\(sessionId).side-answer.json")
        for look in 0...(elsewhere ? 5 : 0) {
            if look > 0 { try? await ContinuousClock().sleep(until: .now.advanced(by: pollInterval)) }
            if let filed = try? JSONDecoder().decode(Filed.self, from: Data(contentsOf: file)),
               filed.operationId == operation.operationId { return .success(filed.answer) }
        }
        return .failure(
            elsewhere
                ? "Couldn't confirm the answer: Copilot answered, but its answer has not reached this Mac from "
                    + "the session's host, or a newer side question's answer replaced it. It may still arrive."
                    + Self.lookInAnswerFile
                : "A newer side question's answer replaced this one before it was read. Ask again.",
            code: "rejected")
    }

    /// Asks a session's Copilot a side question as `ask-session` does. A remote client gives its own
    /// `operation` for the question.
    func askSideQuestion(
        _ question: String, sessionId: String, operation: CLIOperationRequest? = nil,
        pollInterval: Duration = .milliseconds(500)
    ) async -> ControlResponse {
        var request = ControlRequest(command: "ask-session")
        request.sessionId = sessionId
        request.prompt = question
        return await askSessionCommand(request, operation: operation, pollInterval: pollInterval)
    }

    /// Session > Ask Several Sessions…: asks each session checked in the dialog the one side question, all
    /// at once, and shows them in the main window's column, in the dialog's order, with their answers as
    /// they come. While one of them is still being answered it asks nothing, says so, and shows the column.
    /// The column is shown in a main window that is opened if it was closed.
    func askSeveralSessionsInteractive(pollInterval: Duration = .milliseconds(500)) {
        guard !severalAnswers.isAsking else {
            showsSeveralAnswers = true
            requestMainWindow?()
            return presentAlert(
                title: "The last question is still being answered",
                message: "Ask the next when every session in the list has its answer, or the reason it has none.")
        }
        guard let (sessions, typed) = severalSessionsEditor(asks: true).run(present: runAlert) else { return }
        // Plain line ends, as the dialog measured it: the command counts the bytes it is handed. Trimmed, so the
        // heading starts with the question.
        let question = typed.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        severalAnswers.rows = sessions.map { session in
            let project = locateIndex(session.id).map { projects[$0.p].name }
            return .init(
                id: session.id, title: [session.title, project].compactMap { $0 }.joined(separator: " — "),
                panel: .asking(question: question, since: Date()))
        }
        showsSeveralAnswers = true
        requestMainWindow?()
        for session in sessions {
            Task {
                let response = await askSideQuestion(question, sessionId: session.id, pollInterval: pollInterval)
                severalAnswers.fill(session.id, with: .init(question: question, response: response))
            }
        }
    }

    /// The column's Close. A text that can only be selected, as an answer in the column is, gives up the
    /// keyboard, which then goes where it goes for the selected session: to the message field of its open
    /// details, or else to its terminal, when that is shown. The terminal and a text being typed in keep a
    /// keyboard they have.
    func closeSeveralAnswers() {
        showsSeveralAnswers = false
        if let window = activeController?.terminalView.window,
           let text = window.firstResponder as? NSTextView, !text.isEditable {
            window.makeFirstResponder(nil)
            if let sessionId = globalSelectedSessionId, isTranscriptDrawerOpen(sessionId: sessionId) {
                sessionPromptComposer(sessionId: sessionId).shouldFocusOnAppear = true
            }
        }
        focusActiveTerminal()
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

/// The list of Ask Several Sessions…: a row for each session of the question last asked, in the dialog's
/// order, titled with the session and its project, with what the composer's panel would show of it.
@MainActor
final class SeveralAnswers: ObservableObject {
    struct Row: Identifiable {
        let id: String
        let title: String
        var panel: DesktopSessionPromptComposer.SidePanel
    }

    @Published fileprivate(set) var rows: [Row] = []
    /// Says to VoiceOver, after what it is saying, that a row has its answer or why it has none. A test replaces it.
    var announce: (String) -> Void = {
        let queued = AttributeContainer().accessibilitySpeechAnnouncementPriority(.low)
        AccessibilityNotification.Announcement(AttributedString($0, attributes: queued)).post()
    }

    var isAsking: Bool { rows.contains { if case .asking = $0.panel { true } else { false } } }

    fileprivate func fill(_ sessionId: String, with panel: DesktopSessionPromptComposer.SidePanel) {
        guard let row = rows.firstIndex(where: { $0.id == sessionId }) else { return }
        rows[row].panel = panel
        if let said = panel.announcement { announce("\(rows[row].title): \(said)") }
    }
}
