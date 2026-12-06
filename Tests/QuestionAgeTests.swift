import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// The age of the question a session waits on: on its row, in what VoiceOver says of the row, and on the
/// question's card.
@MainActor
final class QuestionAgeTests: XCTestCase {
    private let asked = Date(timeIntervalSince1970: 1_796_000_000)
    private var askedMs: Int64 { Int64(asked.timeIntervalSince1970 * 1_000) }
    /// Three hours and twelve minutes after `asked`.
    private var laterMs: Int64 { askedMs + (3 * 3_600 + 12 * 60) * 1_000 }

    private func stamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private func question(_ id: String, at time: String) -> TrackedUserInput {
        TrackedUserInput(requestId: id, question: "Proceed?", choices: [], allowFreeform: true, requestedAt: time)
    }

    private func form(_ id: String, at time: String) -> TrackedElicitation {
        TrackedElicitation(requestId: id, message: "Choose", requestedAt: time, toolCallId: "call")
    }

    /// A session in `status` whose tracker lists `questions`, `forms` and `permissions`.
    private func session(
        _ status: SessionStatus = .waiting, questions: [TrackedUserInput] = [], forms: [TrackedElicitation] = [],
        permissions: [String] = []
    ) -> Session {
        var reading = AgentActivitySnapshot.tracker(processing: true, permissions: permissions)
        reading.trackedUserInputs = questions
        reading.trackedElicitations = forms
        var session = Session(id: "s", title: "Row", cwd: "/tmp")
        session.agentActivity = reading
        session.status = status
        return session
    }

    private func row(
        _ session: Session, isChild: Bool = false, childSummary: SessionChildSummary? = nil
    ) -> SessionRow {
        SessionRow(
            session: session, isActive: false, isChild: isChild, childSummary: childSummary,
            onSelect: {}, onClose: {})
    }

    /// What a view draws, in the light appearance.
    private func picture(_ view: some View) throws -> Data {
        let renderer = ImageRenderer(content: view.background(Color.white).environment(\.colorScheme, .light))
        return try XCTUnwrap(renderer.nsImage?.tiffRepresentation)
    }

    /// How wide a row is laid out in a session list `list` points wide, which offers it that less its padding.
    private func width(_ row: SessionRow, inAListOf list: CGFloat) -> CGFloat {
        NSHostingController(rootView: row).sizeThatFits(in: NSSize(width: list - 20, height: 10_000)).width
    }

    // MARK: - the time

    func testTheQuestionTimeIsTheEarliestOfTheQuestionsAndTheFormsASessionWaitsOn() {
        let later = stamp(asked.addingTimeInterval(600)), latest = stamp(asked.addingTimeInterval(1_200))
        // The earliest is a form's, and then a question's, and in neither list is it the first.
        XCTAssertEqual(
            session(questions: [question("q", at: later)], forms: [form("late", at: latest), form("f", at: stamp(asked))])
                .questionAskedAtMilliseconds, askedMs)
        XCTAssertEqual(
            session(questions: [question("late", at: latest), question("q", at: stamp(asked))], forms: [form("f", at: later)])
                .questionAskedAtMilliseconds, askedMs)
        // A time written without a fraction of a second is read too.
        XCTAssertEqual(session(forms: [form("f", at: asked.ISO8601Format())]).questionAskedAtMilliseconds, askedMs)
    }

    func testASessionHasNoQuestionTimeUnlessItWaitsOnAQuestionWhoseTimeCanBeRead() {
        let listed = [question("q", at: stamp(asked))]
        // A tracker that is gone goes on listing a question it can no longer see answered: the session does not wait.
        XCTAssertNil(session(.idle, questions: listed).questionAskedAtMilliseconds)
        XCTAssertNil(session(.running, questions: listed).questionAskedAtMilliseconds)
        // A permission request carries no time.
        XCTAssertNil(session(permissions: ["p"]).questionAskedAtMilliseconds)
        XCTAssertEqual(session(questions: listed, permissions: ["p"]).questionAskedAtMilliseconds, askedMs)
        // A time that cannot be read is no time, and not this moment. Beside one that can be read, that one counts.
        XCTAssertNil(session(questions: [question("q", at: "soon")]).questionAskedAtMilliseconds)
        XCTAssertEqual(
            session(questions: [question("bad", at: "soon")], forms: [form("f", at: stamp(asked))])
                .questionAskedAtMilliseconds, askedMs)
    }

