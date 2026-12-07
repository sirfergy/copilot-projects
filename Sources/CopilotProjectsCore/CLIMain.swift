import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Command-line front end. When the `copilot-projects` binary is invoked with a known
/// subcommand it acts as a thin client to the running app's control socket.
public enum CLIMain {
    /// Subcommands that should be handled by the CLI (vs. launching the GUI).
    public static let commands: Set<String> = [
        "session-ended",
        "notify",
        "list-projects", "projects",
        "list-hosts", "hosts",
        "set-default-host",
        "session-host",
        "set-pull-requests",
        "ask-user",
        "watch-pull-requests",
        "list-status", "ls",
        "new-project",
        "new-session",
        "new-copilot-session",
        "resume-copilot-session",
        "send-session-prompt",
        "queued-prompts",
        "ask-session",
        "questions", "answer-question", "answer-child-questions",
        "set-parent-session",
        "close-session",
        "restart-session",
        "reload-session-mcp",
        "park-session",
        "unpark-session",
        "list-session-models",
        "set-session-model",
        "rename-project",
        "focus",
        "attach",
        "ping",
        "screenshot",
        "remote",
        "doctor", "check-assets",
        "resolve-session",
        "version", "--version", "-v",
        "install-cli",
        "install-hooks", "uninstall-hooks",
        "help", "--help", "-h",
    ]

    public static func isCommand(_ s: String) -> Bool {
        commands.contains(s)
    }

