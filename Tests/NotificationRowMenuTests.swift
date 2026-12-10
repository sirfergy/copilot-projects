import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
@testable import CopilotProjectsPullRequests

/// SwiftUI rewrites an open menu's items each time a body that builds them runs, and AppKit then closes the
/// submenu that is open. So a notification row's menu stands while it is open, the next right-click builds it
/// again, and Review starts none for a thread that got a session, or left the list, while the menu was open.
@MainActor
final class NotificationRowMenuTests: XCTestCase {
    /// Counts the changes to the items of a menu and of its submenus.
    @MainActor
    private final class ItemChanges: NSObject {
        private let menus: [NSMenu]
        private var count = 0

        init(of menu: NSMenu) {
            menus = [menu] + menu.items.compactMap(\.submenu)
            super.init()
            for name in [
                NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification, NSMenu.didChangeItemNotification,
            ] {
                NotificationCenter.default.addObserver(self, selector: #selector(changed), name: name, object: nil)
            }
        }

        @objc private func changed(_ note: Notification) {
            if menus.contains(where: { $0 === note.object as? NSMenu }) { count += 1 }
        }

        /// How many there were since the last time it was asked.
        func take() -> Int {
            defer { count = 0 }
            return count
        }
    }

    /// A view in a window that is never shown. Its rows' menus are asked for, opened and closed the way AppKit
    /// does those, without being put on screen.
    @MainActor
    private struct Pane {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 1280, height: 800),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let host: NSView

        init(_ view: some View) {
            host = NSHostingView(rootView: view)
            window.contentView = host
        }

        /// Lets SwiftUI update.
        func update() async throws {
            try await Task.sleep(nanoseconds: 50_000_000)
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
        }

        /// The menu a right-click gets on the first row whose menu offers `title`.
        func rightClick(offering title: String) throws -> NSMenu {
            for y in stride(from: host.bounds.maxY - 2, to: 0, by: -8) {
                for x in stride(from: CGFloat(10), to: host.bounds.maxX, by: 40) {
                    let point = NSPoint(x: x, y: y)
                    let click = try XCTUnwrap(NSEvent.mouseEvent(
                        with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                    var view = host.hitTest(point)
                    while let candidate = view {
                        if let menu = candidate.menu(for: click), menu.item(withTitle: title) != nil { return menu }
                        view = candidate.superview
                    }
                }
            }
            return try XCTUnwrap(nil as NSMenu?, "no row offers \(title)")
        }

        /// AppKit begins to track the menu and tells SwiftUI that it opens.
        func open(_ menu: NSMenu) {
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            menu.delegate?.menuWillOpen?(menu)
        }

        func close(_ menu: NSMenu) {
            menu.delegate?.menuDidClose?(menu)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        }
    }

    /// Waits until what a model began has ended, and fails if that takes too long.
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition())
    }

    private func titles(of submenu: String, in menu: NSMenu) -> [String] {
        menu.item(withTitle: submenu)?.submenu?.items.map(\.title).filter { !$0.isEmpty } ?? []
    }

    /// Chooses the item of that title, in the menu or in one of its submenus.
    private func choose(_ title: String, in menu: NSMenu, under submenu: String? = nil) throws {
        let menu = try submenu.map { try XCTUnwrap(menu.item(withTitle: $0)?.submenu) } ?? menu
        menu.performActionForItem(at: menu.index(of: try XCTUnwrap(menu.item(withTitle: title))))
    }

