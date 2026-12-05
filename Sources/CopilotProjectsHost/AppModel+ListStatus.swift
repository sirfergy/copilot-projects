import Foundation
import CopilotProjectsCore
import CopilotProjectsProtocol

extension AppModel {
    /// One session of `list-status --json`. A key the app holds no value for is left out, so a script
    /// can tell "none" from "not known". Keys may be added; none is taken away or changes its meaning.
    private struct SessionFacts: Encodable {
        struct Project: Encodable {
            let id: String
            let name: String
        }

        let id: String
        let title: String
        let project: Project
        let parentSessionId: String?
        let host: String
        let status: String
        let parked: String?
        let unread: Bool
        let pullRequests: [String]
        let copilotSessionId: String?
        // What the session's tracker says: all absent while the app holds no reading of it.
        let mode: String?
        let turnActive: Bool?
        let activeSubagentCount: Int?
        let scheduleCount: Int?
        let openQuestionCount: Int?
        let openPermissionCount: Int?
        let oldestQuestionAt: String?
        let queuedPromptCount: Int?
        let contextTokens: Int?
        let contextTokenLimit: Int?
    }

    /// `list-status --json`: every session in the table's order, with the facts the app holds of it at `now`.
    func listStatusJSON(now: Date = Date()) -> ControlResponse {
        let sessions = projects.flatMap { project in
            let parents = project.effectiveParentSessionIdsBySessionId()
            return project.sessions.map { session in
                // The reading the status rule trusts: the session's own Copilot's, fresh now, from a tracker that
                // still hears it. A session with a park record has none: its Copilot is being stopped, is stopped
                // or is being started again.
                let reading = session.parked == nil ? ownedActivity(session).flatMap {
                    $0.isFresh(at: now) && !$0.reportsTerminalDisconnect ? $0 : nil
                } : nil
                let questions = reading.map {
                    ($0.trackedUserInputs ?? []).map(\.requestedAt) + ($0.trackedElicitations ?? []).map(\.requestedAt)
                }
                let marker = resumeMarkerValue(sessionId: session.id, suffix: "copilot-session")
                return SessionFacts(
                    id: session.id,
                    title: session.title,
                    project: .init(id: project.id, name: project.name),
                    parentSessionId: parents[session.id],
                    host: resolvedRemoteHost(for: session)?.id ?? RemoteHostInfo.localId,
                    status: session.status.rawValue,
                    parked: session.parked?.state.rawValue,
                    unread: session.isUnread,
                    pullRequests: session.effectivePullRequestKeys,
                    copilotSessionId: marker?.isEmpty == false ? marker : nil,
                    mode: reading?.mode,
                    turnActive: reading?.foregroundTurnActive,
                    activeSubagentCount: reading?.activeSubagents.count,
                    scheduleCount: reading?.schedules.count,
                    openQuestionCount: questions?.count,
                    openPermissionCount: reading.map { $0.pendingPermissionRequestIds?.count ?? 0 },
                    // The tracker writes every time in one form, so the earliest is the least.
                    oldestQuestionAt: questions?.min(),
                    // A tracker that cannot see Copilot's queue offers no list, which is not an empty queue.
                    queuedPromptCount: reading?.workflow.flatMap {
                        $0.capabilities.contains(RemotePendingMessage.capability) ? $0.pendingMessages?.count ?? 0 : nil
                    },
                    contextTokens: reading?.workflow?.contextTokens,
                    contextTokenLimit: reading?.workflow?.contextTokenLimit
                )
            }
        }
        return Self.sortedJSON(["sessions": sessions]).map { .success($0) }
            ?? .failure("could not encode the sessions")
    }
}
