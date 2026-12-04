import AppKit
import SwiftUI
import XCTest
import CopilotProjectsProtocol
@testable import CopilotProjectsUI

@MainActor
final class TranscriptTurnViewTests: XCTestCase {
    private func turn(
        id: String = "turn-1",
        kind: String = "foreground",
        prompt: String = "Prompt",
        replies: [(id: String, text: String)] = [],
        error: TranscriptTurnError? = nil
    ) -> TranscriptTurn {
        let start = Date(timeIntervalSince1970: 100)
        return TranscriptTurn(
            id: id, startedAt: start, endedAt: start.addingTimeInterval(60), kind: kind,
            userContent: prompt,
            assistantMessages: replies.map {
                TranscriptAssistantMessage(id: $0.id, timestamp: start.addingTimeInterval(1), content: $0.text)
            },
            tools: [], isAborted: false, error: error
        )
    }

    /// The turns in one stack, as a card of a transcript holds them.
    private func stack(_ turns: [TranscriptTurn]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(turns) { turn in
                TranscriptTurnView(turn: turn) { _ in EmptyView() }
            }
        }
        .frame(width: 384)
    }

    func testABlankReplyTakesNoRoom() {
        func height(_ replies: [(id: String, text: String)]) -> CGFloat {
            NSHostingView(rootView: stack([turn(replies: replies)])).fittingSize.height
        }
        let blanks = ["", " ", "\n", " \t\n "].enumerated().map { (id: "blank-\($0.offset)", text: $0.element) }
        XCTAssertEqual(height([("m1", "Done.")] + blanks), height([("m1", "Done.")]), accuracy: 0.5)
    }

    func testAToolRowShowsItsTitleOrItsNameAndItsNameOnlyOnce() {
        func tool(_ name: String, _ title: String) -> TranscriptTool {
            TranscriptTool(id: "t", name: name, title: title, success: true)
        }
        func row(_ name: String, _ title: String) -> [String?] {
            let row = TranscriptTools.row(for: tool(name, title))
            return [row.name, row.title, row.truncation == .middle ? "middle" : "tail"]
        }
        XCTAssertEqual(row("bash", "Run the tests"), ["bash", "Run the tests", "tail"])
        XCTAssertEqual(row("bash", ""), [nil, "bash", "tail"])
        XCTAssertEqual(row("SQL", "sql"), [nil, "sql", "tail"])
        XCTAssertEqual(row("", "Run the tests"), [nil, "Run the tests", "tail"])
        XCTAssertEqual(row("view", "README.md"), ["view", "README.md", "middle"])
        XCTAssertEqual(row("read", "Sources/App/Main.swift"), ["read", "Sources/App/Main.swift", "middle"])
        XCTAssertEqual(row("bash", "cat a/b and c"), ["bash", "cat a/b and c", "tail"])
        XCTAssertEqual(
            TranscriptTools.previewText(for: [tool("", "Run the tests"), tool("", ""), tool("", "Run the tests")]),
            "Run the tests ×2, tool"
        )
    }

    /// While one reply streams, the turn's other messages do not change.
    func testAMessageIsRenderedAgainOnlyWhenItChanges() {
        let run = UUID().uuidString
        func streaming(_ reply: String) -> [TranscriptTurn] {
            [turn(prompt: "Prompt \(run)", replies: [("m1", "A finished reply \(run)"), ("m2", reply)])]
        }
        let host = NSHostingView(rootView: stack(streaming("A reply \(run)")))
        _ = host.fittingSize
        let before = MarkdownParser.blockCache.stats
        host.rootView = stack(streaming("A reply that grew \(run)"))
        _ = host.fittingSize
        let after = MarkdownParser.blockCache.stats
        XCTAssertEqual(after.misses - before.misses, 1, "only the reply that changed is parsed")
        XCTAssertEqual(after.hits - before.hits, 0, "the prompt and the finished reply are not rendered again")
    }

    /// A message id can recur in a later turn. Asked for the later turn's reply by its id, a scroll
    /// view goes to that turn and not to the first reply with the same message id.
    func testAReplyIsFoundByItsTurnWhenAnotherTurnReusesItsMessageID() throws {
        final class Reader { var proxy: ScrollViewProxy? }
        let reader = Reader()
        let turns = [
            turn(id: "turn-1", replies: [("m", String(repeating: "The first turn's reply. ", count: 400))]),
            turn(id: "turn-2", replies: [("m", "The second turn's reply.")]),
        ]
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -18_000, y: -18_000, width: 420, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let content = stack(turns)
        let host = NSHostingView(rootView: ScrollViewReader { proxy in
            ScrollView { content }
                .onAppear { reader.proxy = proxy }
        })
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 300)
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        func secondReplyIsOnScreen() throws -> Bool {
            let reply = try XCTUnwrap(
                MarkdownSelectableTextView.peerSelectableTextViews(in: host)
                    .first { $0.string == "The second turn's reply." }
            )
            let scrollView = try XCTUnwrap(reply.enclosingScrollView)
            return reply.convert(reply.bounds, to: scrollView).intersects(scrollView.bounds)
        }

        pump(host)
        XCTAssertFalse(try secondReplyIsOnScreen())
        try XCTUnwrap(reader.proxy).scrollTo(TranscriptMessageID.assistant(turn: "turn-2", message: "m"), anchor: .top)
        pump(host)
        XCTAssertTrue(try secondReplyIsOnScreen())
    }

    /// A window as large as the turns in it, so its bottom edge is the last piece's.
    private func window(showing turns: [TranscriptTurn]) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: stack(turns))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -18_000, y: -18_000), size: host.frame.size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return (window, host)
    }

    private func pump(_ host: NSView) {
        for _ in 0..<8 {
            CFRunLoopRunInMode(.defaultMode, 0, false)
            host.layoutSubtreeIfNeeded()
        }
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        ))
    }

    func testAScheduledPromptIsFoldedUntilItsLineIsPressed() throws {
        let long = String(repeating: "Check the build and say what failed. ", count: 40)
        func height(_ kind: String, _ prompt: String) -> CGFloat {
            NSHostingView(rootView: stack([turn(kind: kind, prompt: prompt)])).fittingSize.height
        }
        XCTAssertLessThan(height("scheduled", long), height("foreground", long) - 100)
        XCTAssertEqual(height("scheduled", long), height("scheduled", "Go"), accuracy: 0.5)

        // The folded prompt's line is the window's bottom edge.
        let (window, host) = window(showing: [turn(kind: "scheduled", prompt: long)])
        defer { window.close() }
        func promptIsShown() -> Bool {
            MarkdownSelectableTextView.peerSelectableTextViews(in: host)
                .contains { $0.string.hasPrefix("Check the build") }
        }
        pump(host)
        XCTAssertFalse(promptIsShown())
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try mouseEvent(type, at: NSPoint(x: 60, y: 8), in: window))
        }
        pump(host)
        XCTAssertTrue(promptIsShown())
    }

    /// The failure's box is the window's bottom edge. Its menu copies the CLI's whole message, from
    /// the box's padding and from the message itself.
    func testAFailureCanBeCopiedFromItsMenu() throws {
        let message = "Request failed with status 500. Request ID: 00000-f8812d43"
        let failed = turn(prompt: "", error: TranscriptTurnError(
            message: message, timestamp: Date(timeIntervalSince1970: 130)
        ))
        let (window, host) = window(showing: [failed])
        defer { window.close() }
        pump(host)

        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }
        // The box's padding is 10 points, and the message's last line begins above it.
        for point in [NSPoint(x: 5, y: 5), NSPoint(x: 150, y: 20)] {
            let click = try mouseEvent(.rightMouseDown, at: point, in: window)
            var view = host.hitTest(point)
            var menu: NSMenu?
            while menu == nil, let candidate = view {
                menu = candidate.menu(for: click)
                view = candidate.superview
            }
            let copy = try XCTUnwrap(menu?.items.firstIndex { $0.title == "Copy" }, "\(point)")
            pasteboard.clearContents()
            menu?.performActionForItem(at: copy)
            XCTAssertEqual(pasteboard.string(forType: .string), message, "\(point)")
        }
    }
}
