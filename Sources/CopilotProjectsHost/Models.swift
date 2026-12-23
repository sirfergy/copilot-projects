import Foundation
import CopilotProjectsCore
import CopilotProjectsProtocol

/// A terminal session inside a project. Value type; the live terminal NSView lives
/// elsewhere (AppModel.controllers) and is keyed by `id`.
struct Session: Identifiable, Codable, Equatable {
    var id: String
    var title: String
    var cwd: String
    var hostId: String?
    var creationFingerprint: String?
    var pullRequestKeys: [String]? {
        didSet {
            verifiedPullRequestKeys = Self.canonicalPullRequestKeys(pullRequestKeys)
        }
    }
    var verifiedPullRequestKeys: [String]?
    var pendingLedgerPullRequestKeys: [String]?
    /// `set-pull-requests` named these: nothing collected is added to them. Persisted only while set.
    var pullRequestsAreSet = false
    var parentSessionId: String?
    /// This session is told of what its child sessions ask as a form, to answer it.
    /// Persisted only while off.
    var answersChildQuestions = true
    var startingPrompt: String? = nil
    /// Set while Copilot is stopped to free memory, or is being stopped or started
    /// again. Persisted only while set, so other sessions keep their saved shape.
    var parked: ParkedSession?
    /// The one line the session left the user with `ask-user`. Persisted only while set.
    var ask: String?
    /// The pull requests `watch-pull-requests` has the session told about, each by its key with the state the
    /// session was last told, in the word `list-status --json` prints. Persisted only while set.
    var pullRequestWatch: [String: String]? {
        // What the session was told of a pull request's checks is kept only while it watches the pull request.
        didSet {
            let told = pullRequestChecksTold?.filter { pullRequestWatch?[$0.key] != nil }
            pullRequestChecksTold = told?.isEmpty == false ? told : nil
        }
    }
    /// What the session was last told of the checks of a watched pull request's head, by its key: the reading
    /// as `PullRequestChecks` writes it. An entry goes when its pull request leaves the watch. Persisted only
    /// while set.
    var pullRequestChecksTold: [String: String]?
    /// The host posts none of this session's alerts; its row keeps its marks. Persisted only while set.
    var muted = false
    /// Persisted only while set, so unmarked sessions keep their saved shape.
    private var manuallyMarkedUnread: Bool?

    /// "Mark as Unread": a reminder to come back to this session. Unlike `hasUnread`,
    /// it survives relaunch, viewing other tabs in the project, and reactivating the
    /// app. Only navigating to the session or marking it read clears it.
    var markedUnread: Bool {
        get { manuallyMarkedUnread == true }
        set {
            manuallyMarkedUnread = newValue ? true : nil
            if newValue { unreadMarker = UUID().uuidString }
        }
    }

    /// Identifies what last made this session unread: a notification, a finished
    /// turn, or a manual mark gives it a new value. A remote client echoes the value
    /// it saw with its read receipt, so a receipt that arrives after something newer
    /// leaves that unread. Not persisted: sessions restored at launch share one value
    /// no earlier launch used, so receipts from before a restart never match.
    private(set) var unreadMarker = Session.launchUnreadMarker
    private static let launchUnreadMarker = UUID().uuidString

    /// Either an unseen notification or a manual mark. Drives the unread dot,
    /// project bell, Dock count, and the `unread` flag mirrored to remotes.
    var isUnread: Bool { hasUnread || markedUnread }

    /// A session showing an unread or finished indicator offers Mark as Read;
    /// any other offers Mark as Unread.
    var offersMarkAsRead: Bool { isUnread || finishedUnseen }

    // The elapsed-turn timer. Saved so a relaunch keeps a running turn's start, but a
    // change never saves on its own: on Nov 10, saving at every turn start and end
    // rewrote state.json at four times macOS's disk-write limit. The quit save, or a
    // save made for another reason, records them.
    var runningStartedAtMilliseconds: Int64? = nil
    var runningRequestIdentity: String? = nil

    // Transient (not persisted): reset on load.
    /// What the session's tracker says it is doing, written only by
    /// `AppModel.reconcileStatus`. Waiting means its tracker lists pending input.
    var status: SessionStatus = .idle
    /// The forms the session asks that its parent has, by request id. Written at each status pass of a
    /// wait. The id of a form that is no longer listed counts for nothing.
    var parentHeldForms: Set<String> = []
    /// The session's parent has every question the session asks, and there is one, the session lists no
    /// permission request and no alert of a question of its own stands, so its wait has no question and no
    /// permission request to alert the user of. Written at each status pass of a wait, and read only of
    /// a wait that goes on.
    var parentHasQuestions = false
    var hasUnread: Bool = false {
        didSet { if hasUnread { unreadMarker = UUID().uuidString } }
    }
    /// The agent went active → idle while you weren't looking at this session, so it
    /// has finished and is waiting for you to come back. Cleared when you view it.
    var finishedUnseen: Bool = false {
        didSet { if finishedUnseen { unreadMarker = UUID().uuidString } }
    }
    var turnCompleted: Bool = false
    /// copilot is waiting on its own background agents (it reports this via a
    /// "Copilot: Waiting for background agents" terminal title). Surfaced as a tab/
    /// sidebar indicator instead of letting that title clobber the tab's real name.
    var backgroundAgentsActive: Bool = false
    var scheduledTurnActive: Bool = false
    var agentActivity: AgentActivitySnapshot?
    var trackerWarning: String? = nil
    var memoryUsageBytes: Int64? = nil

