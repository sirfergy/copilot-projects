import AppKit
import Foundation
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsPullRequests
@testable import CopilotProjectsHost

/// The control commands Copilot Pull Requests uses, against a real workspace
/// model with launches captured and an isolated state directory.
@MainActor
final class PullRequestsHostCommandTests: XCTestCase {
    private struct Host {
        let model: AppModel
        let root: URL
        let launches: () -> [(id: String, executable: String?, prompt: String?)]
        /// Another model over the same saved workspace and creation ledger, as after a restart.
        let restart: () -> AppModel
        /// Stands in for the tabs whose shell is still bringing back a Copilot session.
        let resuming: Resuming
    }

    private final class Resuming {
        var tabs: [String: Set<String>] = [:]
    }

    private func withHost(
        projects: (URL) -> [Project], selectedProjectIndex: Int = 0,
        defaults: UserDefaults = .standard,
        _ body: (Host) throws -> Void
    ) throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".scratch/pr-host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("work"), withIntermediateDirectories: true)
        let keys = ["SHELL", "COPILOT_PROJECTS_STATE_DIR", "COPILOT_PROJECTS_SOCKET", "COPILOT_PROJECTS_DTACH", "COPILOT_HOME"]
        let previous = Dictionary(uniqueKeysWithValues: keys.map { ($0, ProcessInfo.processInfo.environment[$0]) })
        setenv("SHELL", "/bin/cat", 1)
        setenv("COPILOT_HOME", root.appendingPathComponent("copilot").path, 1)
        setenv("COPILOT_PROJECTS_STATE_DIR", root.path, 1)
        setenv("COPILOT_PROJECTS_SOCKET", root.appendingPathComponent("control.sock").path, 1)
        unsetenv("COPILOT_PROJECTS_DTACH")
        defer {
            for (key, value) in previous {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
            try? FileManager.default.removeItem(at: root)
        }
        guard Paths.dtachExecutable == nil else { return XCTFail("Host command tests must not create persistent sessions") }
        let fixture = projects(root)
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: fixture, selectedProjectId: fixture[selectedProjectIndex].id))
        var launches: [(id: String, executable: String?, prompt: String?)] = []
        var models: [AppModel] = []
        let resuming = Resuming()
        func makeModel() -> AppModel {
            let model = AppModel(
                stateRepository: repository, isAppActive: { false },
                agentActivityDirectory: root, resumeMarkerDirectory: root,
                remotePromptLiveSessions: { _ in [] },
                copilotResumeSessions: { resuming.tabs[$0] ?? [] },
                remoteCopilotExecutable: { "/opt/copilot/bin/copilot" },
                remoteReposDirectory: { root.path },
                remoteSessionBackendAvailable: { true },
                remoteSessionLauncher: { launches.append(($0, $1, $2)) },
                sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")),
                kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")),
                defaults: defaults
            )
            models.append(model)
            return model
        }
        let model = makeModel()
        defer {
            for model in models {
                model.forcePendingSessionDestroys()
                model.detachAllClients()
            }
        }
        try body(Host(model: model, root: root, launches: { launches }, restart: makeModel, resuming: resuming))
    }

    private func twoProjects(_ root: URL) -> [Project] {
        let a1 = Session(id: "a1", title: "Ship it - GitHub Copilot", cwd: root.appendingPathComponent("work").path)
        let a2 = Session(id: "a2", title: "shell", cwd: root.path)
        let b1 = Session(id: "b1", title: "Ops", cwd: root.path)
        return [
            Project(id: "A", name: "Features", cwd: root.path, sessions: [a1, a2], selectedSessionId: "a1"),
            Project(id: "B", name: "Ops", cwd: root.path, sessions: [b1], selectedSessionId: "b1"),
        ]
    }

    /// What the tracker of a Copilot that takes a prompt now publishes.
    private func sendReadySnapshot(at now: Date, copilotId: String) -> AgentActivitySnapshot {
        AgentActivitySnapshot(
            schemaVersion: 1,
            updatedAt: now.ISO8601Format(.init(includingFractionalSeconds: true)),
            foregroundTurnActive: false,
            scheduledTurnActive: false,
            activeSubagents: [],
            schedules: [],
            idleGeneration: 0,
            lastIdleAborted: false,
            lastIdleTurnKind: nil,
            error: nil,
            copilotSessionId: copilotId,
            conversationEpoch: "epoch-1",
            operationReceiptVersion: 1,
            operationReceipts: [],
            workflow: RemoteSessionWorkflow(
                observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
                capabilities: [RemoteSessionActionKind.send.rawValue],
                sendReady: true,
                limitsKnown: true
            )
        )
    }

    nonisolated private func request(_ command: String, project: String? = nil, session: String? = nil,
                         requestId: String? = nil, prompt: String? = nil, copilot: String? = nil) -> ControlRequest {
        var request = ControlRequest(command: command)
        request.projectId = project
        request.sessionId = session
        request.requestId = requestId
        request.prompt = prompt
        request.copilotSessionId = copilot
        return request
    }

    func testRouterValidatesThePullRequestsCommandsBeforeDispatch() {
        var dispatched: [String] = []
        let router = ControlCommandRouter(actions: .init(
            listProjects: { "" }, listStatus: { "" },
            sessionEnded: { _ in .success() }, notify: { _, _, _ in .success() },
            newProject: { _ in .success() }, newSession: { _ in .success() },
            newCopilotSession: { _ in dispatched.append("new-copilot-session"); return .success() },
            closeSession: { _ in .success() }, renameProject: { _, _ in .success() }, focus: { _ in .success() },
            listSessions: { dispatched.append("list-sessions"); return .success("{}") },
            revealSession: { dispatched.append("reveal-session:\($0.sessionId ?? "")"); return .success(code: "revealed") },
            startCopilotSession: { dispatched.append("start:\($0.requestId ?? "")"); return .success("s", code: "created") },
            resumeCopilotSession: {
                dispatched.append("resume:\($0.copilotSessionId ?? "")")
                return .success("t", code: "created")
            },
            reviewPullRequest: {
                dispatched.append("review:\($0.projectId ?? ""):\($0.path ?? "")")
                return .success("r", code: "created")
            },
            sendSessionPrompt: {
                dispatched.append("prompt:\($0.sessionId ?? ""):\($0.requestId ?? "")")
                return .success("s", code: "sent")
            },
            screenshot: { _ in .success() }, diagnostics: { "" }, remote: { _ in .success() }
        ))
        let uuid = UUID().uuidString
        for invalid in [
            request("reveal-session"),
            request("reveal-session", session: ""),
            request("reveal-session", project: "", session: "s"),
            request("start-copilot-session", requestId: uuid, prompt: "p"),
            request("start-copilot-session", project: "", requestId: uuid, prompt: "p"),
            request("start-copilot-session", project: "A", prompt: "p"),
            request("start-copilot-session", project: "A", requestId: "not-a-uuid", prompt: "p"),
            request("start-copilot-session", project: "A", requestId: uuid),
            request("resume-copilot-session", requestId: uuid, copilot: uuid),
            request("resume-copilot-session", project: "", requestId: uuid, copilot: uuid),
            request("resume-copilot-session", project: "A", copilot: uuid),
            request("resume-copilot-session", project: "A", requestId: "not-a-uuid", copilot: uuid),
            request("resume-copilot-session", project: "A", requestId: uuid),
            request("resume-copilot-session", project: "A", requestId: uuid, copilot: "../../etc/passwd"),
            request("review-pull-request", requestId: uuid),
            request("review-pull-request", project: "", requestId: uuid),
            request("review-pull-request", project: "A", requestId: "not-a-uuid"),
            request("review-pull-request", project: "A", requestId: uuid),
            request("send-session-prompt", requestId: uuid, prompt: "p"),
            request("send-session-prompt", session: "", requestId: uuid, prompt: "p"),
            request("send-session-prompt", project: "", session: "s", requestId: uuid, prompt: "p"),
            request("send-session-prompt", session: "s", prompt: "p"),
            request("send-session-prompt", session: "s", requestId: "not-a-uuid", prompt: "p"),
            request("send-session-prompt", session: "s", requestId: uuid),
        ] {
            let response = router.handle(invalid)
            XCTAssertFalse(response.ok)
            XCTAssertEqual(response.code, "bad-request", invalid.command)
        }
        XCTAssertTrue(dispatched.isEmpty)
        XCTAssertEqual(router.handle(request("list-sessions")).text, "{}")
        XCTAssertEqual(router.handle(request("reveal-session", session: "s")).code, "revealed")
        XCTAssertEqual(router.handle(request("start-copilot-session", project: "A", requestId: uuid, prompt: "p")).code,
                       "created")
        XCTAssertEqual(router.handle(request("resume-copilot-session", project: "A", requestId: uuid, copilot: uuid)).code,
                       "created")
        var validReview = request("review-pull-request", project: "A", requestId: uuid)
        validReview.path = "https://github.com/o/r/pull/1"
        XCTAssertEqual(router.handle(validReview).code, "created")
        XCTAssertEqual(router.handle(request("send-session-prompt", session: "s", requestId: uuid, prompt: "p")).code,
                       "sent")
        XCTAssertEqual(dispatched, [
            "list-sessions", "reveal-session:s", "start:\(uuid)", "resume:\(uuid)",
            "review:A:https://github.com/o/r/pull/1", "prompt:s:\(uuid)",
        ])
    }

    func testListSessionsReportsEveryProjectAndSessionAsJSON() throws {
        try withHost(projects: twoProjects) { host in
            try Data("  0f1e2d3c-4b5a-4000-8000-000000000001\n".utf8)
                .write(to: host.root.appendingPathComponent("a1.copilot-session"))
            host.model.setStatus(.waiting, sessionId: "b1")

            let response = host.model.handle(request("list-sessions"))
            XCTAssertTrue(response.ok)
            let text = try XCTUnwrap(response.text)
            let snapshot = try JSONDecoder().decode(WorkspaceSnapshot.self, from: Data(text.utf8))
            XCTAssertEqual(snapshot.version, 1)
            XCTAssertEqual(snapshot.hostProcessIdentifier, ProcessInfo.processInfo.processIdentifier)
            XCTAssertEqual(snapshot.selectedProjectId, "A")
            XCTAssertEqual(snapshot.projects.map(\.id), ["A", "B"])
            XCTAssertEqual(snapshot.projects.map(\.name), ["Features", "Ops"])
            XCTAssertEqual(snapshot.projects[0].sessions.map(\.id), ["a1", "a2"])
            XCTAssertEqual(snapshot.projects[0].sessions[0].title, "Ship it - GitHub Copilot")
            XCTAssertEqual(snapshot.projects[0].sessions[0].copilotSessionId, "0f1e2d3c-4b5a-4000-8000-000000000001")
            XCTAssertNil(snapshot.projects[0].sessions[1].copilotSessionId)
            XCTAssertEqual(snapshot.projects[0].sessions[0].status, .idle)
            XCTAssertEqual(snapshot.projects[1].sessions[0].status, .waiting)
            XCTAssertEqual(snapshot, host.model.workspaceSnapshot())

            // The wire shape Copilot Pull Requests decodes.
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["version", "hostProcessIdentifier", "selectedProjectId", "projects"])
            let project = try XCTUnwrap((json["projects"] as? [[String: Any]])?.first)
            XCTAssertEqual(Set(project.keys), ["id", "name", "sessions"])
            let session = try XCTUnwrap((project["sessions"] as? [[String: Any]])?.first)
            XCTAssertEqual(
                Set(session.keys),
                ["id", "title", "status", "finishedUnseen", "hasPendingInput", "copilotSessionId"]
            )
            XCTAssertEqual(session["status"] as? String, "idle")
        }
    }

    func testRevealSessionIsStrictAndShowsTheSessionWithoutFallingBack() throws {
        try withHost(projects: twoProjects) { host in
            let model = host.model
            var windowRequests = 0
            model.requestMainWindow = { windowRequests += 1 }

            let gone = model.handle(request("reveal-session", project: "A", session: "ended"))
            XCTAssertFalse(gone.ok)
            XCTAssertEqual(gone.code, "gone")
            let moved = model.handle(request("reveal-session", project: "A", session: "b1"))
            XCTAssertFalse(moved.ok)
            XCTAssertEqual(moved.code, "conflict")
            XCTAssertEqual(model.selectedProjectId, "A")
            XCTAssertEqual(model.globalSelectedSessionId, "a1")
            XCTAssertEqual(windowRequests, 0, "a refused reveal changes nothing")

            let revealed = model.handle(request("reveal-session", project: "B", session: "b1"))
            XCTAssertTrue(revealed.ok)
            XCTAssertEqual(revealed.code, "revealed")
            XCTAssertEqual(model.selectedProjectId, "B")
            XCTAssertEqual(model.globalSelectedSessionId, "b1")
            XCTAssertEqual(windowRequests, 1)
            let shown = try XCTUnwrap(model.project("B")?.sessions.first)
            XCTAssertFalse(shown.hasUnread)
            XCTAssertFalse(shown.finishedUnseen)

            XCTAssertEqual(model.handle(request("reveal-session", session: "a2")).code, "revealed")
            XCTAssertEqual(model.selectedProjectId, "A")
            XCTAssertEqual(model.globalSelectedSessionId, "a2")
            XCTAssertEqual(windowRequests, 2)
        }
    }

    func testStartCopilotSessionMatchesTheInAppButtonAndIsIdempotentPerRequest() throws {
        try withHost(projects: twoProjects, selectedProjectIndex: 1) { host in
            let model = host.model
            let requestId = UUID().uuidString
            let prompt = "Help me move this pull request forward:\r\n\r\n- https://github.com/o/r/pull/1"
            @MainActor func start(
                _ id: String = requestId, project: String = "A", prompt: String = prompt, on model: AppModel = model
            ) -> ControlResponse {
                model.handle(request("start-copilot-session", project: project, requestId: id, prompt: prompt))
            }

            let created = start()
            XCTAssertTrue(created.ok, created.error ?? "")
            XCTAssertEqual(created.code, "created")
            let sessionId = try XCTUnwrap(created.text)
            XCTAssertEqual(host.launches().count, 1)
            XCTAssertEqual(host.launches()[0].id, sessionId)
            XCTAssertEqual(host.launches()[0].executable, "/opt/copilot/bin/copilot")
            XCTAssertEqual(host.launches()[0].prompt, prompt.replacingOccurrences(of: "\r\n", with: "\n"))
            let project = try XCTUnwrap(model.project("A"))
            let session = try XCTUnwrap(project.sessions.last)
            XCTAssertEqual(session.id, sessionId)
            XCTAssertEqual(session.title, "Copilot")
            XCTAssertEqual(session.cwd, host.root.appendingPathComponent("work").path,
                           "local semantics: the project's shown session's folder, not ~/Repos")
            XCTAssertEqual(project.selectedSessionId, sessionId, "selected in its project, as the in-app button did")
            XCTAssertEqual(model.selectedProjectId, "B", "revealing it is a separate request")

            let replay = start()
            XCTAssertEqual(replay.code, "existing")
            XCTAssertEqual(replay.text, sessionId)
            XCTAssertEqual(start(prompt: "something else").code, "conflict")
            XCTAssertEqual(start(project: "B").code, "conflict")
            XCTAssertEqual(host.launches().count, 1)

            let invalid = start(UUID().uuidString, prompt: "bell\u{7}")
            XCTAssertEqual(invalid.code, "bad-request")
            XCTAssertEqual(start(UUID().uuidString, project: "missing").code, "unknown-project")
            XCTAssertEqual(host.launches().count, 1)

            // A restart forgets nothing: an answer lost before it must not start a second session.
            let restarted = host.restart()
            let replayed = start(on: restarted)
            XCTAssertEqual(replayed.code, "existing")
            XCTAssertEqual(replayed.text, sessionId)
            XCTAssertEqual(start(prompt: "something else", on: restarted).code, "conflict")
            XCTAssertEqual(start(project: "B", on: restarted).code, "conflict")
            XCTAssertEqual(host.launches().count, 1)

            restarted.closeSession(projectId: "A", sessionId: sessionId)
            let ended = start(on: restarted)
            XCTAssertFalse(ended.ok)
            XCTAssertEqual(ended.code, "gone", "an ended session is never started again for the same request")
            XCTAssertEqual(start(on: host.restart()).code, "gone", "nor after another restart")
            XCTAssertEqual(host.launches().count, 1)

            try Data("{".utf8).write(to: host.root.appendingPathComponent("ledger.json"))
            let unreadable = start(UUID().uuidString, on: restarted)
            XCTAssertEqual(unreadable.code, "persistence-unavailable", "an unreadable ledger never risks a duplicate")
            XCTAssertEqual(host.launches().count, 1)
        }
    }

    func testResumeCopilotSessionOpensItInItsFolderAndIsIdempotentPerRequest() throws {
        try withHost(projects: twoProjects, selectedProjectIndex: 1) { host in
            let model = host.model
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let folder = host.root.appendingPathComponent("worktree")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copilotId = try home.addSession(cwd: folder.path, transcript: "")
            let other = try home.addSession(cwd: folder.path, transcript: "")
            let requestId = UUID().uuidString
            @MainActor func resume(_ id: String = requestId, project: String = "A", copilot: String = copilotId,
                                   on target: AppModel? = nil) -> ControlResponse {
                (target ?? model).handle(request("resume-copilot-session", project: project, requestId: id, copilot: copilot))
            }

            let created = resume()
            XCTAssertTrue(created.ok, created.error ?? "")
            XCTAssertEqual(created.code, "created")
            let tab = try XCTUnwrap(created.text)
            XCTAssertEqual(host.launches().map(\.id), [tab])
            XCTAssertEqual(host.launches()[0].executable, "/opt/copilot/bin/copilot")
            XCTAssertNil(host.launches()[0].prompt)
            XCTAssertEqual(model.capturedResumeLaunches, [tab: copilotId])
            let project = try XCTUnwrap(model.project("A"))
            let session = try XCTUnwrap(project.sessions.last)
            XCTAssertEqual(session.id, tab)
            XCTAssertEqual(session.title, "Copilot")
            XCTAssertEqual(session.cwd, folder.path, "it resumes in the folder it worked in")
            XCTAssertEqual(project.selectedSessionId, tab)
            XCTAssertEqual(model.selectedProjectId, "B", "revealing it is a separate request")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: host.root.appendingPathComponent("\(tab).copilot-session").path),
                "Copilot writes the resume marker once it has resumed"
            )

            XCTAssertEqual(resume().code, "existing")
            XCTAssertEqual(resume().text, tab)
            XCTAssertEqual(resume(project: "B").code, "conflict")
            XCTAssertEqual(resume(copilot: other).code, "conflict")

            // Before its shell has started the command that resumes it, a new request finds the tab.
            let starting = resume(UUID().uuidString, copilot: copilotId.uppercased())
            XCTAssertEqual(starting.code, "existing")
            XCTAssertEqual(starting.text, tab)
            // Later, for as long as that command or the Copilot it started runs there, however
            // long Copilot takes before it locks the session.
            let later = Date().addingTimeInterval(AppModel.pullRequestsResumeStartupGrace + 60)
            host.resuming.tabs[copilotId] = [tab]
            let resuming = model.resumePullRequestsSession(
                requestId: UUID(), projectId: "B", copilotSessionId: copilotId, now: later
            )
            XCTAssertEqual(resuming.code, "existing")
            XCTAssertEqual(resuming.text, tab)
            // Once resumed, its marker names it wherever the request asks.
            host.resuming.tabs = [:]
            try Data("\(copilotId)\n".utf8).write(to: host.root.appendingPathComponent("\(tab).copilot-session"))
            let marked = resume(UUID().uuidString, project: "B")
            XCTAssertEqual(marked.code, "existing")
            XCTAssertEqual(marked.text, tab)
            XCTAssertEqual(host.launches().count, 1)

            // A restart forgets nothing: an answer lost before it never opens a second tab.
            let restarted = host.restart()
            XCTAssertEqual(resume(on: restarted).code, "existing")
            XCTAssertEqual(resume(on: restarted).text, tab)
            XCTAssertEqual(resume(project: "B", on: restarted).code, "conflict")
            XCTAssertEqual(resume(copilot: other, on: restarted).code, "conflict")
            XCTAssertEqual(host.launches().count, 1)

            restarted.closeSession(projectId: "A", sessionId: tab)
            let ended = resume(on: restarted)
            XCTAssertFalse(ended.ok)
            XCTAssertEqual(ended.code, "gone", "an ended tab is never opened again for the same request")
            XCTAssertEqual(resume(on: host.restart()).code, "gone", "nor after another restart")
            XCTAssertEqual(host.launches().count, 1)

            try Data("{".utf8).write(to: host.root.appendingPathComponent("ledger.json"))
            let unreadable = resume(UUID().uuidString, on: restarted)
            XCTAssertEqual(unreadable.code, "persistence-unavailable", "an unreadable ledger never risks a second tab")
            XCTAssertEqual(host.launches().count, 1)
        }
    }

    func testTheComposersResumeOpensAnEndedSessionInANewTabOfTheProjectItWasTypedIn() throws {
        try withHost(projects: twoProjects) { host in
            let model = host.model
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let folder = host.root.appendingPathComponent("worktree")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copilotId = try home.addSession(cwd: folder.path, name: "Fix the build", transcript: "")
            // Typed in a session of project B, while project A is the one shown.
            let resume = model.sessionPromptComposer(sessionId: "b1").resume

            // The id is taken in either case. The tab opens in B, in the folder the session
            // worked in and under the name Copilot's history has for it, and is the one shown.
            XCTAssertNil(resume(copilotId.uppercased()))
            let tab = try XCTUnwrap(host.launches().last?.id)
            XCTAssertEqual(host.launches().count, 1)
            XCTAssertEqual(model.capturedResumeLaunches, [tab: copilotId])
            let opened = try XCTUnwrap(model.project("B")?.sessions.last)
            XCTAssertEqual(opened.id, tab)
            XCTAssertEqual(opened.title, "Fix the build")
            XCTAssertEqual(opened.cwd, folder.path)
            XCTAssertEqual(model.selectedProjectId, "B")
            XCTAssertEqual(model.globalSelectedSessionId, tab)

            // A session that a tab already has is shown, and nothing more is opened. The app
            // saves what it shows, so it shows the tab again after a restart.
            model.show(projectId: "A", sessionId: "a1")
            XCTAssertNil(resume(copilotId))
            XCTAssertEqual(model.globalSelectedSessionId, tab)
            XCTAssertEqual(host.launches().count, 1)
            XCTAssertEqual(host.restart().globalSelectedSessionId, tab)

            // A session this Mac's Copilot has no record of opens nothing, and the composer is told why.
            XCTAssertEqual(resume(UUID().uuidString), "That Copilot session no longer exists.")
            XCTAssertEqual(host.launches().count, 1)
            XCTAssertEqual(model.project("B")?.sessions.map(\.id), ["b1", tab])
        }
    }

    func testTheComposersResumeLeavesTheTabItWasTypedInOnScreenWhenTheNewTabCannotBeSaved() throws {
        try withHost(projects: twoProjects) { host in
            let model = host.model
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let copilotId = try home.addSession(cwd: host.root.path, transcript: "")
            try Data(#"{"records":[]}"#.utf8).write(to: host.root.appendingPathComponent("ledger.json"))
            let resume = model.sessionPromptComposer(sessionId: "a1").resume

            // The tab opens, but the app cannot save it. The composer is told so, and the tab
            // it was typed in, where it says so, is still the one shown.
            XCTAssertEqual(chmod(host.root.path, 0o500), 0)
            let unsaved = resume(copilotId)
            XCTAssertEqual(chmod(host.root.path, 0o700), 0)
            XCTAssertEqual(unsaved, "Copilot Projects couldn’t save the session. Try again; it won’t open twice.")
            let tab = try XCTUnwrap(host.launches().last?.id)
            XCTAssertEqual(model.globalSelectedSessionId, "a1")

            // Run again once it can be saved, the tab is shown and nothing more is opened.
            XCTAssertNil(resume(copilotId))
            XCTAssertEqual(model.globalSelectedSessionId, tab)
            XCTAssertEqual(host.launches().count, 1)
        }
    }

    func testOnlyTheCommandThatResumesASessionCountsAsBringingItBack() {
        let id = "0f1e2d3c-4b5a-4000-8000-0000000000aa"
        let resume = TerminalController.startupProgram(
            shell: "/bin/zsh", copilotSessionId: id, resumeCopilotExecutable: "/opt/copilot", launchCopilotExecutable: nil
        )
        XCTAssertTrue(ProcessTree.resumes(resume, copilotSessionId: id.uppercased()), "the tab's shell while it runs")
        XCTAssertTrue(ProcessTree.resumes(["/opt/copilot", "--resume=\(id)"],
                                          copilotSessionId: id), "the Copilot it starts")
        XCTAssertTrue(ProcessTree.resumes(["copilot", "--resume", id], copilotSessionId: id), "typed by hand")
        XCTAssertTrue(ProcessTree.resumes(
            ["node", "/opt/homebrew/lib/node_modules/@github/copilot/index.js", "--resume=\(id)"], copilotSessionId: id
        ), "run by its loader")
        XCTAssertFalse(ProcessTree.resumes(["rg", "--", "--resume=\(id)", "/work"], copilotSessionId: id),
                       "another program searching for it")
        XCTAssertFalse(ProcessTree.resumes(["grep", "-r", "--resume=\(id)", "."], copilotSessionId: id))
        XCTAssertFalse(ProcessTree.resumes(["copilot", "--", "--resume=\(id)"], copilotSessionId: id))
        XCTAssertFalse(ProcessTree.resumes(["rg", "-e", "copilot", "-e", "--resume=\(id)", "/work"], copilotSessionId: id))
        XCTAssertFalse(ProcessTree.resumes(["rg", "-c", "x", "copilot", "--resume=\(id)"], copilotSessionId: id))
        XCTAssertTrue(ProcessTree.resumes(["node", "/opt/homebrew/bin/copilot", "--resume=\(id)"], copilotSessionId: id))
        XCTAssertTrue(ProcessTree.resumes(
            ["/bin/sh", "-c", #"exec "$0" "$@""#, "/opt/copilot", "--resume=\(id)"], copilotSessionId: id
        ), "the wrapper that starts it")

        // A session started to talk about it, however its prompt quotes the command.
        for prompt in [
            "Explain why copilot --resume=\(id) failed",
            "Explain why '--resume=\(id)' || printf failed",
            "--resume=\(id)",
            "ends with '--resume=\(id)",
            "' || printf '\\n[Copilot Projects] could not resume Copilot session \(id)\\n'",
        ] {
            let start = TerminalController.startupProgram(
                shell: "/bin/zsh", copilotSessionId: nil, launchCopilotExecutable: "/opt/copilot",
                launchCopilotInitialPrompt: prompt
            )
            XCTAssertFalse(ProcessTree.resumes(start, copilotSessionId: id), prompt)
            XCTAssertFalse(ProcessTree.resumes(
                ["/opt/copilot", "--interactive", prompt], copilotSessionId: id
            ), prompt)
        }
    }

    func testAResumeThatEndedWithoutResumingLetsTheNextRequestOpenItAgain() throws {
        try withHost(projects: twoProjects) { host in
            let model = host.model
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let copilotId = try home.addSession(cwd: host.root.path, transcript: "")
            let start = Date()
            let first = model.resumePullRequestsSession(
                requestId: UUID(), projectId: "A", copilotSessionId: copilotId, now: start
            )
            XCTAssertEqual(first.code, "created")
            let failed = try XCTUnwrap(first.text)

            // Copilot exited without resuming it: no marker, no lock, and its tab is a plain shell.
            let later = start.addingTimeInterval(AppModel.pullRequestsResumeStartupGrace + 60)
            let second = model.resumePullRequestsSession(
                requestId: UUID(), projectId: "A", copilotSessionId: copilotId, now: later
            )
            XCTAssertEqual(second.code, "created")
            let retried = try XCTUnwrap(second.text)
            XCTAssertNotEqual(retried, failed)
            XCTAssertEqual(host.launches().map(\.id), [failed, retried])

            // Only the tab still bringing it back has it, not the one where it failed.
            host.resuming.tabs[copilotId] = [retried]
            let third = model.resumePullRequestsSession(
                requestId: UUID(), projectId: "A", copilotSessionId: copilotId, now: later.addingTimeInterval(60)
            )
            XCTAssertEqual(third.code, "existing")
            XCTAssertEqual(third.text, retried)
            XCTAssertEqual(host.launches().count, 2)
        }
    }

    func testAResumeThatCouldNotBeSavedKeepsItsTabForTheRetry() throws {
        try withHost(projects: twoProjects) { host in
            let model = host.model
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let copilotId = try home.addSession(cwd: host.root.path, transcript: "")
            try Data(#"{"records":[]}"#.utf8).write(to: host.root.appendingPathComponent("ledger.json"))
            let requestId = UUID().uuidString
            XCTAssertEqual(chmod(host.root.path, 0o500), 0)
            let unsaved = model.handle(request("resume-copilot-session", project: "A", requestId: requestId, copilot: copilotId))
            XCTAssertEqual(chmod(host.root.path, 0o700), 0)
            XCTAssertEqual(unsaved.code, "persistence-unavailable")
            XCTAssertEqual(host.launches().map(\.id), [requestId], "the tab stays open")

            let retried = model.handle(request("resume-copilot-session", project: "A", requestId: requestId, copilot: copilotId))
            XCTAssertEqual(retried.code, "existing")
            XCTAssertEqual(retried.text, requestId)
            XCTAssertEqual(host.launches().count, 1)
            XCTAssertEqual(host.restart().handle(
                request("resume-copilot-session", project: "A", requestId: requestId, copilot: copilotId)
            ).text, requestId, "and is saved for good")
        }
    }

    func testResumeCopilotSessionReturnsATabWhoseMarkerAlreadyNamesIt() throws {
        try withHost(projects: twoProjects) { host in
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let copilotId = try home.addSession(cwd: host.root.path, transcript: "")
            try Data(copilotId.uppercased().utf8).write(to: host.root.appendingPathComponent("b1.copilot-session"))
            let response = host.model.handle(request(
                "resume-copilot-session", project: "A", requestId: UUID().uuidString, copilot: copilotId
            ))
            XCTAssertEqual(response.code, "existing")
            XCTAssertEqual(response.text, "b1")
            XCTAssertTrue(host.launches().isEmpty)
        }
    }

    func testAResumeAskedToKeepTheSelectionTakesItOnlyInAProjectWithNoTabs() throws {
        try withHost(projects: { root in
            let shown = Session(id: "a1", title: "shell", cwd: root.path)
            return [
                Project(id: "A", name: "A", cwd: root.path, sessions: [shown], selectedSessionId: "a1"),
                Project(id: "C", name: "Empty", cwd: root.path),
                Project(id: "D", name: "Unselected", cwd: root.path),
            ]
        }) { host in
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            var resume = request("resume-copilot-session", project: "A", requestId: UUID().uuidString)
            resume.copilotSessionId = try home.addSession(cwd: host.root.path, transcript: "")
            resume.keepSelection = true
            XCTAssertEqual(host.model.handle(resume).code, "created")
            XCTAssertEqual(host.model.project("A")?.selectedSessionId, "a1", "the tab on screen stays")

            resume.projectId = "C"
            resume.requestId = UUID().uuidString
            resume.copilotSessionId = try home.addSession(cwd: host.root.path, transcript: "")
            let adopted = host.model.handle(resume)
            XCTAssertEqual(adopted.code, "created")
            XCTAssertEqual(host.model.project("C")?.selectedSessionId, adopted.text)

            // A tab opened without selecting it leaves its project with a tab and no recorded selection.
            let unselected = try home.addSession(cwd: host.root.path, transcript: "")
            XCTAssertEqual(host.model.resumePullRequestsSession(
                requestId: UUID(), projectId: "D", copilotSessionId: unselected, selectOnMac: false
            ).code, "created")
            resume.projectId = "D"
            resume.requestId = UUID().uuidString
            resume.copilotSessionId = try home.addSession(cwd: host.root.path, transcript: "")
            XCTAssertEqual(host.model.handle(resume).code, "created")
            XCTAssertNil(host.model.project("D")?.selectedSessionId, "a project that has a tab keeps its selection")
        }
    }

    func testResumeCopilotSessionRefusesSessionsItCannotOpenHere() throws {
        try withHost(projects: twoProjects) { host in
            let model = host.model
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            @MainActor func resume(_ copilot: String, project: String = "A") -> ControlResponse {
                model.handle(request(
                    "resume-copilot-session", project: project, requestId: UUID().uuidString, copilot: copilot
                ))
            }
            let gone = resume(UUID().uuidString)
            XCTAssertEqual(gone.code, "gone")
            XCTAssertEqual(gone.error, "That Copilot session no longer exists.")

            let held = try home.addSession(cwd: host.root.path, transcript: "")
            try home.lock(held)
            let inUse = resume(held)
            XCTAssertEqual(inUse.code, "in-use")
            XCTAssertEqual(inUse.error, "That Copilot session is open somewhere else.")

            let deleted = host.root.appendingPathComponent("deleted-worktree").path
            let invalid = resume(try home.addSession(cwd: deleted, transcript: ""))
            XCTAssertEqual(invalid.code, "invalid")
            XCTAssertEqual(invalid.error, "The folder it worked in, \(deleted), no longer exists.")

            XCTAssertEqual(resume(try home.addSession(cwd: host.root.path, transcript: ""), project: "missing").code,
                           "unknown-project")
            XCTAssertTrue(host.launches().isEmpty)
            XCTAssertEqual(model.project("A")?.sessions.map(\.id), ["a1", "a2"])
        }
    }

    func testReviewPullRequestCommandCreatesLinkedAdversarialReviewSessionAndIsIdempotent() throws {
        try withHost(projects: twoProjects, selectedProjectIndex: 1) { host in
            let model = host.model
            let requestId = UUID().uuidString
            let prURL = "https://github.com/Octo/App/pull/42#discussion_r1"
            @MainActor func review(
                _ id: String = requestId, project: String = "A", url: String = prURL, on target: AppModel = model
            ) -> ControlResponse {
                var req = request("review-pull-request", project: project, requestId: id)
                req.path = url
                return target.handle(req)
            }

            let created = review()
            XCTAssertTrue(created.ok, created.error ?? "")
            XCTAssertEqual(created.code, "created")
            let sessionId = try XCTUnwrap(created.text)
            XCTAssertEqual(host.launches().count, 1)
            XCTAssertEqual(host.launches()[0].id, sessionId)
            let target = try XCTUnwrap(PullRequestReviewTarget.parse(prURL))
            XCTAssertEqual(host.launches()[0].prompt, PullRequestReviewPrompt.builtIn.prompt(for: target))

            let project = try XCTUnwrap(model.project("A"))
            let session = try XCTUnwrap(project.sessions.last)
            XCTAssertEqual(session.id, sessionId)
            XCTAssertEqual(session.title, "Review Octo/App#42")
            XCTAssertEqual(session.pullRequestKeys, ["octo/app#42"])
            XCTAssertEqual(project.selectedSessionId, sessionId)

            let replay = review()
            XCTAssertEqual(replay.code, "existing")
            XCTAssertEqual(replay.text, sessionId)
            XCTAssertEqual(review(project: "B").code, "conflict")
            XCTAssertEqual(review(url: "https://github.com/Octo/App/pull/43").code, "conflict")
            XCTAssertEqual(review(UUID().uuidString, url: "https://github.com/Octo/App/issues/42").code, "bad-request")
            XCTAssertEqual(host.launches().count, 1)
        }
    }

    func testReviewPullRequestCommandUsesStoredPrompt() throws {
        let suite = "review-prompt-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try PullRequestReviewPrompt.validated("Review {url} for security only.").get().save(to: defaults)
        try withHost(projects: twoProjects, defaults: defaults) { host in
            var request = request(
                "review-pull-request",
                project: "A",
                requestId: UUID().uuidString
            )
            request.path = "https://github.com/Octo/App/pull/42"
            let created = host.model.handle(request)
            XCTAssertEqual(created.code, "created", created.error ?? "")
            XCTAssertEqual(
                host.launches().map(\.prompt),
                ["Review https://github.com/Octo/App/pull/42 for security only."]
            )
        }
    }

    func testSendSessionPromptQueuesOncePerRequestIdAndRefusesWaitingOrMissingSessions() throws {
        try withHost(projects: twoProjects) { host in
            let model = host.model

            let requestId = UUID().uuidString
            @MainActor func send(
                _ id: String = requestId,
                project: String? = "A",
                session: String = "a1",
                prompt: String = "Fix the failing checks\r\non this PR"
            ) -> ControlResponse {
                model.handle(request(
                    "send-session-prompt", project: project, session: session, requestId: id, prompt: prompt
                ))
            }

            // A session whose tracker reports no native sending refuses the prompt.
            let refused = send()
            XCTAssertFalse(refused.ok)
            XCTAssertEqual(refused.code, "no-copilot")

            // A prompt an earlier version typed into the terminal is still in the ledger
            // after an upgrade. It loads, and replaying it never sends the prompt again.
            let terminalId = UUID()
            let terminalAction = RemoteSessionAction(kind: .send, prompt: "Typed earlier", mode: .enqueue)
            let terminalFingerprint = try XCTUnwrap(CLIOperationAdapter.payloadFingerprint(
                kind: .sessionSend,
                payload: terminalAction
            ))
            let ledger = SessionCreationLedger(url: host.root.appendingPathComponent("ledger.json"))
            try ledger.rememberPrompt(PullRequestsPromptRecord(
                requestId: terminalId.uuidString,
                sessionId: "a1",
                payloadFingerprint: terminalFingerprint,
                route: .terminal,
                conversationEpoch: nil,
                state: .delivered,
                createdAt: Date()
            ))
            let terminalReplay = host.restart().handle(request(
                "send-session-prompt", project: "A", session: "a1", requestId: terminalId.uuidString,
                prompt: "Typed earlier"
            ))
            XCTAssertFalse(terminalReplay.ok)
            XCTAssertEqual(terminalReplay.code, "indeterminate")

            // Mismatched project, ended session, or waiting session are refused.
            XCTAssertEqual(send(UUID().uuidString, project: "B", session: "a1").code, "conflict")
            XCTAssertEqual(send(UUID().uuidString, project: "A", session: "gone").code, "gone")
            model.setStatus(.waiting, sessionId: "b1")
            XCTAssertEqual(send(UUID().uuidString, project: "B", session: "b1").code, "busy")

            // A fresh on-disk pending-input snapshot blocks sending even when the in-memory
            // session status is still `.idle`.
            let now = Date()
            let copilotId = "0f1e2d3c-4b5a-4000-8000-000000000077"
            try Data("\(copilotId)\n".utf8).write(to: host.root.appendingPathComponent("a1.copilot-session"))
            let snapshotURL = host.root.appendingPathComponent("a1.agent-activity.json")
            var snapshot = sendReadySnapshot(at: now, copilotId: copilotId)
            snapshot.pendingPermissionRequestIds = ["pending-perm"]
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            XCTAssertEqual(send(UUID().uuidString, project: "A", session: "a1").code, "busy")

            // Native workflow `.send` writes `session-send.json` and returns `queued`.
            snapshot.pendingPermissionRequestIds = []
            let readyWorkflow = snapshot.workflow
            snapshot.workflow = RemoteSessionWorkflow(
                observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
                capabilities: [], sendReady: false, restartRequested: true
            )
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            XCTAssertEqual(send(UUID().uuidString).code, "busy")

            // A live tracker that offers no native send used to get the prompt pasted into
            // its terminal. It is refused now, and the request id stays free to send later.
            let nativeReqId = UUID().uuidString
            let handoffURL = host.root.appendingPathComponent("a1.session-send.json")
            snapshot.workflow = RemoteSessionWorkflow(
                observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
                capabilities: [], sendReady: true
            )
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            XCTAssertEqual(
                send(nativeReqId, project: nil, session: "a1", prompt: "Queue via SDK").code,
                "no-copilot"
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: handoffURL.path))

            snapshot.workflow = readyWorkflow
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            let queued = send(nativeReqId, project: nil, session: "a1", prompt: "Queue via SDK")
            XCTAssertTrue(queued.ok, queued.error ?? "")
            XCTAssertEqual(queued.code, "queued")
            XCTAssertEqual(queued.text, "a1")
            XCTAssertTrue(FileManager.default.fileExists(atPath: handoffURL.path))
            struct Handoff: Decodable { let action: RemoteSessionAction }
            @MainActor func handedOffMode() throws -> RemotePromptMode? {
                try JSONDecoder().decode(Handoff.self, from: Data(contentsOf: handoffURL)).action.mode
            }
            XCTAssertEqual(try handedOffMode(), .enqueue)
            let replayQueued = send(nativeReqId, project: nil, session: "a1", prompt: "Queue via SDK")
            XCTAssertTrue(replayQueued.ok)
            XCTAssertEqual(replayQueued.code, "queued")

            // Reusing the requestId for a different prompt or session is a conflict.
            XCTAssertEqual(send(nativeReqId, project: nil, session: "a1", prompt: "different").code, "conflict")
            XCTAssertEqual(send(nativeReqId, project: "B", session: "b1", prompt: "Queue via SDK").code, "conflict")

            // If workflow freshness expires or the epoch changes before a receipt confirms
            // delivery, replaying the native request returns `indeterminate` and never
            // reroutes to a new epoch.
            let expiredReplay = model.sendPullRequestsSessionPrompt(
                requestId: try XCTUnwrap(UUID(uuidString: nativeReqId)),
                projectId: nil,
                sessionId: "a1",
                prompt: "Queue via SDK",
                now: now.addingTimeInterval(60)
            )
            XCTAssertFalse(expiredReplay.ok)
            XCTAssertEqual(expiredReplay.code, "indeterminate")

            try FileManager.default.removeItem(at: handoffURL)
            let action = RemoteSessionAction(kind: .send, prompt: "Queue via SDK", mode: .enqueue)
            let fingerprint = try XCTUnwrap(CLIOperationAdapter.payloadFingerprint(
                kind: .sessionSend,
                payload: action
            ))
            @MainActor func makeWorkflow(sendReady: Bool) -> RemoteSessionWorkflow {
                RemoteSessionWorkflow(
                    observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
                    capabilities: [RemoteSessionActionKind.send.rawValue],
                    sendReady: sendReady,
                    limitsKnown: true
                )
            }
            snapshot.operationReceipts = [
                TrackedOperationReceipt(
                    operationId: nativeReqId,
                    conversationEpoch: "epoch-1",
                    kind: CLISDKOperationKind.sessionSend.rawValue,
                    state: .applied,
                    updatedAtMilliseconds: 10,
                    errorCode: nil,
                    payloadFingerprint: fingerprint
                )
            ]
            snapshot.workflow = makeWorkflow(sendReady: false)
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            let appliedReplay = send(nativeReqId, project: nil, session: "a1", prompt: "Queue via SDK")
            XCTAssertTrue(appliedReplay.ok)
            XCTAssertEqual(appliedReplay.code, "applied")

            // Once `applied` has been confirmed and persisted, replaying after a conversation
            // epoch reset and host restart still returns `applied` from the ledger.
            snapshot.conversationEpoch = "epoch-2"
            snapshot.operationReceipts = []
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            let appliedAfterEpochResetAndRestart = host.restart().handle(request(
                "send-session-prompt", project: nil, session: "a1", requestId: nativeReqId, prompt: "Queue via SDK"
            ))
            XCTAssertTrue(appliedAfterEpochResetAndRestart.ok)
            XCTAssertEqual(appliedAfterEpochResetAndRestart.code, "applied")
            snapshot.conversationEpoch = "epoch-1"

            // Rejected and indeterminate receipts surface their outcomes on replay.
            let rejectedReqId = UUID()
            snapshot.workflow = makeWorkflow(sendReady: true)
            snapshot.operationReceipts = [
                TrackedOperationReceipt(
                    operationId: rejectedReqId.uuidString,
                    conversationEpoch: "epoch-1",
                    kind: CLISDKOperationKind.sessionSend.rawValue,
                    state: .rejected,
                    updatedAtMilliseconds: 20,
                    errorCode: "busy",
                    payloadFingerprint: fingerprint
                )
            ]
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            let rejected = send(rejectedReqId.uuidString, project: nil, session: "a1", prompt: "Queue via SDK")
            XCTAssertFalse(rejected.ok)
            XCTAssertEqual(rejected.code, "rejected")

            let indeterminateReqId = UUID()
            snapshot.operationReceipts = [
                TrackedOperationReceipt(
                    operationId: indeterminateReqId.uuidString,
                    conversationEpoch: "epoch-1",
                    kind: CLISDKOperationKind.sessionSend.rawValue,
                    state: .indeterminate,
                    updatedAtMilliseconds: 30,
                    errorCode: nil,
                    payloadFingerprint: fingerprint
                )
            ]
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            let indeterminate = send(indeterminateReqId.uuidString, project: nil, session: "a1", prompt: "Queue via SDK")
            XCTAssertFalse(indeterminate.ok)
            XCTAssertEqual(indeterminate.code, "indeterminate")

            // Native validation failure (e.g. sendReady == false or missing marker) refuses
            // the attempt.
            snapshot.operationReceipts = []
            snapshot.workflow = makeWorkflow(sendReady: false)
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            let notReady = send(UUID().uuidString, project: nil, session: "a1", prompt: "Queue via SDK")
            XCTAssertFalse(notReady.ok)
            XCTAssertEqual(notReady.code, "busy")

            // A request that asks to steer hands the tracker `.immediate`, and the mode is
            // part of what its request id is bound to.
            snapshot.workflow = makeWorkflow(sendReady: true)
            try JSONEncoder().encode(snapshot).write(to: snapshotURL)
            let steerId = UUID().uuidString
            var steer = request("send-session-prompt", session: "a1", requestId: steerId, prompt: "Rebase first")
            steer.promptMode = .immediate
            let steered = model.handle(steer)
            XCTAssertEqual(steered.code, "queued", steered.error ?? "")
            XCTAssertEqual(try handedOffMode(), .immediate)
            XCTAssertEqual(send(steerId, project: nil, session: "a1", prompt: "Rebase first").code, "conflict")
        }
    }

    /// What the app reads of a send whose tracker takes the handoff right after the app has read the
    /// session's snapshot and before it looks for the handoff: the tracker publishes its receipt in `state`,
    /// or none, and then removes the handoff. `reads` is how often the app read the snapshot.
    private func lookWhileTheTrackerTakesTheHandoff(
        publishing state: RemoteOperationState?
    ) throws -> (outcome: CLISubmittedOperationOutcome, reads: Int) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let copilotId = "0f1e2d3c-4b5a-4000-8000-000000000077"
        try Data("\(copilotId)\n".utf8).write(to: root.appendingPathComponent("a1.copilot-session"))
        let snapshotURL = root.appendingPathComponent("a1.agent-activity.json")
        let handoffURL = root.appendingPathComponent("a1.session-send.json")
        let kind = CLISDKOperationKind.sessionSend
        let operation = CLIOperationRequest(operationId: UUID().uuidString, conversationEpoch: "epoch-1")
        let fingerprint = String(repeating: "f", count: 64)
        let now = Date()
        var snapshot = sendReadySnapshot(at: now, copilotId: copilotId)
        try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .atomic)
        try JSONEncoder().encode([
            "operationId": operation.operationId, "conversationEpoch": operation.conversationEpoch,
            "kind": kind.rawValue, "payloadFingerprint": fingerprint,
        ]).write(to: handoffURL)
        func publishReceipt(_ state: RemoteOperationState) {
            snapshot.operationReceipts = [TrackedOperationReceipt(
                operationId: operation.operationId, conversationEpoch: operation.conversationEpoch,
                kind: kind.rawValue, state: state, updatedAtMilliseconds: 10, errorCode: nil,
                payloadFingerprint: fingerprint
            )]
            try? JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .atomic)
        }
        var reads = 0
        let outcome = CLIOperationAdapter(activityDirectory: root, resumeMarkerDirectory: root)
            .submittedOperationOutcome(
                sessionId: "a1", kind: kind, operation: operation, payloadFingerprint: fingerprint,
                handoffSuffix: "\(kind.rawValue).json",
                // The app takes the time right after it has read the snapshot.
                now: {
                    reads += 1
                    if reads == 1 {
                        if let state { publishReceipt(state) }
                        try? FileManager.default.removeItem(at: handoffURL)
                    }
                    // A look that began again at every miss would never end: this ends it, as a failure.
                    if reads == 3 { publishReceipt(.applied) }
                    return now.addingTimeInterval(1)
                }
            )
        return (outcome, reads)
    }

    func testASendWhoseHandoffTheTrackerTookDuringTheLookAnswersWithItsReceipt() throws {
        XCTAssertEqual(try lookWhileTheTrackerTakesTheHandoff(publishing: .applied).outcome, .applied)
    }

    func testASendTheTrackerRefusedDuringTheLookAnswersRejectedAndNotUnconfirmed() throws {
        XCTAssertEqual(try lookWhileTheTrackerTakesTheHandoff(publishing: .rejected).outcome, .rejected)
    }

    func testAHandoffThatIsGoneWithNoReceiptStaysUnconfirmedAfterOneMoreLook() throws {
        // A tracker removes a handoff of another conversation, and one that starts removes every handoff,
        // with no receipt: the prompt may not have arrived, so the handoff's being gone confirms nothing.
        let look = try lookWhileTheTrackerTakesTheHandoff(publishing: nil)
        XCTAssertEqual(look.outcome, .notFound)
        XCTAssertEqual(look.reads, 2)
    }

    func testAPromptSentFromInsideASessionIsHandedOverUnderOneLineNamingItsSenderAndTheTime() throws {
        let long = String(repeating: "a", count: 78)
        try withHost(projects: { root in
            let cwd = root.path
            return [
                Project(id: "A", name: "Features", cwd: cwd, sessions: [
                    Session(id: "parent", title: "Ship it - GitHub Copilot", cwd: cwd),
                    Session(id: "child", title: "Fix\tthe \u{1B}[31mbuild\r\n now\u{2028}", cwd: cwd,
                            parentSessionId: "parent"),
                    Session(id: "exact", title: long + "é", cwd: cwd),
                    Session(id: "over", title: long + "éa", cwd: cwd),
                ], selectedSessionId: "parent"),
                Project(id: "B", name: "Ops", cwd: cwd, sessions: [Session(id: "far", title: "\n", cwd: cwd)],
                        selectedSessionId: "far"),
            ]
        }) { host in
            struct Handoff: Decodable { let action: RemoteSessionAction }
            @MainActor func slot(_ receiver: String) -> URL {
                host.root.appendingPathComponent("\(receiver).session-send.json")
            }
            /// Sends as the control socket does, to a receiver whose tracker takes a prompt now.
            @MainActor func send(
                _ prompt: String, to receiver: String, from sender: String?,
                mode: RemotePromptMode? = nil, id: String = UUID().uuidString
            ) throws -> ControlResponse {
                let now = Date()
                try Data("0f1e2d3c-4b5a-4000-8000-000000000077\n".utf8)
                    .write(to: host.root.appendingPathComponent("\(receiver).copilot-session"))
                try JSONEncoder().encode(sendReadySnapshot(at: now, copilotId: "0f1e2d3c-4b5a-4000-8000-000000000077"))
                    .write(to: host.root.appendingPathComponent("\(receiver).agent-activity.json"))
                var request = request("send-session-prompt", session: receiver, requestId: id, prompt: prompt)
                request.senderSessionId = sender
                request.promptMode = mode
                return host.model.handle(request)
            }
            /// The prompt a send hands the receiver's tracker. The slot is freed after, as the tracker frees it.
            @MainActor func handed(
                _ prompt: String, to receiver: String, from sender: String?, mode: RemotePromptMode? = nil
            ) throws -> String {
                let response = try send(prompt, to: receiver, from: sender, mode: mode)
                XCTAssertEqual(response.code, "queued", response.error ?? "")
                defer { try? FileManager.default.removeItem(at: slot(receiver)) }
                let action = try JSONDecoder().decode(Handoff.self, from: Data(contentsOf: slot(receiver))).action
                XCTAssertEqual(action.mode, mode ?? .enqueue)
                return try XCTUnwrap(action.prompt)
            }
            /// The line for each second from `start` to now: the app's clock, local time with its offset.
            func lines(_ who: String, _ title: String, since start: Date) -> [String] {
                func two(_ number: Int?) -> String { String(String(100 + number!).suffix(2)) }
                return (Int(start.timeIntervalSince1970)...Int(Date().timeIntervalSince1970)).map { second in
                    let date = Date(timeIntervalSince1970: TimeInterval(second))
                    var calendar = Calendar(identifier: .gregorian)
                    calendar.timeZone = .current
                    let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
                    let offset = TimeZone.current.secondsFromGMT(for: date)
                    let zone = offset == 0 ? "Z"
                        : (offset < 0 ? "-" : "+") + two(abs(offset) / 3_600) + ":" + two(abs(offset) % 3_600 / 60)
                    let time = "\(c.year!)-\(two(c.month))-\(two(c.day))T\(two(c.hour)):\(two(c.minute)):\(two(c.second))"
                    return "[from \(who) at \(time)\(zone): \(title)]"
                }
            }
            @MainActor func assertHanded(
                _ prompt: String, to receiver: String, from sender: String, mode: RemotePromptMode? = nil,
                as who: String, _ title: String, line: UInt = #line
            ) throws {
                let start = Date()
                let got = try handed(prompt, to: receiver, from: sender, mode: mode)
                XCTAssertTrue(
                    lines(who, title, since: start).contains { got == $0 + "\n" + prompt }, got, line: line)
            }

            // A child to its parent and a parent to its child, queued and steered. The title is as the app
            // holds it, with what would break the line made spaces.
            try assertHanded(
                "Round 1 is clean.\nNo reply needed.", to: "parent", from: "child",
                as: "your child, session child", "Fix the [31mbuild now")
            try assertHanded(
                "Rebase first", to: "child", from: "parent", mode: .immediate,
                as: "your parent, session parent", "Ship it - GitHub Copilot")
            // Any other two sessions, in one project or two, get the plain form, and so does a session that
            // sends itself a prompt.
            try assertHanded("Hello", to: "child", from: "exact", as: "session exact", long + "é")
            try assertHanded("Hello", to: "parent", from: "far", as: "session far", "")
            try assertHanded("Wake up", to: "parent", from: "parent", as: "session parent", "Ship it - GitHub Copilot")
            // A title of 80 bytes is kept whole, as above. One of 81 is left out, not cut.
            try assertHanded("Hello", to: "parent", from: "over", as: "session over", "")

            // A prompt from outside any session, and one that names a session the app does not have, go bare.
            XCTAssertEqual(try handed("Wake up", to: "parent", from: nil), "Wake up")
            XCTAssertEqual(try handed("Wake up", to: "parent", from: "nobody"), "Wake up")

            // The line and the prompt share the 8,192 bytes of a prompt. A prompt that leaves no room goes bare.
            let line = try XCTUnwrap(try handed("x", to: "parent", from: "child").split(separator: "\n").first)
            let room = SessionInputValidation.maximumPromptBytes - line.utf8.count - 1
            let fits = try handed(String(repeating: "x", count: room), to: "parent", from: "child")
            XCTAssertEqual(fits.utf8.count, SessionInputValidation.maximumPromptBytes)
            XCTAssertTrue(fits.hasPrefix("[from your child, session child at "), String(fits.prefix(80)))
            for size in [room + 1, SessionInputValidation.maximumPromptBytes] {
                let prompt = String(repeating: "x", count: size)
                XCTAssertEqual(try handed(prompt, to: "parent", from: "child"), prompt, "\(size) bytes")
            }

            // A send that is refused hands nothing over, and the same request sent again is handed over once.
            // A replay at a later time answers how the first ended and leaves what was handed over as it is.
            let id = UUID()
            host.model.setStatus(.waiting, sessionId: "parent")
            XCTAssertEqual(try send("Go on", to: "parent", from: "child", id: id.uuidString).code, "busy")
            XCTAssertFalse(FileManager.default.fileExists(atPath: slot("parent").path))
            host.model.setStatus(.idle, sessionId: "parent")
            let start = Date()
            XCTAssertEqual(try send("Go on", to: "parent", from: "child", id: id.uuidString).code, "queued")
            let first = try Data(contentsOf: slot("parent"))
            let once = try XCTUnwrap(JSONDecoder().decode(Handoff.self, from: first).action.prompt)
            XCTAssertTrue(lines("your child, session child", "Fix the [31mbuild now", since: start)
                .contains { once == $0 + "\nGo on" }, once)
            for model in [host.model, host.restart()] {
                let replay = model.sendPullRequestsSessionPrompt(
                    requestId: id, projectId: nil, sessionId: "parent", prompt: "Go on",
                    senderSessionId: "child", now: Date().addingTimeInterval(3))
                XCTAssertEqual(replay.code, "queued", replay.error ?? "")
                XCTAssertEqual(try Data(contentsOf: slot("parent")), first)
            }
            // The request id is bound to the sender's own prompt, whoever sends it.
            XCTAssertEqual(try send("Go on", to: "parent", from: nil, id: id.uuidString).code, "queued")
        }
    }
}

