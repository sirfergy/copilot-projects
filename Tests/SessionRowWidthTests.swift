import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
import CopilotProjectsPullRequests
@testable import CopilotProjectsHost

/// A session's row wraps its marks and its pills rather than being laid out wider than its list.
@MainActor
final class SessionRowWidthTests: XCTestCase {
    private typealias Change = (inout Session) -> Void

    private let now = Date()

    private func stamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// A session that waits on a question asked three hours ago, with no mark on its line.
    private func waiting() -> Session {
        var reading = AgentActivitySnapshot.tracker(processing: true, question: "Proceed?", at: now)
        reading.trackedUserInputs?[0].requestedAt = stamp(now.addingTimeInterval(-3 * 3_600 - 600))
        var session = Session(id: "s", title: "Session name", cwd: "/tmp")
        session.agentActivity = reading
        session.status = .waiting
        return session
    }

    /// The marks of a row's line, each in a wide form, with what puts it on a session.
    private var marks: [(name: String, add: Change)] {
        let schedules = (1...12).map {
            TrackedSchedule(
                id: $0, intervalMs: 300_000, cron: nil, tz: nil, at: nil, prompt: "tick", recurring: true,
                displayPrompt: nil, nextRunAt: stamp(now.addingTimeInterval(300)))
        }
        let started = Int64((now.timeIntervalSince1970 - (27 * 3_600 + 45 * 60 + 20)) * 1_000)
        return [
            ("the turn's time", { $0.status = .running; $0.runningStartedAtMilliseconds = started }),
            ("memory", { $0.memoryUsageBytes = 12_400_000_000 }),
            ("background work", {
                $0.agentActivity?.activeSubagents = [TrackedSubagent(id: "a", name: "explore", description: "Explore")]
            }),
            ("schedules", { $0.agentActivity?.schedules = schedules }),
            ("autopilot", { $0.agentActivity?.mode = "autopilot" }),
            ("unread", { $0.markedUnread = true }),
        ]
    }

    private let pullRequests = ["octo/demo#8888881", "octo/demo#8888882"]

