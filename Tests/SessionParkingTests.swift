import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

@MainActor
final class SessionParkingTests: XCTestCase {
    /// Stands in for the session's dtach master, CLI and terminal.
    private final class Processes: @unchecked Sendable {
        var alive = true
        var master = true
        var stops: [[String]] = []
        var started: [String] = []
        var masterChecks = 0
        /// The title of each alert the model raised.
        var alerts: [String] = []
        /// What an alert does while it is up.
        var whileAlertIsUp: () -> Void = {}
        /// The time each wait before a remote client's park was to end.
        var waits: [Date] = []
        /// The sessions each ending was to stop.
        var ends: [[String]] = []
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let sessions: URL
        let copilotHome: URL
        let session: Session
        let copilotId = UUID().uuidString.lowercased()
        let defaults: UserDefaults
        let model: AppModel
        let processes = Processes()
        var snapshot: AgentActivitySnapshot

        var id: String { session.id }
        var marker: URL { sessions.appendingPathComponent("\(id).copilot-session") }
        var question: URL { question(for: id) }
        func question(for sessionId: String) -> URL {
            sessions.appendingPathComponent("\(sessionId).session-park-check.json")
        }

        init(parked: ParkedSession? = nil, others: [Session] = []) throws {
            _ = NSApplication.shared
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            sessions = root.appendingPathComponent("sessions")
            copilotHome = root.appendingPathComponent("copilot")
            var session = Session(title: "Parking", cwd: root.path)
            session.parked = parked
            self.session = session
            let events = copilotHome.appendingPathComponent("session-state/\(copilotId)")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: events, withIntermediateDirectories: true)
            try Data("{}\n".utf8).write(to: events.appendingPathComponent("events.jsonl"))
            let repository = StateRepository(path: root.appendingPathComponent("state.json"))
            let project = Project(name: "Parking", cwd: root.path, sessions: [session] + others)
            try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
            let suite = "parking-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defaults.set(SessionParking.manual, forKey: SessionParking.settingKey)
            let live = session.id
            let processes = processes
            model = AppModel(
                stateRepository: repository,
                isAppActive: { false }, agentActivityDirectory: sessions, resumeMarkerDirectory: sessions,
                remotePromptLiveSessions: { _ in [live] },
                remoteSessionBackendAvailable: { true },
                sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")),
                kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")),
                gracefulSessionDestroyer: { ids, _ in processes.ends.append(ids); return Task {} },
                forcedSessionDestroyer: { _ in },
                alertPresenter: {
                    processes.alerts.append($0.messageText)
                    processes.whileAlertIsUp()
                    return .alertFirstButtonReturn
                },
                defaults: defaults
            )
            let now = Date()
            snapshot = AgentActivitySnapshot(
                schemaVersion: 1, updatedAt: "", foregroundTurnActive: false, scheduledTurnActive: false,
                activeSubagents: [], schedules: [], idleGeneration: 0, lastIdleAborted: false,
                lastIdleTurnKind: nil, error: nil, pendingPermissionRequestIds: [],
                copilotSessionId: copilotId, conversationEpoch: "epoch-1", operationReceiptVersion: 1,
                operationReceipts: [],
                workflow: RemoteSessionWorkflow(
                    observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
                    capabilities: ["session-send", SessionParking.checkKind], sendReady: true,
                    restartRequested: false
                )
            )
            let home = copilotHome.path
            let cli = TranscriptController.CloseProcessIdentity(pid: 4_242, startSeconds: 1, startMicroseconds: 2)
            model.parkingRuntime = ParkingRuntime(
                liveProcesses: { _ in processes.alive ? [cli] : [] },
                isAlive: { _ in processes.alive },
                terminate: {
                    processes.stops.append($0)
                    processes.alive = false
                    processes.master = false
                },
                hasMaster: { _ in
                    processes.masterChecks += 1
                    return processes.master
                },
                sessionStore: { CopilotSessionStore(environment: ["COPILOT_HOME": home]) },
                startTerminal: { _, sessionId in processes.started.append(sessionId) }
            )
            model.setLiveAgentSessionsForTesting([session.id])
            model.applySessionMemoryUsage([session.id: 170_000_000])
            try Data(copilotId.utf8).write(to: marker)
            try publish()
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// Writes the tracker's snapshot as of now, after `change`, for this session or `sessionId`.
        func publish(
            at now: Date = Date(), for sessionId: String? = nil,
            _ change: (inout AgentActivitySnapshot) -> Void = { _ in }
        ) throws {
            let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
            snapshot.updatedAt = now.ISO8601Format(.init(includingFractionalSeconds: true))
            snapshot.workflow?.observedAtMilliseconds = nowMs
            snapshot.runtimeActivity = RuntimeActivitySnapshot(processing: false, observedAtMilliseconds: nowMs)
            change(&snapshot)
            try JSONEncoder().encode(snapshot).write(
                to: sessions.appendingPathComponent("\(sessionId ?? id).agent-activity.json")
            )
        }

