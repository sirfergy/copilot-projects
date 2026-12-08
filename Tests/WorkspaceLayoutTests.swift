import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
import CopilotProjectsUI
@testable import CopilotProjectsHost

final class WorkspaceLayoutTests: XCTestCase {
    @MainActor
    private final class WorkspaceWindow: NSWindow {
        var responderChanges = 0

        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            let previous = firstResponder
            let accepted = super.makeFirstResponder(responder)
            if accepted && firstResponder !== previous { responderChanges += 1 }
            return accepted
        }
    }

    @MainActor
    private final class Navigation: ObservableObject {
        @Published var showsProjects = true
    }

    private struct Workspace: View {
        let model: AppModel
        let input: WorkspaceInputController
        @ObservedObject var navigation: Navigation

        var body: some View {
            RootView(model: model, input: input, showsProjects: $navigation.showsProjects)
        }
    }

    @MainActor
    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    @MainActor
    private func split(named name: String?, in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView, split.autosaveName == name { return split }
        return view.subviews.lazy.compactMap { self.split(named: name, in: $0) }.first
    }

    @MainActor
    private func projectTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { self.projectTable(in: $0) }.first
    }

    @MainActor
    private func withWorkspace(
        alertPresenter: @escaping (NSAlert) -> NSApplication.ModalResponse = { _ in .alertSecondButtonReturn },
        _ body: @MainActor (AppModel, Navigation, WorkspaceWindow) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = ["SHELL", "COPILOT_PROJECTS_STATE_DIR", "COPILOT_PROJECTS_SOCKET", "COPILOT_PROJECTS_DTACH"]
        let environment = Dictionary(uniqueKeysWithValues: keys.map { ($0, ProcessInfo.processInfo.environment[$0]) })
        let splitKeys = ["projects", "sessions"].map { "NSSplitView Subview Frames copilot-projects.\($0)" }
        let preferences = splitKeys.map { UserDefaults.standard.object(forKey: $0) }
        let activationPolicy = NSApp.activationPolicy()
        defer {
            for (key, value) in environment {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
            for (key, value) in zip(splitKeys, preferences) {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
            NSApp.setActivationPolicy(activationPolicy)
        }
        NSApp.setActivationPolicy(.prohibited)
        for key in splitKeys { UserDefaults.standard.removeObject(forKey: key) }
        setenv("SHELL", "/bin/cat", 1)
        setenv("COPILOT_PROJECTS_STATE_DIR", root.path, 1)
        setenv("COPILOT_PROJECTS_SOCKET", root.appendingPathComponent("control.sock").path, 1)
        unsetenv("COPILOT_PROJECTS_DTACH")
        guard Paths.dtachExecutable == nil else {
            XCTFail("Layout fixtures must not create persistent dtach sessions")
            return
        }
        let session = Session(title: "Layout fixture", cwd: root.path)
        let project = Project(name: "Projects", cwd: root.path, sessions: [session], selectedSessionId: session.id)
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(
            projects: [project, Project(name: "Empty", cwd: root.path)], selectedProjectId: project.id))
        let model = AppModel(
            stateRepository: repository, isAppActive: { true },
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")),
            alertPresenter: alertPresenter)
        defer { model.detachAllClients() }
        _ = try XCTUnwrap(model.controller(for: session.id))
        let navigation = Navigation()
        let window = WorkspaceWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Workspace(
            model: model, input: WorkspaceInputController(model: model), navigation: navigation
        ))
        defer {
            _ = window.makeFirstResponder(nil)
            window.contentView = nil
        }
        try await settle(window)
        try await body(model, navigation, window)
    }

    /// The terminal's width once the column is in the window, or out of it, and that width has come to rest:
    /// a column slides in and out. When that takes too long, the failure says how wide the window was and
    /// is, the terminal's width, and how many displays there are.
    @MainActor
    private func restingWidth(
        of terminal: NSView, in window: NSWindow, column: Bool, line: UInt = #line
    ) async throws -> CGFloat {
        let root = try XCTUnwrap(window.contentView), before = window.frame.width
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        var width = terminal.bounds.width, same = 0
        while same < 3, ContinuousClock.now < deadline {
            try await settle(window)
            let shown = accessibilityTexts(under: root).contains("/ask Are we done?")
            same = shown == column && terminal.bounds.width == width ? same + 1 : 0
            width = terminal.bounds.width
        }
        return try XCTUnwrap(
            same == 3 ? width : nil,
            "the column is \(column ? "not in" : "still in") the window after 15 s: the window was \(before) wide "
                + "and is \(window.frame.width), the terminal \(width), displays: \(NSScreen.screens.count)",
            line: line)
    }

    @MainActor
    @available(*, deprecated, message: "sets an attribute of the app with AppKit's older accessibility calls")
    func testAQuestionToSeveralSessionsShowsItsColumnBesideANarrowerTerminalUntilItIsClosed() async throws {
        try XCTSkipIf(
            NSScreen.screens.isEmpty || CGDisplayIsAsleep(CGMainDisplayID()) != 0,
            "The system brings its column into a window only while a display is awake, and none is.")
        // Checks the fixture's session in the dialog and asks. It has no tracker, so its row has a reason.
        let ask: (NSAlert) -> NSApplication.ModalResponse = { alert in
            let views = alert.accessoryView?.subviews ?? []
            let boxes = views.compactMap { ($0 as? NSScrollView)?.documentView }.flatMap(\.subviews)
            boxes.compactMap { $0 as? NSButton }.first { $0.title == "Layout fixture" }?.state = .on
            views.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first?.string = "Are we done?"
            return .alertFirstButtonReturn
        }
        try await withWorkspace(alertPresenter: ask) { model, _, window in
            let root = try XCTUnwrap(window.contentView)
            let terminal = try XCTUnwrap(model.activeController?.terminalView)
            let restore = assistiveClient()
            defer { restore() }
            XCTAssertNil(accessibilityElement(under: root, labelled: "Close"))

            // Asked in a window too narrow for its panes and the column, the terminal keeps its least width.
            window.setContentSize(NSSize(width: 820, height: 520))
            try await settle(window)
            model.askSeveralSessionsInteractive()
            let small = try await restingWidth(of: terminal, in: window, column: true)
            XCTAssertGreaterThanOrEqual(small, 420)
            var close = try XCTUnwrap(accessibilityElement(under: root, labelled: "Close"))
            _ = close.perform(NSSelectorFromString("accessibilityPerformPress"))

            // The next question shows the column again. In a wide window the terminal is narrower by it.
            window.setContentSize(NSSize(width: 1280, height: 800))
            let wide = try await restingWidth(of: terminal, in: window, column: false)
            model.askSeveralSessionsInteractive()
            let narrow = try await restingWidth(of: terminal, in: window, column: true)
            XCTAssertLessThan(narrow, wide - 250)
            XCTAssertGreaterThanOrEqual(narrow, 420)
            let texts = accessibilityTexts(under: root)
            XCTAssertTrue(texts.contains("Layout fixture — Projects"), "\(texts)")

            // Its Close hides it, and the terminal has its width back, and the keyboard, which was nowhere.
            _ = window.makeFirstResponder(nil)
            close = try XCTUnwrap(accessibilityElement(under: root, labelled: "Close"))
            _ = close.perform(NSSelectorFromString("accessibilityPerformPress"))
            let restored = try await restingWidth(of: terminal, in: window, column: false)
            XCTAssertEqual(restored, wide, accuracy: 1)
            XCTAssertFalse(model.showsSeveralAnswers)
            XCTAssertTrue(window.firstResponder === terminal)
        }
    }

    @MainActor
    func testClosingTheAnswersColumnGivesTheKeyboardToTheSelectedSession() async throws {
        try await withWorkspace { model, _, window in
            let sessionId = try XCTUnwrap(model.globalSelectedSessionId)
            let terminal = try XCTUnwrap(model.activeController?.terminalView)
            let composer = model.sessionPromptComposer(sessionId: sessionId)
            let fullWidth = UserDefaults.standard.object(forKey: TranscriptDrawer.fullWidthTranscriptKey)
            defer { UserDefaults.standard.set(fullWidth, forKey: TranscriptDrawer.fullWidthTranscriptKey) }
            UserDefaults.standard.set(false, forKey: TranscriptDrawer.fullWidthTranscriptKey)
            // A text that can be selected and not typed in, as an answer in the column is.
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
            text.isEditable = false
            try XCTUnwrap(window.contentView).addSubview(text)
            defer { text.removeFromSuperview() }

            // From such a text the keyboard goes to the terminal, also while the session's details are open
            // and have no message field.
            XCTAssertTrue(window.makeFirstResponder(text))
            model.closeSeveralAnswers()
            XCTAssertTrue(window.firstResponder === terminal)
            model.openTranscriptDrawer(sessionId: sessionId)
            try await settle(window)
            XCTAssertTrue(window.makeFirstResponder(text))
            model.closeSeveralAnswers()
            XCTAssertTrue(window.firstResponder === terminal)

            // With a message field in the open details, that field is asked to take it, and the terminal
            // does not.
            var tracker = AgentActivitySnapshot.tracker(processing: false)
            tracker.workflow = RemoteSessionWorkflow(
                observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
                capabilities: [RemoteSessionActionKind.send.rawValue], sendReady: true)
            model.projects[0].sessions[0].agentActivity = tracker
            try await settle(window)
            XCTAssertTrue(window.makeFirstResponder(text))
            model.closeSeveralAnswers()
            XCTAssertTrue(composer.shouldFocusOnAppear)
            XCTAssertFalse(window.firstResponder === terminal)
            XCTAssertFalse(window.firstResponder === text)

            // The terminal keeps a keyboard it has, and so does a text being typed in.
            composer.shouldFocusOnAppear = false
            XCTAssertTrue(window.makeFirstResponder(terminal))
            model.closeSeveralAnswers()
            XCTAssertTrue(window.firstResponder === terminal)
            XCTAssertFalse(composer.shouldFocusOnAppear)
            text.isEditable = true
            XCTAssertTrue(window.makeFirstResponder(text))
            model.closeSeveralAnswers()
            XCTAssertTrue(window.firstResponder === text)
        }
    }

    @MainActor
    func testBothNavigationPanesResizeAndRespectCompactWindow() async throws {
        try await withWorkspace { model, _, window in
            let root = try XCTUnwrap(window.contentView)
            let projects = try XCTUnwrap(split(named: "copilot-projects.projects", in: root))
            let sessions = try XCTUnwrap(split(named: "copilot-projects.sessions", in: root))
            let terminal = try XCTUnwrap(model.activeController?.terminalView)
            let originalProjectsWidth = projects.subviews[0].frame.width
            XCTAssertEqual(originalProjectsWidth, 176, accuracy: 1)
            projects.setPosition(300, ofDividerAt: 0)
            sessions.setPosition(250, ofDividerAt: 0)
            try await settle(window)
            XCTAssertNotEqual(projects.subviews[0].frame.width, originalProjectsWidth)
            XCTAssertEqual(projects.subviews[0].frame.width, 300, accuracy: 1)
            XCTAssertEqual(sessions.subviews[0].frame.width, 250, accuracy: 1)
            XCTAssertGreaterThanOrEqual(terminal.bounds.width, 420)

            projects.setPosition(100, ofDividerAt: 0)
            try await settle(window)
            XCTAssertEqual(projects.subviews[0].frame.width, 176, accuracy: 1)
            projects.setPosition(500, ofDividerAt: 0)
            try await settle(window)
            XCTAssertEqual(projects.subviews[0].frame.width, 360, accuracy: 1)

            window.setContentSize(NSSize(width: 820, height: 520))
            try await settle(window)
            XCTAssertEqual(root.bounds.width, 820, accuracy: 1)
            XCTAssertGreaterThanOrEqual(projects.subviews[0].frame.width, 176)
            XCTAssertGreaterThanOrEqual(sessions.subviews[0].frame.width, 200)
            XCTAssertGreaterThanOrEqual(terminal.bounds.width, 420)
        }
    }

    @MainActor
    func testCollapseRestoresWidthAndPreservesLiveTerminal() async throws {
        try await withWorkspace { model, navigation, window in
            let root = try XCTUnwrap(window.contentView)
            let projects = try XCTUnwrap(split(named: "copilot-projects.projects", in: root))
            let sessions = try XCTUnwrap(split(named: "copilot-projects.sessions", in: root))
            let controller = try XCTUnwrap(model.activeController)
            let terminal = controller.terminalView
            let container = terminal.superview
            let pid = controller.shellPID
            projects.setPosition(260, ofDividerAt: 0)
            sessions.setPosition(250, ofDividerAt: 0)
            try await settle(window)
            let terminalWidth = terminal.bounds.width
            XCTAssertTrue(window.makeFirstResponder(terminal))
            let responderChanges = window.responderChanges

            navigation.showsProjects = false
            try await settle(window)
            XCTAssertTrue(projects.isSubviewCollapsed(projects.subviews[0]))
            XCTAssertGreaterThan(terminal.bounds.width, terminalWidth)
            XCTAssertTrue(window.firstResponder === terminal)
            XCTAssertEqual(window.responderChanges, responderChanges)
            XCTAssertTrue(terminal.superview === container)

            navigation.showsProjects = true
            try await settle(window)
            XCTAssertFalse(projects.isSubviewCollapsed(projects.subviews[0]))
            XCTAssertEqual(projects.subviews[0].frame.width, 260, accuracy: 1)
            XCTAssertEqual(sessions.subviews[0].frame.width, 250, accuracy: 1)
            XCTAssertTrue(model.activeController?.terminalView === terminal)
            XCTAssertTrue(terminal.superview === container)
            XCTAssertEqual(model.activeController?.shellPID, pid)
            XCTAssertTrue(window.firstResponder === terminal)
            XCTAssertEqual(window.responderChanges, responderChanges)

            navigation.showsProjects = false
            try await settle(window)
            window.setContentSize(NSSize(width: 820, height: 520))
            try await settle(window)
            navigation.showsProjects = true
            try await settle(window)
            XCTAssertEqual(root.bounds.width, 820, accuracy: 1)
            XCTAssertGreaterThanOrEqual(terminal.bounds.width, 420)
            XCTAssertGreaterThanOrEqual(projects.subviews[0].frame.width, 176)
            XCTAssertTrue(terminal.superview === container)
            XCTAssertEqual(model.activeController?.shellPID, pid)
        }
    }

    @MainActor
    func testReopeningRestoresWidthsButNotCollapsedVisibility() async throws {
        try await withWorkspace { model, navigation, window in
            let projects = try XCTUnwrap(split(
                named: "copilot-projects.projects", in: try XCTUnwrap(window.contentView)))
            let sessions = try XCTUnwrap(split(
                named: "copilot-projects.sessions", in: try XCTUnwrap(window.contentView)))
            projects.setPosition(270, ofDividerAt: 0)
            sessions.setPosition(250, ofDividerAt: 0)
            try await settle(window)
            // On Dec 1 CI read 260 below where 270 was set; a failure now says what the set and the rehost left.
            @MainActor func widths(_ split: NSSplitView) -> String {
                let saved = UserDefaults.standard.stringArray(forKey: "NSSplitView Subview Frames copilot-projects.projects")
                return "frame \(split.subviews[0].frame), saved \(saved?.first ?? "nothing")"
            }
            let afterSet = widths(projects)

            for closedWhileHidden in [false, true] {
                navigation.showsProjects = !closedWhileHidden
                try await settle(window)
                XCTAssertNotNil(UserDefaults.standard.object(
                    forKey: "NSSplitView Subview Frames copilot-projects.projects"))
                window.contentView = nil
                navigation.showsProjects = true
                window.contentView = NSHostingView(rootView: Workspace(
                    model: model, input: WorkspaceInputController(model: model), navigation: navigation
                ))
                try await settle(window)
                let restoredProjects = try XCTUnwrap(split(
                    named: "copilot-projects.projects", in: try XCTUnwrap(window.contentView)))
                let restoredSessions = try XCTUnwrap(split(
                    named: "copilot-projects.sessions", in: try XCTUnwrap(window.contentView)))
                XCTAssertFalse(restoredProjects.isSubviewCollapsed(restoredProjects.subviews[0]))
                XCTAssertEqual(restoredProjects.subviews[0].frame.width, 270, accuracy: 1,
                               "Closed while hidden: \(closedWhileHidden). After the set: \(afterSet). "
                                   + "After the rehost: \(widths(restoredProjects))")
                XCTAssertEqual(restoredSessions.subviews[0].frame.width, 250, accuracy: 1,
                               "Closed while hidden: \(closedWhileHidden)")
            }

            navigation.showsProjects = false
            try await settle(window)
            window.contentView = nil
            window.contentView = NSHostingView(rootView: Workspace(
                model: model, input: WorkspaceInputController(model: model), navigation: navigation
            ))
            try await settle(window)
            let hiddenProjects = try XCTUnwrap(split(
                named: nil, in: try XCTUnwrap(window.contentView)))
            let splitController = try XCTUnwrap(hiddenProjects.delegate as? NSSplitViewController)
            XCTAssertTrue(splitController.splitViewItems[0].isCollapsed)
            navigation.showsProjects = true
            try await settle(window)
            XCTAssertFalse(splitController.splitViewItems[0].isCollapsed)
            XCTAssertEqual(hiddenProjects.subviews[0].frame.width, 270, accuracy: 1,
                           "After the set: \(afterSet). Now: \(widths(hiddenProjects))")
            let restoredSessions = try XCTUnwrap(split(
                named: "copilot-projects.sessions", in: try XCTUnwrap(window.contentView)))
            XCTAssertEqual(restoredSessions.subviews[0].frame.width, 250, accuracy: 1)
        }
    }

    @MainActor
    func testHidingFocusedProjectsMovesFocusOutOfTheHiddenTable() async throws {
        try await withWorkspace { model, navigation, window in
            for emptyProject in [false, true] {
                if emptyProject {
                    model.selectProject(try XCTUnwrap(model.projects.first { $0.sessions.isEmpty }).id)
                }
                navigation.showsProjects = true
                try await settle(window)
                let table = try XCTUnwrap(projectTable(in: try XCTUnwrap(window.contentView)))
                XCTAssertTrue(window.makeFirstResponder(table))
                navigation.showsProjects = false
                try await settle(window)
                XCTAssertFalse((window.firstResponder as? NSView)?.isDescendant(of: table) ?? false)
                if !emptyProject {
                    XCTAssertTrue(window.firstResponder === model.activeController?.terminalView)
                }
            }

            // In full-width transcript mode, hiding Projects clears focus from the Projects table
            // without focusing the hidden terminal, while preserving an active drawer editor.
            let previousFullWidth = UserDefaults.standard.object(forKey: TranscriptDrawer.fullWidthTranscriptKey)
            defer {
                if let previousFullWidth {
                    UserDefaults.standard.set(previousFullWidth, forKey: TranscriptDrawer.fullWidthTranscriptKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: TranscriptDrawer.fullWidthTranscriptKey)
                }
            }
            UserDefaults.standard.set(true, forKey: TranscriptDrawer.fullWidthTranscriptKey)
            let populatedProject = try XCTUnwrap(model.projects.first { !$0.sessions.isEmpty })
            model.selectProject(populatedProject.id)
            let sid = try XCTUnwrap(model.globalSelectedSessionId)
            let now = Date()
            model.projects[0].sessions[0].agentActivity = AgentActivitySnapshot(
                schemaVersion: 1,
                updatedAt: ISO8601DateFormatter().string(from: now),
                foregroundTurnActive: false,
                scheduledTurnActive: false,
                activeSubagents: [],
                schedules: [],
                idleGeneration: 1,
                lastIdleAborted: false,
                lastIdleTurnKind: "user",
                error: nil,
                conversationEpoch: "epoch-1",
                workflow: RemoteSessionWorkflow(
                    observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1000),
                    capabilities: ["session-send"],
                    sendReady: true
                )
            )
            model.openTranscriptDrawer(sessionId: sid)
            navigation.showsProjects = true
            try await settle(window)
            let terminal = try XCTUnwrap(model.activeController?.terminalView)
            XCTAssertTrue(terminal.isHidden)
            let table = try XCTUnwrap(projectTable(in: try XCTUnwrap(window.contentView)))
            XCTAssertTrue(window.makeFirstResponder(table))
            navigation.showsProjects = false
            try await settle(window)
            XCTAssertFalse((window.firstResponder as? NSView)?.isDescendant(of: table) ?? false)
            XCTAssertFalse(window.firstResponder === terminal)

            navigation.showsProjects = true
            try await settle(window)
            @MainActor func findTextFields(in view: NSView) -> [NSTextField] {
                ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(findTextFields(in:))
            }
            let promptField = try XCTUnwrap(findTextFields(in: try XCTUnwrap(window.contentView)).first { $0.isEditable })
            XCTAssertTrue(window.makeFirstResponder(promptField))
            XCTAssertNotNil(promptField.currentEditor())
            navigation.showsProjects = false
            try await settle(window)
            XCTAssertNotNil(promptField.currentEditor())
            XCTAssertFalse(window.firstResponder === terminal)
        }
    }

    @MainActor
    func testCursorResetsOverControls() async throws {
        try await withWorkspace { model, _, window in
            let sid = try XCTUnwrap(model.globalSelectedSessionId)
            let controller = try XCTUnwrap(model.activeController)
            let terminalView = controller.terminalView
            let previousFullWidth = UserDefaults.standard.object(forKey: TranscriptDrawer.fullWidthTranscriptKey)
            defer {
                if let previousFullWidth {
                    UserDefaults.standard.set(previousFullWidth, forKey: TranscriptDrawer.fullWidthTranscriptKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: TranscriptDrawer.fullWidthTranscriptKey)
                }
                NSCursor.arrow.set()
            }
            UserDefaults.standard.set(false, forKey: TranscriptDrawer.fullWidthTranscriptKey)

            let now = Date()
            Paths.ensureStateDir()
            let snap = TranscriptSnapshot(
                schemaVersion: 3,
                updatedAt: now,
                copilotSessionId: "cid-1",
                turns: [
                    TranscriptTurn(
                        id: "t1",
                        startedAt: now.addingTimeInterval(-10),
                        endedAt: now.addingTimeInterval(-5),
                        kind: "user",
                        userContent: "Hello world user text",
                        assistantMessages: [
                            TranscriptAssistantMessage(
                                id: "m1",
                                timestamp: now,
                                content: "Assistant markdown reply [link](https://example.com)"
                            )
                        ],
                        tools: [TranscriptTool(id: "tool1", name: "bash", title: "ls -la", success: true)],
                        isAborted: false,
                        error: TranscriptTurnError(message: "Error text", timestamp: now),
                        reasoningSteps: ["Step 1 thinking"]
                    )
                ]
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(snap).write(to: URL(fileURLWithPath: Paths.transcriptSnapshotPath(sessionId: sid)))

            model.refreshSelectedTranscriptController()
            let tc = try XCTUnwrap(model.activeTranscriptController)
            tc.reload()
            model.projects[0].sessions[0].agentActivity = AgentActivitySnapshot(
                schemaVersion: 1,
                updatedAt: ISO8601DateFormatter().string(from: now),
                foregroundTurnActive: false,
                scheduledTurnActive: false,
                activeSubagents: [],
                schedules: [],
                idleGeneration: 1,
                lastIdleAborted: false,
                lastIdleTurnKind: "user",
                error: nil,
                conversationEpoch: "epoch-1",
                workflow: RemoteSessionWorkflow(
                    observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1000),
                    capabilities: ["session-send"],
                    sendReady: true
                )
            )
            model.openTranscriptDrawer(sessionId: sid)
            try await settle(window)

            let root = try XCTUnwrap(window.contentView)
            window.displayIfNeeded()
            window.resetCursorRects()
            try await settle(window)
            window.displayIfNeeded()

            @MainActor func findViews<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
                ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { findViews(type, in: $0) }
            }
            let textFields = findViews(NSTextField.self, in: root)
            let mdViews = findViews(MarkdownSelectableTextView.self, in: root)
            XCTAssertFalse(mdViews.isEmpty)
            for md in mdViews {
                XCTAssertTrue(md.clipsToBounds)
                XCTAssertEqual(md.visibleRect, md.bounds)
            }

            @MainActor @discardableResult
            func movePointer(to point: NSPoint, in targetWindow: NSWindow = window) -> NSEvent? {
                guard let event = NSEvent.mouseEvent(
                    with: .mouseMoved,
                    location: point,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: targetWindow.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 0,
                    pressure: 0
                ) else {
                    XCTFail("Could not construct mouseMoved event")
                    return nil
                }
                NSApp.sendEvent(event)
                return event
            }

            let promptPoint = try XCTUnwrap(textFields.first(where: { $0.isEditable })).convert(NSPoint(x: 20, y: 10), to: nil)
            let assistantMarkdown = mdViews[1]
            let assistantMarkdownRect = assistantMarkdown.convert(assistantMarkdown.bounds, to: nil)
            let markdownPoint = NSPoint(x: assistantMarkdownRect.minX + 10, y: assistantMarkdownRect.midY)
            let markdownLinkLocal = try XCTUnwrap(
                stride(from: CGFloat(4), to: assistantMarkdown.bounds.width, by: 4)
                    .map { NSPoint(x: $0, y: assistantMarkdown.bounds.midY) }
                    .first { assistantMarkdown.hasLink(at: $0) }
            )
            let markdownLinkPoint = assistantMarkdown.convert(markdownLinkLocal, to: nil)
            let projectsSplit = try XCTUnwrap(split(named: "copilot-projects.projects", in: root))
            let dividerX = projectsSplit.subviews[0].frame.maxX + (projectsSplit.dividerThickness / 2)
            let splitDividerPoint = projectsSplit.convert(NSPoint(x: dividerX, y: 300), to: nil)
            // On Dec 1 CI found the arrow at x 420 and nothing recorded which pane lay there.
            let terminalX = terminalView.convert(terminalView.bounds, to: nil).minX
            let panes = "Projects \(projectsSplit.subviews[0].frame.width) wide, terminal from x \(terminalX)"

            // The terminal shows an OSC 8 link, a bare URL, an OSC 8 link to a file that does not
            // exist (a link that SwiftTerm's policy blocks) and a path that exists (a link without
            // a scheme) on its top row, and a link over its bottom quarter, where the drawer's
            // controls cover it.
            let grid = terminalView.terminalDimensions
            let gridSize = terminalView.getOptimalFrameSize().size
            let coveredRows = grid.rows / 4
            terminalView.feed(text: "\u{1b}[H\u{1b}]8;;https://example.com/\u{07}Link\u{1b}]8;;\u{07}"
                + " https://example.org/x \u{1b}]8;;file:///no-such-directory/file.txt\u{07}"
                + "gone\u{1b}]8;;\u{07} /etc/hosts"
                + "\u{1b}[\(grid.rows - coveredRows + 1);1H\u{1b}]8;;https://example.net/\u{07}"
                + String(repeating: "x", count: grid.cols * coveredRows - 1) + "\u{1b}]8;;\u{07}")
            @MainActor func topRowPoint(column: CGFloat) -> NSPoint {
                terminalView.convert(NSPoint(
                    x: (column + 0.5) * gridSize.width / CGFloat(grid.cols),
                    y: terminalView.bounds.maxY - gridSize.height / CGFloat(grid.rows) / 2), to: nil)
            }
            // Asked without regard to what covers it, the terminal finds the link under the chip.
            let overChip = try XCTUnwrap(movePointer(to: NSPoint(x: 900, y: 102)))
            XCTAssertTrue(terminalView.wantsPointingHand(at: overChip), panes)

            let points: [(String, NSPoint, NSCursor)] = [
                ("terminal-uncovered", NSPoint(x: 420, y: 300), .iBeam),
                ("terminal-explicit-link", topRowPoint(column: 1), .pointingHand),
                ("terminal-bare-url", topRowPoint(column: 8), .pointingHand),
                ("terminal-blocked-link", topRowPoint(column: 28), .iBeam),
                ("terminal-existing-path", topRowPoint(column: 35), .iBeam),
                ("markdown-text", markdownPoint, .iBeam),
                ("markdown-link", markdownLinkPoint, .pointingHand),
                ("prompt-textfield", promptPoint, .iBeam),
                ("quick-reply-chip-1", NSPoint(x: 900, y: 102), .arrow),
                ("quick-reply-chip-2", NSPoint(x: 960, y: 102), .arrow),
                ("paperclip-button", NSPoint(x: 1190, y: 102), .arrow),
                ("paste-button", NSPoint(x: 1240, y: 102), .arrow),
                ("send-button", NSPoint(x: 1210, y: 24), .arrow),
                ("mode-menu-button", NSPoint(x: 1255, y: 24), .arrow),
                ("titlebar-back", NSPoint(x: 90, y: 780), .arrow),
            ]

            for (focusLabel, responder) in [
                ("unfocused", nil as NSResponder?),
                ("promptTF", textFields.first(where: { $0.isEditable })),
                ("markdown", mdViews.first),
                ("terminal", terminalView),
            ] {
                _ = window.makeFirstResponder(responder)
                try await settle(window)
                window.displayIfNeeded()
                for (name, pt, expected) in points {
                    NSCursor.arrow.set()
                    movePointer(to: pt)
                    XCTAssertEqual(NSCursor.current, expected, "[\(focusLabel)] \(name) from arrow; \(panes)")
                    NSCursor.iBeam.set()
                    movePointer(to: pt)
                    XCTAssertEqual(NSCursor.current, expected, "[\(focusLabel)] \(name) from iBeam; \(panes)")
                }
            }

            // Leaving a Markdown link onto a quick-reply chip resets the pointing hand to arrow,
            // while native split-view resize cursors are preserved.
            movePointer(to: markdownLinkPoint)
            XCTAssertEqual(NSCursor.current, .pointingHand)
            movePointer(to: NSPoint(x: 900, y: 102))
            XCTAssertEqual(NSCursor.current, .arrow)
            NSCursor.resizeLeftRight.set()
            movePointer(to: splitDividerPoint)
            XCTAssertEqual(NSCursor.current, .resizeLeftRight)

            // In full-width transcript mode, the covered terminal area uses the arrow cursor. The
            // point is over the terminal and above the transcript's text, where nothing is selectable.
            UserDefaults.standard.set(true, forKey: TranscriptDrawer.fullWidthTranscriptKey)
            try await settle(window)
            window.displayIfNeeded()
            let topOfText = try XCTUnwrap(
                findViews(MarkdownSelectableTextView.self, in: root).map { $0.convert($0.bounds, to: nil).maxY }.max()
            )
            let coveredPoint = NSPoint(x: 420, y: topOfText + 40)
            XCTAssertTrue(terminalView.convert(terminalView.bounds, to: nil).contains(coveredPoint), panes)
            NSCursor.iBeam.set()
            movePointer(to: coveredPoint)
            XCTAssertEqual(NSCursor.current, .arrow)
        }
    }

    /// A right click on a link made the clicked message taller than its place in the full-width
    /// transcript, so it lay over the turns above it until the transcript was shown again. AppKit lays
    /// the text out itself to build the menu, from an intrinsic size that was for the transcript's
    /// minimum width. That size follows the text to another width too: in the side drawer nothing
    /// else tells AppKit that it changed.
    @MainActor
    func testRightClickingALinkLeavesATranscriptMessageInItsFrame() async throws {
        try await withWorkspace { model, _, window in
            let sid = try XCTUnwrap(model.globalSelectedSessionId)
            let previousFullWidth = UserDefaults.standard.object(forKey: TranscriptDrawer.fullWidthTranscriptKey)
            defer {
                if let previousFullWidth {
                    UserDefaults.standard.set(previousFullWidth, forKey: TranscriptDrawer.fullWidthTranscriptKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: TranscriptDrawer.fullWidthTranscriptKey)
                }
            }
            UserDefaults.standard.set(true, forKey: TranscriptDrawer.fullWidthTranscriptKey)

            let now = Date()
            Paths.ensureStateDir()
            let snapshot = TranscriptSnapshot(
                schemaVersion: 3,
                updatedAt: now,
                copilotSessionId: "cid-1",
                // Enough turns to scroll at both widths: the side drawer's width is then the last
                // width the text was measured at, so only its placement says its size changed.
                turns: (0..<6).map { (index: Int) -> TranscriptTurn in
                    TranscriptTurn(
                        id: "t\(index)",
                        startedAt: now.addingTimeInterval(Double(index * 60 - 600)),
                        endedAt: now.addingTimeInterval(Double(index * 60 - 595)),
                        kind: "user",
                        userContent: "What changed?",
                        assistantMessages: [
                            TranscriptAssistantMessage(
                                id: "m\(index)",
                                timestamp: now.addingTimeInterval(Double(index * 60 - 599)),
                                content: "See [change \(index)](https://example.com/change/\(index)) for the details. "
                                    + String(repeating: "It wraps over a few lines in the transcript. ", count: 14)
                            )
                        ],
                        tools: [],
                        isAborted: false
                    )
                }
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(snapshot).write(to: URL(fileURLWithPath: Paths.transcriptSnapshotPath(sessionId: sid)))
            model.refreshSelectedTranscriptController()
            try XCTUnwrap(model.activeTranscriptController).reload()
            model.openTranscriptDrawer(sessionId: sid)
            try await settle(window)

            @MainActor func markdownText(in view: NSView) -> [MarkdownSelectableTextView] {
                (view as? MarkdownSelectableTextView).map { [$0] } ?? view.subviews.flatMap(markdownText)
            }
            let texts = markdownText(in: try XCTUnwrap(window.contentView))
            let message = try XCTUnwrap(texts.first { $0.string.contains("change 5") })
            let earlier = try XCTUnwrap(texts.first { $0.string.contains("change 4") })
            XCTAssertTrue(texts.contains { $0.string == "What changed?" })
            @MainActor func frames() -> [NSRect] { texts.map { $0.convert($0.bounds, to: nil) } }
            @MainActor func rightClickTheLink(in text: MarkdownSelectableTextView) throws -> NSMenu? {
                let layoutManager = try XCTUnwrap(text.layoutManager)
                let link = layoutManager.boundingRect(
                    forGlyphRange: layoutManager.glyphRange(
                        forCharacterRange: (text.string as NSString).range(of: "change"),
                        actualCharacterRange: nil
                    ),
                    in: try XCTUnwrap(text.textContainer)
                )
                return text.menu(
                    for: try XCTUnwrap(
                        NSEvent.mouseEvent(
                            with: .rightMouseDown,
                            location: text.convert(NSPoint(x: link.midX, y: link.midY), to: nil),
                            modifierFlags: [],
                            timestamp: 0,
                            windowNumber: window.windowNumber,
                            context: nil,
                            eventNumber: 1,
                            clickCount: 1,
                            pressure: 1
                        )
                    )
                )
            }

            let placed = frames()
            XCTAssertGreaterThan(message.bounds.width, 420, "The message should span the transcript")
            let menu = try XCTUnwrap(try rightClickTheLink(in: message))
            XCTAssertTrue(menu.items.contains { $0.title == "Copy Link" })
            XCTAssertEqual(frames(), placed, "The message should keep its place in the full-width transcript")

            UserDefaults.standard.set(false, forKey: TranscriptDrawer.fullWidthTranscriptKey)
            try await settle(window)
            let narrowed = frames()
            XCTAssertNotNil(earlier.window)
            XCTAssertLessThan(earlier.bounds.width, 420, "The messages should be in the side drawer")
            // Another message: AppKit did not lay the first one out again while its link was selected.
            _ = try rightClickTheLink(in: earlier)
            XCTAssertEqual(frames(), narrowed, "A message should keep its place in the side drawer")
            earlier.setSelectedRange(NSRange(location: 0, length: 0))
            _ = try rightClickTheLink(in: earlier)
            XCTAssertEqual(frames(), narrowed, "A second layout should change nothing")
        }
    }
}
