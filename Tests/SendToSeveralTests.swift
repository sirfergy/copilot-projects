import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// Session > Send to Several Sessions… and Ask Several Sessions…, driven through the model's alert
/// presenter. A session's tracker is a file in a temporary folder, so a send hands its prompt to a file
/// there and to no terminal, and a question is answered by the test.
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

    private static let sideQuestion = CLISDKOperationKind.sessionSideQuestion.rawValue

    /// What a session's tracker publishes: it takes a prompt now, and with `answering` a side question.
    private func tracker(answering: Bool) -> AgentActivitySnapshot {
        var snapshot = AgentActivitySnapshot.tracker(processing: false)
        snapshot.operationReceiptVersion = 1
        snapshot.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
            capabilities: [RemoteSessionActionKind.send.rawValue] + (answering ? [Self.sideQuestion] : []),
            sendReady: true
        )
        return snapshot
    }

    /// Starts the model over `projects`. Each session in `ready` has a tracker that takes a prompt now,
    /// and each in `answering` one that also takes a side question.
    private func start(_ projects: [Project], ready: [String], answering: [String] = []) throws {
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
        for sessionId in ready { try model.publishTracker(tracker(answering: false), sessionId: sessionId) }
        for sessionId in answering { try model.publishTracker(tracker(answering: true), sessionId: sessionId) }
    }

    /// Where a question hands the session's tracker its request.
    private func questionSlot(_ sessionId: String) -> URL {
        root.appendingPathComponent("\(sessionId).\(Self.sideQuestion).json")
    }

    /// The question handed to the session's tracker, or nil when it was handed none.
    private func asked(_ sessionId: String) throws -> String? {
        guard let data = try? Data(contentsOf: questionSlot(sessionId)) else { return nil }
        let handed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (handed["action"] as? [String: String])?["prompt"]
    }

    /// Plays the session's tracker: takes the question handed to it, files `answer` and says it is done.
    private func answer(_ sessionId: String, _ answer: String) throws {
        let handed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: questionSlot(sessionId))) as? [String: Any])
        let operationId = try XCTUnwrap(handed["operationId"] as? String)
        try JSONSerialization.data(withJSONObject: ["operationId": operationId, "answer": answer])
            .write(to: root.appendingPathComponent("\(sessionId).side-answer.json"))
        try FileManager.default.removeItem(at: questionSlot(sessionId))
        var snapshot = tracker(answering: true)
        snapshot.operationReceipts = [TrackedOperationReceipt(
            operationId: operationId, conversationEpoch: snapshot.conversationEpoch, kind: Self.sideQuestion,
            state: .applied, updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
            errorCode: nil, payloadFingerprint: handed["payloadFingerprint"] as? String
        )]
        try model.publishTracker(snapshot, sessionId: sessionId)
    }

    /// The list of answers as it stands: each row's title, then its answer, its reason, or that it is asked.
    private var list: [String] {
        model.severalAnswers.rows.map { row in
            switch row.panel {
            case .answered(_, let answer): "\(row.title): \(answer)"
            case .failed(_, let reason): "\(row.title): no answer: \(reason)"
            default: "\(row.title): \(row.panel.title) is asked"
            }
        }
    }

    /// Waits, for a limited time, until the list is `expected`.
    private func waitForList(_ expected: [String], file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while list != expected, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(list, expected, file: file, line: line)
    }

    /// Waits, for a limited time, until each of `sessions` has been handed a question.
    private func waitUntilAsked(
        _ sessions: String..., file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while try sessions.contains(where: { try asked($0) == nil }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        for session in sessions {
            XCTAssertNotNil(try asked(session), "\(session) was handed no question", file: file, line: line)
        }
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

    func testEachCheckedSessionIsAskedOnceBesideItsConversationAndItsRowFillsWhenItsAnswerComes() async throws {
        try start(twoProjects, ready: ["review"], answering: ["ship", "fix", "docs"])
        var said: [String] = []
        model.severalAnswers.announce = { said.append($0) }
        dialog = [{ [unowned self] alert in
            XCTAssertEqual(alert.messageText, "Ask Several Sessions")
            XCTAssertEqual(alert.informativeText, "Each session you check answers the question from its "
                + "conversation, which it reads again and leaves as it was: no turn runs. Return adds a line; "
                + "Command-Return asks.")
            XCTAssertEqual(alert.buttons.map(\.title), ["Ask", "Cancel"])
            XCTAssertEqual(textView(alert).accessibilityLabel(), "Question")
            tick("Docs", "Ship it", in: alert)
            textView(alert).string = "Are we done?"
            return .alertFirstButtonReturn
        }]
        XCTAssertFalse(model.showsSeveralAnswers)
        model.askSeveralSessionsInteractive(pollInterval: .milliseconds(5))
        // The main window shows the column, with a row for each checked session at once, in the dialog's
        // order and named with its project, each counting.
        XCTAssertTrue(model.showsSeveralAnswers)
        let asking = "/ask Are we done? is asked"
        XCTAssertEqual(list, ["Ship it — Features: \(asking)", "Docs — Website: \(asking)"])
        try await waitUntilAsked("ship", "docs")
        // Each was handed the question as `ask-session` hands it, and no prompt; the others nothing.
        XCTAssertEqual([try asked("ship"), try asked("docs")], ["Are we done?", "Are we done?"])
        XCTAssertEqual([try asked("fix"), try asked("review")], [nil, nil])
        for sessionId in ["ship", "review", "fix", "docs"] { XCTAssertNil(try handed(sessionId), sessionId) }
        // One answers while the other is still asked, and VoiceOver is told which.
        try answer("docs", "Yes.")
        await waitForList(["Ship it — Features: \(asking)", "Docs — Website: Yes."])
        XCTAssertTrue(model.severalAnswers.isAsking)
        XCTAssertEqual(said, ["Docs — Website: Copilot answered the side question"])
        try answer("ship", "Not yet: two tests fail.")
        await waitForList(["Ship it — Features: Not yet: two tests fail.", "Docs — Website: Yes."])
        XCTAssertFalse(model.severalAnswers.isAsking)
        XCTAssertEqual(said.last, "Ship it — Features: Copilot answered the side question")
        // Asked once each: nothing is handed over again, and nothing was shown but the dialog.
        XCTAssertEqual([try asked("ship"), try asked("docs")], [nil, nil])
        XCTAssertEqual([shown, alerts.count], [1, 0])
    }

    func testASessionThatCannotBeAskedHasTheCommandsReasonInItsRowAndTheOthersAreStillAsked() async throws {
        // Docs has no tracker at all.
        try start(twoProjects, ready: [], answering: ["ship", "review"])
        var said: [String] = []
        model.severalAnswers.announce = { said.append($0) }
        dialog = [{ [unowned self] alert in
            tick("Ship it", "Review", "Docs", in: alert)
            textView(alert).string = "Are we done?"
            // Parked while the dialog is open, after it was checked.
            park("review", .parked)
            return .alertFirstButtonReturn
        }]
        model.askSeveralSessionsInteractive(pollInterval: .milliseconds(5))
        let parked = "The session is parked, so its Copilot cannot be asked. Run copilot-projects "
            + "unpark-session --session review, then ask again."
        let noTracker = "the session's tracker is not ready; try again"
        let refused = ["Review — Features: no answer: \(parked)", "Docs — Website: no answer: \(noTracker)"]
        await waitForList(["Ship it — Features: /ask Are we done? is asked"] + refused)
        XCTAssertEqual([try asked("review"), try asked("docs")], [nil, nil])
        // VoiceOver is told why each has no answer.
        XCTAssertEqual(said, ["Review — Features: \(parked)", "Docs — Website: \(noTracker)"])
        try await waitUntilAsked("ship")
        try answer("ship", "Done.")
        await waitForList(["Ship it — Features: Done."] + refused)
        XCTAssertEqual(started, [])
    }

    func testCancelAsksNothingAndASecondQuestionWaitsUntilEveryRowOfTheFirstIsDone() async throws {
        try start(twoProjects, ready: [], answering: ["ship", "docs"])
        dialog = [
            { [unowned self] alert in
                textView(alert).string = "Are we done?"
                return .alertFirstButtonReturn
            },
            { [unowned self] alert in
                XCTAssertEqual(alert.informativeText, "Check at least one session. Command-Return asks.")
                tick("Ship it", in: alert)
                textView(alert).string = ""
                return .alertFirstButtonReturn
            },
            { alert in
                XCTAssertEqual(alert.informativeText, "Enter a question of at most 8,192 UTF-8 bytes, without "
                    + "terminal control characters. Command-Return asks.")
                return .alertSecondButtonReturn
            },
            { [unowned self] alert in
                tick("Ship it", in: alert)
                textView(alert).string = "Are we done?"
                return .alertFirstButtonReturn
            },
            { [unowned self] alert in
                tick("Docs", in: alert)
                // Pasted with a CR LF line end: one byte over the limit as it is, and at it once that is plain.
                textView(alert).string = String(repeating: "a", count: 8_190) + "\r\n?"
                return .alertFirstButtonReturn
            },
        ]
        var windows = 0
        model.requestMainWindow = { windows += 1 }
        // Asked with nothing checked, or with no question, the dialog stays; cancelled, nothing is asked,
        // no column is shown and the main window is not asked for.
        model.askSeveralSessionsInteractive(pollInterval: .milliseconds(5))
        XCTAssertEqual([shown, list.count, windows], [3, 0, 0])
        XCTAssertFalse(model.showsSeveralAnswers)
        XCTAssertNil(try asked("ship"))

        // Asked, the column is shown in the main window, which is opened if it was closed.
        model.askSeveralSessionsInteractive(pollInterval: .milliseconds(5))
        XCTAssertEqual(windows, 1)
        XCTAssertEqual(list, ["Ship it — Features: /ask Are we done? is asked"])
        // While that one is being answered the command asks nothing: it says so without the dialog, and
        // shows the column again, in the main window, when either had been closed.
        model.showsSeveralAnswers = false
        model.askSeveralSessionsInteractive(pollInterval: .milliseconds(5))
        XCTAssertEqual(shown, 4)
        XCTAssertEqual(alerts, [[
            "The last question is still being answered",
            "Ask the next when every session in the list has its answer, or the reason it has none.",
        ]])
        XCTAssertTrue(model.showsSeveralAnswers)
        XCTAssertEqual(windows, 2)
        XCTAssertEqual(list, ["Ship it — Features: /ask Are we done? is asked"])
        try await waitUntilAsked("ship")
        try answer("ship", "Yes.")
        await waitForList(["Ship it — Features: Yes."])

        // Every row is done, so the next question is asked: its list replaces the first, and the column
        // that was closed is shown again. It is asked with its line end plain, as the dialog measured it.
        let plain = String(repeating: "a", count: 8_190) + "\n?"
        model.showsSeveralAnswers = false
        model.askSeveralSessionsInteractive(pollInterval: .milliseconds(5))
        XCTAssertTrue(model.showsSeveralAnswers)
        XCTAssertEqual(list, ["Docs — Website: /ask \(plain) is asked"])
        try await waitUntilAsked("docs")
        XCTAssertEqual(try asked("docs"), plain)
        try answer("docs", "Still yes.")
        await waitForList(["Docs — Website: Still yes."])
        XCTAssertEqual([shown, alerts.count], [5, 1])
    }

    @available(*, deprecated, message: "sets an attribute of the app with AppKit's older accessibility calls")
    func testTheColumnShowsTheQuestionOnceWithCloseAndEachSessionWithItsAnswerOrWhyItHasNone() async throws {
        // Docs has no tracker at all.
        try start(twoProjects, ready: [], answering: ["ship", "review"])
        dialog = [{ [unowned self] alert in
            tick("Ship it", "Review", "Docs", in: alert)
            textView(alert).string = "Are we done?"
            return .alertFirstButtonReturn
        }]
        model.askSeveralSessionsInteractive(pollInterval: .milliseconds(5))
        try await waitUntilAsked("ship", "review")
        try answer("ship", "**Not yet.** Two tests fail.")
        let noTracker = "the session's tracker is not ready; try again"
        await waitForList([
            "Ship it — Features: **Not yet.** Two tests fail.", "Review — Features: /ask Are we done? is asked",
            "Docs — Website: no answer: \(noTracker)",
        ])

        let window = NSWindow(
            contentRect: NSRect(x: -16_000, y: -16_000, width: 480, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        var closed = 0
        let host = NSHostingView(rootView: SeveralAnswersView(answers: model.severalAnswers) { closed += 1 })
        window.contentView = host
        window.orderBack(nil)
        let restore = assistiveClient()
        defer { restore() }
        /// What the column gives an assistive client, top to bottom, without the seconds a row counts.
        func drawn() async -> [String] {
            for _ in 0..<8 {
                CFRunLoopRunInMode(.defaultMode, 0, false)
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
            return accessibilityTexts(under: host).map {
                $0.hasPrefix("Copilot is answering...") ? "Copilot is answering..." : $0
            }
        }
        // The question once with the column's Close, then each session's title over its answer, drawn as
        // Copilot's replies are, over the seconds it has been asked for, or over the command's reason. Copy
        // where there is something to take, and no Close in a row.
        var texts = await drawn()
        XCTAssertEqual(texts, [
            "/ask Are we done?", "Close", "Ship it — Features", "Copy", "Not yet. Two tests fail.",
            "Review — Features", "Copilot is answering...", "Docs — Website", "Copy", noTracker,
        ])
        // A row answered while the column is shown changes in it.
        try answer("review", "Yes.")
        await waitForList([
            "Ship it — Features: **Not yet.** Two tests fail.", "Review — Features: Yes.",
            "Docs — Website: no answer: \(noTracker)",
        ])
        texts = await drawn()
        XCTAssertEqual(texts, [
            "/ask Are we done?", "Close", "Ship it — Features", "Copy", "Not yet. Two tests fail.",
            "Review — Features", "Copy", "Yes.", "Docs — Website", "Copy", noTracker,
        ])
        let close = try XCTUnwrap(accessibilityElement(under: host, labelled: "Close"))
        _ = close.perform(NSSelectorFromString("accessibilityPerformPress"))
        XCTAssertEqual(closed, 1)
    }
}
