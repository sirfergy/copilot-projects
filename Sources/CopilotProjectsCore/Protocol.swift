import Foundation
import CopilotProjectsProtocol
import SessionDomain

/// Lifecycle status a session can report. Mirrors cmux's running/idle/needsInput.
public typealias SessionStatus = SessionDomain.SessionStatus

public typealias StatusNotificationKind =
    CopilotProjectsProtocol.StatusNotificationKind

/// A single request sent over the control socket as one line of JSON.
public struct ControlRequest: Codable, Sendable {
    public var command: String
    public var projectId: String?
    public var sessionId: String?
    public var copilotSessionId: String?
    public var text: String?
    public var title: String?
    public var body: String?
    public var name: String?
    public var cwd: String?
    public var path: String?
    public var action: String?
    public var requestId: String?
    public var prompt: String?
    /// How `send-session-prompt` delivers its prompt. Absent means `.enqueue`.
    public var promptMode: RemotePromptMode?
    /// The session whose terminal `send-session-prompt` was run in, which the app names in a
    /// first line before the prompt. Absent for a prompt sent from outside any session.
    public var senderSessionId: String?
    public var hostId: String?
    public var parentSessionId: String?
    /// The queued prompt `queued-prompts` acts on.
    public var messageId: String?
    /// The model `set-session-model` switches to, or `new-copilot-session` starts
    /// Copilot with, and the reasoning effort and context size chosen with it.
    public var model: String?
    public var reasoningEffort: String?
    public var contextTier: String?
    /// The prompt template `new-copilot-session` puts before its prompt, and
    /// whether it starts Copilot in autopilot.
    public var promptTemplate: String?
    public var autopilot: Bool?
    /// Whether `resume-copilot-session` leaves the selection alone in a project that has
    /// tabs. Absent means a tab it opens takes the selection.
    public var keepSelection: Bool?

    public init(command: String) {
        self.command = command
    }
}

/// The response sent back over the control socket as one line of JSON.
public struct ControlResponse: Codable, Sendable {
    public var ok: Bool
    public var error: String?
    public var text: String?
    /// Stable machine-readable outcome for commands whose callers branch on it.
    public var code: String?

    public init(ok: Bool, error: String? = nil, text: String? = nil, code: String? = nil) {
        self.ok = ok
        self.error = error
        self.text = text
        self.code = code
    }

    public static func success(_ text: String? = nil, code: String? = nil) -> ControlResponse {
        ControlResponse(ok: true, text: text, code: code)
    }

    public static func failure(_ error: String, code: String? = nil) -> ControlResponse {
        ControlResponse(ok: false, error: error, code: code)
    }
}

public enum Wire {
    /// The app never drops a request of up to this many bytes, before the end of its line, for its size. It
    /// may drop a longer one.
    public static let maximumRequestBytes = 64 * 1024

    /// Encodes a value to a single line of JSON terminated by `\n`.
    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}
