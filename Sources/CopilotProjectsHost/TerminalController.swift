import AppKit
import SwiftTerm
import CopilotProjectsCore
import CopilotProjectsProtocol

/// Owns a single SwiftTerm terminal + its child shell, and republishes the
/// process-delegate callbacks as plain closures. Deliberately NOT an
/// ObservableObject: the live NSView is kept out of the SwiftUI observation graph.
@MainActor
final class TerminalController: NSObject, ProcessTerminalViewDelegate {
    let sessionId: String
    let terminalView: ProjectsTerminalView
    /// In-memory recovery only; never resubmitted or written to workspace state.
    let startingPrompt: String?

    /// PID of the shell this terminal is running (0 until spawned). Used for the
    /// process-liveness check.
    var shellPID: pid_t {
        terminalView.process?.shellPid ?? 0
    }

    var onTitle: ((String) -> Void)?
    var onDirectory: ((String?) -> Void)?
    var onExit: ((Int32?) -> Void)?
    var onDeepLink: ((AppDeepLink) -> Void)?
    /// Consulted before relaunching after a launch failure; the model answers
    /// false once this controller no longer backs a live tab.
    var shouldRetryLaunch: (() -> Bool)?
    var retryDelay: (Int) -> Duration = TerminalController.launchRetryDelay(afterFailures:)

    private(set) var exited = false
    private var isDrainingForTermination = false
    /// True when a dtach master accepted this tab's socket before launch, so the
    /// view attached to a shell that outlived the previous app process. Its
    /// programs negotiated terminal modes with a view that no longer exists.
    private(set) var reattachedToExistingShell = false
    /// Sends `SIGCONT` to the session's Copilot processes that a fresh read finds not stopped.
    var continueCopilot: (_ sessionId: String) -> Void = { sessionId in
        Task.detached(priority: .userInitiated) {
            let snapshot = ProcessTree.snapshot(maxAge: .zero)
            ProcessTree.agentProcesses(agentNames: ["copilot"], in: snapshot, includingStopped: false)[sessionId]?
                .forEach { kill($0, SIGCONT) }
        }
    }
    /// Probes for a surviving master, then starts the process with the
    /// arguments this controller was created with.
    private var launch: (() -> Void)?
    private(set) var launchAttempts = 0
    private var launchFailures = 0
    private var launchRetry: Task<Void, Never>?
    private var launchRetired = false

    /// For rewriting keyboard input: only Copilot's footer layout counts, so shell
    /// text that mentions a hint cannot pass.
    @MainActor var showsCopilotFooter: Bool {
        !exited && copilotFooterActivity() != .unknown
    }

    @MainActor private func copilotFooterActivity() -> FooterActivity {
        guard let input = terminalView.terminalInputStateSnapshot() else { return .unknown }
        let snapshot = terminalView.terminalStateSnapshot()
        let rows = snapshot.dimensions.rows, cols = snapshot.dimensions.cols
        guard rows > 0, cols > 0 else { return .unknown }
        // Only the bottom band is footer chrome; output above it must not
        // promote an old idle footer or agent-authored text to activity evidence.
        let band = snapshot.visibleRows.filter { $0.row >= max(0, rows - 8) }
        let activity = Self.classifyCopilotFooterRows(band.map(\.text))
        if activity != .unknown {
            if let row = band.last(where: { !Self.isEmptyFooterRow($0.text) }) {
                Self.debugLog("activity sid=\(sessionId.prefix(8)) alt=\(input.isAlternateBuffer) row=\(row.row)/\(rows) -> \(activity)  [\(row.text.trimmingCharacters(in: .whitespaces).suffix(90))]")
            }
            return activity
        }
        Self.dumpLayoutOnce(sessionId: sessionId, snapshot: snapshot)
        return .unknown
    }

