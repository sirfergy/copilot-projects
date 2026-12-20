import XCTest
@testable import CopilotProjectsHost

/// The line a session's row draws while a named agent runs.
@MainActor
final class BackgroundTaskLineTests: XCTestCase {
    /// A row whose tracker reads between turns while `names` run, in the order they started.
    private func row(_ names: [String]) -> SessionRow {
        var reading = AgentActivitySnapshot.tracker(processing: false)
        reading.activeSubagents = names.enumerated().map {
            TrackedSubagent(id: "agent-\($0.offset)", name: $0.element, description: "Sleep for screenshots", model: nil)
        }
        var session = Session(id: "s", title: "Row", cwd: "/tmp")
        session.agentActivity = reading
        return SessionRow(session: session, isActive: false, onSelect: {}, onClose: {})
    }

    func testTheRowNamesTheFirstNamedAgentAndHowManyMoreRun() {
        XCTAssertNil(row([]).backgroundTaskLine)
        XCTAssertEqual(row(["bg-subtext-demo"]).backgroundTaskLine, "bg-subtext-demo")
        XCTAssertEqual(row(["bg-subtext-demo", "bg-subtext-demo-2"]).backgroundTaskLine, "bg-subtext-demo (+1 more)")
        // An agent the tracker never learned the name of gives no line, and does not hide one it did.
        XCTAssertNil(row(["Background agent"]).backgroundTaskLine)
        XCTAssertEqual(row(["Background agent", "bg-subtext-demo-2"]).backgroundTaskLine, "bg-subtext-demo-2 (+1 more)")

        XCTAssertFalse(row(["bg-subtext-demo"]) == row(["bg-subtext-demo", "bg-subtext-demo-2"]))
        XCTAssertEqual(
            row(["bg-subtext-demo", "bg-subtext-demo-2"]).accessibilityStatus,
            "Idle, Background work active, Background task: bg-subtext-demo (+1 more)"
        )
    }
}