    func testTheAgeSaysMinutesUnderAnHourAndWholeHoursAloneAfterIt() {
        func age(_ seconds: Int64) -> String? {
            QuestionAgeLabel.age(fromMilliseconds: askedMs, nowMilliseconds: askedMs + seconds * 1_000)
        }
        XCTAssertEqual(age(30), "30s")
        XCTAssertEqual(age(45 * 60), "45m")
        XCTAssertEqual(age(59 * 60 + 59), "59m")
        XCTAssertEqual(age(60 * 60), "1h")
        XCTAssertEqual(age(3 * 3_600 + 12 * 60), "3h")
        XCTAssertEqual(age(27 * 3_600 + 24 * 60), "27h")
        // A question stamped by a clock ahead of this Mac's has no age yet.
        XCTAssertNil(age(-60))

        // The row's label says the age alone, and a card's says when the question was asked.
        XCTAssertEqual(QuestionAgeLabel(askedAtMilliseconds: askedMs).text(nowMilliseconds: laterMs), "3h")
        XCTAssertEqual(QuestionAgeLabel(cardAskedAt: asked).text(nowMilliseconds: laterMs), "Asked 3h ago")
        XCTAssertNil(QuestionAgeLabel(cardAskedAt: asked).text(nowMilliseconds: askedMs - 60_000))
    }

    // MARK: - the row

    func testTheRowTellsVoiceOverTheAgeAndIsDrawnAgainWhenTheOldestQuestionChanges() throws {
        let waiting = session(questions: [question("q", at: stamp(asked))])
        XCTAssertEqual(row(waiting).accessibilityStatus(nowMilliseconds: laterMs), "Waiting for input 3h")
        // The words change as time passes, so VoiceOver is given them again.
        XCTAssertTrue(row(waiting).accessibilityStatusChangesWithTime)
        XCTAssertEqual(row(waiting).accessibilityStatus(nowMilliseconds: askedMs - 60_000), "Waiting for input")

        // A wait on a permission request alone says no age, and its words stand still.
        let permission = session(permissions: ["p"])
        XCTAssertEqual(row(permission).accessibilityStatus(nowMilliseconds: laterMs), "Waiting for input")
        XCTAssertFalse(row(permission).accessibilityStatusChangesWithTime)
        XCTAssertFalse(row(session(.idle)).accessibilityStatusChangesWithTime)

        // An older question beside the first changes the age the row draws. A newer one does not.
        let older = question("older", at: stamp(asked.addingTimeInterval(-600)))
        let newer = question("newer", at: stamp(asked.addingTimeInterval(600)))
        XCTAssertFalse(row(waiting) == row(session(questions: [question("q", at: stamp(asked)), older])))
        XCTAssertTrue(row(waiting) == row(session(questions: [question("q", at: stamp(asked)), newer])))
    }

    func testARunningRowIsAsItWasWhateverQuestionItsTrackerLists() throws {
        // Half a minute from the next minute of the turn's time, so both pictures say the same one.
        let started = Int64((Date().timeIntervalSince1970 - (3 * 3_600 + 12 * 60 + 30)) * 1_000)
        var running = session(.running, questions: [question("q", at: stamp(asked))])
        running.runningStartedAtMilliseconds = started
        var plain = running
        plain.agentActivity?.trackedUserInputs = []
        XCTAssertEqual(
            row(running).accessibilityStatus(nowMilliseconds: started + (3 * 3_600 + 12 * 60) * 1_000), "Running 3h 12m")
        XCTAssertTrue(row(running).accessibilityStatusChangesWithTime)
        XCTAssertEqual(try picture(row(running).frame(width: 204)), try picture(row(plain).frame(width: 204)))
        XCTAssertTrue(row(running) == row(plain))
    }

