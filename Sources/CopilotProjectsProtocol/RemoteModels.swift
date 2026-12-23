import Foundation

public struct RemoteHostInfo: Codable, Equatable, Sendable, Identifiable {
    public static let localId = "local"

    public let id: String
    public let displayName: String
    public let sshTarget: String?
    public let defaultCwd: String?
    public let isLocal: Bool

    public init(
        id: String,
        displayName: String,
        sshTarget: String? = nil,
        defaultCwd: String? = nil,
        isLocal: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.sshTarget = sshTarget
        self.defaultCwd = defaultCwd
        self.isLocal = isLocal
    }

    public static let local = RemoteHostInfo(
        id: localId,
        displayName: "This Mac",
        sshTarget: nil,
        defaultCwd: nil,
        isLocal: true
    )
}

public struct RemoteWorkspaceSnapshot: Codable, Equatable, Sendable {
    public fileprivate(set) var projects: [RemoteProjectSnapshot]
    public let selectedProjectId: String?
    public let protocolInfo: RemoteProtocolInfo?
    /// Hosts where a session can be launched (`This Mac` plus auto-discovered SSH
    /// hosts). Optional and omitted when only the local host is configured so
    /// single-host snapshots stay compact and backward-compatible.
    public var availableHosts: [RemoteHostInfo]?
    /// Live health metrics for `This Mac` and any configured remote SSH hosts.
    /// Optional and omitted when absent so existing clients and snapshots without
    /// health data stay compact and backward-compatible.
    public var hostHealth: [RemoteHostHealth]?
    /// Recently closed sessions (newest first) that can still be reopened.
    /// Optional and omitted when empty so snapshots without closed sessions stay
    /// compact and backward-compatible.
    public var recentlyClosedSessions: [RemoteRecentlyClosedSession]?
    /// Compact digest of the Mac host's stored custom quick-reply list, or `nil`
    /// when no custom list is stored (built-in defaults apply) or on older hosts.
    /// Clients compare this token across workspace updates and fetch
    /// `RemoteQuickRepliesContract.path` only when it changes to a new non-nil value.
    public var quickRepliesDigest: String?
    /// The host's saved prompt templates, for a form that starts a session with a
    /// prompt. Omitted when none is saved.
    public var promptTemplates: [RemotePromptTemplate]?

    public init(
        projects: [RemoteProjectSnapshot],
        selectedProjectId: String?,
        protocolInfo: RemoteProtocolInfo? = nil,
        availableHosts: [RemoteHostInfo]? = nil,
        hostHealth: [RemoteHostHealth]? = nil,
        recentlyClosedSessions: [RemoteRecentlyClosedSession]? = nil,
        quickRepliesDigest: String? = nil,
        promptTemplates: [RemotePromptTemplate]? = nil
    ) {
        self.projects = projects
        self.selectedProjectId = selectedProjectId
        self.protocolInfo = protocolInfo
        self.availableHosts = availableHosts
        self.hostHealth = hostHealth
        self.recentlyClosedSessions = recentlyClosedSessions
        self.quickRepliesDigest = quickRepliesDigest
        self.promptTemplates = promptTemplates
    }

    public func withProtocolInfo(_ protocolInfo: RemoteProtocolInfo?) -> RemoteWorkspaceSnapshot {
        RemoteWorkspaceSnapshot(
            projects: projects,
            selectedProjectId: selectedProjectId,
            protocolInfo: protocolInfo,
            availableHosts: availableHosts,
            hostHealth: hostHealth,
            recentlyClosedSessions: recentlyClosedSessions,
            quickRepliesDigest: quickRepliesDigest,
            promptTemplates: promptTemplates
        )
    }
}

/// A prompt template a client can choose for a new session. The host keeps its
/// text and puts it before the session's prompt.
public struct RemotePromptTemplate: Codable, Equatable, Sendable {
    public let name: String
    /// The UTF-8 bytes the session's prompt may use after this template.
    public let goalBytes: Int

