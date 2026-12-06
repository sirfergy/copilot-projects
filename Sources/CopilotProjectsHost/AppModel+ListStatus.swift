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
        let ask: String?
        let unread: Bool
        let pullRequests: [String]
        // What GitHub last said of each of them, in its word: absent while the app knows the state of none.
        let pullRequestStates: [String: String]?
        // The pull requests it asked to be told about, each with the state it was last told: absent when none.
        let pullRequestWatch: [String: String]?
        let copilotSessionId: String?
        // What the session's tracker says: all absent while the app holds no reading of it.
        let mode: String?
        let foregroundTurnActive: Bool?
        let scheduledTurnActive: Bool?
        let activeSubagentCount: Int?
        let scheduleCount: Int?
        let openQuestionCount: Int?
        let openPermissionCount: Int?
        let oldestQuestionAt: String?
        let queuedPromptCount: Int?
        let contextTokens: Int?
        let contextTokenLimit: Int?
    }

    /// The document of `list-status --json`, under the rules of `SessionFacts`.
    private struct StatusFacts: Encodable {
        // When the last read of the pull requests' states began in which no request failed: absent before it.
        let pullRequestStatesReadAt: String?
        let sessions: [SessionFacts]
    }

    /// One host of `list-hosts --json`, under the rules of `SessionFacts`.
    private struct HostFacts: Encodable {
        struct Health: Encodable {
            let measuredAt: String
            let reachable: Bool
            let level: String
            let cpuUsagePercent, memoryUsagePercent, latencyMilliseconds: Int?
            let diskAvailableBytes, diskTotalBytes: Int64?
        }

        let id, name: String
        let local: Bool
        let sessionCount, parkedSessionCount: Int
        let health: Health?
        // This Mac's, read when the document is asked for: `health.measuredAt` is not their time.
        let loadAverage: [Double]?
        let swapUsedBytes: UInt64?
    }

    /// The `host` and the `parked` that `list-status --json` prints for a session, by the list of hosts its caller
    /// read once.
    func placement(of session: Session, in hosts: [RemoteHostInfo]) -> (host: String, parked: String?) {
        (resolvedRemoteHost(for: session, in: hosts)?.id ?? RemoteHostInfo.localId, session.parked?.state.rawValue)
    }

    /// `list-status --json`: every session in the table's order, with the facts the app holds of it at `now`.
    func listStatusJSON(now: Date = Date()) -> ControlResponse {
        // A workspace the app could not load holds no sessions, which does not say that there are none. Its failure
        // is recorded whether the load failed or the saved closes could not be recovered.
        guard stateLoadFailure == nil else {
            return Self.controlResponse(for: AutomationSessionCloseResult.unavailable)
        }
        let hosts = availableHosts
        let sessions = projects.flatMap { project in
            let parents = project.effectiveParentSessionIdsBySessionId()
            return project.sessions.map { session in
                // The Copilot recorded for the session: an empty marker names none.
                let marker = resumeMarkerValue(sessionId: session.id, suffix: "copilot-session").flatMap {
                    $0.isEmpty ? nil : $0
                }
                // The reading of the Copilot the session's marker names now, fresh now, from a tracker that still
                // hears it, so the tracker's keys are the facts of the `copilotSessionId` beside them. A session
                // with a park record has none: its Copilot is being stopped, is stopped or is being started again.
                let reading = session.parked == nil ? session.agentActivity.flatMap { reading in
                    reading.isFresh(at: now) && !reading.reportsTerminalDisconnect && marker != nil
                        && reading.copilotSessionId?.lowercased() == marker?.lowercased() ? reading : nil
                } : nil
                // A tracker that publishes no list of questions, or none of forms, does not say that none is open.
                let questions: [String]? = reading.flatMap { reading in
                    guard let inputs = reading.trackedUserInputs, let forms = reading.trackedElicitations else {
                        return nil
                    }
                    return inputs.map(\.requestedAt) + forms.map(\.requestedAt)
                }
                let placement = placement(of: session, in: hosts)
                let states = session.pullRequestStates(in: pullRequestStates).mapValues(\.rawValue)
                return SessionFacts(
                    id: session.id,
                    title: session.title,
                    project: .init(id: project.id, name: project.name),
                    parentSessionId: parents[session.id],
                    host: placement.host,
                    status: session.status.rawValue,
                    parked: placement.parked,
                    ask: session.ask,
                    unread: session.isUnread,
                    pullRequests: session.effectivePullRequestKeys,
                    pullRequestStates: states.isEmpty ? nil : states,
                    pullRequestWatch: session.pullRequestWatch,
                    copilotSessionId: marker,
                    mode: reading?.mode,
                    foregroundTurnActive: reading?.foregroundTurnActive,
                    scheduledTurnActive: reading?.scheduledTurnActive,
                    activeSubagentCount: reading?.activeSubagents.count,
                    scheduleCount: reading?.schedules.count,
                    openQuestionCount: questions?.count,
                    openPermissionCount: reading?.pendingPermissionRequestIds?.count,
                    // The tracker writes every time in one form, so the earliest is the least.
                    oldestQuestionAt: questions?.min(),
                    queuedPromptCount: reading?.workflow?.queuedPrompts?.count,
                    contextTokens: reading?.workflow?.contextTokens,
                    contextTokenLimit: reading?.workflow?.contextTokenLimit
                )
            }
        }
        let readAt = pullRequestStatesReadAt?.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return Self.sortedJSON(StatusFacts(pullRequestStatesReadAt: readAt, sessions: sessions)).map { .success($0) }
            ?? .failure("could not encode the sessions")
    }

    /// This Mac's load averages over 1, 5 and 15 minutes and the swap it uses, each nil when it cannot be read.
    private nonisolated static func localLoad() -> (average: [Double]?, swapUsedBytes: UInt64?) {
        var average = [Double](repeating: 0, count: 3)
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        return (
            getloadavg(&average, 3) == 3 ? average : nil,
            sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 ? swap.xsu_used : nil)
    }

    /// `list-hosts --json`: every host of the list in its order, with the health the app holds of it and the
    /// sessions it carries. `load` is this Mac's, as of now.
    func listHostsJSON(load: (average: [Double]?, swapUsedBytes: UInt64?) = localLoad()) -> ControlResponse {
        // As for `list-status --json`: such a workspace does not say that a host carries no session.
        guard stateLoadFailure == nil else {
            return Self.controlResponse(for: AutomationSessionCloseResult.unavailable)
        }
        let hosts = availableHosts
        let placements = projects.flatMap(\.sessions).map { placement(of: $0, in: hosts) }
        let measuredAt = hostHealthMeasuredAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let facts = hosts.map { host in
            let sessions = placements.filter { $0.host == host.id }
            return HostFacts(
                id: host.id, name: host.displayName, local: host.isLocal,
                sessionCount: sessions.count, parkedSessionCount: sessions.filter { $0.parked != nil }.count,
                health: hostHealth.first { $0.hostId == host.id }.map {
                    .init(
                        measuredAt: measuredAt, reachable: $0.reachable, level: $0.level.rawValue,
                        cpuUsagePercent: $0.cpuUsagePercent, memoryUsagePercent: $0.memoryUsagePercent,
                        latencyMilliseconds: $0.latencyMilliseconds,
                        diskAvailableBytes: $0.diskAvailableBytes, diskTotalBytes: $0.diskTotalBytes)
                },
                loadAverage: host.isLocal ? load.average : nil, swapUsedBytes: host.isLocal ? load.swapUsedBytes : nil)
        }
        return Self.sortedJSON(["hosts": facts]).map { .success($0) } ?? .failure("could not encode the hosts")
    }
}