    var activeSubagentCount: Int { agentActivity?.activeSubagents.count ?? 0 }
    var schedules: [TrackedSchedule] { agentActivity?.schedules ?? [] }
    var inAutopilot: Bool { agentActivity?.mode == "autopilot" }
    /// How many prompts wait in Copilot's queue until the session's turn, agents and shells end. A steer on its
    /// way into the turn is not one of them.
    var enqueuedPromptCount: Int {
        agentActivity?.workflow?.queuedPrompts?.filter { $0.mode == .enqueue }.count ?? 0
    }
    var hasBackgroundWork: Bool {
        backgroundAgentsActive || scheduledTurnActive || activeSubagentCount > 0
    }
    /// A pending structured `ask_user` or schema `elicitation` awaiting an answer.
    /// These are answered via their own card, so a free-form remote prompt must
    /// never be injected over one.
    var hasPendingQuestions: Bool {
        (agentActivity?.trackedUserInputs?.isEmpty == false)
            || (agentActivity?.trackedElicitations?.isEmpty == false)
    }
    var hasPendingInput: Bool { agentActivity?.hasPendingInput == true }

    var effectiveRunningStartedAtMilliseconds: Int64? {
        status == .running ? runningStartedAtMilliseconds : nil
    }

    /// When the earliest question the session waits on was asked. A session that does not wait has none, whatever
    /// its tracker still lists, and neither has a wait on a permission request alone, which carries no time.
    var questionAskedAtMilliseconds: Int64? {
        guard status == .waiting, let asked = agentActivity?.oldestQuestionAskedAt else { return nil }
        return Int64(asked.timeIntervalSince1970 * 1_000)
    }

    static let activityPullRequestPolicyToken = "policy:strict-v1"
    static let pullRequestLimit = 3

    var effectivePullRequestKeys: [String] {
        let collected = pullRequestsAreSet ? [] : (agentActivity?.pullRequestKeys ?? [])
            + (startingPrompt.map { RemotePullRequestsContract.extractKeys(from: $0, limit: 3) } ?? [])
        return Self.canonicalPullRequestKeys((pullRequestKeys ?? []) + collected, limit: Self.pullRequestLimit) ?? []
    }

    mutating func sanitizePersistedPullRequestKeys(
        projectId: String? = nil,
        copilotSessionId: String? = nil,
        ledgerRecords: [SessionCreationRecord]? = []
    ) {
        let hasPendingCandidates = verifiedPullRequestKeys == nil
            || pendingLedgerPullRequestKeys?.isEmpty == false
        let combined = (pullRequestKeys ?? [])
            + (hasPendingCandidates ? (pendingLedgerPullRequestKeys ?? []) : [])
        guard let canonicalKeys = Self.canonicalPullRequestKeys(combined) else {
            pendingLedgerPullRequestKeys = nil
            pullRequestKeys = nil
            return
        }
        var probe = self
        probe.pullRequestKeys = canonicalKeys
        probe.verifiedPullRequestKeys = verifiedPullRequestKeys
        let filtered = probe.sanitizedPersistedPullRequestKeys(
            projectId: projectId,
            copilotSessionId: copilotSessionId,
            ledgerRecords: ledgerRecords ?? []
        ) ?? []
        if hasPendingCandidates {
            let unverified = canonicalKeys.filter { !filtered.contains($0) }
            pendingLedgerPullRequestKeys = unverified.isEmpty ? nil : unverified
        } else {
            pendingLedgerPullRequestKeys = nil
        }
        pullRequestKeys = filtered.isEmpty ? nil : filtered
    }