    public init(name: String, goalBytes: Int) {
        self.name = name
        self.goalBytes = goalBytes
    }
}

public struct RemoteRecentlyClosedSession: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let projectId: String
    public let projectName: String
    public let title: String
    public let hostId: String?
    public let hostDisplayName: String?
    public let isCopilotSession: Bool

    public init(
        id: String,
        projectId: String,
        projectName: String,
        title: String,
        hostId: String? = nil,
        hostDisplayName: String? = nil,
        isCopilotSession: Bool = false
    ) {
        self.id = id
        self.projectId = projectId
        self.projectName = projectName
        self.title = title
        self.hostId = hostId
        self.hostDisplayName = hostDisplayName
        self.isCopilotSession = isCopilotSession
    }
}

public enum RemoteReopenSessionContract {
    public static let controlType = "reopen-closed-session"
    public static let capability = "reopen-closed-session"
    public static let latestSessionToken = "latest"
}

public enum RemoteReopenSessionResult: Equatable, Sendable {
    case reopened(projectId: String, sessionId: String)
    case missing
    case failed
    case unsupported
}

public enum RemoteHostHealthLevel: String, Codable, Equatable, Sendable, Comparable {
    case healthy
    case warning
    case critical

    private var rank: Int {
        switch self {
        case .healthy: 0
        case .warning: 1
        case .critical: 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct RemoteHostHealth: Codable, Equatable, Sendable, Identifiable {
    public let hostId: String
    public let displayName: String
    public let isLocal: Bool
    public let reachable: Bool
    public let level: RemoteHostHealthLevel
    public let cpuUsagePercent: Int?
    public let memoryUsagePercent: Int?
    public let diskAvailableBytes: Int64?
    public let diskTotalBytes: Int64?
    public let latencyMilliseconds: Int?
    public let statusSummary: String?

    public var id: String { hostId }

    public init(
        hostId: String,
        displayName: String,
        isLocal: Bool = false,
        reachable: Bool = true,
        level: RemoteHostHealthLevel = .healthy,
        cpuUsagePercent: Int? = nil,
        memoryUsagePercent: Int? = nil,
        diskAvailableBytes: Int64? = nil,
        diskTotalBytes: Int64? = nil,
        latencyMilliseconds: Int? = nil,
        statusSummary: String? = nil
    ) {
        self.hostId = hostId
        self.displayName = displayName
        self.isLocal = isLocal
        self.reachable = reachable
        self.level = level
        self.cpuUsagePercent = cpuUsagePercent
        self.memoryUsagePercent = memoryUsagePercent
        self.diskAvailableBytes = diskAvailableBytes
        self.diskTotalBytes = diskTotalBytes
        self.latencyMilliseconds = latencyMilliseconds
        self.statusSummary = statusSummary
    }
}
extension RemoteWorkspaceSnapshot {
    /// This snapshot with `availableModels` kept only for `sessionId`, for an
    /// event stream whose client selected that session. Clients only read the
    /// selected session's catalog, and every session otherwise repeats a list of
    /// dozens of models in each streamed workspace. A `nil` or unknown
    /// `sessionId` keeps none. Everything else is unchanged.
    public func keepingAvailableModels(for sessionId: String?) -> RemoteWorkspaceSnapshot {
        var snapshot = self
        for projectIndex in snapshot.projects.indices {
            for sessionIndex in snapshot.projects[projectIndex].sessions.indices
            where snapshot.projects[projectIndex].sessions[sessionIndex].id != sessionId {
                snapshot.projects[projectIndex].sessions[sessionIndex].availableModels = nil
            }
        }
        return snapshot
    }
}

public struct RemoteProjectSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let selectedSessionId: String?
    public let defaultHostId: String?
    /// The project's own Mute Notifications. Present only while set.
    public let muted: Bool?
    public fileprivate(set) var sessions: [RemoteSessionSnapshot]

    public init(
        id: String,
        name: String,
        selectedSessionId: String?,
        defaultHostId: String? = nil,
        muted: Bool? = nil,
        sessions: [RemoteSessionSnapshot]
    ) {
        self.id = id
        self.name = name
        self.selectedSessionId = selectedSessionId
        self.defaultHostId = defaultHostId
        self.muted = muted
        self.sessions = sessions
    }
}

public struct RemoteSessionSnapshot: Codable, Equatable, Sendable {
    public static let trackerStoppedWarning = "Tracker stopped — run /restart"
    public static let experimentalOffWarning = "Tracker off — run /experimental on then /restart"
    public static let extensionsDisabledWarning =
        "Tracker off — enable EXTENSIONS in settings.json then /restart"

    public let id: String
    public let title: String
    public let status: String
    /// With `session-activity-text`, active sessions carry the CLI's live activity
    /// description here. Older hosts may use this field for arbitrary status text.
    public let statusText: String?
    public let unread: Bool
    public let ready: Bool
    public let background: Bool
    public let scheduled: Bool
    public let promptable: Bool?
    /// Structured `ask_user` questions currently awaiting an answer. Optional (and
    /// omitted when absent) so older clients decode snapshots without this field.
    public let pendingUserInputs: [RemoteUserInputRequest]?
    /// Schema-form `elicitation.requested` questions awaiting an answer. Optional
    /// (omitted when absent) for backward-compatible decoding.
    public let pendingElicitations: [RemoteElicitationRequest]?
    /// The session's effective model (name + reasoning effort + context tier).
    /// Optional (omitted when absent) so older clients decode without this field.
    public let model: RemoteModelInfo?
    /// Models the session can switch to, ordered with the preferred default first.
    /// Optional (omitted when absent) so older clients decode without this field
    /// and so a session that hasn't reported its catalog yet simply has no picker.
    public fileprivate(set) var availableModels: [RemoteAvailableModel]?
    /// Copilot's agent mode, in its own word: `interactive`, `plan` or `autopilot`.
    /// Present while the session's tracker reports one.
    public let mode: String?
    public let conversationEpoch: String?
    public let operationSupport: RemoteOperationSupport?
    public let operationReceipts: [RemoteOperationReceipt]?
    public let workflow: RemoteSessionWorkflow?
    /// The session's latest request failed and nothing has started since.
    /// Present only while the session is idle; omitted by older hosts.
    public let lastError: TranscriptTurnError?
    /// The user marked this session unread to come back to it. `unread` already
    /// includes it; this says why. Present only while set, so unmarked sessions
    /// and older hosts omit it.
    public let markedUnread: Bool?
    /// Identifies what the session is unread or ready for. It changes whenever
    /// something newer makes the session unread. A client sends the value from the
    /// snapshot it is showing as `RemoteClientMessage.unreadMarker` with `mark-read`,
    /// so a receipt that arrives late doesn't clear what the user hasn't seen.
    /// Opaque: compare or echo it, nothing else. Present only while `unread` or
    /// `ready` is set; older hosts omit it.
    public let unreadMarker: String?
    /// What the session needs from the user, absent when nothing. Older hosts omit it.
    public let attention: RemoteSessionAttention?
    /// The line the session left the user with `ask-user`, while it stands. Older hosts omit it.
    public let ask: String?
    /// Ending the session would stop work or drop a pending question, so ask first.
    /// Hosts always send it; older hosts omit it, and then a client asks.
    public let needsEndConfirmation: Bool?
    /// Identifier of the remote host running this session (`nil` for local Mac sessions).
    public let hostId: String?
    /// Human-readable label for the remote host running this session (`nil` for local Mac sessions).
    public let hostDisplayName: String?
    /// Effective root parent session ID within the same project when this session
    /// is grouped as a child tab. Omitted when top-level or on older hosts.
    public let parentSessionId: String?
    /// Physical memory footprint in bytes of the session's active process tree,
    /// quantized to 10 MB increments (`nil` when unavailable or not sampled).
    public let memoryUsageBytes: Int64?
    /// Initial prompt that started or first drove this session (`nil` when absent).
    public let startingPrompt: String?
    /// Start timestamp in Unix milliseconds of the current running turn (`nil` when not running).
    public let runningStartedAtMilliseconds: Int64?
    /// Canonical pull request keys (`owner/repo#number`) linked to this session (`nil` when none).
    public let pullRequestKeys: [String]?
    /// Short warning when a live local Copilot session's tracker is not running (`nil` when healthy).
    public let trackerWarning: String?
    /// Set while Copilot is stopped to free memory, or is being stopped or
    /// started again. Omitted otherwise, and by older hosts.
    public let parked: RemoteParkedSession?
    /// True while the host offers Park Session for this session: Park Idle
    /// Sessions is on and the session isn't already parked. Omitted otherwise,
    /// and by older hosts. See `RemoteSessionParkContract`.
    public let parkable: Bool?
    /// The session's own Mute Notifications, not its project's. Present only while set.
    public let muted: Bool?

    public init(
        id: String,
        title: String,
        status: String,
        statusText: String?,
        unread: Bool,
        ready: Bool,
        background: Bool,
        scheduled: Bool,
        promptable: Bool? = nil,
        pendingUserInputs: [RemoteUserInputRequest]? = nil,
        pendingElicitations: [RemoteElicitationRequest]? = nil,
        model: RemoteModelInfo? = nil,
        availableModels: [RemoteAvailableModel]? = nil,
        mode: String? = nil,
        conversationEpoch: String? = nil,
        operationSupport: RemoteOperationSupport? = nil,
        operationReceipts: [RemoteOperationReceipt]? = nil,
        workflow: RemoteSessionWorkflow? = nil,
        lastError: TranscriptTurnError? = nil,
        markedUnread: Bool? = nil,
        unreadMarker: String? = nil,
        attention: RemoteSessionAttention? = nil,
        ask: String? = nil,
        needsEndConfirmation: Bool? = nil,
        hostId: String? = nil,
        hostDisplayName: String? = nil,
        parentSessionId: String? = nil,
        memoryUsageBytes: Int64? = nil,
        startingPrompt: String? = nil,
        runningStartedAtMilliseconds: Int64? = nil,
        pullRequestKeys: [String]? = nil,
        trackerWarning: String? = nil,
        parked: RemoteParkedSession? = nil,
        parkable: Bool? = nil,
        muted: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.statusText = statusText
        self.unread = unread
        self.ready = ready
        self.background = background
        self.scheduled = scheduled
        self.promptable = promptable
        self.pendingUserInputs = pendingUserInputs
        self.pendingElicitations = pendingElicitations
        self.model = model
        self.availableModels = availableModels
        self.mode = mode
        self.conversationEpoch = conversationEpoch
        self.operationSupport = operationSupport
        self.operationReceipts = operationReceipts
        self.workflow = workflow
        self.lastError = lastError
        self.markedUnread = markedUnread
        self.unreadMarker = unreadMarker
        self.attention = attention
        self.ask = ask
        self.needsEndConfirmation = needsEndConfirmation
        self.hostId = hostId
        self.hostDisplayName = hostDisplayName
        self.parentSessionId = parentSessionId
        self.memoryUsageBytes = memoryUsageBytes
        self.startingPrompt = startingPrompt
        self.runningStartedAtMilliseconds = runningStartedAtMilliseconds
        self.pullRequestKeys = pullRequestKeys
        self.trackerWarning = trackerWarning
        self.parked = parked
        self.parkable = parkable
        self.muted = muted
    }
}

/// A session whose Copilot is stopped to free memory. The session keeps its row
/// and transcript, and Copilot starts again when the session is opened.
public struct RemoteParkedSession: Codable, Equatable, Sendable {
    /// `parking`, `parked`, `resuming`, or `failed` (the last resume did not start).
    public let state: String
    public let sinceMilliseconds: Int64

    public init(state: String, sinceMilliseconds: Int64) {
        self.state = state
        self.sinceMilliseconds = sinceMilliseconds
    }
}

/// Remote "Park Session". A gateway advertises `capability` only when it routes
/// `controlType` to a host that implements it. A client offers the action for a
/// session only when the capability is advertised and the session's `parkable`
/// is true, and shows the reason when the host refuses.
public enum RemoteSessionParkContract {
    public static let capability = "park-session-v1"
    /// `RemoteClientMessage.type` for the control POST. Only `sessionId` is read.
    public static let controlType = "park-session"
}

public enum RemoteSessionParkResult: Equatable, Sendable {
    /// Copilot was told to stop. The session's `parked` state says how far it got.
    case parked
    /// The session was left running. The reason is written for the user.
    case refused(String)
}

/// A remote side question: a session's Copilot answers it from the conversation and leaves
/// the conversation as it was. A gateway advertises `capability` only when it routes
/// `controlType` to a host that implements it.
public enum RemoteSideQuestionContract {
    public static let capability = "ask-session-v1"
    /// `RemoteClientMessage.type` for the control POST. `sessionId`, `data` (the question),
    /// `requestId` and `conversationEpoch` are read.
    public static let controlType = "ask-session"
}

public enum RemoteSideQuestionResult: Equatable, Sendable {
    /// What Copilot said.
    case answered(String)
    /// No answer is returned: Copilot was not asked, did not answer, or answered and its answer
    /// can no longer be read. `code` is the `ask-session` command's, and `conversation-changed`
    /// for a session that has left the conversation the question names. `reason` is written for
    /// someone at the Mac's command line, and can name a command a remote client does not have.
    case refused(code: String, reason: String)
}

/// The effective model for a session, surfaced so remote clients can display it.
/// `reasoningEffort` and `contextTier` are optional — omitted when the agent
/// doesn't report them (non-reasoning models, default context tier).
public struct RemoteModelInfo: Codable, Equatable, Sendable {
    public let name: String
    public let reasoningEffort: String?
    public let contextTier: String?

    public init(name: String, reasoningEffort: String? = nil, contextTier: String? = nil) {
        self.name = name
        self.reasoningEffort = reasoningEffort
        self.contextTier = contextTier
    }
}

/// One model the session can switch to, mirrored from the CLI's own model catalog
/// (`session.rpc.model.list()`) so a remote client can render a native picker
/// instead of driving the terminal `/model` TUI. `id` is the switch identifier
/// (a bare CAPI id like `gpt-5.4`, or a provider-qualified BYOK id like
/// `acme/model`); `name` is the display label. The reasoning-effort fields are
/// present only for models that support it, so the picker can offer exactly the
/// levels the CLI would accept. `disabled` reflects policy state (shown greyed,
/// not selectable). `longContextAvailable` gates offering the long-context tier.
public struct RemoteAvailableModel: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let supportedReasoningEfforts: [String]?
    public let defaultReasoningEffort: String?
    public let longContextAvailable: Bool?
    public let disabled: Bool?
    public let category: String?

    public init(
        id: String,
        name: String,
        supportedReasoningEfforts: [String]? = nil,
        defaultReasoningEffort: String? = nil,
        longContextAvailable: Bool? = nil,
        disabled: Bool? = nil,
        category: String? = nil
    ) {
        self.id = id
        self.name = name
        self.supportedReasoningEfforts = supportedReasoningEfforts
        self.defaultReasoningEffort = defaultReasoningEffort
        self.longContextAvailable = longContextAvailable
        self.disabled = disabled
        self.category = category
    }
}

/// A remote request to switch the session's model, carried in the `data` of a
/// `set-model` control message. `modelId` must be one advertised in the session's
/// `availableModels`; `reasoningEffort` (when set) must be one of that model's
/// `supportedReasoningEfforts`; `contextTier` is `default` or `long_context`.
public struct RemoteModelSelection: Codable, Equatable, Sendable {
    public let modelId: String
    public let reasoningEffort: String?
    public let contextTier: String?

