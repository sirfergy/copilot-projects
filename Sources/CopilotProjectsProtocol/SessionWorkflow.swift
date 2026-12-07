import Foundation

public enum RemoteSessionActionKind: String, Codable, Sendable, CaseIterable {
    case send = "session-send"
    case abort = "session-abort"
    case restart = "session-restart"
    case setBudget = "set-session-budget"
    case answerBudget = "answer-session-budget"
    /// Delivers a queued prompt now: into the running turn, or as a turn when none is running.
    case queueSendNow = "session-queue-send-now"
    /// Takes a queued prompt back before Copilot starts it.
    case queueRemove = "session-queue-remove"
    /// Has Copilot rename the session, as its own `/rename <name>` does.
    case rename = "session-rename"
    /// Queues Copilot's own `/autopilot`, which switches the session's mode. Copilot runs it
    /// after a running turn; `RemoteSessionSnapshot.mode` then says what the mode is.
    case autopilot = "session-autopilot"
}

public enum RemotePromptMode: String, Codable, Sendable, CaseIterable {
    case enqueue
    case immediate

    public var title: String {
        switch self {
        case .enqueue: "Run after current task"
        case .immediate: "Steer current task"
        }
    }
}

public struct RemoteWorkflowActionResult: Equatable, Sendable {
    public let state: RemoteOperationState
    public let message: String?
    public let operationId: String?

    public init(state: RemoteOperationState, message: String? = nil, operationId: String? = nil) {
        self.state = state
        self.message = message
        self.operationId = operationId
    }
}

public struct RemotePendingMessage: Codable, Equatable, Sendable, Identifiable {
    public static let capability = "pending-messages-v1"

    public let messageId: String
    public let text: String
    public let mode: RemotePromptMode
    public var id: String { messageId }

    public init(messageId: String, text: String, mode: RemotePromptMode = .immediate) {
        self.messageId = messageId
        self.text = text
        self.mode = mode
    }

    /// The words for a queued prompt's two actions, and for one that has left the queue.
    public static let sendNowTitle = "Send now"
    public static let takeBackTitle = "Take back"
    public static let notQueuedMessage = "That prompt is no longer queued."
}

/// A closed set of user actions, not an arbitrary SDK RPC proxy.
public struct RemoteSessionAction: Codable, Equatable, Sendable {
    public let kind: RemoteSessionActionKind
    public var prompt: String?
    public var mode: RemotePromptMode?
    public var maxAiCredits: Double?
    public var requestId: String?
    public var additionalAiCredits: Double?
    public var attachmentIds: [String]?
    /// The queued prompt a queue action names: its `RemotePendingMessage.messageId`.
    public var messageId: String?
    /// The session's new name, for a rename.
    public var name: String?
    /// Which way the autopilot action switches: on or off. Nil toggles, as Copilot's bare `/autopilot` does.
    public var autopilot: Bool?

    public init(
        kind: RemoteSessionActionKind,
        prompt: String? = nil,
        mode: RemotePromptMode? = nil,
        maxAiCredits: Double? = nil,
        requestId: String? = nil,
        additionalAiCredits: Double? = nil,
        attachmentIds: [String]? = nil,
        messageId: String? = nil,
        name: String? = nil,
        autopilot: Bool? = nil
    ) {
        self.kind = kind
        self.prompt = prompt
        self.mode = mode
        self.maxAiCredits = maxAiCredits
        self.requestId = requestId
        self.additionalAiCredits = additionalAiCredits
        self.attachmentIds = attachmentIds
        self.messageId = messageId
        self.name = name
        self.autopilot = autopilot
    }

    /// Whether Copilot takes `name` for a session, once trimmed. Its answer to a name it
    /// refuses reads like any other failure, so such a name is never sent to it.
    public static func isValidSessionName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.utf16.count <= 100
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0 == "\"" }
    }
    public static let invalidSessionNameMessage = "Use a name of 100 characters or fewer, with no double quotes or tabs."

    public var isValid: Bool {
        let namesPrompt = messageId.map { !$0.isEmpty && $0.utf8.count <= 512 } ?? false
        guard kind == .queueSendNow || kind == .queueRemove ? namesPrompt : messageId == nil else {
            return false
        }
        guard kind == .rename ? name.map(Self.isValidSessionName) == true : name == nil else { return false }
        guard kind == .autopilot || autopilot == nil else { return false }
        if let attachmentIds {
            guard kind == .send, !attachmentIds.isEmpty,
                  attachmentIds.count <= RemoteAttachmentContract.maxImages,
                  Set(attachmentIds).count == attachmentIds.count,
                  attachmentIds.allSatisfy(RemoteAttachmentContract.validID) else { return false }
        }
        switch kind {
        case .send:
            guard let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  prompt.utf8.count <= 8_192, mode != nil else { return false }
            return maxAiCredits == nil && requestId == nil && additionalAiCredits == nil
        case .abort, .restart, .queueSendNow, .queueRemove, .rename, .autopilot:
            return prompt == nil && mode == nil && maxAiCredits == nil
                && requestId == nil && additionalAiCredits == nil
        case .setBudget:
            return prompt == nil && mode == nil && requestId == nil
                && additionalAiCredits == nil
                && (maxAiCredits.map { $0.isFinite && $0 >= 30 } ?? true)
        case .answerBudget:
            guard let requestId, !requestId.isEmpty, requestId.utf8.count <= 200 else { return false }
            return prompt == nil && mode == nil && maxAiCredits == nil
                && (additionalAiCredits.map { $0.isFinite && $0 > 0 } ?? true)
        }
    }
}

