import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

final class PromptTemplateLaunchTests: XCTestCase {
    func testCLISendsTheTemplateAndAutopilotAndRefusesMalformedOnes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketPath = root.appendingPathComponent("control.sock").path
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var received: [ControlRequest] = []
        let server = ControlServer(socketPath: socketPath) { request in
            received.append(request)
            return .success("session-1", code: "created")
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }

        var environment = ProcessInfo.processInfo.environment
        environment["COPILOT_PROJECTS_SOCKET"] = socketPath
        let promptFile = root.appendingPathComponent("goal.md")
        try Data("Ship it".utf8).write(to: promptFile)
        let create = [
            "new-copilot-session", "--project", "p1", "--request-id", UUID().uuidString,
            "--prompt-file", promptFile.path,
        ]

        // A script that names neither sends neither.
        XCTAssertEqual(CLIMain.run(create, environment: environment), 0)
        XCTAssertNil(received.last?.promptTemplate)
        XCTAssertNil(received.last?.autopilot)

        XCTAssertEqual(CLIMain.run(
            create + ["--prompt-template", "Orchestrator", "--autopilot"], environment: environment
        ), 0)
        XCTAssertEqual(received.last?.promptTemplate, "Orchestrator")
        XCTAssertEqual(received.last?.autopilot, true)
        XCTAssertEqual(received.last?.prompt, "Ship it")

        XCTAssertEqual(CLIMain.run(create + ["--autopilot", "--prompt-template=Two words"], environment: environment), 0)
        XCTAssertEqual(received.last?.promptTemplate, "Two words")
        XCTAssertEqual(received.last?.autopilot, true)