    func sanitizedPersistedPullRequestKeys(
        projectId: String? = nil,
        copilotSessionId: String? = nil,
        ledgerRecords: [SessionCreationRecord] = []
    ) -> [String]? {
        guard let canonicalKeys = Self.canonicalPullRequestKeys(pullRequestKeys) else { return nil }
        if verifiedPullRequestKeys == nil,
           creationFingerprint == "original" || creationFingerprint?.hasPrefix("pull-requests:") == true {
            return canonicalKeys
        }
        let checkFingerprints = verifiedPullRequestKeys == nil
            || pendingLedgerPullRequestKeys?.isEmpty == false
        let verifiedKeys = Set(Self.canonicalPullRequestKeys(verifiedPullRequestKeys) ?? [])
            .union(
                checkFingerprints
                    ? Self.fingerprintVerifiedKeys(
                        canonicalKeys: canonicalKeys,
                        creationFingerprint: creationFingerprint,
                        projectId: projectId,
                        startingPrompt: startingPrompt,
                        copilotSessionId: copilotSessionId,
                        ledgerRecords: ledgerRecords
                    )
                    : []
            )
        let promptKeys = Set(
            startingPrompt.map { RemotePullRequestsContract.extractKeys(from: $0, limit: 3) } ?? []
        )
        let filtered = canonicalKeys.filter { canonical in
            verifiedKeys.contains(canonical)
                || promptKeys.contains(canonical)
                || Self.title(title, matchesPullRequestKey: canonical, allKeys: canonicalKeys)
        }
        return filtered.isEmpty ? nil : filtered
    }

    private static func fingerprintVerifiedKeys(
        canonicalKeys: [String],
        creationFingerprint: String?,
        projectId: String?,
        startingPrompt: String?,
        copilotSessionId: String?,
        ledgerRecords: [SessionCreationRecord]
    ) -> Set<String> {
        let cid = copilotSessionId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var targets: [(projectId: String, fingerprint: String)] = []
        if let projectId, !projectId.isEmpty, let creationFingerprint, !creationFingerprint.isEmpty {
            targets.append((projectId, creationFingerprint))
        }
        for record in ledgerRecords {
            if let fp = record.creationFingerprint, !fp.isEmpty, !record.projectId.isEmpty {
                targets.append((record.projectId, fp))
            }
        }
        guard !targets.isEmpty else { return [] }
        let bounded = Array(canonicalKeys.prefix(12))
        var subsets: [[String]] = [canonicalKeys] + canonicalKeys.map { [$0] }
        if let promptBatch = startingPrompt.map({
            RemotePullRequestsContract.extractKeys(from: $0, limit: RemotePullRequestsContract.maximumKeys)
        }), !promptBatch.isEmpty {
            subsets.append(promptBatch)
        }
        for mask in 1..<(1 << bounded.count) {
            let sub = bounded.enumerated().compactMap { (mask & (1 << $0.offset)) != 0 ? $0.element : nil }
            subsets.append(sub)
            if canonicalKeys.count > bounded.count, sub.count <= 5 {
                let drop = Set(sub)
                subsets.append(canonicalKeys.filter { !drop.contains($0) })
            }
        }
        let pairBound = min(canonicalKeys.count, 16)
        for i in 0..<pairBound where i + 1 < pairBound {
            for j in (i + 1)..<pairBound {
                subsets.append([canonicalKeys[i], canonicalKeys[j]])
            }
        }
        let sliceBound = min(canonicalKeys.count, 20)
        if sliceBound >= 2 {
            for start in 0..<(sliceBound - 1) {
                for end in (start + 2)...sliceBound {
                    subsets.append(Array(canonicalKeys[start..<end]))
                }
            }
        }
        let fingerprintsByProject = Dictionary(grouping: targets, by: { $0.projectId })
            .mapValues { Set($0.map { $0.fingerprint }) }
        let requestId = UUID()
        let allKeys = Set(canonicalKeys)
        var matched: Set<String> = []
        for subset in subsets where !subset.isEmpty {
            for (projectId, fingerprints) in fingerprintsByProject {
                let startFP = SessionCreationRecord.pullRequestFingerprint(
                    .init(requestId: requestId, kind: "start", projectId: projectId, pullRequestKeys: subset)
                )
                if fingerprints.contains(startFP) {
                    matched.formUnion(subset)
                } else if let cid, !cid.isEmpty {
                    let resumeFP = SessionCreationRecord.pullRequestFingerprint(
                        .init(
                            requestId: requestId, kind: "resume", projectId: projectId,
                            pullRequestKeys: subset, copilotSessionId: cid
                        )
                    )
                    if fingerprints.contains(resumeFP) {
                        matched.formUnion(subset)
                    }
                }
                if allKeys.isSubset(of: matched) { return matched }
            }
        }
        return matched
    }

    static func canonicalPullRequestKeys(_ keys: [String]?, limit: Int = .max) -> [String]? {
        guard let keys, !keys.isEmpty, limit > 0 else { return nil }
        var result: [String] = []
        var seen: Set<String> = []
        for raw in keys {
            guard let canonical = RemotePullRequestsContract.canonicalKey(raw),
                  seen.insert(canonical).inserted else { continue }
            result.append(canonical)
            if result.count >= limit { break }
        }
        return result.isEmpty ? nil : result
    }

