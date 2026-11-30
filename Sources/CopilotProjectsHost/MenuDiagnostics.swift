import AppKit
import os

/// Temporary. Records what the app publishes, evaluates and rebuilds while a menu is
/// tracked, to find what closes the menu bar's submenus by themselves. Its lines carry
/// function, field and class names, counts and booleans only. Removed with the fix.
///
///     log show --last 1h --info --predicate 'process == "copilot-projects" AND (category == "menu-diagnostics" OR category BEGINSWITH "Menu_" OR eventMessage CONTAINS " to menu ")'
@MainActor
enum MenuDiagnostics {
    /// `AppModel.mainMenuIsOpen`: while it is true the model publishes nothing to the menus.
    static var held = false
    private static let log = Logger(subsystem: "copilot-projects", category: "menu-diagnostics")
    private static var isTracking = false
    private static var idlePublishes = 0
    private static var idleBodies = 0
    private static var stacksLeft = 0
    /// Item changes of this run-loop pass by menu, named by the item indexes that lead to
    /// it from the menu bar: added, removed, changed, and its place in first-seen order.
    private static var rebuilds: [String: [Int]] = [:]

    /// Turns on AppKit's own menu logging for this process, before AppKit first reads
    /// the two switches, and watches every menu for item changes.
    static func start() {
        UserDefaults.standard.register(defaults: ["NSMenuLifecycleDebug": true, "NSMenuTrackingLoggingEnabled": true])
        let changes = [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification, NSMenu.didChangeItemNotification]
        for (kind, name) in changes.enumerated() {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { itemsChanged(kind, in: note.object as? NSMenu) }
            }
        }
    }

    /// Before the app handles the beginning of a tracking, so that what it publishes in
    /// answer is recorded.
    static func trackingBegins() {
        log.log("idle publishes=\(idlePublishes) bodies=\(idleBodies)")
        isTracking = true
        idlePublishes = 0
        idleBodies = 0
        stacksLeft = 6
    }

    /// After the app handled a tracking notification, of any menu.
    static func tracked(_ began: Bool, _ menu: NSMenu?) {
        let kind = menu.map { String(describing: type(of: $0)) } ?? "nil"
        log.log("tracking \(began ? "begin" : "end", privacy: .public) main=\(menu === NSApp.mainMenu) class=\(kind, privacy: .public) held=\(held)")
        if !began { isTracking = false }
    }

    /// The menu bar's snapshot is about to be published.
    static func published(from old: WorkspaceMenuState.Snapshot, to new: WorkspaceMenuState.Snapshot) {
        guard isTracking else {
            idlePublishes += 1
            return
        }
        let fields = zip(Mirror(reflecting: old).children, Mirror(reflecting: new).children)
            .compactMap { String(reflecting: $0.value) == String(reflecting: $1.value) ? nil : $1.label }
        log.log("publish fields=\(fields.joined(separator: ","), privacy: .public) held=\(held)")
        logStack("publish from", skip: 2, count: 4)
    }

    /// A body that builds menu bar items is being evaluated.
    static func body(_ name: String) {
        guard isTracking else {
            idleBodies += 1
            return
        }
        log.log("body \(name, privacy: .public)")
    }

    private static func itemsChanged(_ kind: Int, in menu: NSMenu?) {
        guard isTracking, var root = menu else { return }
        var path: [String] = []
        while let parent = root.supermenu {
            path.insert(String(parent.indexOfItem(withSubmenu: root)), at: 0)
            root = parent
        }
        guard root === NSApp.mainMenu else { return }
        let key = path.isEmpty ? "-" : path.joined(separator: "/")
        if rebuilds.isEmpty { DispatchQueue.main.async { flushRebuilds() } }
        // The stack names the AppKit call that made a menu rebuild its items. Opening a
        // menu or a submenu rebuilds too, so a tracking gets more than one.
        if rebuilds[key] == nil, !path.isEmpty, stacksLeft > 0 {
            stacksLeft -= 1
            logStack("rebuild stack", skip: 3, count: 32)
        }
        let order = rebuilds.count
        rebuilds[key, default: [0, 0, 0, order]][kind] += 1
    }

    private static func flushRebuilds() {
        for (menu, counts) in rebuilds.sorted(by: { $0.value[3] < $1.value[3] }) {
            log.log("rebuild menu=\(menu, privacy: .public) added=\(counts[0]) removed=\(counts[1]) changed=\(counts[2])")
        }
        rebuilds = [:]
    }

    /// One line a frame: a log line holds about 1 KB, and Swift's names are long.
    private static func logStack(_ label: String, skip: Int, count: Int) {
        for (index, frame) in Thread.callStackSymbols.dropFirst(skip).prefix(count).enumerated() {
            let name = frame.split(separator: " ").dropFirst(3).prefix { $0 != "+" }.joined(separator: " ")
            log.log("\(label, privacy: .public) \(index) \(name, privacy: .public)")
        }
    }
}
