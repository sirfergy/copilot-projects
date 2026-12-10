#if os(macOS)
import AppKit
import SwiftUI

/// A row's menu items. SwiftUI rewrites an open menu's items each time a body that builds them
/// runs, and AppKit then closes the submenu that is open. So items held for a tracking are not
/// built again until it ends: an open menu keeps its items, whatever its list does. They are
/// held for one tracking, not for any, as a menu can open as another closes, before SwiftUI has
/// updated. They are built when the row's menu is, not for every row each time the list renders.
private struct HeldMenuItems<Items: View>: View, Equatable {
    let heldFor: UUID?
    @ViewBuilder let items: () -> Items

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.heldFor != nil && lhs.heldFor == rhs.heldFor }

    var body: some View { items() }
}

private struct HeldContextMenu<Items: View>: ViewModifier {
    @ViewBuilder let items: () -> Items
    /// The menu AppKit is tracking, which may be this row's: a value of its own for each tracking.
    @State private var trackedMenu: UUID?

    func body(content: Content) -> some View {
        content
            .contextMenu { HeldMenuItems(heldFor: trackedMenu, items: items).equatable() }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                trackedMenu = UUID()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                trackedMenu = nil
            }
    }
}

public extension View {
    /// A context menu whose items stand while AppKit tracks a menu.
    func heldContextMenu<Items: View>(@ViewBuilder items: @escaping () -> Items) -> some View {
        modifier(HeldContextMenu(items: items))
    }
}
#endif
