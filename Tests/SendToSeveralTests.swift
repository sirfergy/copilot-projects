import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// Session > Send to Several Sessions…, driven through the model's alert presenter. A session's tracker
/// is a file in a temporary folder, so a send hands its prompt to a file there and to no terminal.
@MainActor
final class SendToSeveralTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var model: AppModel!
    private let suite = "send-to-several-\(UUID().uuidString)"
    private let cwd = "/tmp"
    /// What the test does with the dialog each time it is shown, first to last. Shown once more, it is cancelled.
    private var dialog: [(NSAlert) -> NSApplication.ModalResponse] = []
    /// How many times the dialog was shown.
    private var shown = 0
    /// The title and the message of each alert that is not the dialog.
    private var alerts: [[String]] = []
    /// The sessions whose Copilot a resume started.
    private var started: [String] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        model = nil
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// Two projects. The first stores a child after another top-level session.
    private var twoProjects: [Project] {
        [
            Project(id: "A", name: "Features", cwd: cwd, sessions: [
                Session(id: "ship", title: "Ship it", cwd: cwd),
                Session(id: "review", title: "Review", cwd: cwd),
                Session(id: "fix", title: "Fix the build", cwd: cwd, parentSessionId: "ship"),
            ]),
            Project(id: "B", name: "Website", cwd: cwd, sessions: [Session(id: "docs", title: "Docs", cwd: cwd)]),
        ]
    }

    /// Starts the model over `projects`. Each session in `ready` has a tracker that takes a prompt now.
    private func start(_ projects: [Project], ready: [String]) throws {
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: projects, selectedProjectId: projects[0].id))
        model = AppModel(
            stateRepository: repository, agentActivityDirectory: root, resumeMarkerDirectory: root,
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")),
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")),
            alertPresenter: { [unowned self] alert in
                guard alert.accessoryView != nil else {
                    alerts.append([alert.messageText, alert.informativeText])
                    return .alertFirstButtonReturn
                }
                shown += 1
                return shown <= dialog.count ? dialog[shown - 1](alert) : .alertSecondButtonReturn
            },
            defaults: defaults
        )
        model.parkingRuntime = ParkingRuntime(
            hasMaster: { _ in false }, startTerminal: { [unowned self] _, sessionId in started.append(sessionId) }
        )
        var snapshot = AgentActivitySnapshot.tracker(processing: false)
        snapshot.operationReceiptVersion = 1
        snapshot.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
            capabilities: [RemoteSessionActionKind.send.rawValue], sendReady: true
        )
        for sessionId in ready { try model.publishTracker(snapshot, sessionId: sessionId) }
    }

    /// Where a send hands the session's tracker its action.
    private func slot(_ sessionId: String) -> URL {
        root.appendingPathComponent("\(sessionId).session-send.json")
    }

    /// The action a send handed the session's tracker, or nil when it was handed none.
    private func handed(_ sessionId: String) throws -> RemoteSessionAction? {
        struct Handoff: Decodable { let action: RemoteSessionAction }
        guard FileManager.default.fileExists(atPath: slot(sessionId).path) else { return nil }
        return try JSONDecoder().decode(Handoff.self, from: Data(contentsOf: slot(sessionId))).action
    }

    /// The scroll view that holds the checklist.
    private func checklist(_ alert: NSAlert) -> NSScrollView? {
        alert.accessoryView?.subviews.compactMap { $0 as? NSScrollView }.first { !($0.documentView is NSTextView) }
    }

    /// What the checklist holds, from the top of the dialog down: each project's name, then its sessions' checkboxes.
    private func list(_ alert: NSAlert) -> [NSView] {
        guard let accessory = alert.accessoryView else { return [] }
        func height(_ view: NSView) -> CGFloat { accessory.convert(view.bounds, from: view).midY }
        return (checklist(alert)?.documentView?.subviews ?? []).sorted { height($0) > height($1) }
    }

    private func checkboxes(_ alert: NSAlert) -> [NSButton] {
        list(alert).compactMap { $0 as? NSButton }
    }

    private func tick(_ titles: String..., in alert: NSAlert) {
        for box in checkboxes(alert) where titles.contains(box.title) { box.state = .on }
    }

    private func textView(_ alert: NSAlert) -> NSTextView {
        alert.accessoryView?.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first
            ?? NSTextView()
    }

    private func popUp(_ alert: NSAlert) -> NSPopUpButton? {
        alert.accessoryView?.subviews.compactMap { $0 as? NSPopUpButton }.first
    }

    /// Puts a session where `state` says it is in parking, or back out of it.
    private func park(_ sessionId: String, _ state: ParkedSession.State?) {
        guard let at = model.locateIndex(sessionId) else { return XCTFail("\(sessionId) is gone") }
        model.projects[at.p].sessions[at.s].parked = state.map { ParkedSession(state: $0, sinceMilliseconds: 1) }
    }

    /// The line the session asks the user with, or nil when it asks nothing.
    private func ask(_ sessionId: String) -> String? {
        model.locateIndex(sessionId).flatMap { model.projects[$0.p].sessions[$0.s].ask }
    }

    func testEachCheckedSessionIsHandedThePromptAsAPlainQueuedSendAndAnUncheckedOneNothing() throws {
        try start(twoProjects, ready: ["ship", "review", "fix", "docs"])
        dialog = [{ [unowned self] alert in
            // A child without its parent, and a session of another project.
            tick("Fix the build", "Docs", in: alert)
            textView(alert).string = "Report where you are.\nOne line."
            return .alertFirstButtonReturn
        }]
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(shown, 1)
        // The prompt alone, with no line naming a sender, queued as a script's plain send queues it.
        let sent = RemoteSessionAction(kind: .send, prompt: "Report where you are.\nOne line.", mode: .enqueue)
        XCTAssertEqual(try handed("fix"), sent)
        XCTAssertEqual(try handed("docs"), sent)
        XCTAssertNil(try handed("ship"))
        XCTAssertNil(try handed("review"))
        // Every checked session was handed it, so nothing more is shown.
        XCTAssertEqual(alerts, [])
    }

    func testTheDialogListsEverySessionUnderItsProjectWithNothingChecked() throws {
        try start(twoProjects, ready: [])
        dialog = [{ [unowned self] alert in
            XCTAssertEqual(alert.messageText, "Send to Several Sessions")
            XCTAssertEqual(alert.buttons.map(\.title), ["Send", "Cancel"])
            XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r")
            XCTAssertEqual(alert.buttons[0].keyEquivalentModifierMask, [.command])
            XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}")
            XCTAssertTrue(alert.window.initialFirstResponder === textView(alert))
            XCTAssertEqual(textView(alert).string, "")
            XCTAssertEqual(textView(alert).accessibilityLabel(), "Prompt")
            // A child comes under its parent as in the session list, wherever it is stored.
            XCTAssertEqual(
                list(alert).map { ($0 as? NSButton)?.title ?? ($0 as? NSTextField)?.stringValue },
                ["Features", "Ship it", "Fix the build", "Review", "Website", "Docs"]
            )
            let boxes = checkboxes(alert)
            XCTAssertEqual(boxes.map(\.state), [.off, .off, .off, .off])
            XCTAssertEqual(boxes.map(\.isEnabled), [true, true, true, true])
            // Tab moves from box to box past the project's name, so VoiceOver hears it with each.
            XCTAssertEqual(
                boxes.map { $0.accessibilityLabel() },
                ["Ship it, Features", "Fix the build, Features", "Review, Features", "Docs, Website"]
            )
            XCTAssertGreaterThan(boxes[1].frame.minX, boxes[0].frame.minX)
            XCTAssertEqual(boxes[2].frame.minX, boxes[0].frame.minX)
            // No swipe moves the list sideways: it is no wider than its scroll view shows beside a scroll bar.
            let scrollView = checklist(alert)
            scrollView?.scrollerStyle = .legacy
            scrollView?.tile()
            let shown = scrollView?.contentSize.width ?? 0
            XCTAssertLessThanOrEqual(scrollView?.documentView?.frame.width ?? .infinity, shown)
            return .alertSecondButtonReturn
        }]
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(shown, 1)
    }

    func testAParkedSessionCannotBeCheckedAndOneParkedWhileTheDialogIsOpenIsNamedAndStaysStopped() throws {
        var asleep = Session(id: "asleep", title: "Asleep", cwd: cwd)
        asleep.parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        var stuck = Session(id: "stuck", title: "Stuck", cwd: cwd)
        stuck.parked = ParkedSession(state: .failed, sinceMilliseconds: 1)
        let sessions = [asleep, stuck, Session(id: "awake", title: "Awake", cwd: cwd)]
        try start([Project(id: "A", name: "Features", cwd: cwd, sessions: sessions)], ready: ["awake"])
        /// Checks Awake, which is then parked as far as `state` while the dialog is still open.
        func checkAwake(then state: ParkedSession.State) -> (NSAlert) -> NSApplication.ModalResponse {
            { [unowned self] alert in
                tick("Awake", in: alert)
                textView(alert).string = "Carry on"
                park("awake", state)
                return .alertFirstButtonReturn
            }
        }
        dialog = [{ [unowned self] alert in
            // Each says where it is in parking, in the words of its row in the session list.
            XCTAssertEqual(checkboxes(alert).map(\.title), ["Asleep — Parked", "Stuck — Couldn't resume", "Awake"])
            XCTAssertEqual(checkboxes(alert).map(\.isEnabled), [false, false, true])
            return checkAwake(then: .parked)(alert)
        }]
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(alerts, [["Sent to 0 of 1 session", "Awake: Parked"]])
        XCTAssertNil(try handed("awake"))
        // A send would have been refused, and would still have started the session's Copilot.
        XCTAssertEqual(started, [])
        XCTAssertEqual(model.parkedState("awake"), .parked)

        // On its way out of parking it is passed over too, and the alert says where it is.
        park("awake", nil)
        dialog.append(checkAwake(then: .resuming))
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(alerts.last, ["Sent to 0 of 1 session", "Awake: Resuming…"])
        XCTAssertNil(try handed("awake"))
    }

    func testASessionThatRefusesIsNamedWithTheSendsReasonAndTheSessionsAfterItStillGetThePrompt() throws {
        // Docs has no tracker, as a tab without Copilot has none.
        try start(twoProjects, ready: ["ship", "review", "fix"])
        model.setStatus(.waiting, sessionId: "ship")
        dialog = [{ [unowned self] alert in
            tick("Ship it", "Review", "Docs", in: alert)
            textView(alert).string = "Carry on"
            return .alertFirstButtonReturn
        }]
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(alerts, [[
            "Sent to 1 of 3 sessions",
            "Ship it: The session is waiting for your input in the terminal.\n"
                + "Docs: That session can’t take a prompt from here right now. "
                + "Check that Copilot is running in its terminal, or type the prompt there.",
        ]])
        XCTAssertNil(try handed("ship"))
        XCTAssertEqual(try handed("review")?.prompt, "Carry on")
        XCTAssertNil(try handed("docs"))
    }

    func testASendThatCouldNotBeConfirmedIsListedWithItsReasonAndCountedApart() throws {
        try start(twoProjects, ready: ["ship", "review", "fix", "docs"])
        // A ledger that cannot be read makes every send answer "could not confirm", before anything is handed over.
        try Data("not a ledger".utf8).write(to: root.appendingPathComponent("ledger.json"))
        dialog = [{ [unowned self] alert in
            tick("Ship it", "Review", "Docs", in: alert)
            textView(alert).string = "Carry on"
            // Review is parked meanwhile: it is listed with the others, and not as unconfirmed.
            park("review", .parked)
            return .alertFirstButtonReturn
        }]
        model.sendToSeveralSessionsInteractive()
        let reason = "Could not confirm whether Copilot received the prompt. Inspect the terminal before trying again."
        XCTAssertEqual(alerts, [[
            "Sent to 0 of 3 sessions, 2 unconfirmed",
            "Ship it: \(reason)\nReview: Parked\nDocs: \(reason)",
        ]])
    }

    func testOnlyACheckedSessionThatTakesThePromptLosesTheLineItAsksYouWith() throws {
        // Docs has no tracker, so it refuses the prompt.
        try start(twoProjects, ready: ["ship", "review", "fix"])
        let line = "Merge now or after the release"
        for sessionId in ["ship", "review", "fix", "docs"] { model.setAsk(line, sessionId: sessionId) }
        dialog = [{ [unowned self] alert in
            tick("Ship it", "Review", "Docs", in: alert)
            textView(alert).string = "Merge now"
            park("ship", .parked)
            return .alertFirstButtonReturn
        }]
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(alerts.last?[0], "Sent to 1 of 3 sessions")
        // The prompt is the user's own, so the session that took it has its answer.
        XCTAssertNil(ask("review"))
        // One parked meanwhile, one that refused and one left unchecked were not answered.
        XCTAssertEqual(ask("ship"), line)
        XCTAssertEqual(ask("docs"), line)
        XCTAssertEqual(ask("fix"), line)

        // A ledger that cannot be read makes a send answer "could not confirm": the user may not have been heard.
        try Data("not a ledger".utf8).write(to: root.appendingPathComponent("ledger.json"))
        dialog.append { [unowned self] alert in
            tick("Fix the build", in: alert)
            textView(alert).string = "Merge now"
            return .alertFirstButtonReturn
        }
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(alerts.last?[0], "Sent to 0 of 1 session, 1 unconfirmed")
        XCTAssertEqual(ask("fix"), line)
    }

    func testASendWithNoPromptOrNothingCheckedKeepsTheDialogOpenAndCancelSendsNothing() throws {
        try start(twoProjects, ready: ["ship", "review", "fix", "docs"])
        let tooLong = String(repeating: "a", count: SessionInputValidation.maximumPromptBytes + 1)
        let noPrompt = "Enter a prompt of at most 8,192 UTF-8 bytes, without terminal control characters. "
            + "Command-Return sends."
        dialog = [
            { [unowned self] alert in
                tick("Review", in: alert)
                return .alertFirstButtonReturn
            },
            { [unowned self] alert in
                XCTAssertEqual(alert.informativeText, noPrompt)
                // What was checked and typed is kept.
                XCTAssertEqual(checkboxes(alert).map(\.state), [.off, .off, .on, .off])
                textView(alert).string = tooLong
                return .alertFirstButtonReturn
            },
            { [unowned self] alert in
                XCTAssertEqual(alert.informativeText, noPrompt)
                XCTAssertEqual(textView(alert).string, tooLong)
                checkboxes(alert).forEach { $0.state = .off }
                textView(alert).string = "Carry on"
                return .alertFirstButtonReturn
            },
            { [unowned self] alert in
                XCTAssertEqual(alert.informativeText, "Check at least one session. Command-Return sends.")
                XCTAssertEqual(textView(alert).string, "Carry on")
                tick("Review", in: alert)
                return .alertSecondButtonReturn
            },
        ]
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(shown, 4)
        XCTAssertEqual(alerts, [])
        for sessionId in ["ship", "review", "fix", "docs"] { XCTAssertNil(try handed(sessionId), sessionId) }
    }

    func testChoosingAQuickReplyFillsThePromptAndSendsNothingByItself() throws {
        QuickReplyConfiguration.save([
            QuickReplyItem(label: "Rebase", prompt: "Rebase onto main first"),
            QuickReplyItem(label: "None", prompt: "No reply needed"),
        ], to: defaults)
        try start(twoProjects, ready: ["ship", "review", "fix", "docs"])
        dialog = [{ [unowned self] alert in
            guard let popUp = popUp(alert) else {
                XCTFail("The dialog has no quick-reply pop-up")
                return .alertSecondButtonReturn
            }
            // A reply with the first item's name keeps that item beside it.
            XCTAssertEqual(popUp.itemTitles, ["None", "Rebase", "None"])
            XCTAssertEqual(popUp.indexOfSelectedItem, 0)
            XCTAssertEqual(popUp.accessibilityLabel(), "Quick reply")
            tick("Review", in: alert)
            let prompt = textView(alert)
            /// Ends the event the edits so far belong to, which closes its undo group.
            func endEvent() {
                for _ in 0..<100 where prompt.undoManager?.groupingLevel != 0 {
                    _ = RunLoop.current.limitDate(forMode: .default)
                }
                XCTAssertEqual(prompt.undoManager?.groupingLevel, 0)
            }
            // Typed as the keyboard types it, in an event of its own.
            prompt.insertText("Typed first", replacementRange: NSRange(location: 0, length: 0))
            endEvent()
            popUp.selectItem(at: 1)
            _ = popUp.sendAction(popUp.action, to: popUp.target)
            endEvent()
            XCTAssertEqual(prompt.string, "Rebase onto main first")
            XCTAssertFalse(FileManager.default.fileExists(atPath: slot("review").path))
            prompt.insertText(", then push", replacementRange: prompt.selectedRange())
            endEvent()
            // The reply is an undo step of its own, between what was typed before it and after it.
            for earlier in ["Rebase onto main first", "Typed first", ""] {
                prompt.undoManager?.undo()
                XCTAssertEqual(prompt.string, earlier)
            }
            prompt.undoManager?.redo()
            prompt.undoManager?.redo()
            XCTAssertEqual(prompt.string, "Rebase onto main first")
            // The first item is no reply, and leaves the prompt as it is.
            popUp.selectItem(at: 0)
            _ = popUp.sendAction(popUp.action, to: popUp.target)
            XCTAssertEqual(textView(alert).string, "Rebase onto main first")
            return .alertFirstButtonReturn
        }]
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(try handed("review")?.prompt, "Rebase onto main first")
        XCTAssertEqual(alerts, [])

        // With no quick reply to offer there is no pop-up.
        QuickReplyConfiguration.save([], to: defaults)
        dialog.append { [unowned self] alert in
            XCTAssertNil(popUp(alert))
            return .alertSecondButtonReturn
        }
        model.sendToSeveralSessionsInteractive()
        XCTAssertEqual(shown, 2)
    }
}