    /// In the line of marks, where a running row draws its turn's time, the age pushed a waiting child with a
    /// memory mark and an unread mark 25 points past the edge of a list 224 points wide. On the name's line the
    /// name gives it the room.
    func testTheAgeIsDrawnOnEveryWaitingRowAndLeavesTheRowAsWideAsItWas() throws {
        typealias Change = (inout Session) -> Void
        typealias Marks = (name: String, apply: [Change])
        typealias Age = (name: String, seconds: TimeInterval)
        let now = Date()
        let schedule = TrackedSchedule(
            id: 1, intervalMs: 300_000, cron: nil, tz: nil, at: nil, prompt: "tick", recurring: true,
            displayPrompt: nil, nextRunAt: stamp(now.addingTimeInterval(300)))
        let memory: Change = { $0.memoryUsageBytes = 850_000_000 }
        let unread: Change = { $0.hasUnread = true }
        let autopilot: Change = { $0.agentActivity?.mode = "autopilot" }
        let scheduled: Change = { $0.agentActivity?.schedules = [schedule, schedule] }
        let background: Change = {
            $0.agentActivity?.activeSubagents = [TrackedSubagent(id: "a", name: "explore", description: "Explore")]
        }
        let asks: Change = { $0.ask = "Pick the rollout: a flag or a ramp" }
        let queued: Change = {
            $0.agentActivity?.workflow = RemoteSessionWorkflow(
                observedAtMilliseconds: Int64((now.timeIntervalSince1970 - 1) * 1_000),
                capabilities: [RemotePendingMessage.capability], sendReady: false,
                pendingMessages: (1...3).map { RemotePendingMessage(messageId: "m\($0)", text: "Next", mode: .enqueue) })
        }
        let marks: [Marks] = [
            ("no mark", []),
            ("memory", [memory]),
            ("memory, unread", [memory, unread]),
            ("memory, autopilot, unread", [memory, autopilot, unread]),
            ("memory, schedules, unread", [memory, scheduled, unread]),
            ("memory, background work, unread", [memory, background, unread]),
            ("every mark", [memory, background, scheduled, autopilot, unread]),
        ]
        // What else a row can hold, each beside a memory mark and an unread mark.
        let onAHost: Change = { $0.hostId = "woodhaven" }
        let onePullRequest: Change = { $0.pullRequestKeys = ["octo/demo#12"] }
        let twoPullRequests: Change = { $0.pullRequestKeys = ["octo/demo#12", "octo/demo#345"] }
        let longName: Change = { $0.title = "Implement Question Age Feature - GitHub Copilot" }
        let more: [Marks] = [
            ("memory, unread, an ask", [memory, unread, asks]),
            ("memory, unread, queued prompts", [memory, unread, queued]),
            ("memory, unread, an ask and queued prompts", [memory, unread, asks, queued]),
            ("memory, unread, another host", [memory, unread, onAHost]),
            ("memory, unread, one pull request", [memory, unread, onePullRequest]),
            ("memory, unread, two pull requests", [memory, unread, twoPullRequests]),
            ("memory, unread, a long name", [memory, unread, longName]),
        ]
        let ages: [Age] = [("45m", 45 * 60), ("3h", 3 * 3_600), ("27h", 27 * 3_600)]
        let parent = SessionChildSummary(children: [Session(title: "Child", cwd: "/tmp")])
        let kinds: [(name: String, isChild: Bool, summary: SessionChildSummary?)] = [
            ("a root", false, nil), ("a child", true, nil), ("a parent", false, parent),
        ]

        let groups: [(marks: [Marks], ages: [Age])] = [(marks, ages), (more, [ages[2]])]
        for group in groups {
            for mark in group.marks {
                for age in group.ages {
                    var waiting = session(questions: [question("q", at: stamp(now.addingTimeInterval(-age.seconds)))])
                    mark.apply.forEach { $0(&waiting) }
                    // The same row on a wait that has no question, and so no age.
                    var ageless = waiting
                    ageless.agentActivity?.trackedUserInputs = []
                    ageless.agentActivity?.pendingPermissionRequestIds = ["p"]
                    for kind in kinds {
                        let name = "\(kind.name) with \(mark.name), asked \(age.name) ago"
                        let aged = row(waiting, isChild: kind.isChild, childSummary: kind.summary)
                        let plain = row(ageless, isChild: kind.isChild, childSummary: kind.summary)
                        XCTAssertNotEqual(
                            try picture(aged.frame(width: 204)), try picture(plain.frame(width: 204)), name)
                        for list in [200, 224, 260] as [CGFloat] {
                            XCTAssertEqual(
                                width(aged, inAListOf: list), width(plain, inAListOf: list), accuracy: 0.5,
                                "\(name), in a list of \(Int(list))")
                        }
                    }
                }
            }
        }
    }