    public init(modelId: String, reasoningEffort: String? = nil, contextTier: String? = nil) {
        self.modelId = modelId
        self.reasoningEffort = reasoningEffort
        self.contextTier = contextTier
    }
}

/// A structured question surfaced by the agent's `ask_user`/`user_input.requested`
/// event, exposed to remote clients so they can answer without the terminal. The
/// `choices` are carried verbatim: a selectable answer must match one exactly.
public struct RemoteUserInputRequest: Codable, Equatable, Sendable, Identifiable {
    public let requestId: String
    public let question: String
    public let choices: [String]
    public let allowFreeform: Bool
    public let requestedAt: Date
    public let agentId: String?

    public var id: String { requestId }

    public init(
        requestId: String,
        question: String,
        choices: [String],
        allowFreeform: Bool,
        requestedAt: Date,
        agentId: String? = nil
    ) {
        self.requestId = requestId
        self.question = question
        self.choices = choices
        self.allowFreeform = allowFreeform
        self.requestedAt = requestedAt
        self.agentId = agentId
    }
}

/// A remote client's answer to a `RemoteUserInputRequest`. `wasFreeform` is only
/// valid when the originating request allowed free-form text; otherwise `answer`
/// must equal one of the request's verbatim choices.
public struct RemoteUserInputAnswer: Codable, Equatable, Sendable {
    public let requestId: String
    public let answer: String
    public let wasFreeform: Bool

