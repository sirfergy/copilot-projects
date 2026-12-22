import XCTest
import SwiftUI
@testable import CopilotProjectsHost

@MainActor
final class QuietProjectRowTests: XCTestCase {
    func testAQuietProjectsRowIsMarkedAndAsTallAsAPlainOne() throws {
        _ = NSApplication.shared
        let plain = Project(name: "P", cwd: "/tmp", sessions: [Session(title: "idle", cwd: "/tmp")])
        var quiet = plain
        quiet.quiet = true
        XCTAssertNotEqual(ProjectRow(project: plain), ProjectRow(project: quiet), "the row is drawn again")

        func height(_ project: Project) -> CGFloat {
            NSHostingView(rootView: ProjectRow(project: project).frame(width: 176)).fittingSize.height
        }
        XCTAssertEqual(height(quiet), height(plain))

        func drawn(_ project: Project) throws -> Data {
            let renderer = ImageRenderer(
                content: ProjectRow(project: project).frame(width: 176).background(Color.white)
                    .environment(\.colorScheme, .light))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(renderer.cgImage)).tiffRepresentation)
        }
        XCTAssertNotEqual(try drawn(quiet), try drawn(plain), "the mark is drawn")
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

        func height(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.frame(width: 176)).fittingSize.height
        }
        func drawn(_ view: some View) throws -> Data {
            let renderer = ImageRenderer(
                content: view.frame(width: 176).background(Color.white).environment(\.colorScheme, .light))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(renderer.cgImage)).tiffRepresentation)
        }
        XCTAssertEqual(height(ProjectRow(project: muted)), height(ProjectRow(project: quiet)))
        XCTAssertEqual(height(row(mutedSession)), height(row(plain)))
        XCTAssertNotEqual(try drawn(ProjectRow(project: muted)), try drawn(ProjectRow(project: quiet)), "muted wins over quiet")
        XCTAssertNotEqual(try drawn(row(mutedSession)), try drawn(row(plain)), "the mark is drawn")
    }
}