public struct RemoteBudgetRequest: Codable, Equatable, Sendable, Identifiable {
    public let requestId: String
    public let maxAiCredits: Double
    public let usedAiCredits: Double
    public var id: String { requestId }

    public init(requestId: String, maxAiCredits: Double, usedAiCredits: Double) {
        self.requestId = requestId
        self.maxAiCredits = maxAiCredits
        self.usedAiCredits = usedAiCredits
    }
}

public struct RemoteWorkflowAgent: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?

    public init(id: String, name: String, description: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
    }
}

public struct RemoteSessionWorkflow: Codable, Equatable, Sendable {
    public let version: Int
    /// When the tracker observed this, on the Mac's clock. Only the Mac judges
    /// freshness from it: remote snapshots carry 0 here and clients read `fresh`.
    public var observedAtMilliseconds: Int64
    public var capabilities: [String]
    public let sendReady: Bool
    /// Older trackers omit this field; only an explicit false admits a restart.
    public let restartRequested: Bool?
    public let totalAiCredits: Double?
    public let contextTokens: Int?
    public let contextTokenLimit: Int?
    public let limitsKnown: Bool
    public let maxAiCredits: Double?
    public let budgetRequest: RemoteBudgetRequest?
    public let agents: [RemoteWorkflowAgent]
    public let schedules: [String]
    public let error: String?
    public let imageAttachments: RemoteImageCapabilities?
    public let pendingMessages: [RemotePendingMessage]?
    /// Whether the Mac would act on this workflow, judged on its own clock each
    /// time it builds a remote snapshot. The gateway asks for one every couple
    /// of seconds, so this turns false within a poll of the observation passing
    /// `freshnessLimitMilliseconds`. Clients have no age check of their own:
    /// they use this, alongside `admits(_:)` and each action's other
    /// conditions. Absent from older hosts; trackers never set it.
    public var fresh: Bool?

    public init(
        version: Int = 1,
        observedAtMilliseconds: Int64,
        capabilities: [String],
        sendReady: Bool,
        restartRequested: Bool? = nil,
        totalAiCredits: Double? = nil,
        contextTokens: Int? = nil,
        contextTokenLimit: Int? = nil,
        limitsKnown: Bool = false,
        maxAiCredits: Double? = nil,
        budgetRequest: RemoteBudgetRequest? = nil,
        agents: [RemoteWorkflowAgent] = [],
        schedules: [String] = [],
        error: String? = nil,
        imageAttachments: RemoteImageCapabilities? = nil,
        pendingMessages: [RemotePendingMessage]? = nil,
        fresh: Bool? = nil
    ) {
        self.version = version
        self.observedAtMilliseconds = observedAtMilliseconds
        self.capabilities = capabilities
        self.sendReady = sendReady
        self.restartRequested = restartRequested
        self.totalAiCredits = totalAiCredits
        self.contextTokens = contextTokens
        self.contextTokenLimit = contextTokenLimit
        self.limitsKnown = limitsKnown
        self.maxAiCredits = maxAiCredits
        self.budgetRequest = budgetRequest
        self.agents = agents
        self.schedules = schedules
        self.error = error
        self.imageAttachments = imageAttachments
        self.pendingMessages = pendingMessages
        self.fresh = fresh
    }

    /// The prompts in Copilot's queue. A tracker that cannot see the queue offers no list, which is not an empty queue.
    public var queuedPrompts: [RemotePendingMessage]? {
        capabilities.contains(RemotePendingMessage.capability) ? pendingMessages ?? [] : nil
    }

    /// The oldest a workflow observation may be, in milliseconds, and still be fresh.
    public static let freshnessLimitMilliseconds: Int64 = 15_000

    /// Wall-clock freshness, for code running on the Mac that observed the workflow.
    /// Remote clients read `fresh`.
    public func isFresh(at date: Date = Date()) -> Bool {
        let age = date.timeIntervalSince1970 * 1_000 - Double(observedAtMilliseconds)
        return version == 1 && age >= 0 && age <= Double(Self.freshnessLimitMilliseconds)
    }

    public func supports(_ kind: RemoteSessionActionKind, at date: Date = Date()) -> Bool {
        isFresh(at: date) && admits(kind)
    }

    /// Whether this workflow takes `kind`, freshness aside: the tracker offers
    /// it and no restart is pending, and for a restart says so explicitly.
    public func admits(_ kind: RemoteSessionActionKind) -> Bool {
        capabilities.contains(kind.rawValue)
            && restartRequested != true && (kind != .restart || restartRequested == false)
    }
}