    public static func isCocoaLaunchArguments(_ arguments: [String]) -> Bool {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument.hasPrefix("-psn_") {
                index += 1
                continue
            }
            if argument.hasPrefix("-NS") || argument.hasPrefix("-Apple") {
                index += 1
                if index < arguments.count, !arguments[index].hasPrefix("-") {
                    index += 1
                }
                continue
            }
            return false
        }
        return true
    }

    public static func run(
        _ args: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        checkAssets: (() -> Bool)? = nil
    ) -> Int32 {
        guard let raw = args.first else {
            printUsage()
            return 1
        }
        let command = canonical(raw)
        let rest = Array(args.dropFirst())

        switch command {
        case "version":
            print(versionString)
            return 0
        case "doctor":
            return doctor()
        case "check-assets":
            guard rest.isEmpty else {
                fail("check-assets takes no arguments")
                return 1
            }
            guard let checkAssets else {
                fail("asset validation requires the app executable")
                return 1
            }
            guard checkAssets() else {
                fail("a packaged asset is empty")
                return 1
            }
            print("Packaged assets available")
            return 0
        case "help":
            printUsage()
            return 0
        case "install-cli":
            return installCLI(rest)
        case "install-hooks":
            guard installCLI([]) == 0 else { return 1 }
            do {
                print(try CopilotHooks.install())
                print(try CopilotExtension.install())
                return 0
            } catch {
                fail("\(error)")
                return 1
            }
        case "uninstall-hooks":
            CopilotHooks.uninstall()
            CopilotExtension.uninstall()
            print("Removed copilot-projects Copilot CLI hooks and extension.")
            return 0
        case "attach":
            return attachSession(rest)
        case "resolve-session":
            return resolveSession(rest)
        case "new-copilot-session":
            return newCopilotSession(rest, environment: environment)
        case "resume-copilot-session":
            return resumeCopilotSession(rest, environment: environment)
        case "send-session-prompt":
            return sendSessionPrompt(rest, environment: environment)
        case "queued-prompts":
            return queuedPrompts(rest, environment: environment)
        case "ask-session":
            return askSession(rest, environment: environment)
        case "questions", "answer-question", "answer-child-questions":
            return questionCommand(command, rest, environment: environment)
        case "watch-pull-requests":
            return watchPullRequests(rest, environment: environment)
        case "set-parent-session":
            return setParentSession(rest, environment: environment)
        case "close-session", "restart-session", "reload-session-mcp", "park-session", "unpark-session",
             "list-session-models", "set-session-model":
            return explicitSessionCommand(command, rest, environment: environment)
        default:
            break
        }

        let parsed = parseFlags(rest)
        var req = ControlRequest(command: command)
        // Only an explicit --project sets the target project. The implicit project is
        // derived server-side from the session id: COPILOT_PROJECTS_PROJECT goes stale
        // when a tab is dragged to another project, but the session id never does.
        req.projectId = parsed.flags["project"]
        req.sessionId = parsed.flags["session"] ?? Env.sessionId(environment)

        switch command {
        case "session-ended":
            // The Copilot CLI's sessionEnd hook: the session's Copilot is exiting.
            req.copilotSessionId = parsed.flags["copilot-session"]
        case "notify":
            req.title = parsed.flags["title"] ?? parsed.positionals.first
            req.body = parsed.flags["body"]
                ?? (parsed.positionals.count > 1 ? parsed.positionals[1] : nil)
            if req.title == nil {
                fail("notify requires a title")
                return 1
            }
        case "new-project":
            req.name = parsed.flags["name"] ?? parsed.positionals.first
            req.cwd = parsed.flags["cwd"]
            req.hostId = parsed.flags["default-host"] ?? parsed.flags["host"]
        case "new-session":
            req.cwd = parsed.flags["cwd"]
            req.hostId = parsed.flags["host"]
        case "set-default-host":
            req.hostId = parsed.flags["host"] ?? parsed.positionals.first
        case "set-pull-requests":
            // `--add` is a switch here: as a flag it would take the name after it as its value.
            let named = parseFlags(rest.filter { $0 != "--add" })
            // A mistyped flag would take a name as its value, and a blank name is none: either names fewer than given.
            let extras = named.flags.keys.filter { $0 != "session" }.sorted().map { "--\($0)" }
                + named.positionals.filter { $0.allSatisfy(\.isWhitespace) }.map { _ in "''" }
            guard extras.isEmpty else {
                fail("set-pull-requests: unexpected \(extras.joined(separator: " "))\n"
                    + "usage: copilot-projects set-pull-requests [--add] [URL | OWNER/REPO#N ...] [--session ID]")
                return 2
            }
            req.action = rest.contains("--add") ? "add" : nil
            req.text = named.positionals.joined(separator: " ")
        case "ask-user":
            // `--clear` is a switch here: as a flag it would take the word after it as its value.
            let named = parseFlags(rest.filter { $0 != "--clear" })
            let clear = rest.contains("--clear")
            // Any other flag would take a word of the line as its value, and a clear takes no line.
            let extras = named.flags.keys.filter { $0 != "session" }.sorted().map { "--\($0)" }
            guard extras.isEmpty, clear == named.positionals.isEmpty else {
                fail("ask-user: \(extras.isEmpty ? "give one line, or --clear" : "unexpected " + extras.joined(separator: " "))\n"
                    + "usage: copilot-projects ask-user \"<one line>\" | --clear [--session ID]")
                return 2
            }
            req.action = clear ? "clear" : nil
            req.text = named.positionals.joined(separator: " ")
        case "rename-project":
            req.name = parsed.flags["name"] ?? parsed.positionals.first
            if req.name == nil {
                fail("rename-project requires a name")
                return 1
            }
        case "screenshot":
            var p = parsed.flags["path"] ?? parsed.positionals.first ?? "copilot-projects.png"
            if !p.hasPrefix("/") { p = FileManager.default.currentDirectoryPath + "/" + p }
            req.path = p
        case "remote":
            req.action = parsed.positionals.first ?? "status"
        case "session-host":
            // A guessed argument must not get the calling session's answer.
            let extras = parsed.flags.keys.filter { $0 != "session" }.sorted().map { "--\($0)" } + parsed.positionals
            guard extras.isEmpty else {
                fail("session-host: unexpected \(extras.joined(separator: " "))\n"
                    + "usage: copilot-projects session-host [--session ID]")
                return 2
            }
        case "list-status", "list-hosts":
            // An app from before a command's `--json` ignores the action and answers its text.
            if parsed.flags["json"] != nil { req.action = "json" }
        case "focus", "list-projects", "ping":
            break
        default:
            fail("unknown command: \(command)")
            return 1
        }

        do {
            let socketPath = Env.socket(environment) ?? Paths.socketPath
            let resp = try ControlClient(socketPath: socketPath).send(req)
            if let text = resp.text, !text.isEmpty {
                print(text)
            }
            if !resp.ok {
                fail(resp.error ?? "unknown error")
                return 1
            }
            return 0
        } catch {
            fail("\(error)")
            return 1
        }
    }

    private static func resolveSession(_ args: [String]) -> Int32 {
        let parsed = parseFlags(args)
        guard let rawPID = parsed.flags["pid"] ?? parsed.positionals.first,
              let pid = pid_t(rawPID),
              pid > 0 else {
            fail("resolve-session requires --pid <process-id>")
            return 1
        }
        let snapshot = ProcessTree.snapshot()
        let environment = ProcessTree.inspect(pid).env
        let sessionsDirectory: URL
        if let socket = Env.socket(environment) {
            sessionsDirectory = URL(fileURLWithPath: socket)
                .deletingLastPathComponent()
                .appendingPathComponent("sessions", isDirectory: true)
        } else {
            sessionsDirectory = Paths.sessionsDir
        }
        guard let sessionId = ProcessTree.managedSessionId(
            for: pid,
            fallbackSessionId: Env.sessionId(environment),
            sessionsDirectory: sessionsDirectory,
            in: snapshot
        ) else {
            return 1
        }
        print(sessionId)
        return 0
    }

    // MARK: - new-copilot-session (automation)

    public static let maximumPromptBytes = 8_192

    /// Exit statuses by response code, so automation can tell a retryable failure
    /// from a terminal one. Missing or unrecognized codes exit 1.
    static func exitStatus(forCode code: String?) -> Int32 {
        switch code {
        case "bad-request": return 2
        case "conflict": return 3
        case "gone": return 4
        case "unavailable", "persistence-unavailable": return 5
        case "unknown-project": return 6
        case "invalid": return 7
        case "busy": return 8
        case "parked": return 9
        case "in-use": return 10
        default: return 1
        }
    }

    private static func newCopilotSession(_ args: [String], environment: [String: String]) -> Int32 {
        let usage = "usage: copilot-projects new-copilot-session --project ID --request-id UUID "
            + "--prompt-file PATH [--title TITLE] [--host HOST] [--parent-session ID | --no-parent] "
            + "[\(modelUsage)] [--prompt-template NAME] [--autopilot] [--cwd DIR]"
        let parsed = parseFlags(args)
        let allowed: Set<String> = modelFlags.union([
            "project", "request-id", "prompt-file", "title", "host", "parent-session", "no-parent",
            "prompt-template", "autopilot", "cwd",
        ])
        let unknown = parsed.flags.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty, parsed.positionals.isEmpty else {
            let extras = unknown.map { "--\($0)" } + parsed.positionals
            fail("new-copilot-session: unexpected \(extras.joined(separator: " "))\n\(usage)")
            return 2
        }
        guard (parsed.flags["no-parent"] ?? "").isEmpty,
              (parsed.flags["autopilot"] ?? "").isEmpty,
              parsed.flags["prompt-template"] != "",
              parsed.flags["cwd"] != "",
              !(parsed.flags["no-parent"] != nil && parsed.flags["parent-session"] != nil),
              let projectId = parsed.flags["project"], !projectId.isEmpty,
              let rawRequestId = parsed.flags["request-id"],
              let requestId = UUID(uuidString: rawRequestId),
              let promptPath = parsed.flags["prompt-file"], !promptPath.isEmpty else {
            fail(usage)
            return 2
        }
        guard let prompt = readPromptFile(atPath: promptPath) else {
            return 2
        }

        var req = ControlRequest(command: "new-copilot-session")
        guard setModelFlags(parsed.flags, on: &req) else {
            fail(usage)
            return 2
        }
        req.projectId = projectId
        req.requestId = requestId.uuidString
        req.prompt = prompt
        req.title = parsed.flags["title"]
        req.hostId = parsed.flags["host"]
        req.promptTemplate = parsed.flags["prompt-template"]
        req.autopilot = parsed.flags["autopilot"] == nil ? nil : true
        req.cwd = parsed.flags["cwd"]
        if parsed.flags["no-parent"] == nil {
            let rawParent = (parsed.flags["parent-session"] ?? Env.sessionId(environment))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            req.parentSessionId = (rawParent?.isEmpty == false) ? rawParent : nil
        }
        return sendAutomationRequest(req, environment: environment)
    }

    // MARK: - resume-copilot-session (automation)

    private static func resumeCopilotSession(_ args: [String], environment: [String: String]) -> Int32 {
        let usage = "usage: copilot-projects resume-copilot-session --project ID --request-id UUID "
            + "--copilot-session ID"
        let parsed = parseFlags(args)
        let allowed: Set<String> = ["project", "request-id", "copilot-session"]
        let unknown = parsed.flags.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty, parsed.positionals.isEmpty else {
            let extras = unknown.map { "--\($0)" } + parsed.positionals
            fail("resume-copilot-session: unexpected \(extras.joined(separator: " "))\n\(usage)")
            return 2
        }
        guard let projectId = parsed.flags["project"], !projectId.isEmpty,
              let rawRequestId = parsed.flags["request-id"],
              let requestId = UUID(uuidString: rawRequestId),
              let copilotSessionId = parsed.flags["copilot-session"],
              CopilotSessionStore.isValidSessionId(copilotSessionId) else {
            fail(usage)
            return 2
        }
        var req = ControlRequest(command: "resume-copilot-session")
        req.projectId = projectId
        req.requestId = requestId.uuidString
        req.copilotSessionId = copilotSessionId
        req.keepSelection = true
        return sendAutomationRequest(req, environment: environment)
    }

    // MARK: - send-session-prompt (automation)

    private static func sendSessionPrompt(_ args: [String], environment: [String: String]) -> Int32 {
        let usage = "usage: copilot-projects send-session-prompt --session ID [--project ID] "
            + "[--request-id UUID] [--steer] (--prompt TEXT | --prompt-file PATH)"
        let parsed = parseFlags(args)
        let allowed: Set<String> = ["session", "project", "request-id", "prompt", "prompt-file", "steer"]
        let unknown = parsed.flags.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty, parsed.positionals.isEmpty else {
            let extras = unknown.map { "--\($0)" } + parsed.positionals
            fail("send-session-prompt: unexpected \(extras.joined(separator: " "))\n\(usage)")
            return 2
        }
        guard let sessionId = parsed.flags["session"], !sessionId.isEmpty,
              parsed.flags["project"].map({ !$0.isEmpty }) ?? true,
              (parsed.flags["prompt"] != nil) != (parsed.flags["prompt-file"] != nil) else {
            fail(usage)
            return 2
        }
        let requestId: UUID
        if let rawRequestId = parsed.flags["request-id"] {
            guard let parsedId = UUID(uuidString: rawRequestId) else {
                fail(usage)
                return 2
            }
            requestId = parsedId
        } else {
            requestId = UUID()
        }
        let prompt: String
        if let inlinePrompt = parsed.flags["prompt"] {
            guard !inlinePrompt.isEmpty else {
                fail(usage)
                return 2
            }
            guard inlinePrompt.utf8.count <= maximumPromptBytes else {
                fail("prompt must be UTF-8 and at most \(maximumPromptBytes) bytes")
                return 2
            }
            prompt = inlinePrompt
        } else if let promptPath = parsed.flags["prompt-file"], !promptPath.isEmpty {
            guard let decoded = readPromptFile(atPath: promptPath) else {
                return 2
            }
            prompt = decoded
        } else {
            fail(usage)
            return 2
        }

        var req = ControlRequest(command: "send-session-prompt")
        req.sessionId = sessionId
        req.projectId = parsed.flags["project"]
        req.requestId = requestId.uuidString
        req.prompt = prompt
        req.senderSessionId = Env.sessionId(environment)
        if parsed.flags["steer"] != nil { req.promptMode = .immediate }
        return sendAutomationRequest(req, environment: environment)
    }

    // MARK: - queued-prompts (automation)

    private static func queuedPrompts(_ args: [String], environment: [String: String]) -> Int32 {
        let usage = "usage: copilot-projects queued-prompts --session ID [--project ID] "
            + "[--send-now MESSAGE_ID | --remove MESSAGE_ID]"
        let parsed = parseFlags(args)
        let allowed: Set<String> = ["session", "project", "send-now", "remove"]
        let unknown = parsed.flags.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty, parsed.positionals.isEmpty else {
            let extras = unknown.map { "--\($0)" } + parsed.positionals
            fail("queued-prompts: unexpected \(extras.joined(separator: " "))\n\(usage)")
            return 2
        }
        let sendNow = parsed.flags["send-now"], remove = parsed.flags["remove"]
        guard let sessionId = parsed.flags["session"], !sessionId.isEmpty,
              parsed.flags["project"].map({ !$0.isEmpty }) ?? true,
              sendNow == nil || remove == nil, (sendNow ?? remove) != "" else {
            fail(usage)
            return 2
        }
        var req = ControlRequest(command: "queued-prompts")
        req.sessionId = sessionId
        req.projectId = parsed.flags["project"]
        req.action = sendNow != nil ? "send-now" : remove != nil ? "remove" : nil
        req.messageId = sendNow ?? remove
        // An action answers once the tracker's receipt is known, as a park does, so its client waits longer.
        return sendAutomationRequest(
            req, environment: environment, timeout: req.action == nil ? ControlClient().timeout : 30)
    }

    // MARK: - ask-session (automation)

    private static func askSession(_ args: [String], environment: [String: String]) -> Int32 {
        let usage = "usage: copilot-projects ask-session --session ID [--project ID] --question TEXT"
        let parsed = parseFlags(args)
        let unknown = parsed.flags.keys.filter { !["session", "project", "question"].contains($0) }.sorted()
        guard unknown.isEmpty, parsed.positionals.isEmpty else {
            let extras = unknown.map { "--\($0)" } + parsed.positionals
            fail("ask-session: unexpected \(extras.joined(separator: " "))\n\(usage)")
            return 2
        }
        guard let sessionId = parsed.flags["session"], !sessionId.isEmpty,
              parsed.flags["project"].map({ !$0.isEmpty }) ?? true,
              let question = parsed.flags["question"],
              !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            fail(usage)
            return 2
        }
        // The app drops a request that is too long without answering it.
        guard question.utf8.count <= maximumPromptBytes else {
            fail("question must be UTF-8 and at most \(maximumPromptBytes) bytes")
            return 2
        }
        var req = ControlRequest(command: "ask-session")
        req.sessionId = sessionId
        req.projectId = parsed.flags["project"]
        req.prompt = question
        // The app answers once Copilot has, so the client waits longer than Copilot is given.
        return sendAutomationRequest(req, environment: environment, timeout: ControlClient.askSessionTimeout)
    }

    // MARK: - questions (automation)

    /// `questions` lists what a session asks, `answer-question` answers a form among them, and
    /// `answer-child-questions` sets whether a session answers the questions of its child sessions.
    private static func questionCommand(
        _ command: String, _ args: [String], environment: [String: String]
    ) -> Int32 {
        let answers = ["values-file", "decline"]
        let own: (usage: String, flags: [String]) = switch command {
        case "answer-question": (" --request-id ID (--values-file PATH | --decline)", ["request-id"] + answers)
        case "answer-child-questions": (" [--off]", ["off"])
        default: (" [--request-id ID]", ["request-id"])
        }
        let usage = "usage: copilot-projects \(command) --session ID [--project ID]\(own.usage)"
        let parsed = parseFlags(args)
        let allowed = Set(["session", "project"] + own.flags)
        let unknown = parsed.flags.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty, parsed.positionals.isEmpty else {
            let extras = unknown.map { "--\($0)" } + parsed.positionals
            fail("\(command): unexpected \(extras.joined(separator: " "))\n\(usage)")
            return 2
        }
        // One answer, and only --decline comes without a value.
        let given = answers.filter { parsed.flags[$0] != nil }
        guard let sessionId = parsed.flags["session"], !sessionId.isEmpty,
              parsed.flags["project"].map({ !$0.isEmpty }) ?? true,
              parsed.flags["request-id"].map({ !$0.isEmpty }) ?? true,
              (parsed.flags["off"] ?? "").isEmpty,
              command != "answer-question" || (parsed.flags["request-id"]?.isEmpty == false && given.count == 1
                  && (parsed.flags[given[0]] == "") == (given[0] == "decline")) else {
            fail(usage)
            return 2
        }
        var req = ControlRequest(command: command)
        req.sessionId = sessionId
        req.projectId = parsed.flags["project"]
        req.requestId = parsed.flags["request-id"]
        req.action = given.first ?? (parsed.flags["off"] != nil ? "off" : nil)
        req.text = given.first.flatMap { parsed.flags[$0] }
        if req.action == "values-file" {
            guard let values = FileManager.default.contents(atPath: req.text ?? ""),
                  let text = String(data: values, encoding: .utf8) else {
                fail("the values file is missing, unreadable or not UTF-8")
                return 2
            }
            req.text = text
            // A request larger than the app reads may not reach it, and the command would report an I/O error,
            // as it does for a lost connection. The app counts a request without the end of its line.
            let size = (try? Wire.encodeLine(req).count - 1) ?? 0
            guard size <= Wire.maximumRequestBytes else {
                fail("the values file is too large: its \(values.count) bytes make a request of \(size) bytes, "
                    + "and a request can be at most \(Wire.maximumRequestBytes) bytes")
                return 2
            }
        }
        // An answer may wait for the tracker's receipt, so its client waits longer.
        return sendAutomationRequest(
            req, environment: environment, timeout: command == "answer-question" ? 30 : ControlClient().timeout)
    }

    private static func readPromptFile(atPath promptPath: String) -> String? {
        let promptData: Data
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: promptPath))
            defer { try? handle.close() }
            promptData = try handle.read(upToCount: maximumPromptBytes + 1) ?? Data()
        } catch {
            fail("could not read prompt file: \(error.localizedDescription)")
            return nil
        }
        guard promptData.count <= maximumPromptBytes,
              let prompt = String(data: promptData, encoding: .utf8) else {
            fail("prompt file must be UTF-8 and at most \(maximumPromptBytes) bytes")
            return nil
        }
        return prompt
    }

    private static func sendAutomationRequest(
        _ req: ControlRequest,
        environment: [String: String],
        timeout: TimeInterval = ControlClient().timeout
    ) -> Int32 {
        do {
            let socketPath = Env.socket(environment) ?? Paths.socketPath
            let resp = try ControlClient(socketPath: socketPath, timeout: timeout).send(req)
            if resp.ok, let text = resp.text, !text.isEmpty {
                print(text)
            }
            if !resp.ok {
                fail(resp.error ?? "unknown error")
            }
            return resp.ok ? 0 : exitStatus(forCode: resp.code)
        } catch {
            fail("\(error)")
            return 1
        }
    }

    // MARK: - watch-pull-requests (automation)

    private static func watchPullRequests(_ args: [String], environment: [String: String]) -> Int32 {
        // `--off` is a switch here: as a flag it would take the name after it as its value.
        let named = parseFlags(args.filter { $0 != "--off" })
        let off = args.contains("--off")
        // A mistyped flag would take a name as its value, and a blank name is none: either names fewer than given.
        let extras = named.flags.keys.filter { $0 != "session" }.sorted().map { "--\($0)" }
            + named.positionals.filter { $0.allSatisfy(\.isWhitespace) }.map { _ in "''" }
        // `--off` ends the watch of every pull request, so it takes no name.
        guard extras.isEmpty, !off || named.positionals.isEmpty else {
            fail("watch-pull-requests: \(extras.isEmpty ? "--off takes no pull request" : "unexpected " + extras.joined(separator: " "))\n"
                + "usage: copilot-projects watch-pull-requests [URL | OWNER/REPO#N ...] | --off [--session ID]")
            return 2
        }
        var req = ControlRequest(command: "watch-pull-requests")
        req.sessionId = named.flags["session"] ?? Env.sessionId(environment)
        req.action = off ? "off" : nil
        req.text = named.positionals.joined(separator: " ")
        // The app asks GitHub before it answers, so its client waits longer.
        return sendAutomationRequest(req, environment: environment, timeout: 30)
    }

    // MARK: - set-parent-session (automation)

    private static func setParentSession(_ args: [String], environment: [String: String]) -> Int32 {
        let usage = "usage: copilot-projects set-parent-session --session ID "
            + "[--parent-session ID | --no-parent] [--project ID]"
        let parsed = parseFlags(args)
        let allowed: Set<String> = ["session", "project", "parent-session", "no-parent"]
        let unknown = parsed.flags.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty, parsed.positionals.isEmpty else {
            let extras = unknown.map { "--\($0)" } + parsed.positionals
            fail("set-parent-session: unexpected \(extras.joined(separator: " "))\n\(usage)")
            return 2
        }
        let parentSessionId = parsed.flags["parent-session"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let projectId = parsed.flags["project"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sessionId = parsed.flags["session"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionId.isEmpty,
              projectId.map({ !$0.isEmpty }) ?? true,
              (parsed.flags["no-parent"] ?? "").isEmpty,
              !(parentSessionId != nil && parsed.flags["no-parent"] != nil),
              parentSessionId.map({ !$0.isEmpty }) ?? true else {
            fail(usage)
            return 2
        }

        var req = ControlRequest(command: "set-parent-session")
        req.sessionId = sessionId
        req.projectId = projectId
        req.parentSessionId = (parsed.flags["no-parent"] == nil) ? parentSessionId : nil
        return sendAutomationRequest(req, environment: environment)
    }

    // MARK: - commands that name their session (automation)

    private static let modelFlags: Set<String> = ["model", "reasoning-effort", "context-tier"]
    private static let modelUsage = "--model ID [--reasoning-effort LEVEL] [--context-tier default|long_context]"

    /// Reads the model flags `set-session-model` and `new-copilot-session` share. False
    /// when one has no value, the context size is neither `default` nor `long_context`,
    /// or an effort or a context size comes without a model.
    private static func setModelFlags(_ flags: [String: String], on req: inout ControlRequest) -> Bool {
        let model = flags["model"], effort = flags["reasoning-effort"], tier = flags["context-tier"]
        guard model != "", effort != "", tier.map({ $0 == "default" || $0 == "long_context" }) ?? true,
              model != nil || (effort == nil && tier == nil) else { return false }
        req.model = model
        req.reasoningEffort = effort
        req.contextTier = tier
        return true
    }

    /// The target is always explicit: the calling terminal's session is never implied,
    /// so a script cannot end or restart the session it runs in by omitting `--session`.
    private static func explicitSessionCommand(
        _ command: String, _ args: [String], environment: [String: String]
    ) -> Int32 {
        let switchesModel = command == "set-session-model"
        let usage = "usage: copilot-projects \(command) --session ID [--project ID]"
            + (switchesModel ? " \(modelUsage)" : "")
        let parsed = parseFlags(args)
        let allowed: Set<String> = (switchesModel ? modelFlags : []).union(["session", "project"])
        let unknown = parsed.flags.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty, parsed.positionals.isEmpty else {
            let extras = unknown.map { "--\($0)" } + parsed.positionals
            fail("\(command): unexpected \(extras.joined(separator: " "))\n\(usage)")
            return 2
        }
        var req = ControlRequest(command: command)
        guard let sessionId = parsed.flags["session"], !sessionId.isEmpty,
              parsed.flags["project"].map({ !$0.isEmpty }) ?? true,
              setModelFlags(parsed.flags, on: &req), switchesModel == (req.model != nil) else {
            fail(usage)
            return 2
        }

        req.sessionId = sessionId
        req.projectId = parsed.flags["project"]
        // A park and an unpark answer once their result is known, a close once the
        // session's Copilot has said whether it is idle, and a model switch once the
        // tracker's receipt is known, so their client waits longer.
        let timeout: TimeInterval
        switch command {
        case "park-session", "unpark-session": timeout = 120
        case "close-session": timeout = ControlClient.closeSessionTimeout
        case "set-session-model": timeout = 30
        default: timeout = ControlClient().timeout
        }
        return sendAutomationRequest(req, environment: environment, timeout: timeout)
    }

    // MARK: - aliases

    private static func canonical(_ command: String) -> String {
        switch command {
        case "projects": return "list-projects"
        case "hosts": return "list-hosts"
        case "ls": return "list-status"
        case "--help", "-h": return "help"
        case "--version", "-v": return "version"
        default: return command
        }
    }

    public static var versionNumber: String {
        let direct = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let enclosing = RunningExecutable.applicationBundle?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return enclosing ?? direct ?? "development"
    }

    public static var versionString: String {
        "Copilot Projects \(versionNumber)"
    }

    // MARK: - diagnostics

    private static func doctor() -> Int32 {
        let fm = FileManager.default
        let snapshot = ProcessTree.snapshot()
        let stateSessionsPrefix = Paths.sessionsDir.path + "/"
        let dtach = ProcessTree.dtachProcesses(in: snapshot).filter {
            $0.socketPath?.hasPrefix(stateSessionsPrefix) == true
        }
        let stateSessionIds = persistedSessionIds()
        let socketFiles = ((try? fm.contentsOfDirectory(atPath: Paths.sessionsDir.path)) ?? [])
            .filter { $0.hasSuffix(".sock") }
        let masters = dtach.filter(\.isMaster)
        let clients = dtach.filter { !$0.isMaster }
        let liveMasterSockets = Set(masters.compactMap(\.socketPath))
        let orphanMasters = stateSessionIds.map { sessionIds in
            masters.filter { process in
                guard let socket = process.socketPath else { return true }
                return !sessionIds.contains(
                    URL(fileURLWithPath: socket).deletingPathExtension().lastPathComponent)
            }
        }
        let staleSockets = socketFiles.filter {
            !liveMasterSockets.contains(Paths.sessionsDir.appendingPathComponent($0).path)
        }

        print(versionString)
        print("state dir: \(Paths.stateDir.path)")
        print("state file: \(fm.fileExists(atPath: Paths.statePath.path) ? "present" : "missing")")
        print("sessions in state: \(stateSessionIds.map { String($0.count) } ?? "unreadable")")
        print("dtach masters: \(masters.count)")
        print("dtach attached clients: \(clients.count)")
        print("orphan masters (not in state): \(orphanMasters.map { String($0.count) } ?? "unknown")")
        print("stale socket files (no master): \(staleSockets.count)")
        let lock = instanceLockStatus()
        print("instance lock: \(lock.held ? "held" : "not held")"
            + (lock.pid.map { " (recorded pid \($0))" } ?? ""))
        if let response = try? ControlClient().send(ControlRequest(command: "diagnostics")),
           response.ok, let text = response.text {
            print(text)
        } else {
            print("app control socket: unavailable")
        }
        if let orphanMasters, !orphanMasters.isEmpty {
            print("warning: orphan master pids: \(orphanMasters.map { String($0.pid) }.joined(separator: ", "))")
        }
        if !staleSockets.isEmpty {
            print("warning: stale sockets: \(staleSockets.joined(separator: ", "))")
        }
        return 0
    }

    private static func persistedSessionIds() -> Set<String>? {
        guard FileManager.default.fileExists(atPath: Paths.statePath.path) else { return [] }
        guard let data = try? Data(contentsOf: Paths.statePath),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = root["projects"] as? [[String: Any]] else { return nil }
        return Set(projects.flatMap { project -> [String] in
            guard let sessions = project["sessions"] as? [[String: Any]] else { return [] }
            return sessions.compactMap { $0["id"] as? String }
        })
    }

    private static func instanceLockStatus() -> (pid: Int?, held: Bool) {
        let pid = (try? String(contentsOfFile: Paths.instanceLockPath, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let fd = open(Paths.instanceLockPath, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return (pid, false) }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return (pid, false)
        }
        return (pid, errno == EWOULDBLOCK || errno == EAGAIN)
    }

    // MARK: - attach (resume a session, incl. over SSH)

    private static func attachSession(_ args: [String]) -> Int32 {
        guard let dtach = Paths.dtachExecutable else {
            fail("dtach helper not found (resumability backend missing)")
            return 1
        }

        let parsed = parseFlags(args)
        let fm = FileManager.default
        let dir = Paths.sessionsDir
        let socks = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".sock") }
        let env = ProcessInfo.processInfo.environment
        let wanted = parsed.positionals.first
            ?? parsed.flags["session"]
            ?? Env.sessionId(env)

        let socketPath: String
        if let wanted = wanted, !wanted.isEmpty {
            if socks.contains("\(wanted).sock") {
                socketPath = Paths.dtachSocketPath(sessionId: wanted)
            } else {
                let matches = socks.filter { $0.hasPrefix(wanted) }
                if matches.count == 1 {
                    socketPath = dir.appendingPathComponent(matches[0]).path
                } else if matches.isEmpty {
                    fail("no session matching “\(wanted)” (try: copilot-projects ls)")
                    return 1
                } else {
                    fail("ambiguous “\(wanted)” — matches \(matches.count) sessions")
                    return 1
                }
            }
        } else if socks.count == 1 {
            socketPath = dir.appendingPathComponent(socks[0]).path
        } else {
            fail("specify a session id (copilot-projects ls to list)")
            return 1
        }

        guard fm.fileExists(atPath: socketPath) else {
            fail("session socket not found: \(socketPath)")
            return 1
        }

        // Replace this process with a dtach attach client (no -E, so Ctrl-\
        // detaches when used over SSH).
        let argv = [dtach, "-a", socketPath, "-r", "winch"]
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cargs.append(nil)
        execv(dtach, &cargs)
        fail("failed to launch dtach: \(String(cString: strerror(errno)))")
        return 1
    }

    // MARK: - flag parsing

    struct Parsed {
        var positionals: [String] = []
        var flags: [String: String] = [:]
    }

    static func parseFlags(_ args: [String]) -> Parsed {
        var out = Parsed()
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" {
                out.positionals.append(contentsOf: args[(i + 1)...])
                break
            }
            if a.hasPrefix("--") {
                let body = String(a.dropFirst(2))
                if let eq = body.firstIndex(of: "=") {
                    out.flags[String(body[..<eq])] = String(body[body.index(after: eq)...])
                } else if i + 1 < args.count && !args[i + 1].hasPrefix("--") {
                    out.flags[body] = args[i + 1]
                    i += 1
                } else {
                    out.flags[body] = ""   // boolean-ish flag
                }
            } else {
                out.positionals.append(a)
            }
            i += 1
        }
        return out
    }

    // MARK: - install-cli

    private static func installCLI(_ args: [String]) -> Int32 {
        let parsed = parseFlags(args)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = parsed.flags["dir"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".local/bin", isDirectory: true)
        do {
            print(try CLILauncher.install(in: dir))
            let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
            if !pathEnv.split(separator: ":").contains(Substring(dir.path)) {
                print("note: \(dir.path) is not on your PATH; add it to use `copilot-projects`.")
            }
            return 0
        } catch {
            fail("\(error)")
            return 1
        }
    }

    // MARK: - output

    private static func fail(_ message: String) {
        FileHandle.standardError.write(Data("copilot-projects: \(message)\n".utf8))
    }

    private static func printUsage() {
        let usage = """
        copilot-projects — project-organized terminal sessions

        Usage:
          copilot-projects                         Launch the app
          copilot-projects notify <title> [body]   Post a macOS notification
              [--title T] [--body B] [--session ID] [--project ID]
          copilot-projects list-projects           List projects and their status
          copilot-projects list-hosts              List available execution hosts, or each host's health and sessions as JSON
              [--json]
          copilot-projects session-host            Print the host a session runs on and its project's default host
              [--session ID]
          copilot-projects set-pull-requests       Name a session's pull requests, in place of the collected ones
              [--add] [URL | OWNER/REPO#N ...] [--session ID]
          copilot-projects ask-user "<one line>"   Leave the user a line on a session's row, or take it back
              | --clear   [--session ID]
          copilot-projects watch-pull-requests     Have a session told when a pull request is merged or closed
              [URL | OWNER/REPO#N ...] | --off   [--session ID]
          copilot-projects list-status (ls)        List per-session status + ids, or each session's facts as JSON
              [--json]
          copilot-projects attach [session]        Attach/resume a session (also works over SSH)
          copilot-projects new-project [name]      Create a project [--cwd DIR] [--default-host HOST]
          copilot-projects new-session             Add a session to a project [--cwd DIR] [--project ID] [--host HOST]
          copilot-projects new-copilot-session     Start Copilot with a prompt, idempotent by request id
              --project ID --request-id UUID --prompt-file PATH [--title T] [--host HOST] [--parent-session ID | --no-parent]
              [--model ID [--reasoning-effort LEVEL] [--context-tier default|long_context]]
              [--prompt-template NAME] [--autopilot] [--cwd DIR]
          copilot-projects resume-copilot-session  Resume an ended Copilot session in a new tab, idempotent by request id
              --project ID --request-id UUID --copilot-session ID
          copilot-projects send-session-prompt     Queue a prompt into an existing session, or steer its current task
              --session ID [--project ID] [--request-id UUID] [--steer] (--prompt TEXT | --prompt-file PATH)
          copilot-projects queued-prompts          List a session's queued prompts as JSON, or send one now or take it back
              --session ID [--project ID] [--send-now MESSAGE_ID | --remove MESSAGE_ID]
          copilot-projects ask-session             Ask a session's Copilot a side question and print its answer
              --session ID [--project ID] --question TEXT
          copilot-projects questions               List the questions a session's Copilot waits on, as JSON
              --session ID [--project ID] [--request-id ID]
          copilot-projects answer-question         Answer a form among them, and wait for the result
              --session ID [--project ID] --request-id ID (--values-file PATH | --decline)
          copilot-projects answer-child-questions  Have a session answer its child sessions' questions, or stop with --off
              --session ID [--project ID] [--off]
          copilot-projects set-parent-session      Group a session under a parent or ungroup it
              --session ID [--parent-session ID | --no-parent] [--project ID]
          copilot-projects set-default-host [host] Set default host for a project [--project ID]
          copilot-projects close-session           End an idle session that is not the selected tab
              --session ID [--project ID]
          copilot-projects restart-session         Ask an idle session's Copilot to run /restart
              --session ID [--project ID]
          copilot-projects reload-session-mcp      Ask an idle session's Copilot to run /mcp reload
              --session ID [--project ID]
          copilot-projects park-session            Park an idle session that is not on screen, and wait for the result
              --session ID [--project ID]
          copilot-projects unpark-session          Start a parked session's Copilot again, and wait until it takes a prompt
              --session ID [--project ID]
          copilot-projects list-session-models     List the models a session's Copilot can switch to, as JSON
              --session ID [--project ID]
          copilot-projects set-session-model       Switch a session's Copilot to another model, and wait for the result
              --session ID [--project ID] --model ID [--reasoning-effort LEVEL] [--context-tier default|long_context]
          copilot-projects rename-project <name>   Rename a project [--project ID]
          copilot-projects focus                   Focus a project/session [--project ID] [--session ID]
          copilot-projects ping                    Check the app is reachable
          copilot-projects screenshot [path]       Save a PNG of the app window
          copilot-projects remote [action]         Remote access: enable | disable | status (default)
          copilot-projects doctor                  Diagnose app/session/runtime state
          copilot-projects check-assets            Load packaged assets without launching the app
          copilot-projects version                 Print the installed version
          copilot-projects install-cli [--dir D]   Symlink this binary onto your PATH
          copilot-projects install-hooks           Install the Copilot CLI hook and the tracker
          copilot-projects uninstall-hooks         Remove the Copilot CLI hook and the tracker
          copilot-projects help                    Show this help

        Inside a copilot-projects terminal, COPILOT_PROJECTS_PROJECT / COPILOT_PROJECTS_SESSION are set,
        so notify targets the current session automatically.
        """
        print(usage)
    }
}
