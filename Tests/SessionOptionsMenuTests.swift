import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

final class SessionOptionsMenuTests: XCTestCase {
    @MainActor
    private func popUpButton(in view: NSView) -> NSPopUpButton? {
        (view as? NSPopUpButton) ?? view.subviews.lazy.compactMap { self.popUpButton(in: $0) }.first
    }

    /// SwiftUI rewrites an open menu's items each time the body that holds the menu runs, and
    /// AppKit then closes the submenu that is open. So while a project's options menu is open,
    /// its items change only when something it is built from does.
    @MainActor
    func testOpenOptionsMenuKeepsItsItemsUntilWhatItIsBuiltFromChanges() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(title: "Session", cwd: root.path)
        let project = Project(name: "Project", cwd: root.path, sessions: [session], selectedSessionId: session.id)
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
        let model = AppModel(
            stateRepository: repository, agentActivityDirectory: root, resumeMarkerDirectory: root,
            availableHostsProvider: { [.local, RemoteHostInfo(id: "devbox", displayName: "devbox")] },
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")))

        // Nothing is shown: the window is never ordered in, and SwiftUI is told that the menu
        // opens the way AppKit tells it, through the menu's delegate.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: true)
        let host = NSHostingView(
            rootView: SessionBrowser(model: model, menu: model.menuState, showsProjects: .constant(true)))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(popUpButton(in: host))
        let menu = try XCTUnwrap(button.menu)
        let delegate = try XCTUnwrap(menu.delegate as? NSObject)
        let willShowMenu = Selector(("popUpButtonCell:willShowMenu:"))
        guard delegate.responds(to: willShowMenu) else {
            return XCTFail("SwiftUI's menu delegate no longer answers popUpButtonCell:willShowMenu:")
        }
        _ = delegate.perform(willShowMenu, with: button.cell, with: menu)
        XCTAssertTrue(menu.items.contains(where: \.hasSubmenu))
        menu.delegate?.menuWillOpen?(menu)
        defer { menu.delegate?.menuDidClose?(menu) }

        var changes = 0
        let observers = [
            NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification, NSMenu.didChangeItemNotification,
        ].map {
            NotificationCenter.default.addObserver(forName: $0, object: menu, queue: nil) { _ in changes += 1 }
        }
        defer { observers.forEach(NotificationCenter.default.removeObserver) }
        /// How many times SwiftUI's next update changes an item of the open menu.
        func itemChanges() -> Int {
            changes = 0
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            return changes
        }
        // SwiftUI rewrites the menu once in its first update after the menu opens.
        _ = itemChanges()

        model.projects[0].sessions[0].title = "Renamed"
        XCTAssertEqual(itemChanges(), 0, "a session changed")

        model.setAutoDiscoverSSHHosts(false)
        XCTAssertGreaterThan(itemChanges(), 0, "an SSH setting changed")

        // The sessions pane observes the menu bar's state, for the SSH settings alone.
        var menuBar = model.menuState.snapshot
        menuBar.hasWorkspaceSheet = true
        model.menuState.update(menuBar)
        XCTAssertEqual(itemChanges(), 0, "the menu bar's state changed")
        menuBar.manualSSHHosts = [RemoteHostInfo(id: "manual", displayName: "manual")]
        model.menuState.update(menuBar)
        XCTAssertGreaterThan(itemChanges(), 0, "the menu bar's state changed an SSH setting")
    }
}