    private static func title(
        _ title: String,
        matchesPullRequestKey canonicalKey: String,
        allKeys: [String]
    ) -> Bool {
        let escapedKey = NSRegularExpression.escapedPattern(for: canonicalKey)
        let fullPattern = #"(?<![A-Za-z0-9_./-])"# + escapedKey + #"(?![A-Za-z0-9_%-])"#
        return title.range(of: fullPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The latest request failed and the session has been idle since.
    var failedRequest: TranscriptTurnError? {
        status == .idle ? agentActivity?.remoteLastError() : nil
    }

    var requiresEndConfirmation: Bool {
        status != .idle || hasBackgroundWork || !schedules.isEmpty || hasPendingInput
    }

    /// The state shown beside a session's name.
    var attentionLabel: String {
        if let parked { return parked.label }
        switch attention {
        case .waiting: return "Waiting for input"
        case .failed: return "Request failed"
        case .asks: return status == .running ? "Running" : "Asks you"
        case .ready: return "Finished"
        case .unread, nil: return status == .running ? "Running" : "Idle"
        }
    }

    /// What this session needs from the user. Remote snapshots publish it, and
    /// the sidebar and Next Session Needing Attention read it.
    var attention: RemoteSessionAttention.Kind? {
        if status == .waiting { return .waiting }
        if failedRequest != nil { return .failed }
        if ask != nil { return .asks }
        if status == .idle && finishedUnseen { return .ready }
        return isUnread ? .unread : nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, cwd, hostId, creationFingerprint, pullRequestKeys, verifiedPullRequestKeys
        case pendingLedgerPullRequestKeys, parentSessionId, startingPrompt, parked, ask
        case answersChildQuestions, pullRequestsAreSet, pullRequestWatch, pullRequestChecksTold
        case runningStartedAtMilliseconds, runningRequestIdentity, muted
        case manuallyMarkedUnread = "markedUnread"
    }

    private static let encodedStartingPromptPrefix = "b64:"

    init(
        id: String = UUID().uuidString,
        title: String,
        cwd: String,
        hostId: String? = nil,
        creationFingerprint: String? = nil,
        pullRequestKeys: [String]? = nil,
        verifiedPullRequestKeys: [String]? = nil,
        parentSessionId: String? = nil,
        startingPrompt: String? = nil,
        memoryUsageBytes: Int64? = nil
    ) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.hostId = hostId
        self.creationFingerprint = creationFingerprint
        self.pullRequestKeys = pullRequestKeys
        self.verifiedPullRequestKeys = Self.canonicalPullRequestKeys(verifiedPullRequestKeys ?? pullRequestKeys)
        self.parentSessionId = parentSessionId
        self.startingPrompt = startingPrompt
        self.memoryUsageBytes = memoryUsageBytes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.cwd = try container.decode(String.self, forKey: .cwd)
        self.hostId = try container.decodeIfPresent(String.self, forKey: .hostId)
        self.creationFingerprint = try container.decodeIfPresent(String.self, forKey: .creationFingerprint)
        self.pullRequestKeys = try container.decodeIfPresent([String].self, forKey: .pullRequestKeys)
        self.verifiedPullRequestKeys = Self.canonicalPullRequestKeys(
            try container.decodeIfPresent([String].self, forKey: .verifiedPullRequestKeys)
        )
        self.pendingLedgerPullRequestKeys = Self.canonicalPullRequestKeys(
            try container.decodeIfPresent([String].self, forKey: .pendingLedgerPullRequestKeys)
        )
        self.parentSessionId = try container.decodeIfPresent(String.self, forKey: .parentSessionId)
        self.answersChildQuestions = try container.decodeIfPresent(Bool.self, forKey: .answersChildQuestions) ?? true
        self.pullRequestsAreSet = try container.decodeIfPresent(Bool.self, forKey: .pullRequestsAreSet) ?? false
        self.muted = try container.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        if let rawPrompt = try container.decodeIfPresent(String.self, forKey: .startingPrompt) {
            if rawPrompt.hasPrefix(Self.encodedStartingPromptPrefix),
               let data = Data(base64Encoded: String(rawPrompt.dropFirst(Self.encodedStartingPromptPrefix.count))),
               let decoded = String(data: data, encoding: .utf8) {
                self.startingPrompt = decoded
            } else {
                self.startingPrompt = rawPrompt
            }
        } else {
            self.startingPrompt = nil
        }
        self.manuallyMarkedUnread = try container.decodeIfPresent(Bool.self, forKey: .manuallyMarkedUnread)
        // An unreadable record leaves an ordinary tab, which resumes when shown.
        self.parked = try? container.decodeIfPresent(ParkedSession.self, forKey: .parked)
        self.ask = try container.decodeIfPresent(String.self, forKey: .ask)
        self.pullRequestWatch = try container.decodeIfPresent([String: String].self, forKey: .pullRequestWatch)
        self.pullRequestChecksTold = try container.decodeIfPresent([String: String].self, forKey: .pullRequestChecksTold)
        self.runningStartedAtMilliseconds = try container.decodeIfPresent(Int64.self, forKey: .runningStartedAtMilliseconds)
        self.runningRequestIdentity = try container.decodeIfPresent(String.self, forKey: .runningRequestIdentity)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(cwd, forKey: .cwd)
        try container.encodeIfPresent(hostId, forKey: .hostId)
        try container.encodeIfPresent(creationFingerprint, forKey: .creationFingerprint)
        try container.encodeIfPresent(pullRequestKeys, forKey: .pullRequestKeys)
        try container.encodeIfPresent(verifiedPullRequestKeys, forKey: .verifiedPullRequestKeys)
        try container.encodeIfPresent(pendingLedgerPullRequestKeys, forKey: .pendingLedgerPullRequestKeys)
        try container.encodeIfPresent(parentSessionId, forKey: .parentSessionId)
        if !answersChildQuestions { try container.encode(false, forKey: .answersChildQuestions) }
        if pullRequestsAreSet { try container.encode(true, forKey: .pullRequestsAreSet) }
        if muted { try container.encode(true, forKey: .muted) }
        if let startingPrompt, !startingPrompt.isEmpty {
            let encoded = Self.encodedStartingPromptPrefix + Data(startingPrompt.utf8).base64EncodedString()
            try container.encode(encoded, forKey: .startingPrompt)
        }
        try container.encodeIfPresent(manuallyMarkedUnread, forKey: .manuallyMarkedUnread)
        try container.encodeIfPresent(parked, forKey: .parked)
        try container.encodeIfPresent(ask, forKey: .ask)
        try container.encodeIfPresent(pullRequestWatch, forKey: .pullRequestWatch)
        try container.encodeIfPresent(pullRequestChecksTold, forKey: .pullRequestChecksTold)
        try container.encodeIfPresent(runningStartedAtMilliseconds, forKey: .runningStartedAtMilliseconds)
        try container.encodeIfPresent(runningRequestIdentity, forKey: .runningRequestIdentity)
    }
}

/// Copilot stopped to free memory. The session keeps its row, transcript and
/// resume marker, and Copilot starts again in the same row.
struct ParkedSession: Codable, Equatable {
    enum State: String, Codable {
        case parking, parked, resuming, failed
    }

