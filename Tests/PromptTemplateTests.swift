import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

@MainActor
final class PromptTemplateTests: XCTestCase {
    private let orchestrator = PromptTemplate(name: "Orchestrator", text: "Plan first.")

    private var suites: [String] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
        super.tearDown()
    }

    func testStoreKeepsOrderAndReadsAnUnreadableValueAsNoTemplates() throws {
        let defaults = try makeDefaults()
        XCTAssertEqual(PromptTemplates.load(from: defaults), [])

        let saved = [orchestrator, PromptTemplate(name: "Review", text: "Read only.\nReport here.")]
        PromptTemplates.save(saved, to: defaults)
        XCTAssertEqual(PromptTemplates.load(from: defaults), saved)

        defaults.set("not a list", forKey: PromptTemplates.defaultsKey)
        XCTAssertEqual(PromptTemplates.load(from: defaults), [])

        PromptTemplates.save([], to: defaults)
        XCTAssertNil(defaults.object(forKey: PromptTemplates.defaultsKey))
    }

    func testEditorChecksTheNameTheCountAndRoomForAGoal() {
        func problem(
            _ name: String, _ text: String = "Text.", replacing: String? = nil, in templates: [PromptTemplate]? = nil
        ) -> String? {
            PromptTemplates.problem(
                saving: PromptTemplate(name: name, text: text), replacing: replacing, in: templates ?? [orchestrator])
        }
        XCTAssertNil(problem("Review"))
        XCTAssertNotNil(problem(""))
        XCTAssertNil(problem(String(repeating: "n", count: 24)))
        XCTAssertNotNil(problem(String(repeating: "n", count: 25)))
        XCTAssertNotNil(problem("two\nlines"))

        XCTAssertNotNil(problem("Orchestrator"))
        XCTAssertNil(problem("Orchestrator", replacing: "Orchestrator"))
        // Names are compared exactly.
        XCTAssertNil(problem("orchestrator"))

        let full = (1...PromptTemplates.maximumCount).map { PromptTemplate(name: "T\($0)", text: "x") }
        XCTAssertNotNil(problem("One more", in: full))
        XCTAssertNil(problem("Renamed", replacing: "T3", in: full))

        XCTAssertNotNil(problem("Review", ""))
        XCTAssertNotNil(problem("Review", "bell\u{7}"))
        let longest = String(repeating: "a", count: SessionInputValidation.maximumPromptBytes - 3)
        XCTAssertNil(problem("Review", longest))
        XCTAssertEqual(
            problem("Review", longest + "a"),
            "Enter the template's text: at most 8,189 UTF-8 bytes, without terminal control characters."
        )

        let template = PromptTemplate(name: "Review", text: longest)
        XCTAssertEqual(PromptTemplates.goalBytes(with: template), 1)
        XCTAssertEqual(PromptTemplates.prompt(orchestrator, goal: "Ship it."), "Plan first.\n\nShip it.")
        XCTAssertTrue(SessionInputValidation.isValidPrompt(PromptTemplates.prompt(template, goal: "g")))
        XCTAssertFalse(SessionInputValidation.isValidPrompt(PromptTemplates.prompt(template, goal: "go")))
    }

    func testEditorSavesDeletesCancelsAndStaysOpenOnAProblem() {
        var shown: [(name: String, text: String, message: String)] = []
        let added = PromptTemplateEditor.runModal(
            editing: nil, problem: { $0.name == "Taken" ? "That name is taken." : nil }
        ) { alert in
            shown.append((nameField(in: alert).stringValue, textView(in: alert).string, alert.informativeText))
            XCTAssertEqual(alert.buttons.map(\.title), ["Save", "Cancel"])
            nameField(in: alert).stringValue = shown.count == 1 ? " Taken " : " Orchestrator "
            if shown.count == 1 { textView(in: alert).string = "  Plan first.\r\nThen build.\n" }
            return .alertFirstButtonReturn
        }
        XCTAssertEqual(added, .saved(PromptTemplate(name: "Orchestrator", text: "Plan first.\nThen build.")))
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(shown[0].name, "")
        // The refused draft is shown again with the reason.
        XCTAssertEqual(shown[1].name, "Taken")
        XCTAssertEqual(shown[1].text, "Plan first.\nThen build.")
        XCTAssertTrue(shown[1].message.hasPrefix("That name is taken."))

        let deleted = PromptTemplateEditor.runModal(editing: orchestrator, problem: { _ in nil }) { alert in
            XCTAssertEqual(alert.buttons.map(\.title), ["Save", "Cancel", "Delete"])
            XCTAssertEqual(nameField(in: alert).stringValue, "Orchestrator")
            XCTAssertEqual(textView(in: alert).string, "Plan first.")
            return .alertThirdButtonReturn
        }
        XCTAssertEqual(deleted, .deleted)
        XCTAssertEqual(
            PromptTemplateEditor.runModal(editing: orchestrator, problem: { _ in nil }) { _ in .alertSecondButtonReturn },
            .cancelled
        )
    }

    func testMenuEditorAddsRenamesInPlaceAndDeletes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try makeDefaults()
        let model = AppModel(
            stateRepository: StateRepository(path: root.appendingPathComponent("state.json")),
            isAppActive: { false },
            agentActivityDirectory: root,
            resumeMarkerDirectory: root,
            kittyImageDiskStore: RemoteKittyImageDiskStore(
                root: root.appendingPathComponent("images", isDirectory: true)
            ),
            defaults: defaults
        )
        func edit(_ existing: String?, name: String, text: String? = nil, attempts: Int = 1) {
            var presented = 0
            model.editPromptTemplateInteractive(named: existing) { alert in
                presented += 1
                guard presented <= attempts else { return .alertSecondButtonReturn }
                nameField(in: alert).stringValue = name
                if let text { textView(in: alert).string = text }
                return .alertFirstButtonReturn
            }
        }
        var names: [String] { PromptTemplates.load(from: defaults).map(\.name) }

        edit(nil, name: "Orchestrator", text: "Plan first.")
        edit(nil, name: "Review", text: "Read only.")
        XCTAssertEqual(names, ["Orchestrator", "Review"])

        edit("Orchestrator", name: "Coordinator")
        XCTAssertEqual(
            PromptTemplates.load(from: defaults).first, PromptTemplate(name: "Coordinator", text: "Plan first."))
        XCTAssertEqual(names, ["Coordinator", "Review"])

        // A name another template has is refused; cancelling then leaves the list as it was.
        edit("Review", name: "Coordinator")
        XCTAssertEqual(names, ["Coordinator", "Review"])

        var presented = 0
        model.editPromptTemplateInteractive(named: "Missing") { _ in
            presented += 1
            return .alertFirstButtonReturn
        }
        XCTAssertEqual(presented, 0)

        model.editPromptTemplateInteractive(named: "Coordinator") { _ in .alertThirdButtonReturn }
        model.editPromptTemplateInteractive(named: "Review") { _ in .alertThirdButtonReturn }
        XCTAssertEqual(names, [])
        XCTAssertNil(defaults.object(forKey: PromptTemplates.defaultsKey))
    }

    func testPromptFormOffersTheTemplatesAndAutopilotAndLimitsThePromptToTheTemplatesRoom() throws {
        // With no template saved there is no pop-up; autopilot is always offered, and starts off.
        let bare = CopilotPromptComposer()
        XCTAssertNil(bare.promptTemplatePopUpButton)
        XCTAssertFalse(bare.startsInAutopilot)
        XCTAssertTrue(bare.autopilotCheckbox.isDescendant(of: try XCTUnwrap(bare.alert.accessoryView)))

        let big = PromptTemplate(
            name: "Big", text: String(repeating: "a", count: SessionInputValidation.maximumPromptBytes - 12))
        let composer = CopilotPromptComposer(promptTemplates: [orchestrator, big])
        let popUp = try XCTUnwrap(composer.promptTemplatePopUpButton)
        XCTAssertEqual(popUp.itemTitles, ["None", "Orchestrator", "Big"])
        XCTAssertEqual(popUp.titleOfSelectedItem, "None")
        XCTAssertNil(composer.selectedPromptTemplate)
        XCTAssertTrue(composer.alert.window.initialFirstResponder === composer.textView)

        func choose(_ title: String) {
            popUp.selectItem(withTitle: title)
            _ = popUp.sendAction(popUp.action, to: popUp.target)
        }
        func type(_ text: String) {
            composer.textView.string = text
            composer.textDidChange(Notification(name: NSText.didChangeNotification))
        }
        type("12345678901")
        XCTAssertTrue(composer.alert.buttons[0].isEnabled)
        // Big leaves a prompt ten bytes.
        choose("Big")
        XCTAssertEqual(composer.selectedPromptTemplate, big)
        XCTAssertFalse(composer.alert.buttons[0].isEnabled)
        XCTAssertEqual(
            composer.alert.informativeText,
            "Enter a nonempty prompt of at most 10 UTF-8 bytes, without terminal control characters."
        )
        type("1234567890")
        XCTAssertTrue(composer.alert.buttons[0].isEnabled)
        // A template does not make a blank prompt a prompt.
        type(" \n")
        XCTAssertFalse(composer.alert.buttons[0].isEnabled)
        type(String(repeating: "x", count: SessionInputValidation.maximumPromptBytes))
        choose("None")
        XCTAssertNil(composer.selectedPromptTemplate)
        XCTAssertTrue(composer.alert.buttons[0].isEnabled)

        composer.autopilotCheckbox.performClick(nil)
        XCTAssertTrue(composer.startsInAutopilot)
    }

    func testPromptFormStartsTheSessionAfterItsTemplateAndInAutopilot() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try makeDefaults()
        PromptTemplates.save([orchestrator], to: defaults)
        let existing = Session(id: "existing", title: "shell", cwd: "/tmp")
        let project = Project(
            id: "p1", name: "First", cwd: "/tmp", sessions: [existing], selectedSessionId: existing.id)
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
        var launched: [String: String] = [:]
        let model = AppModel(
            stateRepository: repository,
            isAppActive: { false },
            agentActivityDirectory: root,
            resumeMarkerDirectory: root,
            remoteCopilotExecutable: { "/opt/copilot/bin/copilot" },
            remoteSessionBackendAvailable: { true },
            remoteSessionLauncher: { id, _, prompt in launched[id] = prompt },
            defaults: defaults
        )

        let id = try model.addCopilotSession(
            toProjectId: "p1", initialPrompt: "Ship it.\r\nToday.", promptTemplate: "Orchestrator", autopilot: true)
        XCTAssertEqual(launched[id], "Plan first.\n\nShip it.\nToday.")
        XCTAssertTrue(model.capturedAutopilotLaunches.contains(id))
        XCTAssertEqual(model.startingPrompt(for: id), "Ship it.\nToday.")

        // A prompt with no template and no autopilot starts as before.
        let plain = try model.addCopilotSession(toProjectId: "p1", initialPrompt: "Review it")
        XCTAssertEqual(launched[plain], "Review it")
        XCTAssertFalse(model.capturedAutopilotLaunches.contains(plain))

        // A template that is gone starts nothing, and the form is given the reason.
        let sessions = model.projects[0].sessions.count
        XCTAssertThrowsError(
            try model.addCopilotSession(toProjectId: "p1", initialPrompt: "Ship it.", promptTemplate: "Gone")
        ) { error in
            XCTAssertEqual(
                error.localizedDescription, "No prompt template named \"Gone\" is saved. Saved: Orchestrator.")
        }
        XCTAssertEqual(model.projects[0].sessions.count, sessions)
        XCTAssertEqual(launched.count, 2)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "PromptTemplateTests.\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func nameField(in alert: NSAlert) -> NSTextField {
        alert.accessoryView?.subviews.compactMap { $0 as? NSTextField }.first ?? NSTextField()
    }

    private func textView(in alert: NSAlert) -> NSTextView {
        alert.accessoryView?.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first
            ?? NSTextView()
    }
}
