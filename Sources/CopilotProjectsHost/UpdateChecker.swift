import AppKit
import SwiftUI

/// Checks for a newer release shortly after launch, then every few hours, and when
/// asked from the menu or the project rail, and installs one when the user chooses to.
/// One check and one install run at a time.
@MainActor
final class UpdateChecker: ObservableObject {
    typealias Present = @MainActor (NSAlert) -> NSApplication.ModalResponse

    /// Nil where this build never checks: see `UpdateCheck.installed`.
    static let shared = UpdateCheck.installed().map { UpdateChecker(check: $0) }

    /// What an install is doing, in the project rail's words.
    enum Phase: String {
        case downloading = "Downloading update…"
        case verifying = "Verifying update…"
        case installing = "Installing update…"
    }

    /// The newer release the last check that answered found.
    @Published private(set) var available: AvailableUpdate?
    /// What the install that runs is doing: nil while none does.
    @Published private(set) var phase: Phase?
    private let check: UpdateCheck
    private let installer: UpdateInstall
    private var running: Task<UpdateCheckResult, Never>?
    private var answering = false

    init(check: UpdateCheck, installer: UpdateInstall = UpdateInstall()) {
        self.check = check
        self.installer = installer
    }

    /// Checks `delay` from now and then every `interval`, for as long as the app runs. What
    /// the installer wrote is read now and before each check: it writes a success only
    /// once the new version runs, which is after that version's launch.
    func start(
        after delay: Duration = .seconds(30), every interval: Duration = .seconds(4 * 60 * 60),
        present: @escaping Present = { $0.runModal() }
    ) {
        Task { [weak self] in
            await self?.reportLastInstall(present: present)
            var wait = delay
            // This clock stands still while the Mac sleeps, so no check comes due at the
            // instant of waking, before the network is back.
            while (try? await SuspendingClock().sleep(until: .now.advanced(by: wait))) != nil, let self {
                await self.reportLastInstall(present: present)
                _ = await self.checkNow()
                wait = interval
            }
        }
    }

    /// The answer of a check made now, or of the one already running. A check that
    /// fails leaves what the last one found.
    func checkNow() async -> UpdateCheckResult {
        if let running { return await running.value }
        let task = Task { [check] in await check.run() }
        running = task
        let result = await task.value
        running = nil
        switch result {
        case .upToDate: available = nil
        case .available(let update): available = update
        case .failed: break
        }
        return result
    }

    /// Check for Updates…, and the project rail's line: checks now and answers in an alert,
    /// which offers a newer release. Chosen again before it has answered, or while an
    /// install runs, it does nothing more.
    func checkAndAnswer(
        present: @escaping Present = { $0.runModal() },
        open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
        quit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) async {
        guard !answering, phase == nil else { return }
        answering = true
        defer { answering = false }
        let result = await checkNow()
        // What the alert's button says is what it does: the obstacle is asked for once.
        let obstacle = installer.obstacle
        guard await answer(result, obstacle, present: present, open: open), case .available(let offered) = result else { return }
        guard obstacle == nil else { return open(offered.page) }
        await install(offered, present: present, open: open, quit: quit)
    }

    /// Shows the alert for `result`: whether its first button was chosen. A check that failed
    /// still leads to the page of the release an earlier one found.
    private func answer(
        _ result: UpdateCheckResult, _ obstacle: String?, present: @escaping Present, open: (URL) -> Void
    ) async -> Bool {
        // The page a failed check's alert leads to is the one known as the alert is built: a
        // check that ends while it is up may name another release, or none.
        let (chosen, page) = await Self.onRunLoop {
            let page = self.available?.page
            return (present(self.alert(for: result, obstacle)), page)
        }
        if case .failed = result, chosen == .alertSecondButtonReturn, let page { open(page) }
        return chosen == .alertFirstButtonReturn
    }