    var state: State
    /// When this state began. Also identifies one park or resume attempt.
    var sinceMilliseconds: Int64
    /// The CLI and tracker a park stopped, kept until they are seen gone.
    var processes: [TranscriptController.CloseProcessIdentity] = []

    var label: String {
        switch state {
        case .parking: "Parking…"
        case .parked: "Parked"
        case .resuming: "Resuming…"
        case .failed: "Couldn't resume"
        }
    }
}

/// Rollup of a parent session's child sessions for sidebar disclosure UI.
struct SessionChildSummary: Equatable, Sendable {
    var totalCount: Int
    var runningCount: Int = 0
    var waitingCount: Int = 0
    var failedCount: Int = 0
    var parkedCount: Int = 0

    init(children: [Session]) {
        self.totalCount = children.count
        self.runningCount = children.filter { $0.status == .running }.count
        self.waitingCount = children.filter { $0.status == .waiting }.count
        self.failedCount = children.filter { $0.failedRequest != nil }.count
        self.parkedCount = children.filter { $0.parked?.state == .parked }.count
    }

    var label: String {
        let base = "\(totalCount) child\(totalCount == 1 ? "" : "ren")"
        var details: [String] = []
        if runningCount > 0 { details.append("\(runningCount) running") }
        if waitingCount > 0 { details.append("\(waitingCount) waiting") }
        if failedCount > 0 { details.append("\(failedCount) failed") }
        if parkedCount > 0 { details.append("\(parkedCount) parked") }
        return details.isEmpty ? base : "\(base) · \(details.joined(separator: ", "))"
    }
}

/// A visible row in `SessionList`, after applying single-level parent/child
/// grouping, disclosure state, and auto-peek rules.
struct SessionDisplayItem: Equatable, Identifiable {
    let session: Session
    let effectiveParentSessionId: String?
    let childSummary: SessionChildSummary?
    let isExpanded: Bool