    /// One-shot diagnostic dump of the bottom rows when no footer was recognized.
    @MainActor static var dumpedSessions: Set<String> = []
    @MainActor static func dumpLayoutOnce(sessionId: String, snapshot: TerminalViewStateSnapshot) {
        guard FileManager.default.fileExists(atPath: "/tmp/copilot-projects-debug"),
              !dumpedSessions.contains(sessionId) else { return }
        dumpedSessions.insert(sessionId)
        let rows = snapshot.dimensions.rows, cols = snapshot.dimensions.cols
        debugLog("NO FOOTER sid=\(sessionId.prefix(8)) rows=\(rows) cols=\(cols); bottom non-empty rows:")
        for row in snapshot.visibleRows where row.row >= max(0, rows - 40) {
            let trimmed = row.text.replacingOccurrences(of: "\u{0}", with: " ").trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                let safe = String(trimmed.unicodeScalars.map { $0.value < 32 ? "?" : Character($0) })
                debugLog("  r\(row.row)| \(safe.suffix(112))")
            }
        }
    }

    nonisolated private static let modalFooterHints = [
        "esc cancel", "esc to cancel", "esc interrupt", "esc to interrupt",
        "esc again to cancel", "esc again to interrupt",
    ]

    /// Require whole Copilot footer labels, allowing a padded model/status column
    /// and ignoring the scrollbar gutter.
    nonisolated static func classifyCopilotFooterRows(_ rows: [String]) -> FooterActivity {
        let rows = rows.map(withoutScrollbarGutter).filter { !isEmptyFooterRow($0) }
        guard let footer = rows.last else { return .unknown }
        if hasModalHint(footer, allowStatusColumn: true) { return .working }
        // Busy footers can replace "Working" with an intent; require Copilot's spinner frames and control hint.
        if footer.range(
            of: #"(?i)(?:^|·)\s*[∙∘●◉◎○]\s+.+\s+(?:esc(?: esc)?|ctrl\+c) (?:again to )?(?:interrupt|cancel|edit prompt|stop agents|clear input|exit shell mode)(?:\s|·|$)"#,
            options: .regularExpression
        ) != nil { return .working }
        guard hasIdleFooterHints(footer) else { return .unknown }
        return rows.contains { hasModalHint($0) } ? .working : .idle
    }

    /// Only the footer may have trailing status text; other rows can be drafts.
    nonisolated private static func hasModalHint(_ row: String, allowStatusColumn: Bool = false) -> Bool {
        row.split(separator: "·").contains { part in
            let hint = part.trimmingCharacters(
                in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            ).lowercased()
            return modalFooterHints.contains { suffix in
                guard let range = hint.range(of: suffix),
                      hint[range.upperBound...].isEmpty
                        || (allowStatusColumn && hint[range.upperBound...].hasPrefix(" ")) else { return false }
                let prefix = hint[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                return prefix.isEmpty
                    || prefix.range(of: #"^[^\p{L}\p{N}]*working$"#, options: .regularExpression) != nil
            }
        }
    }

    nonisolated private static func hasIdleFooterHints(_ row: String) -> Bool {
        let parts = Set(row.lowercased().split(separator: "·").map {
            $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        })
        func hasLabel(_ label: String) -> Bool {
            parts.contains { $0 == label || $0.hasPrefix(label + " ") }
        }
        return hasLabel("tab next tab")
            || (hasLabel("/ commands")
                && (hasLabel("? help") || parts.contains { $0.hasPrefix("autopilot") }))
            || (hasLabel("@ files") && hasLabel("# issues"))
            || hasLabel("esc again to stop agents")
            || hasLabel("esc stop agents")
            || ["esc again to clear input", "esc again to rewind", "esc again to edit prompt"].contains(where: hasLabel)
            || (!parts.isDisjoint(with: ["interactive", "plan", "autopilot", "autopilot (limited)", "shell"])
                && ["allow all", "manual approval", "assisted permissions"].contains(where: hasLabel))
    }

    nonisolated private static func withoutScrollbarGutter(_ row: String) -> String {
        String(row.reversed().drop {
            $0.isWhitespace || ProjectsTerminalView.scrollbarGlyphs.contains($0)
        }.reversed())
    }

    nonisolated private static func isEmptyFooterRow(_ row: String) -> Bool {
        row.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        ).isEmpty
    }

    /// Append a diagnostic line, but only while `/tmp/copilot-projects-debug` exists
    /// (touch it to enable, rm to disable — no relaunch needed). Off by default; the
    /// message is `@autoclosure` so nothing is built when disabled.
    nonisolated static func debugLog(_ s: @autoclosure () -> String) {
        guard FileManager.default.fileExists(atPath: "/tmp/copilot-projects-debug") else { return }
        let line = "[\(Date())] \(s())\n"
        let path = "/tmp/copilot-projects-debug.log"
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile()
        } else {
            try? line.write(toFile: path, atomically: false, encoding: .utf8)
        }
    }

    init(sessionId: String, cwd: String, extraEnvironment: [String: String],
         dtachExecutable: String?, dtachSocket: String?, copilotSessionId: String? = nil,
         launchCopilotExecutable: String? = nil,
         launchCopilotInitialPrompt: String? = nil,
         launchCopilotModel: RemoteModelSelection? = nil,
         launchCopilotAutopilot: Bool = false,
         remoteHost: RemoteHostInfo? = nil,
         remoteWrapperExecutable: String? = Paths.remoteCopilotWrapperExecutable,
         kittyImageDiskStore: RemoteKittyImageDiskStore = .shared,
         view: ProjectsTerminalView? = nil) {
        self.sessionId = sessionId
        self.startingPrompt = launchCopilotInitialPrompt
        self.terminalView = view ?? ProjectsTerminalView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        super.init()
        terminalView.processDelegate = self
        terminalView.onDeepLink = { [weak self] deepLink in
            self?.onDeepLink?(deepLink)
        }
        // Make links clickable on a plain click. `.hover` makes BOTH explicit OSC 8
        // hyperlinks AND implicitly-detected bare URLs (http(s)://…) clickable: on
        // mouseUp SwiftTerm sets the hover range to the link under the cursor, then
        // opens it. `.always` only opens explicit OSC 8 links — but the Copilot CLI
        // mostly prints full bare URLs (PR links, etc.) which are implicit, so
        // `.always` left those dead. (Mouse reporting is off, so clicks aren't
        // swallowed by the agent TUI.) AppDelegate's mouseUp handler briefly flips
        // this to `.hoverWithModifier` when a selection is active, so dragging to
        // select a URL doesn't open it.
        terminalView.linkHighlightMode = .hover
        // Don't report mouse events to the program: a mouse-reporting TUI (a live
        // agent) would otherwise swallow click-drags, so you couldn't select text,
        // and SwiftTerm would clear any selection on each new line of output. With
        // reporting off, a plain drag selects and the selection survives streaming
        // output. The scroll wheel is still forwarded to the agent separately (see
        // ProjectsTerminalView.forwardScroll), so scrolling keeps working.
        terminalView.allowMouseReporting = false
        // The active session's terminal becomes first responder, which draws a blue
        // focus ring around it (a line along the top + right edges). The selected tab
        // already shows which session is active, so suppress the ring.
        terminalView.focusRingType = .none
        // Wires durable Kitty-image persistence for this exact session and
        // kicks off its async disk restore *before* `start(...)` below can
        // possibly spawn the shell/dtach process — so no live PTY byte can
        // ever reach `consumeProcessOutput` before restoration begins buffering it
        // (see `ProjectsTerminalView.configureImagePersistence`).
        terminalView.configureImagePersistence(sessionId: sessionId, diskStore: kittyImageDiskStore)
        // dtach replays nothing into a reattached view. By convention a full-screen program sets up
        // its terminal again when continued, and Copilot does. dtach's master copies output only to
        // a client that asked to attach, which this one does after its clear. That clear is waited
        // for: input written before the client sets raw mode is echoed ahead of it. What it writes
        // later came through the master or says it is ending, so the first of it continues Copilot.
        var cleared = false
        terminalView.onProcessOutput = { [weak self] output in
            guard let self, self.reattachedToExistingShell else { return true }
            if !cleared {
                guard let clear = output.firstRange(of: "\u{1b}[H\u{1b}[J".utf8) else { return false }
                cleared = true
                guard clear.upperBound < output.endIndex else { return false }
            }
            self.continueCopilot(self.sessionId)
            return true
        }
        launch = { [weak self] in
            guard let self else { return }
            // Before `start`: `dtach -A` makes a fresh master when none accepts.
            // Probe on every attempt: a failed launch can leave a master behind.
            self.reattachedToExistingShell = Self.attachesToExistingShell(
                dtachExecutable: dtachExecutable,
                dtachSocket: dtachSocket
            )
            self.launchAttempts += 1
            self.start(cwd: cwd, extraEnvironment: extraEnvironment,
                       dtachExecutable: dtachExecutable, dtachSocket: dtachSocket,
                       copilotSessionId: copilotSessionId,
                       launchCopilotExecutable: launchCopilotExecutable,
                       launchCopilotInitialPrompt: launchCopilotInitialPrompt,
                       launchCopilotModel: launchCopilotModel,
                       launchCopilotAutopilot: launchCopilotAutopilot,
                       remoteHost: remoteHost,
                       remoteWrapperExecutable: remoteWrapperExecutable)
        }
        launch?()
    }

    /// Mirrors `dtach -A`, which attaches only when a master accepts a connection
    /// and otherwise starts a fresh shell. A master drops this packetless probe
    /// without touching the pty.
    nonisolated static func attachesToExistingShell(
        dtachExecutable: String?,
        dtachSocket: String?
    ) -> Bool {
        guard dtachExecutable != nil, let dtachSocket else { return false }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(dtachSocket.utf8CString)
        // dtach reaches a longer path by changing directory, which would move this
        // whole process; settle for the socket still being there.
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            return FileManager.default.fileExists(atPath: dtachSocket)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            path.withUnsafeBytes { destination.copyMemory(from: $0) }
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    func markReattachedForTesting() {
        reattachedToExistingShell = true
    }

    private func start(cwd: String, extraEnvironment: [String: String],
                       dtachExecutable: String?, dtachSocket: String?,
                       copilotSessionId: String? = nil,
                       launchCopilotExecutable: String? = nil,
                       launchCopilotInitialPrompt: String? = nil,
                       launchCopilotModel: RemoteModelSelection? = nil,
                       launchCopilotAutopilot: Bool = false,
                       remoteHost: RemoteHostInfo? = nil,
                       remoteWrapperExecutable: String? = Paths.remoteCopilotWrapperExecutable) {
        let processEnv = ProcessInfo.processInfo.environment
        let shell = processEnv["SHELL"] ?? "/bin/zsh"
        let shellName = (shell as NSString).lastPathComponent

        // The Copilot CLI tags its process tree with per-session/loader/supervisor
        // env vars. If this app was launched from a copilot session (e.g.
        // `copilot ... --resume` that ran `open`), they leak in and get inherited by
        // every terminal — so a `copilot` started in a session believes it's a
        // managed/supervised child: its `/restart` shuts down (COPILOT_SUPERVISED)
        // or defers to the launcher's (wrong, often gone) loader instead of
        // re-spawning. Strip them so each session's copilot owns its own lifecycle.
        var env = Self.sessionEnvironment(from: processEnv)
        for (key, value) in extraEnvironment { env[key] = value }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        let dir = cwd.isEmpty ? Paths.defaultStartupDir : Paths.normalizedDirectory(cwd)

        var localProcessDir = dir
        let validCopilotSessionId = copilotSessionId.flatMap { Self.isSafeSessionId($0) ? $0 : nil }
        let remoteWrapper = launchCopilotExecutable ?? remoteWrapperExecutable
        if let remoteHost, !remoteHost.isLocal {
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: localProcessDir, isDirectory: &isDir) || !isDir.boolValue {
                localProcessDir = Paths.defaultStartupDir
            }
            env["COPILOT_PROJECTS_REMOTE_HOST"] = remoteHost.id
            if let sshTarget = remoteHost.sshTarget, !sshTarget.isEmpty {
                env["COPILOT_PROJECTS_REMOTE_TARGET"] = sshTarget
            }
            if let defaultCwd = remoteHost.defaultCwd, !defaultCwd.isEmpty {
                env["COPILOT_PROJECTS_REMOTE_DEFAULT_CWD"] = defaultCwd
            }
            env["COPILOT_PROJECTS_REMOTE_CWD"] = dir
            if remoteWrapper != nil, launchCopilotExecutable == nil, validCopilotSessionId == nil {
                env["COPILOT_PROJECTS_REMOTE_MODE"] = "shell"
            }
        }

        let envArray = env.map { "\($0.key)=\($0.value)" }
        let program: [String]
        if let remoteHost, !remoteHost.isLocal {
            let target = (remoteHost.sshTarget?.isEmpty == false) ? remoteHost.sshTarget! : remoteHost.id
            let remoteShellCmd = "cd -- \(Self.shellSingleQuote(dir)) 2>/dev/null || cd \"$HOME/Repos\" 2>/dev/null || cd; TERM=xterm-256color COLORTERM=truecolor TERM_PROGRAM=ghostty exec \"${SHELL:-/bin/bash}\" -l"
            let sshShell = "/usr/bin/ssh -tt \(Self.shellSingleQuote(target)) \(Self.shellSingleQuote(remoteShellCmd))"
            let retry = "run() { while ! \"$@\"; do printf '\\n[Copilot Projects] remote session failed; press Return to retry.\\n'; read -r _ || exit 1; done; }; "
            let script: String
            if let wrapper = remoteWrapper {
                let arguments = Self.remoteWrapperArguments(
                    resumeSessionId: validCopilotSessionId,
                    launchesCopilot: launchCopilotExecutable != nil,
                    initialPrompt: launchCopilotInitialPrompt,
                    model: launchCopilotModel,
                    autopilot: launchCopilotAutopilot
                )
                let command = Self.profiledCopilotCommand(wrapper, arguments: arguments)
                let postExit = (launchCopilotExecutable != nil || validCopilotSessionId != nil)
                    ? "; run \(sshShell)" : ""
                script = "\(retry)run \(command)\(postExit)"
            } else if validCopilotSessionId != nil {
                script = "\(retry)run /bin/sh -c 'printf \"%s\\n\" \"Remote Copilot resume requires the remote wrapper.\" >&2; exit 1'"
            } else {
                script = "\(retry)run \(sshShell)"
            }
            program = [shell, "-l", "-c", "exec /bin/sh -c \(Self.shellSingleQuote(script))"]
        } else {
            program = Self.startupProgram(
                shell: shell,
                copilotSessionId: copilotSessionId,
                resumeCopilotExecutable: launchCopilotExecutable ?? Paths.copilotExecutable,
                launchCopilotExecutable: launchCopilotExecutable,
                launchCopilotInitialPrompt: launchCopilotInitialPrompt,
                launchCopilotModel: launchCopilotModel,
                launchCopilotAutopilot: launchCopilotAutopilot
            )
        }

        if let dtach = dtachExecutable, let socket = dtachSocket {
            // Resumable: dtach owns the shell PTY and survives app quit.
            //   -A attach-or-create, -r winch redraw-on-attach,
            //   -z no suspend key, -E no detach key (fully raw → keyboard passthrough).
            // The program after -E only runs when dtach CREATES a fresh master. On
            // reattach (app quit→relaunch with the master still alive) it's ignored,
            // so a normal relaunch never re-runs it. After a reboot kills the master,
            // dtach -A recreates it and the program runs — so an agent tab with a
            // recorded Copilot session id auto-resumes THAT exact session, and a
            // freshly-created remote session launches Copilot once, then both drop to
            // a normal login shell when the agent exits.
            terminalView.startProcess(
                executable: dtach,
                args: ["-A", socket, "-r", "winch", "-z", "-E"] + program,
                environment: envArray,
                execName: nil,
                currentDirectory: localProcessDir
            )
        } else if let remoteHost, !remoteHost.isLocal {
            terminalView.startProcess(
                executable: program[0],
                args: Array(program.dropFirst()),
                environment: envArray,
                execName: nil,
                currentDirectory: localProcessDir
            )
        } else {
            // Fallback (no dtach helper): direct login shell, not resumable.
            terminalView.startProcess(
                executable: shell,
                args: [],
                environment: envArray,
                execName: "-\(shellName)",
                currentDirectory: localProcessDir
            )
        }

        // Mark this terminal's pty master close-on-exec so the NEXT session's dtach
        // (a fork+exec) doesn't inherit it. SwiftTerm protects its private write
        // descriptor separately. Both handles must be close-on-exec so later
        // children cannot keep abandoned terminals open after an app restart.
        if let childfd = terminalView.process?.childfd, childfd >= 0 {
            _ = fcntl(childfd, F_SETFD, FD_CLOEXEC)
        }
    }

    func terminate() {
        retireLaunch()
        terminalView.kittyImageCapture.disablePersistence()
        terminalView.cancelImageRestore()
        terminalView.terminate()
    }

    @MainActor
    func beginTerminationDrain() {
        retireLaunch()
        isDrainingForTermination = true
        terminalView.flushImageRestoreBufferForTermination()
    }

    /// Stops any future relaunch; the current process is left to its caller.
    private func retireLaunch() {
        launchRetired = true
        launchRetry?.cancel()
        launchRetry = nil
        terminalView.onProcessOutput = nil // dtach's client prints a last line when it is ended.
    }

    private var canRetryLaunch: Bool {
        !launchRetired && shouldRetryLaunch?() != false
    }

    /// Resource exhaustion that can clear on its own (process, memory,
    /// descriptor, or pseudo-terminal limits). Other launch failures would fail
    /// the same way again.
    nonisolated static func isTransientLaunchFailure(_ error: LocalProcessError) -> Bool {
        switch error {
        case .forkFailed(let code), .writeChannelFailed(let code):
            return [EAGAIN, ENOMEM, EMFILE, ENFILE, ENXIO].contains(code)
        default:
            return false
        }
    }

    /// 1, 2, 4, … seconds, capped at a minute.
    nonisolated static func launchRetryDelay(afterFailures failures: Int) -> Duration {
        .seconds(min(60, 1 << min(max(failures - 1, 0), 6)))
    }

    @MainActor
    func finishTerminationDrain() async {
        await waitForTerminalOutputToQuiesce(maxTicks: 50)
        terminalView.terminate()
        await waitForTerminalOutputToQuiesce(maxTicks: 10)
        terminalView.kittyImageCapture.disablePersistence()
        terminalView.cancelImageRestore()
        isDrainingForTermination = false
    }

    @MainActor
    private func waitForTerminalOutputToQuiesce(maxTicks: Int) async {
        var lastGeneration = terminalView.remoteContentGeneration
        var quietTicks = 0
        for _ in 0 ..< maxTicks {
            try? await ContinuousClock().sleep(until: .now.advanced(by: .milliseconds(20)))
            let generation = terminalView.remoteContentGeneration
            if generation == lastGeneration {
                quietTicks += 1
                if quietTicks >= 3 { break }
            } else {
                lastGeneration = generation
                quietTicks = 0
            }
        }
    }

    /// Whether a recorded Copilot session id is a strict UUID (the form
    /// `copilot --resume` expects). Rejects anything else before it's interpolated
    /// into the shell command.
    nonisolated static func isSafeSessionId(_ s: String) -> Bool {
        UUID(uuidString: s) != nil
    }

    nonisolated static func resumeCommand(
        sessionId: String,
        executable: String = "copilot"
    ) -> String {
        profiledCopilotCommand(
            executable,
            arguments: ["--resume=\(sessionId)"]
        )
    }

    /// Copilot loader/supervisor env vars that leak in when this app was itself
    /// launched from a Copilot session. They must be stripped from every spawned
    /// session's environment: otherwise a `copilot` started inside one believes
    /// it's a managed/supervised child, so `COPILOT_SUPERVISED` makes its
    /// `/restart` shut down instead of re-spawn, and the loader vars make it defer
    /// to a launcher that's usually gone.
    nonisolated static let leakedCopilotEnvKeys: Set<String> = [
        "COPILOT_LOADER_PID", "COPILOT_RUN_APP", "COPILOT_DETACHED_SESSION",
        "COPILOT_DETACHED_PARENT_SESSION_ID", "COPILOT_DETACHED_PARENT_ENGAGEMENT_ID",
        "COPILOT_AGENT_SESSION_ID", "COPILOT_CONNECTION_TOKEN", "COPILOT_SHUTDOWN_FLUSH",
        "COPILOT_CLI", "COPILOT_CLI_BINARY_VERSION", "COPILOT_SUPERVISED",
    ]

    /// Returns `base` with the leaked Copilot loader/supervisor vars removed. Pure
    /// so the stripping can be unit-tested without spawning a process.
    nonisolated static func sessionEnvironment(
        from base: [String: String]
    ) -> [String: String] {
        var env = base
        for key in leakedCopilotEnvKeys { env.removeValue(forKey: key) }
        return env
    }

    /// Copilot currently enables inline images for Ghostty-compatible terminals.
    /// Scope that profile to Copilot itself so unrelated TUIs keep the real terminal
    /// identity, while Copilot and its `/restart` descendants inherit the profile.
    nonisolated static func profiledCopilotCommand(
        _ executable: String,
        arguments: [String]
    ) -> String {
        let script = #"unset TERM_PROGRAM_VERSION; TERM_PROGRAM=ghostty exec "$0" "$@""#
        let operands = ([executable] + arguments).map(shellSingleQuote).joined(separator: " ")
        return "/bin/sh -c \(shellSingleQuote(script)) \(operands)"
    }

    /// The dtach `-E` program: the argv run only when dtach creates a FRESH master.
    /// A recorded Copilot session id always wins (resume takes precedence over a
    /// one-shot launch), so a resumed tab never double-launches; otherwise a valid
    /// absolute launch executable starts Copilot once; otherwise a plain login shell.
    /// Pure/static so precedence can be unit-tested without spawning anything.
    nonisolated static func startupProgram(
        shell: String,
        copilotSessionId: String?,
        resumeCopilotExecutable: String? = nil,
        launchCopilotExecutable: String?,
        launchCopilotInitialPrompt: String? = nil,
        launchCopilotModel: RemoteModelSelection? = nil,
        launchCopilotAutopilot: Bool = false
    ) -> [String] {
        if let cid = copilotSessionId, isSafeSessionId(cid) {
            // Quote the shell path (spaces/apostrophes) and warn — without blocking
            // the shell fallback — if the session can't be resumed (e.g. deleted).
            let resume = resumeCommand(
                sessionId: cid,
                executable: resumeCopilotExecutable ?? "copilot"
            )
                + " || printf '\\n[Copilot Projects] could not resume Copilot session \(cid)\\n'"
            return [shell, "-l", "-c", "\(resume); exec \(shellSingleQuote(shell)) -l"]
        }
        if let executable = launchCopilotExecutable, !executable.isEmpty {
            return [shell, "-l", "-c", launchCommand(
                executable: executable,
                shell: shell,
                initialPrompt: launchCopilotInitialPrompt,
                model: launchCopilotModel,
                autopilot: launchCopilotAutopilot
            )]
        }
        return [shell, "-l"]
    }

    /// Copilot's own launch flags for a model chosen when the session is created. Each
    /// is one argument, so a model id is never read as an option of its own.
    nonisolated static func modelArguments(_ model: RemoteModelSelection?) -> [String] {
        guard let model else { return [] }
        return ["--model=\(model.modelId)"]
            + (model.reasoningEffort.map { ["--reasoning-effort=\($0)"] } ?? [])
            + (model.contextTier.map { ["--context=\($0)"] } ?? [])
    }

    /// What the remote wrapper is run with: the recorded session to resume, or for a
    /// first launch of Copilot, its launch flags and its prompt. A plain terminal's
    /// wrapper gets nothing, and opens a shell.
    nonisolated static func remoteWrapperArguments(
        resumeSessionId: String?, launchesCopilot: Bool, initialPrompt: String?, model: RemoteModelSelection?,
        autopilot: Bool = false
    ) -> [String] {
        if let resumeSessionId { return ["--resume=\(resumeSessionId)"] }
        guard launchesCopilot else { return [] }
        return launchArguments(initialPrompt: initialPrompt, model: model, autopilot: autopilot)
    }

    /// What Copilot is first launched with: the model's flags, `--autopilot` when the
    /// session starts in autopilot, then the prompt if it has one.
    nonisolated static func launchArguments(
        initialPrompt: String?, model: RemoteModelSelection?, autopilot: Bool = false
    ) -> [String] {
        let flags = modelArguments(model) + (autopilot ? ["--autopilot"] : [])
        guard let initialPrompt, !initialPrompt.isEmpty else { return flags }
        return flags + ["--interactive", initialPrompt]
    }

    /// One-shot launch of the absolute Copilot executable, then drop to a login
    /// shell. The executable is shell-single-quoted so spaces/apostrophes in the
    /// path can't break the command; a launch failure prints a message but still
    /// hands the tab a usable shell. Pure/static for command-building tests.
    nonisolated static func launchCommand(
        executable: String,
        shell: String,
        initialPrompt: String? = nil,
        model: RemoteModelSelection? = nil,
        autopilot: Bool = false
    ) -> String {
        profiledCopilotCommand(
            executable, arguments: launchArguments(initialPrompt: initialPrompt, model: model, autopilot: autopilot))
            + " || printf '\\n[Copilot Projects] could not launch Copilot\\n';"
            + " exec \(shellSingleQuote(shell)) -l"
    }

    /// POSIX single-quote a string for safe interpolation into a shell command:
    /// wrap in single quotes, and emit any embedded quote as `'\''`. Used for the
    /// shell path in the resume command so spaces or apostrophes can't break it.
    nonisolated static func shellSingleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - ProcessTerminalViewDelegate

    func setTerminalTitle(source: ProcessTerminalView, title: String) {
        onTitle?(title)
    }

    func hostCurrentDirectoryUpdate(source: ProcessTerminalView, directory: String?) {
        onDirectory?(directory)
    }

    func processTerminated(source: ProcessTerminalView, exitCode: Int32?) {
        if !isDrainingForTermination {
            terminalView.kittyImageCapture.disablePersistence()
            terminalView.cancelImageRestore()
        }
        exited = true
        onExit?(exitCode)
    }

    /// No process started, so this is not an exit: keep the tab (and its session
    /// artifacts) and relaunch into the same view once the resource shortage
    /// may have cleared. The view has already printed the error.
    func processFailedToStart(source: ProcessTerminalView, error: LocalProcessError) {
        guard Self.isTransientLaunchFailure(error), canRetryLaunch else { return }
        launchFailures += 1
        if launchFailures == 1 {
            terminalView.feed(text: "Retrying automatically.\r\n")
        }
        let delay = retryDelay(launchFailures)
        launchRetry?.cancel()
        launchRetry = Task { [weak self] in
            try? await ContinuousClock().sleep(until: .now.advanced(by: delay))
            guard let self, !Task.isCancelled, self.canRetryLaunch else { return }
            self.launchRetry = nil
            self.launch?()
        }
    }
}
