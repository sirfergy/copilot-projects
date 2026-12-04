import CopilotProjectsProtocol
import CopilotProjectsStyle
import SwiftUI

#if (canImport(UIKit) && !os(watchOS)) || canImport(AppKit)

/// One turn of a transcript: its label and time, the prompt and its images, the reasoning, the
/// replies with the images shown among them, the tools and a failure.
///
/// The pieces are siblings with no container of their own, so the caller's container lays them
/// out. `image` draws an image the turn refers to, wherever its ref places it: under the prompt,
/// among the replies, or under the tool row that returned it.
public struct TranscriptTurnView<ImageContent: View>: View {
    private let turn: TranscriptTurn
    private let pendingMode: RemotePromptMode?
    private let queueActions: [(kind: RemoteSessionActionKind, title: String, enabled: Bool)]
    private let onQueueAction: (RemoteSessionActionKind) -> Void
    private let image: (TranscriptImageRef) -> ImageContent

    /// - Parameters:
    ///   - pendingMode: Set when the turn is a prompt Copilot has not taken yet. The prompt is
    ///     labelled by it and shows no time.
    ///   - queueActions: What a pending prompt's label offers, and whether each can be pressed now.
    public init(
        turn: TranscriptTurn,
        pendingMode: RemotePromptMode? = nil,
        queueActions: [(kind: RemoteSessionActionKind, title: String, enabled: Bool)] = [],
        onQueueAction: @escaping (RemoteSessionActionKind) -> Void = { _ in },
        @ViewBuilder image: @escaping (TranscriptImageRef) -> ImageContent
    ) {
        self.turn = turn
        self.pendingMode = pendingMode
        self.queueActions = queueActions
        self.onQueueAction = onQueueAction
        self.image = image
    }

    public var body: some View {
        HStack(spacing: 6) {
            Text(turn.kind == "scheduled" ? "Scheduled" :
                turn.kind == "automated" ? "Automated" : "You")
                .font(.caption.weight(.semibold))
                .foregroundStyle(StudioStyle.secondaryText)
            if let pendingMode {
                Text(pendingMode == .enqueue ? "Queued" : "Pending")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(StudioStyle.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(StudioStyle.secondaryText.opacity(0.14)))
            }
            if turn.isAborted {
                Text("Stopped")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.orange.opacity(0.12)))
            }
            if turn.error != nil {
                Text("Failed")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.red.opacity(0.12)))
            }
            Spacer()
            ForEach(queueActions, id: \.kind) { action in
                Button(action.title) { onQueueAction(action.kind) }
                    .buttonStyle(.borderless)
                    .font(.caption2.weight(.semibold))
                    .disabled(!action.enabled)
            }
            if pendingMode == nil {
                Text(turn.startedAt, style: .time)
                    .font(.caption2)
                    .foregroundStyle(StudioStyle.secondaryText)
            }
        }

        if !turn.userContent.isEmpty {
            if turn.kind == "scheduled" || turn.kind == "automated" {
                foldedPrompt
            } else {
                transcriptText(turn.userContent)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .fill(StudioStyle.message)
                    )
                    .id(pendingMode != nil ? TranscriptMessageID.pending(message: turn.id) : .user(turn: turn.id))
            }
        }

        ForEach(turn.images?.filter { $0.isPromptAttachment == true } ?? [], id: \.placeID) { ref in
            image(ref)
        }

        if !turn.nonEmptyReasoningSteps.isEmpty {
            TranscriptReasoningView(
                turnID: turn.id,
                steps: turn.nonEmptyReasoningSteps,
                summaryLabel: turn.reasoningSummaryLabel,
                latestHeading: turn.latestReasoningHeading
            )
        }

        ForEach(turn.timelineItems()) { item in
            switch item {
            case .assistant(let message):
                VStack(alignment: .leading, spacing: 5) {
                    Text("Copilot")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(StudioStyle.secondaryText)
                    transcriptText(message.content)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .id(TranscriptMessageID.assistant(turn: turn.id, message: message.id))
            case .image(let ref):
                image(ref)
            }
        }

        if !turn.tools.isEmpty {
            TranscriptToolsSection(
                tools: turn.tools,
                isTurnInProgress: turn.endedAt == nil && !turn.isAborted,
                images: turn.images?.filter { $0.toolCallId != nil } ?? [],
                image: image
            )
        }
        if let error = turn.error {
            TranscriptTurnFailure(error: error)
        }
    }

    /// A prompt that a schedule or an automation sent, not the reader: folded until asked for.
    private var foldedPrompt: some View {
        let title = turn.kind == "scheduled" ? "Scheduled prompt" : "Automated prompt"
        return TranscriptDisclosureSection(
            icon: "text.bubble",
            title: title,
            subtitle: nil,
            accessibilityLabel: title,
            accessibilityIdentifier: "transcript-prompt-toggle"
        ) {
            EmptyView()
        } content: {
            transcriptText(turn.userContent)
                .id(TranscriptMessageID.user(turn: turn.id))
        }
    }

    /// A message, compared by its text: while one message streams, the turn's others are not
    /// rendered again.
    private func transcriptText(_ text: String) -> some View {
        MarkdownText(text: text)
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A message's identity among all the messages its container shows. A message id can recur in
/// another turn, so each is told apart by its turn as well.
enum TranscriptMessageID: Hashable {
    case user(turn: String)
    case pending(message: String)
    case assistant(turn: String, message: String)
    case thinking(turn: String, index: Int)
}

private extension TranscriptImageRef {
    /// An image's place among the images of one piece of a turn. The bytes behind an id change
    /// with its version, and a changed image is a new one.
    var placeID: String { "\(imageId)-\(contentVersionText)" }
}

private struct TranscriptDisclosureSection<Badge: View, Content: View>: View {
    let icon: String
    let title: String
    let subtitle: String?
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    @State private var isExpanded = false
    @ViewBuilder let badge: () -> Badge
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Image(systemName: icon)
                        .font(.caption)
                    Text(title)
                        .font(.caption.weight(.medium))
                        .layoutPriority(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text("· \(subtitle)")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    badge()
                    Spacer(minLength: 0)
                }
                .foregroundStyle(StudioStyle.secondaryText)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier(accessibilityIdentifier)

            if isExpanded {
                content()
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(StudioStyle.raised))
            }
        }
    }
}