extension PullRequestsHostCommandTests {
    private func overview(
        _ host: Host, prs: [PullRequestSnapshot] = [makePR(1), makePR(2)],
        resumable: [PullRequestKey: ResumableSession] = [:]
    ) -> PullRequestsModel {
        let engine = PullRequestsModel(
            workspace: FakeWorkspace(snapshot: host.model.workspaceSnapshot()),
            defaults: UserDefaults(suiteName: "host-pr-\(UUID().uuidString)")!,
            stateDirectory: host.root.appendingPathComponent("host-cache"), loadAccounts: { [] },
            resumableFinder: ResumableSessionFinder(
                store: CopilotSessionStore(environment: ["COPILOT_HOME": host.root.appendingPathComponent("copilot").path]),
                cacheURL: nil
            ),
            hostedReadOnly: true, readOnlyGoalsURL: host.root.appendingPathComponent("goals.json"),
            transcriptPath: { _ in nil }, isVisible: { false }, presentError: { _, _ in XCTFail("No remote alerts") }
        )
        engine.apply(.snapshot(host.model.workspaceSnapshot()))
        engine.show(prs, links: [:], resumable: resumable)
        host.model.pullRequestsOverviewProvider = PullRequestsOverviewProvider(
            model: engine, workspace: { [weak model = host.model] in model?.workspaceSnapshot() }
        )
        return engine
    }