    private func alert(for result: UpdateCheckResult, _ obstacle: String?) -> NSAlert {
        let alert = NSAlert()
        switch result {
        case .upToDate:
            alert.messageText = "You’re up to date"
            alert.informativeText = "You have Copilot Projects \(check.version)."
        case .available(let update):
            alert.messageText = "Copilot Projects \(update.version) is available"
            if let obstacle {
                alert.informativeText = "You have \(check.version). \(obstacle) The release page has the download."
                alert.addButton(withTitle: "Open Release Page")
            } else {
                alert.informativeText = "You have \(check.version). Installing it quits Copilot Projects, Copilot Pull "
                    + "Requests and Copilot Notifications, and opens the new version. Sessions keep running meanwhile."
                alert.addButton(withTitle: "Install and Relaunch")
            }
            alert.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
        case .failed(let reason):
            alert.messageText = "Couldn’t Check for Updates"
            alert.informativeText = reason
            if available != nil {
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Open Release Page")
            }
        }
        return alert
    }

    /// Downloads and verifies the update, starts the installer and quits. A failure before
    /// the quit says why and leaves the app as it was.
    private func install(
        _ update: AvailableUpdate, present: @escaping Present, open: (URL) -> Void,
        quit: @escaping @MainActor () -> Void
    ) async {
        phase = .downloading
        do {
            let staged = try await installer.stage(update, from: check) { self.phase = .verifying }
            try installer.start(staged)
            phase = .installing
        } catch {
            phase = nil
            let alert = NSAlert()
            alert.messageText = "Couldn’t Install Copilot Projects \(update.version)"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Open Release Page")
            if await Self.onRunLoop({ present(alert) }) == .alertSecondButtonReturn { open(update.page) }
            return
        }
        await Self.onRunLoop(quit)
    }

    /// Reads what the installer wrote, once: an install that failed, or the session
    /// servers a finished one cost.
    func reportLastInstall(present: @escaping Present = { $0.runModal() }) async {
        // An app that has asked to quit for an install shows no alert, so it leaves the result to the next launch.
        guard phase == nil else { return }
        guard let written = try? String(contentsOf: installer.result, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: installer.result)
        var values: [String: String] = [:]
        for line in written.split(separator: "\n") {
            let pair = line.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { values[String(pair[0])] = String(pair[1]) }
        }
        let alert = NSAlert()
        switch (values["status"], values["lost"].flatMap { Int($0) }) {
        case ("failed", _):
            alert.messageText = "Copilot Projects \(values["version"] ?? "") Wasn’t Installed"
            alert.informativeText = values["reason"] ?? ""
        case ("installed", let lost?) where lost > 0:
            alert.messageText = "Copilot Projects Was Updated"
            alert.informativeText = lost == 1
                ? "1 session stopped running during the update." : "\(lost) sessions stopped running during the update."
        default:
            return
        }
        _ = await Self.onRunLoop { present(alert) }
    }

    /// Runs `body` from the run loop. After an await, the code of this class is a job of the
    /// main queue, and a nested run loop started from one (a modal alert, or the wait for
    /// the app's answer to a quit) holds that queue, and with it terminal output, the
    /// control socket and the app's own main-actor tasks, until it ends. Started from the
    /// run loop it holds none of them.
    private static func onRunLoop<Value>(_ body: @escaping @MainActor () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform { continuation.resume(returning: MainActor.assumeIsolated(body)) }
        }
    }
}

/// The project rail's line for a newer release: it names the version and offers it, and
/// says what an install is doing while one runs.
struct UpdateIndicator: View {
    @ObservedObject var updates: UpdateChecker
    var choose: (() -> Void)?

    var body: some View {
        if let words = updates.phase?.rawValue ?? updates.available.map({ "v\($0.version) available" }) {
            Button {
                if let choose { choose() } else { Task { await updates.checkAndAnswer() } }
            } label: {
                Label(words, systemImage: "arrow.down.circle")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(StudioStyle.secondaryText)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
            }
            .buttonStyle(.borderless)
            .hoverHighlight()
            // The highlight's inset, taken back so the symbol sits under the version's first letter.
            .padding(.leading, -4)
            .disabled(updates.phase != nil)
            .help(updates.available.map { "Copilot Projects \($0.version) is available." } ?? words)
        }
    }
}
