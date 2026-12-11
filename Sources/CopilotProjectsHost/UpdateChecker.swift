import AppKit
import SwiftUI

/// Checks for a newer release shortly after launch, then every few hours, and when
/// asked from the menu. One check runs at a time.
@MainActor
final class UpdateChecker: ObservableObject {
    /// Nil where this build never checks: see `UpdateCheck.installed`.
    static let shared = UpdateCheck.installed().map(UpdateChecker.init)

    /// The newer release the last check that answered found.
    @Published private(set) var available: AvailableUpdate?
    private let check: UpdateCheck
    private var running: Task<UpdateCheckResult, Never>?
    private var answering = false

    init(check: UpdateCheck) {
        self.check = check
    }

    /// Checks `delay` from now and then every `interval`, for as long as the app runs.
    func start(after delay: Duration = .seconds(30), every interval: Duration = .seconds(4 * 60 * 60)) {
        Task { [weak self] in
            var wait = delay
            // This clock stands still while the Mac sleeps, so no check comes due at the
            // instant of waking, before the network is back.
            while (try? await SuspendingClock().sleep(until: .now.advanced(by: wait))) != nil, let self {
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

    /// Check for Updates…: checks now and answers in an alert. Chosen again before it
    /// has answered, it still answers once.
    func checkAndAnswer(
        present: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) async {
        guard !answering else { return }
        answering = true
        defer { answering = false }
        let alert = NSAlert()
        var page: URL?
        switch await checkNow() {
        case .upToDate:
            alert.messageText = "You’re up to date"
            alert.informativeText = "You have Copilot Projects \(check.version)."
        case .available(let update):
            alert.messageText = "Copilot Projects \(update.version) is available"
            alert.informativeText = "You have \(check.version)."
            alert.addButton(withTitle: "Open Release Page")
            alert.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
            page = update.page
        case .failed(let reason):
            alert.messageText = "Couldn’t Check for Updates"
            alert.informativeText = reason
        }
        // After the check this is a job of the main queue, and a modal alert run from it
        // would hold that queue, and with it terminal output and the control socket, until
        // it is answered. The run loop runs the alert instead.
        let response = await withCheckedContinuation { continuation in
            RunLoop.main.perform { continuation.resume(returning: MainActor.assumeIsolated { present(alert) }) }
        }
        if response == .alertFirstButtonReturn, let page { open(page) }
    }
}

/// The project rail's line for a newer release: it names the version, and choosing
/// it opens the release's page.
struct UpdateIndicator: View {
    @ObservedObject var updates: UpdateChecker
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }

    var body: some View {
        if let update = updates.available {
            Button {
                open(update.page)
            } label: {
                Label("v\(update.version) available", systemImage: "arrow.down.circle")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(StudioStyle.secondaryText)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
            }
            .buttonStyle(.borderless)
            .hoverHighlight()
            // The highlight's inset, taken back so the symbol sits under the version's first letter.
            .padding(.leading, -4)
            .help("Copilot Projects \(update.version) is available. Open its release page.")
        }
    }
}