    var id: String { session.id }
    var isChild: Bool { effectiveParentSessionId != nil }
}

/// A project groups sessions and owns a default working directory.
struct Project: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var cwd: String
    var defaultHostId: String?
    /// The model a new Copilot session here starts on when its launch names none.
    var defaultModelId: String?
    /// A turn that finishes in this project keeps its dot and posts no alert, unless its request
    /// failed. Persisted only while set, so other projects keep their saved shape.
    var quiet: Bool {
        get { quietFlag == true }
        set { quietFlag = newValue ? true : nil }
    }
    private var quietFlag: Bool?
    /// The host posts none of this project's sessions' alerts; their rows keep their marks. Persisted only while set.
    var muted: Bool {
        get { mutedFlag == true }
        set { mutedFlag = newValue ? true : nil }
    }
    private var mutedFlag: Bool?
    var sessions: [Session]
    var selectedSessionId: String?
    var creationFingerprint: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, cwd, defaultHostId, defaultModelId, sessions, selectedSessionId, creationFingerprint
        case quietFlag = "quiet"
        case mutedFlag = "muted"
    }

    init(id: String = UUID().uuidString,
         name: String,
         cwd: String,
         defaultHostId: String? = nil,
         sessions: [Session] = [],
         selectedSessionId: String? = nil,
         creationFingerprint: String? = nil) {
        self.id = id
        self.name = name
        self.cwd = cwd
        self.defaultHostId = defaultHostId
        self.sessions = sessions
        self.selectedSessionId = selectedSessionId
        self.creationFingerprint = creationFingerprint
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.cwd = try container.decode(String.self, forKey: .cwd)
        self.defaultHostId = try container.decodeIfPresent(String.self, forKey: .defaultHostId)
        self.defaultModelId = try container.decodeIfPresent(String.self, forKey: .defaultModelId)
        self.quietFlag = try container.decodeIfPresent(Bool.self, forKey: .quietFlag)
        self.mutedFlag = try container.decodeIfPresent(Bool.self, forKey: .mutedFlag)
        self.sessions = try container.decode([Session].self, forKey: .sessions)
        self.selectedSessionId = try container.decodeIfPresent(String.self, forKey: .selectedSessionId)
        self.creationFingerprint = try container.decodeIfPresent(String.self, forKey: .creationFingerprint)
        normalizeParentSessions()
    }
}

extension Project {
    /// Project-level rollup for the CLI/status text (idle | running | waiting).
    var aggregateStatus: SessionStatus {
        if sessions.contains(where: { $0.status == .waiting }) { return .waiting }
        if sessions.contains(where: { $0.status == .running }) { return .running }
        return .idle
    }

    var runningCount: Int { sessions.filter { $0.status == .running }.count }
    var waitingCount: Int { sessions.filter { $0.status == .waiting }.count }
    var backgroundWorkCount: Int { sessions.filter(\.hasBackgroundWork).count }
    var scheduledCount: Int { sessions.filter { !$0.schedules.isEmpty }.count }
    var failedCount: Int { sessions.filter { $0.failedRequest != nil }.count }
    var askingCount: Int { sessions.filter { $0.ask != nil }.count }
    var parkedCount: Int { sessions.filter { $0.parked?.state == .parked }.count }
    var hasUnread: Bool { sessions.contains { $0.isUnread } }
    var hasBackgroundWork: Bool { backgroundWorkCount > 0 }

