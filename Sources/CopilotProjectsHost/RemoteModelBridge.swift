import Foundation
import CopilotProjectsCore
import CopilotProjectsProtocol

public struct RemoteTerminalRevision: Equatable, Sendable {
    public let contentGeneration: UInt64
    /// The advertising session's own `RemoteKittyImageCapture.imageAvailabilityGeneration`
    /// at the moment this revision was computed. Bumped not only by that
    /// session's own capture activity but also whenever the process-wide
    /// `RemoteKittyImageCaptureBudget` reclaims one of *this* session's
    /// currently-advertised images to satisfy a different session's request —
    /// so a cached screen here is correctly invalidated by cross-session
    /// global eviction, even though nothing about this session's own terminal
    /// content changed. Without this, a stale cached screen could keep
    /// advertising a placement whose backing image the global budget already
    /// evicted, and a client fetching it would 404.
    public let imageAvailabilityGeneration: UInt64
    public let cols: Int
    public let rows: Int
    public let terminalScroll: Bool
}

@MainActor
final class RemoteModelBridge: SessionHost {
    private struct CachedScreen {
        let revision: RemoteTerminalRevision
        let afterLine: Int?
        let screen: RemoteTerminalScreen?
    }

    private weak var model: AppModel?
    private let logImages: RemoteLogImages
    private var cachedScreens: [String: CachedScreen] = [:]
    var cachedScreenCount: Int { cachedScreens.count }

    init(model: AppModel, logImages: RemoteLogImages = RemoteLogImages()) {
        self.model = model
        self.logImages = logImages
    }

    func workspace() -> RemoteWorkspaceSnapshot? {
        model?.remoteWorkspaceSnapshot()
    }

    func createProject(_ request: RemoteCreateProjectRequest) -> RemoteProjectCreationOutcome {
        model?.createRemoteProject(request) ?? .unavailable
    }

    func hasSession(_ sessionId: String) -> Bool {
        model?.projects.contains {
            $0.sessions.contains { $0.id == sessionId }
        } == true
    }