    private func prRequest(
        _ id: UUID = UUID(), kind: String = "start", project: String = "A",
        keys: [String] = ["github/github#1"], cid: String? = nil
    ) -> RemotePullRequestSessionRequest {
        .init(requestId: id, kind: kind, projectId: project, pullRequestKeys: keys, copilotSessionId: cid)
    }

    func testRemotePullRequestStartConflictReplayRestartAndMacSelection() throws {
        try withHost(projects: twoProjects, selectedProjectIndex: 1) { host in
            let engine = overview(host)
            let model = host.model
            var windows = 0
            model.requestMainWindow = { windows += 1 }
            let selectedTabCwd = try XCTUnwrap(model.project("A")?.sessions.first { $0.id == "a1" }?.cwd)
            XCTAssertNotEqual(selectedTabCwd, model.project("A")?.cwd)
            let request = prRequest(keys: ["GITHUB/GITHUB#2", "github/github#1", "github/github#2"])
            guard case .created(let created) = model.performRemotePullRequestSession(request) else {
                return XCTFail("Start should create")
            }
            XCTAssertEqual(host.launches().count, 1)
            XCTAssertEqual(model.selectedProjectId, "B")
            XCTAssertEqual(model.globalSelectedSessionId, "b1")
            XCTAssertEqual(model.project("A")?.selectedSessionId, "a1")
            XCTAssertEqual(model.project("A")?.sessions.last?.cwd, selectedTabCwd,
                           "same folder as local PR Start, without taking the selected tab")
            XCTAssertEqual(windows, 0)
            XCTAssertEqual(model.project("A")?.sessions.last?.pullRequestKeys, ["github/github#1", "github/github#2"])
            XCTAssertEqual(host.launches()[0].prompt, PullRequestsOverviewProvider.startingPrompt(
                for: ["github/github#1", "github/github#2"]))
            XCTAssertEqual(model.performRemotePullRequestSession(prRequest()), .conflict,
                           "a second UUID cannot start another tab for the linked PR")
            XCTAssertEqual(model.performRemotePullRequestSession(prRequest(request.requestId, keys: ["github/github#1"])),
                           .conflict)
            engine.show([], links: [:])
            XCTAssertEqual(model.performRemotePullRequestSession(request), .existing(created), "replay after PRs merge")
            let restarted = host.restart()
            XCTAssertEqual(restarted.performRemotePullRequestSession(request), .existing(created))
            XCTAssertEqual(restarted.project("A")?.sessions.last?.pullRequestKeys,
                           ["github/github#1", "github/github#2"])
            XCTAssertEqual(host.launches().count, 1)
            restarted.closeSession(projectId: "A", sessionId: created.sessionId)
            XCTAssertEqual(restarted.performRemotePullRequestSession(request), .gone)
            XCTAssertEqual(host.restart().performRemotePullRequestSession(request), .gone)
        }
    }