private struct TranscriptReasoningView: View {
    let turnID: String
    let steps: [String]
    let summaryLabel: String
    let latestHeading: String?

    var body: some View {
        TranscriptDisclosureSection(
            icon: "brain",
            title: steps.count > 1 ? "Thinking (\(steps.count) steps)" : "Thinking",
            subtitle: latestHeading,
            accessibilityLabel: summaryLabel,
            accessibilityIdentifier: "transcript-thinking-toggle"
        ) {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    if index > 0 { Divider() }
                    MarkdownText(text: step)
                        .equatable()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .font(.callout)
                        .foregroundStyle(StudioStyle.secondaryText)
                        .id(TranscriptMessageID.thinking(turn: turnID, index: index))
                }
            }
        }
    }
}

/// The CLI's own failure text. It can be selected, or copied whole from the box's menu, so its
/// request ID can be shared.
private struct TranscriptTurnFailure: View {
    let error: TranscriptTurnError

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Request failed")
                    .font(.callout.weight(.semibold))
                Text(error.message)
                    .font(.callout)
                    .foregroundStyle(StudioStyle.secondaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                MarkdownText.copyToPasteboard(error.message)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("transcript-failure")
    }
}

/// How a turn's tools are named: in the line that opens them, to VoiceOver, and each in its row.
enum TranscriptTools {
    private static let pathToolNames: Set<String> = ["view", "edit", "create"]

    /// What a tool's row shows. Its title, or its name when it has no title. Before that its
    /// name, unless the title already says it. A path is cut in the middle, so its file name stays.
    static func row(for tool: TranscriptTool) -> (name: String?, title: String, truncation: Text.TruncationMode) {
        let title = tool.title.isEmpty ? tool.name : tool.title
        let titleSaysName = tool.name.caseInsensitiveCompare(title) == .orderedSame
        let isPath = pathToolNames.contains(tool.name) || (title.contains("/") && !title.contains(" "))
        return (tool.name.isEmpty || titleSaysName ? nil : tool.name, title, isPath ? .middle : .tail)
    }