        /// Plays the tracker of this session or `sessionId`: takes the host's question once
        /// it is asked, runs `beforeAnswering`, then answers with `state`.
        func answerParkCheck(
            _ state: RemoteOperationState,
            for sessionId: String? = nil,
            beforeAnswering: () throws -> Void = {},
            change: (inout AgentActivitySnapshot) -> Void = { _ in }
        ) async throws {
            let question = self.question(for: sessionId ?? id)
            try await wait { FileManager.default.fileExists(atPath: question.path) }
            try beforeAnswering()
            let asked = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: question)) as? [String: Any]
            )
            try FileManager.default.removeItem(at: question)
            try publish(for: sessionId) {
                $0.operationReceipts = [TrackedOperationReceipt(
                    operationId: asked["operationId"] as? String, conversationEpoch: "epoch-1",
                    kind: SessionParking.checkKind, state: state,
                    updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
                    payloadFingerprint: asked["payloadFingerprint"] as? String
                )]
                change(&$0)
            }
        }

        /// Dates the last write to the session's transcript `ago`.
        nonisolated func transcriptWritten(_ ago: TimeInterval) throws {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-ago)],
                ofItemAtPath: copilotHome.appendingPathComponent("session-state/\(copilotId)/events.jsonl").path
            )
        }

        /// Chooses `setting`, dates the transcript's last write `written` ago, and puts the
        /// last of the other sessions on screen, where the fixture's own would be.
        func idle(for written: TimeInterval, under setting: String) throws {
            defaults.set(setting, forKey: SessionParking.settingKey)
            try transcriptWritten(written)
            model.show(projectId: model.projects[0].id, sessionId: model.projects[0].sessions.last?.id)
        }

        /// Yields until `condition` holds. A park sleeps while it waits for Copilot's
        /// answer, so this is bounded by the clock and not by a count of turns.
        func wait(until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !condition() {
                guard ContinuousClock.now < deadline else { throw CancellationError() }
                await Task.yield()
            }
        }

        /// Waits for the round of timed parking that the last status pass started, if any.
        func timedRoundEnds() async throws {
            try await wait { self.model.nextTimedParkRound != .distantFuture }
        }

        func savedParked() throws -> ParkedSession? {
            let state = try JSONDecoder().decode(
                PersistedState.self, from: Data(contentsOf: root.appendingPathComponent("state.json"))
            )
            return state.projects.flatMap(\.sessions).first { $0.id == id }?.parked
        }

        /// Starts the model's control server on a socket of its own and returns the
        /// environment that points the command line at it. The caller stops the server.
        func serve() -> [String: String] {
            let socketPath = "/tmp/cp-\(UUID().uuidString.prefix(8)).sock"
            XCTAssertTrue(model.startServer(socketPath: socketPath))
            var environment = ProcessInfo.processInfo.environment
            environment["COPILOT_PROJECTS_SOCKET"] = socketPath
            return environment
        }

        var wire: RemoteSessionSnapshot {
            get throws {
                try XCTUnwrap(model.remoteWorkspaceSnapshot().projects.flatMap(\.sessions).first { $0.id == id })
            }
        }
    }

    private let send = RemoteSessionAction(kind: .send, prompt: "hello", mode: .enqueue)

    func testParkClosesInputBeforeAskingThenStopsCopilotAndKeepsTheRow() async throws {
        let f = try Fixture()
        let id = f.id
        async let refusal = f.model.parkSession(id)
        try await f.answerParkCheck(.applied, beforeAnswering: {
            // The record is saved and every input path is closed before the answer.
            XCTAssertEqual(try f.savedParked()?.state, .parking)
            XCTAssertEqual(f.model.sendRemoteKey(sessionId: id, key: "enter"), .busy)
            XCTAssertEqual(f.model.sendRemoteInput(sessionId: id, value: "x"), .busy)
            XCTAssertEqual(f.model.sendRemoteCommand(sessionId: id, requestId: "r", value: "/help"), .busy)
            XCTAssertEqual(f.model.performSessionAction(
                sessionId: id, action: self.send,
                operation: CLIOperationRequest(operationId: "send", conversationEpoch: "epoch-1")
            ), .conflict)
            // A retry of a send the tracker already took still gets its first answer.
            let sent = CLIOperationRequest(operationId: "sent", conversationEpoch: "epoch-1")
            try f.publish {
                $0.operationReceipts = [TrackedOperationReceipt(
                    operationId: sent.operationId, conversationEpoch: sent.conversationEpoch,
                    kind: CLISDKOperationKind.sessionSend.rawValue, state: .applied,
                    updatedAtMilliseconds: 1,
                    payloadFingerprint: CLIOperationAdapter.payloadFingerprint(kind: .sessionSend, payload: self.send)
                )]
            }
            XCTAssertEqual(f.model.performSessionAction(sessionId: id, action: self.send, operation: sent), .accepted)
            let operation = CLIOperationRequest(operationId: "new", conversationEpoch: "epoch-1")
            XCTAssertEqual(f.model.answerUserInput(
                sessionId: id, answer: RemoteUserInputAnswer(requestId: "q", answer: "Yes", wasFreeform: false),
                operation: operation
            ), .conflict)
            XCTAssertEqual(f.model.answerElicitation(
                sessionId: id, answer: RemoteElicitationAnswer(requestId: "form", action: .cancel),
                operation: operation
            ), .conflict)
            XCTAssertEqual(f.model.setModel(
                sessionId: id, selection: RemoteModelSelection(modelId: "gpt-5.4"), operation: operation
            ), .conflict)
            XCTAssertNil(try f.wire.workflow)
            XCTAssertEqual(f.processes.stops, [])
            XCTAssertEqual(f.processes.started, [], "input during parking must not start a resume")
        })
        let result = await refusal
        XCTAssertNil(result)
        XCTAssertEqual(f.processes.stops, [[id]])
        XCTAssertEqual(try f.savedParked()?.state, .parked)

        // The row, its marker and its place on the wire all outlive the stop.
        f.model.handleExit(sessionId: id)
        f.model.sessionEnded(sessionId: id, copilotSessionId: f.copilotId)
        XCTAssertEqual(f.model.parkedState(id), .parked)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.marker.path))
        XCTAssertNil(f.model.controller(for: id), "a parked session must not get a terminal")
        XCTAssertNil(f.model.controllers[id])
        let wire = try f.wire
        XCTAssertEqual(wire.parked?.state, "parked")
        XCTAssertEqual(wire.status, "idle")
        XCTAssertEqual(wire.promptable, false)
        XCTAssertNil(wire.workflow)
        XCTAssertNil(wire.trackerWarning)
        XCTAssertNil(wire.memoryUsageBytes)
        XCTAssertNil(wire.operationReceipts?.first { $0.kind == SessionParking.checkKind })
    }

    func testABusySessionIsLeftAloneAndItsInputReopens() async throws {
        // Busy when asked, a turn that starts between the answer and the stop, and the
        // rule no longer holding once Copilot answers: opened in another app,
        // parking switched off.
        let quiet: (Fixture) -> Void = { _ in }
        let answers: [(RemoteOperationState, Bool, (Fixture) -> Void)] = [
            (.rejected, false, quiet), (.applied, true, quiet),
            (.applied, false, { $0.model.noteRemoteClientHasOpen($0.id) }),
            (.applied, false, { $0.defaults.set(SessionParking.off, forKey: SessionParking.settingKey) }),
        ]
        for (state, turnStarted, meanwhile) in answers {
            let f = try Fixture()
            async let refusal = f.model.parkSession(f.id)
            try await f.answerParkCheck(
                state, beforeAnswering: { meanwhile(f) },
                change: { $0.foregroundTurnActive = turnStarted }
            )
            let result = await refusal
            XCTAssertNotNil(result)
            XCTAssertNil(f.model.parkedState(f.id))
            XCTAssertNil(try f.savedParked())
            XCTAssertEqual(f.processes.stops, [], "a stand-down must not touch the session")
            XCTAssertNil(try f.wire.parked)
        }
    }

    func testNothingInTheNeverParkTableIsParked() throws {
        let cases: [(String, (Fixture) throws -> Void)] = [
            ("setting off", { $0.defaults.set(SessionParking.off, forKey: SessionParking.settingKey) }),
            ("no live Copilot", { $0.model.setLiveAgentSessionsForTesting([]) }),
            ("no tracker", { try FileManager.default.removeItem(
                at: $0.sessions.appendingPathComponent("\($0.id).agent-activity.json")
            ) }),
            ("tracker without the question", { try $0.publish {
                $0.workflow = RemoteSessionWorkflow(
                    observedAtMilliseconds: $0.workflow!.observedAtMilliseconds,
                    capabilities: ["session-send"], sendReady: true, restartRequested: false
                )
            } }),
            ("another Copilot session", { try $0.publish { $0.copilotSessionId = UUID().uuidString } }),
            ("turn running", { try $0.publish { $0.foregroundTurnActive = true } }),
            ("scheduled turn", { try $0.publish { $0.scheduledTurnActive = true } }),
            ("waiting schedule", { try $0.publish { $0.schedules = [TrackedSchedule(
                id: 1, intervalMs: 60_000, cron: nil, tz: nil, at: nil,
                prompt: "Later", recurring: true, displayPrompt: nil, nextRunAt: "later"
            )] } }),
            ("permission request", { try $0.publish { $0.pendingPermissionRequestIds = ["p"] } }),
            ("queued message", { try $0.publish {
                $0.workflow = RemoteSessionWorkflow(
                    observedAtMilliseconds: $0.workflow!.observedAtMilliseconds,
                    capabilities: $0.workflow!.capabilities, sendReady: true, restartRequested: false,
                    pendingMessages: [RemotePendingMessage(messageId: "m", text: "queued", mode: .enqueue)]
                )
            } }),
            ("request in flight", { try Data("{}".utf8).write(
                to: $0.sessions.appendingPathComponent("\($0.id).session-send.json")
            ) }),
            ("nothing saved to resume", { try FileManager.default.removeItem(at: $0.copilotHome) }),
            ("latest request failed", {
                try $0.publish { $0.lastTurnError = TrackedTurnError(message: "The request failed.") }
                $0.model.refreshAgentActivitySnapshots()
            }),
            ("open in a remote client", { $0.model.noteRemoteClientHasOpen($0.id) }),
        ]
        for (name, arrange) in cases {
            let f = try Fixture()
            XCTAssertNil(f.model.parkBlocker(for: f.id), "the baseline must be parkable (\(name))")
            try arrange(f)
            XCTAssertNotNil(f.model.parkBlocker(for: f.id), name)
        }
    }

    func testASessionWithAParentOrAChildIsParkedAndStaysGrouped() async throws {
        for sessionIsChild in [true, false] {
            let other = Session(title: "Other", cwd: "/tmp")
            let f = try Fixture(others: [other])
            let (child, parent) = sessionIsChild ? (f.id, other.id) : (other.id, f.id)
            XCTAssertTrue(f.model.setParentSession(
                projectId: f.model.projects[0].id, sessionId: child, parentSessionId: parent
            ).ok)
            async let refusal = f.model.parkSession(f.id)
            try await f.answerParkCheck(.applied)
            let result = await refusal
            XCTAssertNil(result, sessionIsChild ? "as the child" : "as the parent")
            XCTAssertEqual(f.model.parkedState(f.id), .parked)
            XCTAssertEqual(f.model.projects[0].effectiveParentSessionIdsBySessionId(), [child: parent])
        }
    }

    func testASessionWithSomethingUnseenIsParkedAndItsRowKeepsTheMark() async throws {
        // A manual mark, an unread notification, and a turn that finished with nobody looking.
        let marks: [(String, (inout Session) -> Void)] = [
            ("marked unread", { $0.markedUnread = true }),
            ("unread", { $0.hasUnread = true }),
            ("finished unseen", { $0.finishedUnseen = true }),
        ]
        for (name, mark) in marks {
            let f = try Fixture()
            mark(&f.model.projects[0].sessions[0])
            let before = try f.wire
            XCTAssertNotNil(before.attention, name)
            async let refusal = f.model.parkSession(f.id)
            try await f.answerParkCheck(.applied)
            let result = await refusal
            XCTAssertNil(result, name)
            XCTAssertEqual(f.model.parkedState(f.id), .parked, name)

            // The parked row says so beside its parked mark, and clients are told what they were.
            let row = SessionRow(
                session: f.model.projects[0].sessions[0], isActive: false, onSelect: {}, onClose: {}
            )
            XCTAssertEqual(SessionStateIndicator.symbolName(for: row.session), "moon.zzz.fill", name)
            XCTAssertTrue(row.showsUnreadIndicator, name)
            XCTAssertEqual(row.accessibilityStatus, "Parked, Unread", name)
            let wire = try f.wire
            XCTAssertEqual(wire.attention, before.attention, name)
            XCTAssertEqual([wire.unread, wire.ready], [before.unread, before.ready], name)

            // The mark outlives the resume.
            f.model.resumeParkedSession(f.id)
            let later = Date().addingTimeInterval(1)
            try f.publish(at: later)
            f.model.refreshAgentActivitySnapshots(now: later)
            XCTAssertNil(f.model.parkedState(f.id), name)
            XCTAssertEqual(try f.wire.attention, before.attention, "\(name), after the resume")
        }
    }

    func testAParkNobodyChoseSkipsTheVisibleTabAndACLIHoldingAnotherSession() async throws {
        let visible = Session(title: "Visible", cwd: "/tmp")
        let f = try Fixture(others: [visible])
        f.model.show(projectId: f.model.projects[0].id, sessionId: visible.id)
        XCTAssertNil(f.model.parkBlocker(for: f.id, unattended: true))
        let other = f.copilotHome.appendingPathComponent("session-state/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        // Its Copilot takes up another session while it is being asked: the park stands down.
        async let late = f.model.parkSession(f.id, unattended: true)
        try await f.answerParkCheck(.applied, beforeAnswering: {
            try Data().write(to: other.appendingPathComponent("inuse.4242.lock"))
        })
        let lateRefusal = await late
        XCTAssertNotNil(lateRefusal)
        XCTAssertEqual(f.processes.stops, [])
        // Holding it from the start, Copilot isn't asked at all.
        let refusal = await f.model.parkSession(f.id, unattended: true)
        XCTAssertNotNil(refusal)
        XCTAssertNil(f.model.parkedState(f.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path), "the tracker was not asked")

        f.model.show(projectId: f.model.projects[0].id, sessionId: f.id)
        XCTAssertNotNil(f.model.parkBlocker(for: f.id, unattended: true))
        XCTAssertNil(f.model.parkBlocker(for: f.id), "Park Session may park the visible tab")
    }

    func testTheStatusPassParksASessionIdleForTheChosenTimeAndNoOther() async throws {
        let hour: TimeInterval = 3_600
        // The setting, how long ago the transcript was written and Copilot started, whether
        // the session is the one on screen, the setting chosen while Copilot is being asked,
        // if one is, and whether the timer parks it.
        let rows: [(String, TimeInterval, TimeInterval, Bool, String?, Bool)] = [
            (SessionParking.after4Hours, 5 * hour, 99 * hour, false, nil, true),
            // Someone resumed it an hour ago, which wrote nothing to its transcript.
            (SessionParking.after4Hours, 5 * hour, 1 * hour, false, nil, false),
            (SessionParking.after4Hours, 3 * hour, 99 * hour, false, nil, false),
            (SessionParking.after4Hours, 5 * hour, 99 * hour, true, nil, false),
            (SessionParking.after24Hours, 25 * hour, 99 * hour, false, nil, true),
            (SessionParking.after24Hours, 5 * hour, 99 * hour, false, nil, false),
            (SessionParking.manual, 99 * hour, 99 * hour, false, nil, false),
            // A park under way goes on only while the setting still names a time that short.
            (SessionParking.after4Hours, 5 * hour, 99 * hour, false, SessionParking.manual, false),
            (SessionParking.after4Hours, 5 * hour, 99 * hour, false, SessionParking.after24Hours, false),
            (SessionParking.after24Hours, 25 * hour, 99 * hour, false, SessionParking.after4Hours, true),
        ]
        for (setting, written, started, onScreen, meanwhile, parks) in rows {
            let name = "\(setting), written \(written / hour) h ago, started \(started / hour) h ago"
                + (onScreen ? ", on screen" : "") + ", then \(meanwhile ?? "no change")"
            let f = try Fixture(others: [Session(title: "Visible", cwd: "/tmp")])
            try f.idle(for: written, under: setting)
            if onScreen { f.model.show(projectId: f.model.projects[0].id, sessionId: f.id) }
            let cli = TranscriptController.CloseProcessIdentity(
                pid: 4_242, startSeconds: UInt64(Date().timeIntervalSince1970 - started), startMicroseconds: 0
            )
            // Its tracker started just now, as a replaced one has: Copilot's start is the one that counts.
            let tracker = TranscriptController.CloseProcessIdentity(
                pid: 4_243, startSeconds: UInt64(Date().timeIntervalSince1970), startMicroseconds: 0
            )
            f.model.parkingRuntime.liveProcesses = { [processes = f.processes] _ in
                processes.alive ? [cli, tracker] : []
            }
            f.model.nextTimedParkRound = .distantPast
            f.model.refreshAgentActivitySnapshots()
            if parks || meanwhile != nil {
                try await f.answerParkCheck(.applied, beforeAnswering: {
                    if let meanwhile { f.defaults.set(meanwhile, forKey: SessionParking.settingKey) }
                })
            }
            try await f.timedRoundEnds()
            XCTAssertEqual(f.model.parkedState(f.id), parks ? ParkedSession.State.parked : nil, name)
            XCTAssertEqual(f.processes.stops, parks ? [[f.id]] : [], name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path), "\(name): asked")
        }
    }

    func testATimedParkLeavesASessionUsedAfterTheRoundJudgedIt() async throws {
        let f = try Fixture(others: [Session(title: "Visible", cwd: "/tmp")])
        try f.idle(for: 5 * 3_600, under: SessionParking.after4Hours)
        let cli = TranscriptController.CloseProcessIdentity(pid: 4_242, startSeconds: 1, startMicroseconds: 2)
        // The round reads the processes to judge the session, and the park reads them again as its
        // lock scan starts. A command the session takes during that scan writes to its conversation.
        var reads = 0
        f.model.parkingRuntime.liveProcesses = { [unowned f] _ in
            reads += 1
            if reads == 2 { try? f.transcriptWritten(0) }
            return [cli]
        }
        f.model.nextTimedParkRound = .distantPast
        f.model.refreshAgentActivitySnapshots()
        try await f.timedRoundEnds()
        XCTAssertNil(f.model.parkedState(f.id))
        XCTAssertEqual(f.processes.stops, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path), "Copilot was not asked")

        // Idle again, then written while Copilot is being asked, as a terminal attached past the app can.
        try f.transcriptWritten(5 * 3_600)
        f.model.nextTimedParkRound = .distantPast
        f.model.refreshAgentActivitySnapshots()
        try await f.answerParkCheck(.applied, beforeAnswering: { try f.transcriptWritten(0) })
        try await f.timedRoundEnds()
        XCTAssertNil(f.model.parkedState(f.id))
        XCTAssertEqual(f.processes.stops, [])

        // Idle again, then its Copilot moves to a conversation written just now, which no status pass has read yet.
        try f.transcriptWritten(5 * 3_600)
        let newer = UUID().uuidString.lowercased()
        let folder = f.copilotHome.appendingPathComponent("session-state/\(newer)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("events.jsonl"))
        try Data(newer.utf8).write(to: f.marker)
        try f.publish { $0.copilotSessionId = newer }
        let left = await f.model.parkSession(f.id, unattended: true, window: 4 * 3_600)
        XCTAssertEqual(left, "It has not been idle for the chosen time.")
    }

    func testATimedRoundStartsOnlyOnceTheModelsDateHasPassed() async throws {
        let f = try Fixture(others: [Session(title: "Visible", cwd: "/tmp")])
        try f.idle(for: 5 * 3_600, under: SessionParking.after4Hours)
        let almostAnInterval = SessionParking.timedRoundInterval - 60
        // A new model waits an interval: other clients have not yet said what they have open.
        let atLaunch = f.model.nextTimedParkRound
        XCTAssertGreaterThan(atLaunch, Date().addingTimeInterval(almostAnInterval))
        f.model.refreshAgentActivitySnapshots()
        XCTAssertEqual(f.model.nextTimedParkRound, atLaunch, "no round at launch")

        // A session whose Copilot says it is busy is asked again an interval after the round, not before.
        for _ in 0..<2 {
            f.model.nextTimedParkRound = .distantPast
            f.model.refreshAgentActivitySnapshots()
            try await f.answerParkCheck(.rejected)
            try await f.timedRoundEnds()
            XCTAssertNil(f.model.parkedState(f.id))
            let next = f.model.nextTimedParkRound
            XCTAssertGreaterThan(next, Date().addingTimeInterval(almostAnInterval))
            f.model.refreshAgentActivitySnapshots()
            XCTAssertEqual(f.model.nextTimedParkRound, next, "no round before the date")
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path))
        }
    }

    func testATimedRoundAsksOneSessionAtATime() async throws {
        let second = Session(title: "Second", cwd: "/tmp")
        let f = try Fixture(others: [second, Session(title: "Visible", cwd: "/tmp")])
        try f.idle(for: 5 * 3_600, under: SessionParking.after4Hours)
        f.model.setLiveAgentSessionsForTesting([f.id, second.id])
        let secondQuestion = f.question(for: second.id)
        f.model.nextTimedParkRound = .distantPast
        // A second tab on the same Copilot session, as idle and as parkable as the first.
        try f.model.publishTracker(f.snapshot, sessionId: second.id)
        try await f.answerParkCheck(.rejected, beforeAnswering: {
            XCTAssertFalse(FileManager.default.fileExists(atPath: secondQuestion.path), "the first is still asked")
        })
        try await f.answerParkCheck(.rejected, for: second.id)
        try await f.timedRoundEnds()
    }

    func testLaunchSettlesEveryStateTheLastRunLeft() throws {
        let cli = TranscriptController.CloseProcessIdentity(pid: 4_242, startSeconds: 1, startMicroseconds: 2)
        // state, recorded stop, dtach master, CLI alive -> state after launch
        let cases: [(ParkedSession.State, Bool, Bool, Bool, ParkedSession.State?)] = [
            (.parking, false, false, false, nil),
            (.parking, true, true, true, nil),
            (.parking, true, false, true, .parking),
            (.parking, true, false, false, .parked),
            (.parked, true, false, false, .parked),
            (.resuming, false, true, true, .resuming),
            (.resuming, false, false, false, .parked),
            (.failed, false, true, false, .failed),
            (.failed, false, false, false, .failed),
        ]
        for (state, recorded, master, alive, expected) in cases {
            let f = try Fixture(parked: ParkedSession(
                state: state, sinceMilliseconds: 1, processes: recorded ? [cli] : []
            ))
            f.processes.master = master
            f.processes.alive = alive
            f.model.reconcileParkedSessionsAtLaunch()
            XCTAssertEqual(f.model.parkedState(f.id), expected, "\(state) \(recorded) \(master) \(alive)")
            XCTAssertEqual(f.processes.started, [], "launch must not start Copilot in a parked session")
            XCTAssertEqual(f.processes.stops, [])
        }
    }

    func testResumeUsesTheSameRowAndFailsOnlyAfterTheTimeout() async throws {
        let f = try Fixture(parked: ParkedSession(state: .parked, sinceMilliseconds: 1))
        f.processes.alive = false
        f.processes.master = false
        f.model.setLiveAgentSessionsForTesting([])
        // Input addressed to a parked session starts the resume and answers busy.
        XCTAssertEqual(f.model.sendRemoteInput(sessionId: f.id, value: "hello"), .busy)
        XCTAssertEqual(f.model.parkedState(f.id), .resuming)
        XCTAssertEqual(f.processes.started, [f.id])
        XCTAssertEqual(f.model.sendRemoteKey(sessionId: f.id, key: "enter"), .busy)
        XCTAssertEqual(f.processes.started, [f.id], "a resume under way is not started again")

        // The snapshot from before the stop is not the resumed Copilot.
        f.model.refreshAgentActivitySnapshots()
        XCTAssertEqual(f.model.parkedState(f.id), .resuming)
        f.model.refreshAgentActivitySnapshots(now: Date().addingTimeInterval(91))
        XCTAssertEqual(f.model.parkedState(f.id), .failed)
        XCTAssertEqual(try f.savedParked()?.state, .failed)
        f.model.refreshAgentActivitySnapshots()
        XCTAssertEqual(f.model.parkedState(f.id), .failed, "the old snapshot doesn't make it live")
        XCTAssertEqual(f.model.sendRemoteInput(sessionId: f.id, value: "hello"), .busy)
        XCTAssertEqual(f.processes.started, [f.id], "a failed resume is retried only when asked")

        // Try Again first stops the shell the failed resume left under a live
        // master, then starts over once that master is gone.
        f.processes.master = true
        f.processes.masterChecks = 0
        f.model.resumeParkedSession(f.id)
        XCTAssertEqual(f.processes.stops, [[f.id]])
        var turns = 0
        while f.processes.started.count < 2, turns < 100_000 {
            turns += 1
            await Task.yield()
        }
        XCTAssertEqual(f.processes.started, [f.id, f.id])
        XCTAssertLessThan(f.processes.masterChecks, 5, "the wait ends as soon as the master is gone")
        // The tracker of the resumed Copilot reports in.
        let later = Date().addingTimeInterval(1)
        try f.publish(at: later)
        f.model.refreshAgentActivitySnapshots(now: later)
        XCTAssertNil(f.model.parkedState(f.id))
        XCTAssertNil(try f.savedParked())
        XCTAssertEqual(f.model.projects.flatMap(\.sessions).map(\.id), [f.id])
        XCTAssertEqual(try String(contentsOf: f.marker, encoding: .utf8), f.copilotId)
        XCTAssertNil(try f.wire.parked)
    }

    func testResumeNeverStopsACopilotThatIsAlreadyRunning() throws {
        // A resume that came up after the timeout, or a record a failed save left behind.
        // Either sign is enough: the process list, or the tracker's own processes.
        for (state, listed) in [(ParkedSession.State.parked, true), (.failed, false)] {
            let f = try Fixture(parked: ParkedSession(state: state, sinceMilliseconds: 1))
            if listed { f.processes.alive = false } else { f.model.setLiveAgentSessionsForTesting([]) }
            f.model.resumeParkedSession(f.id)
            XCTAssertNil(f.model.parkedState(f.id), "\(state)")
            XCTAssertEqual(f.processes.stops, [])
            XCTAssertEqual(f.processes.started, [])
        }
        // A failed resume whose Copilot reports in later is live again without a click.
        let f = try Fixture(parked: ParkedSession(state: .failed, sinceMilliseconds: 1))
        f.model.refreshAgentActivitySnapshots()
        XCTAssertNil(f.model.parkedState(f.id))
    }

    func testARemoteClientOpeningAParkedSessionResumesItOnTheSecondRefresh() throws {
        let f = try Fixture(parked: ParkedSession(state: .parked, sinceMilliseconds: 1))
        f.processes.master = false
        let start = Date()
        f.model.noteRemoteClientHasOpen(f.id, now: start)
        XCTAssertEqual(f.processes.started, [])
        f.model.noteRemoteClientHasOpen(f.id, now: start.addingTimeInterval(6))
        XCTAssertEqual(f.processes.started, [], "refreshes more than 5 s apart are not consecutive")
        f.model.noteRemoteClientHasOpen(f.id, now: start.addingTimeInterval(8))
        XCTAssertEqual(f.processes.started, [f.id])
    }

    func testParkSessionOnARowParksThatRowAndARefusalLeavesTheSessionRunning() async throws {
        // The fixture's session can be parked. The other one has no Copilot.
        let other = Session(title: "Other", cwd: "/tmp")
        let f = try Fixture(others: [other])
        let project = f.model.projects[0].id

        // The parkable session is on screen and the other row is clicked.
        f.model.show(projectId: project, sessionId: f.id)
        await f.model.requestParkSession(other).value
        XCTAssertEqual(f.processes.alerts, ["Couldn't Park \"Other\""], "the refusal names the row clicked")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path), "the session on screen was not asked")
        XCTAssertEqual(f.processes.stops, [])
        XCTAssertTrue(f.processes.alive)
        XCTAssertNil(f.model.parkedState(f.id))
        XCTAssertNil(f.model.parkedState(other.id))

        // The other session is on screen and the parkable row is clicked.
        f.model.show(projectId: project, sessionId: other.id)
        let park = f.model.requestParkSession(f.session)
        try await f.answerParkCheck(.applied)
        await park.value
        XCTAssertEqual(f.processes.stops, [[f.id]])
        XCTAssertEqual(f.model.parkedState(f.id), .parked)
        XCTAssertNil(f.model.parkedState(other.id))
        XCTAssertEqual(f.processes.alerts.count, 1, "a park that goes through says nothing")
    }

    func testAParkRefusalIsRunWhereTheMainQueueIsStillServed() async throws {
        // The other session has no Copilot, so its park is refused.
        let other = Session(title: "Other", cwd: "/tmp")
        let f = try Fixture(others: [other])
        var served = false
        f.processes.whileAlertIsUp = { served = nestedRunLoopServesTheMainQueue() }
        await f.model.requestParkSession(other).value
        XCTAssertEqual(f.processes.alerts, ["Couldn't Park \"Other\""])
        XCTAssertTrue(served, "the main queue is served while the alert is up")
    }

    func testARemoteClientIsOfferedParkOnlyWhileTheMacOffersItAndIsToldWhyAParkWasRefused() async throws {
        let f = try Fixture(others: [Session(title: "Other", cwd: "/tmp")])
        let bridge: any SessionHost = RemoteModelBridge(model: f.model)
        XCTAssertTrue(bridge.supportsSessionParking)
        XCTAssertEqual(try f.wire.parkable, true)

        // Copilot says it is busy: the client gets the reason and the session keeps running.
        async let busy = bridge.parkSession(sessionId: f.id)
        try await f.answerParkCheck(.rejected)
        let refused = await busy
        XCTAssertEqual(refused, .refused("Copilot is busy, or didn't answer."))
        XCTAssertEqual(f.processes.stops, [])
        XCTAssertTrue(f.processes.alive)
        XCTAssertNil(try f.savedParked())
        XCTAssertEqual(try f.wire.parkable, true)
        XCTAssertEqual(f.processes.alerts, [], "the reason goes to the client, not onto the Mac")

        // Idle the next time: that session is parked, and no longer offers it.
        async let idle = bridge.parkSession(sessionId: f.id)
        try await f.answerParkCheck(.applied)
        let parked = await idle
        XCTAssertEqual(parked, .parked)
        XCTAssertEqual(f.processes.stops, [[f.id]])
        var sessions = f.model.remoteWorkspaceSnapshot().projects[0].sessions
        XCTAssertEqual(sessions.map(\.parked?.state), ["parked", nil])
        XCTAssertEqual(try sessions.map(parkableOnTheWire), [nil, true])

        // With the setting off, no session offers it.
        f.defaults.set(SessionParking.off, forKey: SessionParking.settingKey)
        sessions = f.model.remoteWorkspaceSnapshot().projects[0].sessions
        XCTAssertEqual(try sessions.map(parkableOnTheWire), [nil, nil])
    }

    func testAClientParksTheSessionItHadOpenOnceItsLastRefreshLapsesUnlessAnotherStillHasItOpen() async throws {
        // The client let go as it asked, just after its last refresh, which still counts.
        let f = try Fixture()
        let refreshed = Date()
        f.model.noteRemoteClientHasOpen(f.id, now: refreshed)
        XCTAssertNotNil(f.model.parkBlocker(for: f.id))
        f.model.parkingRuntime.sleepUntil = { [unowned f] until in
            f.processes.waits.append(until)
            // Nothing has changed while the Mac waits.
            XCTAssertNil(f.model.parkedState(f.id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path))
            // The wait passes: that refresh is as much older.
            let aged = refreshed.addingTimeInterval(-until.timeIntervalSinceNow)
            f.model.remoteOpenSessions[f.id] = (first: aged, last: aged)
        }
        let bridge: any SessionHost = RemoteModelBridge(model: f.model)
        async let parked = bridge.parkSession(sessionId: f.id)
        try await f.answerParkCheck(.applied)
        let result = await parked
        XCTAssertEqual(result, .parked)
        XCTAssertEqual(f.processes.stops, [[f.id]])
        // Once, until just past the 5 s for which that refresh counts.
        XCTAssertEqual(f.processes.waits.count, 1)
        XCTAssertEqual(
            try XCTUnwrap(f.processes.waits.first).timeIntervalSince(refreshed),
            SessionParking.remoteOpenWindow + SessionParking.remoteRefreshInterval + 0.1, accuracy: 0.001
        )

        // Another client still has it open and refreshes during the wait: refused as ever.
        let g = try Fixture()
        g.model.noteRemoteClientHasOpen(g.id)
        g.model.parkingRuntime.sleepUntil = { [unowned g] _ in g.model.noteRemoteClientHasOpen(g.id) }
        let other: any SessionHost = RemoteModelBridge(model: g.model)
        let refused = await other.parkSession(sessionId: g.id)
        XCTAssertEqual(refused, .refused("It is open in another app."))
        XCTAssertFalse(FileManager.default.fileExists(atPath: g.question.path), "Copilot was not asked")
        XCTAssertNil(g.model.parkedState(g.id))
        XCTAssertEqual(g.processes.stops, [])
    }

    /// `parkable` as a client reads it from the encoded snapshot.
    private func parkableOnTheWire(_ session: RemoteSessionSnapshot) throws -> Bool? {
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any]
        return json?["parkable"] as? Bool
    }

    func testClientsAreShownNeitherOfTheHostsOwnRequestsNorTheirReceipts() throws {
        let f = try Fixture()
        try f.publish {
            $0.workflow?.capabilities.append("session-reload-mcp")
            $0.operationReceipts = ["session-send", SessionParking.checkKind, "session-reload-mcp"].map {
                TrackedOperationReceipt(
                    operationId: $0, conversationEpoch: "epoch-1", kind: $0, state: .applied,
                    updatedAtMilliseconds: 1, payloadFingerprint: "fingerprint"
                )
            }
        }
        f.model.refreshAgentActivitySnapshots()
        let wire = try f.wire
        XCTAssertEqual(wire.workflow?.capabilities, ["session-send"])
        XCTAssertEqual(wire.operationReceipts?.map(\.kind), ["session-send"])
    }

    func testTheWireSnapshotCarriesNoParkedStateUntilASessionIsParked() throws {
        let f = try Fixture()
        f.model.refreshAgentActivitySnapshots()
        let wire = try f.wire
        XCTAssertEqual(wire.workflow?.capabilities, ["session-send"])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        XCTAssertNil(json["parked"])
        // A record this build cannot read leaves an ordinary tab.
        let saved = Data(#"{"id":"a","title":"t","cwd":"/tmp","parked":{"state":"napping"}}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(Session.self, from: saved).parked)
    }

    func testAPromptSentToAParkedSessionIsRefusedAsParkedAndStillStartsCopilotAgain() throws {
        let f = try Fixture(parked: ParkedSession(state: .parked, sinceMilliseconds: 1))
        f.processes.alive = false
        f.processes.master = false
        f.model.setLiveAgentSessionsForTesting([])
        let response = f.model.sendPullRequestsSessionPrompt(
            requestId: UUID(), projectId: nil, sessionId: f.id, prompt: "Carry on"
        )
        XCTAssertEqual(response.code, "parked")
        XCTAssertEqual(response.error?.contains("copilot-projects unpark-session --session \(f.id),"), true)
        XCTAssertEqual(f.model.parkedState(f.id), .resuming)
        XCTAssertEqual(f.processes.started, [f.id])

        // Still being parked, a session can't be unparked yet either: busy, as before.
        let parking = try Fixture(parked: ParkedSession(state: .parking, sinceMilliseconds: 1))
        XCTAssertEqual(parking.model.sendPullRequestsSessionPrompt(
            requestId: UUID(), projectId: nil, sessionId: parking.id, prompt: "Carry on"
        ).code, "busy")
        XCTAssertEqual(parking.model.parkedState(parking.id), .parking)
    }

    func testAPromptRefusedAsParkedIsHandedOverUnderItsSenderLineOnceWhenItIsSentAgain() throws {
        let sender = Session(title: "Coordinator", cwd: "/tmp")
        let f = try Fixture(parked: ParkedSession(state: .resuming, sinceMilliseconds: 1), others: [sender])
        let slot = f.sessions.appendingPathComponent("\(f.id).session-send.json")
        let id = UUID()
        func send() -> String? {
            f.model.sendPullRequestsSessionPrompt(
                requestId: id, projectId: nil, sessionId: f.id, prompt: "Carry on", senderSessionId: sender.id
            ).code
        }
        XCTAssertEqual(send(), "parked")
        XCTAssertFalse(FileManager.default.fileExists(atPath: slot.path))
        // The resumed tracker reports in, and the same request is sent again.
        try f.publish()
        f.model.refreshAgentActivitySnapshots()
        XCTAssertEqual(send(), "queued")
        struct Handoff: Decodable { let action: RemoteSessionAction }
        let prompt = try XCTUnwrap(JSONDecoder().decode(Handoff.self, from: Data(contentsOf: slot)).action.prompt)
        XCTAssertTrue(prompt.hasPrefix("[from session \(sender.id) at "), prompt)
        XCTAssertTrue(prompt.hasSuffix(": Coordinator]\nCarry on"), prompt)
        XCTAssertEqual(prompt.components(separatedBy: "[from ").count, 2, prompt)
    }

    // MARK: - park-session and unpark-session

    private func command(_ name: String, _ sessionId: String, project: String? = nil) -> ControlRequest {
        var request = ControlRequest(command: name)
        request.sessionId = sessionId
        request.projectId = project
        return request
    }

    func testAScriptedParkFollowsParkAllsRulesAndSaysWhyItLeftASessionAlone() async throws {
        let other = Session(title: "Other", cwd: "/tmp")
        let f = try Fixture(others: [other])
        let project = f.model.projects[0].id

        // The session on screen is left alone, for the Mac's own reason.
        f.model.show(projectId: project, sessionId: f.id)
        var response = await f.model.parkingCommand(command("park-session", f.id))
        XCTAssertEqual([response.code, response.error], ["busy", "It is the session on screen."])
        // A session with no Copilot is refused by the rule, not by a guess about its Copilot.
        response = await f.model.parkingCommand(command("park-session", other.id))
        XCTAssertEqual(response.error, f.model.parkBlocker(for: other.id, unattended: true))
        XCTAssertNotEqual(response.error, "Its Copilot may be running another session too.")
        // Gone, or moved to another project, as the other session commands answer.
        response = await f.model.parkingCommand(command("park-session", "gone"))
        XCTAssertEqual(response.code, "gone")
        response = await f.model.parkingCommand(command("park-session", f.id, project: "elsewhere"))
        XCTAssertEqual(response.code, "conflict")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path), "Copilot was not asked")

        // Off screen it is parked, and asking again says so without asking Copilot.
        f.model.show(projectId: project, sessionId: other.id)
        async let parking = f.model.parkingCommand(command("park-session", f.id, project: project))
        try await f.answerParkCheck(.applied)
        response = await parking
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.code, "parked")
        XCTAssertEqual(f.model.parkedState(f.id), .parked)
        response = await f.model.parkingCommand(command("park-session", f.id))
        XCTAssertEqual(response.code, "parked")
        XCTAssertEqual(f.processes.stops, [[f.id]])
    }

    func testAScriptedUnparkWaitsUntilTheSessionTakesAPrompt() async throws {
        func workflow(sends: Bool) -> (inout AgentActivitySnapshot) -> Void {
            { $0.workflow = RemoteSessionWorkflow(
                observedAtMilliseconds: $0.workflow!.observedAtMilliseconds,
                capabilities: sends ? ["session-send"] : [], sendReady: sends
            ) }
        }
        // A resume is under way. The row stops being parked at the resumed tracker's
        // first report, which offers no send yet. The next one does.
        let f = try Fixture(parked: ParkedSession(state: .resuming, sinceMilliseconds: 1))
        f.model.parkingRuntime.sleepUntil = { [unowned f] until in
            f.processes.waits.append(until)
            try? f.publish(workflow(sends: f.processes.waits.count > 1))
            f.model.refreshAgentActivitySnapshots()
            XCTAssertNil(f.model.parkedState(f.id))
        }
        var response = await f.model.parkingCommand(command("unpark-session", f.id))
        XCTAssertEqual(response.code, "resumed")
        XCTAssertGreaterThan(f.processes.waits.count, 1, "the first report does not take a prompt")
        XCTAssertEqual(f.processes.started, [], "a resume under way is not started again")

        // Parked: the command starts Copilot again, and says so when it does not come back.
        let g = try Fixture(parked: ParkedSession(state: .parked, sinceMilliseconds: 1))
        g.processes.alive = false
        g.processes.master = false
        g.model.setLiveAgentSessionsForTesting([])
        g.model.parkingRuntime.sleepUntil = { [unowned g] _ in
            XCTAssertEqual(g.model.parkedState(g.id), .resuming)
            g.model.refreshAgentActivitySnapshots(now: Date().addingTimeInterval(91))
        }
        for attempt in 1...2 {
            response = await g.model.parkingCommand(command("unpark-session", g.id))
            XCTAssertFalse(response.ok)
            XCTAssertNil(response.code, "a resume that failed is not a refusal")
            XCTAssertEqual(g.model.parkedState(g.id), .failed)
            XCTAssertEqual(g.processes.started.count, attempt, "asking again tries again")
        }

        // Nothing to wait for when the session is not parked, and no resume while it is being parked.
        let live = try Fixture()
        live.model.parkingRuntime.sleepUntil = { _ in XCTFail("a session that is not parked has nothing to wait for") }
        response = await live.model.parkingCommand(command("unpark-session", live.id))
        XCTAssertEqual(response.code, "resumed")
        let parking = try Fixture(parked: ParkedSession(state: .parking, sinceMilliseconds: 1))
        response = await parking.model.parkingCommand(command("unpark-session", parking.id))
        XCTAssertEqual(response.code, "busy")
        XCTAssertEqual(parking.processes.started, [])

        // Copilot is back but never takes a prompt: the wait ends at its limit.
        let stuck = try Fixture(parked: ParkedSession(state: .resuming, sinceMilliseconds: 1))
        stuck.model.parkingRuntime.sleepUntil = { [unowned stuck] until in
            stuck.processes.waits.append(until)
            guard stuck.processes.waits.count == 1 else { return }
            try? stuck.publish(workflow(sends: false))
            stuck.model.refreshAgentActivitySnapshots()
        }
        response = await stuck.model.parkingCommand(command("unpark-session", stuck.id))
        XCTAssertEqual(response.code, "busy")
        XCTAssertNil(stuck.model.parkedState(stuck.id))
        XCTAssertEqual(stuck.processes.waits.count, SessionParking.unparkPolls)
    }

    func testTheCommandLineWaitsForAParkAndAnUnparkAndExitsWithTheirResult() async throws {
        let f = try Fixture()
        let environment = f.serve()
        defer { f.model.stopServer() }
        // The client blocks on the socket while the model answers on the main actor.
        let run: ([String]) async -> Int32 = { [environment] arguments in
            await Task.detached { CLIMain.run(arguments, environment: environment) }.value
        }
        f.model.show(projectId: f.model.projects[0].id, sessionId: f.id)
        let refused = await run(["park-session", "--session", f.id])
        XCTAssertEqual(refused, 8, "the session on screen is left alone")
        let notParked = await run(["unpark-session", "--session", f.id])
        XCTAssertEqual(notParked, 0)
        let gone = await run(["unpark-session", "--session", "gone"])
        XCTAssertEqual(gone, 4)
        let moved = await run(["park-session", "--session", f.id, "--project", "elsewhere"])
        XCTAssertEqual(moved, 3)
    }

    // MARK: - close-session

    func testAScriptedCloseAsksCopilotBeforeItEndsASession() async throws {
        let other = Session(title: "Other", cwd: "/tmp")
        let f = try Fixture(others: [other])
        let project = f.model.projects[0].id
        let close = command("close-session", f.id)

        // The session on screen is refused by the rule, and Copilot is not asked.
        f.model.show(projectId: project, sessionId: f.id)
        var response = await f.model.closeSessionCommand(close, before: .distantFuture)
        XCTAssertEqual(response.code, "busy")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path), "Copilot was not asked")

        // Off screen the rules would end it. Copilot says it is not idle: a shell it
        // started is still running, which no snapshot shows.
        f.model.show(projectId: project, sessionId: other.id)
        async let refused = f.model.closeSessionCommand(close, before: .distantFuture)
        try await f.answerParkCheck(.rejected)
        response = await refused
        XCTAssertEqual(response.code, "busy")

        // Idle, but it came on screen while Copilot was being asked.
        async let shown = f.model.closeSessionCommand(close, before: .distantFuture)
        try await f.answerParkCheck(.applied, beforeAnswering: {
            f.model.show(projectId: project, sessionId: f.id)
        })
        response = await shown
        XCTAssertEqual(response.code, "busy")
        f.model.show(projectId: project, sessionId: other.id)

        // Idle when asked, but Copilot had started a turn by the time the answer was read.
        async let started = f.model.closeSessionCommand(close, before: .distantFuture)
        try await f.answerParkCheck(.applied, change: { $0.foregroundTurnActive = true })
        response = await started
        XCTAssertEqual(response.code, "busy")

        // Idle, but the answer came after the command's client had stopped waiting.
        async let late = f.model.closeSessionCommand(close, before: Date())
        try await f.answerParkCheck(.applied, change: { $0.foregroundTurnActive = false })
        response = await late
        XCTAssertEqual(response.code, "busy")

        // A park is asking Copilot about the session: a close then leaves it, and does not end it unasked.
        async let parking = f.model.parkSession(f.id, unattended: true)
        try await f.wait { FileManager.default.fileExists(atPath: f.question.path) }
        response = await f.model.closeSessionCommand(close, before: .distantFuture)
        XCTAssertEqual(response.code, "busy")
        try await f.answerParkCheck(.rejected)
        _ = await parking
        XCTAssertEqual(f.model.projects[0].sessions.map(\.id), [f.id, other.id])
        XCTAssertTrue(f.processes.ends.isEmpty)

        // A close already asking about the session answers a second one without asking again.
        f.model.sessionsAskedBeforeClose.insert(f.id)
        response = await f.model.closeSessionCommand(close, before: .distantFuture)
        XCTAssertEqual(response.code, "busy")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path))
        f.model.sessionsAskedBeforeClose.remove(f.id)

        async let closing = f.model.closeSessionCommand(close, before: .distantFuture)
        try await f.answerParkCheck(.applied, beforeAnswering: {
            // Input sent through the app is refused while Copilot is asked, so no prompt is taken and then ended with it.
            XCTAssertEqual(f.model.performSessionAction(
                sessionId: f.id, action: self.send,
                operation: CLIOperationRequest(operationId: "send", conversationEpoch: "epoch-1")
            ), .conflict)
            XCTAssertEqual(f.model.sendPullRequestsSessionPrompt(
                requestId: UUID(), projectId: nil, sessionId: f.id, prompt: "Carry on"
            ).code, "busy")
        })
        response = await closing
        XCTAssertEqual(response.code, "closed")
        XCTAssertEqual(f.model.projects[0].sessions.map(\.id), [other.id])
        XCTAssertEqual(f.processes.ends, [[f.id]])
    }

    func testAScriptedCloseDoesNotAskASessionWhoseCopilotCannotAnswer() async throws {
        func closeOffScreen(_ f: Fixture) async -> ControlResponse {
            f.model.show(projectId: f.model.projects[0].id, sessionId: f.model.projects[0].sessions[1].id)
            return await f.model.closeSessionCommand(command("close-session", f.id), before: .distantFuture)
        }
        // A tracker from before parking does not take the question.
        let old = try Fixture(others: [Session(title: "Other", cwd: "/tmp")])
        try old.publish {
            $0.workflow = RemoteSessionWorkflow(
                observedAtMilliseconds: $0.workflow!.observedAtMilliseconds,
                capabilities: ["session-send"], sendReady: true
            )
        }
        // Nor can a Copilot that has exited: its marker is gone, and its last snapshot is still fresh.
        let exited = try Fixture(others: [Session(title: "Other", cwd: "/tmp")])
        try FileManager.default.removeItem(at: exited.marker)
        // Nor one a park has stopped, whatever snapshot it left.
        let parked = try Fixture(
            parked: ParkedSession(state: .parked, sinceMilliseconds: 1),
            others: [Session(title: "Other", cwd: "/tmp")]
        )
        // Nor one a park has told to quit and that has not gone yet: Copilot said it was idle before the stop.
        let cli = TranscriptController.CloseProcessIdentity(pid: 4_242, startSeconds: 1, startMicroseconds: 2)
        let stopping = try Fixture(
            parked: ParkedSession(state: .parking, sinceMilliseconds: 1, processes: [cli]),
            others: [Session(title: "Other", cwd: "/tmp")]
        )
        // Nor one whose Copilot runs on another host, where a park's question is never sent.
        let remote = try Fixture(others: [Session(title: "Other", cwd: "/tmp")])
        remote.model.setLiveAgentSessionsForTesting([])
        for f in [old, exited, parked, stopping, remote] {
            let response = await closeOffScreen(f)
            XCTAssertEqual(response.code, "closed")
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.question.path), "Copilot was not asked")
            XCTAssertEqual(f.processes.ends, [[f.id]])
        }
    }

    func testTheCommandLineWaitsForCopilotsAnswerToAClose() async throws {
        let other = Session(title: "Other", cwd: "/tmp")
        let f = try Fixture(others: [other])
        f.model.show(projectId: f.model.projects[0].id, sessionId: other.id)
        let environment = f.serve()
        defer { f.model.stopServer() }
        // The client blocks on the socket while the model answers on the main actor.
        let client = Task.detached { [environment, id = f.id] in
            CLIMain.run(["close-session", "--session", id], environment: environment)
        }
        // The question is asked once the request has crossed the socket.
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: f.question.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Copilot takes longer to answer than a command that does not wait allows.
        try await Task.sleep(for: .seconds(ControlClient().timeout + 0.5))
        try await f.answerParkCheck(.rejected)
        let exit = await client.value
        XCTAssertEqual(exit, 8)
        XCTAssertEqual(f.model.projects[0].sessions.map(\.id), [f.id, other.id])
        XCTAssertTrue(f.processes.ends.isEmpty)
    }
}
