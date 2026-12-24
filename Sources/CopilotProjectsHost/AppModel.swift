import SwiftUI
import Combine
import AppKit
import CopilotProjectsCore
import CopilotProjectsProtocol
import CopilotProjectsPullRequests
import Darwin

private struct WorkspacePersistenceError: LocalizedError {
    let errorDescription: String?
}

struct RecentlyClosedSession: Equatable, Sendable {
    var originalSessionId: String
    var projectId: String
    var sessionIndex: Int
    var title: String
    var cwd: String
    var hostId: String?
    var pullRequestKeys: [String]?
    var pullRequestsAreSet = false
    var answersChildQuestions: Bool
    var parentSessionId: String?
    var copilotSessionId: String?
    var startingPrompt: String? = nil
    var muted = false
}

/// Single source of truth. Holds value-type projects/sessions (observed) and live
/// terminal controllers (NOT observed, kept out of the SwiftUI graph).
typealias GracefulSessionDestroyer = (
    _ sessionIds: [String],
    _ kittyImageDiskStore: RemoteKittyImageDiskStore
) -> Task<Void, Never>
typealias ForcedSessionDestroyer = (_ sessionIds: [String]) -> Void

@MainActor
final class AppModel: ObservableObject {
    typealias RecentlyClosedSession = CopilotProjectsHost.RecentlyClosedSession
    static let maxRecentlyClosedSessions = 20

    var projectStorage: [Project] = []
    private var projectPublicationBatchDepth = 0
    private var projectPublicationPending = false
    var workingModelsSyncNeeded = false
    var projects: [Project] {
        get { projectStorage }
        set {
            guard projectStorage != newValue else { return }
            if projectPublicationBatchDepth == 0 {
                objectWillChange.send()
            } else if !projectPublicationPending {
                objectWillChange.send()
                projectPublicationPending = true
            }
            projectStorage = newValue
            if projectPublicationBatchDepth == 0 {
                syncSessionWorkingModels()
                syncMenuState()
            } else {
                workingModelsSyncNeeded = true
            }
        }
    }

    func withCoalescedProjectPublications<T>(_ body: () throws -> T) rethrows -> T {
        projectPublicationBatchDepth += 1
        defer {
            projectPublicationBatchDepth -= 1
            if projectPublicationBatchDepth == 0 {
                projectPublicationPending = false
                if workingModelsSyncNeeded {
                    syncSessionWorkingModels()
                    syncMenuState()
                }
            }
        }
        return try body()
    }
    @Published var selectedProjectId: String?
    @Published var numberHint: NumberHint = .none
    @Published var expandedParentSessionIds: Set<String> = []
    @Published private(set) var transcriptOpenSessions: Set<String> = []
    private var defaultViewAppliedSessions: Set<String> = []
    @Published private(set) var recentlyClosedSessions: [RecentlyClosedSession] = [] { didSet { syncMenuState() } }
    @Published private(set) var hostHealth: [RemoteHostHealth] = []
    /// When the pass that measured `hostHealth` began: the model's creation until one has. `hostHealth` is assigned
    /// only when it changes, so this is the only record of how old a measurement is, which `list-hosts --json` prints.
    private(set) var hostHealthMeasuredAt = Date()
    let menuState = WorkspaceMenuState()
    /// The answers to the question last asked with Ask Several Sessions…, and whether the main window
    /// shows their column.
    let severalAnswers = SeveralAnswers()
    @Published var showsSeveralAnswers = false
    var requestMainWindow: (() -> Void)?

    var controllers: [String: TerminalController] = [:]
    var parkingRuntime = ParkingRuntime()
    /// Sessions a scripted close is asking whether their Copilot is idle. Input sent
    /// to them through the app is refused meanwhile, as it is during a park.
    var sessionsAskedBeforeClose: Set<String> = []
    /// When the gateway last asked about each session a remote client has open.
    var remoteOpenSessions: [String: (first: Date, last: Date)] = [:]
    /// No round of timed parking starts before this. It is far in the future while one runs.
    var nextTimedParkRound = Date().addingTimeInterval(SessionParking.timedRoundInterval)
    /// What GitHub last said of the sessions' pull requests, by the key as a session holds it. One it has not
    /// answered for is absent. Not saved: all are absent until the first read after a launch.
    @Published var pullRequestStates: [String: LinkedPullRequestState] = [:]
    /// What GitHub last said of the checks of each watched pull request's head that it counted no check run of
    /// as queued or running, by the key. Each read replaces all of it. Not saved.
    var pullRequestChecks: [String: PullRequestChecks] = [:]
    /// Reads them. Nil until tracking starts, so a model that scans only when a test tells it to asks GitHub
    /// nothing.
    var pullRequestStateReader: LinkedPullRequestStates?
    /// The app does not look for pull requests to ask GitHub about before this. It is far in the future while
    /// a read runs.
    var nextPullRequestStateRead = Date.distantPast
    /// When the last read of them began that left none unreached. Nil before the first. Not saved.
    var pullRequestStatesReadAt: Date?
    /// The pull requests a session began to watch since the read that runs began. That read does not store
    /// its answer for them: it can be older than what the session was told.
    var pullRequestKeysWatchedSinceRead: Set<String> = []
    /// How many times each session ended its watch with `--off`. A `watch-pull-requests` that asked GitHub
    /// meanwhile stores nothing: it would bring back what the session ended. Not saved.
    var pullRequestWatchesEnded: [String: Int] = [:]
    var sessionPromptComposers: [String: DesktopSessionPromptComposer] = [:]
    /// Opens Find Session. Set by the workspace's input controller, which presents it.
    var presentSessionFinder: @MainActor () -> Void = {}
    var sessionWorkingModels: [String: TranscriptWorkingModel] = [:]
    var localQuestionOperations: [String: (operation: CLIOperationRequest, fingerprint: String?)] = [:]
    private var selectedTranscriptController: TranscriptController? {
        didSet {
            selectedTranscriptCancellable = selectedTranscriptController?.$snapshot
                .map { $0 != nil }
                .removeDuplicates()
                .dropFirst()
                .sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    private var selectedTranscriptCancellable: AnyCancellable?
    private let stateRepository: StateRepository
    /// User settings this model reads. Tests inject a suite so a saved review
    /// prompt cannot leak into another test through `UserDefaults.standard`.
    let defaults: UserDefaults
    var cachedQuickRepliesDigest: (raw: String?, digest: String?)?
    /// The durable Kitty-image disk store every session's terminal is wired
    /// to. Defaults to the real process-wide singleton; tests inject an
    /// isolated instance (a fresh temp-directory-backed store) so a test
    /// session's images can never touch — or be perturbed by — the real
    /// user's persisted state.
    private let kittyImageDiskStore: RemoteKittyImageDiskStore
    private lazy var controlRouter = ControlCommandRouter(actions: .init(
        listProjects: { [unowned self] in self.renderProjects() },
        listStatus: { [unowned self] in self.renderStatus() },
        sessionEnded: { [unowned self] request in
            guard let target = self.resolve(request) else { return .failure("no target session") }
            self.sessionEnded(
                sessionId: target.sessionId, copilotSessionId: request.copilotSessionId)
            return .success()
        },
        notify: { [unowned self] title, body, request in
            if let target = self.resolve(request) {
                self.postNotification(
                    projectId: target.projectId, sessionId: target.sessionId,
                    title: title, body: body)
            } else if !self.notificationsMuted(projectId: request.projectId, sessionId: request.sessionId) {
                self.notifications?.post(NotificationEvent(
                    kind: nil,
                    title: title, subtitle: nil, body: body,
                    projectId: request.projectId, sessionId: request.sessionId
                ))
            }
            return .success()
        },
        newProject: { [unowned self] request in
            let cwd = request.cwd ?? Paths.defaultStartupDir
            let name = request.name
                ?? request.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? "Project \(self.projects.count + 1)"
            if let rawHost = request.hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawHost.isEmpty,
               self.resolvedRemoteHost(hostId: rawHost) == nil {
                return .failure("unknown host: \(rawHost)", code: "bad-request")
            }
            let resolvedDefaultHost = request.hostId.flatMap { self.resolvedRemoteHost(hostId: $0) }
            let defaultHostId = (resolvedDefaultHost?.isLocal == false) ? resolvedDefaultHost?.id : nil
            let project = self.makeProject(
                name: name,
                cwd: request.cwd ?? resolvedDefaultHost?.defaultCwd ?? cwd,
                defaultHostId: defaultHostId,
                withSession: true
            )
            self.projects.append(project)
            self.selectProject(project.id)
            return .success(project.id)
        },
        newSession: { [unowned self] request in
            guard let pid = self.resolveProject(request) else { return .failure("no project") }
            if let rawHost = request.hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawHost.isEmpty,
               self.resolvedRemoteHost(hostId: rawHost) == nil {
                return .failure("unknown host: \(rawHost)", code: "bad-request")
            }
            guard let sid = self.addSession(
                toProjectId: pid,
                cwd: request.cwd,
                hostId: request.hostId
            ) else {
                return .failure("unknown project: \(pid)")
            }
            return .success(sid)
        },
        newCopilotSession: { [unowned self] request in
            guard let projectId = request.projectId,
                  let rawRequestId = request.requestId,
                  let requestId = UUID(uuidString: rawRequestId),
                  let prompt = request.prompt else {
                return .failure("new-copilot-session requires a project, request id, and prompt",
                                code: "bad-request")
            }
            let outcome = self.createLocalCopilotSession(
                requestId: requestId,
                projectId: projectId,
                title: request.title ?? "Copilot",
                prompt: prompt,
                hostId: request.hostId,
                parentSessionId: request.parentSessionId,
                model: request.model.map {
                    RemoteModelSelection(
                        modelId: $0, reasoningEffort: request.reasoningEffort, contextTier: request.contextTier)
                },
                promptTemplate: request.promptTemplate,
                autopilot: request.autopilot == true,
                workingDirectory: request.cwd
            )
            // A template that cannot be used is refused as any bad request is; the store says why.
            if outcome == .badRequest, SessionInputValidation.isValidPrompt(prompt), let name = request.promptTemplate,
               case .failure(let refusal) = PromptTemplates.prompt(
                   named: name, goal: prompt, in: PromptTemplates.load(from: self.defaults)) {
                return .failure(refusal.message, code: "bad-request")
            }
            return Self.controlResponse(for: outcome)
        },
        closeSession: { [unowned self] request in
            Self.controlResponse(for: self.closeAutomationSession(
                sessionId: request.sessionId ?? "",
                projectId: request.projectId
            ))
        },
        renameProject: { [unowned self] name, request in
            guard let pid = self.resolveProject(request) else { return .failure("no project") }
            self.renameProject(pid, name: name)
            return .success()
        },
        focus: { [unowned self] request in
            self.focus(projectId: request.projectId, sessionId: request.sessionId)
            return .success()
        },
        listSessions: { [unowned self] in
            Self.listSessionsResponse(self.workspaceSnapshot())
        },
        revealSession: { [unowned self] request in
            self.revealSession(projectId: request.projectId, sessionId: request.sessionId ?? "")
        },
        startCopilotSession: { [unowned self] request in
            guard let projectId = request.projectId,
                  let rawRequestId = request.requestId,
                  let requestId = UUID(uuidString: rawRequestId),
                  let prompt = request.prompt else {
                return .failure("start-copilot-session requires a project, request id, and prompt",
                                code: "bad-request")
            }
            return self.startPullRequestsSession(requestId: requestId, projectId: projectId, prompt: prompt)
        },
        resumeCopilotSession: { [unowned self] request in
            guard let projectId = request.projectId,
                  let rawRequestId = request.requestId,
                  let requestId = UUID(uuidString: rawRequestId),
                  let copilotSessionId = request.copilotSessionId,
                  CopilotSessionStore.isValidSessionId(copilotSessionId) else {
                return .failure("resume-copilot-session requires a project, request id, and Copilot session id",
                                code: "bad-request")
            }
            return self.resumePullRequestsSession(
                requestId: requestId, projectId: projectId, copilotSessionId: copilotSessionId,
                selectOnMac: request.keepSelection != true
                    || self.project(projectId)?.sessions.isEmpty != false
            )
        },
        reviewPullRequest: { [unowned self] request in
            guard let projectId = request.projectId, !projectId.isEmpty,
                  let rawRequestId = request.requestId,
                  let requestId = UUID(uuidString: rawRequestId),
                  let pullRequestURL = request.path ?? request.text, !pullRequestURL.isEmpty else {
                return .failure(
                    "review-pull-request requires a project, a UUID request id, and a pull request URL",
                    code: "bad-request")
            }
            return self.startPullRequestReviewSession(
                requestId: requestId,
                projectId: projectId,
                pullRequestURL: pullRequestURL,
                hostId: request.hostId
            )
        },
        sendSessionPrompt: { [unowned self] request in
            guard let sessionId = request.sessionId, !sessionId.isEmpty,
                  request.projectId.map({ !$0.isEmpty }) ?? true,
                  let rawRequestId = request.requestId,
                  let requestId = UUID(uuidString: rawRequestId),
                  let prompt = request.prompt else {
                return .failure(
                    "send-session-prompt requires a session id, a UUID request id, and a prompt",
                    code: "bad-request")
            }
            return self.sendPullRequestsSessionPrompt(
                requestId: requestId,
                projectId: request.projectId,
                sessionId: sessionId,
                prompt: prompt,
                mode: request.promptMode ?? .enqueue,
                senderSessionId: request.senderSessionId
            )
        },
        setParentSession: { [unowned self] request in
            self.setParentSession(
                projectId: request.projectId,
                sessionId: request.sessionId ?? "",
                parentSessionId: request.parentSessionId
            )
        },
        restartSession: { [unowned self] request in
            self.restartAutomationSession(
                sessionId: request.sessionId ?? "", projectId: request.projectId
            )
        },
        reloadSessionMCP: { [unowned self] request in
            self.reloadAutomationSessionMCP(
                sessionId: request.sessionId ?? "", projectId: request.projectId
            )
        },
        listHosts: { [unowned self] in self.renderHosts() },
        listHostsJSON: { [unowned self] in self.listHostsJSON() },
        listStatusJSON: { [unowned self] in self.listStatusJSON() },
        setDefaultHost: { [unowned self] request in
            guard let pid = self.resolveProject(request) else { return .failure("no project") }
            guard self.projectIndex(pid) != nil else {
                return .failure("unknown project: \(pid)", code: "unknown-project")
            }
            let rawHost = request.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let rawHost, !rawHost.isEmpty, self.resolvedRemoteHost(hostId: rawHost) == nil {
                return .failure("unknown host: \(rawHost)", code: "bad-request")
            }
            let resolved = rawHost.flatMap { self.resolvedRemoteHost(hostId: $0) }
            self.setProjectDefaultHost(pid, hostId: resolved?.id)
            return .success(resolved?.id ?? RemoteHostInfo.localId)
        },
        sessionHost: { [unowned self] request in
            guard let sid = request.sessionId, let loc = self.locateIndex(sid) else {
                return .failure("no target session")
            }
            let project = self.projects[loc.p]
            // The host its terminal is launched on: a session keeps it when its project's default changes.
            let host = self.placement(of: project.sessions[loc.s], in: self.availableHosts).host
            let saved = self.effectiveHostId(forProjectId: project.id)
            return .success("host: \(host)\nproject-default-host: \(self.resolvedRemoteHost(hostId: saved)?.id ?? saved)")
        },
        setPullRequests: { [unowned self] request in
            guard let loc = request.sessionId.flatMap(self.locateIndex) else { return .failure("no target session") }
            guard let named = Self.pullRequestKeys(named: request.text) else {
                return .failure("set-pull-requests takes pull request URLs or owner/repo#N", code: "bad-request")
            }
            // `--add` keeps what the session shows now, whether it was set or collected.
            let held = request.action == "add" ? self.projects[loc.p].sessions[loc.s].effectivePullRequestKeys : []
            let keys = Session.canonicalPullRequestKeys(held + named) ?? []
            guard keys.count <= Session.pullRequestLimit else {
                return .failure("a session has at most \(Session.pullRequestLimit) pull requests", code: "bad-request")
            }
            self.projects[loc.p].sessions[loc.s].pullRequestKeys = keys.isEmpty ? nil : keys
            // Keys an earlier launch hid would come back at a later one.
            self.projects[loc.p].sessions[loc.s].pendingLedgerPullRequestKeys = nil
            self.projects[loc.p].sessions[loc.s].pullRequestsAreSet = true
            self.save()
            return .success(keys.joined(separator: "\n"))
        },
        askUser: { [unowned self] request in
            guard let sessionId = request.sessionId, self.locateIndex(sessionId) != nil else { return .failure("no target session") }
            // One line of at most 200 characters, whatever was sent: a control character is a blank too.
            let line = request.action == "clear" ? nil : String((request.text ?? "")
                .split { $0.isWhitespace || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
                .joined(separator: " ").prefix(200))
                .trimmingCharacters(in: .whitespaces)
            guard line?.isEmpty != true else { return .failure("ask-user takes one line, or --clear", code: "bad-request") }
            self.setAsk(line, sessionId: sessionId)
            return .success(line)
        },
        screenshot: { _ in
            .failure("screenshot must be handled by the control server")
        },
        diagnostics: { [unowned self] in self.renderDiagnostics() },
        remote: { [unowned self] action in
            self.integration?.command(action)
                ?? .failure("This build does not include a remote integration.")
        }
    ))
    /// The tab each Copilot session was last resumed in for Copilot Pull Requests,
    /// by Copilot session id (lowercased), and when: until its shell has started
    /// the command that resumes it, nothing else shows that it is coming back.
    var pullRequestsResumeLaunches: [String: (sessionId: String, launchedAt: Date)] = [:]
    static let pullRequestsResumeStartupGrace: TimeInterval = 5
    struct SentPullRequestsPrompt {
        let sessionId: String
        let payloadFingerprint: String
        let conversationEpoch: String
        var state: PullRequestsPromptRecord.DeliveryState
        let createdAt: Date
    }
    var sentPullRequestsPrompts: [UUID: SentPullRequestsPrompt] = [:]
    /// The prompts for a child's question, by request id, whose parent a status pass has seen in a foreground
    /// turn with the prompt applied. Not saved.
    var questionsSeenInTurn: Set<UUID> = []
    /// The Copilot session each captured launch resumes, the model each starts
    /// with, and the tabs started in autopilot. Launches are captured only when
    /// `remoteSessionLauncher` is set, in tests.
    private(set) var capturedResumeLaunches: [String: String] = [:]
    private(set) var capturedLaunchModels: [String: RemoteModelSelection] = [:]
    private(set) var capturedAutopilotLaunches: Set<String> = []
    var stateLoadFailure: String?
    var didFailToLoadWorkspaceState = false
    /// Only a cleanly loaded state file lists every tab that may still own files;
    /// a missing or backup-recovered workspace can't prove a tab is gone.
    private var didLoadWorkspaceState = false
    private var stateRecoveryMessage: String?
    private var didPresentStateMessage = false
    private var server: ControlServer?
    private var integration: (any HostIntegration)?
    private final class ScheduledSaveBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: PersistedState?
        private var workerEnqueued = false

        func enqueue(_ state: PersistedState) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            pending = state
            guard !workerEnqueued else { return false }
            workerEnqueued = true
            return true
        }

        func takeNext() -> PersistedState? {
            lock.lock()
            defer { lock.unlock() }
            guard let next = pending else {
                workerEnqueued = false
                return nil
            }
            pending = nil
            return next
        }

        func clearPending() {
            lock.lock()
            pending = nil
            lock.unlock()
        }
    }

    weak var notifications: (any NotificationPosting)?
    private var saveWork: DispatchWorkItem?
    private let scheduledSaveBuffer = ScheduledSaveBuffer()
    private let stateSaveQueue = DispatchQueue(
        label: "com.copilot-projects.state-save",
        qos: .utility
    )
    private(set) var isTerminating = false
    /// Where `selectNextAttentionSession()` last went.
    private var lastAttentionCursor: RemoteAttentionCursor?
    @Published private(set) var sessionNavigationHistory = SessionNavigationHistory()
    private var isNavigatingSessionHistory = false

    var livenessTimer: Timer?
    var agentActivityTimer: Timer?
    var hostHealthTimer: Timer?
    private var hostHealthRefreshTask: Task<Void, Never>?
    private var hostHealthRefreshQueued = false
    private var hostHealthGeneration = 0
    var agentActivitySource: DispatchSourceFileSystemObject?
    // Throttle state for the sessions-directory watcher: the directory holds a
    // file per session (activity/status/marker/transcript) and receives frequent
    // writes across all sessions, so an unthrottled watcher re-scans every session
    // on the main thread many times a second and starves keystroke handling.
    var agentActivityRefreshCoolingDown = false
    var agentActivityRefreshPending = false
    // Bumped whenever tracking (re)starts or terminates so an already-scheduled
    // cooldown from a prior chain — which `asyncAfter` cannot cancel — no-ops
    // instead of corrupting the current chain's throttle state.
    var agentActivityRefreshGeneration = 0
    let agentActivityRefreshThrottle: TimeInterval
    let agentActivityCooldownScheduler:
        (_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Void
    let agentActivityScanObserver: (() -> Void)?
    // Watcher and backstop scans read snapshot files on this queue and apply the
    // results on the main actor: one read in flight, one follow-up queued behind it.
    let agentActivityReader: AgentActivityReader.Read
    let agentActivityReadQueue = DispatchQueue(
        label: "copilot-projects.agent-activity-reads", qos: .userInitiated
    )
    var agentActivityReadInFlight = false
    var agentActivityReadQueued = false
    // Counts the scan reads applied to each session, whatever they found, so a
    // background read applies only to sessions no later scan observed after it
    // began. The cached signature can't tell: a later scan that finds the file gone
    // leaves an empty cache empty.
    var agentActivityObservations: [String: Int] = [:]
    // Per-session decoded-snapshot cache keyed by a file signature (inode+size+
    // mtime). Every live session heartbeats a write to its
    // `<id>.agent-activity.json` roughly every 5s, and both the directory watcher
    // and the 10s backstop re-scan *all* sessions — so re-reading and JSON-decoding
    // every file on each scan dominated the main thread (blocking `open()` is
    // especially costly when a security agent intercepts file events). Skip the
    // read+decode when a file's signature is unchanged; the caller still re-applies
    // the freshness TTL to the cached snapshot each scan, so a skipped read never
    // stalls a stale→nil transition.
    var agentActivitySnapshotCache:
        [String: (signature: FileSignature, snapshot: AgentActivitySnapshot?)] = [:]

    var backgroundAgentsSuppressed: Set<String> = []
    /// True from launch until the first snapshot scan is applied. A prompt already
    /// pending then counts as alerted: the app is relaunched at every install, and
    /// at the Nov 12 14:55 PT install five sessions were waiting on a question. A
    /// question that scan leaves with the session's parent is the exception: it
    /// alerts at a later scan, once the parent no longer has it.
    var launchScanPending = false
    var completionPending: Set<String> = []
    var completionSummaryContexts: [String: CompletionSummaryContext] = [:]
    let completionTranscriptLoader: @Sendable (String) -> TranscriptSnapshot
    var foregroundIdleGenerationBaselines: [String: Int] = [:]
    let completionNotificationDelayNanoseconds: UInt64
    private let permissionNotificationDelayNanoseconds: UInt64
    private let elicitationReplyRetryDelaysNanoseconds: [UInt64]
    private struct ElicitationConversation: Equatable {
        let rootSessionId: String
        let conversationEpoch: String
    }
    var verifiedCopilotOwners: [String: String] = [:]
    var trackerMissingSince: [String: Date] = [:]
    var copilotTrackerWarningMessage: @Sendable () -> String = {
        CopilotSessionStore().trackerWarningMessage()
    }
    private struct PendingSessionDestroy {
        let task: Task<Void, Never>
        let controller: TerminalController?
    }
    private var permissionNotificationTokens: [String: UUID] = [:]
    var elicitationNotificationTokens: [String: UUID] = [:]
    /// Question alerts that may still be showing, per session, so they can be
    /// withdrawn once their question is answered anywhere.
    private(set) var questionNotifications: [String: [PostedQuestionNotification]] = [:]
    var budgetNotificationKeys: [String: String] = [:]
    private let isAppActive: @MainActor () -> Bool
    let agentActivityDirectory: URL
    nonisolated let resumeMarkerDirectory: URL
    nonisolated let controlMainQueueTimeout: TimeInterval
    nonisolated let controlMainQueue: ControlServer.MainQueueScheduler
    let screenshotPreparer: (@MainActor () -> ScreenshotPreparation)?
    nonisolated let screenshotImageCapturer: WindowScreenshot.ImageCapturer
    private var powerOffProtectionGeneration = 0
    private(set) var isPoweringOff = false
    let remotePromptLiveSessions: ((Set<String>) -> Set<String>)?
    /// Tabs still bringing back a Copilot session (tests stand in for the process tree).
    let copilotResumeSessions: ((String) -> Set<String>)?
    let remoteElicitationTarget:
        ((String) -> RemoteElicitationTerminalTarget?)?
    var remoteCommandRequestLedger = RemoteCommandRequestLedger()
    var remoteElicitationRequestLedger = RemoteCommandRequestLedger()
    let remoteControlDeliveryLedger = RemoteControlDeliveryLedger()
    private let gracefulSessionDestroyer: GracefulSessionDestroyer
    private let forcedSessionDestroyer: ForcedSessionDestroyer
    private let alertPresenter: (NSAlert) -> NSApplication.ModalResponse
    private var pendingSessionDestroys: [String: PendingSessionDestroy] = [:]
    private var checkedTranscriptStartingPromptSessions: Set<String> = []
    private var checkedTranscriptStartingPromptRevisions: [String: String] = [:]

    var remoteControlDeliveryEpoch: String { remoteControlDeliveryLedger.epoch }

    /// Resolves the absolute Copilot executable for a remotely-created session, and
    /// the configured working directory. Injected so tests can drive the
    /// unavailable/invalid outcomes without touching the real filesystem.
    let remoteCopilotExecutable: () -> String?
    let remoteWrapperExecutable: () -> String?
    /// The model a new Copilot session starts on when neither its launch nor its project names one; see
    /// `CopilotSessionStore.savedModel(environment:)`.
    let savedCopilotModel: () -> RemoteModelSelection?
    let remoteReposDirectory: () -> String?
    let remoteSessionBackendAvailable: () -> Bool
    let availableHostsProvider: () -> [RemoteHostInfo]
    let hostHealthProvider: (() -> [RemoteHostHealth])?
    let sessionMemoryProvider: (() -> [String: Int64])?
    let hostHealthMonitor: HostHealthMonitor
    /// Overrides the controller launch for a freshly-created Copilot session (tests
    /// record it instead of spawning a real terminal). Nil in production, where the
    /// real cached terminal controller is created with a one-shot Copilot launch.
    let remoteSessionLauncher:
        ((_ sessionId: String, _ copilotExecutable: String?,
          _ initialPrompt: String?) -> Void)?
    /// Persistent idempotency/tombstone store behind remote session creation.
    let sessionCreationLedger: SessionCreationLedger
    let projectCreationLedger: ProjectCreationLedger
    /// Remote session search; tests swap in a fake ranker or transcript reader.
    var remoteSessionSearch = RemoteSessionSearch(copilotSessionStore: { CopilotSessionStore() })
    var pullRequestsOverviewProvider: PullRequestsOverviewProvider?
    var pendingPullRequestBindings: [UUID: SessionCreationRecord] = [:]

    /// Sessions hosting a live agent (refreshed by the liveness reconciler). Used
    /// by scroll-wheel forwarding to keep working on resumed (desynced) sessions.
    var liveAgentSessions: Set<String> = []
    var liveCopilotSessions: Set<String> = []

    func setLiveAgentSessionsForTesting(
        _ sessions: Set<String>,
        copilotSessions: Set<String>? = nil
    ) {
        liveAgentSessions = sessions
        liveCopilotSessions = copilotSessions ?? sessions
    }

    /// Process names treated as a live coding agent for the liveness backstop.
    /// Override with COPILOT_PROJECTS_AGENT_PROCESSES (comma-separated); disable the
    /// whole check with COPILOT_PROJECTS_LIVENESS=0.
    var agentProcessNames: Set<String> {
        Env.agentProcessNames()
    }

    var livenessEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["COPILOT_PROJECTS_LIVENESS"] != "0"
    }

    init(
        stateRepository: StateRepository = StateRepository(),
        completionNotificationDelayNanoseconds: UInt64 = 1_000_000_000,
        completionTranscriptLoader: @escaping @Sendable (String) -> TranscriptSnapshot = {
            TranscriptController.loadRemoteSnapshot(sessionId: $0)
        },
        permissionNotificationDelayNanoseconds: UInt64 = 1_000_000_000,
        elicitationReplyRetryDelaysNanoseconds: [UInt64] = [
            250_000_000, 500_000_000, 1_000_000_000, 2_000_000_000,
        ],
        isAppActive: @escaping @MainActor () -> Bool = { NSApp?.isActive ?? false },
        agentActivityDirectory: URL = Paths.sessionsDir,
        resumeMarkerDirectory: URL = Paths.sessionsDir,
        remotePromptLiveSessions: ((Set<String>) -> Set<String>)? = nil,
        copilotResumeSessions: ((String) -> Set<String>)? = nil,
        remoteElicitationTarget:
            ((String) -> RemoteElicitationTerminalTarget?)? = nil,
        remoteCopilotExecutable: @escaping () -> String? = { Paths.copilotExecutable },
        remoteWrapperExecutable: @escaping () -> String? = { Paths.remoteCopilotWrapperExecutable },
        savedCopilotModel: @escaping () -> RemoteModelSelection? = { CopilotSessionStore().savedModel() },
        remoteReposDirectory: @escaping () -> String? = { Paths.reposDirectory },
        remoteSessionBackendAvailable: @escaping () -> Bool = {
            Paths.dtachExecutable != nil
        },
        availableHostsProvider: (() -> [RemoteHostInfo])? = nil,
        hostHealthProvider: (() -> [RemoteHostHealth])? = nil,
        sessionMemoryProvider: (() -> [String: Int64])? = nil,
        hostHealthMonitor: HostHealthMonitor = HostHealthMonitor(),
        remoteSessionLauncher: ((String, String?, String?) -> Void)? = nil,
        sessionCreationLedger: SessionCreationLedger = SessionCreationLedger(),
        projectCreationLedger: ProjectCreationLedger = ProjectCreationLedger(),
        agentActivityRefreshThrottle: TimeInterval = 0.5,
        agentActivityCooldownScheduler: @escaping (
            _ delay: TimeInterval,
            _ action: @escaping @MainActor () -> Void
        ) -> Void = { delay, action in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                Task { @MainActor in action() }
            }
        },
        agentActivityScanObserver: (() -> Void)? = nil,
        agentActivityReader: @escaping AgentActivityReader.Read = AgentActivityReader.read,
        kittyImageDiskStore: RemoteKittyImageDiskStore = .shared,
        gracefulSessionDestroyer: @escaping GracefulSessionDestroyer = {
            sessionIds, store in
            SessionArtifacts.destroyGracefully(
                sessionIds: sessionIds,
                kittyImageDiskStore: store
            )
        },
        forcedSessionDestroyer: @escaping ForcedSessionDestroyer = {
            SessionArtifacts.forceDestroy(sessionIds: $0)
        },
        alertPresenter: @escaping (NSAlert) -> NSApplication.ModalResponse = {
            $0.runModal()
        },
        controlMainQueueTimeout: TimeInterval = ControlServer.defaultMainActorTimeout,
        controlMainQueue: @escaping ControlServer.MainQueueScheduler =
            ControlServer.defaultMainQueueScheduler,
        screenshotPreparer: (@MainActor () -> ScreenshotPreparation)? = nil,
        screenshotImageCapturer: @escaping WindowScreenshot.ImageCapturer =
            WindowScreenshot.captureWindowImage,
        defaults: UserDefaults = .standard
    ) {
        self.stateRepository = stateRepository
        self.completionNotificationDelayNanoseconds = completionNotificationDelayNanoseconds
        self.completionTranscriptLoader = completionTranscriptLoader
        self.permissionNotificationDelayNanoseconds = permissionNotificationDelayNanoseconds
        self.elicitationReplyRetryDelaysNanoseconds = elicitationReplyRetryDelaysNanoseconds
        self.isAppActive = isAppActive
        self.agentActivityDirectory = agentActivityDirectory
        self.resumeMarkerDirectory = resumeMarkerDirectory
        self.controlMainQueueTimeout = controlMainQueueTimeout
        self.controlMainQueue = controlMainQueue
        self.screenshotPreparer = screenshotPreparer
        self.screenshotImageCapturer = screenshotImageCapturer
        self.remotePromptLiveSessions = remotePromptLiveSessions
        self.copilotResumeSessions = copilotResumeSessions
        self.remoteElicitationTarget = remoteElicitationTarget
        self.remoteCopilotExecutable = remoteCopilotExecutable
        self.remoteWrapperExecutable = remoteWrapperExecutable
        self.savedCopilotModel = savedCopilotModel
        self.remoteReposDirectory = remoteReposDirectory
        self.remoteSessionBackendAvailable = remoteSessionBackendAvailable
        self.availableHostsProvider = availableHostsProvider ?? {
            SSHHostCatalog.defaultAvailableHosts(statePath: stateRepository.path)
        }
        self.hostHealthProvider = hostHealthProvider
        self.sessionMemoryProvider = sessionMemoryProvider
        self.hostHealthMonitor = hostHealthMonitor
        self.remoteSessionLauncher = remoteSessionLauncher
        self.sessionCreationLedger = sessionCreationLedger
        self.projectCreationLedger = projectCreationLedger
        self.agentActivityRefreshThrottle = agentActivityRefreshThrottle
        self.agentActivityCooldownScheduler = agentActivityCooldownScheduler
        self.agentActivityScanObserver = agentActivityScanObserver
        self.agentActivityReader = agentActivityReader
        self.kittyImageDiskStore = kittyImageDiskStore
        self.gracefulSessionDestroyer = gracefulSessionDestroyer
        self.forcedSessionDestroyer = forcedSessionDestroyer
        self.alertPresenter = alertPresenter
        self.defaults = defaults
        if let hostHealthProvider {
            self.hostHealth = hostHealthProvider()
        }
        load()
        if let sessionMemoryProvider {
            self.applySessionMemoryUsage(sessionMemoryProvider())
        }
        syncMenuState(reloadSSHHosts: true, includeRuntimeAttention: true)
    }

