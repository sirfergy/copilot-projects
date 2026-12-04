import AppKit
import SwiftUI
import XCTest
import CopilotProjectsProtocol
@testable import CopilotProjectsUI

@MainActor
final class TranscriptTurnViewTests: XCTestCase {
    private func turn(
        id: String = "turn-1",
        prompt: String = "Prompt",
        replies: [(id: String, text: String)] = [],
        error: TranscriptTurnError? = nil
    ) -> TranscriptTurn {
        let start = Date(timeIntervalSince1970: 100)
        return TranscriptTurn(
            id: id, startedAt: start, endedAt: start.addingTimeInterval(60), kind: "foreground",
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

    /// A streamed reply changes many times a second, and the turn's other messages do not.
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
        func pump() {
            for _ in 0..<8 {
                CFRunLoopRunInMode(.defaultMode, 0, false)
                host.layoutSubtreeIfNeeded()
            }
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
            ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
        }
        func secondReplyIsOnScreen() throws -> Bool {
            let scrollView = try XCTUnwrap(views(NSScrollView.self, in: host).first)
            let reply = try XCTUnwrap(
                views(NSTextView.self, in: host).first { $0.string == "The second turn's reply." }
            )
            return reply.convert(reply.bounds, to: scrollView).intersects(scrollView.bounds)
        }

        pump()
        XCTAssertFalse(try secondReplyIsOnScreen())
        try XCTUnwrap(reader.proxy).scrollTo(TranscriptMessageID.assistant(turn: "turn-2", message: "m"), anchor: .top)
        pump()
        XCTAssertTrue(try secondReplyIsOnScreen())
    }
}