    static func previewText(for tools: [TranscriptTool]) -> String {
        var counts: [String: Int] = [:]
        var names: [String] = []
        for tool in tools {
            let name = [tool.name, tool.title].first { !$0.isEmpty } ?? "tool"
            if counts[name] == nil { names.append(name) }
            counts[name, default: 0] += 1
        }
        return names.map { name in
            let count = counts[name, default: 1]
            return count > 1 ? "\(name) ×\(count)" : name
        }.joined(separator: ", ")
    }

    static func summaryLabel(
        for tools: [TranscriptTool],
        isTurnInProgress: Bool = true,
        imageCount: Int = 0
    ) -> String {
        var parts = ["Tools (\(tools.count) \(tools.count == 1 ? "tool" : "tools"))"]
        let preview = previewText(for: tools)
        if !preview.isEmpty { parts.append(preview) }
        let failed = tools.filter { $0.success == false }.count
        if failed > 0 { parts.append("\(failed) failed") }
        if isTurnInProgress {
            let running = tools.filter { $0.success == nil }.count
            if running > 0 { parts.append("\(running) running") }
        }
        if imageCount > 0 { parts.append(Self.imageCountText(imageCount)) }
        return parts.joined(separator: " · ")
    }

    fileprivate static func imageCountText(_ count: Int) -> String {
        count == 1 ? "1 image" : "\(count) images"
    }
}

private struct TranscriptToolsSection<ImageContent: View>: View {
    let tools: [TranscriptTool]
    let isTurnInProgress: Bool
    /// Images the tools returned, each shown under the row whose id is its `toolCallId`.
    let images: [TranscriptImageRef]
    let image: (TranscriptImageRef) -> ImageContent

    var body: some View {
        let failedCount = tools.filter { $0.success == false }.count
        TranscriptDisclosureSection(
            icon: "wrench.and.screwdriver",
            title: "Tools",
            subtitle: TranscriptTools.previewText(for: tools),
            accessibilityLabel: TranscriptTools.summaryLabel(
                for: tools,
                isTurnInProgress: isTurnInProgress,
                imageCount: images.count
            ),
            accessibilityIdentifier: "transcript-tools-toggle"
        ) {
            if failedCount > 0 {
                Text("· \(failedCount) failed")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
                    .layoutPriority(1)
            }
            // A badge, not part of the subtitle: the subtitle is one line and truncates.
            if !images.isEmpty {
                Text("· \(TranscriptTools.imageCountText(images.count))")
                    .font(.caption.weight(.medium))
                    .layoutPriority(1)
            }
            if isTurnInProgress, tools.contains(where: { $0.success == nil }) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(tools) { tool in
                    let status = status(for: tool)
                    let row = TranscriptTools.row(for: tool)
                    HStack(spacing: 7) {
                        Image(systemName: status.icon)
                            .foregroundStyle(status.color)
                            .accessibilityLabel(status.label)
                        if let name = row.name {
                            Text(name)
                                .fontWeight(.light)
                                .foregroundStyle(StudioStyle.secondaryText.opacity(0.75))
                                .lineLimit(1)
                                .layoutPriority(1)
                        }
                        Text(row.title)
                            .foregroundStyle(StudioStyle.secondaryText)
                            .lineLimit(1)
                            .truncationMode(row.truncation)
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .accessibilityElement(children: .combine)
                    ForEach(images.filter { $0.toolCallId == tool.id }, id: \.placeID) { ref in
                        image(ref)
                    }
                }
            }
            .textSelection(.enabled)
        }
    }

    private func status(for tool: TranscriptTool) -> (icon: String, color: Color, label: String) {
        switch tool.success {
        case true: ("checkmark.circle.fill", .green, "Succeeded")
        case false: ("xmark.circle.fill", .red, "Failed")
        case nil: ("circle.dotted", StudioStyle.secondaryText, isTurnInProgress ? "Running" : "Stopped")
        }
    }
}

#endif