        let sent = received.count
        for malformed in [["--prompt-template"], ["--prompt-template="], ["--autopilot", "on"], ["--autopilot=off"]] {
            XCTAssertEqual(CLIMain.run(create + malformed, environment: environment), 2, "\(malformed)")
        }
        XCTAssertEqual(received.count, sent)
    }

    @MainActor
    func testNewCopilotSessionPutsTheTemplateFirstAndBindsItsNameAndAutopilot() throws {
        let fixture = try makeModel()
        let model = fixture.model
        let orchestrator = PromptTemplate(name: "Orchestrator", text: "Plan first.")
        PromptTemplates.save([orchestrator], to: fixture.defaults)

        func request(
            _ requestId: UUID, prompt: String = "Ship it.\r\nToday.",
            template: String? = "Orchestrator", autopilot: Bool? = true
        ) -> ControlRequest {
            var request = ControlRequest(command: "new-copilot-session")
            request.projectId = "p1"
            request.requestId = requestId.uuidString
            request.prompt = prompt
            request.promptTemplate = template
            request.autopilot = autopilot
            return request
        }
        func session(_ requestId: UUID) -> Session? {
            model.projects.flatMap(\.sessions).first { $0.id == requestId.uuidString }
        }

        // Copilot gets the template, a blank line and the prompt; the session shows the prompt.
        let first = UUID()
        XCTAssertEqual(model.handle(request(first)).code, "created")
        XCTAssertEqual(fixture.launches().map(\.prompt), ["Plan first.\n\nShip it.\nToday."])
        XCTAssertTrue(model.capturedAutopilotLaunches.contains(first.uuidString))
        XCTAssertEqual(session(first)?.startingPrompt, "Ship it.\nToday.")
        XCTAssertEqual(model.startingPrompt(for: first.uuidString), "Ship it.\nToday.")

        // The request id is bound to the template's name and to autopilot, not to the text.
        XCTAssertEqual(model.handle(request(first)).code, "existing")
        for other in [request(first, template: "Review"), request(first, template: nil), request(first, autopilot: nil)] {
            XCTAssertEqual(model.handle(other).code, "conflict")
        }
        // Edited, renamed or deleted since, a request that made its session is still answered with it.
        for changed in [
            [PromptTemplate(name: "Orchestrator", text: "Build first.")],
            [PromptTemplate(name: "Coordinator", text: "Plan first.")],
            [],
        ] {
            PromptTemplates.save(changed, to: fixture.defaults)
            XCTAssertEqual(model.handle(request(first)).code, "existing")
        }
        XCTAssertEqual(fixture.launches().count, 1)

        // No template with that name: refused with the saved names, and nothing is started.
        let sessions = model.projects.flatMap(\.sessions).count
        var refused = model.handle(request(UUID()))
        XCTAssertEqual(refused.code, "bad-request")
        XCTAssertEqual(refused.error, "No prompt template named \"Orchestrator\" is saved. None is saved.")
        PromptTemplates.save([PromptTemplate(name: "Review", text: "Read only."), orchestrator], to: fixture.defaults)
        refused = model.handle(request(UUID(), template: "orchestrator"))
        XCTAssertEqual(refused.error, "No prompt template named \"orchestrator\" is saved. Saved: Review, Orchestrator.")
        XCTAssertEqual(refused.code, "bad-request")

        // A prompt that does not fit after the template: refused with both sizes.
        let big = PromptTemplate(
            name: "Big", text: String(repeating: "a", count: SessionInputValidation.maximumPromptBytes - 12))
        PromptTemplates.save([big], to: fixture.defaults)
        XCTAssertEqual(PromptTemplates.goalBytes(with: big), 10)
        refused = model.handle(request(UUID(), prompt: "12345678901", template: "Big"))
        XCTAssertEqual(refused.code, "bad-request")
        XCTAssertEqual(refused.error, "The prompt is 11 UTF-8 bytes. With the prompt template \"Big\" it may be at most 10.")
        // A prompt that is refused for what it holds is not reported as too long.
        refused = model.handle(request(UUID(), prompt: "Ship\u{1b}[31m", template: "Big"))
        XCTAssertEqual(refused.code, "bad-request")
        XCTAssertEqual(refused.error, "invalid title or prompt")
        XCTAssertEqual(model.projects.flatMap(\.sessions).count, sessions)
        XCTAssertEqual(fixture.launches().count, 1)
        let fits = UUID()
        XCTAssertEqual(model.handle(request(fits, prompt: "1234567890", template: "Big", autopilot: nil)).code, "created")
        XCTAssertEqual(fixture.launches().last?.prompt.utf8.count, SessionInputValidation.maximumPromptBytes)
        XCTAssertFalse(model.capturedAutopilotLaunches.contains(fits.uuidString))

        // A request that names neither starts as before, bound as before.
        let plain = UUID()
        XCTAssertEqual(model.handle(request(plain, prompt: "Review it", template: nil, autopilot: nil)).code, "created")
        XCTAssertEqual(fixture.launches().last?.prompt, "Review it")
        XCTAssertFalse(model.capturedAutopilotLaunches.contains(plain.uuidString))
        XCTAssertEqual(
            session(plain)?.creationFingerprint,
            "7eac62a347d1a68d14f807e041f7daf6617c9774a47487907d441ed59fcbd3c0"
        )
        // Autopilot is not read as a host of that name, which is bound bare.
        func fingerprint(hostId: String? = nil, autopilot: Bool = false) -> String {
            SessionCreationRecord.fingerprint(
                projectId: "p1", kind: .copilot, initialPrompt: "Review it", pullRequestURL: nil,
                hostId: hostId, autopilot: autopilot)
        }
        XCTAssertNotEqual(fingerprint(autopilot: true), fingerprint(hostId: "autopilot"))

        // Copilot gets `--autopilot` as its own flag ahead of the prompt, here and through the wrapper.
        let selection = RemoteModelSelection(modelId: "gpt-5.4")
        XCTAssertEqual(
            TerminalController.startupProgram(
                shell: "/bin/zsh", copilotSessionId: nil, launchCopilotExecutable: "/opt/copilot",
                launchCopilotInitialPrompt: "Ship it; --autopilot", launchCopilotModel: selection,
                launchCopilotAutopilot: true
            ),
            ["/bin/zsh", "-l", "-c", TerminalController.profiledCopilotCommand("/opt/copilot", arguments: [
                "--model=gpt-5.4", "--autopilot", "--interactive", "Ship it; --autopilot",
            ])
                + " || printf '\\n[Copilot Projects] could not launch Copilot\\n';"
                + " exec '/bin/zsh' -l"]
        )
        func remoteArguments(resuming: String? = nil, prompt: String? = "Ship it") -> [String] {
            TerminalController.remoteWrapperArguments(
                resumeSessionId: resuming, launchesCopilot: true, initialPrompt: prompt, model: nil, autopilot: true)
        }
        XCTAssertEqual(remoteArguments(), ["--autopilot", "--interactive", "Ship it"])
        XCTAssertEqual(remoteArguments(prompt: nil), ["--autopilot"])
        // A resumed session is given no mode: Copilot keeps the one it had.
        XCTAssertEqual(remoteArguments(resuming: "sdk-1"), ["--resume=sdk-1"])
        XCTAssertEqual(TerminalController.launchArguments(initialPrompt: "Ship it", model: nil), ["--interactive", "Ship it"])
    }

    @MainActor
    func testPromptFormStartsTheSessionAfterItsTemplateAndInAutopilot() throws {
        let fixture = try makeModel()
        let model = fixture.model
        PromptTemplates.save([PromptTemplate(name: "Orchestrator", text: "Plan first.")], to: fixture.defaults)

        let id = try model.addCopilotSession(
            toProjectId: "p1", initialPrompt: "Ship it.\r\nToday.", promptTemplate: "Orchestrator", autopilot: true)
        XCTAssertEqual(fixture.launches().last?.id, id)
        XCTAssertEqual(fixture.launches().last?.prompt, "Plan first.\n\nShip it.\nToday.")
        XCTAssertTrue(model.capturedAutopilotLaunches.contains(id))
        XCTAssertEqual(model.startingPrompt(for: id), "Ship it.\nToday.")

        // A prompt with no template and no autopilot starts as before.
        let plain = try model.addCopilotSession(toProjectId: "p1", initialPrompt: "Review it")
        XCTAssertEqual(fixture.launches().last?.prompt, "Review it")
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
        XCTAssertEqual(fixture.launches().count, 2)
    }

    @MainActor
    func testAnotherClientNamesATemplateAndReadsTheSavedOnesFromTheSnapshot() throws {
        let fixture = try makeModel()
        let model = fixture.model
        XCTAssertNil(model.remoteWorkspaceSnapshot().promptTemplates)

        PromptTemplates.save([
            PromptTemplate(name: "Orchestrator", text: "Plan first."),
            PromptTemplate(name: "Review", text: "Read only."),
        ], to: fixture.defaults)
        // The snapshot carries each name and the room its text leaves a prompt, never the text.
        XCTAssertEqual(model.remoteWorkspaceSnapshot().promptTemplates, [
            RemotePromptTemplate(name: "Orchestrator", goalBytes: SessionInputValidation.maximumPromptBytes - 13),
            RemotePromptTemplate(name: "Review", goalBytes: SessionInputValidation.maximumPromptBytes - 12),
        ])

        func create(prompt: String? = "Ship it.", template: String? = "Review", autopilot: Bool? = true) -> RemoteSessionCreationOutcome {
            model.createRemoteConfiguredSession(RemoteCreateSessionRequest(
                requestId: UUID(), projectId: "p1", kind: .copilot, initialPrompt: prompt,
                promptTemplate: template, autopilot: autopilot))
        }
        guard case .created(let response) = create() else { return XCTFail("the session was not created") }
        XCTAssertEqual(fixture.launches().map(\.prompt), ["Read only.\n\nShip it."])
        XCTAssertTrue(model.capturedAutopilotLaunches.contains(response.sessionId))
        let created = model.remoteWorkspaceSnapshot().projects.flatMap(\.sessions).first { $0.id == response.sessionId }
        XCTAssertEqual(created?.startingPrompt, "Ship it.")

        // An unknown name, or a template with no prompt to follow it, starts nothing.
        XCTAssertEqual(create(template: "Missing"), .badRequest)
        XCTAssertEqual(create(prompt: nil), .badRequest)
        XCTAssertEqual(fixture.launches().count, 1)

        // Both fields are optional on the wire.
        let request = RemoteCreateSessionRequest(
            requestId: UUID(), projectId: "p1", kind: .copilot, initialPrompt: "Ship it.",
            promptTemplate: "Review", autopilot: true)
        let data = try JSONEncoder().encode(request)
        let wire = try JSONDecoder().decode(RemoteCreateSessionRequest.self, from: data)
        XCTAssertEqual(wire, request)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"model\""))
        let bare = try JSONDecoder().decode(
            RemoteCreateSessionRequest.self,
            from: Data(#"{"requestId":"\#(UUID().uuidString)","projectId":"p1"}"#.utf8))
        XCTAssertNil(bare.promptTemplate)
        XCTAssertNil(bare.autopilot)
        XCTAssertNil(bare.model)
        let snapshot = try JSONDecoder().decode(
            RemoteWorkspaceSnapshot.self, from: Data(#"{"projects":[]}"#.utf8))
        XCTAssertNil(snapshot.promptTemplates)
    }

    @MainActor
    func testRemotePromptBindsTheModelButDoesNotNeedTheCatalogAgainToReplay() throws {
        let (model, defaults, launches) = try makeModel()
        let host: any SessionHost = RemoteModelBridge(model: model)
        PromptTemplates.save([PromptTemplate(name: "Plan", text: "Plan first.")], to: defaults)
        var report = AgentActivitySnapshot.tracker(processing: nil)
        report.availableModels = [.init(id: "bad\tid", name: "Invalid")]
        model.projects[0].sessions[0].agentActivity = report
        model.projects[0].sessions.append(Session(title: "Second", cwd: "/tmp"))
        report.availableModels = [TrackedAvailableModel(
            id: "swift-bird", name: "Swift", supportedReasoningEfforts: ["none", "high"], longContextAvailable: true)]
        model.projects[0].sessions[1].agentActivity = report
        model.projects[0].defaultHostId = try XCTUnwrap(model.addManualSSHHost(sshTarget: "builder")).id
        XCTAssertEqual(host.launchModels(hostId: "local").map(\.id), ["swift-bird"])
        XCTAssertEqual(host.launchModels(hostId: "builder"), [])
        XCTAssertEqual(host.launchModels(hostId: " "), [])

        let id = UUID()
        let request = try JSONDecoder().decode(RemoteCreateSessionRequest.self, from: Data("""
            {"requestId":"\(id)","projectId":"p1","kind":"copilot","hostId":"local",
             "initialPrompt":"Ship it.\\r\\nToday.","promptTemplate":"Plan","autopilot":true,
             "model":{"modelId":"swift-bird","reasoningEffort":"none","contextTier":"long_context"}}
            """.utf8))
        XCTAssertEqual(host.createConfiguredSession(request), .badRequest)
        let response = RemoteCreateSessionResponse(requestId: id, projectId: "p1", sessionId: id.uuidString)
        XCTAssertEqual(host.createSessionWithModel(request), .created(response))
        XCTAssertNil(model.projects[0].sessions.last?.hostId)
        XCTAssertEqual(launches().map(\.prompt), ["Plan first.\n\nShip it.\nToday."])
        XCTAssertTrue(model.capturedAutopilotLaunches.contains(id.uuidString))
        XCTAssertEqual(
            model.capturedLaunchModels[id.uuidString],
            RemoteModelSelection(modelId: "swift-bird", reasoningEffort: "none", contextTier: "long_context"))

        model.projects[0].sessions[0].agentActivity = nil
        model.projects[0].sessions[1].agentActivity = nil
        XCTAssertEqual(host.createSessionWithModel(request), .existing(response))
        for changed in [
            RemoteModelSelection(modelId: "other", reasoningEffort: "none", contextTier: "long_context"),
            RemoteModelSelection(modelId: "swift-bird", reasoningEffort: "high", contextTier: "long_context"),
            RemoteModelSelection(modelId: "swift-bird", reasoningEffort: "none"),
        ] {
            XCTAssertEqual(host.createSessionWithModel(.init(
                requestId: id, projectId: "p1", kind: .copilot, initialPrompt: request.initialPrompt,
                hostId: "local", promptTemplate: "Plan", autopilot: true, model: changed)), .conflict)
        }
        model.projects[0].sessions.removeLast()
        XCTAssertEqual(host.createSessionWithModel(request), .gone)
        XCTAssertEqual(launches().count, 1)
    }

    @MainActor
    func testRemoteModelRequiresAPromptAndAnOfferOnTheNamedHostBeforeCreatingAnything() throws {
        let (model, _, launches) = try makeModel()
        let host: any SessionHost = RemoteModelBridge(model: model)
        let builder = try XCTUnwrap(model.addManualSSHHost(sshTarget: String(repeating: "node.", count: 40) + "lab")).id
        let id = UUID()
        let choice = RemoteModelSelection(modelId: "swift-bird")
        func request(
            _ selection: RemoteModelSelection? = choice,
            hostId: String? = "local", kind: RemoteSessionKind? = .copilot, prompt: String? = "Ship it.",
            url: String? = nil, requestId: UUID = id
        ) -> RemoteCreateSessionRequest {
            .init(requestId: requestId, projectId: "p1", pullRequestURL: url, kind: kind,
                  initialPrompt: prompt, hostId: hostId, model: selection)
        }
        let url = "https://github.com/fixture/sample/pull/1"
        XCTAssertEqual(host.createSession(request(kind: nil, prompt: nil)), .badRequest)
        XCTAssertEqual(host.createAdversarialReviewSession(request(kind: nil, prompt: nil, url: url)), .badRequest)
        XCTAssertEqual(host.createSessionWithModel(request()), .badRequest)

        let badIds = [" ", "bird\n", String(repeating: "\u{e9}", count: 101)]
        let badEfforts = ["", "a\tb", String(repeating: "x", count: 65)]
        var report = AgentActivitySnapshot.tracker(processing: nil)
        report.availableModels = [
            TrackedAvailableModel(
                id: choice.modelId, name: "Swift", supportedReasoningEfforts: ["low"] + badEfforts + ["none"],
                defaultReasoningEffort: "a\tb", category: "Fast"),
            TrackedAvailableModel(id: "resting", name: "Resting", disabled: true),
            TrackedAvailableModel(id: "kite", name: "Kite", defaultReasoningEffort: "high", longContextAvailable: true),
        ] + badIds.map { TrackedAvailableModel(id: $0, name: "Malformed") }
        model.projects[0].sessions[0].agentActivity = report
        XCTAssertEqual(host.launchModels(hostId: "local"), [
            RemoteAvailableModel(id: choice.modelId, name: "Swift", supportedReasoningEfforts: ["low", "none"], category: "Fast"),
            RemoteAvailableModel(id: "kite", name: "Kite", defaultReasoningEffort: "high", longContextAvailable: true),
        ])
        let invalid = [
            request(nil), request(hostId: nil), request(hostId: " "), request(hostId: "local\n"),
            request(hostId: builder), request(kind: nil), request(kind: .terminal), request(url: url),
            request(prompt: nil), request(prompt: " "), request(.init(modelId: "resting")),
            request(.init(modelId: choice.modelId, contextTier: "default")),
            request(.init(modelId: choice.modelId, contextTier: "long_context")),
        ] + badIds.map { request(.init(modelId: $0)) }
            + (badEfforts + ["LOW"]).map { request(.init(modelId: choice.modelId, reasoningEffort: $0)) }
        for input in invalid {
            XCTAssertEqual(host.createSessionWithModel(input), .badRequest, "\(input)")
        }
        XCTAssertEqual(model.projects[0].sessions.map(\.id), ["existing"])
        XCTAssertTrue(launches().isEmpty)
        XCTAssertNil(try model.sessionCreationLedger.record(for: id))
        let other = try XCTUnwrap(model.addManualSSHHost(sshTarget: "other@\(builder)")).id
        model.projects[0].sessions[0].hostId = builder
        let pinned = request(hostId: builder)
        guard case .created(let response) = host.createSessionWithModel(pinned) else { return XCTFail("expected a session") }
        XCTAssertEqual(model.capturedLaunchModels[id.uuidString], choice)

        model.removeManualSSHHost(id: builder)
        XCTAssertEqual(host.launchModels(hostId: other), [])
        model.projects[0].sessions[0].hostId = other
        XCTAssertEqual(host.launchModels(hostId: other).first?.id, choice.modelId)
        XCTAssertEqual(host.launchModels(hostId: builder), [])
        XCTAssertEqual(host.createSessionWithModel(pinned), .existing(response))
        let fresh = request(hostId: builder, requestId: UUID())
        XCTAssertEqual(host.createSessionWithModel(fresh), .badRequest)
        XCTAssertNil(try model.sessionCreationLedger.record(for: fresh.requestId))
        XCTAssertEqual(launches().map(\.id), [id.uuidString])
    }

    @MainActor
    private func makeModel() throws -> (
        model: AppModel, defaults: UserDefaults, launches: () -> [(id: String, prompt: String)]
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let repos = root.appendingPathComponent("Repos", isDirectory: true)
        try FileManager.default.createDirectory(at: repos, withIntermediateDirectories: true)
        let suite = "PromptTemplateLaunchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let existing = Session(id: "existing", title: "shell", cwd: "/tmp")
        let project = Project(
            id: "p1", name: "First", cwd: "/tmp", sessions: [existing], selectedSessionId: existing.id)
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
        final class Launches { var all: [(id: String, prompt: String)] = [] }
        let launches = Launches()
        let model = AppModel(
            stateRepository: repository,
            isAppActive: { false },
            agentActivityDirectory: root,
            resumeMarkerDirectory: root,
            remoteCopilotExecutable: { "/opt/copilot/bin/copilot" },
            remoteWrapperExecutable: { "/fixture/wrapper" },
            remoteReposDirectory: { repos.path },
            remoteSessionBackendAvailable: { true },
            remoteSessionLauncher: { id, _, prompt in launches.all.append((id, prompt ?? "")) },
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")),
            defaults: defaults
        )
        return (model, defaults, { launches.all })
    }
}
