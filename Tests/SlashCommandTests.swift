import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost
@testable import SwiftTerm

@MainActor
final class SlashCommandTests: XCTestCase {
    /// Two idle sessions whose Copilots are live and whose trackers offer a
    /// restart: `session` is the one on screen and `other` is another row of
    /// its project.
    @MainActor
    private final class Fixture {
        final class Copilot {
            var live: Set<String> = []
        }

        /// The row's Rename dialog: the name the user enters in it, or nil to cancel
        /// it, what its field held when it opened, and what the app said when it refused.
        final class RenameDialog {
            var name: String?
            var opened: [String] = []
            var refused: [String] = []
            /// What the dialog or the refusal, named by its title, does while it is up.
            var whileUp: (String) -> Void = { _ in }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session: Session
        let other: Session
        let model: AppModel
        let copilot = Copilot()
        let renameDialog = RenameDialog()
        let operation = AgentOperationProjection(conversationEpoch: "epoch-1", support: .receipts, receipts: [])
        let workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
            capabilities: ["session-send"], sendReady: true
        )
        /// What the composer sent to Copilot as messages.
        var sent: [RemoteSessionAction] = []

        var composer: DesktopSessionPromptComposer { model.sessionPromptComposer(sessionId: session.id) }
        var blocked: String? { composer.restartBlockedReason() }

        init() throws {
            _ = NSApplication.shared
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let session = Session(title: "Slash", cwd: root.path)
            let other = Session(title: "Other", cwd: root.path)
            self.session = session
            self.other = other
            let repository = StateRepository(path: root.appendingPathComponent("state.json"))
            let project = Project(
                name: "Slash", cwd: root.path, sessions: [session, other], selectedSessionId: session.id
            )
            try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
            let copilot = copilot
            let renameDialog = renameDialog
            copilot.live = [session.id, other.id]
            model = AppModel(
                stateRepository: repository,
                isAppActive: { false }, agentActivityDirectory: root, resumeMarkerDirectory: root,
                remotePromptLiveSessions: { _ in copilot.live },
                kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")),
                alertPresenter: { alert in
                    renameDialog.whileUp(alert.messageText)
                    guard let field = alert.accessoryView as? NSTextField else {
                        renameDialog.refused.append(alert.informativeText)
                        return .alertSecondButtonReturn
                    }
                    renameDialog.opened.append(field.stringValue)
                    field.stringValue = renameDialog.name ?? ""
                    return renameDialog.name == nil ? .alertSecondButtonReturn : .alertFirstButtonReturn
                }
            )
            try heartbeat(session)
            try heartbeat(other)
        }

        func close() {
            model.forcePendingSessionDestroys()
            model.detachAllClients()
            try? FileManager.default.removeItem(at: root)
        }

        private func file(_ session: Session, _ suffix: String) -> URL {
            root.appendingPathComponent("\(session.id).\(suffix)")
        }

        /// Publishes a session's tracker snapshot, as its heartbeat does, and has the model read it.
        func heartbeat(
            _ session: Session,
            offering capabilities: [String] = [
                "session-send", "session-restart", "session-rename", "session-autopilot",
            ],
            receipts: [TrackedOperationReceipt] = [], restartRequested: Bool = false, mode: String? = nil
        ) throws {
            let now = Date()
            let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
            var snapshot = AgentActivitySnapshot(
                schemaVersion: 1, updatedAt: now.ISO8601Format(.init(includingFractionalSeconds: true)),
                foregroundTurnActive: false, scheduledTurnActive: false, activeSubagents: [], schedules: [],
                idleGeneration: 0, lastIdleAborted: false, lastIdleTurnKind: nil, error: nil,
                pendingPermissionRequestIds: [], copilotSessionId: session.id,
                conversationEpoch: "epoch-1", operationReceiptVersion: 1, operationReceipts: receipts,
                workflow: RemoteSessionWorkflow(
                    observedAtMilliseconds: milliseconds, capabilities: capabilities,
                    sendReady: !restartRequested, restartRequested: restartRequested
                )
            )
            snapshot.runtimeActivity = RuntimeActivitySnapshot(processing: false, observedAtMilliseconds: milliseconds)
            snapshot.mode = mode
            try JSONEncoder().encode(snapshot).write(to: file(session, "agent-activity.json"))
            try Data(session.id.utf8).write(to: file(session, "copilot-session"))
            model.refreshAgentActivitySnapshots()
        }

