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

        // A template with the first item's name keeps that item beside it.
        let none = PromptTemplate(name: "None", text: "No rules.")
        let named = CopilotPromptComposer(promptTemplates: [orchestrator, none])
        let items = try XCTUnwrap(named.promptTemplatePopUpButton)
        XCTAssertEqual(items.itemTitles, ["None", "Orchestrator", "None"])
        XCTAssertEqual(items.indexOfSelectedItem, 0)
        items.selectItem(at: 2)
        _ = items.sendAction(items.action, to: items.target)
        XCTAssertEqual(named.selectedPromptTemplate, none)
        items.selectItem(at: 0)
        _ = items.sendAction(items.action, to: items.target)
        XCTAssertNil(named.selectedPromptTemplate)
    }

    func testPromptFormOffersTheChosenHostsModelsAfterDefault() throws {
        // With no list the pop-up holds "Default" alone and cannot be opened.
        let bare = CopilotPromptComposer()
        XCTAssertEqual(bare.modelPopUpButton.itemTitles, ["Default"])
        XCTAssertFalse(bare.modelPopUpButton.isEnabled)
        XCTAssertEqual(
            bare.modelPopUpButton.toolTip,
            "Models come from a Copilot session running on this host. None had listed any when this panel last looked.")
        XCTAssertNil(bare.selectedModel)
        XCTAssertTrue(bare.modelPopUpButton.isDescendant(of: try XCTUnwrap(bare.alert.accessoryView)))
        XCTAssertEqual(bare.modelPopUpButton.accessibilityLabel(), "Model")

        let builder = RemoteHostInfo(id: "builder", displayName: "Builder", sshTarget: "builder.example")
        let spare = RemoteHostInfo(id: "spare", displayName: "Spare")
        let fast = RemoteAvailableModel(id: "fixture-fast", name: "Fast")
        // A model with the first item's name keeps that item beside it.
        let namesake = RemoteAvailableModel(id: "fixture-namesake", name: "Default")
        let lists = [RemoteHostInfo.localId: [fast], "builder": [namesake, fast]]
        let composer = CopilotPromptComposer(availableHosts: [.local, builder, spare]) { lists[$0 ?? ""] ?? [] }
        let models = composer.modelPopUpButton
        XCTAssertEqual(models.itemTitles, ["Default", "Fast"])
        XCTAssertTrue(models.isEnabled)
        XCTAssertNil(models.toolTip)
        XCTAssertEqual(models.indexOfSelectedItem, 0)
        XCTAssertNil(composer.selectedModel)
        models.selectItem(at: 1)
        XCTAssertEqual(composer.selectedModel, RemoteModelSelection(modelId: "fixture-fast"))

        let hosts = try XCTUnwrap(
            composer.alert.accessoryView?.subviews.compactMap { $0 as? NSPopUpButton }
                .first { $0.accessibilityLabel() == "Execution host" })
        func choose(host index: Int) {
            hosts.selectItem(at: index)
            _ = hosts.sendAction(hosts.action, to: hosts.target)
        }
        // Another host lists its own models, and the chosen one stays chosen where it is listed.
        choose(host: 1)
        XCTAssertEqual(models.itemTitles, ["Default", "Default", "Fast"])
        XCTAssertEqual(models.indexOfSelectedItem, 2)
        models.selectItem(at: 1)
        XCTAssertEqual(composer.selectedModel, RemoteModelSelection(modelId: "fixture-namesake"))
        // Where it is not listed the choice returns to "Default".
        choose(host: 0)
        XCTAssertEqual(models.itemTitles, ["Default", "Fast"])
        XCTAssertEqual(models.indexOfSelectedItem, 0)
        choose(host: 2)
        XCTAssertEqual(models.itemTitles, ["Default"])
        XCTAssertFalse(models.isEnabled)
    }

    func testPromptFormOffersTheEffortLevelsAndLongContextTheChosenModelLists() throws {
        let builder = RemoteHostInfo(id: "builder", displayName: "Builder", sshTarget: "builder.example")
        let full = RemoteAvailableModel(
            id: "fixture-full", name: "Full", supportedReasoningEfforts: ["none", "low", "high"],
            longContextAvailable: true)
        let levels = RemoteAvailableModel(id: "fixture-levels", name: "Levels", supportedReasoningEfforts: ["low"])
        let long = RemoteAvailableModel(id: "fixture-long", name: "Long", longContextAvailable: true)
        let plain = RemoteAvailableModel(
            id: "fixture-plain", name: "Plain", supportedReasoningEfforts: [], longContextAvailable: false)
        // The other host lists the first model too, with one level and without long context.
        let fullAway = RemoteAvailableModel(
            id: "fixture-full", name: "Full", supportedReasoningEfforts: ["high"], longContextAvailable: false)
        let lists = [RemoteHostInfo.localId: [full, levels, long, plain], "builder": [fullAway]]
        let composer = CopilotPromptComposer(availableHosts: [.local, builder]) { lists[$0 ?? ""] ?? [] }
        let (models, effort, box) = (
            composer.modelPopUpButton, composer.effortPopUpButton, composer.longContextCheckbox)
        let panel = try XCTUnwrap(composer.alert.accessoryView)
        let hosts = try XCTUnwrap(
            panel.subviews.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Execution host" })
        func choose(_ popUp: NSPopUpButton, _ index: Int) {
            popUp.selectItem(at: index)
            _ = popUp.sendAction(popUp.action, to: popUp.target)
        }

        // Both are in the panel under their names, and while Model is "Default" neither can be chosen.
        XCTAssertTrue(effort.isDescendant(of: panel) && box.isDescendant(of: panel))
        XCTAssertEqual(effort.accessibilityLabel(), "Reasoning effort")
        XCTAssertEqual(box.title, "Request long context (otherwise use Copilot settings)")
        XCTAssertEqual(effort.itemTitles, ["Default"])
        XCTAssertFalse(effort.isEnabled || box.isEnabled)
        XCTAssertNil(composer.selectedModel)

        // A model that lists levels and long context offers both, and names neither until one is chosen.
        choose(models, 1)
        XCTAssertEqual(effort.itemTitles, ["Default", "None", "Low", "High"])
        XCTAssertTrue(effort.isEnabled && box.isEnabled)
        XCTAssertEqual(composer.selectedModel, RemoteModelSelection(modelId: "fixture-full"))
        // "None" is a level, passed as the model lists it, and the ticked box is long context.
        effort.selectItem(at: 1)
        XCTAssertEqual(composer.selectedModel?.reasoningEffort, "none")
        effort.selectItem(at: 2)
        box.performClick(nil)
        XCTAssertEqual(
            composer.selectedModel,
            RemoteModelSelection(modelId: "fixture-full", reasoningEffort: "low", contextTier: "long_context"))

        // Levels alone: the level this model lists too is kept, and the box it does not offer is cleared.
        choose(models, 2)
        XCTAssertFalse(box.isEnabled)
        XCTAssertEqual(composer.selectedModel, RemoteModelSelection(modelId: "fixture-levels", reasoningEffort: "low"))
        // Long context alone, for a model that lists no levels: the level is dropped.
        choose(models, 3)
        XCTAssertFalse(effort.isEnabled)
        box.performClick(nil)
        XCTAssertEqual(
            composer.selectedModel, RemoteModelSelection(modelId: "fixture-long", contextTier: "long_context"))
        // The ticked box stays ticked for a model that offers long context too.
        choose(models, 1)
        XCTAssertEqual(box.state, .on)

        // Another host can list the same model with less. What it does not list there is dropped,
        effort.selectItem(at: 2)
        choose(hosts, 1)
        XCTAssertEqual(effort.itemTitles, ["Default", "High"])
        XCTAssertEqual(composer.selectedModel, RemoteModelSelection(modelId: "fixture-full"))
        // and a level both hosts list for it is kept.
        effort.selectItem(at: 1)
        choose(hosts, 0)
        XCTAssertEqual(composer.selectedModel, RemoteModelSelection(modelId: "fixture-full", reasoningEffort: "high"))

        // A model with an empty list of levels and no long context offers neither, and "Default" names nothing.
        choose(models, 4)
        XCTAssertFalse(effort.isEnabled || box.isEnabled)
        XCTAssertEqual(composer.selectedModel, RemoteModelSelection(modelId: "fixture-plain"))
        choose(models, 0)
        XCTAssertNil(composer.selectedModel)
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