    /// Resolves `candidateParentId` to a root (top-level) session ID within this
    /// project's `sessions`, walking up any multi-hop chain so the hierarchy is
    /// strictly single-level. Returns `nil` when `candidateParentId` is missing
    /// from this project, equals `sessionId`, or participates in a cycle.
    func resolvedParentSessionId(
        for candidateParentId: String?,
        excluding sessionId: String? = nil
    ) -> String? {
        guard let candidate = candidateParentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty,
              candidate != sessionId else {
            return nil
        }
        let sessionsById = Dictionary(
            sessions.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return Self.resolveParentSessionId(
            candidate,
            excluding: sessionId,
            sessionsById: sessionsById
        )
    }

    private static func resolveParentSessionId(
        _ candidate: String,
        excluding sessionId: String?,
        sessionsById: [String: Session]
    ) -> String? {
        guard sessionsById[candidate] != nil else { return nil }
        var currentId = candidate
        var visited: Set<String> = [currentId]
        if let sessionId { visited.insert(sessionId) }
        while let rawNext = sessionsById[currentId]?.parentSessionId?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawNext.isEmpty {
            if !visited.insert(rawNext).inserted {
                return nil
            }
            guard sessionsById[rawNext] != nil else { break }
            currentId = rawNext
        }
        return currentId
    }

    /// Effective root parent session ID for `sessionId` within this project, or
    /// `nil` if `sessionId` is a top-level session.
    func effectiveParentSessionId(for sessionId: String) -> String? {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let rawParent = session.parentSessionId else { return nil }
        return resolvedParentSessionId(for: rawParent, excluding: sessionId)
    }

    /// Map of session ID to effective root parent session ID for all child
    /// sessions in this project, computed with a single lookup table.
    func effectiveParentSessionIdsBySessionId() -> [String: String] {
        guard sessions.contains(where: { $0.parentSessionId != nil }) else { return [:] }
        let sessionsById = Dictionary(
            sessions.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var result: [String: String] = [:]
        for session in sessions {
            guard let candidate = session.parentSessionId?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidate.isEmpty,
                  candidate != session.id,
                  let rootId = Self.resolveParentSessionId(
                      candidate,
                      excluding: session.id,
                      sessionsById: sessionsById
                  ) else { continue }
            result[session.id] = rootId
        }
        return result
    }

    mutating func normalizeParentSessions(removingParentId removedId: String? = nil) {
        let effectiveParents = effectiveParentSessionIdsBySessionId()
        for index in sessions.indices {
            let root = effectiveParents[sessions[index].id]
            sessions[index].parentSessionId = (root == removedId) ? nil : root
        }
    }

    /// Whether `sessionId` can be grouped under `parentId`: `parentId` is a
    /// different top-level session in this project, not already `sessionId`'s
    /// effective parent, and `sessionId` has no children of its own.
    func canGroupSession(
        _ sessionId: String,
        underParent parentId: String,
        effectiveParents: [String: String]? = nil
    ) -> Bool {
        guard sessionId != parentId,
              sessions.contains(where: { $0.id == sessionId }),
              sessions.contains(where: { $0.id == parentId }) else {
            return false
        }
        let resolvedParents = effectiveParents ?? effectiveParentSessionIdsBySessionId()
        return resolvedParents[parentId] == nil
            && resolvedParents[sessionId] != parentId
            && !resolvedParents.values.contains(sessionId)
    }

    /// Whether a child session should auto-peek while its parent is collapsed.
    func shouldAutoPeekChild(_ child: Session) -> Bool {
        child.id == selectedSessionId || child.status == .waiting || child.ask != nil
    }

    /// Ordered rows to render in `SessionList`: top-level sessions in project order,
    /// each immediately followed by all of its children when expanded or its
    /// auto-peeked children when collapsed.
    func sessionDisplayItems(expandedParentIds: Set<String>) -> [SessionDisplayItem] {
        let effectiveParents = effectiveParentSessionIdsBySessionId()
        var childrenByParentId: [String: [Session]] = [:]
        var topLevelSessions: [Session] = []
        for session in sessions {
            if let parentId = effectiveParents[session.id] {
                childrenByParentId[parentId, default: []].append(session)
            } else {
                topLevelSessions.append(session)
            }
        }
        var items: [SessionDisplayItem] = []
        for session in topLevelSessions {
            let children = childrenByParentId[session.id] ?? []
            let summary = children.isEmpty ? nil : SessionChildSummary(children: children)
            let isExpanded = !children.isEmpty && expandedParentIds.contains(session.id)
            items.append(SessionDisplayItem(
                session: session,
                effectiveParentSessionId: nil,
                childSummary: summary,
                isExpanded: isExpanded
            ))
            let visibleChildren = isExpanded ? children : children.filter(shouldAutoPeekChild)
            for child in visibleChildren {
                items.append(SessionDisplayItem(
                    session: child,
                    effectiveParentSessionId: session.id,
                    childSummary: nil,
                    isExpanded: false
                ))
            }
        }
        return items
    }
}

/// On-disk shape of the app state.
struct PersistedState: Codable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var projects: [Project]
    var selectedProjectId: String?

    init(projects: [Project], selectedProjectId: String?) {
        self.schemaVersion = Self.currentSchemaVersion
        self.projects = projects
        self.selectedProjectId = selectedProjectId
    }
}

/// Interactive categories in `FleetStatusBar`.
enum FleetActivityKind: String, CaseIterable, Equatable, Sendable {
    case running
    case background
    case scheduled
    case waiting
    case failed
    case asks
    case ready

    func matches(_ session: Session) -> Bool {
        switch self {
        case .running: return session.status == .running
        case .background: return session.hasBackgroundWork
        case .scheduled: return !session.schedules.isEmpty
        case .waiting: return session.status == .waiting
        case .failed: return session.failedRequest != nil
        case .asks: return session.ask != nil
        case .ready: return session.finishedUnseen
        }
    }
}

/// Which number-key overlay to show while a modifier is held.
enum NumberHint {
    case none      // nothing held
    case projects  // ⌘ held → number badges on projects
    case tabs      // ⌃ held → number badges on session tabs
}

/// Bounded Back/Forward history of visited sessions across all projects.
struct SessionNavigationHistory: Equatable, Sendable {
    static let maxEntries = 100
    static let maxMenuEntries = 10
    private(set) var entries: [String] = []
    private(set) var index: Int? = nil
    private(set) var isCurrentEntryDisplayed = false