    func testOpenNotificationRowMenuKeepsItsItemsAndStartsNoSecondReview() async throws {
        _ = NSApplication.shared
        let now = Date()
        var threads: [NotificationThread] = []
        var details: [NotificationThread.Key: NotificationSubjectDetail] = [:]
        /// A request to review a pull request of sample/workspace.
        func add(_ number: Int, _ title: String) {
            let thread = NotificationThread(
                key: .init(account: "octocat", id: "\(number)"), unread: true,
                reason: NotificationReason("review_requested"), updatedAt: now.addingTimeInterval(-600),
                title: title, kind: .pullRequest, repository: "sample/workspace",
                subjectAPIURL: URL(string: "https://api.github.com/repos/sample/workspace/pulls/\(number)")!,
                number: number)
            threads.append(thread)
            var detail = NotificationSubjectDetail(state: .open, headRefName: "feature/\(number)")
            detail.viewerRequested = true
            details[thread.key] = detail
        }
        add(212, "Add review effort settings")
        var projects = [
            WorkspaceSnapshot.Project(
                id: "p", name: "Features", sessions: [.init(id: "s1", title: "Unrelated", status: .running)]),
            WorkspaceSnapshot.Project(id: "q", name: "Other", sessions: []),
        ]
        func workspaceNow() -> [WorkspaceFetch] {
            [.snapshot(WorkspaceSnapshot(hostProcessIdentifier: 4242, selectedProjectId: "p", projects: projects))]
        }
        var links: [PullRequestKey: String] = [:]
        let workspace = FakeWorkspace(fetches: workspaceNow())
        let model = NotificationsModel(
            workspace: workspace, defaults: UserDefaults(suiteName: "row-menus-\(UUID().uuidString)")!,
            writesState: false, loadAccounts: { throw NotificationsFetchError.notSignedIn },
            transcriptPath: { _ in nil }, openURL: { _ in })
        model.setBadge = { _ in }
        await model.pollWorkspace()
        /// What a read of GitHub brings.
        func refresh() {
            model.show(
                threads, details: details, accounts: ["octocat"], links: links,
                lookedAt: now.addingTimeInterval(-3600), updated: now)
        }
        refresh()
        let pane = Pane(NotificationsView(model: model))
        defer { pane.window.contentView = nil }
        for _ in 0..<4 { try await pane.update() }

        let menu = try pane.rightClick(offering: "Review in Project")
        XCTAssertEqual(titles(of: "Review in Project", in: menu), ["Features", "Other"])
        pane.open(menu)
        let changes = ItemChanges(of: menu)
        // SwiftUI rewrites the menu once in its first update after the menu opens.
        try await pane.update()
        _ = changes.take()
        try await pane.update()
        XCTAssertEqual(changes.take(), 0, "nothing changed")

        refresh()
        try await pane.update()
        XCTAssertEqual(changes.take(), 0, "a refresh brought the same values")
        add(88, "Accept review effort")
        refresh()
        try await pane.update()
        XCTAssertEqual(changes.take(), 0, "another thread arrived")
        projects[0].sessions[0].status = .waiting
        projects.append(.init(id: "r", name: "Third", sessions: []))
        workspace.answer(fetches: workspaceNow())
        await model.pollWorkspace()
        try await pane.update()
        XCTAssertEqual(changes.take(), 0, "a session's status changed and a project was added")

        // The row's pull request gets a session from elsewhere.
        links[try XCTUnwrap(PullRequestKey("sample/workspace#212"))] = "s1"
        refresh()
        try await pane.update()
        XCTAssertEqual(changes.take(), 0, "the row's pull request got a session")
        XCTAssertEqual(titles(of: "Review in Project", in: menu), ["Features", "Other"])

        // Review was offered while the pull request had no session. Now it starts none.
        pane.close(menu)
        try choose("Review in Features", in: menu)
        XCTAssertTrue(model.reviewingThreads.isEmpty)

        // The next right-click builds the menu from what is true then.
        try await pane.update()
        let fresh = try pane.rightClick(offering: "Review in Project")
        XCTAssertEqual(titles(of: "Review in Project", in: fresh), ["Features", "Other", "Third"])

        // While that one is open its thread leaves the list in a read, and another arrives. Its submenu's item
        // starts no review.
        pane.open(fresh)
        try await pane.update()
        threads.removeAll { $0.key.id == "88" }
        add(90, "Explain why a thread is quiet")
        refresh()
        try await pane.update()
        pane.close(fresh)
        try choose("Features", in: fresh, under: "Review in Project")
        XCTAssertTrue(model.reviewingThreads.isEmpty)

        // A new menu's Review starts one.
        try await pane.update()
        try choose("Review in Features", in: try pane.rightClick(offering: "Review in Project"))
        try await waitUntil { model.reviewingThreads.isEmpty }
        XCTAssertEqual(workspace.reviewCalls.count, 1)
    }

