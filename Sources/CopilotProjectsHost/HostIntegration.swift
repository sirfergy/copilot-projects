import Foundation
import CopilotProjectsCore
import CopilotProjectsProtocol

public enum SessionInputValidation {
    /// Session prompts and review-prompt templates share this UTF-8 budget.
    public static let maximumPromptBytes = 8_192

    static func isValidLaunchValue(_ value: String, maxBytes: Int? = 200) -> Bool {
        if let maxBytes, value.utf8.count > maxBytes { return false }
        return !value.allSatisfy(\.isWhitespace) && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func isValidLaunchEffort(_ value: String) -> Bool {
        isValidLaunchValue(value, maxBytes: 64)
    }

    public static func isValidPrompt(_ value: String) -> Bool {
        let normalized = value
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              normalized.utf8.count <= maximumPromptBytes else {
            return false
        }
        for scalar in normalized.unicodeScalars {
            if scalar.value == 0x7f
                || (scalar.value < 0x20 && scalar != "\n" && scalar != "\t")
                || (0x80 ... 0x9f).contains(scalar.value) {
                return false
            }
        }
        return true
    }

    public static func isValidCommand(_ value: String) -> Bool {
        ProjectsTerminalView.remoteCommandTextBytes(value) != nil
    }
}

/// Optional in-process services. The standalone application installs none.
@MainActor
public protocol HostIntegration: AnyObject {
    var clearLocalNotification: ((UUID) -> Void)? { get set }
    func start()
    func stop()
    func command(_ action: String) -> ControlResponse
    func postNotification(_ event: NotificationEvent)
    func dismissNotification(_ id: UUID)
    func shutdown()
    func shutdownAndWait() async
}

/// What a host has for the image a client asks for by id and content version.
public enum TerminalImageData: Equatable, Sendable {
    case found(Data)
    /// Not known yet: the image may be there, so this is not `absent`.
    case notYet
    case absent
}

/// Snapshot and mutation boundary; implementations retain ownership of live
/// terminals, session identity, and replay-safe operation acceptance.
@MainActor
public protocol SessionHost: AnyObject, Sendable {
    func workspace() -> RemoteWorkspaceSnapshot?
    func createProject(_ request: RemoteCreateProjectRequest) -> RemoteProjectCreationOutcome
    func hasSession(_ sessionId: String) -> Bool
    func createSession(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome
    func createConfiguredSession(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome
    func launchModels(hostId: String) -> [RemoteAvailableModel]
    func createSessionWithModel(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome
    func createAdversarialReviewSession(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome
    func screenRevision(sessionId: String) -> RemoteTerminalRevision?
    func screen(sessionId: String, revision: RemoteTerminalRevision, afterLine: Int?) -> RemoteTerminalScreen?
    func transcriptRevision(sessionId: String) -> RemoteTranscriptRevision
    /// The encoded `/transcript` response, or `nil` when it can't be served
    /// right now. A gateway must answer `nil` with an error status, never an
    /// empty success: clients replace their transcript with an empty one.
    func transcript(sessionId: String, limit: Int?) async -> Data?
    /// The transcript response for a client that sent a `TranscriptCursor`.
    func transcript(sessionId: String, limit: Int?, after cursor: TranscriptCursor?) async -> Data?
    /// The `/transcript` response for a reader that shows no terminal: the session's
    /// conversation as its files hold it, with no images. Unlike `transcript`, it never
    /// asks for the session's terminal, which the host makes on demand and which starts a
    /// shell, and can start Copilot again where one is recorded, when the session has none
    /// running. `nil` as for `transcript`.
    func savedTranscript(sessionId: String, limit: Int?) async -> Data?
    func terminalImageData(sessionId: String, imageId: UInt32, version: UInt64) async -> TerminalImageData
    func performControl(_ message: RemoteClientMessage, perform: () -> RemoteControlResult) -> RemoteControlResult
    func sendInput(sessionId: String, value: String) -> RemoteTerminalInputResult
    func sendKey(sessionId: String, key: String) -> RemoteTerminalInputResult
    func sendCommand(sessionId: String, requestId: String, value: String) -> RemoteCommandResult
    func sendScroll(sessionId: String, delta: Int)
    func markRead(sessionId: String)
    /// A read receipt for the session as the client showed it: `unreadMarker` is the
    /// `RemoteSessionSnapshot.unreadMarker` the client had, or `nil` from a client
    /// that sends none. A host ignores a receipt whose marker is no longer current.
    func markRead(sessionId: String, unreadMarker: String?)
    /// Whether `markUnread` is implemented. A gateway routes
    /// `RemoteMarkUnreadContract.controlType` and advertises its capability only when true.
    var supportsMarkUnread: Bool { get }
    func markUnread(sessionId: String)
    /// Each sets what the Mac's Mute Notifications sets; an unknown id changes nothing.
    func setSessionMuted(sessionId: String, muted: Bool)
    func setProjectMuted(projectId: String, muted: Bool)
    func closeSession(sessionId: String) -> RemoteSessionCloseResult
    /// Whether `closeProject` is implemented. A gateway routes
    /// `RemoteCloseProjectContract.controlType` and advertises its capability only when true.
    var supportsCloseProject: Bool { get }
    /// Ends a project as the Mac's End Project does, without asking on the Mac, and only
    /// when it has no session but `sessionIds`, the ones the client showed.
    func closeProject(projectId: String, sessionIds: Set<String>) -> RemoteProjectCloseResult
    /// Whether `parkSession` is implemented. A gateway routes
    /// `RemoteSessionParkContract.controlType` and advertises its capability only when true.
    var supportsSessionParking: Bool { get }
    /// Parks one session as the Mac's own Park Session does, with the same
    /// rules, after waiting out the 5 seconds for which the client asking still
    /// counts as having it open. Returns `.refused` when the session was left
    /// running, or `.parked` once Copilot has exited or 20 seconds after it was
    /// told to stop.
    func parkSession(sessionId: String) async -> RemoteSessionParkResult
    /// Whether `askSideQuestion` is implemented. A gateway routes
    /// `RemoteSideQuestionContract.controlType` and advertises its capability only when true.
    var supportsSideQuestions: Bool { get }
    /// Has the session's Copilot answer `question` as `ask-session` does, with the same rules:
    /// from the conversation, which is left as it was, and never as a prompt. `operation` is
    /// the client's own id for this question, which it makes anew for each one, and the
    /// conversation epoch of the session as the client showed it. While the session's tracker
    /// holds what became of an operation, asking it again with the same question does not put
    /// it to Copilot again: it waits for that answer, or reads the one already given. So a
    /// client whose request ended before the answer came asks again to read it. The answer is
    /// read only while the session is not parked, its tracker is ready, it is in the same
    /// conversation, and no later side question to it has been answered: otherwise asking
    /// again is refused. Of these refusals the one for a tracker that is not ready (`busy`)
    /// passes, and the same operation asked again then reads its answer; after the others
    /// the question needs a new operation. An operation asked again with another question is
    /// refused. Returns once Copilot has answered, which can take more than two minutes.
    func askSideQuestion(
        sessionId: String, question: String, operation: CLIOperationRequest
    ) async -> RemoteSideQuestionResult
    var supportsReopenClosedSession: Bool { get }
    func reopenClosedSession(id: String?) -> RemoteReopenSessionResult
    func moveSession(sessionId: String, toProjectId: String) -> RemoteSessionMoveResult
    /// Puts a session before another with the same parent or, without one named, last among the
    /// sessions with its parent, as a drag in the Mac's list does. False, with nothing moved, when
    /// the session is gone or the other isn't a sibling of it.
    func reorderSession(sessionId: String, beforeSessionId: String?) -> Bool
    /// Refused without an `operation`.
    func answerUserInput(sessionId: String, answer: RemoteUserInputAnswer, operation: CLIOperationRequest?) -> RemoteUserInputResult
    /// Refused without an `operation`, except for a durable ask-user elicitation, which is
    /// answered in the terminal and must be sent without one.
    func answerElicitation(sessionId: String, answer: RemoteElicitationAnswer, operation: CLIOperationRequest?) -> RemoteUserInputResult
    /// Refused without an `operation`.
    func setModel(sessionId: String, selection: RemoteModelSelection, operation: CLIOperationRequest?) -> RemoteUserInputResult
    func performSessionAction(sessionId: String, action: RemoteSessionAction, operation: CLIOperationRequest) -> RemoteUserInputResult
    var supportsSessionSearch: Bool { get }
    /// The `RemoteSessionSearchContract` capabilities `searchSessions` implements,
    /// such as `recentCapability`. A gateway advertises only those it also serves.
    var sessionSearchCapabilities: [String] { get }
    /// Cancelling the calling task stops the search, including a running Luna process.
    func searchSessions(_ request: RemoteSessionSearchRequest) async -> RemoteSessionSearchOutcome
    func resumeSearchSession(_ request: RemoteResumeSearchSessionRequest) -> RemoteResumeSearchSessionOutcome
    var supportsPullRequests: Bool { get }
    func pullRequestsOverview(refresh: Bool) async -> RemotePullRequestsOverviewOutcome
    func performPullRequestSession(_ request: RemotePullRequestSessionRequest) async -> RemotePullRequestSessionOutcome
    var supportsQuickReplies: Bool { get }
    func quickReplies() -> RemoteQuickRepliesState?
    func updateQuickReplies(_ request: RemoteQuickRepliesUpdateRequest) -> RemoteQuickRepliesUpdateOutcome
}

public extension SessionHost {
    var supportsQuickReplies: Bool { false }

    func quickReplies() -> RemoteQuickRepliesState? { nil }

    func updateQuickReplies(_ request: RemoteQuickRepliesUpdateRequest) -> RemoteQuickRepliesUpdateOutcome {
        .unsupported
    }

    func updateQuickReplies(from data: Data) -> RemoteQuickRepliesUpdateOutcome {
        guard supportsQuickReplies else { return .unsupported }
        guard data.count <= RemoteQuickRepliesContract.maximumPayloadBytes else {
            return .payloadTooLarge
        }
        guard let request = try? JSONDecoder().decode(
            RemoteQuickRepliesUpdateRequest.self,
            from: data
        ) else {
            return .invalid("Invalid quick replies request.")
        }
        return updateQuickReplies(request)
    }

    func reorderSession(sessionId: String, beforeSessionId: String?) -> Bool { false }

    var supportsPullRequests: Bool { false }

    var supportsMarkUnread: Bool { false }

    func markUnread(sessionId: String) {}

    func setSessionMuted(sessionId: String, muted: Bool) {}

    func setProjectMuted(projectId: String, muted: Bool) {}

    var supportsCloseProject: Bool { false }

    func closeProject(projectId: String, sessionIds: Set<String>) -> RemoteProjectCloseResult { .failed }

    var supportsSessionParking: Bool { false }

    func parkSession(sessionId: String) async -> RemoteSessionParkResult {
        .refused("Parking is not available on this Mac.")
    }

    var supportsSideQuestions: Bool { false }

    func askSideQuestion(
        sessionId: String, question: String, operation: CLIOperationRequest
    ) async -> RemoteSideQuestionResult {
        .refused(code: "unsupported", reason: "Side questions are not available on this Mac.")
    }

    /// Conformers without markers apply every receipt, as before markers existed.
    func markRead(sessionId: String, unreadMarker: String?) {
        markRead(sessionId: sessionId)
    }

    var supportsReopenClosedSession: Bool { false }

    func reopenClosedSession(id: String?) -> RemoteReopenSessionResult { .unsupported }

    /// A conformer that has not said how to read a transcript without its terminal
    /// cannot serve one: falling back to `transcript` would start what this must not.
    func savedTranscript(sessionId: String, limit: Int?) async -> Data? { nil }

    /// Hosts without incremental support send their usual response. Clients
    /// merge by turn id, so ignoring the cursor costs only bandwidth.
    func transcript(sessionId: String, limit: Int?, after cursor: TranscriptCursor?) async -> Data? {
        await transcript(sessionId: sessionId, limit: limit)
    }

    func pullRequestsOverview(refresh: Bool) async -> RemotePullRequestsOverviewOutcome { .unsupported }

    func performPullRequestSession(_ request: RemotePullRequestSessionRequest) async -> RemotePullRequestSessionOutcome {
        .unsupported
    }

    func createProject(_ request: RemoteCreateProjectRequest) -> RemoteProjectCreationOutcome {
        .unsupported
    }

    var supportsSessionSearch: Bool { false }

    var sessionSearchCapabilities: [String] { [] }

    func searchSessions(_ request: RemoteSessionSearchRequest) async -> RemoteSessionSearchOutcome {
        .unsupported
    }

    func resumeSearchSession(_ request: RemoteResumeSearchSessionRequest) -> RemoteResumeSearchSessionOutcome {
        .unsupported
    }

    /// Older conformers must fail closed, not silently use legacy launch semantics.
    func createConfiguredSession(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome {
        .unavailable
    }

    func launchModels(hostId: String) -> [RemoteAvailableModel] { [] }

    func createSessionWithModel(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome {
        .unavailable
    }
}
