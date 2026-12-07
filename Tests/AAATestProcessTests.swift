import AppKit
import XCTest

/// Sets the test process up before any other test runs, which is why its name sorts first.
///
/// AppKit animates every window a test shows, on worker threads, and one animation per window never
/// ends: it keeps its thread for the rest of the process. A process gets five such threads per core
/// and at least 64, so on a Mac with twelve cores or fewer the 64th window left none, and the next
/// test that needed one waited without end. A run filtered to other classes does not come here and
/// keeps the animations, which matters only to a run that shows that many windows.
final class AAATestProcessTests: XCTestCase {
    override class func setUp() {
        // In the argument domain the setting comes before the user's own and is not written to disk.
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["NSAutomaticWindowAnimationsEnabled"] = false
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    func testWindowsShownByTestsLeaveTheProcessItsWorkerThreads() {
        var limit: Int32 = 0
        var size = MemoryLayout<Int32>.size
        XCTAssertEqual(sysctlbyname("kern.wq_max_constrained_threads", &limit, &size, nil, 0), 0)
        _ = NSApplication.shared
        // One window more than the process may have such threads.
        let windows = (0...limit).map { _ in
            NSWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: 40, height: 40),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
        }
        defer { windows.forEach { $0.close() } }
        for window in windows {
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
        }
        // The animations start once the run loop has turned.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let worked = expectation(description: "a global queue still has a thread to run a block on")
        DispatchQueue.global().async { worked.fulfill() }
        wait(for: [worked], timeout: 5)
    }
}
