import SwiftUI
import CopilotProjectsProtocol
import CopilotProjectsUI

/// One turn as a card of the transcript drawer, with the images this app can read for it.
struct TranscriptTurnCard: View {
    let turn: TranscriptTurn
    let imageCapture: RemoteKittyImageCapture?
    var promptAttachments: [TranscriptPromptAttachments.Item] = []
    var toolImages: [TranscriptPromptAttachments.Item] = []
    var isPending = false
    var pendingMode: RemotePromptMode? = nil
    /// What a queued prompt's row offers, and whether each can be pressed now.
    var queueActions: [(kind: RemoteSessionActionKind, title: String, enabled: Bool)] = []
    var onQueueAction: (RemoteSessionActionKind) -> Void = { _ in }
    let onPreview: (TranscriptImagePreviewItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TranscriptTurnView(
                turn: Self.turn(
                    turn,
                    hasImageCapture: imageCapture != nil,
                    promptAttachments: promptAttachments,
                    toolImages: toolImages
                ),
                isPending: isPending,
                pendingMode: pendingMode,
                queueActions: queueActions,
                onQueueAction: onQueueAction,
                image: imageView
            )
        }
        .opacity(isPending ? 0.68 : 1)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Divider() }
    }

    /// The turn with the images the card draws. Among the replies, the terminal's images, while
    /// there is a capture to read them from. Under the prompt and the tool rows, one image for
    /// each one the event log names, in place of the turn's own refs to them: those name only the
    /// images whose bytes were read, and the card also shows the ones that could not be.
    static func turn(
        _ turn: TranscriptTurn,
        hasImageCapture: Bool,
        promptAttachments: [TranscriptPromptAttachments.Item],
        toolImages: [TranscriptPromptAttachments.Item]
    ) -> TranscriptTurn {
        let amongReplies = hasImageCapture
            ? (turn.images ?? []).filter { $0.toolCallId == nil && $0.isPromptAttachment != true }
            : []
        let fromEventLog = (promptAttachments + toolImages).map {
            TranscriptImageRef(
                imageId: $0.identity.imageId, contentVersion: $0.identity.version,
                toolCallId: $0.toolCallId, isPromptAttachment: $0.toolCallId == nil ? true : nil
            )
        }
        return TranscriptTurn(
            id: turn.id,
            startedAt: turn.startedAt,
            endedAt: turn.endedAt,
            kind: turn.kind,
            userContent: turn.userContent,
            assistantMessages: turn.assistantMessages,
            tools: turn.tools,
            isAborted: turn.isAborted,
            images: amongReplies + fromEventLog,
            error: turn.error,
            reasoningSteps: turn.reasoningSteps
        )
    }

    /// An event-log image is drawn from the bytes read for it, or as unavailable; the terminal's
    /// from the capture.
    @ViewBuilder
    private func imageView(_ ref: TranscriptImageRef) -> some View {
        if let item = (promptAttachments + toolImages).first(where: {
            $0.identity.imageId == ref.imageId && $0.identity.version == ref.contentVersion
        }) {
            TranscriptImageView(identity: item.identity, data: item.data, onPreview: onPreview)
        } else if let imageCapture {
            TranscriptImageView(
                identity: TranscriptImageIdentity(
                    sessionId: imageCapture.sessionId,
                    imageId: ref.imageId,
                    version: ref.contentVersion
                ),
                data: imageCapture.imageData(imageId: ref.imageId, version: ref.contentVersion),
                onPreview: onPreview
            )
        }
    }
}