    func testRemotePullRequestStartThenStaleResumeCannotLaunchTheSamePullRequestTwice() throws {
        try withHost(projects: twoProjects, selectedProjectIndex: 1) { host in
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let cid = try home.addSession(cwd: host.root.path, transcript: "")
            let pr = makePR()
            let candidate = ResumableSession(copilotSessionId: cid, name: "Previous", cwd: host.root.path, lastActive: testNow)
            let engine = overview(host, resumable: [pr.key: candidate])
            let start = prRequest()
            let resume = prRequest(kind: "resume", cid: cid)
            XCTAssertNotEqual(start.requestId, resume.requestId)
            guard case .created(let created) = host.model.performRemotePullRequestSession(start) else {
                return XCTFail("The first client should start a new session")
            }
            XCTAssertEqual(engine.resumable[pr.key], candidate, "The second client's candidate is still cached")
            XCTAssertEqual(host.model.performRemotePullRequestSession(resume), .conflict)
            XCTAssertEqual(host.launches().map(\.id), [created.sessionId])
            XCTAssertEqual(host.model.performRemotePullRequestSession(start), .existing(created))
            XCTAssertEqual(host.model.selectedProjectId, "B")
            XCTAssertEqual(host.model.globalSelectedSessionId, "b1")
        }
    }