    func testOpenNotificationRowMenuActsOnTheThreadAsItIsNow() async throws {
        _ = NSApplication.shared
        let now = Date()
        var detail = NotificationSubjectDetail(state: .open, headRefName: "feature/212")
        detail.viewerRequested = true
        let workspace = FakeWorkspace(fetches: [
            .snapshot(WorkspaceSnapshot(hostProcessIdentifier: 4242, selectedProjectId: "p", projects: [
                .init(id: "p", name: "Features", sessions: [
                    .init(id: "s1", title: "First", status: .running),
                    .init(id: "s2", title: "Second", status: .running),
                ]),
            ])),
        ])
        var opened = 0
        let model = NotificationsModel(
            workspace: workspace, defaults: UserDefaults(suiteName: "row-menus-\(UUID().uuidString)")!,
            writesState: false, loadAccounts: { throw NotificationsFetchError.notSignedIn },
            transcriptPath: { _ in nil }, openURL: { _ in opened += 1 })
        model.setBadge = { _ in }
        await model.pollWorkspace()
        var copies = 0.0
        /// What a read of GitHub brings: a newer copy of the one thread, read or not, its pull request matched to
        /// a session or not. Each step has a thread of its own.
        func read(_ id: Int, unread: Bool, session: String?) {
            copies += 1
            let thread = NotificationThread(
                key: .init(account: "octocat", id: "\(id)"), unread: unread,
                reason: NotificationReason("review_requested"), updatedAt: now.addingTimeInterval(-600 + copies * 60),
                title: "Add review effort settings", kind: .pullRequest, repository: "sample/workspace",
                subjectAPIURL: URL(string: "https://api.github.com/repos/sample/workspace/pulls/212")!, number: 212)
            model.show(
                [thread], details: [thread.key: detail], accounts: ["octocat"],
                links: session.map { [PullRequestKey("sample/workspace#212")!: $0] } ?? [:],
                lookedAt: now.addingTimeInterval(-3600), updated: now)
        }
        read(1, unread: false, session: nil)
        let pane = Pane(NotificationsView(model: model))
        defer { pane.window.contentView = nil }
        for _ in 0..<4 { try await pane.update() }
        /// The row's menu, which was open while a read brought the thread's next copy.
        func menu(offering title: String, openDuring read: () -> Void) async throws -> NSMenu {
            try await pane.update()
            let menu = try pane.rightClick(offering: title)
            pane.open(menu)
            try await pane.update()
            read()
            try await pane.update()
            pane.close(menu)
            return menu
        }

        // The thread was read when its menu opened and is unread when Open on GitHub is chosen: it is read at once.
        var held = try await menu(offering: "Open on GitHub") { read(1, unread: true, session: nil) }
        XCTAssertEqual(model.items.first?.thread.unread, true)
        try choose("Open on GitHub", in: held)
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(model.items.first?.thread.unread, false)

        // The same for Go to Session, which marks the thread once the session is shown. No write to GitHub can be
        // made here, and the model then puts the unread mark back; that the thread was acted on stays.
        read(2, unread: false, session: "s1")
        held = try await menu(offering: "Go to Session") { read(2, unread: true, session: "s1") }
        try choose("Go to Session", in: held)
        try await waitUntil { model.items.first?.actedAt != nil }
        XCTAssertEqual(workspace.revealCalls.map(\.sessionId), ["s1"])

        // The pull request is matched to another live session while the menu is open: Go to Session goes to
        // that one.
        read(3, unread: true, session: "s1")
        held = try await menu(offering: "Go to Session") { read(3, unread: true, session: "s2") }
        try choose("Go to Session", in: held)
        try await waitUntil { workspace.revealCalls.count == 2 }
        XCTAssertEqual(workspace.revealCalls.last?.sessionId, "s2")
    }
}
