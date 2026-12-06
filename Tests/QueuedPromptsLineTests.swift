import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// The line a session's row draws while prompts wait in Copilot's queue for it.
@MainActor
final class QueuedPromptsLineTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func queued(_ id: String) -> RemotePendingMessage {
        RemotePendingMessage(messageId: id, text: "Next", mode: .enqueue)
    }

    /// A steer that Copilot has not put into the running turn yet, as a tracker lists it.
    private let steer = RemotePendingMessage(messageId: "steering-0", text: "Now", mode: .immediate)

    /// A tracker's reading between turns with `pending` in Copilot's queue. With `listed` false it lacks the
    /// capability that offers the list but keeps the list, which no tracker writes: it shows what the row reads.
    private func reading(_ pending: [RemotePendingMessage], listed: Bool = true) -> AgentActivitySnapshot {
        var reading = AgentActivitySnapshot.tracker(processing: false)
        reading.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64((Date().timeIntervalSince1970 - 1) * 1_000),
            capabilities: listed ? [RemotePendingMessage.capability] : [], sendReady: true,
            pendingMessages: pending.isEmpty ? nil : pending)
        return reading
    }

    private func row(_ reading: AgentActivitySnapshot?) -> SessionRow {
        var session = Session(id: "s", title: "Row", cwd: root.path)
        session.agentActivity = reading
        return SessionRow(session: session, isActive: false, onSelect: {}, onClose: {})
    }

    private func height(_ row: SessionRow) -> CGFloat {
        NSHostingView(rootView: row.frame(width: 224)).fittingSize.height
    }

    /// What AppKit draws of a hosted view, once SwiftUI has taken in what changed.
    private func picture(of host: NSView) throws -> Data {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testTheRowDrawsALineThatSaysHowManyPromptsAreQueuedAndNoneForASteerOrAnUnlistedQueue() {
        let none = row(reading([]))
        let one = row(reading([queued("a")]))
        let three = row(reading([queued("a"), queued("b"), queued("c")]))
        XCTAssertNil(none.queuedLine)
        XCTAssertEqual(one.queuedLine, "1 queued")
        XCTAssertEqual(three.queuedLine, "3 queued")

        // The line is drawn under the name, so the row is a line taller, and as tall as it was without one.
        XCTAssertGreaterThan(height(one), height(none) + 10)
        XCTAssertEqual(height(three), height(one))
        XCTAssertEqual(height(none), height(row(nil)))

        // The row is drawn again when the number changes.
        XCTAssertFalse(none == one)
        XCTAssertFalse(one == three)

        // A steer on its way into the turn is not counted, alone or beside a queued prompt.
        XCTAssertNil(row(reading([steer])).queuedLine)
        XCTAssertEqual(height(row(reading([steer]))), height(none))
        XCTAssertEqual(row(reading([steer, queued("a")])).queuedLine, "1 queued")

        // A tracker that offers no list of the queue does not say that a prompt is queued.
        XCTAssertNil(row(reading([queued("a")], listed: false)).queuedLine)
        XCTAssertEqual(height(row(reading([queued("a")], listed: false))), height(none))
    }

    func testTheRowTellsVoiceOverHowManyPromptsAreQueued() {
        func status(_ pending: [RemotePendingMessage], listed: Bool = true) -> String {
            row(reading(pending, listed: listed)).accessibilityStatus
        }
        XCTAssertEqual(status([]), "Idle")
        XCTAssertEqual(status([queued("a")]), "Idle, 1 prompt queued")
        XCTAssertEqual(status([queued("a"), queued("b"), steer]), "Idle, 2 prompts queued")
        XCTAssertEqual(status([steer]), "Idle")
        XCTAssertEqual(status([queued("a")], listed: false), "Idle")
    }

    func testTheSessionListDrawsTheLineWhenTheAppLearnsOfAQueueAndIsAsBeforeWhenTheQueueEmpties() throws {
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(
            projects: [Project(
                id: "p", name: "Project", cwd: root.path,
                sessions: [Session(id: "s", title: "Row", cwd: root.path)], selectedSessionId: "s")],
            selectedProjectId: "p"))
        let model = AppModel(
            stateRepository: repository, isAppActive: { false },
            agentActivityDirectory: root, resumeMarkerDirectory: root, availableHostsProvider: { [.local] },
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")),
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")))
        // The window is never shown.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 224, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: true)
        let list = NSHostingView(
            rootView: SessionBrowser(model: model, menu: model.menuState, showsProjects: .constant(true)))
        window.contentView = list
        defer { window.contentView = nil }
        /// What the list draws once the session's tracker has published `pending`.
        func drawn(_ pending: [RemotePendingMessage]) throws -> Data {
            try model.publishTracker(reading(pending), sessionId: "s")
            return try picture(of: list)
        }

        let none = try drawn([])
        XCTAssertEqual(try drawn([]), none)
        let one = try drawn([queued("a")])
        XCTAssertNotEqual(one, none)
        XCTAssertNotEqual(try drawn([queued("a"), queued("b")]), one, "the line says how many")
        XCTAssertEqual(try drawn([steer]), none)
        XCTAssertEqual(try drawn([]), none)
    }
}