    // MARK: - lifecycle wiring

    func attach(notifications: any NotificationPosting) {
        self.notifications = notifications
    }

    func attach(integration: (any HostIntegration)?) {
        self.integration = integration
    }

    func activateKittyImagePersistence() {
        kittyImageDiskStore.activate()
    }

    func bootstrapIfNeeded() {
        if !didPresentStateMessage, let message = stateLoadFailure ?? stateRecoveryMessage {
            didPresentStateMessage = true
            let alert = NSAlert()
            alert.messageText = stateLoadFailure == nil
                ? "Workspace State Recovered"
                : "Workspace State Could Not Be Loaded"
            alert.informativeText = message
            alert.alertStyle = stateLoadFailure == nil ? .informational : .critical
            alert.runModal()
        }
        guard stateLoadFailure == nil else { return }
        if projects.isEmpty {
            let project = makeProject(name: "home", cwd: Paths.defaultStartupDir, withSession: true)
            projects.append(project)
            selectedProjectId = project.id
            save()
        } else if selectedProjectId == nil {
            selectedProjectId = projects.first?.id
        }
        // Start the whole selected project's sessions on launch (matches the prior
        // per-project eager start), not just the visible tab.
        reconcileParkedSessionsAtLaunch()
        ensureSelectedProjectControllers()
        refreshSelectedTranscriptController()
        // Manual unread marks persist, so restore their Dock count on launch.
        updateDockBadge()
    }

    @discardableResult
    func startServer(socketPath: String = Paths.socketPath) -> Bool {
        let server = ControlServer(socketPath: socketPath, waiting: { [weak self] req in
            if req.command == "queued-prompts" {
                return { [weak self] in await self?.queuedPromptsCommand(req) ?? .failure("app shutting down") }
            }
            if req.command == "ask-session" {
                return { [weak self] in await self?.askSessionCommand(req) ?? .failure("app shutting down") }
            }
            if ["questions", "answer-question", "answer-child-questions"].contains(req.command) {
                return { [weak self] in await self?.questionCommand(req) ?? .failure("app shutting down") }
            }
            if req.command == "close-session" {
                // Taken here, so a wait for the main actor counts against it too.
                let deadline = Date().addingTimeInterval(ControlClient.closeSessionTimeout - 5)
                return { [weak self] in
                    await self?.closeSessionCommand(req, before: deadline) ?? .failure("app shutting down")
                }
            }
            if req.command == "watch-pull-requests" {
                return { [weak self] in await self?.watchPullRequestsCommand(req) ?? .failure("app shutting down") }
            }
            if req.command == "list-session-models" || req.command == "set-session-model" {
                return { [weak self] in await self?.sessionModelCommand(req) ?? .failure("app shutting down") }
            }
            guard req.command == "park-session" || req.command == "unpark-session" else { return nil }
            return { [weak self] in await self?.parkingCommand(req) ?? .failure("app shutting down") }
        }) { [weak self] req in
            guard let self else { return .failure("app shutting down") }
            return self.handleControlServerRequest(req)
        }
        guard server.start() else { return false }
        self.server = server
        return true
    }