    /// What else a row can hold: a line it asks, queued prompts, a host with a long name and two pull requests.
    private func everythingElse(_ session: inout Session) {
        session.ask = "Pick the rollout: a flag or a ramp, and say which hosts it starts on"
        session.agentActivity?.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64((now.timeIntervalSince1970 - 1) * 1_000),
            capabilities: [RemotePendingMessage.capability], sendReady: false,
            pendingMessages: (1...3).map { RemotePendingMessage(messageId: "m\($0)", text: "Next", mode: .enqueue) })
        session.hostId = "a-host-with-a-long-name-1"
        session.pullRequestKeys = pullRequests
    }

    private let kinds: [(name: String, isChild: Bool, children: Int)] = [
        ("a root", false, 0), ("a child", true, 0), ("a parent", false, 3),
    ]

    private func row(_ session: Session, isChild: Bool = false, children: Int = 0) -> SessionRow {
        let summary = children > 0
            ? SessionChildSummary(children: (0..<children).map { Session(title: "Child \($0)", cwd: "/tmp") }) : nil
        // A merged pull request's pill is as wide as a closed one's and wider than an open one's.
        return SessionRow(
            session: session, hostDisplayName: session.hostId, isActive: false, isChild: isChild,
            childSummary: summary,
            pullRequestStates: Dictionary(uniqueKeysWithValues: pullRequests.map { ($0, LinkedPullRequestState.merged) }),
            onSelect: {}, onClose: {})
    }

    private func picture(_ view: some View) throws -> Data {
        let renderer = ImageRenderer(content: view.background(Color.white).environment(\.colorScheme, .light))
        return try XCTUnwrap(renderer.nsImage?.tiffRepresentation)
    }

    // MARK: - the line

    /// Three items 30, 20 and 40 points wide: 102 points with 6 between them. The tallest is an odd number of
    /// points taller than the others, so the middle of the line is half a point off for each of them.
    private var red: some View { Color.red.frame(width: 30, height: 10) }
    private var green: some View { Color.green.frame(width: 20, height: 15) }
    private var blue: some View { Color.blue.frame(width: 40, height: 12) }

    private func line(_ width: CGFloat) throws -> Data {
        try picture(WrappingLine(spacing: 6) { red; green; blue }.frame(width: width, alignment: .leading))
    }

    func testALineThatFitsIsLaidOutAsAStackLaysItOut() throws {
        // With room to spare, and with none.
        for width in [150, 102] as [CGFloat] {
            XCTAssertEqual(
                try line(width),
                try picture(HStack(spacing: 6) { red; green; blue }.frame(width: width, alignment: .leading)),
                "in \(Int(width)) points")
        }
    }

    func testAnItemThatDoesNotFitStartsAnotherLineFivePointsBelow() throws {
        // A point short of the three, and room for the first two and no more.
        for width in [101, 56] as [CGFloat] {
            XCTAssertEqual(
                try line(width),
                try picture(
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) { red; green }
                        blue
                    }.frame(width: width, alignment: .leading)),
                "in \(Int(width)) points")
        }
        // A point short of the first two: each on a line of its own.
        XCTAssertEqual(
            try line(55),
            try picture(VStack(alignment: .leading, spacing: 5) { red; green; blue }.frame(width: 55, alignment: .leading)))
    }

    /// An item of fixed width that is wider than the line is laid out wider than it, so the bounds the line is
    /// given are wider than the width it measured its lines for. Breaking them again at the bounds put the
    /// items after it on a line they had been measured off, out of view or past the edge, over an empty line.
    func testItemsAfterOneWiderThanTheLineArePlacedWhereTheyWereMeasured() throws {
        let wide = Color.purple.frame(width: 120, height: 14)
        for width in [100, 60] as [CGFloat] {
            XCTAssertEqual(
                try picture(WrappingLine(spacing: 6) { wide; red; green; blue }.frame(width: width, alignment: .leading)),
                try picture(
                    VStack(alignment: .leading, spacing: 5) {
                        wide
                        HStack(spacing: 6) { red; green }
                        blue
                    }.frame(width: width, alignment: .leading)),
                "in \(Int(width)) points")
        }
    }

    // MARK: - the row

    /// Each mark that was added to the row's line pushed more rows past the list's edge, where a row is cut at
    /// both ends: its state at the left and its close button at the right.
    func testNoRowIsLaidOutWiderThanItsList() throws {
        // The row of every mark draws each of them: without one it is drawn differently. Both rows run, so a
        // row without the turn's time differs by that mark and not by its state.
        var every = waiting()
        every.status = .running
        marks.forEach { $0.add(&every) }
        for (index, mark) in marks.enumerated() {
            var without = waiting()
            without.status = .running
            for (other, kept) in marks.enumerated() where other != index { kept.add(&without) }
            XCTAssertNotEqual(
                try picture(row(every).frame(width: 240)), try picture(row(without).frame(width: 240)),
                "the row of every mark does not draw \(mark.name)")
        }

        var measured = 0
        var wide: [String] = []
        // Every set of the marks, alone and with everything else a row can hold.
        for chosen in 0..<(1 << marks.count) {
            for full in [false, true] {
                var session = waiting()
                let names = marks.enumerated().filter { chosen & (1 << $0.offset) != 0 }.map { index, mark in
                    mark.add(&session)
                    return mark.name
                }
                if full { everythingElse(&session) }
                for kind in kinds {
                    let row = row(session, isChild: kind.isChild, children: kind.children)
                    for list in [200, 224, 260] as [CGFloat] {
                        let over = width(row, inAListOf: list) - roomForARow(inAListOf: list)
                        measured += 1
                        if over > 0.5 {
                            wide.append(
                                "\(kind.name) with \(names.isEmpty ? "no mark" : names.joined(separator: ", "))"
                                    + "\(full ? " and everything else" : "") in a list of \(Int(list)):"
                                    + " \(Int(over.rounded())) over")
                        }
                    }
                }
            }
        }
        XCTAssertTrue(
            wide.isEmpty,
            "\(wide.count) of \(measured) rows are laid out wider than their list, the first of them:\n"
                + wide.prefix(6).joined(separator: "\n"))
    }
}