    /// A stack puts its spacing on both sides of a spacer, so with a spacing of 6 the name stood 12 points from
    /// the age, and "Waiting on a host" took a second line in a list 224 points wide where it fits beside "27h".
    func testTheNameGivesTheAgeItsWidthAndSixPointsAndNoMore() throws {
        var waiting = session(questions: [question("q", at: stamp(Date().addingTimeInterval(-27 * 3_600)))])
        waiting.title = "Waiting on a host"
        var ageless = waiting
        ageless.agentActivity?.trackedUserInputs = []
        ageless.agentActivity?.pendingPermissionRequestIds = ["p"]
        func height(_ session: Session, offered: CGFloat) -> CGFloat {
            NSHostingController(rootView: row(session)).sizeThatFits(in: NSSize(width: offered, height: 10_000)).height
        }
        let oneLine = height(ageless, offered: 1_000)
        XCTAssertEqual(height(waiting, offered: 1_000), oneLine)
        // The least width at which the row without an age keeps its name on one line.
        let least = try XCTUnwrap((100...400).map { CGFloat($0) }.first { height(ageless, offered: $0) == oneLine })
        let label = NSHostingController(
            rootView: QuestionAgeLabel(askedAtMilliseconds: try XCTUnwrap(waiting.questionAskedAtMilliseconds))
        ).sizeThatFits(in: NSSize(width: 1_000, height: 1_000)).width
        XCTAssertEqual(height(waiting, offered: least + label + 6), oneLine)
        // The measured label can be up to a point wide of the truth, so one point less is not a safe edge: two is.
        XCTAssertGreaterThan(height(waiting, offered: least + label + 4), oneLine)
    }

    // MARK: - the card

    func testEachQuestionCardSaysWhenItsQuestionWasAsked() throws {
        let asked = Date().addingTimeInterval(-3.5 * 3_600), ahead = Date().addingTimeInterval(3_600)
        func choices(_ time: Date) -> some View {
            DesktopUserInputCard(
                request: RemoteUserInputRequest(
                    requestId: "q", question: "Merge now, or after the release?", choices: ["Now"],
                    allowFreeform: true, requestedAt: time),
                onAnswer: nil, onFocusTerminal: {}
            ).frame(width: 420)
        }
        func form(_ time: Date) -> some View {
            DesktopElicitationCard(
                request: self.form("f", at: stamp(time)).remoteRequest(), onAnswer: nil, onFocusTerminal: {}
            ).frame(width: 420)
        }
        // A question stamped ahead of the clock draws no phrase: the phrase is all that differs.
        XCTAssertNotEqual(try picture(choices(asked)), try picture(choices(ahead)))
        XCTAssertNotEqual(try picture(form(asked)), try picture(form(ahead)))
        XCTAssertEqual(try picture(choices(ahead)), try picture(choices(ahead)))
        XCTAssertEqual(try picture(form(ahead)), try picture(form(ahead)))
    }
}