    nonisolated func handleControlServerRequest(_ req: ControlRequest) -> ControlResponse {
        if req.command == "ping" {
            return .success("pong")
        }
        if req.command == "list-sessions" {
            // Resume markers are read here, off the main thread: the Pull
            // Requests app asks every two seconds.
            guard let snapshotResult = ControlServer.runOnMainActor(
                timeout: controlMainQueueTimeout,
                scheduler: controlMainQueue,
                { [weak self] () -> WorkspaceSnapshot? in
                    guard let self else { return nil }
                    return self.workspaceSnapshotWithoutCopilotSessions()
                }
            ) else {
                return ControlServer.busyResponse
            }
            guard let snapshot = snapshotResult else {
                return .failure("app shutting down")
            }
            return Self.listSessionsResponse(
                Self.recordingCopilotSessions(
                    in: snapshot,
                    markerDirectory: resumeMarkerDirectory
                )
            )
        }
        if req.command == "screenshot" {
            let path = req.path ?? WindowScreenshot.defaultDestinationPath()
            if let validationError = WindowScreenshot.validateDestination(atPath: path) {
                return .failure(validationError)
            }
            guard let preparation = ControlServer.runOnMainActor(
                timeout: controlMainQueueTimeout,
                scheduler: controlMainQueue,
                { [weak self] () -> ScreenshotPreparation in
                    guard let self else { return .failure("app shutting down") }
                    return self.prepareScreenshot()
                }
            ) else {
                return ControlServer.busyResponse
            }
            switch preparation {
            case .failure(let error):
                return .failure(error)
            case .ready(let request):
                return WindowScreenshot.capture(
                    request,
                    to: path,
                    captureImage: screenshotImageCapturer
                )
            }
        }
        guard let response = ControlServer.runOnMainActor(
            timeout: controlMainQueueTimeout,
            scheduler: controlMainQueue,
            { [weak self] () -> ControlResponse in
                guard let self else { return .failure("app shutting down") }
                return self.handle(req)
            }
        ) else {
            return ControlServer.busyResponse
        }
        return response
    }

    func stopServer() {
        server?.stop()
    }