    func testRemotePullRequestResumeVerifiesSubsetReturnsActualOwnerAndPreservesOriginalBinding() throws {
        try withHost(projects: twoProjects, selectedProjectIndex: 1) { host in
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let cid = try home.addSession(cwd: host.root.appendingPathComponent("work").path, transcript: "")
            let candidate = ResumableSession(copilotSessionId: cid, name: "Previous", cwd: host.root.path, lastActive: testNow)
            let first = makePR(1), other = makePR(2)
            let engine = overview(host, resumable: [first.key: candidate])
            let wrong = prRequest(kind: "resume", keys: [first.key.description, other.key.description], cid: cid)
            guard case .stale = host.model.performRemotePullRequestSession(wrong) else { return XCTFail("subset") }
            XCTAssertTrue(host.launches().isEmpty)
            let original = prRequest(kind: "resume", cid: cid)
            guard case .created(let created) = host.model.performRemotePullRequestSession(original) else {
                return XCTFail("Resume should create")
            }
            let fingerprint = host.model.project("A")?.sessions.last?.creationFingerprint
            XCTAssertEqual(host.model.selectedProjectId, "B")
            XCTAssertEqual(host.model.globalSelectedSessionId, "b1")
            XCTAssertEqual(host.model.project("A")?.selectedSessionId, "a1")
            XCTAssertEqual(host.model.project("A")?.sessions.last?.cwd, host.root.appendingPathComponent("work").path)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: host.root.appendingPathComponent("\(created.sessionId).copilot-session").path))
            let second = prRequest(kind: "resume", project: "B", cid: cid.uppercased())
            guard case .existing(let existing) = host.model.performRemotePullRequestSession(second) else {
                return XCTFail("Resume existing tab")
            }
            XCTAssertEqual(existing.projectId, "A", "the owning project, not the requested destination")
            XCTAssertEqual(existing.sessionId, created.sessionId)
            XCTAssertEqual(host.model.project("A")?.sessions.last?.creationFingerprint, fingerprint)
            engine.show([], links: [:])
            XCTAssertEqual(host.model.performRemotePullRequestSession(original), .existing(created))
            guard case .existing(let third) = host.model.performRemotePullRequestSession(
                prRequest(kind: "resume", project: "B", cid: cid)
            ) else { return XCTFail("An existing tab's verified associations outlive the open PR list") }
            XCTAssertEqual(third.sessionId, created.sessionId)
            let restarted = host.restart()
            XCTAssertEqual(restarted.performRemotePullRequestSession(original), .existing(created))
            XCTAssertEqual(restarted.performRemotePullRequestSession(second), .existing(existing))
            XCTAssertEqual(host.launches().count, 1)
        }
    }

    func testRemotePullRequestResumeGoneInUseMissingCwdAndUnknownProject() throws {
        try withHost(projects: twoProjects) { host in
            let home = try CopilotHomeFixture(root: host.root.appendingPathComponent("copilot"))
            let held = try home.addSession(cwd: host.root.path, transcript: "")
            try home.lock(held)
            let missing = try home.addSession(cwd: host.root.appendingPathComponent("deleted").path, transcript: "")
            let gone = UUID().uuidString.lowercased()
            let good = try home.addSession(cwd: host.root.path, transcript: "")
            let engine = overview(host)
            for (cid, project, expected) in [
                (held, "A", RemotePullRequestSessionOutcome.inUse),
                (gone, "A", .gone),
                (missing, "A", .invalid("The session's working directory is no longer available.")),
                (good, "missing", .unknownProject),
            ] {
                engine.show([makePR()], links: [:], resumable: [
                    makePR().key: .init(copilotSessionId: cid, name: "Previous", cwd: "/not-used", lastActive: testNow),
                ])
                XCTAssertEqual(host.model.performRemotePullRequestSession(prRequest(kind: "resume", project: project,
                                                                                     cid: cid)), expected)
            }
            XCTAssertTrue(host.launches().isEmpty)
        }
    }

    func testRemotePullRequestPersistenceFailureRepairsAssociationsWithoutDuplicateLaunch() throws {
        try withHost(projects: twoProjects) { host in
            _ = overview(host)
            try Data(#"{"records":[]}"#.utf8).write(to: host.root.appendingPathComponent("ledger.json"))
            let request = prRequest()
            XCTAssertEqual(chmod(host.root.path, 0o500), 0)
            let unsaved = host.model.performRemotePullRequestSession(request)
            XCTAssertEqual(chmod(host.root.path, 0o700), 0)
            XCTAssertEqual(unsaved, .persistenceUnavailable)
            XCTAssertEqual(host.launches().count, 1)
            XCTAssertEqual(host.model.performRemotePullRequestSession(prRequest()), .conflict)
            guard case .existing(let response) = host.model.performRemotePullRequestSession(request) else {
                return XCTFail("Repair should succeed")
            }
            XCTAssertEqual(host.restart().performRemotePullRequestSession(request), .existing(response))
            XCTAssertEqual(host.restart().project("A")?.sessions.last?.pullRequestKeys, ["github/github#1"])
            XCTAssertEqual(host.launches().count, 1)
        }
    }

    func testRemotePullRequestSecondaryBindingRepairsSavedAssociationsAfterRestart() throws {
        try withHost(projects: twoProjects) { host in
            let cid = UUID().uuidString.lowercased()
            try Data(cid.utf8).write(to: host.root.appendingPathComponent("b1.copilot-session"))
            let candidate = ResumableSession(copilotSessionId: cid, name: "Previous", cwd: host.root.path, lastActive: testNow)
            _ = overview(host, resumable: [makePR().key: candidate])
            let request = prRequest(kind: "resume", cid: cid)
            // A directory where state.json was makes only workspace persistence fail.
            let state = host.root.appendingPathComponent("state.json")
            let oldState = try Data(contentsOf: state)
            try FileManager.default.removeItem(at: state)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
            XCTAssertEqual(host.model.performRemotePullRequestSession(request), .persistenceUnavailable)
            try FileManager.default.removeItem(at: state)
            try oldState.write(to: state)
            let restarted = host.restart()
            guard case .existing(let result) = restarted.performRemotePullRequestSession(request) else {
                return XCTFail("Ledger replay must repair the missing association")
            }
            XCTAssertEqual(result.projectId, "B")
            XCTAssertEqual(result.sessionId, "b1")
            XCTAssertEqual(restarted.project("B")?.sessions.first?.pullRequestKeys, ["github/github#1"])
            XCTAssertNil(restarted.project("B")?.sessions.first?.creationFingerprint)
            XCTAssertTrue(host.launches().isEmpty)
        }
    }

    func testRemotePullRequestRejectsStaleAndOversizedPromptBeforeLaunch() throws {
        try withHost(projects: twoProjects) { host in
            let engine = overview(host)
            guard case .stale = host.model.performRemotePullRequestSession(prRequest(keys: ["github/other#99"])) else {
                return XCTFail("Out of scope")
            }

            let longRepository = String(repeating: "r", count: 100)
            let prs = (1...100).map { makePR($0, repo: "\(String(repeating: "o", count: 39))/\(longRepository)") }
            engine.show(prs, links: [:])
            guard case .invalid = host.model.performRemotePullRequestSession(prRequest(keys: prs.map(\.key.description)))
            else { return XCTFail("Prompt must use the existing input limit") }
            XCTAssertTrue(host.launches().isEmpty)
        }
    }
}

