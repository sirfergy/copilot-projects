import XCTest
import SwiftUI
@testable import CopilotProjectsHost

@MainActor
final class QuietProjectRowTests: XCTestCase {
    private func height(_ view: some View) -> CGFloat {
        NSHostingView(rootView: view.frame(width: 176)).fittingSize.height
    }

    private func drawn(_ view: some View) throws -> Data {
        let renderer = ImageRenderer(
            content: view.frame(width: 176).background(Color.white).environment(\.colorScheme, .light))
        return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(renderer.cgImage)).tiffRepresentation)
    }

    func testAQuietProjectsRowIsMarkedAndAsTallAsAPlainOne() throws {
        _ = NSApplication.shared
        let plain = Project(name: "P", cwd: "/tmp", sessions: [Session(title: "idle", cwd: "/tmp")])
        var quiet = plain
        quiet.quiet = true
        XCTAssertNotEqual(ProjectRow(project: plain), ProjectRow(project: quiet), "the row is drawn again")
        XCTAssertEqual(height(ProjectRow(project: quiet)), height(ProjectRow(project: plain)))
        XCTAssertNotEqual(try drawn(ProjectRow(project: quiet)), try drawn(ProjectRow(project: plain)), "the mark is drawn")
    }

    func testAMutedProjectRowAndSessionRowAreMarkedAndKeepTheirHeight() throws {
        _ = NSApplication.shared
        var quiet = Project(name: "P", cwd: "/tmp", sessions: [Session(title: "idle", cwd: "/tmp")])
        quiet.quiet = true
        var muted = quiet
        muted.muted = true
        let plain = Session(title: "idle", cwd: "/tmp")
        var mutedSession = plain
        mutedSession.muted = true
        func row(_ session: Session) -> SessionRow { SessionRow(session: session, isActive: false, onSelect: {}, onClose: {}) }
        XCTAssertNotEqual(ProjectRow(project: quiet), ProjectRow(project: muted), "the row is drawn again")
        XCTAssertNotEqual(row(plain), row(mutedSession), "the row is drawn again")
        XCTAssertTrue(row(mutedSession).accessibilityStatus.contains("Notifications muted"))
        XCTAssertEqual(height(ProjectRow(project: muted)), height(ProjectRow(project: quiet)))
        XCTAssertEqual(height(row(mutedSession)), height(row(plain)))
        var mutedOnly = muted
        mutedOnly.quiet = false
        XCTAssertEqual(try drawn(ProjectRow(project: muted)), try drawn(ProjectRow(project: mutedOnly)), "muted wins over quiet")
        XCTAssertNotEqual(try drawn(ProjectRow(project: muted)), try drawn(ProjectRow(project: quiet)), "the mark is drawn")
        XCTAssertNotEqual(try drawn(row(mutedSession)), try drawn(row(plain)), "the mark is drawn")
    }
}
