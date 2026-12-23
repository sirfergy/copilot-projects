import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

final class SessionRowMenuTests: XCTestCase {
    /// SwiftUI rewrites an open menu's items each time a body that builds them runs, and AppKit
    /// then closes the submenu that is open. So a session row's menu is built from what is true
    /// at the right-click, and its items stand until it closes, whatever the sessions do.
    @MainActor
    func testOpenRowMenuKeepsItsItemsUntilItClosesAndTheNextRightClickBuildsThemAgain() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var sessions = ["Row", "Parent", "Other", "Child"].map { Session(title: $0, cwd: root.path) }
        sessions[3].parentSessionId = sessions[1].id
        let project = Project(name: "Project", cwd: root.path, sessions: sessions, selectedSessionId: sessions[0].id)
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
        let model = AppModel(
            stateRepository: repository, agentActivityDirectory: root, resumeMarkerDirectory: root,
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")))

        // Nothing is shown: the window is never ordered in, and the menu is asked for, opened and
        // closed the way AppKit does those, without being put on screen.
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 320, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(
            rootView: SessionBrowser(model: model, menu: model.menuState, showsProjects: .constant(true)))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()

        /// The menu a right-click on the first row that offers `title` gets: the app publishes the model on
        /// a right-click, SwiftUI updates if it gets to, and AppKit asks the views under the pointer for
        /// their menu.
        func rightClickTheFirstRow(offering title: String = "End Session", updating: Bool = true) throws -> NSMenu {
            model.objectWillChange.send()
            if updating { host.layoutSubtreeIfNeeded() }
            return try menuOfTheFirstRow(in: host, window: window, offering: title)
        }
        func parents(in menu: NSMenu) -> [String]? {
            menu.items.first { $0.title == "Group Under Parent" }?.submenu?.items.map(\.title)
        }
        func isEnabled(_ title: String, in menu: NSMenu) -> Bool? {
            menu.items.first { $0.title == title }?.isEnabled
        }

        // The row's session can be restarted, and renamed once it has a terminal.
        var activity = AgentActivitySnapshot.tracker(processing: false)
        activity.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000),
            capabilities: [RemoteSessionActionKind.restart.rawValue, RemoteSessionActionKind.rename.rawValue],
            sendReady: true, restartRequested: false)
        model.projects[0].sessions[0].agentActivity = activity
        XCTAssertEqual(isEnabled("Rename…", in: try rightClickTheFirstRow()), false)

        // A session's terminal is not published with the model, so the right-click judges the items.
        model.controllers[sessions[0].id] = TerminalController(
            sessionId: sessions[0].id, cwd: root.path, extraEnvironment: [:], dtachExecutable: nil, dtachSocket: nil,
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")))
        defer { model.detachAllClients() }
        let menu = try rightClickTheFirstRow()
        XCTAssertEqual(isEnabled("Rename…", in: menu), true)
        XCTAssertEqual(isEnabled("Restart Session", in: menu), true)
        XCTAssertEqual(parents(in: menu), ["Parent", "Other"])

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        menu.delegate?.menuWillOpen?(menu)
        var changes = 0
        let shown = [menu] + menu.items.compactMap(\.submenu)
        let observers = [
            NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification, NSMenu.didChangeItemNotification,
        ].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: nil) { note in
                if shown.contains(where: { $0 === note.object as? NSMenu }) { changes += 1 }
            }
        }
        defer { observers.forEach(NotificationCenter.default.removeObserver) }
        /// How many times SwiftUI's next update changes an item of the open menu or of its submenu.
        func itemChanges() -> Int {
            changes = 0
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            return changes
        }
        // SwiftUI rewrites the menu once in its first update after the menu opens.
        _ = itemChanges()
        XCTAssertEqual(itemChanges(), 0, "nothing changed")

        model.objectWillChange.send()
        XCTAssertEqual(itemChanges(), 0, "the model published")
        model.projects[0].sessions[2].status = .running
        XCTAssertEqual(itemChanges(), 0, "another session began to work")
        model.projects[0].sessions[0].status = .running
        XCTAssertEqual(itemChanges(), 0, "the row's session began to work")
        model.projects[0].sessions[1].title = "Renamed"
        XCTAssertEqual(itemChanges(), 0, "a session it can be grouped under was renamed")
        XCTAssertEqual(isEnabled("Restart Session", in: menu), true)
        XCTAssertEqual(parents(in: menu), ["Parent", "Other"])

        menu.delegate?.menuDidClose?(menu)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)

        // A right-click that closes a menu can open the next before SwiftUI has updated. That menu is
        // built from the last render, and its first update while it is open builds it again.
        let second = try rightClickTheFirstRow(updating: false)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: second)
        second.delegate?.menuWillOpen?(second)
        _ = itemChanges()
        XCTAssertEqual(parents(in: second), ["Renamed", "Other"])
        second.delegate?.menuDidClose?(second)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: second)

        let reopened = try rightClickTheFirstRow()
        XCTAssertEqual(isEnabled("Restart Session", in: reopened), false)
        XCTAssertEqual(parents(in: reopened), ["Renamed", "Other"])

        // An item does what its label says, or nothing. A session grouped under a parent while the
        // parent's menu is open expands it, and the menu still offers to expand it.
        let parent = try rightClickTheFirstRow(offering: "Expand Children")
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: parent)
        parent.delegate?.menuWillOpen?(parent)
        _ = itemChanges()
        model.groupSessionUnderParent(
            projectId: project.id, sessionId: sessions[2].id, parentSessionId: sessions[1].id)
        _ = itemChanges()
        let expand = parent.item(withTitle: "Expand Children")
        parent.delegate?.menuDidClose?(parent)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: parent)
        parent.performActionForItem(at: parent.index(of: try XCTUnwrap(expand)))
        XCTAssertTrue(model.isParentSessionExpanded(sessions[1].id))
        // With a label that is current it does what the label says.
        let fresh = try rightClickTheFirstRow(offering: "Collapse Children")
        fresh.performActionForItem(at: fresh.indexOfItem(withTitle: "Collapse Children"))
        XCTAssertFalse(model.isParentSessionExpanded(sessions[1].id))
    }

    /// A project's Default Model lists what another project's session reports after the menu was first built.
    /// Choosing a model sets the project's default, which stays shown once no list includes it, and Copilot
    /// Settings clears it.
    @MainActor
    func testProjectDefaultModelMenuListsLaterModelsAndSetsAndClearsTheDefault() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [
            Project(id: "p1", name: "Empty", cwd: root.path),
            Project(id: "p2", name: "Busy", cwd: root.path, sessions: [Session(title: "Copilot", cwd: root.path)]),
        ], selectedProjectId: "p1"))
        let model = AppModel(
            stateRepository: repository, agentActivityDirectory: root, resumeMarkerDirectory: root,
            availableHostsProvider: { [.local] },
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")))
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 280, height: 300),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SidebarView(model: model))
        window.contentView = host
        defer { window.contentView = nil }
        func rightClickTheFirstProject() throws -> NSMenu {
            model.objectWillChange.send()
            host.layoutSubtreeIfNeeded()
            return try menuOfTheFirstRow(in: host, window: window, offering: "Default Model")
        }
        func models(in menu: NSMenu) -> [String]? { menu.item(withTitle: "Default Model")?.submenu?.items.map(\.title) }
        func choose(_ title: String, in menu: NSMenu) throws {
            let submenu = try XCTUnwrap(menu.item(withTitle: "Default Model")?.submenu)
            submenu.performActionForItem(at: submenu.indexOfItem(withTitle: title))
        }

        XCTAssertEqual(models(in: try rightClickTheFirstProject()), ["Copilot Settings", "No models listed yet"])
        var listing = AgentActivitySnapshot.tracker(processing: nil)
        listing.availableModels = [TrackedAvailableModel(id: "fast", name: "Fast")]
        model.projects[1].sessions[0].agentActivity = listing
        let listed = try rightClickTheFirstProject()
        XCTAssertEqual(models(in: listed), ["Copilot Settings", "", "Fast"])
        try choose("Fast", in: listed)
        XCTAssertEqual(model.projects[0].defaultModelId, "fast")
        model.projects[1].sessions[0].agentActivity = nil
        let unlisted = try rightClickTheFirstProject()
        XCTAssertEqual(models(in: unlisted), ["Copilot Settings", "fast (not listed)", "No models listed yet"])
        try choose("Copilot Settings", in: unlisted)
        XCTAssertNil(model.projects[0].defaultModelId)
    }

    /// The item marks the sessions of the project whose row was right-clicked, not of the one shown.
    @MainActor
    func testProjectRowMenuMarksAllOfThatProjectsSessionsAsRead() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func session() -> Session { Session(title: "Copilot", cwd: root.path) }
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [
            Project(id: "p1", name: "Clicked", cwd: root.path, sessions: [session(), session()]),
            Project(id: "p2", name: "Shown", cwd: root.path, sessions: [session()]),
        ], selectedProjectId: "p2"))
        let model = AppModel(
            stateRepository: repository, agentActivityDirectory: root, resumeMarkerDirectory: root,
            availableHostsProvider: { [.local] },
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")))
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 280, height: 300),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SidebarView(model: model))
        window.contentView = host
        defer { window.contentView = nil }
        model.projects[0].sessions[0].hasUnread = true
        model.projects[0].sessions[1].finishedUnseen = true
        model.projects[1].sessions[0].hasUnread = true
        host.layoutSubtreeIfNeeded()

        let title = "Mark All Sessions as Read"
        let menu = try menuOfTheFirstRow(in: host, window: window, offering: title)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
        XCTAssertEqual(model.projects.map { $0.sessions.filter(\.offersMarkAsRead).count }, [0, 1])
    }
}

/// The menu AppKit gets for a right-click on the topmost row under the middle of `host` that offers `title`.
@MainActor
private func menuOfTheFirstRow(in host: NSView, window: NSWindow, offering title: String) throws -> NSMenu {
    for y in stride(from: host.bounds.maxY, to: 0, by: -4) {
        let point = NSPoint(x: host.bounds.midX, y: y)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        var view = host.hitTest(point)
        while let candidate = view {
            if let menu = candidate.menu(for: click), menu.item(withTitle: title) != nil { return menu }
            view = candidate.superview
        }
    }
    return try XCTUnwrap(nil as NSMenu?, "no row gave a menu")
}