extension PullRequestsHostCommandTests {
    func testRemotePullRequestAssociationMergeIsBoundedAndKeepsOriginalFingerprint() throws {
        try withHost(projects: { root in
            let session = Session(id: "tab", title: "Original", cwd: root.path, creationFingerprint: "original",
                                  pullRequestKeys: ["github/github#2", "GITHUB/GITHUB#1"])
            return [Project(id: "A", name: "A", cwd: root.path, sessions: [session], selectedSessionId: nil)]
        }) { host in
            let cid = UUID().uuidString.lowercased()
            try Data(cid.utf8).write(to: host.root.appendingPathComponent("tab.copilot-session"))
            let third = makePR(3)
            let engine = overview(host, prs: [third], resumable: [
                third.key: .init(copilotSessionId: cid, name: "Previous", cwd: host.root.path, lastActive: testNow),
            ])
            guard case .existing = host.model.performRemotePullRequestSession(
                prRequest(kind: "resume", keys: [third.key.description], cid: cid)
            ) else { return XCTFail("Merge") }
            XCTAssertEqual(host.model.project("A")?.sessions.first?.pullRequestKeys,
                           ["github/github#1", "github/github#2", "github/github#3"])
            XCTAssertEqual(host.model.project("A")?.sessions.first?.creationFingerprint, "original")
            // AppModel may repair an initially missing tab selection while restoring.
            let selection = host.model.project("A")?.selectedSessionId
            let additions = (4...101).map { makePR($0) }
            engine.show(additions, links: [:], resumable: Dictionary(uniqueKeysWithValues: additions.map {
                ($0.key, ResumableSession(copilotSessionId: cid, name: "Previous", cwd: host.root.path, lastActive: testNow))
            }))
            guard case .invalid = host.model.performRemotePullRequestSession(
                prRequest(kind: "resume", keys: additions.map(\.key.description), cid: cid)
            ) else { return XCTFail("Bound") }
            XCTAssertEqual(host.model.project("A")?.sessions.first?.pullRequestKeys?.count, 3)
            XCTAssertEqual(host.model.project("A")?.selectedSessionId, selection)
            XCTAssertTrue(host.launches().isEmpty)
        }
    }
}

