import Foundation

/// Runs `body` from the run loop.
///
/// The main-actor code of a task runs as a job of the main queue, as does a block given
/// to that queue. A nested run loop started from such a job (a modal alert, or the wait
/// for the app's answer to a quit) holds the queue until it ends, and with it terminal
/// output, the control socket and the app's own main-actor tasks. Started from the run
/// loop it holds none of them.
///
/// `body` runs in the run loop's default mode only. While a menu or another modal dialog
/// is up it waits, and the caller with it, until that one ends. So nothing such a loop
/// waits for, like the app's answer to a quit, may await this.
@MainActor
func onRunLoop<Value>(_ body: @escaping @MainActor () -> Value) async -> Value {
    await withCheckedContinuation { continuation in
        RunLoop.main.perform { continuation.resume(returning: MainActor.assumeIsolated(body)) }
    }
}