    /// Best-effort: symlink the bundled binary onto the user's PATH so terminal
    /// hooks can call `copilot-projects`.
    func installCLISymlinkIfPossible() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin", isDirectory: true)
        do {
            try CLILauncher.install(in: dir)
        } catch {
            NSLog("copilot-projects: could not install CLI launcher: %@", String(describing: error))
        }
    }

    // MARK: - derived

    var selectedProject: Project? {
        guard let id = selectedProjectId else { return nil }
        return projects.first { $0.id == id }
    }

    func project(_ id: String) -> Project? {
        projects.first { $0.id == id }
    }

    private var cachedAvailableHosts: (hosts: [RemoteHostInfo], loadedAt: TimeInterval)?

    var availableHosts: [RemoteHostInfo] {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = cachedAvailableHosts, now - cached.loadedAt < 2.0 {
            return cached.hosts
        }
        let hosts = availableHostsProvider()
        cachedAvailableHosts = (hosts, now)
        return hosts
    }

    var autoDiscoverSSHHosts: Bool {
        get {
            SSHHostCatalog.loadConfiguration(statePath: stateRepository.path).autoDiscover
        }
        set {
            setAutoDiscoverSSHHosts(newValue)
        }
    }

    var manualSSHHosts: [RemoteHostInfo] {
        SSHHostCatalog.loadConfiguration(statePath: stateRepository.path).hosts
    }

    func setAutoDiscoverSSHHosts(_ enabled: Bool) {
        var config = SSHHostCatalog.loadConfiguration(statePath: stateRepository.path)
        config.autoDiscover = enabled
        SSHHostCatalog.saveConfiguration(config, statePath: stateRepository.path)
        cachedAvailableHosts = nil
        objectWillChange.send()
        refreshHostHealthAfterCatalogChange()
    }

    @discardableResult
    func addManualSSHHost(
        sshTarget: String,
        displayName: String? = nil,
        defaultCwd: String? = nil
    ) -> RemoteHostInfo? {
        guard let host = SSHHostCatalog.makeManualHost(
            sshTarget: sshTarget,
            displayName: displayName,
            defaultCwd: defaultCwd
        ) else {
            return nil
        }
        var config = SSHHostCatalog.loadConfiguration(statePath: stateRepository.path)
        if let index = config.hosts.firstIndex(where: {
            $0.id.caseInsensitiveCompare(host.id) == .orderedSame
        }) {
            config.hosts[index] = host
        } else {
            config.hosts.append(host)
        }
        SSHHostCatalog.saveConfiguration(config, statePath: stateRepository.path)
        cachedAvailableHosts = nil
        objectWillChange.send()
        refreshHostHealthAfterCatalogChange()
        return host
    }

    func removeManualSSHHost(id: String) {
        var config = SSHHostCatalog.loadConfiguration(statePath: stateRepository.path)
        config.hosts.removeAll { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        SSHHostCatalog.saveConfiguration(config, statePath: stateRepository.path)
        cachedAvailableHosts = nil
        objectWillChange.send()
        refreshHostHealthAfterCatalogChange()
    }

    private func refreshHostHealthAfterCatalogChange() {
        syncMenuState(reloadSSHHosts: true)
        if hostHealthTimer != nil
            || hostHealthProvider != nil
            || stateRepository.path.standardizedFileURL == Paths.statePath.standardizedFileURL {
            refreshHostHealth()
        } else {
            let validIds = Set(availableHosts.map { $0.id.lowercased() })
            hostHealth.removeAll { !validIds.contains($0.id.lowercased()) }
        }
    }

    func addManualSSHHostInteractive() {
        let alert = NSAlert()
        alert.messageText = "Add SSH Host"
        alert.informativeText = "Register a remote SSH host or ~/.ssh/config alias."

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 88))
        let targetField = NSTextField(frame: NSRect(x: 0, y: 64, width: 300, height: 24))
        targetField.placeholderString = "user@host or ssh-alias"
        targetField.setAccessibilityLabel("SSH Host / Target")

        let displayNameField = NSTextField(frame: NSRect(x: 0, y: 32, width: 300, height: 24))
        displayNameField.placeholderString = "Optional display name"
        displayNameField.setAccessibilityLabel("Display Name")

        let defaultCwdField = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        defaultCwdField.placeholderString = "Optional remote path, e.g. ~/Repos"
        defaultCwdField.setAccessibilityLabel("Default Folder")

        targetField.nextKeyView = displayNameField
        displayNameField.nextKeyView = defaultCwdField

        container.addSubview(targetField)
        container.addSubview(displayNameField)
        container.addSubview(defaultCwdField)

        alert.accessoryView = container
        alert.addButton(withTitle: "Add Host")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = targetField

        guard alertPresenter(alert) == .alertFirstButtonReturn else { return }
        guard !isTerminating else { return }
        if addManualSSHHost(
            sshTarget: targetField.stringValue,
            displayName: displayNameField.stringValue,
            defaultCwd: defaultCwdField.stringValue
        ) == nil {
            presentAlert(
                title: "Invalid SSH Host",
                message: "Enter an SSH host or user@host target without spaces or leading dashes."
            )
        }
    }

    func resolvedRemoteHost(
        hostId: String?,
        projectDefaultHostId: String? = nil
    ) -> RemoteHostInfo? {
        SSHHostCatalog.resolve(
            hostId: hostId,
            projectDefaultHostId: projectDefaultHostId,
            in: availableHosts
        )
    }

    func recordedRemoteHostId(for session: Session) -> String? {
        let explicit = session.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = (explicit?.isEmpty == false ? explicit : nil)
            ?? resumeMarkerValue(sessionId: session.id, suffix: "remote-host")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let candidate, !candidate.isEmpty,
              candidate.caseInsensitiveCompare(RemoteHostInfo.localId) != .orderedSame else {
            return nil
        }
        return candidate
    }

    func resolvedRemoteHost(for session: Session, in hosts: [RemoteHostInfo]? = nil) -> RemoteHostInfo? {
        guard let candidate = recordedRemoteHostId(for: session) else { return nil }
        return SSHHostCatalog.resolve(hostId: candidate, in: hosts ?? availableHosts)
            ?? RemoteHostInfo(id: candidate, displayName: candidate, sshTarget: candidate, isLocal: false)
    }

    func effectiveHostId(forProjectId pid: String) -> String {
        guard let project = project(pid),
              let defaultHostId = project.defaultHostId,
              !defaultHostId.isEmpty else {
            return RemoteHostInfo.localId
        }
        return defaultHostId
    }

    func setProjectDefaultHost(_ pid: String, hostId: String?) {
        guard let pi = projectIndex(pid) else { return }
        let resolved = hostId.flatMap { raw -> RemoteHostInfo? in
            guard !raw.isEmpty, raw.lowercased() != RemoteHostInfo.localId else { return nil }
            return resolvedRemoteHost(hostId: raw)
                ?? RemoteHostInfo(id: raw, displayName: raw, sshTarget: raw, isLocal: false)
        }
        guard projects[pi].defaultHostId != resolved?.id else { return }
        projects[pi].defaultHostId = resolved?.id
        projects[pi].cwd = resolved?.defaultCwd ?? Paths.defaultStartupDir
        save()
    }

    func setProjectDefaultModel(_ pid: String, modelId: String?) {
        guard let pi = projectIndex(pid), projects[pi].defaultModelId != modelId else { return }
        projects[pi].defaultModelId = modelId
        save()
    }

    func setProjectQuiet(_ pid: String, _ quiet: Bool) {
        guard let pi = projectIndex(pid), projects[pi].quiet != quiet else { return }
        projects[pi].quiet = quiet
        save()
    }

    func setProjectMuted(_ pid: String, _ muted: Bool) {
        guard let pi = projectIndex(pid), projects[pi].muted != muted else { return }
        projects[pi].muted = muted
        save()
    }

    func setSessionMuted(_ sessionId: String, _ muted: Bool) {
        guard let loc = locateIndex(sessionId), projects[loc.p].sessions[loc.s].muted != muted else { return }
        projects[loc.p].sessions[loc.s].muted = muted
        save()
    }

    private var currentSelectedSessionId: String? {
        guard let pid = selectedProjectId, let pi = projectIndex(pid) else { return nil }
        return projects[pi].selectedSessionId
    }

    // MARK: - terminal controllers (lazy, cached, not observed)

    /// Returns (creating if needed) the live terminal for a session. A cached
    /// controller is always returned as-is, so a duplicate create request can never
    /// relaunch an existing session. `copilotExecutable` is honored ONLY when a
    /// controller is created here (a fresh remote session).
    /// Ordinary restoration keeps recorded resume behavior; configured remote
    /// launches ignore stale markers left behind for a recycled session id.
    /// `resumeCopilotSessionId` resumes that Copilot session instead of any recorded one.
    @discardableResult
    func controller(
        for sessionId: String,
        resumeRecordedSession: Bool = true,
        copilotExecutable: String? = nil,
        launchCopilotInitialPrompt: String? = nil,
        launchCopilotModel: RemoteModelSelection? = nil,
        launchCopilotAutopilot: Bool = false,
        resumeCopilotSessionId: String? = nil
    ) -> TerminalController? {
        if let c = controllers[sessionId] { return c }
        guard !isTerminating else { return nil }
        guard let loc = locateIndex(sessionId) else { return nil }
        let project = projects[loc.p]
        let session = project.sessions[loc.s]
        // A parked session has no terminal: creating one would start Copilot.
        if let parked = session.parked, parked.state != .resuming { return nil }
        Paths.ensureStateDir()
        let dtach = Paths.dtachExecutable
        let socket = dtach != nil ? Paths.dtachSocketPath(sessionId: sessionId) : nil
        // Last Copilot session id seen in this tab (written by the tracker). If the
        // shell is created fresh after a reboot, the controller resumes this exact
        // agent session; on a normal relaunch dtach reattaches and ignores it.
        let recordedCopilot = resumeRecordedSession
            ? resumeMarkerValue(sessionId: sessionId, suffix: "copilot-session")
            : nil
        let c = TerminalController(
            sessionId: sessionId,
            cwd: session.cwd,
            extraEnvironment: environment(projectId: project.id, sessionId: sessionId),
            dtachExecutable: dtach,
            dtachSocket: socket,
            copilotSessionId: resumeCopilotSessionId.flatMap { TerminalController.isSafeSessionId($0) ? $0 : nil }
                ?? ((recordedCopilot?.isEmpty == false) ? recordedCopilot : nil),
            launchCopilotExecutable: copilotExecutable,
            launchCopilotInitialPrompt: launchCopilotInitialPrompt,
            // A project's default names the model alone; no effort flag is passed.
            launchCopilotModel: launchCopilotModel ?? (copilotExecutable == nil ? nil
                : project.defaultModelId.map { RemoteModelSelection(modelId: $0) } ?? savedCopilotModel()),
            launchCopilotAutopilot: launchCopilotAutopilot,
            remoteHost: resolvedRemoteHost(for: session),
            remoteWrapperExecutable: remoteWrapperExecutable(),
            kittyImageDiskStore: kittyImageDiskStore
        )
        c.onTitle = { [weak self] title in self?.updateTitle(sessionId: sessionId, title: title) }
        c.onDirectory = { [weak self] dir in self?.updateCwd(sessionId: sessionId, dir: dir) }
        // Only the tab's current terminal ends it: a replaced one exits late.
        c.onExit = { [weak self, weak c] _ in
            guard let self, let c, self.controllers[sessionId] === c else { return }
            self.handleExit(sessionId: sessionId)
        }
        c.onDeepLink = { [weak self] deepLink in
            self?.focus(projectId: deepLink.projectId, sessionId: deepLink.sessionId)
        }
        c.terminalView.onUserInteraction = { [weak self] in
            if self?.sessionPromptComposers[sessionId]?.shouldFocusOnAppear == true {
                self?.sessionPromptComposers[sessionId]?.shouldFocusOnAppear = false
            }
        }
        c.shouldRetryLaunch = { [weak self, weak c] in
            guard let self, let c else { return false }
            // A resume that has failed starts again only when asked.
            return !self.isTerminating && self.controllers[sessionId] === c
                && self.parkedState(sessionId) != .failed
        }
        controllers[sessionId] = c
        return c
    }

    /// The live terminal for the currently visible session (without creating one)
    /// — used by the scroll-wheel monitor.
    var activeController: TerminalController? {
        guard let pid = selectedProjectId, let pi = projectIndex(pid) else { return nil }
        guard let sid = projects[pi].selectedSessionId ?? projects[pi].sessions.first?.id
        else { return nil }
        return controllers[sid]
    }

    // MARK: - persistent terminal container

    /// Ensure the selected project's sessions all have live controllers — preserves
    /// the prior behavior where opening a project starts its sessions. Driven from
    /// the terminal container's update pass.
    func ensureSelectedProjectControllers() {
        guard let project = selectedProject else { return }
        for session in project.sessions { controller(for: session.id) }
    }

    /// Every live terminal view keyed by session id — the full set the persistent
    /// AppKit container hosts, so terminals are never unmounted on a project/tab
    /// switch (only their z-order changes).
    var hostedTerminals: [(id: String, view: ProjectsTerminalView)] {
        controllers.map { (id: $0.key, view: $0.value.terminalView) }
    }

    func terminalView(for sessionId: String) -> ProjectsTerminalView? {
        controllers[sessionId]?.terminalView
    }

    /// The globally selected session (selected project's selected tab, falling back
    /// to its first tab) — the one the container brings to the front.
    var globalSelectedSessionId: String? {
        guard let pid = selectedProjectId, let pi = projectIndex(pid) else { return nil }
        return projects[pi].selectedSessionId ?? projects[pi].sessions.first?.id
    }

    var globalSelectedSession: Session? {
        globalSelectedSessionId.flatMap(locateIndex).map { projects[$0.p].sessions[$0.s] }
    }

    var activeTranscriptController: TranscriptController? {
        guard let sessionId = globalSelectedSessionId else { return nil }
        guard selectedTranscriptController?.sessionId == sessionId else { return nil }
        return selectedTranscriptController
    }

    func refreshSelectedTranscriptController() {
        syncSessionNavigationHistory()
        guard let sessionId = globalSelectedSessionId else {
            selectedTranscriptController = nil
            return
        }
        if selectedTranscriptController?.sessionId != sessionId {
            let controller = TranscriptController(sessionId: sessionId)
            selectedTranscriptController = controller
            controller.start()
        }
    }

    private func syncSessionNavigationHistory() {
        let validIds = Set(projects.flatMap { $0.sessions.map(\.id) })
        if isNavigatingSessionHistory {
            sessionNavigationHistory.prune(validSessionIds: validIds)
        } else {
            sessionNavigationHistory.reconcile(
                validSessionIds: validIds,
                currentSessionId: globalSelectedSessionId
            )
        }
        if let sessionId = globalSelectedSessionId {
            applyDefaultViewIfNeeded(sessionId: sessionId)
        }
        syncMenuState(includeRuntimeAttention: true)
    }

    /// True while the menu bar is open. A publish then rebuilds every menu and closes
    /// the open submenu, so what was judged as it opened stands until it closes.
    private var mainMenuIsOpen = false

    /// The menu bar opened or closed. Either way its values are judged now.
    func mainMenuTracking(_ tracking: Bool) {
        mainMenuIsOpen = false
        syncMenuState(reloadSSHHosts: true, includeRuntimeAttention: true)
        mainMenuIsOpen = tracking
    }

    func syncMenuState(reloadSSHHosts: Bool = false, includeRuntimeAttention: Bool = false) {
        guard projectPublicationBatchDepth == 0 else {
            workingModelsSyncNeeded = true
            return
        }
        guard !mainMenuIsOpen else { return }
        var next = menuState.snapshot
        if reloadSSHHosts {
            let config = SSHHostCatalog.loadConfiguration(statePath: stateRepository.path)
            next.autoDiscoverSSHHosts = config.autoDiscover
            next.manualSSHHosts = config.hosts
        }
        let key = [currentSelectedSessionId ?? ""]
            + projects.flatMap { $0.sessions.map { "\($0.id):\($0.markedUnread)" } }
        if includeRuntimeAttention || key != menuState.selectionUnreadKey {
            menuState.selectionUnreadKey = key
            next.selectedSessionOffersMarkAsRead = selectedSessionOffersMarkAsRead
            next.hasAttentionSessions = hasAttentionSessions
            next.selectedSessionCanRestart = globalSelectedSessionId.map {
                restartBlockedReason(sessionId: $0) == nil
            } == true
        }
        next.canNavigateSessionBack = canNavigateSessionBack
        next.canNavigateSessionForward = canNavigateSessionForward
        next.selectedSessionParked = currentSelectedSessionId.flatMap(parkedState)
        next.recentlyClosedSessionItems = recentlyClosedSessions.isEmpty ? [] : recentlyClosedSessionItems
        menuState.update(next)
    }

    var canNavigateSessionBack: Bool { sessionNavigationHistory.canGoBack }
    var canNavigateSessionForward: Bool { sessionNavigationHistory.canGoForward }

    var previousHistorySessionTitle: String? {
        guard let id = sessionNavigationHistory.backTarget,
              let loc = locateIndex(id) else { return nil }
        return projects[loc.p].sessions[loc.s].title
    }

    var nextHistorySessionTitle: String? {
        guard let id = sessionNavigationHistory.forwardTarget,
              let loc = locateIndex(id) else { return nil }
        return projects[loc.p].sessions[loc.s].title
    }

    var backHistoryMenuItems: [SessionHistoryMenuItem] {
        historyMenuItems(for: sessionNavigationHistory.backEntries())
    }

    var forwardHistoryMenuItems: [SessionHistoryMenuItem] {
        historyMenuItems(for: sessionNavigationHistory.forwardEntries())
    }

    private func historyMenuItems(
        for entries: [(index: Int, sessionId: String)]
    ) -> [SessionHistoryMenuItem] {
        entries.compactMap { entry in
            guard let loc = locateIndex(entry.sessionId) else { return nil }
            let project = projects[loc.p]
            let session = project.sessions[loc.s]
            return SessionHistoryMenuItem(
                index: entry.index,
                projectId: project.id,
                projectName: project.name,
                sessionId: session.id,
                sessionTitle: session.title
            )
        }
    }

    @discardableResult
    func navigateToSessionHistory(index: Int) -> (projectId: String, sessionId: String)? {
        let validIds = Set(projects.flatMap { $0.sessions.map(\.id) })
        guard let targetId = sessionNavigationHistory.goTo(index: index, validSessionIds: validIds),
              let loc = locateIndex(targetId) else { return nil }
        let projectId = projects[loc.p].id
        isNavigatingSessionHistory = true
        defer { isNavigatingSessionHistory = false }
        show(projectId: projectId, sessionId: targetId)
        save()
        return (projectId, targetId)
    }

    @discardableResult
    func navigateSessionBack() -> (projectId: String, sessionId: String)? {
        let validIds = Set(projects.flatMap { $0.sessions.map(\.id) })
        guard let targetId = sessionNavigationHistory.goBack(validSessionIds: validIds),
              let loc = locateIndex(targetId) else { return nil }
        let projectId = projects[loc.p].id
        isNavigatingSessionHistory = true
        defer { isNavigatingSessionHistory = false }
        show(projectId: projectId, sessionId: targetId)
        save()
        return (projectId, targetId)
    }

    @discardableResult
    func navigateSessionForward() -> (projectId: String, sessionId: String)? {
        let validIds = Set(projects.flatMap { $0.sessions.map(\.id) })
        guard let targetId = sessionNavigationHistory.goForward(validSessionIds: validIds),
              let loc = locateIndex(targetId) else { return nil }
        let projectId = projects[loc.p].id
        isNavigatingSessionHistory = true
        defer { isNavigatingSessionHistory = false }
        show(projectId: projectId, sessionId: targetId)
        save()
        return (projectId, targetId)
    }

    func isTranscriptDrawerOpen(sessionId: String) -> Bool {
        transcriptOpenSessions.contains(sessionId)
    }

    func isActiveTerminalCoveredByTranscriptDrawer(isFullWidth: Bool? = nil) -> Bool {
        guard let sessionId = globalSelectedSessionId,
              isTranscriptDrawerOpen(sessionId: sessionId),
              (selectedTranscriptController?.sessionId == sessionId && selectedTranscriptController?.snapshot != nil)
                  || sessionWorkflow(sessionId: sessionId) != nil
                  || !sessionPendingUserInputs(sessionId: sessionId).isEmpty
                  || !sessionPendingElicitations(sessionId: sessionId).isEmpty else {
            return false
        }
        return isFullWidth ?? defaults.bool(forKey: TranscriptDrawer.fullWidthTranscriptKey)
    }

    private func applyDefaultViewIfNeeded(sessionId: String) {
        guard defaultViewAppliedSessions.insert(sessionId).inserted,
              defaults.string(forKey: TranscriptDrawer.defaultViewKey)
                  == TranscriptDrawer.DefaultView.transcript.rawValue else { return }
        openTranscriptDrawer(sessionId: sessionId)
        sessionPromptComposer(sessionId: sessionId).shouldFocusOnAppear = true
    }

    func closeTranscriptDrawer(sessionId: String) {
        defaultViewAppliedSessions.insert(sessionId)
        transcriptOpenSessions.remove(sessionId)
        sessionPromptComposers[sessionId]?.shouldFocusOnAppear = false
        sessionWorkingModels.removeValue(forKey: sessionId)?.update(nil)
        if sessionId == globalSelectedSessionId,
           let window = activeController?.terminalView.window,
           window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        }
    }

    func openTranscriptDrawer(sessionId: String) {
        defaultViewAppliedSessions.insert(sessionId)
        transcriptOpenSessions.insert(sessionId)
        if isActiveTerminalCoveredByTranscriptDrawer(),
           let window = activeController?.terminalView.window,
           window.firstResponder is ProjectsTerminalView {
            window.makeFirstResponder(nil)
        }
    }

    /// Message + button title shown by the container when nothing is selected.
    var emptyContextHint: (message: String, button: String) {
        if let project = selectedProject {
            return ("No sessions in “\(project.name)”", "New Copilot Session")
        }
        return ("No project selected", "New Project…")
    }

    /// Backs the empty-state button: add a session to the selected project, or
    /// create a project if there is none.
    func newInActiveContext() {
        if let pid = selectedProjectId {
            addCopilotSessionInteractive(toProjectId: pid)
        } else {
            addProjectInteractive()
        }
    }

    private func environment(projectId: String, sessionId: String) -> [String: String] {
        [
            "COPILOT_PROJECTS": "1",
            "COPILOT_PROJECTS_SOCKET": Paths.socketPath,
            "COPILOT_PROJECTS_PROJECT": projectId,
            "COPILOT_PROJECTS_SESSION": sessionId,
        ]
    }

    // MARK: - project / session mutations

    private func makeProject(
        name: String,
        cwd: String,
        defaultHostId: String? = nil,
        withSession: Bool
    ) -> Project {
        var project = Project(name: name, cwd: cwd, defaultHostId: defaultHostId)
        if withSession {
            let session = Session(title: "shell", cwd: cwd, hostId: defaultHostId)
            project.sessions = [session]
            project.selectedSessionId = session.id
        }
        return project
    }

    /// Create a project from just a name (no folder required).
    func addProjectInteractive() {
        let defaultName = "Project \(projects.count + 1)"
        guard let name = promptForText(
            title: "New Project",
            message: "Name this project. Sessions can run anywhere — a project is just a group.",
            confirmTitle: "Create",
            initialText: defaultName
        ) else { return }
        guard !isTerminating else { return }
        let project = makeProject(name: name, cwd: Paths.defaultStartupDir, withSession: false)
        projects.append(project)
        selectProject(project.id)
        addCopilotSessionInteractive(toProjectId: project.id)
    }

    /// Shared single-field prompt. Returns trimmed text, or nil if empty/cancelled.
    private func promptForText(title: String, message: String,
                               confirmTitle: String, initialText: String,
                               transform: ((String) -> String)? = nil) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = transform?(initialText) ?? initialText
        var previousValue = field.stringValue
        let observer = transform.map { _ in
            NotificationCenter.default.addObserver(
                forName: NSControl.textDidChangeNotification,
                object: field,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    let current = field.stringValue
                    let updated = PullRequestReviewTarget.trimmingPastedFragment(
                        from: previousValue,
                        to: current
                    )
                    if updated != current {
                        field.stringValue = updated
                    }
                    previousValue = field.stringValue
                }
            }
        }
        defer {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        alert.accessoryView = field
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alertPresenter(alert) == .alertFirstButtonReturn else { return nil }
        let raw = transform?(field.stringValue) ?? field.stringValue
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    @discardableResult
    func addSession(toProjectId pid: String, cwd: String? = nil, hostId: String? = nil) -> String? {
        guard let pi = projectIndex(pid),
              let resolvedHost = resolvedRemoteHost(
                  hostId: hostId,
                  projectDefaultHostId: projects[pi].defaultHostId
              ) else { return nil }
        let dir = cwd ?? defaultCwd(forProjectIndex: pi, targetHost: resolvedHost)
        let sessionHostId = resolvedHost.isLocal ? nil : resolvedHost.id
        let session = Session(title: "shell", cwd: dir, hostId: sessionHostId)
        projects[pi].sessions.append(session)
        projects[pi].selectedSessionId = session.id
        controller(for: session.id)
        refreshSelectedTranscriptController()
        save()
        return session.id
    }

    enum CopilotSessionStartError: LocalizedError {
        case shuttingDown, projectUnavailable, backendUnavailable, copilotUnavailable
        case remoteWrapperUnavailable(String)
        case invalidPrompt, terminalUnavailable
        case workingDirectoryUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .shuttingDown:
                return "The app is quitting. Reopen it before starting a session."
            case .projectUnavailable:
                return "This project is no longer available. Select a project and try again."
            case .backendUnavailable:
                return "The bundled terminal backend is unavailable. Reinstall the app, or use New Terminal."
            case .copilotUnavailable:
                return "Install the Copilot CLI or set COPILOT_PROJECTS_COPILOT to its executable, or use New Terminal."
            case .remoteWrapperUnavailable(let host):
                return "Configure the remote Copilot wrapper for \(host) or set COPILOT_PROJECTS_REMOTE_WRAPPER, or use New Terminal."
            case .invalidPrompt:
                return "Enter a prompt of at most 8,192 UTF-8 bytes, without terminal control characters."
            case .workingDirectoryUnavailable(let path):
                return "The working directory no longer exists: \(path). Choose a session with an existing directory."
            case .terminalUnavailable:
                return "The terminal could not be started. Your prompt has not been submitted."
            }
        }
    }

    func copilotSessionExecutable(toProjectId pid: String, hostId: String? = nil) throws -> String {
        guard !isTerminating else { throw CopilotSessionStartError.shuttingDown }
        guard let pi = projectIndex(pid) else { throw CopilotSessionStartError.projectUnavailable }
        guard remoteSessionBackendAvailable() else { throw CopilotSessionStartError.backendUnavailable }
        guard let resolvedHost = resolvedRemoteHost(
            hostId: hostId,
            projectDefaultHostId: projects[pi].defaultHostId
        ) else {
            throw CopilotSessionStartError.backendUnavailable
        }
        if resolvedHost.isLocal {
            guard let executable = remoteCopilotExecutable() else {
                throw CopilotSessionStartError.copilotUnavailable
            }
            return executable
        }
        guard let wrapper = remoteWrapperExecutable() else {
            throw CopilotSessionStartError.remoteWrapperUnavailable(resolvedHost.displayName)
        }
        return wrapper
    }

    func addCopilotSessionInteractive(
        toProjectId pid: String,
        withPrompt: Bool = false,
        hostId: String? = nil
    ) {
        do {
            if withPrompt {
                guard !isTerminating else { throw CopilotSessionStartError.shuttingDown }
                guard projectIndex(pid) != nil else { throw CopilotSessionStartError.projectUnavailable }
                guard remoteSessionBackendAvailable() else { throw CopilotSessionStartError.backendUnavailable }
                let hosts = availableHosts
                let initialHostId = hostId ?? effectiveHostId(forProjectId: pid)
                if hosts.count <= 1, initialHostId.caseInsensitiveCompare(RemoteHostInfo.localId) == .orderedSame {
                    _ = try copilotSessionExecutable(toProjectId: pid, hostId: hostId)
                }
                let composer = CopilotPromptComposer(
                    availableHosts: hosts,
                    selectedHostId: initialHostId,
                    promptTemplates: PromptTemplates.load(from: defaults),
                    launchModels: launchModels(hostId:)
                )
                let outcome = composer.run(present: runAlert) { prompt in
                    try self.addCopilotSession(
                        toProjectId: pid,
                        initialPrompt: prompt,
                        hostId: composer.selectedHostId,
                        promptTemplate: composer.selectedPromptTemplate?.name,
                        model: composer.selectedModel,
                        autopilot: composer.startsInAutopilot
                    )
                }
                if outcome == .newTerminal, !isTerminating {
                    addSession(toProjectId: pid, hostId: composer.selectedHostId)
                }
            } else {
                try addCopilotSession(toProjectId: pid, hostId: hostId)
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could Not Start Copilot"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            if let startError = error as? CopilotSessionStartError {
                switch startError {
                case .copilotUnavailable, .remoteWrapperUnavailable, .backendUnavailable:
                    alert.addButton(withTitle: "New Terminal")
                default:
                    break
                }
            }
            if alert.runModal() == .alertSecondButtonReturn, !isTerminating {
                addSession(toProjectId: pid, hostId: hostId)
            }
        }
    }

    @discardableResult
    func addCopilotSession(
        toProjectId pid: String,
        initialPrompt: String? = nil,
        hostId: String? = nil,
        promptTemplate: String? = nil,
        model: RemoteModelSelection? = nil,
        autopilot: Bool = false
    ) throws -> String {
        // Revalidate after the composer: its modal run loop permits project changes.
        let executable = try copilotSessionExecutable(toProjectId: pid, hostId: hostId)
        guard let pi = projectIndex(pid),
              let resolvedHost = resolvedRemoteHost(
                  hostId: hostId,
                  projectDefaultHostId: projects[pi].defaultHostId
              ) else {
            throw CopilotSessionStartError.projectUnavailable
        }
        if let initialPrompt, !SessionInputValidation.isValidPrompt(initialPrompt) {
            throw CopilotSessionStartError.invalidPrompt
        }
        let cwd = Paths.normalizedDirectory(defaultCwd(forProjectIndex: pi, targetHost: resolvedHost))
        if resolvedHost.isLocal {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw CopilotSessionStartError.workingDirectoryUnavailable(cwd)
            }
        }
        let prompt = initialPrompt?
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        // The session shows the prompt it was given; its template goes to Copilot with it.
        var launchPrompt = prompt
        if let promptTemplate, let prompt {
            launchPrompt = try PromptTemplates.prompt(
                named: promptTemplate, goal: prompt, in: PromptTemplates.load(from: defaults)
            ).get()
        }
        let sessionHostId = resolvedHost.isLocal ? nil : resolvedHost.id
        let session = Session(
            title: "Copilot",
            cwd: cwd,
            hostId: sessionHostId,
            startingPrompt: (prompt?.isEmpty == false) ? prompt : nil
        )
        let previousSelection = projects[pi].selectedSessionId
        projects[pi].sessions.append(session)
        projects[pi].selectedSessionId = session.id
        // No modal or suspension between appending and creating the launch controller:
        // a view update must not lazily create a plain shell for this tab.
        launchSession(
            session.id, executable: executable, initialPrompt: launchPrompt, model: model, autopilot: autopilot)
        if remoteSessionLauncher == nil, controllers[session.id]?.terminalView.process?.running != true {
            controllers[session.id] = nil
            projects[pi].sessions.removeAll { $0.id == session.id }
            projects[pi].selectedSessionId = previousSelection
            throw CopilotSessionStartError.terminalUnavailable
        }
        refreshSelectedTranscriptController()
        save()
        return session.id
    }

    func startingPrompt(for sessionId: String) -> String? {
        guard let loc = locateIndex(sessionId) else { return nil }
        if let stored = projectStorage[loc.p].sessions[loc.s].startingPrompt, !stored.isEmpty {
            return stored
        }
        if let inMemory = controllers[sessionId]?.startingPrompt, !inMemory.isEmpty {
            projectStorage[loc.p].sessions[loc.s].startingPrompt = inMemory
            save()
            return inMemory
        }
        if let activityPrompt = validatedActivityStartingPrompt(
            sessionId: sessionId,
            snapshot: projectStorage[loc.p].sessions[loc.s].agentActivity
        ) {
            projectStorage[loc.p].sessions[loc.s].startingPrompt = activityPrompt
            save()
            return activityPrompt
        }
        if !checkedTranscriptStartingPromptSessions.contains(sessionId),
           let firstPrompt = loadTranscriptStartingPrompt(sessionId: sessionId) {
            checkedTranscriptStartingPromptSessions.insert(sessionId)
            projectStorage[loc.p].sessions[loc.s].startingPrompt = firstPrompt
            save()
            return firstPrompt
        }
        return nil
    }

    func validatedActivityStartingPrompt(
        sessionId: String,
        snapshot: AgentActivitySnapshot?
    ) -> String? {
        guard let rawPrompt = snapshot?.startingPrompt,
              !rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              isActivitySnapshotTrustedForSessionMetadata(
                  sessionId: sessionId,
                  snapshot: snapshot
              ) else {
            return nil
        }
        return rawPrompt
    }

    func isActivitySnapshotTrustedForSessionMetadata(
        sessionId: String,
        snapshot: AgentActivitySnapshot?
    ) -> Bool {
        guard snapshot != nil else { return false }
        if let rawActivityId = snapshot?.copilotSessionId?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawActivityId.isEmpty {
            guard TerminalController.isSafeSessionId(rawActivityId) else {
                return false
            }
            let validatedMarker = validatedCopilotSessionMarker(for: sessionId)
            guard validatedMarker == nil
                || validatedMarker?.caseInsensitiveCompare(rawActivityId) == .orderedSame else {
                return false
            }
        }
        return true
    }

    /// The request a snapshot's foreground turn belongs to.
    nonisolated static func runningRequestIdentity(_ snapshot: AgentActivitySnapshot?) -> String? {
        guard let snapshot,
              snapshot.foregroundTurnActive,
              !snapshot.reportsTerminalDisconnect,
              let epoch = snapshot.conversationEpoch?.trimmingCharacters(in: .whitespacesAndNewlines),
              !epoch.isEmpty else {
            return nil
        }
        return "\(epoch):\(snapshot.idleGeneration)"
    }

    private func loadTranscriptStartingPrompt(sessionId: String) -> String? {
        guard let revision = currentTranscriptStartingPromptRevision(sessionId: sessionId) else {
            return nil
        }
        if checkedTranscriptStartingPromptRevisions[sessionId] == revision {
            return nil
        }
        let loaded = loadTranscriptSnapshotForStartingPrompt(sessionId: sessionId)
        guard loaded.settled else { return nil }
        checkedTranscriptStartingPromptRevisions[sessionId] = revision
        guard let snapshot = loaded.snapshot,
              (snapshot.droppedTurns ?? []).isEmpty,
              snapshot.turns.count < TranscriptSnapshot.maximumRemoteTurnLimit else {
            return nil
        }
        if let foregroundTurn = snapshot.turns.first(where: {
            $0.kind == "foreground"
                && !$0.userContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            return foregroundTurn.userContent
        }
        return nil
    }

    private func currentTranscriptStartingPromptRevision(sessionId: String) -> String? {
        let primarySealedPath = Paths.transcriptSnapshotPath(sessionId: sessionId)
        let fallbackSealedPath = agentActivityDirectory
            .appendingPathComponent("\(sessionId).transcript.json").path
        let fm = FileManager.default
        guard fm.fileExists(atPath: primarySealedPath) || fm.fileExists(atPath: fallbackSealedPath) else {
            return nil
        }
        let baseRevision = TranscriptController.remoteRevision(sessionId: sessionId).generation
        guard agentActivityDirectory.standardizedFileURL != Paths.sessionsDir.standardizedFileURL else {
            return baseRevision
        }
        let suffixes = [
            "transcript.json",
            "transcript-live.json",
            "transcript-owner.json",
        ]
        let customRevision = suffixes.map { suffix -> String in
            let path = agentActivityDirectory.appendingPathComponent("\(sessionId).\(suffix)").path
            guard let attrs = try? fm.attributesOfItem(atPath: path) else { return "missing" }
            let sig = FileSignature(attributes: attrs)
            return "\(sig.fileNumber):\(sig.size):\(sig.modifiedAt)"
        }.joined(separator: "|")
        return "\(baseRevision)||\(customRevision)"
    }

    private func loadTranscriptSnapshotForStartingPrompt(
        sessionId: String
    ) -> (snapshot: TranscriptSnapshot?, settled: Bool) {
        let primarySealedPath = Paths.transcriptSnapshotPath(sessionId: sessionId)
        if FileManager.default.fileExists(atPath: primarySealedPath) {
            guard let settled = TranscriptController.loadRemoteSnapshotIfSettled(sessionId: sessionId) else {
                return (nil, false)
            }
            if !settled.copilotSessionId.isEmpty {
                return (settled, true)
            }
        }
        guard agentActivityDirectory.standardizedFileURL != Paths.sessionsDir.standardizedFileURL else {
            return (nil, true)
        }
        let sealedURL = agentActivityDirectory.appendingPathComponent("\(sessionId).transcript.json")
        let liveURL = agentActivityDirectory.appendingPathComponent("\(sessionId).transcript-live.json")
        let liveData = try? Data(contentsOf: liveURL)
        guard let sealedData = try? Data(contentsOf: sealedURL),
              let snapshot = TranscriptFiles.snapshot(
                  sealed: sealedData,
                  live: liveData,
                  decoder: Self.transcriptStartingPromptDecoder()
              ),
              !snapshot.copilotSessionId.isEmpty else {
            return (nil, true)
        }
        return (snapshot, true)
    }

    private nonisolated static func transcriptStartingPromptDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let plain = Date.ISO8601FormatStyle()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = try? fractional.parse(value) { return date }
            if let date = try? plain.parse(value) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 timestamp: \(value)"
            )
        }
        return decoder
    }

    func copyStartingPrompt(for sessionId: String) {
        guard let prompt = startingPrompt(for: sessionId) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
    }

    func presentStartingPrompt(for sessionId: String) {
        guard let prompt = startingPrompt(for: sessionId) else { return }
        let alert = NSAlert()
        alert.messageText = "Starting Prompt"
        alert.informativeText = locateIndex(sessionId).map { projects[$0.p].sessions[$0.s].title } ?? ""

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 440, height: 180))
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        textView.string = prompt
        textView.setAccessibilityLabel("Starting prompt")

        let scrollView = NSScrollView(frame: textView.frame)
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.documentView = textView

        alert.accessoryView = scrollView
        alert.addButton(withTitle: "Copy Starting Prompt")
        alert.addButton(withTitle: "Done")
        if alertPresenter(alert) == .alertFirstButtonReturn {
            copyStartingPrompt(for: sessionId)
        }
    }

    func addAdversarialReviewSessionInteractive(
        toProjectId pid: String,
        hostId: String? = nil
    ) {
        do {
            _ = try copilotSessionExecutable(toProjectId: pid, hostId: hostId)
        } catch {
            presentAlert(
                title: "Copilot Is Unavailable",
                message: error.localizedDescription
            )
            return
        }
        var initialText = ""
        while let input = promptForText(
            title: "Review Pull Request",
            message: "Paste a GitHub pull request URL. Copilot will start a local adversarial review.",
            confirmTitle: "Review",
            initialText: initialText,
            transform: PullRequestReviewTarget.withoutFragment
        ) {
            if addAdversarialReviewSession(
                toProjectId: pid,
                pullRequestURL: input,
                hostId: hostId
            ) != nil {
                return
            }
            initialText = input
            presentAlert(
                title: "Invalid Pull Request URL",
                message: "Use an HTTPS github.com URL such as https://github.com/owner/repo/pull/123."
            )
        }
    }

    @discardableResult
    func addAdversarialReviewSession(
        toProjectId pid: String,
        pullRequestURL: String,
        hostId: String? = nil
    ) -> String? {
        guard let pi = projectIndex(pid),
              let target = PullRequestReviewTarget.parse(pullRequestURL),
              let resolvedHost = resolvedRemoteHost(
                  hostId: hostId,
                  projectDefaultHostId: projects[pi].defaultHostId
              ),
              let copilotExecutable = try? copilotSessionExecutable(toProjectId: pid, hostId: resolvedHost.id) else {
            return nil
        }

        let cwd = defaultCwd(forProjectIndex: pi, targetHost: resolvedHost)
        let sessionHostId = resolvedHost.isLocal ? nil : resolvedHost.id
        let prompt = pullRequestReviewPrompt(for: target)
        let session = Session(
            title: target.title,
            cwd: cwd,
            hostId: sessionHostId,
            pullRequestKeys: RemotePullRequestsContract
                .canonicalKey("\(target.owner)/\(target.repository)#\(target.number)")
                .map { [$0] },
            startingPrompt: prompt
        )
        projects[pi].sessions.append(session)
        projects[pi].selectedSessionId = session.id
        launchSession(
            session.id,
            executable: copilotExecutable,
            initialPrompt: prompt
        )
        refreshSelectedTranscriptController()
        save()
        return session.id
    }

    func launchSession(
        _ sessionId: String,
        executable: String?,
        initialPrompt: String?,
        resumeRecordedSession: Bool = true,
        resumeCopilotSessionId: String? = nil,
        model: RemoteModelSelection? = nil,
        autopilot: Bool = false
    ) {
        if let remoteSessionLauncher {
            remoteSessionLauncher(sessionId, executable, initialPrompt)
            if let resumeCopilotSessionId { capturedResumeLaunches[sessionId] = resumeCopilotSessionId }
            if let model { capturedLaunchModels[sessionId] = model }
            if autopilot { capturedAutopilotLaunches.insert(sessionId) }
        } else {
            controller(
                for: sessionId,
                resumeRecordedSession: resumeRecordedSession,
                copilotExecutable: executable,
                launchCopilotInitialPrompt: initialPrompt,
                launchCopilotModel: model,
                launchCopilotAutopilot: autopilot,
                resumeCopilotSessionId: resumeCopilotSessionId
            )
        }
    }

    nonisolated static func adversarialReviewPrompt(for target: PullRequestReviewTarget) -> String {
        PullRequestReviewPrompt.builtIn.prompt(for: target)
    }

    func pullRequestReviewPrompt(for target: PullRequestReviewTarget) -> String {
        PullRequestReviewPrompt.stored(in: defaults).prompt(for: target)
    }

    func configurePullRequestReviewPromptInteractive(
        present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) {
        guard let updated = PullRequestReviewPromptEditor.runModal(
            initialPrompt: PullRequestReviewPrompt.stored(in: defaults),
            present: present
        ) else {
            return
        }
        updated.save(to: defaults)
    }

    /// Edits the prompt template named `name`, or adds one when it is nil.
    func editPromptTemplateInteractive(
        named name: String?,
        present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) {
        var templates = PromptTemplates.load(from: defaults)
        let index = templates.firstIndex { $0.name == name }
        guard name == nil || index != nil else { return }
        let outcome = PromptTemplateEditor.runModal(
            editing: index.map { templates[$0] },
            problem: { PromptTemplates.problem(saving: $0, replacing: name, in: templates) },
            present: present
        )
        switch (outcome, index) {
        case (.saved(let template), let index?): templates[index] = template
        case (.saved(let template), nil): templates.append(template)
        case (.deleted, let index?): templates.remove(at: index)
        default: return
        }
        PromptTemplates.save(templates, to: defaults)
    }

    func presentAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        _ = runAlert(alert)
    }

    func runAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        alertPresenter(alert)
    }

    /// Where a new session should start: inherit the active pane's directory
    /// (kept fresh by OSC 7 when the shell emits it), else the project default,
    /// else the default startup folder (~/Repos).
    func defaultCwd(forProjectIndex pi: Int, targetHost: RemoteHostInfo? = nil) -> String {
        let project = projects[pi]
        let targetHostId = (targetHost?.isLocal == false) ? targetHost?.id : nil
        if let sid = project.selectedSessionId,
           let session = project.sessions.first(where: { $0.id == sid }),
           resolvedRemoteHost(for: session)?.id == targetHostId,
           !session.cwd.isEmpty {
            return session.cwd
        }
        if project.defaultHostId == targetHostId, !project.cwd.isEmpty {
            return project.cwd
        }
        if targetHostId != nil, let remoteDefault = targetHost?.defaultCwd, !remoteDefault.isEmpty {
            return remoteDefault
        }
        return Paths.defaultStartupDir
    }

    func addSessionToSelected() {
        guard let pid = selectedProjectId else { return }
        addCopilotSessionInteractive(toProjectId: pid)
    }

    func addPromptedSessionToSelected() {
        guard let pid = selectedProjectId else { return }
        addCopilotSessionInteractive(toProjectId: pid, withPrompt: true)
    }

    func addTerminalToSelected() {
        guard let pid = selectedProjectId else { return }
        addSession(toProjectId: pid)
    }

    func closeSession(projectId pid: String, sessionId sid: String) {
        closeSession(projectId: pid, sessionId: sid, terminateController: true)
    }

    private func closeSession(
        projectId pid: String,
        sessionId sid: String,
        terminateController: Bool
    ) {
        guard let pi = projectIndex(pid) else { return }
        let previousGlobalSelection = globalSelectedSessionId
        if terminateController {
            controllers[sid]?.terminate()
        }
        controllers[sid] = nil
        sessionPromptComposers.removeValue(forKey: sid)?.clearAttachments(force: true)
        sessionWorkingModels.removeValue(forKey: sid)?.update(nil)
        localQuestionOperations = localQuestionOperations.filter { !$0.key.hasPrefix("\(sid):") }
        if selectedTranscriptController?.sessionId == sid {
            selectedTranscriptController = nil
        }
        transcriptOpenSessions.remove(sid)
        defaultViewAppliedSessions.remove(sid)
        backgroundAgentsSuppressed.remove(sid)
        completionPending.remove(sid)
        completionSummaryContexts[sid] = nil
        permissionNotificationTokens[sid] = nil
        elicitationNotificationTokens[sid] = nil
        remoteOpenSessions[sid] = nil
        verifiedCopilotOwners[sid] = nil
        foregroundIdleGenerationBaselines.removeValue(forKey: sid)
        checkedTranscriptStartingPromptSessions.remove(sid)
        checkedTranscriptStartingPromptRevisions.removeValue(forKey: sid)
        let wasSelected = projects[pi].selectedSessionId == sid
        let previousVisibleIds = projects[pi]
            .sessionDisplayItems(expandedParentIds: expandedParentSessionIds)
            .map(\.id)
        projects[pi].normalizeParentSessions(removingParentId: sid)
        projects[pi].sessions.removeAll { $0.id == sid }
        expandedParentSessionIds.remove(sid)
        if locateIndex(sid) == nil {
            remoteControlDeliveryLedger.removeClosedSession(sid)
            dismissQuestionNotifications(sessionId: sid)
        }
        if wasSelected {
            if projects[pi].sessions.isEmpty {
                projects[pi].selectedSessionId = nil
            } else if let visibleIndex = previousVisibleIds.firstIndex(of: sid), visibleIndex > 0 {
                projects[pi].selectedSessionId = previousVisibleIds[visibleIndex - 1]
            } else {
                // Select the tab to the left of the one just closed (or the new
                // leftmost if the closed tab was first), rather than jumping to
                // the first tab.
                projects[pi].selectedSessionId = projects[pi]
                    .sessionDisplayItems(expandedParentIds: expandedParentSessionIds)
                    .first?.id
            }
        }
        clearManualMarkIfShown(replacing: previousGlobalSelection)
        refreshSelectedTranscriptController()
        updateDockBadge()
        save()
    }

    func closeSelectedSession() {
        guard let pid = selectedProjectId, let pi = projectIndex(pid),
              let sid = projects[pi].selectedSessionId else { return }
        requestCloseSession(projectId: pid, sessionId: sid)
    }

    /// User-facing ending uses reported activity; automation retains the raw close path.
    func requestCloseSession(projectId pid: String, sessionId sid: String) {
        guard let pi = projectIndex(pid),
              let session = projects[pi].sessions.first(where: { $0.id == sid }) else { return }
        if session.requiresEndConfirmation {
            guard confirmEnding(
                title: "End session \"\(session.title)\"?",
                message: "This session has active or pending work. Ending it stops its processes and removes its tab. It will not resume when the app restarts. Project files are not deleted.",
                action: "End Session"
            ) else { return }
        }
        if !destroySession(projectId: pid, sessionId: sid) {
            presentAlert(
                title: "Could Not End Session",
                message: "The session may have changed or its state could not be saved. Review it before trying again."
            )
        }
    }

    private func confirmEnding(title: String, message: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        let cancel = alert.addButton(withTitle: "Cancel")
        let end = alert.addButton(withTitle: action)
        cancel.keyEquivalent = "\u{1b}"
        end.keyEquivalent = ""
        end.hasDestructiveAction = true
        alert.window.initialFirstResponder = cancel
        return alertPresenter(alert) == .alertSecondButtonReturn
    }

    /// Permanently end a session: ask Copilot to exit through its own TUI, retain
    /// the existing forced dtach teardown as a bounded fallback, and remove the
    /// tab from the model immediately.
    func destroySession(projectId pid: String, sessionId sid: String) -> Bool {
        guard let pi = projectIndex(pid),
              let si = projects[pi].sessions.firstIndex(where: { $0.id == sid }),
              acceptSessionCloses(sessionIds: [sid]) else { return false }
        recordRecentlyClosedSession(
            projectId: pid,
            sessionIndex: si,
            session: projects[pi].sessions[si]
        )
        let controller = controllers[sid]
        controller?.terminalView.kittyImageCapture.disablePersistence()
        scheduleSessionDestroy(
            sessions: [(id: sid, controller: controller)]
        )
        closeSession(
            projectId: pid,
            sessionId: sid,
            terminateController: Paths.dtachExecutable != nil
        )
        return true
    }

    var canReopenClosedSession: Bool {
        let projectIds = Set(projects.map(\.id))
        return recentlyClosedSessions.contains { projectIds.contains($0.projectId) }
    }

    var recentlyClosedSessionItems: [RemoteRecentlyClosedSession] {
        let projectsById = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        return recentlyClosedSessions.reversed().compactMap { entry in
            guard let project = projectsById[entry.projectId] else { return nil }
            let remoteHost = entry.hostId != nil
                ? resolvedRemoteHost(hostId: entry.hostId, projectDefaultHostId: nil)
                : nil
            return RemoteRecentlyClosedSession(
                id: entry.originalSessionId,
                projectId: entry.projectId,
                projectName: project.name,
                title: entry.title,
                hostId: remoteHost?.id ?? entry.hostId,
                hostDisplayName: remoteHost?.displayName ?? entry.hostId,
                isCopilotSession: entry.copilotSessionId != nil
            )
        }
    }

    func recentlyClosedSessionItems(forProjectId projectId: String) -> [RemoteRecentlyClosedSession] {
        recentlyClosedSessionItems.filter { $0.projectId == projectId }
    }

    private func recordRecentlyClosedSession(
        projectId: String,
        sessionIndex: Int,
        session: Session
    ) {
        guard recentlyClosedSessions.last?.originalSessionId != session.id else { return }
        let resolvedStartingPrompt = startingPrompt(for: session.id) ?? session.startingPrompt
        let entry = RecentlyClosedSession(
            originalSessionId: session.id,
            projectId: projectId,
            sessionIndex: sessionIndex,
            title: session.title,
            cwd: session.cwd,
            hostId: session.hostId,
            pullRequestKeys: session.pullRequestKeys,
            pullRequestsAreSet: session.pullRequestsAreSet,
            answersChildQuestions: session.answersChildQuestions,
            parentSessionId: session.parentSessionId,
            copilotSessionId: resolvedCopilotSessionId(for: session),
            startingPrompt: resolvedStartingPrompt,
            muted: session.muted
        )
        recentlyClosedSessions.append(entry)
        if recentlyClosedSessions.count > Self.maxRecentlyClosedSessions {
            recentlyClosedSessions.removeFirst(
                recentlyClosedSessions.count - Self.maxRecentlyClosedSessions
            )
        }
    }

    func validatedCopilotSessionMarker(for sessionId: String) -> String? {
        guard let marker = resumeMarkerValue(sessionId: sessionId, suffix: "copilot-session"),
              TerminalController.isSafeSessionId(marker) else { return nil }
        return marker
    }

    private func resolvedCopilotSessionId(for session: Session) -> String? {
        let sid = session.id
        let validatedMarker = validatedCopilotSessionMarker(for: sid)
        if let rawActivityId = session.agentActivity?.copilotSessionId?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           TerminalController.isSafeSessionId(rawActivityId),
           validatedMarker == nil || validatedMarker?.caseInsensitiveCompare(rawActivityId) == .orderedSame {
            return rawActivityId
        }
        if let validatedMarker { return validatedMarker }
        if let captured = capturedResumeLaunches[sid]?.trimmingCharacters(in: .whitespacesAndNewlines),
           TerminalController.isSafeSessionId(captured) {
            return captured
        }
        return nil
    }

    @discardableResult
    func reopenClosedSession(inProjectId projectId: String) -> String? {
        guard let latest = recentlyClosedSessionItems(forProjectId: projectId).first else {
            return nil
        }
        return reopenClosedSession(id: latest.id)
    }

    @discardableResult
    func reopenClosedSession(id originalSessionId: String? = nil) -> String? {
        guard !isTerminating && !didFailToLoadWorkspaceState else { return nil }
        let targetId = (originalSessionId?.isEmpty == true
            || originalSessionId == RemoteReopenSessionContract.latestSessionToken)
            ? nil : originalSessionId
        let validProjectIds = Set(projects.map(\.id))
        if recentlyClosedSessions.contains(where: { !validProjectIds.contains($0.projectId) }) {
            recentlyClosedSessions.removeAll { !validProjectIds.contains($0.projectId) }
        }
        guard let index = recentlyClosedSessions.lastIndex(where: {
            targetId == nil || $0.originalSessionId == targetId
        }) else {
            return nil
        }
        var entry = recentlyClosedSessions.remove(at: index)
        guard let pi = projectIndex(entry.projectId) else {
            return nil
        }
        if pendingSessionDestroys[entry.originalSessionId] != nil {
            completePendingSessionDestroyImmediately(entry.originalSessionId)
        }
        if let cid = entry.copilotSessionId,
           let existingId = tabHoldingCopilotSession(cid.lowercased(), now: Date()),
           let loc = locateIndex(existingId) {
            if projects[loc.p].sessions[loc.s].startingPrompt == nil,
               let prompt = entry.startingPrompt, !prompt.isEmpty {
                projects[loc.p].sessions[loc.s].startingPrompt = prompt
                save()
            }
            show(projectId: projects[loc.p].id, sessionId: existingId)
            save()
            return existingId
        }
        for j in index..<recentlyClosedSessions.count
            where recentlyClosedSessions[j].projectId == entry.projectId {
            if recentlyClosedSessions[j].sessionIndex < entry.sessionIndex {
                entry.sessionIndex -= 1
            } else {
                recentlyClosedSessions[j].sessionIndex += 1
            }
        }
        let validParentId = entry.parentSessionId.flatMap { parentId in
            projects[pi].sessions.contains(where: { $0.id == parentId && $0.parentSessionId == nil }) ? parentId : nil
        }
        var session = Session(
            id: UUID().uuidString,
            title: entry.title,
            cwd: entry.cwd,
            hostId: entry.hostId,
            creationFingerprint: entry.copilotSessionId.map {
                SessionCreationRecord.resumeFingerprint(
                    projectId: entry.projectId,
                    copilotSessionId: $0.lowercased()
                )
            },
            pullRequestKeys: entry.pullRequestKeys,
            verifiedPullRequestKeys: entry.pullRequestKeys,
            parentSessionId: validParentId,
            startingPrompt: entry.startingPrompt
        )
        session.pullRequestsAreSet = entry.pullRequestsAreSet
        session.answersChildQuestions = entry.answersChildQuestions
        session.muted = entry.muted
        let previousSessionId = globalSelectedSessionId
        let insertIndex = min(max(0, entry.sessionIndex), projects[pi].sessions.count)
        projects[pi].sessions.insert(session, at: insertIndex)
        selectedProjectId = entry.projectId
        projects[pi].selectedSessionId = session.id
        let executable = entry.copilotSessionId.flatMap { _ in
            try? copilotSessionExecutable(
                toProjectId: entry.projectId,
                hostId: entry.hostId ?? RemoteHostInfo.localId
            )
        }
        launchSession(
            session.id,
            executable: executable,
            initialPrompt: nil,
            resumeRecordedSession: false,
            resumeCopilotSessionId: entry.copilotSessionId
        )
        if let cid = entry.copilotSessionId {
            pullRequestsResumeLaunches[cid.lowercased()] = (session.id, Date())
        }
        refreshSelectedTranscriptController()
        updateDockBadge()
        save()
        focusSelectedSession(replacing: previousSessionId)
        return session.id
    }

    private func completePendingSessionDestroyImmediately(_ sessionId: String) {
        guard let pending = pendingSessionDestroys.removeValue(forKey: sessionId) else { return }
        pending.task.cancel()
        forcedSessionDestroyer([sessionId])
        if Paths.dtachExecutable == nil {
            pending.controller?.terminate()
        }
        finishPersistedSessionCloses()
    }

    private func tabHoldingCopilotSession(_ copilotId: String, now: Date) -> String? {
        let sessions = projects.flatMap(\.sessions).map(\.id)
        if let marked = sessions.first(where: { validatedCopilotSessionMarker(for: $0)?.lowercased() == copilotId }) {
            return marked
        }
        let resuming = copilotResumeSessions?(copilotId)
            ?? ProcessTree.sessionsResuming(copilotSessionId: copilotId, in: ProcessTree.snapshot())
        if let starting = sessions.first(where: resuming.contains) { return starting }
        if let launch = pullRequestsResumeLaunches[copilotId], locateIndex(launch.sessionId) != nil,
           now.timeIntervalSince(launch.launchedAt) < Self.pullRequestsResumeStartupGrace {
            return launch.sessionId
        }
        return nil
    }

    private func acceptSessionCloses(sessionIds: [String], projectIds: [String] = []) -> Bool {
        guard stateLoadFailure == nil else { return false }
        do {
            try stateSaveQueue.sync {
                try stateRepository.acceptCloses(sessionIds: sessionIds, projectIds: projectIds)
            }
            return true
        } catch {
            NSLog("copilot-projects: could not accept session close: \(error)")
            return false
        }
    }

    private func finishPersistedSessionCloses() {
        guard pendingSessionDestroys.isEmpty, stateLoadFailure == nil else { return }
        let state = PersistedState(projects: projects, selectedProjectId: selectedProjectId)
        do {
            let didSave = try stateSaveQueue.sync {
                try stateRepository.finishCloses(state)
            }
            if didSave {
                saveWork?.cancel()
                saveWork = nil
            }
        } catch {
            NSLog("copilot-projects: retaining interrupted session closes: \(error)")
        }
    }

    private func scheduleSessionDestroy(
        sessions: [(id: String, controller: TerminalController?)]
    ) {
        guard !sessions.isEmpty else { return }
        let sessionIds = sessions.map(\.id)
        let cleanup = gracefulSessionDestroyer(
            sessionIds,
            kittyImageDiskStore
        )
        for session in sessions {
            pendingSessionDestroys[session.id] = PendingSessionDestroy(
                task: cleanup,
                controller: Paths.dtachExecutable == nil
                    ? session.controller
                    : nil
            )
        }
        Task { @MainActor [weak self] in
            await cleanup.value
            for sessionId in sessionIds {
                self?.completeSessionDestroy(sessionId)
            }
        }
    }

    private func completeSessionDestroy(_ sessionId: String) {
        guard let pending = pendingSessionDestroys.removeValue(
            forKey: sessionId
        ) else {
            return
        }
        if Paths.dtachExecutable == nil {
            pending.controller?.terminate()
        }
        finishPersistedSessionCloses()
    }

    /// Detach (don't destroy) every live terminal — used on app quit so dtach
    /// masters survive and sessions resume on next launch.
    func detachAllClients() {
        for controller in controllers.values {
            controller.terminate()
        }
        controllers.removeAll()
    }

    func detachAllClientsAndDrain(closeTimeout: Duration = .seconds(2)) async {
        // Independent of the destroy tasks: cancellation does not guarantee an
        // awaited task/continuation will finish. Poll the main-actor ledger, not
        // the tasks themselves, so quit can enforce its own deadline.
        let closeDeadline = ContinuousClock.now.advanced(by: closeTimeout)
        let activeControllers = Array(controllers.values)
        for controller in activeControllers {
            controller.beginTerminationDrain()
        }
        for controller in activeControllers {
            await controller.finishTerminationDrain()
        }
        controllers.removeAll()
        if isPoweringOff {
            forcePendingSessionDestroys()
        } else {
            while !pendingSessionDestroys.isEmpty, ContinuousClock.now < closeDeadline {
                try? await ContinuousClock().sleep(
                    until: min(.now.advanced(by: .milliseconds(25)), closeDeadline))
            }
            forcePendingSessionDestroys()
        }
    }

    func flushKittyImagePersistence() async {
        await kittyImageDiskStore.flush()
    }

    func beginTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        powerOffProtectionGeneration += 1
        livenessTimer?.invalidate()
        agentActivityTimer?.invalidate()
        hostHealthTimer?.invalidate()
        hostHealthTimer = nil
        hostHealthGeneration += 1
        hostHealthRefreshQueued = false
        hostHealthRefreshTask?.cancel()
        hostHealthRefreshTask = nil
        agentActivitySource?.cancel()
        agentActivitySource = nil
        agentActivityRefreshGeneration += 1
        integration?.stop()
    }

    func forcePendingSessionDestroys() {
        let pending = pendingSessionDestroys
        pendingSessionDestroys.removeAll()
        for destroy in pending.values {
            destroy.task.cancel()
        }
        forcedSessionDestroyer(Array(pending.keys))
        if Paths.dtachExecutable == nil {
            for destroy in pending.values {
                destroy.controller?.terminate()
            }
        }
        finishPersistedSessionCloses()
    }

    func finishInterruptedSessionDestroys() {
        guard stateLoadFailure == nil else { return }
        do {
            let intent = try stateRepository.pendingCloses()
            let state = try stateRepository.normalized(intent.applying(
                to: PersistedState(projects: projects, selectedProjectId: selectedProjectId)
            ))
            projects = state.projects
            selectedProjectId = state.selectedProjectId
            for sessionId in intent.sessionIds {
                _ = kittyImageDiskStore.tombstone(sessionId: sessionId)
            }
            forcedSessionDestroyer(Array(intent.sessionIds))
            finishPersistedSessionCloses()
            syncSessionNavigationHistory()
            if didLoadWorkspaceState {
                SessionArtifacts.removeLeakedFiles(
                    keeping: Set(projects.flatMap { $0.sessions.map(\.id) })
                        .union(intent.sessionIds),
                    sessionsDirectory: agentActivityDirectory
                )
            }
        } catch {
            let message = "Could not recover session closes (intent: \(stateRepository.closeIntentPath.path)): \(error)"
            stateLoadFailure = message
            NSLog("copilot-projects: \(message)")
        }
    }

    func prepareForSystemPowerOff(protectionInterval: TimeInterval = 300) {
        isPoweringOff = true
        powerOffProtectionGeneration += 1
        let generation = powerOffProtectionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + protectionInterval) { [weak self] in
            guard let self,
                  !self.isTerminating,
                  self.powerOffProtectionGeneration == generation else { return }
            self.isPoweringOff = false
        }
    }

    func startIntegration() {
        if stateRepository.path.standardizedFileURL == Paths.statePath.standardizedFileURL
            || hostHealthProvider != nil {
            startHostHealthMonitoring()
        }
        integration?.start()
    }

    func startHostHealthMonitoring(interval: TimeInterval = 30) {
        hostHealthTimer?.invalidate()
        refreshHostHealth()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshHostHealth()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hostHealthTimer = timer
    }

    func applySessionMemoryUsage(_ memoryBySessionId: [String: Int64]) {
        guard !projects.isEmpty else { return }
        var nextProjects = projects
        var changed = false
        for pi in nextProjects.indices {
            for si in nextProjects[pi].sessions.indices {
                let sid = nextProjects[pi].sessions[si].id
                let nextValue = ProcessTree.quantizeSessionMemoryBytes(memoryBySessionId[sid])
                if nextProjects[pi].sessions[si].memoryUsageBytes != nextValue {
                    nextProjects[pi].sessions[si].memoryUsageBytes = nextValue
                    changed = true
                }
            }
        }
        if changed {
            projects = nextProjects
        }
    }

    func refreshHostHealth(now: Date = Date()) {
        guard !isTerminating else { return }
        if let sessionMemoryProvider {
            applySessionMemoryUsage(sessionMemoryProvider())
        }
        if let hostHealthProvider {
            hostHealthGeneration += 1
            hostHealthRefreshQueued = false
            hostHealthRefreshTask?.cancel()
            hostHealthRefreshTask = nil
            takeHostHealth(hostHealthProvider(), measuredAt: now)
            return
        }
        guard hostHealthRefreshTask == nil else {
            hostHealthRefreshQueued = true
            return
        }
        let hosts = availableHosts
        let targetHosts = hosts.isEmpty ? [RemoteHostInfo.local] : hosts
        let monitor = hostHealthMonitor
        let generation = hostHealthGeneration
        let sessionsDir = resumeMarkerDirectory
        let shouldSampleSessionMemory = sessionMemoryProvider == nil
        let activeDirectRoots: [String: pid_t] = shouldSampleSessionMemory
            ? Dictionary(uniqueKeysWithValues: controllers.compactMap { sid, ctrl in
                ctrl.shellPID > 0 ? (sid, ctrl.shellPID) : nil
            })
            : [:]
        hostHealthRefreshTask = Task { @MainActor [weak self] in
            async let sampledHealth = monitor.sampleAll(hosts: targetHosts)
            let sampledMemory: [String: Int64]? = shouldSampleSessionMemory
                ? await Task.detached(priority: .utility) {
                    let snap = ProcessTree.snapshot(maxAge: .zero)
                    return ProcessTree.sessionMemoryUsageBytes(
                        in: snap,
                        additionalRootPIDsBySession: activeDirectRoots,
                        sessionsDirectory: sessionsDir
                    )
                }.value
                : nil
            let sampled = await sampledHealth
            guard let self else { return }
            self.hostHealthRefreshTask = nil
            guard !Task.isCancelled,
                  !self.isTerminating,
                  self.hostHealthGeneration == generation else {
                return
            }
            self.takeHostHealth(sampled, measuredAt: now)
            if let sampledMemory, self.sessionMemoryProvider == nil {
                let localSessionIds = Set(self.projects.flatMap(\.sessions)
                    .filter { self.resolvedRemoteHost(for: $0) == nil }
                    .map(\.id))
                self.applySessionMemoryUsage(sampledMemory.filter {
                    localSessionIds.contains($0.key)
                })
            }
            if self.hostHealthRefreshQueued {
                self.hostHealthRefreshQueued = false
                self.refreshHostHealth()
            }
        }
    }

    /// Takes what the pass that began at `measuredAt` measured: the time moves when the measurement is the same.
    private func takeHostHealth(_ measured: [RemoteHostHealth], measuredAt: Date) {
        if hostHealth != measured { hostHealth = measured }
        hostHealthMeasuredAt = measuredAt
    }

    func refreshHostHealthNow(now: Date = Date()) async {
        guard !isTerminating else { return }
        refreshHostHealth(now: now)
        while let task = hostHealthRefreshTask {
            await task.value
        }
    }

    /// Fleet roll-ups across every project, for the title-bar status line.
    var totalRunning: Int { projects.reduce(0) { $0 + $1.runningCount } }
    var totalWaiting: Int { projects.reduce(0) { $0 + $1.waitingCount } }
    var totalFailed: Int { projects.reduce(0) { $0 + $1.failedCount } }
    var totalBackgroundWork: Int {
        projects.reduce(0) { $0 + $1.backgroundWorkCount }
    }
    var totalScheduled: Int {
        projects.reduce(0) { $0 + $1.scheduledCount }
    }
    var totalReady: Int {
        projects.reduce(0) { $0 + $1.sessions.filter { $0.finishedUnseen }.count }
    }

    var totalAsks: Int { projects.reduce(0) { $0 + $1.askingCount } }

    var hasAttentionSessions: Bool {
        projects.contains { $0.sessions.contains { $0.attention != nil } }
    }

    func requestCloseProject(_ pid: String) {
        guard let pi = projectIndex(pid) else { return }
        let project = projects[pi]
        let approvedIDs = Set(project.sessions.map(\.id))
        let activeCount = project.sessions.filter(\.requiresEndConfirmation).count
        if project.sessions.count > 1 || activeCount > 0 {
            let names = project.sessions.prefix(5).map(\.title).joined(separator: ", ")
            let remainder = project.sessions.count > 5
                ? " and \(project.sessions.count - 5) more" : ""
            let scope = project.sessions.count == 1
                ? "This ends 1 session" : "This ends all \(project.sessions.count) sessions"
            let activity = activeCount == 1
                ? " One session has active or pending work."
                : activeCount > 1 ? " \(activeCount) sessions have active or pending work." : ""
            guard confirmEnding(
                title: "End project \"\(project.name)\"?",
                message: "\(scope): \(names)\(remainder).\(activity)\n\nAll affected processes stop and the project is removed from the sidebar. Ended sessions will not resume when the app restarts. Project files are not deleted.",
                action: "End Project"
            ) else { return }
            guard let current = projectIndex(pid) else { return }
            guard Set(projects[current].sessions.map(\.id)).isSubset(of: approvedIDs) else {
                presentAlert(
                    title: "Project Sessions Changed",
                    message: "A session was added to this project while confirmation was open. Nothing was ended. Review the project before trying again."
                )
                return
            }
        }
        if !closeProject(pid) {
            presentAlert(
                title: "Could Not End Project",
                message: "The end request could not be saved. The project has been left open."
            )
        }
    }

    /// False, with nothing ended, when the end could not be saved.
    @discardableResult
    func closeProject(_ pid: String) -> Bool {
        guard let pi = projectIndex(pid) else { return false }
        let previousGlobalSelection = globalSelectedSessionId
        guard acceptSessionCloses(
            sessionIds: projects[pi].sessions.map(\.id),
            projectIds: [pid]
        ) else { return false }
        let usesDtach = Paths.dtachExecutable != nil
        let sessions = projects[pi].sessions.map { session in
            (id: session.id, controller: controllers[session.id])
        }
        for session in sessions {
            session.controller?.terminalView.kittyImageCapture.disablePersistence()
        }
        scheduleSessionDestroy(sessions: sessions)
        for session in sessions {
            if usesDtach {
                session.controller?.terminate()
            }
            controllers[session.id] = nil
            sessionPromptComposers.removeValue(forKey: session.id)?.clearAttachments(force: true)
            sessionWorkingModels.removeValue(forKey: session.id)?.update(nil)
            if selectedTranscriptController?.sessionId == session.id {
                selectedTranscriptController = nil
            }
            transcriptOpenSessions.remove(session.id)
            defaultViewAppliedSessions.remove(session.id)
            backgroundAgentsSuppressed.remove(session.id)
            completionPending.remove(session.id)
            completionSummaryContexts[session.id] = nil
            foregroundIdleGenerationBaselines.removeValue(forKey: session.id)
        }
        let closedSessionIds = projects[pi].sessions.map(\.id)
        projects.remove(at: pi)
        recentlyClosedSessions.removeAll { $0.projectId == pid }
        for sessionId in closedSessionIds where locateIndex(sessionId) == nil {
            remoteControlDeliveryLedger.removeClosedSession(sessionId)
            dismissQuestionNotifications(sessionId: sessionId)
        }
        if selectedProjectId == pid {
            selectedProjectId = projects.first?.id
            if let sid = currentSelectedSessionId { controller(for: sid) }
        }
        clearManualMarkIfShown(replacing: previousGlobalSelection)
        refreshSelectedTranscriptController()
        updateDockBadge()
        save()
        finishPersistedSessionCloses()
        return true
    }

    func renameProject(_ pid: String, name: String) {
        guard let pi = projectIndex(pid) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        projects[pi].name = trimmed
        save()
    }

    func renameProjectInteractive(_ pid: String) {
        guard let pi = projectIndex(pid) else { return }
        guard let name = promptForText(
            title: "Rename Project",
            message: "Enter a new name for this project.",
            confirmTitle: "Rename",
            initialText: projects[pi].name
        ) else { return }
        renameProject(pid, name: name)
    }

    /// Asks for a name, as a project's Rename does, and has Copilot rename the session to it.
    func renameSessionInteractive(_ sessionId: String) async {
        guard let name = await onRunLoop({ self.promptForText(
            title: "Rename Session", message: "Enter a new name for this session.",
            confirmTitle: "Rename", initialText: ""
        ) }) else { return }
        let result = await renameSession(sessionId, to: name)
        if result.state != .applied, let reason = result.message {
            await onRunLoop { self.presentAlert(title: "Couldn't Rename Session", message: reason) }
        }
    }

    func selectProject(_ id: String?) {
        let previousSessionId = globalSelectedSessionId
        selectedProjectId = id
        if let id, let pi = projectIndex(id) {
            for i in projects[pi].sessions.indices {
                projects[pi].sessions[i].hasUnread = false
            }
            // Only the project's visible (selected) tab counts as "seen" — leave the
            // other tabs' finished flags so the dot still nudges you to them.
            if let sid = projects[pi].selectedSessionId,
               let si = projects[pi].sessions.firstIndex(where: { $0.id == sid }) {
                projects[pi].sessions[si].finishedUnseen = false
                projects[pi].sessions[si].markedUnread = false
            }
            for session in projects[pi].sessions {
                controller(for: session.id)
            }
        }
        refreshSelectedTranscriptController()
        updateDockBadge()
        save()
        focusSelectedSession(replacing: previousSessionId)
    }

    func selectSession(projectId pid: String, sessionId sid: String) {
        guard let pi = projectIndex(pid) else { return }
        let previousSessionId = globalSelectedSessionId
        if let si = projects[pi].sessions.firstIndex(where: { $0.id == sid }) {
            projects[pi].sessions[si].hasUnread = false
            projects[pi].sessions[si].finishedUnseen = false
            projects[pi].sessions[si].markedUnread = false
        }
        projects[pi].selectedSessionId = sid
        controller(for: sid)
        refreshSelectedTranscriptController()
        updateDockBadge()
        save()
        focusSelectedSession(replacing: previousSessionId)
    }

    func selectSessionByIndex(_ index: Int) {
        guard let pid = selectedProjectId, let pi = projectIndex(pid) else { return }
        let visible = projects[pi].sessionDisplayItems(expandedParentIds: expandedParentSessionIds)
        guard index >= 0, index < visible.count else { return }
        selectSession(projectId: pid, sessionId: visible[index].session.id)
    }

    func selectProjectByIndex(_ index: Int) {
        guard index >= 0, index < projects.count else { return }
        selectProject(projects[index].id)
    }

    /// Reorder projects (drag-and-drop in the sidebar).
    func moveProjects(fromOffsets source: IndexSet, toOffset destination: Int) {
        projects.move(fromOffsets: source, toOffset: destination)
        save()
    }

    /// Reorder session tabs within a project (drag-and-drop in the tab bar).
    /// Inserts the dragged session immediately before `beforeId`, or at the end
    /// when `beforeId` is nil. Top-level sessions reorder among top-level
    /// sessions; child sessions reorder among siblings under the same parent.
    /// False, with nothing moved, when there is no such session or `beforeId` isn't a sibling of it.
    @discardableResult
    func moveSession(projectId: String, draggedId: String, beforeId: String?) -> Bool {
        guard let pi = projectIndex(projectId) else { return false }
        if let beforeId {
            let effectiveParents = projects[pi].effectiveParentSessionIdsBySessionId()
            guard effectiveParents[draggedId] == effectiveParents[beforeId] else { return false }
        }
        var sessions = projects[pi].sessions
        guard let from = sessions.firstIndex(where: { $0.id == draggedId }) else { return false }
        let item = sessions.remove(at: from)
        if let beforeId {
            guard let to = sessions.firstIndex(where: { $0.id == beforeId }) else { return false }
            sessions.insert(item, at: to)
        } else {
            sessions.append(item)
        }
        projects[pi].sessions = sessions
        save()
        return true
    }

    /// Move a session into another project by dragging its tab onto a project row
    /// in the sidebar. The live terminal is preserved — controllers are keyed by
    /// session id, so the agent keeps running and only the owning project changes
    /// (status/notification/focus routing all resolve by session id). No-op when
    /// dropped on the project the session already belongs to.
    @discardableResult
    func moveSession(
        toProjectId targetPid: String,
        draggedId sid: String,
        selectInTarget: Bool = true
    ) -> Bool {
        guard let tpi = projectIndex(targetPid), let from = locateIndex(sid),
              projects[from.p].id != targetPid else { return false }

        let previousGlobalSelection = globalSelectedSessionId
        let targetWasEmpty = projects[tpi].sessions.isEmpty
        let previousVisibleIds = projects[from.p]
            .sessionDisplayItems(expandedParentIds: expandedParentSessionIds)
            .map(\.id)
        withCoalescedProjectPublications {
            projects[from.p].normalizeParentSessions()
            var session = projects[from.p].sessions.remove(at: from.s)
            let children: [Session]
            if session.parentSessionId == nil {
                children = projects[from.p].sessions.filter { $0.parentSessionId == sid }
                if !children.isEmpty {
                    projects[from.p].sessions.removeAll { $0.parentSessionId == sid }
                } else {
                    expandedParentSessionIds.remove(sid)
                }
            } else {
                let previousParentId = session.parentSessionId
                session.parentSessionId = nil
                children = []
                expandedParentSessionIds.remove(sid)
                if let previousParentId,
                   !projects[from.p].sessions.contains(where: { $0.parentSessionId == previousParentId }) {
                    expandedParentSessionIds.remove(previousParentId)
                }
            }
            let movedIds = Set([sid] + children.map(\.id))
            // Keep the source project's selection sane (mirrors closeSession): fall back
            // to the tab left of the one that moved, or clear if it's now empty.
            if let selectedId = projects[from.p].selectedSessionId, movedIds.contains(selectedId) {
                if projects[from.p].sessions.isEmpty {
                    projects[from.p].selectedSessionId = nil
                } else if let visibleIndex = previousVisibleIds.firstIndex(of: selectedId),
                          let previousId = previousVisibleIds[..<visibleIndex].last(where: { !movedIds.contains($0) }) {
                    projects[from.p].selectedSessionId = previousId
                } else {
                    projects[from.p].selectedSessionId = projects[from.p]
                        .sessionDisplayItems(expandedParentIds: expandedParentSessionIds)
                        .first?.id
                }
            }
            projects[tpi].sessions.append(session)
            projects[tpi].sessions.append(contentsOf: children)
            if selectInTarget || targetWasEmpty {
                projects[tpi].selectedSessionId = session.id
            }
            clearManualMarkIfShown(replacing: previousGlobalSelection)
        }
        if globalSelectedSessionId != previousGlobalSelection {
            refreshSelectedTranscriptController()
        }
        updateDockBadge()
        save()
        return true
    }

    func isParentSessionExpanded(_ sessionId: String) -> Bool {
        expandedParentSessionIds.contains(sessionId)
    }

    func toggleParentSessionExpanded(_ sessionId: String) {
        if !expandedParentSessionIds.insert(sessionId).inserted {
            expandedParentSessionIds.remove(sessionId)
        }
    }

    func ungroupSession(projectId pid: String, sessionId sid: String) {
        guard let pi = projectIndex(pid),
              let si = projects[pi].sessions.firstIndex(where: { $0.id == sid }),
              projects[pi].sessions[si].parentSessionId != nil else { return }
        projects[pi].normalizeParentSessions()
        let previousParentId = projects[pi].sessions[si].parentSessionId
        projects[pi].sessions[si].parentSessionId = nil
        if let previousParentId,
           !projects[pi].sessions.contains(where: { $0.parentSessionId == previousParentId }) {
            expandedParentSessionIds.remove(previousParentId)
        }
        save()
    }

    func groupSessionUnderParent(projectId pid: String, sessionId sid: String, parentSessionId parentId: String) {
        guard !parentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        _ = setParentSession(projectId: pid, sessionId: sid, parentSessionId: parentId)
    }

    @discardableResult
    func setParentSession(
        projectId: String?,
        sessionId: String,
        parentSessionId: String?
    ) -> ControlResponse {
        let sid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else {
            return .failure("set-parent-session requires a session id", code: "bad-request")
        }
        let pi: Int
        let si: Int
        if let rawProjectId = projectId {
            let normalizedProjectId = rawProjectId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedProjectId.isEmpty else {
                return .failure("invalid project id", code: "bad-request")
            }
            guard let projectIdx = projectIndex(normalizedProjectId) else {
                return .failure("unknown project: \(normalizedProjectId)", code: "unknown-project")
            }
            guard let sessionIdx = projects[projectIdx].sessions.firstIndex(where: { $0.id == sid }) else {
                return .failure("no such session", code: "gone")
            }
            pi = projectIdx
            si = sessionIdx
        } else {
            guard let loc = locateIndex(sid) else {
                return .failure("no such session", code: "gone")
            }
            pi = loc.p
            si = loc.s
        }

        let parentId = parentSessionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if parentId.isEmpty {
            ungroupSession(projectId: projects[pi].id, sessionId: sid)
            return .success(sid, code: "reparented")
        }

        projects[pi].normalizeParentSessions()
        guard parentId != sid,
              let parentIndex = projects[pi].sessions.firstIndex(where: { $0.id == parentId }),
              projects[pi].sessions[parentIndex].parentSessionId == nil,
              !projects[pi].sessions.contains(where: { $0.parentSessionId == sid }) else {
            return .failure("invalid parent session", code: "bad-request")
        }
        let previousParentId = projects[pi].sessions[si].parentSessionId
        projects[pi].sessions[si].parentSessionId = parentId
        expandedParentSessionIds.insert(parentId)
        if let previousParentId,
           previousParentId != parentId,
           !projects[pi].sessions.contains(where: { $0.parentSessionId == previousParentId }) {
            expandedParentSessionIds.remove(previousParentId)
        }
        save()
        return .success(sid, code: "reparented")
    }

    func markAllSessionsRead(inProjectId pid: String) {
        guard let pi = projectIndex(pid),
              projects[pi].sessions.contains(where: \.offersMarkAsRead) else { return }
        var clearedMark = false
        withCoalescedProjectPublications {
            for si in projects[pi].sessions.indices where projects[pi].sessions[si].offersMarkAsRead {
                projects[pi].sessions[si].hasUnread = false
                projects[pi].sessions[si].finishedUnseen = false
                if projects[pi].sessions[si].markedUnread {
                    projects[pi].sessions[si].markedUnread = false
                    clearedMark = true
                }
            }
        }
        updateDockBadge()
        syncMenuState(includeRuntimeAttention: true)
        if clearedMark { save() }
    }

    func restartIdleSessions(inProjectId pid: String) {
        guard let pi = projectIndex(pid) else { return }
        for sessionId in projects[pi].sessions.map(\.id) where restartBlockedReason(sessionId: sessionId) == nil {
            Task { await restartSession(sessionId) }
        }
    }

    func setNumberHint(_ hint: NumberHint) {
        if numberHint != hint { numberHint = hint }
    }

    func selectAdjacentSession(_ delta: Int) {
        guard let pid = selectedProjectId, let pi = projectIndex(pid) else { return }
        let sessions = projects[pi]
            .sessionDisplayItems(expandedParentIds: expandedParentSessionIds)
            .map(\.session)
        guard !sessions.isEmpty else { return }
        let current = sessions.firstIndex { $0.id == projects[pi].selectedSessionId } ?? 0
        let next = (current + delta + sessions.count) % sessions.count
        selectSession(projectId: pid, sessionId: sessions[next].id)
    }

    /// Jumps to the next session across all projects matching `kind`, starting
    /// after the currently selected session in workspace order and wrapping around.
    @discardableResult
    func selectNextSession(matching kind: FleetActivityKind) -> (projectId: String, sessionId: String)? {
        let all = projects.flatMap { project in
            project.sessions.map { (projectId: project.id, session: $0) }
        }
        guard !all.isEmpty else { return nil }
        let startIndex = all.firstIndex(where: { $0.session.id == globalSelectedSessionId })
            .map { ($0 + 1) % all.count } ?? 0
        for offset in 0..<all.count {
            let candidate = all[(startIndex + offset) % all.count]
            guard kind.matches(candidate.session) else { continue }
            show(projectId: candidate.projectId, sessionId: candidate.session.id)
            save()
            return (candidate.projectId, candidate.session.id)
        }
        return nil
    }

    /// Jumps to the next session across all projects that needs attention, in the
    /// order every client uses (`RemoteAttentionCursor.next`).
    @discardableResult
    func selectNextAttentionSession() -> (projectId: String, sessionId: String)? {
        let all = projects.flatMap { project in
            project.sessions.map { (projectId: project.id, session: $0) }
        }
        guard let target = RemoteAttentionCursor.next(
            in: all.map { ($0.session.id, $0.session.attention?.rank) },
            from: globalSelectedSessionId,
            previous: lastAttentionCursor
        ), let projectId = all.first(where: { $0.session.id == target.sessionId })?.projectId else {
            return nil
        }
        lastAttentionCursor = target
        show(projectId: projectId, sessionId: target.sessionId)
        save()
        return (projectId, target.sessionId)
    }

    // MARK: - alerts for a waiting session, and an explicit exit

    /// The session's Copilot reported that it is exiting (the `sessionEnd` hook).
    /// It reports an explicit exit and a graceful macOS shutdown alike, so only a
    /// live app that is not terminating takes it as the user's exit and forgets
    /// which conversation to resume. A park stops the CLI too, and its marker is
    /// what the session resumes from.
    func sessionEnded(sessionId: String, copilotSessionId: String?) {
        guard let loc = locateIndex(sessionId), !isTerminating, !isPoweringOff,
              projects[loc.p].sessions[loc.s].parked == nil,
              shouldClearResumeMarkers(sessionId: sessionId, copilotSessionId: copilotSessionId)
        else { return }
        try? FileManager.default.removeItem(
            at: resumeMarkerDirectory.appendingPathComponent("\(sessionId).copilot-session")
        )
    }

    /// Sets, replaces or clears the line a session asks the user with `ask-user`. A line that
    /// was not standing alerts as `notify` does; the same line again, or a clear, posts nothing.
    func setAsk(_ line: String?, sessionId: String) {
        guard let loc = locateIndex(sessionId), projects[loc.p].sessions[loc.s].ask != line else { return }
        projects[loc.p].sessions[loc.s].ask = line
        save()
        if let line { postNotification(projectId: projects[loc.p].id, sessionId: sessionId, title: "Asks you", body: line) }
    }

    /// Posts a permission alert once the prompt has stayed up for the delay: one
    /// that is approved automatically comes and goes within it.
    func schedulePermissionNotification(sessionId: String) {
        guard permissionNotificationTokens[sessionId] == nil else { return }
        let token = UUID()
        permissionNotificationTokens[sessionId] = token
        let delay = permissionNotificationDelayNanoseconds
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            self?.resolvePermissionNotification(sessionId: sessionId, token: token)
        }
    }

    /// The session no longer asks the user, because it stopped waiting or its parent
    /// has all it waits on, so neither a permission nor a question alert scheduled
    /// for that ask may still post.
    func cancelWaitingNotifications(sessionId: String) {
        permissionNotificationTokens[sessionId] = nil
        elicitationNotificationTokens[sessionId] = nil
    }

    private func resolvePermissionNotification(sessionId: String, token: UUID) {
        guard permissionNotificationTokens[sessionId] == token else { return }
        permissionNotificationTokens[sessionId] = nil
        guard let loc = locateIndex(sessionId) else { return }
        // A scan can trail the tracker's write, so the snapshot is read again now: a
        // prompt answered within the delay has already gone from it.
        var session = projects[loc.p].sessions[loc.s]
        session.agentActivity = CLIOperationAdapter(
            activityDirectory: agentActivityDirectory,
            resumeMarkerDirectory: resumeMarkerDirectory
        ).loadFreshSnapshot(sessionId: sessionId, now: { Date() })
        guard session.status == .waiting, let snapshot = ownedActivity(session) else { return }
        guard snapshot.pendingPermissionRequestIds?.isEmpty == false else {
            // The wait goes on with a question that no scan saw it start with, so
            // this is the question's alert: unless the session's parent has every
            // question it lists.
            if !snapshot.asksOnly(session.parentHeldForms) {
                scheduleElicitationNotification(sessionId: sessionId)
            }
            return
        }
        postNotification(
            projectId: projects[loc.p].id,
            sessionId: sessionId,
            kind: .permission,
            title: StatusNotificationKind.permission.title,
            body: nil
        )
    }

    /// Posts a question notification for a session that began waiting on one.
    /// The tracker can list a question first under an id that takes no reply, so
    /// it is re-read with backoff before posting without one.
    func scheduleElicitationNotification(sessionId: String) {
        let token = UUID()
        elicitationNotificationTokens[sessionId] = token
        let delays = elicitationReplyRetryDelaysNanoseconds
        var conversation: ElicitationConversation?
        guard !resolveElicitationNotification(
            sessionId: sessionId,
            token: token,
            conversation: &conversation,
            isFinalAttempt: delays.isEmpty
        ) else { return }
        let observed = conversation
        Task { @MainActor [weak self] in
            var conversation = observed
            for (index, delay) in delays.enumerated() {
                try? await Task.sleep(nanoseconds: delay)
                guard let self else { return }
                if self.resolveElicitationNotification(
                    sessionId: sessionId,
                    token: token,
                    conversation: &conversation,
                    isFinalAttempt: index == delays.count - 1
                ) {
                    return
                }
            }
        }
    }

    /// Returns false only while a retry could still find a replyable question.
    private func resolveElicitationNotification(
        sessionId: String,
        token: UUID,
        conversation: inout ElicitationConversation?,
        isFinalAttempt: Bool,
        now: Date = Date()
    ) -> Bool {
        let clock = advancingClock(from: now)
        guard elicitationNotificationTokens[sessionId] == token else { return true }
        guard let loc = locateIndex(sessionId),
              projects[loc.p].sessions[loc.s].status == .waiting else {
            elicitationNotificationTokens[sessionId] = nil
            return true
        }
        let adapter = CLIOperationAdapter(
            activityDirectory: agentActivityDirectory,
            resumeMarkerDirectory: resumeMarkerDirectory
        )
        var question: NotificationReplyResolver.PendingQuestion?
        var questionObservedAt: Int64?
        var questionListWasFull = false
        if let snapshot = adapter.loadReceiptBoundSnapshot(sessionId: sessionId, now: clock),
           let root = snapshot.copilotSessionId,
           let epoch = snapshot.conversationEpoch {
            let observed = conversation ?? ElicitationConversation(
                rootSessionId: root,
                conversationEpoch: epoch
            )
            conversation = observed
            // A different conversation can't own this wait's question; post
            // without a reply rather than keep waiting for it.
            if observed.rootSessionId.lowercased() == root.lowercased(),
               observed.conversationEpoch == epoch {
                question = NotificationReplyResolver.pendingQuestion(in: snapshot, now: clock())
                questionObservedAt = snapshot.updatedAtMilliseconds
                questionListWasFull = AnsweredQuestionNotifications.mayOmitQuestions(snapshot)
                // Only a snapshot with no replyable question can still gain one;
                // one that can't be answered here won't improve.
                if question == nil, !isFinalAttempt { return false }
            }
        }
        elicitationNotificationTokens[sessionId] = nil
        let id = postNotification(
            projectId: projects[loc.p].id,
            sessionId: sessionId,
            kind: .elicitation,
            title: StatusNotificationKind.elicitation.title,
            body: question?.notificationBody,
            reply: question?.reply
        )
        let requestId = question?.requestId
        let postedAt = Int64(now.timeIntervalSince1970 * 1_000)
        rememberQuestionNotification(
            PostedQuestionNotification(
                id: id,
                requestId: requestId,
                rootSessionId: conversation?.rootSessionId,
                conversationEpoch: conversation?.conversationEpoch,
                evidenceAfterMilliseconds: requestId == nil
                    ? postedAt
                    : questionObservedAt ?? postedAt,
                mayBeUnlisted: questionListWasFull,
                listedWithoutRequestId: question != nil && requestId == nil
            ),
            sessionId: sessionId
        )
        return true
    }

    private func rememberQuestionNotification(
        _ notification: PostedQuestionNotification,
        sessionId: String
    ) {
        // Never bounded: a forgotten alert could never be withdrawn.
        questionNotifications[sessionId, default: []].append(notification)
    }

    /// Withdraws a session's question alerts whose questions are provably
    /// resolved, wherever they were answered.
    func dismissAnsweredQuestionNotifications(sessionId: String, now: Date = Date()) {
        guard let posted = questionNotifications[sessionId] else { return }
        guard let loc = locateIndex(sessionId) else {
            dismissQuestionNotifications(sessionId: sessionId)
            return
        }
        let session = projects[loc.p].sessions[loc.s]
        let result = AnsweredQuestionNotifications.partition(
            posted,
            status: session.status,
            snapshot: session.agentActivity,
            ownerSessionId: resumeMarkerValue(sessionId: sessionId, suffix: "copilot-session"),
            now: now
        )
        questionNotifications[sessionId] = result.pending.isEmpty ? nil : result.pending
        for id in result.answered {
            notifications?.dismiss(id: id)
        }
    }

    func dismissAnsweredQuestionNotifications(now: Date) {
        for sessionId in Array(questionNotifications.keys) {
            dismissAnsweredQuestionNotifications(sessionId: sessionId, now: now)
        }
    }

    /// The session is gone, so none of its questions can still be answered.
    private func dismissQuestionNotifications(sessionId: String) {
        guard let posted = questionNotifications.removeValue(forKey: sessionId) else { return }
        for id in posted.compactMap(\.id) {
            notifications?.dismiss(id: id)
        }
    }

    private func shouldClearResumeMarkers(
        sessionId: String,
        copilotSessionId: String?
    ) -> Bool {
        guard let copilotSessionId, !copilotSessionId.isEmpty else { return false }
        return resumeMarkerValue(sessionId: sessionId, suffix: "copilot-session") == copilotSessionId
    }

    func resumeMarkerValue(sessionId: String, suffix: String) -> String? {
        (try? String(
            contentsOf: resumeMarkerDirectory.appendingPathComponent("\(sessionId).\(suffix)"),
            encoding: .utf8
        ))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether a session is the one on screen right now (app active + its project and
    /// tab selected). Used to decide if a just-finished session needs an attention dot.
    func isVisible(projectIndex pi: Int, sessionIndex si: Int) -> Bool {
        Self.isSessionVisible(
            appIsActive: isAppActive(),
            selectedProjectId: selectedProjectId,
            projectId: projects[pi].id,
            selectedSessionId: projects[pi].selectedSessionId,
            sessionId: projects[pi].sessions[si].id
        )
    }

    func focus(projectId: String?, sessionId: String?) {
        show(projectId: projectId, sessionId: sessionId)
        requestMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
        // An already-visible session may not trigger activation or reveal callbacks.
        focusActiveTerminal()
    }

    /// Selects a session, or a project's shown session, and marks it read.
    func show(projectId: String?, sessionId: String?) {
        let previousSessionId = globalSelectedSessionId
        var clearedMark = false
        if let sessionId, let loc = locateIndex(sessionId) {
            selectedProjectId = projects[loc.p].id
            projects[loc.p].selectedSessionId = sessionId
            projects[loc.p].sessions[loc.s].hasUnread = false
            projects[loc.p].sessions[loc.s].finishedUnseen = false
            clearedMark = projects[loc.p].sessions[loc.s].markedUnread
            projects[loc.p].sessions[loc.s].markedUnread = false
        } else if let projectId, let pi = projectIndex(projectId) {
            selectedProjectId = projectId
            for i in projects[pi].sessions.indices {
                projects[pi].sessions[i].hasUnread = false
            }
            if let sid = projects[pi].selectedSessionId,
               let si = projects[pi].sessions.firstIndex(where: { $0.id == sid }) {
                projects[pi].sessions[si].finishedUnseen = false
                clearedMark = projects[pi].sessions[si].markedUnread
                projects[pi].sessions[si].markedUnread = false
            }
        }
        if let sid = currentSelectedSessionId { controller(for: sid) }
        refreshSelectedTranscriptController()
        updateDockBadge()
        if clearedMark { save() }
        focusSelectedSession(replacing: previousSessionId)
    }

    /// Mark a session read on behalf of a remote client that is now viewing it (its
    /// session screen is on-screen), or from the Mac's "Mark as Read". Clears the same
    /// flags local focus does — `hasUnread` and a manual `markedUnread` (mirrored to
    /// remotes as `unread`) and the Mac-local `finishedUnseen` dot — so a read on a
    /// remote client clears the indicator everywhere via the workspace-snapshot diff.
    /// Unlike `focus`, it does NOT change the Mac's selection or activate the app: a
    /// remote read must not yank the desktop UI. Only `markedUnread` is persisted, so
    /// that's the only change that needs a `save()`.
    /// A remote client passes the `unreadMarker` of the snapshot it was showing. If
    /// something has made the session unread since, the read is for an earlier
    /// state and changes nothing. The Mac's own commands pass none and always apply.
    func markSessionRead(sessionId: String, unreadMarker: String? = nil) {
        if let unreadMarker {
            guard let loc = locateIndex(sessionId),
                  projects[loc.p].sessions[loc.s].unreadMarker == unreadMarker else { return }
        }
        clearUnread(sessionId: sessionId, includingManualMark: true)
    }

    /// "Mark as Unread": flag a session so you remember to come back to it after
    /// working elsewhere. It stays marked until you navigate to it or mark it read.
    func markSessionUnread(sessionId: String) {
        guard let loc = locateIndex(sessionId),
              !projects[loc.p].sessions[loc.s].markedUnread else { return }
        projects[loc.p].sessions[loc.s].markedUnread = true
        updateDockBadge()
        save()
    }

    /// Whether the Session menu offers Mark as Read, rather than Mark as Unread,
    /// for the current session.
    var selectedSessionOffersMarkAsRead: Bool {
        guard let sid = currentSelectedSessionId, let loc = locateIndex(sid) else { return false }
        return projects[loc.p].sessions[loc.s].offersMarkAsRead
    }

    /// Session ▸ Mark as Unread / Mark as Read (⇧⌘U), matching the context menu.
    func toggleSelectedSessionRead() {
        guard let sid = currentSelectedSessionId else { return }
        if selectedSessionOffersMarkAsRead {
            markSessionRead(sessionId: sid)
        } else {
            markSessionUnread(sessionId: sid)
        }
    }

    /// Closing or moving the visible tab, or ending the selected project, puts a
    /// fallback session on screen. That brings you back to it just like selecting
    /// it, so its manual mark clears. Callers update the Dock badge and save.
    private func clearManualMarkIfShown(replacing previous: String?) {
        guard let sid = globalSelectedSessionId, sid != previous,
              let loc = locateIndex(sid) else { return }
        projects[loc.p].sessions[loc.s].markedUnread = false
    }

    /// Clear the visible session's attention flags when the app is brought forward.
    /// Other tabs stay unread until you view them. A manual mark survives: you set
    /// it while looking at the session, so coming back to the app isn't a return to it.
    func markActiveSessionSeen() {
        guard let sid = currentSelectedSessionId else { return }
        clearUnread(sessionId: sid, includingManualMark: false)
    }

    private func clearUnread(sessionId: String, includingManualMark: Bool) {
        guard let loc = locateIndex(sessionId) else { return }
        let session = projects[loc.p].sessions[loc.s]
        let clearsMark = includingManualMark && session.markedUnread
        guard session.hasUnread || session.finishedUnseen || clearsMark else { return }
        projects[loc.p].sessions[loc.s].hasUnread = false
        projects[loc.p].sessions[loc.s].finishedUnseen = false
        if clearsMark { projects[loc.p].sessions[loc.s].markedUnread = false }
        updateDockBadge()
        syncMenuState(includeRuntimeAttention: true)
        if clearsMark { save() }
    }

    static func canMoveSelectionFocus(
        in window: NSWindow? = nil,
        isPromptFieldFocused: Bool = false
    ) -> Bool {
        guard let app = NSApp else { return true }
        guard app.modalWindow == nil else { return false }
        let candidate = window ?? app.keyWindow ?? app.windows.last {
            $0.isVisible && $0.parent == nil && $0.sheetParent == nil
        }
        guard let target = candidate?.sheetParent ?? candidate,
              target.attachedSheet == nil,
              target.childWindows?.contains(where: { $0.firstResponder is NSTextView }) != true else {
            return false
        }
        return !(target.firstResponder is NSTextView) || isPromptFieldFocused
    }

    private func focusSelectedSession(replacing previousSessionId: String?) {
        guard let sessionId = globalSelectedSessionId, sessionId != previousSessionId else { return }
        let wasPromptFocused = previousSessionId.flatMap {
            sessionPromptComposers[$0]?.isPromptFieldFocused
        } == true
        if let previousSessionId { sessionPromptComposers[previousSessionId]?.shouldFocusOnAppear = false }
        if isTranscriptDrawerOpen(sessionId: sessionId) {
            let composer = sessionPromptComposer(sessionId: sessionId)
            if wasPromptFocused, sessionWorkflow(sessionId: sessionId) != nil {
                composer.isPromptFieldFocused = true
            }
            composer.shouldFocusOnAppear = true
        }
        focusActiveTerminal()
    }

    /// Make the visible session's terminal the first responder on activation or
    /// an explicit focus request. Hidden/unattached targets are focused on reveal.
    func focusActiveTerminal() {
        guard let view = activeController?.terminalView, !view.isHidden,
              let window = view.window, window.firstResponder !== view else { return }
        if let sessionId = globalSelectedSessionId, isTranscriptDrawerOpen(sessionId: sessionId),
           window.firstResponder is NSTextView
               || (sessionWorkflow(sessionId: sessionId) != nil
                   && sessionPromptComposers[sessionId]?.shouldFocusOnAppear == true) {
            return
        }
        window.makeFirstResponder(view)
    }

    func updateDockBadge() {
        let count = projects.reduce(0) { acc, p in
            acc + p.sessions.filter { $0.isUnread }.count
        }
        NSApp?.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    // MARK: - terminal callbacks

    func updateTitle(sessionId: String, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let loc = locateIndex(sessionId) else { return }
        // copilot sets its terminal title to "Copilot: Waiting for background agents"
        // while its background agents run. That's a transient state, not a name, so
        // flag it for the tab/sidebar indicator and keep the tab's real title rather
        // than letting it clobber it.
        let backgroundAgents = trimmed.range(of: "waiting for background agent", options: .caseInsensitive) != nil
        if backgroundAgents, backgroundAgentsSuppressed.contains(sessionId) {
            return
        }
        setBackgroundAgentsActive(sessionId: sessionId, active: backgroundAgents)
        guard !backgroundAgents else { return }
        if projects[loc.p].sessions[loc.s].title != trimmed {
            projects[loc.p].sessions[loc.s].title = trimmed
            scheduleSave()
        }
    }

    func updateCwd(sessionId: String, dir: String?) {
        guard let dir, !dir.isEmpty, let loc = locateIndex(sessionId) else { return }
        // Shells report OSC 7 as a `file://host/path` URL; store the plain path so
        // a session that later inherits this cwd can actually chdir into it.
        let normalized = Paths.normalizedDirectory(dir)
        if projects[loc.p].sessions[loc.s].cwd != normalized {
            projects[loc.p].sessions[loc.s].cwd = normalized
            scheduleSave()
        }
    }

    func handleExit(sessionId: String) {
        controllers[sessionId] = nil
        guard !Self.shouldPreserveSessionAfterTerminalExit(
            isTerminating: isTerminating,
            isPoweringOff: isPoweringOff
        ) else { return }

        let socket = Paths.dtachSocketPath(sessionId: sessionId)
        // If a live dtach master still owns the socket, the shell is alive and
        // this was just a detached client — keep the session.
        if Paths.dtachExecutable != nil, FileManager.default.fileExists(atPath: socket),
           ProcessTree.dtachMaster(forSocket: socket, in: ProcessTree.snapshot()) != nil {
            return
        }

        guard let loc = locateIndex(sessionId),
              // Parking ends the dtach master on purpose; the row stays.
              projects[loc.p].sessions[loc.s].parked == nil,
              acceptSessionCloses(sessionIds: [sessionId]) else { return }
        projects[loc.p].sessions[loc.s].backgroundAgentsActive = false
        backgroundAgentsSuppressed.remove(sessionId)
        let projectId = projects[loc.p].id
        recordRecentlyClosedSession(
            projectId: projectId,
            sessionIndex: loc.s,
            session: projects[loc.p].sessions[loc.s]
        )
        _ = kittyImageDiskStore.tombstone(sessionId: sessionId)
        SessionArtifacts.removeFiles(sessionId: sessionId)
        closeSession(projectId: projectId, sessionId: sessionId)
        finishPersistedSessionCloses()
    }

    nonisolated static func shouldPreserveSessionAfterTerminalExit(
        isTerminating: Bool,
        isPoweringOff: Bool
    ) -> Bool {
        isTerminating || isPoweringOff
    }

    // MARK: - control socket handler

    func handle(_ req: ControlRequest) -> ControlResponse {
        controlRouter.handle(req)
    }

    private func renderDiagnostics() -> String {
        let renderers = Dictionary(grouping: controllers.values) {
            $0.terminalView.rendererName
        }.mapValues(\.count)
        let rendererText = renderers.keys.sorted().map { "\($0)=\(renderers[$0] ?? 0)" }
            .joined(separator: ", ")
        return [
            "app control socket: reachable",
            "live terminal controllers: \(controllers.count)",
            "renderers: \(rendererText.isEmpty ? "none" : rendererText)",
            "selected session: \(globalSelectedSessionId ?? "none")",
        ].joined(separator: "\n")
    }

    private func resolve(_ req: ControlRequest) -> (projectId: String, sessionId: String)? {
        if let sid = req.sessionId, let loc = locateIndex(sid) {
            return (projects[loc.p].id, sid)
        }
        if let pid = req.projectId, let pi = projectIndex(pid) {
            if let sid = projects[pi].selectedSessionId ?? projects[pi].sessions.first?.id {
                return (pid, sid)
            }
        }
        return nil
    }

    /// The project a project-scoped command (new-session / rename-project) acts on.
    /// An explicit `--project` wins; otherwise derive it from the session id, which —
    /// unlike the COPILOT_PROJECTS_PROJECT env — stays correct after a tab is dragged
    /// to another project; finally fall back to the on-screen project.
    private func resolveProject(_ req: ControlRequest) -> String? {
        if let pid = req.projectId { return pid }
        if let sid = req.sessionId, let loc = locateIndex(sid) { return projects[loc.p].id }
        return selectedProjectId
    }

    private func renderProjects() -> String {
        if projects.isEmpty { return "(no projects)" }
        return projects.map { p in
            let marker = p.id == selectedProjectId ? "*" : " "
            let counts = "\(p.sessions.count) session\(p.sessions.count == 1 ? "" : "s")"
            return "\(marker) [\(p.aggregateStatus.rawValue)] \(p.name)  (\(counts))  \(p.id)"
        }.joined(separator: "\n")
    }

    private func renderHosts() -> String {
        let hosts = availableHosts
        if hosts.isEmpty { return "(no hosts)" }
        return hosts.map { host in
            let target = host.sshTarget.map { " (\($0))" } ?? ""
            let kind = host.isLocal ? "local" : "ssh"
            return "\(host.id)  [\(kind)]  \(host.displayName)\(target)"
        }.joined(separator: "\n")
    }

    private func renderStatus() -> String {
        var lines: [String] = []
        for p in projects {
            for s in p.sessions {
                let asks = s.ask.map { "\(s.parked == nil ? "Asks" : "; asks") you: \($0)" } ?? ""
                let extra = s.parked == nil && s.ask == nil ? "" : " — \(s.parked?.label ?? "")\(asks)"
                let unread = s.isUnread ? " [unread]" : ""
                lines.append("\(p.name)/\(s.title)  \(s.status.rawValue)\(unread)\(extra)  \(s.id)")
            }
        }
        return lines.isEmpty ? "(no sessions)" : lines.joined(separator: "\n")
    }

    // MARK: - indexing

    func projectIndex(_ id: String) -> Int? {
        projects.firstIndex { $0.id == id }
    }

    func locateIndex(_ sessionId: String) -> (p: Int, s: Int)? {
        for (pi, p) in projects.enumerated() {
            if let si = p.sessions.firstIndex(where: { $0.id == sessionId }) {
                return (pi, si)
            }
        }
        return nil
    }

    // MARK: - persistence

    private func load() {
        let state: PersistedState
        switch stateRepository.load() {
        case .missing:
            return
        case .loaded(let loaded):
            state = loaded
            didLoadWorkspaceState = true
        case .recovered(let recovered, let message):
            state = recovered
            stateRecoveryMessage = message
            NSLog("copilot-projects: \(message)")
        case .failed(let message):
            didFailToLoadWorkspaceState = true
            stateLoadFailure = message
            NSLog("copilot-projects: \(message)")
            return
        }
        projects = state.projects
        selectedProjectId = state.selectedProjectId ?? state.projects.first?.id
        let ledgerRecords: [SessionCreationRecord]? = {
            struct LedgerEnvelope: Decodable { var records: [SessionCreationRecord] }
            let url = (Mirror(reflecting: sessionCreationLedger).children.first { $0.label == "url" }?.value as? URL)
                ?? Paths.sessionCreationLedgerPath
            let contents: Data?
            do {
                contents = try CreationLedgerFile.read(from: url)
            } catch {
                return nil
            }
            guard let data = contents else { return [] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let decoded = try? decoder.decode(LedgerEnvelope.self, from: data) else {
                return nil
            }
            return decoded.records
        }()
        for pi in projects.indices {
            projects[pi].normalizeParentSessions()
            for si in projects[pi].sessions.indices {
                let sid = projects[pi].sessions[si].id
                projects[pi].sessions[si].sanitizePersistedPullRequestKeys(
                    projectId: projects[pi].id,
                    copilotSessionId: resumeMarkerValue(sessionId: sid, suffix: "copilot-session"),
                    ledgerRecords: ledgerRecords.map { records in records.filter { $0.sessionId == sid } }
                )
                // Status starts idle and the first scan applies the tracker's reading. A
                // running turn's start is kept only for the request a live tracker
                // still shows on disk.
                let diskSnapshot: AgentActivitySnapshot? = {
                    let url = agentActivityDirectory.appendingPathComponent("\(sid).agent-activity.json")
                    guard let data = try? Data(contentsOf: url),
                          let decoded = try? JSONDecoder().decode(AgentActivitySnapshot.self, from: data),
                          decoded.isFresh() else {
                        return nil
                    }
                    return decoded
                }()
                let diskRequestIdentity = isActivitySnapshotTrustedForSessionMetadata(
                    sessionId: sid, snapshot: diskSnapshot
                ) ? Self.runningRequestIdentity(diskSnapshot) : nil
                if diskRequestIdentity == nil
                    || diskRequestIdentity != projects[pi].sessions[si].runningRequestIdentity {
                    projects[pi].sessions[si].runningStartedAtMilliseconds = nil
                    projects[pi].sessions[si].runningRequestIdentity = nil
                }
                projects[pi].sessions[si].hasUnread = false
                projects[pi].sessions[si].backgroundAgentsActive = FileManager.default.fileExists(
                    atPath: Paths.backgroundAgentsMarkerPath(sessionId: sid)
                )
            }
        }
        syncSessionNavigationHistory()
    }

    func scheduleSave() {
        guard stateLoadFailure == nil else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.performScheduledSave() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func performScheduledSave() {
        saveWork = nil
        guard stateLoadFailure == nil else { return }
        let state = PersistedState(projects: projects, selectedProjectId: selectedProjectId)
        guard scheduledSaveBuffer.enqueue(state) else { return }
        let buffer = scheduledSaveBuffer
        let repository = stateRepository
        stateSaveQueue.async {
            while let next = buffer.takeNext() {
                do {
                    try repository.save(next)
                } catch {
                    NSLog("copilot-projects: failed to save workspace state: \(error)")
                }
            }
        }
    }

    func enqueueScheduledSaveForTesting() {
        guard let work = saveWork else { return }
        work.cancel()
        performScheduledSave()
    }

    func flushScheduledSaveForTesting() {
        enqueueScheduledSaveForTesting()
        stateSaveQueue.sync {}
    }

    func persistWorkspace() throws {
        if let stateLoadFailure {
            throw WorkspacePersistenceError(errorDescription: stateLoadFailure)
        }
        let state = PersistedState(projects: projects, selectedProjectId: selectedProjectId)
        scheduledSaveBuffer.clearPending()
        try stateSaveQueue.sync {
            try stateRepository.save(state)
        }
        saveWork?.cancel()
        saveWork = nil
    }

    func save() {
        do {
            try persistWorkspace()
        } catch {
            NSLog("copilot-projects: failed to save workspace state: \(error)")
        }
    }
}