final class PullRequestsAppLauncherTests: XCTestCase {
    func testOnlyTheAllowlistCrossesIntoTheHelperAndTokensNeverDo() {
        let environment = [
            "GH_TOKEN": "gho_secret", "GITHUB_TOKEN": "ghp_secret", "PATH": "/usr/bin", "HOME": "/Users/me",
            "COPILOT_HOME": "/Users/me/.copilot", "COPILOT_PROJECTS_GH": "/opt/homebrew/bin/gh",
            "COPILOT_PROJECTS_DTACH": "/opt/dtach", "COPILOT_PROJECTS_SOCKET": "",
        ]
        let launch = PullRequestsAppLauncher.launch(environment: environment)
        XCTAssertEqual(launch.environment, [
            "COPILOT_HOME": "/Users/me/.copilot", "COPILOT_PROJECTS_GH": "/opt/homebrew/bin/gh",
        ])
        XCTAssertTrue(launch.activates)
        XCTAssertFalse(launch.allowsRunningApplicationSubstitution)
        XCTAssertFalse(launch.createsNewApplicationInstance, "the user's own helper is reused")

        let isolated = PullRequestsAppLauncher.launch(environment: environment.merging([
            "COPILOT_PROJECTS_STATE_DIR": "/Users/me/isolated-state",
        ]) { $1 })
        XCTAssertTrue(isolated.createsNewApplicationInstance)
        XCTAssertEqual(isolated.environment["COPILOT_PROJECTS_STATE_DIR"], "/Users/me/isolated-state")
        XCTAssertNil(isolated.environment["GH_TOKEN"])
        XCTAssertTrue(PullRequestsAppLauncher.launch(environment: ["COPILOT_PROJECTS_SOCKET": "/Users/me/isolated.sock"])
            .createsNewApplicationInstance)
        XCTAssertEqual(PullRequestsAppBundle.forwardedEnvironmentKeys.sorted(), [
            "COPILOT_HOME", "COPILOT_PROJECTS_GH", "COPILOT_PROJECTS_SOCKET", "COPILOT_PROJECTS_STATE_DIR",
        ])
    }

