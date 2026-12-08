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
}