        /// Plays the tracker: takes the request of that kind it was handed and says what Copilot
        /// did with it, applied unless told otherwise, in a snapshot that shows `mode`. Answers
        /// the action it was asked for.
        @discardableResult
        func confirm(
            _ kind: String, of session: Session, as state: RemoteOperationState = .applied,
            showing mode: String? = nil
        ) throws -> [String: Any] {
            let handoff = file(session, "\(kind).json")
            let asked = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: handoff)) as? [String: Any])
            try FileManager.default.removeItem(at: handoff)
            try heartbeat(session, receipts: [TrackedOperationReceipt(
                operationId: asked["operationId"] as? String, conversationEpoch: "epoch-1",
                kind: kind, state: state,
                updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
                payloadFingerprint: asked["payloadFingerprint"] as? String
            )], mode: mode)
            return asked["action"] as? [String: Any] ?? [:]
        }

        /// The tracker says it queued `/restart`.
        func confirmRestart(of session: Session) throws { try confirm("session-restart", of: session) }

        /// A tracker that exits removes its snapshot and any request it was handed.
        func stopTracker(of session: Session) throws {
            try FileManager.default.removeItem(at: file(session, "agent-activity.json"))
            try? FileManager.default.removeItem(at: file(session, "session-restart.json"))
            model.refreshAgentActivitySnapshots()
        }

        /// Whether the model has handed a session's tracker a request of that kind,
        /// after giving a request that was just made the chance to be written.
        func requested(_ kind: String, of session: Session) async -> Bool {
            let path = file(session, "\(kind).json").path
            for _ in 0..<20 where !FileManager.default.fileExists(atPath: path) {
                await Task.yield()
            }
            return FileManager.default.fileExists(atPath: path)
        }

        func restartRequested(of session: Session) async -> Bool { await requested("session-restart", of: session) }

        /// Gives a session's tab a terminal that runs a shell but writes what is typed
        /// into it to a pipe. The answer reads what has been typed since it last did:
        /// the app's input, and any reply the terminal itself made to the shell.
        func terminal(for session: Session) -> () -> String {
            var ends: [Int32] = [-1, -1]
            XCTAssertEqual(pipe(&ends), 0)
            let (typed, input) = (FileHandle(fileDescriptor: ends[0], closeOnDealloc: true), ends[1])
            let view = ProjectsTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
            view.replaceProcess { LocalProcess(delegate: $0, dispatchQueue: .main) { _ in input } }
            model.controllers[session.id] = TerminalController(
                sessionId: session.id, cwd: root.path, extraEnvironment: [:], dtachExecutable: nil, dtachSocket: nil,
                kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")), view: view
            )
            return {
                // A terminal that isn't running writes nothing. This says so at once, where the read's
                // deadline would give another reason, later.
                guard view.process.running else {
                    XCTFail("the terminal's shell is not running")
                    return ""
                }
                // The terminal writes in order, so a marker typed now ends what came before it.
                view.sendRemoteInput("\u{4}")
                var read = Data()
                while read.last != 4 {
                    // The terminal writes from a worker thread. When the process had none left, this
                    // read waited without end, so it waits for the pipe with a deadline first.
                    var pipe = pollfd(fd: typed.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    guard poll(&pipe, 1, 5_000) > 0 else {
                        XCTFail("the terminal did not write what was typed into it within 5 seconds")
                        return ""
                    }
                    let more = typed.availableData
                    if more.isEmpty { break }
                    read.append(more)
                }
                return String(decoding: read.dropLast(), as: UTF8.self)
            }
        }

        /// Presses Send, with the outcome a message gets from Copilot.
        func submit() async {
            await composer.send(workflow: workflow, operation: operation) { action in
                self.sent.append(action)
                return RemoteWorkflowActionResult(state: .applied, operationId: "operation")
            }
        }
    }

    func testRestartOnItsOwnAsksTheTrackerInsteadOfBeingSentAsAMessage() async throws {
        let f = try Fixture()
        defer { f.close() }

        f.composer.prompt = "/restart now"
        await f.submit()
        XCTAssertEqual(f.sent.map(\.prompt), ["/restart now"])

        f.composer.prompt = " /Restart\n"
        XCTAssertTrue(f.composer.canSend(workflow: f.workflow, operation: f.operation))
        let run = Task { await f.submit() }
        let requested = await f.restartRequested(of: f.session)
        XCTAssertTrue(requested)
        // Until the tracker answers, the draft stays and a second Run asks for nothing more.
        await f.submit()
        XCTAssertEqual(f.composer.prompt, " /Restart\n")
        XCTAssertEqual(f.composer.statusMessage, "Waiting for Copilot to confirm...")
        XCTAssertFalse(f.composer.canSend(workflow: f.workflow, operation: f.operation))

        try f.confirmRestart(of: f.session)
        await run.value
        XCTAssertNil(f.composer.statusMessage)
        XCTAssertEqual(f.composer.prompt, "")
        // Nothing went to Copilot as a message, and no terminal was started to type into.
        XCTAssertEqual(f.sent.count, 1)
        XCTAssertNil(f.model.controllers[f.session.id])
    }

    func testAnUnconfirmedRestartSaysSoAndADraftWrittenWhileWaitingIsKept() async throws {
        let f = try Fixture()
        defer { f.close() }

        // A tracker that stops before the app reads its answer leaves the outcome unknown.
        f.composer.prompt = "/restart"
        let unconfirmed = Task { await f.submit() }
        let requested = await f.restartRequested(of: f.session)
        XCTAssertTrue(requested)
        try f.stopTracker(of: f.session)
        await unconfirmed.value
        XCTAssertEqual(
            f.composer.statusMessage, "Couldn't confirm the outcome. Inspect the terminal before trying again."
        )
        XCTAssertEqual(f.composer.prompt, "/restart")

        // The tracker's answer doesn't erase a draft written while it was awaited.
        try f.heartbeat(f.session)
        let confirmed = Task { await f.submit() }
        let requestedAgain = await f.restartRequested(of: f.session)
        XCTAssertTrue(requestedAgain)
        f.composer.prompt = "next message"
        try f.confirmRestart(of: f.session)
        await confirmed.value
        XCTAssertNil(f.composer.statusMessage)
        XCTAssertEqual(f.composer.prompt, "next message")
    }

    func testBlockedStatesSayWhyAndKeepTheDraft() async throws {
        let f = try Fixture()
        defer { f.close() }
        let composer = f.composer
        composer.prompt = "/restart"
        XCTAssertNil(f.blocked)

        let notIdle = "Wait until Copilot is idle before restarting it"
        f.model.setStatus(.running, sessionId: f.session.id)
        XCTAssertEqual(f.blocked, notIdle)
        XCTAssertFalse(composer.canSend(workflow: f.workflow, operation: f.operation))
        await f.submit()
        XCTAssertEqual(composer.statusMessage, notIdle)
        XCTAssertEqual(composer.prompt, "/restart")
        f.model.setStatus(.idle, sessionId: f.session.id)
        XCTAssertNil(f.blocked)

        f.model.projects[0].sessions[0].backgroundAgentsActive = true
        XCTAssertEqual(f.blocked, notIdle)
        f.model.projects[0].sessions[0].backgroundAgentsActive = false

        f.model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        XCTAssertEqual(f.blocked, "This session is parked")
        f.model.projects[0].sessions[0].parked = nil

        // A tracker that offers no restart, or has stopped, leaves the terminal.
        let useTerminal = "This session can't be restarted from here. Run /restart in its terminal."
        try f.heartbeat(f.session, offering: ["session-send"])
        XCTAssertEqual(f.blocked, useTerminal)
        try f.stopTracker(of: f.session)
        XCTAssertEqual(f.blocked, useTerminal)
        try f.heartbeat(f.session)
        XCTAssertNil(f.blocked)

        // The tracker has moved to another conversation since the model read its snapshot.
        f.model.projects[0].sessions[0].agentActivity?.conversationEpoch = "epoch-0"
        await f.submit()
        XCTAssertEqual(
            composer.statusMessage, "The conversation changed. Review your message before sending again."
        )
        f.model.refreshAgentActivitySnapshots()

        // The host's admission still decides: no Copilot is running in the session.
        f.copilot.live.remove(f.session.id)
        XCTAssertNil(f.blocked)
        await f.submit()
        XCTAssertEqual(composer.statusMessage, "The session action was not accepted.")
        XCTAssertEqual(composer.prompt, "/restart")

        // None of that asked the tracker or went to Copilot as a message.
        let requested = await f.restartRequested(of: f.session)
        XCTAssertFalse(requested)
        XCTAssertEqual(f.sent.count, 0)
    }

    /// The sessions pane, in a window that stays open across the test.
    private func paneWindow(for model: AppModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 320, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: SessionBrowser(model: model, menu: model.menuState, showsProjects: .constant(true)))
        return window
    }

    /// The menu AppKit builds for a right-click on the pane's last row now.
    private func rowMenu(in window: NSWindow) throws -> NSMenu {
        window.contentView?.layoutSubtreeIfNeeded()
        for y in stride(from: CGFloat(2), to: 400, by: 4) {
            let point = NSPoint(x: 160, y: y)
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            var view = window.contentView?.hitTest(point)
            while let candidate = view {
                if let menu = candidate.menu(for: click) { return menu }
                view = candidate.superview
            }
        }
        return try XCTUnwrap(nil as NSMenu?)
    }

    func testRestartSessionAsksTheRowItWasChosenOnAndIsDisabledWhileItCannotRestart() async throws {
        let f = try Fixture()
        defer { f.close() }
        XCTAssertEqual(f.model.globalSelectedSessionId, f.session.id)
        let row = paneWindow(for: f.model)

        // The other row is the last. Its item is enabled, and choosing it asks that row's tracker only.
        let menu = try rowMenu(in: row)
        let restart = try XCTUnwrap(menu.item(withTitle: "Restart Session"))
        XCTAssertTrue(restart.isEnabled)
        menu.performActionForItem(at: menu.index(of: restart))
        let requestedInRow = await f.restartRequested(of: f.other)
        XCTAssertTrue(requestedInRow)
        let requestedOnScreen = await f.restartRequested(of: f.session)
        XCTAssertFalse(requestedOnScreen)

        // The row's item follows what the model publishes about its session.
        f.model.setStatus(.running, sessionId: f.other.id)
        XCTAssertEqual(try rowMenu(in: row).item(withTitle: "Restart Session")?.isEnabled, false)
        f.model.setStatus(.idle, sessionId: f.other.id)
        XCTAssertEqual(try rowMenu(in: row).item(withTitle: "Restart Session")?.isEnabled, true)

        // A heartbeat that only refreshes the tracker's observation is not published, so an
        // item judged while it was stale is judged again by the publish a right-click makes.
        f.model.projects[0].sessions[1].agentActivity?.workflow?.observedAtMilliseconds -= 16_000
        XCTAssertEqual(try rowMenu(in: row).item(withTitle: "Restart Session")?.isEnabled, false)
        try f.heartbeat(f.other)
        f.model.objectWillChange.send()
        XCTAssertEqual(try rowMenu(in: row).item(withTitle: "Restart Session")?.isEnabled, true)

        // The Session menu's item follows the session on screen.
        f.model.syncMenuState(includeRuntimeAttention: true)
        XCTAssertTrue(f.model.menuState.snapshot.selectedSessionCanRestart)
        f.model.setStatus(.running, sessionId: f.session.id)
        f.model.syncMenuState(includeRuntimeAttention: true)
        XCTAssertFalse(f.model.menuState.snapshot.selectedSessionCanRestart)
    }

    func testRestartIdleSessionsAsksTheIdleSessionsAndLeavesABusyOneAlone() async throws {
        let f = try Fixture()
        defer { f.close() }
        f.model.setStatus(.running, sessionId: f.session.id)

        f.model.restartIdleSessions(inProjectId: f.model.projects[0].id)
        let requestedIdle = await f.restartRequested(of: f.other)
        XCTAssertTrue(requestedIdle)
        let requestedBusy = await f.restartRequested(of: f.session)
        XCTAssertFalse(requestedBusy)
    }

    func testRenameAsksTheSessionsTrackerWhileCopilotWorksAndTypesNothing() async throws {
        let f = try Fixture()
        defer { f.close() }
        let typed = f.terminal(for: f.session)
        let typedInOther = f.terminal(for: f.other)
        let rename = RemoteSessionActionKind.rename.rawValue

        // The message field: Run asks the tracker, working or not, and waits for its answer.
        f.model.setStatus(.running, sessionId: f.session.id)
        f.composer.prompt = " /Rename  New name \n"
        XCTAssertTrue(f.composer.canSend(workflow: f.workflow, operation: f.operation))
        let run = Task { await f.submit() }
        let requested = await f.requested(rename, of: f.session)
        XCTAssertTrue(requested)
        XCTAssertEqual(f.composer.statusMessage, "Waiting for Copilot to confirm...")
        XCTAssertEqual(try f.confirm(rename, of: f.session)["name"] as? String, "New name")
        await run.value
        XCTAssertEqual(f.composer.prompt, "")
        XCTAssertNil(f.composer.statusMessage)

        // A row's Rename asks for the name in an empty field and asks that row's tracker.
        f.renameDialog.name = "Row name"
        let row = Task { await f.model.renameSessionInteractive(f.other.id) }
        let requestedInRow = await f.requested(rename, of: f.other)
        XCTAssertTrue(requestedInRow)
        XCTAssertEqual(f.renameDialog.opened, [""])
        XCTAssertEqual(try f.confirm(rename, of: f.other)["name"] as? String, "Row name")
        await row.value
        XCTAssertEqual(f.renameDialog.refused, [])
        // A cancelled dialog asks for nothing.
        f.renameDialog.name = nil
        await f.model.renameSessionInteractive(f.other.id)
        let requestedAfterCancel = await f.requested(rename, of: f.other)
        XCTAssertFalse(requestedAfterCancel)

        // Nothing was typed into either terminal or went to Copilot as a message.
        XCTAssertFalse(typed().contains("/rename"))
        XCTAssertFalse(typedInOther().contains("/rename"))
        XCTAssertEqual(f.sent.count, 0)
    }

    func testRenameSaysWhyItCannotRunAndAsksNothing() async throws {
        let f = try Fixture()
        defer { f.close() }
        _ = f.terminal(for: f.session)
        let composer = f.composer
        var blocked: String? { composer.slashCommandBlockedReason }

        // The name is missing, runs over a line, or is one Copilot would refuse.
        composer.prompt = "/rename "
        XCTAssertEqual(blocked, "Enter a new name after /rename")
        composer.prompt = "/rename one\ntwo"
        XCTAssertEqual(blocked, "Choose or finish a single-line slash command")
        XCTAssertFalse(composer.canSend(workflow: f.workflow, operation: f.operation))
        composer.prompt = "/rename say \"hi\""
        XCTAssertEqual(blocked, RemoteSessionAction.invalidSessionNameMessage)
        await f.submit()
        XCTAssertEqual(composer.statusMessage, RemoteSessionAction.invalidSessionNameMessage)
        XCTAssertEqual(composer.prompt, "/rename say \"hi\"")
        composer.prompt = "/rename New name"
        XCTAssertNil(blocked)

        // Copilot working, in the foreground or the background, is no reason to wait.
        f.model.setStatus(.running, sessionId: f.session.id)
        XCTAssertNil(blocked)
        f.model.setStatus(.idle, sessionId: f.session.id)
        f.model.projects[0].sessions[0].backgroundAgentsActive = true
        XCTAssertNil(blocked)
        f.model.projects[0].sessions[0].backgroundAgentsActive = false

        f.model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        XCTAssertEqual(blocked, "This session is parked")
        f.model.projects[0].sessions[0].parked = nil

        // The tracker has queued Copilot's /restart, and Copilot has not come back from it.
        try f.heartbeat(f.session, offering: [], restartRequested: true)
        XCTAssertEqual(blocked, "Restart requested. Check Terminal before sending more work.")

        // A tracker that offers no rename, or has stopped, leaves the terminal.
        let useTerminal = "This session can't be renamed from here. Run /rename in its terminal."
        try f.heartbeat(f.session, offering: ["session-send"])
        XCTAssertEqual(blocked, useTerminal)
        await f.submit()
        XCTAssertEqual(composer.statusMessage, useTerminal)
        XCTAssertEqual(composer.prompt, "/rename New name")
        // A row's Rename refused once its dialog is answered says why too.
        f.renameDialog.name = "Row name"
        await f.model.renameSessionInteractive(f.session.id)
        XCTAssertEqual(f.renameDialog.refused, [useTerminal])
        try f.stopTracker(of: f.session)
        XCTAssertEqual(blocked, useTerminal)
        try f.heartbeat(f.session)
        XCTAssertNil(blocked)

        // The other row has no terminal to show Copilot's new title, and none is started.
        let refused = await f.model.renameSession(f.other.id, to: "New name")
        XCTAssertEqual(refused.message, "This session has no terminal")
        XCTAssertNil(f.model.controllers[f.other.id])
        XCTAssertEqual(f.model.renameBlockedReason(sessionId: "closed"), "This session is no longer open")

        // None of that asked a tracker or went to Copilot as a message.
        for session in [f.session, f.other] {
            let requested = await f.requested(RemoteSessionActionKind.rename.rawValue, of: session)
            XCTAssertFalse(requested)
        }
        XCTAssertEqual(f.sent.count, 0)
    }

    func testARowsRenameRunsItsDialogAndItsRefusalWhereTheMainQueueIsStillServed() async throws {
        let f = try Fixture()
        defer { f.close() }
        var served: [String] = []
        f.renameDialog.whileUp = { title in
            if nestedRunLoopServesTheMainQueue() { served.append(title) }
        }
        // The row's button starts a task. The other row has no terminal, so its rename is refused.
        f.renameDialog.name = "Row name"
        await Task { await f.model.renameSessionInteractive(f.other.id) }.value
        XCTAssertEqual(f.renameDialog.refused, ["This session has no terminal"])
        XCTAssertEqual(
            served, ["Rename Session", "Couldn't Rename Session"], "the main queue is served while each is up")
    }

    func testAutopilotAsksTheSessionsTrackerWhichWayWhileCopilotWorksAndAnObjectiveIsAMessage() async throws {
        let f = try Fixture()
        defer { f.close() }
        let typed = f.terminal(for: f.session)
        let autopilot = RemoteSessionActionKind.autopilot.rawValue

        // Run asks the tracker, working or not, for on or off. On its own the command asks for
        // the opposite of the mode the session shows, and for the same again while that shows.
        f.model.setStatus(.running, sessionId: f.session.id)
        let drafts: [(draft: String, shown: String?, asked: Bool, said: String)] = [
            (" /Autopilot ON\n", nil, true, "Copilot queued /autopilot on."),
            ("/autopilot off", nil, false, "Copilot queued /autopilot off."),
            ("/autopilot", nil, true, "Copilot queued /autopilot on."),
            ("/autopilot", "autopilot", false, "Copilot queued /autopilot off."),
            ("/autopilot", "autopilot", false, "Copilot queued /autopilot off."),
            ("/autopilot", "plan", true, "Copilot queued /autopilot on."),
            // A setting that is typed is the one asked for, whatever the session shows.
            ("/autopilot on", "autopilot", true, "Copilot queued /autopilot on."),
        ]
        for (number, (draft, shown, asked, said)) in drafts.enumerated() {
            let row = "row \(number): \(draft) while the session shows \(shown ?? "no mode")"
            if let shown { try f.heartbeat(f.session, mode: shown) }
            f.composer.prompt = draft
            XCTAssertTrue(f.composer.canSend(workflow: f.workflow, operation: f.operation), row)
            let run = Task { await f.submit() }
            let requested = await f.requested(autopilot, of: f.session)
            XCTAssertTrue(requested, row)
            // The tracker's answer comes with a snapshot that shows no mode.
            XCTAssertEqual(try f.confirm(autopilot, of: f.session)["autopilot"] as? Bool, asked, row)
            await run.value
            // The draft clears, and the composer says what Copilot queued: the transcript lists queued prompts only.
            XCTAssertEqual(f.composer.prompt, "", row)
            XCTAssertEqual(f.composer.statusMessage, said, row)
        }
        XCTAssertEqual(f.sent.count, 0)

        // Anything else after it is an objective, which only Copilot takes: it goes as a message.
        f.composer.prompt = "/autopilot fix the tests"
        await f.submit()
        XCTAssertEqual(f.sent.map(\.prompt), ["/autopilot fix the tests"])
        XCTAssertEqual(ComposerSlashCommand.suggestions(for: "/au").map(\.title), ["/autopilot"])
        // Nothing was typed into the terminal.
        XCTAssertFalse(typed().contains("/autopilot"))
    }

    func testAutopilotOnItsOwnWithAnUnknownOutcomeStaysAsTheCommandItAskedFor() async throws {
        let f = try Fixture()
        defer { f.close() }
        let autopilot = RemoteSessionActionKind.autopilot.rawValue

        // The tracker cannot say what Copilot did with the command. Copilot did switch, and by
        // the tracker's answer the session shows it.
        f.composer.prompt = "/autopilot"
        let unknown = Task { await f.submit() }
        let requested = await f.requested(autopilot, of: f.session)
        XCTAssertTrue(requested)
        let asked = try f.confirm(autopilot, of: f.session, as: .indeterminate, showing: "autopilot")
        XCTAssertEqual(asked["autopilot"] as? Bool, true)
        await unknown.value
        // The draft stays to be run again, as the command that was asked for.
        XCTAssertEqual(f.composer.statusMessage, "Outcome unknown. Inspect the terminal before trying again.")
        XCTAssertEqual(f.composer.prompt, "/autopilot on")

        // Run again, the draft asks for on again.
        let again = Task { await f.submit() }
        let requestedAgain = await f.requested(autopilot, of: f.session)
        XCTAssertTrue(requestedAgain)
        XCTAssertEqual(try f.confirm(autopilot, of: f.session)["autopilot"] as? Bool, true)
        await again.value
        XCTAssertEqual(f.composer.prompt, "")

        // A draft written while the answer was awaited is left as it is.
        f.composer.prompt = "/autopilot"
        let rewritten = Task { await f.submit() }
        let requestedOnceMore = await f.requested(autopilot, of: f.session)
        XCTAssertTrue(requestedOnceMore)
        f.composer.prompt = "next message"
        try f.confirm(autopilot, of: f.session, as: .indeterminate)
        await rewritten.value
        XCTAssertEqual(f.composer.prompt, "next message")
    }

    func testAutopilotSaysWhyItCannotRunAndAsksNothing() async throws {
        let f = try Fixture()
        defer { f.close() }
        let composer = f.composer
        var blocked: String? { composer.slashCommandBlockedReason }
        composer.prompt = "/autopilot off"
        XCTAssertNil(blocked)

        f.model.projects[0].sessions[0].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        XCTAssertEqual(blocked, "This session is parked")
        f.model.projects[0].sessions[0].parked = nil

        // A tracker that offers no switch, or has stopped, leaves the terminal.
        let useTerminal = "Autopilot can't be switched from here. Run /autopilot in the session's terminal."
        try f.heartbeat(f.session, offering: ["session-send"])
        XCTAssertEqual(blocked, useTerminal)
        XCTAssertFalse(composer.canSend(workflow: f.workflow, operation: f.operation))
        await f.submit()
        XCTAssertEqual(composer.statusMessage, useTerminal)
        XCTAssertEqual(composer.prompt, "/autopilot off")
        try f.stopTracker(of: f.session)
        XCTAssertEqual(blocked, useTerminal)

        let requested = await f.requested(RemoteSessionActionKind.autopilot.rawValue, of: f.session)
        XCTAssertFalse(requested)
        XCTAssertEqual(f.sent.count, 0)
    }

    func testASessionInAutopilotSaysSoOnItsRowAndInTheSnapshotOtherClientsRead() throws {
        let f = try Fixture()
        defer { f.close() }
        func row() -> SessionRow {
            SessionRow(session: f.model.projects[0].sessions[0], isActive: false, onSelect: {}, onClose: {})
        }
        func served() -> String? { f.model.remoteWorkspaceSnapshot().projects[0].sessions[0].mode }
        let unmarked = row()
        XCTAssertFalse(unmarked.accessibilityStatus.contains("Autopilot"))
        XCTAssertNil(served())

        // The row is drawn again when the mode changes, and says so.
        try f.heartbeat(f.session, mode: "autopilot")
        XCTAssertTrue(row().accessibilityStatus.hasSuffix(", Autopilot"))
        XCTAssertNotEqual(row(), unmarked)
        XCTAssertEqual(served(), "autopilot")

        // Copilot's other modes are passed on and not marked.
        try f.heartbeat(f.session, mode: "plan")
        XCTAssertEqual(row(), unmarked)
        XCTAssertEqual(served(), "plan")

        // A tracker that has stopped reports none.
        try f.heartbeat(f.session, mode: "autopilot")
        try f.stopTracker(of: f.session)
        XCTAssertEqual(row(), unmarked)
        XCTAssertNil(served())
    }

    func testResumeOpensASessionByItsIdOrFindSessionAndAsksNoTracker() async throws {
        let f = try Fixture()
        defer { f.close() }
        let typed = f.terminal(for: f.session)
        let composer = f.composer
        // What the composer asks the app for, and the app's answer to it.
        var asked: [String] = []
        var refusal: String?
        var findSessionOpened = 0
        composer.resume = { asked.append($0); return refusal }
        composer.findSession = { findSessionOpened += 1 }
        let id = UUID().uuidString

        // With a session id, Run asks the app to open that session, whatever Copilot is doing here.
        f.model.setStatus(.running, sessionId: f.session.id)
        composer.prompt = " /Resume \(id)\n"
        XCTAssertTrue(composer.canSend(workflow: f.workflow, operation: f.operation))
        await f.submit()
        XCTAssertEqual(asked, [id])
        XCTAssertNil(composer.statusMessage)
        XCTAssertEqual(composer.prompt, "")

        // A session the app cannot open keeps the draft, and the composer says why.
        refusal = "That Copilot session no longer exists."
        composer.prompt = "/resume \(id)"
        await f.submit()
        XCTAssertEqual(asked, [id, id])
        XCTAssertEqual(composer.statusMessage, refusal)
        XCTAssertEqual(composer.prompt, "/resume \(id)")

        // On its own it opens Find Session.
        composer.prompt = "/resume"
        XCTAssertTrue(composer.canSend(workflow: f.workflow, operation: f.operation))
        await f.submit()
        XCTAssertEqual(findSessionOpened, 1)
        XCTAssertEqual(asked.count, 2)
        XCTAssertNil(composer.statusMessage)
        XCTAssertEqual(composer.prompt, "")

        // None of that went to Copilot as a message, asked its tracker to restart, or was typed.
        XCTAssertEqual(f.sent.count, 0)
        let restartRequested = await f.restartRequested(of: f.session)
        XCTAssertFalse(restartRequested)
        XCTAssertFalse(typed().contains("/resume"))

        // Anything else after it is Copilot's own command, and goes as a message as before.
        composer.prompt = "/resume my session"
        await f.submit()
        XCTAssertEqual(f.sent.map(\.prompt), ["/resume my session"])
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(ComposerSlashCommand.suggestions(for: "/resu").map(\.title), ["/resume <session id>"])
    }

    func testRenameTakesTheRestOfItsLineAsTheNameAndIsNeverAMessage() {
        XCTAssertEqual(ComposerSlashCommand.suggestions(for: "/ren").map(\.title), ["/rename <new name>"])
        XCTAssertEqual(ComposerSlashCommand.rename.completion, "/rename ")
        XCTAssertTrue(ComposerSlashCommand.suggestions(for: "/rename ").isEmpty)
        for (draft, name) in [
            ("/rename", ""), ("/rename ", ""), (" /Rename  New  name \n", "New  name"),
            ("/rename one\ntwo", "one\ntwo"),
        ] {
            let parsed = ComposerSlashCommand.parse(draft)
            XCTAssertEqual(parsed?.command, .rename, draft)
            XCTAssertEqual(parsed?.argument, name, draft)
        }
        XCTAssertNil(ComposerSlashCommand.parse("/renamed x"))
    }

    func testSuggestionsAreOfferedWhileTheDraftCouldStillBecomeTheCommand() {
        XCTAssertEqual(
            ComposerSlashCommand.suggestions(for: "/").map(\.command),
            ["/restart", "/rename", "/autopilot", "/resume", "/ask"]
        )
        XCTAssertEqual(ComposerSlashCommand.suggestions(for: " /RES").map(\.command), ["/restart", "/resume"])
        XCTAssertEqual(ComposerSlashCommand.suggestions(for: "/restart").map(\.summary), [
            "Restart Copilot and preserve this session",
        ])
        for draft in ["", "restart", "/model", "/restart now", "please /restart"] {
            XCTAssertTrue(ComposerSlashCommand.suggestions(for: draft).isEmpty, draft)
        }
        XCTAssertNil(ComposerSlashCommand.parse("please /restart"))
    }
}