    public init(requestId: String, answer: String, wasFreeform: Bool) {
        self.requestId = requestId
        self.answer = answer
        self.wasFreeform = wasFreeform
    }
}

/// A minimal JSON value used to carry an elicitation's `requestedSchema` and a
/// client's answer `content` verbatim across the wire, so the client renders
/// exactly what the agent asked and the host forwards exactly what the user gave.
public enum RemoteJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([RemoteJSONValue])
    case object([String: RemoteJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([RemoteJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: RemoteJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// The action a remote client took on an elicitation, matching the SDK's
/// `UIElicitationResponseAction`.
public enum RemoteElicitationAction: String, Codable, Equatable, Sendable {
    case accept
    case decline
    case cancel
}

/// A schema-form (or url-mode) question surfaced by the agent's
/// `elicitation.requested` event. `schema` is the agent's `requestedSchema`;
/// `url` is set for url-mode requests instead. The tracker adds a reserved
/// `x-copilot-projects-property-order` key (the `properties` names in the
/// agent's authored order) and replaces or drops any agent-supplied value under
/// it, so it is metadata, not agent-authored schema.
public struct RemoteElicitationRequest: Codable, Equatable, Sendable, Identifiable {
    public let requestId: String
    public let message: String
    public let mode: String?
    public let url: String?
    public let schema: RemoteJSONValue?
    /// The form the Mac shows for `schema`, for clients to render as it is. Absent
    /// when the question is answered another way, and from older hosts.
    public let form: RemoteElicitationForm?
    public let elicitationSource: String?
    public let requestedAt: Date
    public let agentId: String?

    public var id: String { requestId }

    public init(
        requestId: String,
        message: String,
        mode: String? = nil,
        url: String? = nil,
        schema: RemoteJSONValue? = nil,
        form: RemoteElicitationForm? = nil,
        elicitationSource: String? = nil,
        requestedAt: Date,
        agentId: String? = nil
    ) {
        self.requestId = requestId
        self.message = message
        self.mode = mode
        self.url = url
        self.schema = schema
        self.form = form
        self.elicitationSource = elicitationSource
        self.requestedAt = requestedAt
        self.agentId = agentId
    }
}

/// A remote client's answer to a `RemoteElicitationRequest`. `content` carries the
/// submitted form values (keyed by field name) and is only meaningful for the
/// `accept` action.
public struct RemoteElicitationAnswer: Codable, Equatable, Sendable {
    public let requestId: String
    public let action: RemoteElicitationAction
    public let content: [String: RemoteJSONValue]?

    public init(
        requestId: String,
        action: RemoteElicitationAction,
        content: [String: RemoteJSONValue]? = nil
    ) {
        self.requestId = requestId
        self.action = action
        self.content = content
    }
}

public enum RemoteScrollMode: String, Codable, Equatable, Sendable {
    case history
    case terminal
}

public struct RemoteTerminalScreen: Codable, Equatable, Sendable {
    public let sessionId: String
    public let cols: Int
    public let rows: Int
    public let scrollMode: RemoteScrollMode
    public let historyStartLine: Int
    public let firstLine: Int
    public let liveTopLine: Int
    public let reset: Bool
    public let lines: [String]
    /// Kitty Unicode-placeholder images visible in `lines`, keyed to the exact
    /// bytes fetchable via `RemoteTerminalImageContract.path`. Optional only
    /// so older clients can decode screens encoded before this field existed
    /// — but a host that scans the full retained history (every host as of
    /// this writing) always encodes a *present* array here, `[]` included
    /// when nothing is currently placed. `nil` therefore means specifically
    /// "an older host that never scanned for images at all" (nothing can be
    /// concluded about what's actually on screen), while a present array —
    /// even empty — is the definitive, authoritative current set: a client
    /// can safely drop any previously-shown placement that isn't in it,
    /// rather than assuming it might still be there.
    public let images: [RemoteTerminalImagePlacement]?

    public init(
        sessionId: String,
        cols: Int,
        rows: Int,
        scrollMode: RemoteScrollMode,
        historyStartLine: Int,
        firstLine: Int,
        liveTopLine: Int,
        reset: Bool,
        lines: [String],
        images: [RemoteTerminalImagePlacement]? = nil
    ) {
        self.sessionId = sessionId
        self.cols = cols
        self.rows = rows
        self.scrollMode = scrollMode
        self.historyStartLine = historyStartLine
        self.firstLine = firstLine
        self.liveTopLine = liveTopLine
        self.reset = reset
        self.lines = lines
        self.images = images
    }
}

public struct RemoteClientMessage: Codable, Equatable, Sendable {
    public let type: String
    public let clientId: String?
    public let sessionId: String?
    public let requestId: String?
    public let conversationEpoch: String?
    public let delivery: RemoteControlDelivery?
    public let data: String?
    public let delta: Int?
    /// With `mark-read`, the `RemoteSessionSnapshot.unreadMarker` of the session as
    /// the client showed it. The host ignores the receipt once the session's marker
    /// has changed. Without it, as older clients send, the receipt always applies.
    public let unreadMarker: String?
    /// The project a `close-project` or `set-muted` control names.
    public let projectId: String?
    /// With `close-project`, the ids of the project's sessions as the client showed them.
    public let sessionIds: [String]?
    /// With `set-muted`, the setting wanted for the session or, when none is named, the project.
    public let muted: Bool?

    public init(
        type: String,
        clientId: String? = nil,
        sessionId: String? = nil,
        requestId: String? = nil,
        data: String? = nil,
        delta: Int? = nil,
        conversationEpoch: String? = nil,
        delivery: RemoteControlDelivery? = nil,
        unreadMarker: String? = nil,
        projectId: String? = nil,
        sessionIds: [String]? = nil,
        muted: Bool? = nil
    ) {
        self.type = type
        self.clientId = clientId
        self.sessionId = sessionId
        self.requestId = requestId
        self.conversationEpoch = conversationEpoch
        self.delivery = delivery
        self.data = data
        self.delta = delta
        self.unreadMarker = unreadMarker
        self.projectId = projectId
        self.sessionIds = sessionIds
        self.muted = muted
    }
}

public struct RemoteServerMessage<Value: Codable & Sendable>: Codable, Sendable {
    public let type: String
    public let data: Value

    public init(type: String, data: Value) {
        self.type = type
        self.data = data
    }
}
