import Foundation

/// Does what a modal alert does while it is up: runs the run loop, for two seconds at most.
/// Answers whether a block given to the main queue, where terminal output and control
/// commands reach the app, ran meanwhile.
@MainActor
func nestedRunLoopServesTheMainQueue() -> Bool {
    let served = NSCountedSet()
    DispatchQueue.main.async { served.add("a block of the main queue") }
    let limit = Date().addingTimeInterval(2)
    while served.count == 0, Date() < limit { CFRunLoopRunInMode(.defaultMode, 0.01, true) }
    return served.count == 1
}
