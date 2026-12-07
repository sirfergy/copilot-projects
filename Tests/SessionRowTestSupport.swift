import AppKit
import SwiftUI
@testable import CopilotProjectsHost

/// What a session list `list` points wide offers a row: its width less 10 points of padding on each side. A
/// scroll bar that takes room takes more, which this leaves out.
func roomForARow(inAListOf list: CGFloat) -> CGFloat { list - 20 }

/// How wide a row is laid out in a session list `list` points wide. A measure keeps its view's graph until a
/// pool is drained, so each one drains its own.
@MainActor
func width(_ row: SessionRow, inAListOf list: CGFloat) -> CGFloat {
    autoreleasepool {
        NSHostingController(rootView: row)
            .sizeThatFits(in: NSSize(width: roomForARow(inAListOf: list), height: 10_000)).width
    }
}
