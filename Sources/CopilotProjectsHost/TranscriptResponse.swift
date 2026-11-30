import Foundation
import CopilotProjectsProtocol

enum TranscriptResponse {
    /// The `/transcript` body for `sessionId`, or `nil` when the transcript
    /// kept changing under every read. The gateway answers `nil` with an
    /// error status, so clients keep what they have instead of replacing it
    /// with an empty snapshot, and fetch again on the next revision.
    static func encodedResponse(
        sessionId: String,
        images: [RemoteKittyImageCapture.RetainedImageInfo],
        logImages: RemoteLogImages,
        limit: Int?,
        after cursor: TranscriptCursor?,
        duringRead: ((_ attempt: Int) -> Void)? = nil
    ) async -> Data? {
        guard let loaded = await logImages.load(sessionId: sessionId, duringRead: duringRead) else {
            return nil
        }
        return encodedResponse(
            snapshot: loaded.snapshot, images: images, logImages: loaded.images, limit: limit, after: cursor
        )
    }

    static func encodedResponse(
        snapshot: TranscriptSnapshot,
        images: [RemoteKittyImageCapture.RetainedImageInfo],
        logImages: TranscriptPromptAttachments = TranscriptPromptAttachments(),
        limit: Int?,
        after cursor: TranscriptCursor? = nil
    ) -> Data? {
        // Associate before windowing so dropped turns cannot donate images to
        // the oldest visible turn.
        let augmented = TranscriptImageAssociation.attach(images: images, logImages: logImages, to: snapshot)
        let windowed = augmented.remoteWindow(limit: limit, after: cursor)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(windowed)
    }
}
