import Foundation
import CopilotProjectsProtocol

/// The event-log images of the sessions another client asked for last. Every request, for a
/// transcript or for the bytes of one image, loads again: it reads the transcript, and the
/// reader then reads only what the session's log gained since the load before. A load that
/// finds nothing new took 7 to 14 ms on the largest real sessions, in a debug build. An actor:
/// loads run one at a time, each starting from the value the last one left.
actor RemoteLogImages {
    /// Two clients can each have one session open.
    private static let heldSessions = 2

    private let copilotHome: String?
    /// The most recently asked for is last.
    private var held: [TranscriptPromptAttachments] = []

    init(copilotHome: String? = nil) {
        self.copilotHome = copilotHome
    }

    /// The session's transcript as another client sees it, with the images its event log holds,
    /// or `nil` when the transcript kept changing under every read.
    func load(
        sessionId: String,
        duringRead: ((_ attempt: Int) -> Void)? = nil
    ) -> (snapshot: TranscriptSnapshot, images: TranscriptPromptAttachments)? {
        guard let snapshot = TranscriptController.loadRemoteSnapshotIfSettled(
            sessionId: sessionId, duringRead: duringRead
        ) else { return nil }
        let index = held.firstIndex { $0.sessionId == sessionId }
        // The answer also serves the turns the tracker evicted last, so their images are read too.
        let images = TranscriptPromptAttachments.load(
            sessionId: sessionId, snapshot: snapshot.remoteWindow(limit: nil, after: nil),
            previous: index.map { held[$0] }, copilotHome: copilotHome
        )
        if let index { held.remove(at: index) }
        held.append(images)
        if held.count > Self.heldSessions { held.removeFirst() }
        return (snapshot, images)
    }
}