    /// Create (or idempotently resolve) a remote session. `.unavailable` when the
    /// model is gone so the gateway answers 503 rather than crashing.
    func createSession(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome {
        model?.createRemoteSession(request) ?? .unavailable
    }

    func createConfiguredSession(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome {
        model?.createRemoteConfiguredSession(request) ?? .unavailable
    }

    func launchModels(hostId: String) -> [RemoteAvailableModel] {
        guard let model, SessionInputValidation.isValidLaunchValue(hostId, maxBytes: nil),
              let host = model.resolvedRemoteHost(hostId: hostId) else { return [] }
        return model.remoteLaunchModels(on: host, requestedId: hostId).map { offer in
            RemoteAvailableModel(
                id: offer.id, name: offer.name,
                supportedReasoningEfforts: offer.supportedReasoningEfforts?.filter(SessionInputValidation.isValidLaunchEffort),
                defaultReasoningEffort: offer.defaultReasoningEffort.flatMap {
                    SessionInputValidation.isValidLaunchEffort($0) ? $0 : nil
                },
                longContextAvailable: offer.longContextAvailable, disabled: offer.disabled, category: offer.category
            )
        }
    }

    func createSessionWithModel(_ request: RemoteCreateSessionRequest) -> RemoteSessionCreationOutcome {
        model?.createRemoteConfiguredSession(request, requiresModel: true) ?? .unavailable
    }

    func createAdversarialReviewSession(
        _ request: RemoteCreateSessionRequest
    ) -> RemoteSessionCreationOutcome {
        model?.createRemoteAdversarialReviewSession(request) ?? .unavailable
    }

    func screenRevision(sessionId: String) -> RemoteTerminalRevision? {
        guard let model,
              let view = model.controller(for: sessionId)?.terminalView,
              !view.isRestoringImages,
              let input = view.terminalInputStateSnapshot() else { return nil }
        return RemoteTerminalRevision(
            contentGeneration: view.remoteContentGeneration,
            imageAvailabilityGeneration: view.kittyImageCapture.imageAvailabilityGeneration,
            cols: input.dimensions.cols,
            rows: input.dimensions.rows,
            terminalScroll: input.isAlternateBuffer
                || model.liveAgentSessions.contains(sessionId)
        )
    }

    func screen(
        sessionId: String,
        revision: RemoteTerminalRevision,
        afterLine: Int?
    ) -> RemoteTerminalScreen? {
        guard let model else {
            cachedScreens.removeAll()
            return nil
        }
        let liveSessions = Set(model.projects.flatMap(\.sessions).map(\.id))
        cachedScreens = cachedScreens.filter { liveSessions.contains($0.key) }
        guard screenRevision(sessionId: sessionId) == revision else { return nil }
        if let cached = cachedScreens[sessionId],
           cached.revision == revision,
           cached.afterLine == afterLine {
            return cached.screen
        }
        guard let screen = model.remoteScreen(sessionId: sessionId, afterLine: afterLine),
              screen.cols == revision.cols, screen.rows == revision.rows,
              (screen.scrollMode == .terminal) == revision.terminalScroll,
              screenRevision(sessionId: sessionId) == revision else { return nil }
        cachedScreens[sessionId] = CachedScreen(
            revision: revision,
            afterLine: afterLine,
            screen: screen
        )
        return screen
    }

    func performControl(
        _ message: RemoteClientMessage,
        perform: () -> RemoteControlResult
    ) -> RemoteControlResult {
        model?.performRemoteControl(message, perform: perform) ?? .missing
    }

    func sendInput(sessionId: String, value: String) -> RemoteTerminalInputResult {
        model?.sendRemoteInput(sessionId: sessionId, value: value) ?? .missing
    }

    func sendKey(sessionId: String, key: String) -> RemoteTerminalInputResult {
        model?.sendRemoteKey(sessionId: sessionId, key: key) ?? .missing
    }

    func sendCommand(
        sessionId: String,
        requestId: String,
        value: String
    ) -> RemoteCommandResult {
        model?.sendRemoteCommand(
            sessionId: sessionId,
            requestId: requestId,
            value: value
        ) ?? .missing
    }

    func sendScroll(sessionId: String, delta: Int) {
        model?.sendRemoteScroll(sessionId: sessionId, delta: delta)
    }

    func markRead(sessionId: String) {
        markRead(sessionId: sessionId, unreadMarker: nil)
    }

    func markRead(sessionId: String, unreadMarker: String?) {
        model?.markSessionRead(sessionId: sessionId, unreadMarker: unreadMarker)
    }

    var supportsMarkUnread: Bool { model != nil }

    func markUnread(sessionId: String) {
        model?.markSessionUnread(sessionId: sessionId)
    }

    func setSessionMuted(sessionId: String, muted: Bool) {
        model?.setSessionMuted(sessionId, muted)
    }

    func setProjectMuted(projectId: String, muted: Bool) {
        model?.setProjectMuted(projectId, muted)
    }

    func closeSession(sessionId: String) -> RemoteSessionCloseResult {
        model?.closeRemoteSession(sessionId: sessionId) ?? .failed
    }

    var supportsCloseProject: Bool { model != nil }

    func closeProject(projectId: String, sessionIds: Set<String>) -> RemoteProjectCloseResult {
        model?.closeRemoteProject(projectId: projectId, sessionIds: sessionIds) ?? .failed
    }

    var supportsSessionParking: Bool { model != nil }

    func parkSession(sessionId: String) async -> RemoteSessionParkResult {
        guard let model else { return .refused("Copilot Projects is closing.") }
        return await model.parkSessionForRemoteClient(sessionId).map(RemoteSessionParkResult.refused) ?? .parked
    }

    var supportsSideQuestions: Bool { model != nil }

    func askSideQuestion(
        sessionId: String, question: String, operation: CLIOperationRequest
    ) async -> RemoteSideQuestionResult {
        guard let model else { return .refused(code: "unavailable", reason: "Copilot Projects is closing.") }
        let response = await model.askSideQuestion(question, sessionId: sessionId, operation: operation)
        return response.ok
            ? .answered(response.text ?? "")
            : .refused(code: response.code ?? "", reason: response.error ?? "")
    }

    var supportsReopenClosedSession: Bool { model != nil }

    func reopenClosedSession(id: String?) -> RemoteReopenSessionResult {
        model?.reopenRemoteClosedSession(id: id) ?? .failed
    }

    func moveSession(
        sessionId: String,
        toProjectId targetProjectId: String
    ) -> RemoteSessionMoveResult {
        model?.moveRemoteSession(
            sessionId: sessionId,
            toProjectId: targetProjectId
        ) ?? .missing
    }

    func reorderSession(sessionId: String, beforeSessionId: String?) -> Bool {
        guard let model, let location = model.locateIndex(sessionId) else { return false }
        return model.moveSession(
            projectId: model.projects[location.p].id, draggedId: sessionId, beforeId: beforeSessionId
        )
    }

    /// The transcript revision, folded together with the session's current
    /// image-availability token so that capturing, displaying, evicting, or
    /// restoring an inline image (none of which touch the transcript file) still
    /// changes the revision and prompts clients to re-fetch `/transcript` — where
    /// the per-turn image associations are computed. Without this, conversation
    /// images would only refresh when the CLI happened to rewrite the transcript.
    /// Clients read the part after the last `#img` as an opaque value: when it
    /// differs from the one their transcript reflects, images may have changed
    /// on any turn, so they fetch everything rather than only newer turns.
    /// The token covers the terminal's captures only: an event-log image is not
    /// part of it (see `TranscriptImageAssociation`).
    func transcriptRevision(sessionId: String) -> RemoteTranscriptRevision {
        // The gateway asks this for each connected client's open session.
        model?.noteRemoteClientHasOpen(sessionId)
        let base = TranscriptController.remoteRevision(sessionId: sessionId)
        guard let view = model?.controller(for: sessionId)?.terminalView else {
            return base
        }
        return RemoteTranscriptRevision(
            sessionId: base.sessionId,
            generation: "\(base.generation)#img\(view.kittyImageCapture.imageAvailabilityToken)"
        )
    }

    /// The currently-advertised inline images for `sessionId` paired with their
    /// display time, or `nil` if the session/view is gone. Read on the main
    /// actor (capture state is main-actor isolated); the caller joins this
    /// bounded metadata against the transcript turns off-actor.
    func retainedImageMetadata(sessionId: String) -> [RemoteKittyImageCapture.RetainedImageInfo]? {
        model?.controller(for: sessionId)?.terminalView.kittyImageCapture.retainedImageMetadata()
    }

    func transcript(sessionId: String, limit: Int?) async -> Data? {
        await transcript(sessionId: sessionId, limit: limit, after: nil)
    }

    func transcript(
        sessionId: String,
        limit: Int?,
        after cursor: TranscriptCursor?
    ) async -> Data? {
        let images = retainedImageMetadata(sessionId: sessionId) ?? []
        return await TranscriptResponse.encodedResponse(
            sessionId: sessionId,
            images: images,
            logImages: logImages,
            limit: limit,
            after: cursor
        )
    }

    /// Off the main actor: it reads files and asks the model for nothing.
    nonisolated func savedTranscript(sessionId: String, limit: Int?) async -> Data? {
        guard let snapshot = TranscriptController.loadRemoteSnapshotIfSettled(sessionId: sessionId) else {
            return nil
        }
        return TranscriptResponse.encodedResponse(snapshot: snapshot, images: [], limit: limit)
    }

    func answerUserInput(
        sessionId: String,
        answer: RemoteUserInputAnswer,
        operation: CLIOperationRequest?
    ) -> RemoteUserInputResult {
        model?.answerUserInput(
            sessionId: sessionId,
            answer: answer,
            operation: operation
        ) ?? .invalid
    }

    func answerElicitation(
        sessionId: String,
        answer: RemoteElicitationAnswer,
        operation: CLIOperationRequest?
    ) -> RemoteUserInputResult {
        model?.answerElicitation(
            sessionId: sessionId,
            answer: answer,
            operation: operation
        ) ?? .invalid
    }

    func setModel(
        sessionId: String,
        selection: RemoteModelSelection,
        operation: CLIOperationRequest?
    ) -> RemoteUserInputResult {
        model?.setModel(
            sessionId: sessionId,
            selection: selection,
            operation: operation
        ) ?? .invalid
    }

    func performSessionAction(
        sessionId: String,
        action: RemoteSessionAction,
        operation: CLIOperationRequest
    ) -> RemoteUserInputResult {
        model?.performSessionAction(
            sessionId: sessionId, action: action, operation: operation
        ) ?? .invalid
    }

    var supportsSessionSearch: Bool { true }

    var supportsPullRequests: Bool { model != nil }

    func pullRequestsOverview(refresh: Bool) async -> RemotePullRequestsOverviewOutcome {
        guard let model else { return .unavailable("Copilot Projects is closing.") }
        return await model.pullRequestsOverview(refresh: refresh)
    }

    func performPullRequestSession(_ request: RemotePullRequestSessionRequest) async -> RemotePullRequestSessionOutcome {
        guard let model else { return .unavailable("Copilot Projects is closing.") }
        return await model.performPullRequestSession(request)
    }

    var supportsQuickReplies: Bool { model != nil }

    func quickReplies() -> RemoteQuickRepliesState? {
        model?.remoteQuickRepliesState()
    }

    func updateQuickReplies(_ request: RemoteQuickRepliesUpdateRequest) -> RemoteQuickRepliesUpdateOutcome {
        guard let model else { return .unavailable("Copilot Projects is closing.") }
        return model.updateRemoteQuickReplies(request)
    }

    var sessionSearchCapabilities: [String] {
        model?.remoteSessionSearch.capabilities ?? [
            RemoteSessionSearchContract.capability,
            RemoteSessionSearchContract.recentCapability,
        ]
    }

    func searchSessions(_ request: RemoteSessionSearchRequest) async -> RemoteSessionSearchOutcome {
        guard let model else { return .failed("Copilot Projects is closing.") }
        return await model.searchRemoteSessions(request)
    }

    func resumeSearchSession(_ request: RemoteResumeSearchSessionRequest) -> RemoteResumeSearchSessionOutcome {
        guard let model else { return .unavailable("Copilot Projects is closing.") }
        return model.resumeRemoteSearchSession(request)
    }

    /// The exact bytes for `(imageId, version)`: a capture retained from `sessionId`'s
    /// terminal, or an image its event log holds. `.notYet` while the terminal's captures
    /// are still restoring from disk, while the model makes no terminal for a session it has, or
    /// when the transcript kept changing under the read: the image may be there, so the answer
    /// is not `.absent`.
    func terminalImageData(
        sessionId: String,
        imageId: UInt32,
        version: UInt64
    ) async -> TerminalImageData {
        // A capture's id fits 24 bits. The id of an event-log image is above them.
        guard imageId > 0xFF_FFFF else {
            guard let view = model?.controller(for: sessionId)?.terminalView else {
                // The model makes no terminal for a session it has while the session is parked
                // and is not being resumed, or while the app is closing. A capture still on disk
                // can come back with the session's next terminal.
                return hasSession(sessionId) ? .notYet : .absent
            }
            if let data = view.kittyImageCapture.imageData(imageId: imageId, version: version) {
                return .found(data)
            }
            return view.isRestoringImages ? .notYet : .absent
        }
        guard let loaded = await logImages.load(sessionId: sessionId) else { return .notYet }
        return loaded.images.data(imageId: imageId, version: version).map(TerminalImageData.found) ?? .absent
    }
}