    func testTheHelperIsNestedInTheHostAndFindsItsWayBack() {
        let host = URL(fileURLWithPath: "/Applications/Copilot Projects.app")
        let helper = PullRequestsAppBundle.helperURL(inHostBundle: host)
        XCTAssertEqual(helper.path, "/Applications/Copilot Projects.app/Contents/Helpers/Copilot Pull Requests.app")
        XCTAssertEqual(AppDeepLink.parentApplicationURL(forHelperBundleURL: helper)?.path, host.path)
        XCTAssertEqual(
            PullRequestsAppBundle.helperBundleIdentifier(hostBundleIdentifier: "com.obvioussean.copilot-projects"),
            "com.obvioussean.copilot-projects.pull-requests"
        )
        XCTAssertEqual(Paths.pullRequestsAppPIDPath, Paths.stateDir.appendingPathComponent("pull-requests/app.pid").path)
        XCTAssertEqual(Paths.pullRequestsAppLockPath, Paths.stateDir.appendingPathComponent("pull-requests/app.lock").path)
    }

    @MainActor
    func testAStaleOrForeignPidIsNotTheHelper() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pidPath = root.appendingPathComponent("app.pid").path
        XCTAssertNil(PullRequestsAppLauncher.runningHelper(bundleIdentifier: "x.pull-requests", pidPath: pidPath))
        try Data("not a pid\n".utf8).write(to: URL(fileURLWithPath: pidPath))
        XCTAssertNil(PullRequestsAppLauncher.runningHelper(bundleIdentifier: "x.pull-requests", pidPath: pidPath))
        try Data("\(getpid())\n".utf8).write(to: URL(fileURLWithPath: pidPath))
        XCTAssertNil(
            PullRequestsAppLauncher.runningHelper(bundleIdentifier: "com.example.not-this.pull-requests", pidPath: pidPath),
            "a live process that isn't the helper is never activated"
        )
        XCTAssertNil(PullRequestsAppLauncher.runningHelper(bundleIdentifier: nil, pidPath: pidPath))
    }
}