    var canGoBack: Bool { backTarget != nil }

    var canGoForward: Bool { forwardTarget != nil }

    var backTarget: String? {
        guard let index, entries.indices.contains(index) else { return nil }
        if isCurrentEntryDisplayed {
            guard index > 0 else { return nil }
            return entries[index - 1]
        }
        return entries[index]
    }

    var forwardTarget: String? {
        guard let index, entries.indices.contains(index + 1) else { return nil }
        return entries[index + 1]
    }

    /// Up to `limit` previous entries in the back stack, most recent first.
    func backEntries(limit: Int = Self.maxMenuEntries) -> [(index: Int, sessionId: String)] {
        guard limit > 0, let index, entries.indices.contains(index) else { return [] }
        let upperBound = isCurrentEntryDisplayed ? index : index + 1
        guard upperBound > 0 else { return [] }
        return (0..<upperBound).reversed().prefix(limit).map { (index: $0, sessionId: entries[$0]) }
    }

    /// Up to `limit` upcoming entries in the forward stack, nearest first.
    func forwardEntries(limit: Int = Self.maxMenuEntries) -> [(index: Int, sessionId: String)] {
        guard limit > 0, let index else { return [] }
        let lowerBound = max(0, index + 1)
        guard lowerBound < entries.count else { return [] }
        return (lowerBound..<entries.count).prefix(limit).map { (index: $0, sessionId: entries[$0]) }
    }

    mutating func prune(validSessionIds: Set<String>) {
        guard !entries.isEmpty else {
            index = nil
            isCurrentEntryDisplayed = false
            return
        }
        let displayedId: String? = if isCurrentEntryDisplayed, let index, entries.indices.contains(index) {
            entries[index]
        } else {
            nil
        }
        let targetIndex = index ?? (entries.count - 1)
        var nextEntries: [String] = []
        var nextIndex: Int? = nil
        for (offset, id) in entries.enumerated() where validSessionIds.contains(id) {
            if nextEntries.last != id {
                nextEntries.append(id)
            }
            if offset <= targetIndex {
                nextIndex = nextEntries.count - 1
            } else if nextIndex == nil {
                nextIndex = -1
            }
        }
        entries = nextEntries
        index = nextEntries.isEmpty ? nil : nextIndex
        if let displayedId, let index, entries.indices.contains(index), entries[index] == displayedId {
            isCurrentEntryDisplayed = true
        } else {
            isCurrentEntryDisplayed = false
        }
    }

    mutating func reconcile(validSessionIds: Set<String>, currentSessionId: String?) {
        prune(validSessionIds: validSessionIds)
        guard let currentSessionId, validSessionIds.contains(currentSessionId) else {
            isCurrentEntryDisplayed = false
            return
        }
        if let index, entries.indices.contains(index), entries[index] == currentSessionId {
            isCurrentEntryDisplayed = true
            return
        }
        if let index, index + 1 < entries.count {
            entries.removeSubrange(max(0, index + 1)...)
        }
        if entries.last != currentSessionId {
            entries.append(currentSessionId)
        }
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        index = entries.indices.last
        isCurrentEntryDisplayed = true
    }

    mutating func goBack(validSessionIds: Set<String>) -> String? {
        prune(validSessionIds: validSessionIds)
        guard let current = index, entries.indices.contains(current) else { return nil }
        if isCurrentEntryDisplayed {
            guard current > 0 else { return nil }
            index = current - 1
            return entries[current - 1]
        }
        isCurrentEntryDisplayed = true
        return entries[current]
    }

    mutating func goForward(validSessionIds: Set<String>) -> String? {
        prune(validSessionIds: validSessionIds)
        guard let current = index, entries.indices.contains(current + 1) else { return nil }
        index = current + 1
        isCurrentEntryDisplayed = true
        return entries[current + 1]
    }

    mutating func goTo(index targetIndex: Int, validSessionIds: Set<String>) -> String? {
        guard entries.indices.contains(targetIndex) else {
            prune(validSessionIds: validSessionIds)
            return nil
        }
        let targetId = entries[targetIndex]
        guard validSessionIds.contains(targetId) else {
            prune(validSessionIds: validSessionIds)
            return nil
        }
        index = targetIndex
        isCurrentEntryDisplayed = true
        prune(validSessionIds: validSessionIds)
        return targetId
    }
}

/// One entry in the Back or Forward right-click history menu.
struct SessionHistoryMenuItem: Equatable, Identifiable, Sendable {
    let index: Int
    let projectId: String
    let projectName: String
    let sessionId: String
    let sessionTitle: String

    var id: Int { index }

    var menuTitle: String {
        "\(sessionTitle) — \(projectName)"
    }
}
