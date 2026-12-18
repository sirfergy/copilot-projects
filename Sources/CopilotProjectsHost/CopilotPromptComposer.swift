import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers
import CopilotProjectsCore
import CopilotProjectsProtocol

enum DesktopScreenshotAttachmentImage {
    struct NormalizedAttachment: Sendable, Equatable {
        let data: Data
        let mimeType: String
        let displayName: String
        let previewPNGData: Data

        init(
            data: Data,
            mimeType: String,
            displayName: String? = nil,
            previewPNGData: Data = Data()
        ) {
            self.data = data
            self.mimeType = mimeType
            self.displayName = displayName
                .flatMap { RemoteAttachmentContract.sanitizeDisplayName($0, fallbackMimeType: mimeType) }
                ?? RemoteAttachmentContract.defaultDisplayName(forMimeType: mimeType)
            self.previewPNGData = previewPNGData
        }
    }

    enum PasteboardSource {
        case fileURLs([URL])
        case imagePayloads([Data])
    }

    enum AttachmentError: LocalizedError, Equatable {
        case invalid
        case unsupportedModelForImage
        case tooLarge
        case emptyPasteboard
        case tooManyImages(Int)
        case tooManyAttachments(Int)

        var errorDescription: String? {
            switch self {
            case .invalid:
                "Choose a valid screenshot (up to 16 megapixels and 20 MB) or UTF-8 text file (up to 512 KB)."
            case .unsupportedModelForImage:
                "The selected model does not support image attachments. Switch to a vision-capable model or attach text files."
            case .tooLarge:
                "This attachment cannot fit the upload size limit."
            case .emptyPasteboard:
                "Clipboard does not contain a supported file or image."
            case .tooManyImages(let limit):
                "This model allows up to \(limit) screenshot(s) per message."
            case .tooManyAttachments(let limit):
                "This session allows up to \(limit) attachment(s) per message."
            }
        }
    }

    static let maxSourceBytes = 20 * 1_024 * 1_024

    static func normalized(
        _ data: Data,
        limits: RemoteImageCapabilities,
        displayName: String? = nil
    ) throws -> NormalizedAttachment {
        guard limits.isValid,
              !data.isEmpty,
              data.count <= maxSourceBytes,
              let source = CGImageSourceCreateWithData(
                  data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              CGImageSourceGetCount(source) >= 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              width <= 16_384, height <= 16_384,
              width <= RemoteAttachmentContract.maxPixels / height,
              let previewCGImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: TranscriptImageDecoder.previewDimension,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary),
              let previewPNGData = NSBitmapImageRep(cgImage: previewCGImage)
                  .representation(using: .png, properties: [:]) else {
            throw AttachmentError.invalid
        }

        if let sourceType = CGImageSourceGetType(source) as String?,
           let directMime = sourceType == "public.png" ? "image/png"
               : (sourceType == "public.jpeg" ? "image/jpeg" : nil),
           limits.mimeTypes.contains(directMime),
           data.count <= limits.maxBytes {
            return NormalizedAttachment(
                data: data,
                mimeType: directMime,
                displayName: displayName,
                previewPNGData: previewPNGData
            )
        }

        guard let normalizedCGImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4_096,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary) else {
            throw AttachmentError.invalid
        }
        let bitmap = NSBitmapImageRep(cgImage: normalizedCGImage)
        if limits.mimeTypes.contains("image/png"),
           let png = bitmap.representation(using: .png, properties: [:]),
           png.count <= limits.maxBytes {
            return NormalizedAttachment(
                data: png,
                mimeType: "image/png",
                displayName: displayName,
                previewPNGData: previewPNGData
            )
        }
        if limits.mimeTypes.contains("image/jpeg") {
            for factor in [0.9, 0.75, 0.6] {
                if let jpeg = bitmap.representation(
                    using: .jpeg,
                    properties: [.compressionFactor: factor]
                ), jpeg.count <= limits.maxBytes {
                    return NormalizedAttachment(
                        data: jpeg,
                        mimeType: "image/jpeg",
                        displayName: displayName,
                        previewPNGData: previewPNGData
                    )
                }
            }
        }
        throw AttachmentError.tooLarge
    }

    static func normalizedFile(
        _ url: URL,
        imageLimits: RemoteImageCapabilities?,
        allowTextFiles: Bool = true
    ) throws -> NormalizedAttachment {
        if let textMime = canonicalTextMimeType(for: url) {
            guard allowTextFiles else {
                throw AttachmentError.invalid
            }
            let rawData = try readTextFileData(url)
            guard let validatedData = RemoteAttachmentContract.validateTextData(rawData) else {
                throw RemoteAttachmentError.unsupportedText
            }
            return NormalizedAttachment(
                data: validatedData,
                mimeType: textMime,
                displayName: url.lastPathComponent,
                previewPNGData: Data()
            )
        }
        if isSupportedImageFileURL(url) {
            guard let imageLimits, imageLimits.isValid else {
                throw AttachmentError.unsupportedModelForImage
            }
            let rawData = try readImageFileData(url)
            return try normalized(rawData, limits: imageLimits, displayName: url.lastPathComponent)
        }
        throw RemoteAttachmentError.unsupportedText
    }

    static func allowedPickerContentTypes(allowImages: Bool, allowTextFiles: Bool) -> [UTType] {
        var types: [UTType] = []
        if allowImages {
            types.append(contentsOf: [.png, .jpeg, .image])
        }
        if allowTextFiles {
            for fallbackType in pickerTextContentTypes {
                if !types.contains(fallbackType) {
                    types.append(fallbackType)
                }
            }
            let extraExtensions = RemoteAttachmentContract.extensionToTextMimeType.keys.sorted()
            for ext in extraExtensions {
                if let utType = UTType(filenameExtension: ext), !types.contains(utType) {
                    types.append(utType)
                }
            }
        }
        return types
    }

    private static let pickerTextContentTypes: [UTType] = [
        .json, .plainText, .sourceCode, .script, .xml, .yaml, .commaSeparatedText, .tabSeparatedText, .html,
    ]

    static func hasPasteboardImage(
        _ pasteboard: NSPasteboard = .general,
        allowImages: Bool = true,
        allowTextFiles: Bool = true
    ) -> Bool {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], urls.contains(where: {
            isSupportedAttachmentFileURL($0, allowImages: allowImages, allowTextFiles: allowTextFiles)
        }) {
            return true
        }
        guard allowImages else { return false }
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType("public.jpeg"),
            .tiff,
        ]
        return (pasteboard.pasteboardItems ?? []).contains { item in
            imageTypes.contains { item.types.contains($0) }
        }
    }

    static func pasteboardSources(
        from pasteboard: NSPasteboard = .general,
        remainingCapacity: Int,
        maxImages: Int,
        allowImages: Bool = true,
        allowTextFiles: Bool = true
    ) throws -> PasteboardSource {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            if !allowImages && urls.contains(where: isSupportedImageFileURL) {
                throw AttachmentError.unsupportedModelForImage
            }
            if !allowTextFiles && urls.contains(where: isSupportedTextFileURL) {
                throw AttachmentError.invalid
            }
            let matchingURLs = urls.filter {
                isSupportedAttachmentFileURL($0, allowImages: allowImages, allowTextFiles: allowTextFiles)
            }
            if !matchingURLs.isEmpty {
                guard matchingURLs.count <= remainingCapacity else {
                    throw allowTextFiles
                        ? AttachmentError.tooManyAttachments(maxImages)
                        : AttachmentError.tooManyImages(maxImages)
                }
                return .fileURLs(matchingURLs)
            }
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType("public.jpeg"),
            .tiff,
        ]
        let items = (pasteboard.pasteboardItems ?? []).filter { item in
            imageTypes.contains { item.types.contains($0) }
        }
        if !items.isEmpty && !allowImages {
            throw AttachmentError.unsupportedModelForImage
        }
        guard allowImages, !items.isEmpty else {
            throw AttachmentError.emptyPasteboard
        }
        guard items.count <= remainingCapacity else {
            throw AttachmentError.tooManyImages(maxImages)
        }
        var payloads: [Data] = []
        for item in items {
            guard let matchedType = imageTypes.first(where: { item.types.contains($0) }),
                  let data = item.data(forType: matchedType),
                  !data.isEmpty,
                  data.count <= maxSourceBytes else {
                throw AttachmentError.invalid
            }
            payloads.append(data)
        }
        return .imagePayloads(payloads)
    }

    static func readImageFileData(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .isPackageKey, .fileSizeKey, .contentTypeKey,
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              values.isDirectory != true,
              values.isPackage != true,
              let size = values.fileSize,
              size > 0, size <= maxSourceBytes else {
            throw AttachmentError.invalid
        }
        if let contentType = values.contentType, !contentType.conforms(to: .image) {
            throw AttachmentError.invalid
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= maxSourceBytes else {
            throw AttachmentError.invalid
        }
        return data
    }

    static func readTextFileData(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .isPackageKey, .fileSizeKey,
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              values.isDirectory != true,
              values.isPackage != true,
              let size = values.fileSize,
              size > 0 else {
            throw RemoteAttachmentError.unsupportedText
        }
        guard size <= RemoteAttachmentContract.maxTextBytes else {
            throw RemoteAttachmentError.tooLarge
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            throw RemoteAttachmentError.unsupportedText
        }
        guard data.count <= RemoteAttachmentContract.maxTextBytes else {
            throw RemoteAttachmentError.tooLarge
        }
        return data
    }

    static func canonicalTextMimeType(for url: URL) -> String? {
        if !url.pathExtension.isEmpty,
           let mapped = RemoteAttachmentContract.canonicalTextMimeType(forExtension: url.pathExtension) {
            return mapped
        }
        guard let utType = (!url.pathExtension.isEmpty ? UTType(filenameExtension: url.pathExtension) : nil)
                ?? (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType,
              !utType.conforms(to: .image) else {
            return nil
        }
        if let ext = utType.preferredFilenameExtension,
           let mapped = RemoteAttachmentContract.canonicalTextMimeType(forExtension: ext) {
            return mapped
        }
        if pickerTextContentTypes.contains(where: { utType.conforms(to: $0) }) {
            return "text/plain"
        }
        return nil
    }

    static func isSupportedTextFileURL(_ url: URL) -> Bool {
        guard !url.hasDirectoryPath, canonicalTextMimeType(for: url) != nil else {
            return false
        }
        if let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
           values.isDirectory == true || values.isPackage == true {
            return false
        }
        return true
    }

    static func isSupportedAttachmentFileURL(
        _ url: URL,
        allowImages: Bool = true,
        allowTextFiles: Bool = true
    ) -> Bool {
        (allowTextFiles && isSupportedTextFileURL(url))
            || (allowImages && isSupportedImageFileURL(url))
    }

    static func isSupportedImageFileURL(_ url: URL) -> Bool {
        guard !url.hasDirectoryPath, canonicalTextMimeType(for: url) == nil else {
            return false
        }
        if let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentTypeKey]) {
            if values.isDirectory == true || values.isPackage == true {
                return false
            }
            if let type = values.contentType {
                return type.conforms(to: .image)
            }
        }
        guard !url.pathExtension.isEmpty,
              let type = UTType(filenameExtension: url.pathExtension) else {
            return false
        }
        return type.conforms(to: .image)
    }
}

/// A slash command the transcript composer acts on itself instead of sending it
/// to Copilot as a message.
struct ComposerSlashCommand: Identifiable, Equatable {
    let command: String
    let summary: String
    /// What follows the command, as a suggestion names it; nil when nothing does.
    var argument: String?

    var id: String { command }
    /// The command as a suggestion shows it, and what choosing it puts in the draft.
    var title: String { argument.map { "\(command) <\($0)>" } ?? command }
    var completion: String { argument == nil ? command : command + " " }

    static let rename = ComposerSlashCommand(command: "/rename", summary: "Rename this session", argument: "new name")
    static let renameUnavailable = "This session can't be renamed from here. Run /rename in its terminal."
    static let autopilot = ComposerSlashCommand(
        command: "/autopilot", summary: "Toggle autopilot; add on or off to set it")
    static let autopilotUnavailable = "Autopilot can't be switched from here. Run /autopilot in the session's terminal."
    static let resume = ComposerSlashCommand(
        command: "/resume", summary: "Open an ended Copilot session in a new tab", argument: "session id")
    static let ask = ComposerSlashCommand(
        command: "/ask", summary: "Ask a side question without adding to history (also /btw)",
        argument: "question")
    static let btw = ComposerSlashCommand(command: "/btw", summary: ask.summary, argument: "question")
    static let askTakesNoAttachments =
        "A side question takes no attachments. Remove them, or take the command off the draft to send it as a message."
    static let askTooLong = "A side question is at most 8,192 UTF-8 bytes."
    static let known = [
        ComposerSlashCommand(command: "/restart", summary: "Restart Copilot and preserve this session"),
        rename,
        autopilot,
        resume,
        ask,
        btw,
    ]

    /// Whether the command asks Copilot a side question, or on its own reopens the last answer.
    var asksSideQuestion: Bool { self == .ask || self == .btw }

    /// The known command `draft` starts with, whatever its case, and what follows
    /// it. A command that takes nothing is one only on its own; `/autopilot` is also
    /// one with `on` or `off` after it, whatever its case, answered in lower case, and
    /// `/resume` is one on its own or with a session id after it.
    static func parse(_ draft: String) -> (command: ComposerSlashCommand, argument: String)? {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = text.prefix { !$0.isWhitespace }
        guard let command = known.first(where: { $0.command == name.lowercased() }) else { return nil }
        let argument = text.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        // Anything but on or off after /autopilot is an objective, which only Copilot takes.
        let setting = argument.lowercased()
        if command == autopilot, ["on", "off"].contains(setting) { return (command, setting) }
        // Anything but a session id after /resume is for Copilot's own command.
        if command == resume, !argument.isEmpty, !CopilotSessionStore.isValidSessionId(argument) { return nil }
        return command.argument == nil && !argument.isEmpty ? nil : (command, argument)
    }

    /// The known commands a draft that starts with `/` could still become. `/btw` runs and is
    /// not offered: it is another name for `/ask`.
    static func suggestions(for draft: String) -> [ComposerSlashCommand] {
        let candidate = draft.drop(while: \.isWhitespace).lowercased()
        guard candidate.hasPrefix("/"), !candidate.contains(where: \.isWhitespace) else { return [] }
        return known.filter { $0 != btw && $0.command.hasPrefix(candidate) }
    }
}

@MainActor
final class DesktopSessionPromptComposer: ObservableObject {
    struct StagedAttachment: Identifiable, Equatable, Sendable {
        let id: String
        let attachment: RemoteAttachment
        let data: Data
        let previewPNGData: Data
        let previewImageId: UInt32
        let previewVersion: UInt64

        var displayName: String {
            attachment.displayName ?? RemoteAttachmentContract.defaultDisplayName(forMimeType: attachment.mimeType)
        }

        var isImage: Bool {
            attachment.isImage
        }
    }

    let sessionId: String
    let attachmentStore: RemoteAttachmentStore
    @Published var prompt: String = ""
    @Published var mode: RemotePromptMode = .immediate
    @Published var isPromptFieldFocused = false
    @Published var shouldFocusOnAppear = false
    @Published private(set) var attachments: [StagedAttachment] = []
    @Published private(set) var attachedEpoch: String?
    @Published private(set) var statusMessage: String?
    @Published private(set) var isSending = false
    @Published private(set) var isAttaching = false
    @Published private(set) var pendingOperationId: String?
    private var pendingOperation: (epoch: String, followUpDraft: String)?
    private var previewSequence: UInt32 = 0
    private var attachGeneration: UInt64 = 0
    /// Set by the model: why this session can't be restarted right now, and the
    /// call that asks its tracker to restart it.
    var restartBlockedReason: @MainActor () -> String? = { "Copilot is not ready to restart" }
    var restart: @MainActor () async -> RemoteWorkflowActionResult = { RemoteWorkflowActionResult(state: .rejected) }
    /// Set by the model: why `/rename` with that name can't run, and the call that asks
    /// the session's tracker to rename it.
    var renameBlockedReason: @MainActor (String) -> String? = { _ in ComposerSlashCommand.renameUnavailable }
    var rename: @MainActor (String) async -> RemoteWorkflowActionResult = { _ in
        RemoteWorkflowActionResult(state: .rejected)
    }
    /// Set by the model: why `/autopilot` can't run, whether the session shows autopilot, and
    /// the call that asks the session's tracker to switch autopilot on or off.
    var autopilotBlockedReason: @MainActor () -> String? = { ComposerSlashCommand.autopilotUnavailable }
    var showsAutopilot: @MainActor () -> Bool = { false }
    var switchAutopilot: @MainActor (Bool) async -> RemoteWorkflowActionResult = { _ in
        RemoteWorkflowActionResult(state: .rejected)
    }
    /// Set by the model: the call that opens an ended Copilot session, named by its id, in a new
    /// tab and answers why it could not, and the call that opens Find Session.
    var resume: @MainActor (String) -> String? = { _ in "This session is no longer open" }
    var findSession: @MainActor () -> Void = {}

    /// What the panel by the composer shows of a side question.
    enum SidePanel: Equatable {
        /// Copilot is answering; `since` is when it was asked, which the panel counts from.
        case asking(question: String, since: Date)
        case answered(question: String, answer: String)
        /// Copilot did not answer; `reason` is in the words of `ask-session`.
        case failed(question: String, reason: String)
        /// `/ask` on its own found no answer given in the conversation the session is in.
        case noAnswer

        /// What the command's answer makes of a question: the answer, or why there is none in its words.
        init(question: String, response: ControlResponse) {
            self = if response.ok, let answer = response.text {
                .answered(question: question, answer: answer)
            } else {
                .failed(question: question, reason: response.error ?? "")
            }
        }

        /// What Copy takes: the answer, or a question that was not answered, to be pasted and asked again.
        var copied: String? {
            if case .answered(_, let answer) = self { answer } else if case .failed = self { title } else { nil }
        }

        /// Said to VoiceOver when the panel changes, long after Run: that there is an answer, or why there is none.
        var announcement: String? {
            if case .answered = self { return "Copilot answered the side question" }
            if case .failed(_, let reason) = self { return reason }
            return self == .noAnswer ? title : nil
        }

        var title: String {
            switch self {
            case .asking(let question, _), .answered(let question, _), .failed(let question, _):
                "/ask \(question)"
            case .noAnswer: "No side answer in this conversation yet. Type /ask and a question."
            }
        }
    }
    /// The panel, which outlives the composer's redraws; nil when it is closed.
    @Published private(set) var sidePanel: SidePanel?
    @Published private(set) var isAsking = false
    /// Set by the model: asks the session's Copilot a side question as `ask-session` does, and
    /// reads the last answer given in the conversation the session is in.
    var ask: @MainActor (String) async -> ControlResponse = { _ in .failure("This session is no longer open") }
    var lastSideAnswer: @MainActor () -> (question: String, answer: String)? = { nil }

    /// The slash command the draft is. Send runs it rather than sending the
    /// draft to Copilot as a message.
    var slashCommand: ComposerSlashCommand? {
        ComposerSlashCommand.parse(prompt)?.command
    }

    /// Why the draft's slash command can't run right now; nil when it can.
    var slashCommandBlockedReason: String? {
        guard let (command, argument) = ComposerSlashCommand.parse(prompt) else { return nil }
        if command.asksSideQuestion {
            if isAttaching || !attachments.isEmpty { return ComposerSlashCommand.askTakesNoAttachments }
            // The command would refuse it once the field had been emptied.
            if argument.utf8.count > SessionInputValidation.maximumPromptBytes { return ComposerSlashCommand.askTooLong }
            return isAsking ? AppModel.anotherSideQuestion : nil
        }
        if command == .autopilot { return autopilotBlockedReason() }
        if command == .resume { return nil }
        return command == .rename ? renameBlockedReason(argument) : restartBlockedReason()
    }

    init(
        sessionId: String,
        attachmentStore: RemoteAttachmentStore = RemoteAttachmentStore()
    ) {
        self.sessionId = sessionId
        self.attachmentStore = attachmentStore
    }

    func imageLimits(
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) -> RemoteImageCapabilities? {
        guard operation.support == .receipts,
              let epoch = operation.conversationEpoch,
              RemoteAttachmentContract.validScope(sessionId: sessionId, conversationEpoch: epoch),
              let workflow,
              workflow.supports(.send, at: now),
              workflow.capabilities.contains(RemoteAttachmentContract.capability),
              let limits = workflow.imageAttachments,
              limits.isValid else {
            return nil
        }
        return limits
    }

    func supportsFileAttachments(
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) -> Bool {
        guard operation.support == .receipts,
              let epoch = operation.conversationEpoch,
              RemoteAttachmentContract.validScope(sessionId: sessionId, conversationEpoch: epoch),
              let workflow,
              workflow.supports(.send, at: now),
              workflow.capabilities.contains(RemoteAttachmentContract.fileCapability) else {
            return false
        }
        return true
    }

    func maxAttachmentCount(
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) -> Int {
        if supportsFileAttachments(workflow: workflow, operation: operation, now: now) {
            return RemoteAttachmentContract.maxAttachments
        }
        return imageLimits(workflow: workflow, operation: operation, now: now)?.maxImages ?? 0
    }

    func canAttach(
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) -> Bool {
        guard !isSending, !isAttaching, pendingOperationId == nil,
              let epoch = operation.conversationEpoch else {
            return false
        }
        let maxCount = maxAttachmentCount(workflow: workflow, operation: operation, now: now)
        guard maxCount > 0, attachments.count < maxCount else { return false }
        return attachments.isEmpty || attachedEpoch == epoch
    }

    func attachHelpText(
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) -> String {
        let limits = imageLimits(workflow: workflow, operation: operation, now: now)
        let allowText = supportsFileAttachments(workflow: workflow, operation: operation, now: now)
        if let limits, allowText {
            return "Attach files (JSON, Markdown, code, text up to 512 KB) or screenshots (up to \(limits.maxImages) images, \(limits.maxBytes / 1_024) KB each)."
        }
        if let limits {
            return "Attach PNG or JPEG screenshots (up to \(limits.maxImages) images, \(limits.maxBytes / 1_024) KB each)."
        }
        if allowText {
            return "Attach JSON, Markdown, code, or text files (up to \(RemoteAttachmentContract.maxAttachments) files, 512 KB each)."
        }
        return "Requires an active Copilot session with attachment support."
    }

    func attachmentsBlockedReason(
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) -> String? {
        guard !attachments.isEmpty else { return nil }
        guard operation.support == .receipts,
              let currentEpoch = operation.conversationEpoch,
              attachedEpoch == currentEpoch else {
            return "Attachments belong to an earlier conversation. Remove and reattach them."
        }
        guard let workflow, workflow.supports(.send, at: now) else {
            return "This session cannot send attachments right now."
        }
        let stagedAttachments = attachments.map(\.attachment)
        let limits = imageLimits(workflow: workflow, operation: operation, now: now)
        if stagedAttachments.contains(where: \.isImage) && limits == nil {
            return "This model or session cannot send screenshots right now. Remove them or switch to a vision-capable model."
        }
        guard RemoteAttachmentContract.accepts(
            stagedAttachments,
            capabilities: workflow.capabilities,
            imageLimits: limits,
            at: now
        ) else {
            return "Attachments expired or exceed this model's limits. Remove and reattach them."
        }
        return nil
    }

    func canSend(
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) -> Bool {
        guard !isSending else { return false }
        if slashCommand != nil { return slashCommandBlockedReason == nil }
        guard !isAttaching, pendingOperationId == nil,
              operation.support == .receipts,
              let epoch = operation.conversationEpoch,
              !epoch.isEmpty,
              let workflow,
              workflow.supports(.send, at: now),
              workflow.sendReady,
              SessionInputValidation.isValidPrompt(prompt),
              attachmentsBlockedReason(workflow: workflow, operation: operation, now: now) == nil else {
            return false
        }
        return true
    }

    func syncConversationEpoch(_ currentEpoch: String?) {
        if let currentEpoch, let pendingEpoch = pendingOperation?.epoch, pendingEpoch != currentEpoch {
            pendingOperationId = nil
            pendingOperation = nil
            statusMessage = "The conversation changed. Check the terminal before sending again."
        }
    }

    func reconcileReceipts(
        _ receipts: [RemoteOperationReceipt]?,
        conversationEpoch: String?
    ) {
        syncConversationEpoch(conversationEpoch)
        guard let pendingId = pendingOperationId,
              let receipt = receipts?.first(where: {
                  $0.operationId == pendingId
                      && $0.kind == RemoteSessionActionKind.send.rawValue
                      && ($0.state == .applied || $0.state == .rejected)
              }) else {
            return
        }
        let followUpDraft = pendingOperation?.followUpDraft ?? ""
        pendingOperationId = nil
        pendingOperation = nil
        if receipt.state == .applied {
            prompt = followUpDraft
            attachments = []
            attachedEpoch = nil
            statusMessage = nil
        } else {
            statusMessage = "Copilot did not accept this message. Review and try again."
        }
    }

    func attachImageData(
        _ rawDataList: [Data],
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) async {
        await attachSources(
            .imagePayloads(rawDataList),
            workflow: workflow,
            operation: operation,
            now: now
        )
    }

    func attachFiles(
        _ urls: [URL],
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) async {
        await attachSources(
            .fileURLs(urls),
            workflow: workflow,
            operation: operation,
            now: now
        )
    }

    @discardableResult
    func pasteFromPasteboard(
        _ pasteboard: NSPasteboard = .general,
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date = Date()
    ) async -> Bool {
        guard !isSending, !isAttaching, pendingOperationId == nil else {
            statusMessage = "Wait for the current action to finish before attaching files."
            return false
        }
        let limits = imageLimits(workflow: workflow, operation: operation, now: now)
        let allowText = supportsFileAttachments(workflow: workflow, operation: operation, now: now)
        let maxCount = maxAttachmentCount(workflow: workflow, operation: operation, now: now)
        guard maxCount > 0 else {
            statusMessage = "Select an active session with native controls before attaching files."
            return false
        }
        let remaining = max(0, maxCount - attachments.count)
        do {
            let source = try DesktopScreenshotAttachmentImage.pasteboardSources(
                from: pasteboard,
                remainingCapacity: remaining,
                maxImages: maxCount,
                allowImages: limits != nil,
                allowTextFiles: allowText
            )
            let beforeCount = attachments.count
            await attachSources(source, workflow: workflow, operation: operation, now: now)
            return attachments.count > beforeCount
        } catch {
            statusMessage = error.localizedDescription
            return false
        }
    }

    private func attachSources(
        _ source: DesktopScreenshotAttachmentImage.PasteboardSource,
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        now: Date
    ) async {
        let itemCount: Int = switch source {
        case .fileURLs(let urls): urls.count
        case .imagePayloads(let payloads): payloads.count
        }
        guard itemCount > 0 else { return }
        guard !isSending, !isAttaching, pendingOperationId == nil else {
            statusMessage = "Wait for the current action to finish before attaching files."
            return
        }
        let limits = imageLimits(workflow: workflow, operation: operation, now: now)
        let allowText = supportsFileAttachments(workflow: workflow, operation: operation, now: now)
        let maxCount = maxAttachmentCount(workflow: workflow, operation: operation, now: now)
        guard maxCount > 0, let epoch = operation.conversationEpoch else {
            statusMessage = "Select an active session with native controls before attaching files."
            return
        }
        if !attachments.isEmpty && attachedEpoch != epoch {
            statusMessage = "Attachments belong to an earlier conversation. Remove saved attachments before attaching new ones."
            return
        }
        guard attachments.count + itemCount <= maxCount else {
            statusMessage = "This session allows up to \(maxCount) attachment(s) per message."
            return
        }
        let existingImageCount = attachments.filter(\.isImage).count
        let targetSessionId = sessionId
        let store = attachmentStore
        attachGeneration &+= 1
        let generation = attachGeneration
        isAttaching = true
        defer {
            if attachGeneration == generation {
                isAttaching = false
            }
        }
        let result: Result<[(RemoteAttachment, DesktopScreenshotAttachmentImage.NormalizedAttachment)], Error> =
            await Task.detached {
                var stored: [(RemoteAttachment, DesktopScreenshotAttachmentImage.NormalizedAttachment)] = []
                do {
                    let normalizedList: [DesktopScreenshotAttachmentImage.NormalizedAttachment]
                    switch source {
                    case .fileURLs(let urls):
                        normalizedList = try urls.map {
                            try DesktopScreenshotAttachmentImage.normalizedFile(
                                $0,
                                imageLimits: limits,
                                allowTextFiles: allowText
                            )
                        }
                    case .imagePayloads(let rawDataList):
                        guard let limits else {
                            throw DesktopScreenshotAttachmentImage.AttachmentError.unsupportedModelForImage
                        }
                        normalizedList = try rawDataList.map {
                            try DesktopScreenshotAttachmentImage.normalized($0, limits: limits)
                        }
                    }
                    let newImageCount = normalizedList.filter {
                        RemoteAttachmentContract.isImageMimeType($0.mimeType)
                    }.count
                    if newImageCount > 0 {
                        guard let limits, existingImageCount + newImageCount <= limits.maxImages else {
                            throw DesktopScreenshotAttachmentImage.AttachmentError.tooManyImages(
                                limits?.maxImages ?? 0
                            )
                        }
                    }
                    for normalized in normalizedList {
                        let id = UUID().uuidString.lowercased()
                        let isImage = RemoteAttachmentContract.isImageMimeType(normalized.mimeType)
                        let metadata = try store.store(
                            normalized.data,
                            id: id,
                            sessionId: targetSessionId,
                            conversationEpoch: epoch,
                            mimeType: normalized.mimeType,
                            displayName: normalized.displayName,
                            now: now,
                            limits: isImage ? limits : nil
                        )
                        stored.append((metadata, normalized))
                    }
                    return .success(stored)
                } catch {
                    for (metadata, _) in stored {
                        try? FileManager.default.removeItem(at: store.root.appendingPathComponent("\(metadata.id).image"))
                        try? FileManager.default.removeItem(at: store.root.appendingPathComponent("\(metadata.id).json"))
                    }
                    return .failure(error)
                }
            }.value
        guard attachGeneration == generation else {
            if case .success(let stored) = result {
                for (metadata, _) in stored {
                    removeStoredFiles(id: metadata.id)
                }
            }
            return
        }
        switch result {
        case .success(let stored):
            let currentNewImages = stored.filter { $0.0.isImage }.count
            let imageCountValid = currentNewImages == 0 || (
                limits != nil && attachments.filter(\.isImage).count + currentNewImages <= (limits?.maxImages ?? 0)
            )
            guard attachments.isEmpty || attachedEpoch == epoch,
                  attachments.count + stored.count <= maxCount,
                  imageCountValid else {
                for (metadata, _) in stored {
                    removeStoredFiles(id: metadata.id)
                }
                statusMessage = "The conversation changed while attaching files. Try again."
                return
            }
            if attachments.isEmpty {
                attachedEpoch = epoch
            }
            for (metadata, normalized) in stored {
                attachments.append(makeStagedAttachment(metadata: metadata, normalized: normalized))
            }
            statusMessage = nil
        case .failure(let error):
            statusMessage = error.localizedDescription
        }
    }

    func removeAttachment(id: String) {
        guard !isSending, pendingOperationId == nil else { return }
        attachments.removeAll { $0.id == id }
        removeStoredFiles(id: id)
        if attachments.isEmpty {
            attachedEpoch = nil
        }
        statusMessage = nil
    }

    func clearAttachments(force: Bool = false) {
        guard force || (!isSending && pendingOperationId == nil) else { return }
        let ids = attachments.map(\.id)
        attachGeneration &+= 1
        isAttaching = false
        attachments = []
        attachedEpoch = nil
        statusMessage = nil
        for id in ids {
            removeStoredFiles(id: id)
        }
    }

    func dismissStatusMessage() {
        statusMessage = nil
    }

    func closeSidePanel() {
        sidePanel = nil
    }

    /// What Escape does in the composer. Without a panel to close it stays the field's own.
    var closeSidePanelOnEscape: (() -> Void)? {
        sidePanel == nil ? nil : { [weak self] in self?.closeSidePanel() }
    }

    /// What the draft's side question will read, when the tracker has counted Copilot's context.
    func sideQuestionCost(workflow: RemoteSessionWorkflow?) -> String? {
        guard let (command, argument) = ComposerSlashCommand.parse(prompt), command.asksSideQuestion,
              !argument.isEmpty, let tokens = workflow?.contextTokens else { return nil }
        return "Copilot reads the session's context again to answer: about \(tokens.formatted()) tokens."
    }

    /// Shows a queue action waiting (`nil`) and then its outcome. A taken-back prompt
    /// returns to the field ahead of any draft, as a refused send does.
    func showQueueAction(_ result: RemoteWorkflowActionResult?, takenBack text: String? = nil) {
        guard let result else { return statusMessage = "Waiting for Copilot to confirm..." }
        statusMessage = result.state == .applied ? nil : result.message
        if result.state == .applied, let text { prompt = prompt.isEmpty ? text : "\(text)\n\(prompt)" }
    }

    func previewItem(for item: StagedAttachment) -> TranscriptImagePreviewItem {
        TranscriptImagePreviewItem(
            id: TranscriptImageIdentity(
                sessionId: sessionId,
                imageId: item.previewImageId,
                version: item.previewVersion
            ),
            data: item.previewPNGData
        )
    }

    func send(
        workflow: RemoteSessionWorkflow?,
        operation: AgentOperationProjection,
        onAction: @MainActor (RemoteSessionAction) async -> RemoteWorkflowActionResult,
        now: Date = Date()
    ) async {
        if let (command, argument) = ComposerSlashCommand.parse(prompt) {
            // The request waits for the tracker's answer: a second Run in that time
            // was refused and re-enabled Run, and the answer erased a newer draft.
            guard !isSending else { return }
            if command.asksSideQuestion {
                // Refused, the draft and its attachments stay, and the composer says why.
                guard slashCommandBlockedReason == nil else { return }
                // The field is free at once for the next message, and is the person's from here on: a
                // question writes it this once, and never the status line.
                prompt = ""
                guard !argument.isEmpty else {
                    sidePanel = lastSideAnswer().map { .answered(question: $0.question, answer: $0.answer) }
                        ?? .noAnswer
                    return
                }
                isAsking = true
                sidePanel = .asking(question: argument, since: Date())
                let response = await ask(argument)
                isAsking = false
                // Not answered, the panel keeps the question and says why in the command's own words.
                sidePanel = SidePanel(question: argument, response: response)
                return
            }
            // /resume asks no tracker: with a session id it opens that session in a new tab, and
            // on its own it opens Find Session.
            if command == .resume {
                statusMessage = argument.isEmpty ? nil : resume(argument)
                if argument.isEmpty { findSession() }
                if statusMessage == nil { prompt = "" }
                return
            }
            let draft = prompt
            // On its own, /autopilot asks for off when the session shows autopilot and for on
            // otherwise, so a repeat before the shown mode changes asks for the same mode.
            let setting = command == .autopilot && argument.isEmpty ? (showsAutopilot() ? "off" : "on") : argument
            isSending = true
            statusMessage = "Waiting for Copilot to confirm..."
            let result = await (
                command == .autopilot ? switchAutopilot(setting == "on")
                    : command == .rename ? rename(argument) : restart())
            isSending = false
            let refused = command == .autopilot ? "Copilot did not take /autopilot."
                : command == .rename ? "Copilot did not rename this session." : "Copilot did not restart."
            // The transcript lists queued prompts, not queued commands, so the composer says what was queued.
            let queued = command == .autopilot ? "Copilot queued \(command.command) \(setting)." : nil
            statusMessage = result.state == .applied ? queued : result.message ?? refused
            if result.state == .applied, prompt == draft { prompt = "" }
            // An unknown outcome leaves the draft to be run again, and by then the session may show
            // the mode this run asked for. The draft becomes the command that says which way.
            if result.state == .indeterminate, command == .autopilot, prompt == draft {
                prompt = "\(command.command) \(setting)"
            }
            return
        }
        syncConversationEpoch(operation.conversationEpoch)
        if let blocked = attachmentsBlockedReason(workflow: workflow, operation: operation, now: now) {
            statusMessage = blocked
            return
        }
        guard canSend(workflow: workflow, operation: operation, now: now),
              let submittedEpoch = operation.conversationEpoch else {
            return
        }
        let action = RemoteSessionAction(
            kind: .send,
            prompt: prompt,
            mode: mode,
            attachmentIds: attachments.isEmpty ? nil : attachments.map(\.id)
        )
        guard action.isValid else {
            statusMessage = "Enter a valid prompt of at most 8,192 UTF-8 bytes."
            return
        }
        prompt = ""
        isSending = true
        statusMessage = "Waiting for Copilot to confirm..."
        func restoreSubmittedPrompt() {
            guard let submitted = action.prompt, !submitted.isEmpty else { return }
            prompt = prompt.isEmpty ? submitted : "\(submitted)\n\(prompt)"
        }
        if !attachments.isEmpty {
            let ids = attachments.map(\.id)
            let store = attachmentStore
            let targetSessionId = sessionId
            let verified = await Task.detached {
                ids.allSatisfy { id in
                    (try? store.image(
                        id: id,
                        sessionId: targetSessionId,
                        conversationEpoch: submittedEpoch,
                        now: now
                    )) != nil
                }
            }.value
            guard verified else {
                restoreSubmittedPrompt()
                isSending = false
                statusMessage = "Attachment is missing or expired. Remove and reattach it."
                return
            }
        }
        let result = await onAction(action)
        isSending = false
        switch result.state {
        case .applied:
            attachments = []
            attachedEpoch = nil
            pendingOperationId = nil
            pendingOperation = nil
            statusMessage = nil
        case .indeterminate:
            let followUpDraft = prompt
            restoreSubmittedPrompt()
            pendingOperationId = result.operationId
            pendingOperation = (submittedEpoch, followUpDraft)
            statusMessage = result.message ?? "Couldn't confirm the outcome. Inspect the terminal before trying again."
        case .rejected, .accepted:
            restoreSubmittedPrompt()
            pendingOperationId = nil
            pendingOperation = nil
            statusMessage = result.message ?? "Copilot did not accept this message."
        }
    }

    private func makeStagedAttachment(
        metadata: RemoteAttachment,
        normalized: DesktopScreenshotAttachmentImage.NormalizedAttachment
    ) -> StagedAttachment {
        previewSequence &+= 1
        // Keep attachment preview IDs outside Kitty's 24-bit 1...0xFFFFFF namespace.
        let imageId = 0x0100_0000 &+ (previewSequence & 0x00FF_FFFF)
        return StagedAttachment(
            id: metadata.id,
            attachment: metadata,
            data: normalized.data,
            previewPNGData: normalized.previewPNGData,
            previewImageId: imageId,
            previewVersion: UInt64(previewSequence)
        )
    }

    private func removeStoredFiles(id: String) {
        guard RemoteAttachmentContract.validID(id) else { return }
        let fm = FileManager.default
        let imageURL = attachmentStore.root.appendingPathComponent("\(id).image")
        let metadataURL = attachmentStore.root.appendingPathComponent("\(id).json")
        if fm.fileExists(atPath: imageURL.path) {
            try? fm.removeItem(at: imageURL)
        }
        if fm.fileExists(atPath: metadataURL.path) {
            try? fm.removeItem(at: metadataURL)
        }
    }
}

@MainActor
final class CopilotPromptComposer: NSObject, NSTextViewDelegate {
    enum Outcome {
        case started, cancelled, newTerminal
    }

    let alert = NSAlert()
    let textView: NSTextView
    let availableHosts: [RemoteHostInfo]
    private(set) var selectedHostId: String?
    private var hostPopUpButton: NSPopUpButton?
    /// The saved template the prompt follows, or nil for none. The pop-up is there
    /// when a template is saved.
    private(set) var selectedPromptTemplate: PromptTemplate?
    private(set) var promptTemplatePopUpButton: NSPopUpButton?
    /// The models offered for a new session on a host, by the host's id.
    private let launchModels: @MainActor (String?) -> [RemoteAvailableModel]
    /// "Default", which names no model, then the chosen host's models.
    let modelPopUpButton = NSPopUpButton(frame: .zero, pullsDown: false)
    /// "Default", which names no effort, then the levels the chosen model lists.
    let effortPopUpButton = NSPopUpButton(frame: .zero, pullsDown: false)
    /// Off each time. Unticked, no context size is named and Copilot's settings decide it.
    let longContextCheckbox = NSButton(
        checkboxWithTitle: "Request long context (otherwise use Copilot settings)", target: nil, action: nil)
    /// The model the session starts on with the effort and long context chosen for it, or nil where none is named.
    var selectedModel: RemoteModelSelection? {
        (modelPopUpButton.selectedItem?.representedObject as? RemoteAvailableModel).map {
            RemoteModelSelection(
                modelId: $0.id,
                reasoningEffort: effortPopUpButton.selectedItem?.representedObject as? String,
                contextTier: longContextCheckbox.state == .on ? "long_context" : nil)
        }
    }
    let autopilotCheckbox = NSButton(checkboxWithTitle: "Start in autopilot", target: nil, action: nil)
    var startsInAutopilot: Bool { autopilotCheckbox.state == .on }
    private let instructions = "Write the first prompt for an interactive Copilot session. "
        + "Return adds a line; Command-Return starts Copilot. "
        + "If startup fails, use the tab's Copy Starting Prompt menu before closing the tab or quitting."

    init(
        availableHosts: [RemoteHostInfo] = [.local],
        selectedHostId: String? = nil,
        promptTemplates: [PromptTemplate] = [],
        launchModels: @escaping @MainActor (String?) -> [RemoteAvailableModel] = { _ in [] }
    ) {
        self.availableHosts = availableHosts
        self.launchModels = launchModels
        self.selectedHostId = selectedHostId ?? availableHosts.first?.id
        let (scrollView, textView) = Self.makePromptEditorScrollView(
            initialText: "",
            font: .systemFont(ofSize: NSFont.systemFontSize)
        )
        self.textView = textView
        super.init()
        textView.setAccessibilityLabel("Starting prompt")
        textView.delegate = self
        alert.messageText = "Start Copilot with a Prompt"
        alert.addButton(withTitle: "Start Copilot")
        alert.addButton(withTitle: "Cancel")
        let terminalButton = alert.addButton(withTitle: "New Terminal")
        terminalButton.isHidden = true
        terminalButton.keyEquivalent = ""
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[0].keyEquivalentModifierMask = .command
        alert.buttons[1].keyEquivalent = "\u{1b}"
        let hasRemoteSelection = self.selectedHostId.map {
            $0.caseInsensitiveCompare(RemoteHostInfo.localId) != .orderedSame
        } == true
        // The rows above the prompt, top first: each a label and its pop-up, or the checkbox.
        var rows: [[NSView]] = []
        func label(_ title: String) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            return label
        }
        if availableHosts.count > 1 || hasRemoteSelection {
            let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
            for host in availableHosts {
                let title = host.isLocal ? host.displayName : "\(host.displayName) (\(host.sshTarget ?? host.id))"
                popUp.addItem(withTitle: title)
                popUp.lastItem?.representedObject = host.id
            }
            if let initialId = self.selectedHostId {
                if let idx = availableHosts.firstIndex(where: { $0.id.caseInsensitiveCompare(initialId) == .orderedSame }) {
                    popUp.selectItem(at: idx)
                } else {
                    popUp.addItem(withTitle: "Unavailable (\(initialId))")
                    popUp.lastItem?.representedObject = initialId
                    popUp.selectItem(at: popUp.numberOfItems - 1)
                }
            }
            self.selectedHostId = popUp.selectedItem?.representedObject as? String
            popUp.target = self
            popUp.action = #selector(hostSelectionChanged(_:))
            popUp.setAccessibilityLabel("Execution host")
            self.hostPopUpButton = popUp
            rows.append([label("Host:"), popUp])
        }
        if !promptTemplates.isEmpty {
            let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
            popUp.addItem(withTitle: "None")
            // `addItem(withTitle:)` removes an item with the same title, and a template can be named "None".
            for template in promptTemplates {
                let item = NSMenuItem(title: template.name, action: nil, keyEquivalent: "")
                item.representedObject = template
                popUp.menu?.addItem(item)
            }
            popUp.target = self
            popUp.action = #selector(promptTemplateChanged(_:))
            popUp.setAccessibilityLabel("Prompt template")
            self.promptTemplatePopUpButton = popUp
            rows.append([label("Template:"), popUp])
        }
        modelPopUpButton.target = self
        modelPopUpButton.action = #selector(modelChanged)
        modelPopUpButton.setAccessibilityLabel("Model")
        effortPopUpButton.setAccessibilityLabel("Reasoning effort")
        effortPopUpButton.toolTip = "Available when the selected model lists effort levels. "
            + "Default lets Copilot choose. None, when offered, turns reasoning off."
        longContextCheckbox.toolTip = "Availability depends on the selected model. Long-context pricing may apply."
        reloadModels()
        rows.append([label("Model:"), modelPopUpButton])
        rows.append([label("Effort:"), effortPopUpButton])
        rows.append([longContextCheckbox])
        rows.append([autopilotCheckbox])
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 184 + 30 * rows.count))
        for (index, row) in rows.reversed().enumerated() {
            let y = CGFloat(186 + 30 * index)
            if row.count == 2 {
                row[0].frame = NSRect(x: 0, y: y + 2, width: 64, height: 20)
                row[1].frame = NSRect(x: 68, y: y, width: 220, height: 24)
            } else {
                row[0].frame = NSRect(x: 0, y: y, width: 440, height: 24)
            }
            row.forEach(container.addSubview)
        }
        scrollView.frame = NSRect(x: 0, y: 0, width: 440, height: 180)
        container.addSubview(scrollView)
        alert.accessoryView = container
        alert.window.initialFirstResponder = textView
        updateValidation()
    }

    @objc private func hostSelectionChanged(_ sender: NSPopUpButton) {
        if let hostId = sender.selectedItem?.representedObject as? String {
            selectedHostId = hostId
        }
        reloadModels()
    }

    /// Lists the chosen host's models after "Default", and keeps the chosen one if that host lists it.
    private func reloadModels() {
        let chosen = selectedModel?.modelId
        let models = launchModels(selectedHostId)
        modelPopUpButton.removeAllItems()
        modelPopUpButton.addItem(withTitle: "Default")
        // `addItem(withTitle:)` removes an item with the same title, and a model can be named "Default".
        for model in models {
            let item = NSMenuItem(title: model.name, action: nil, keyEquivalent: "")
            item.representedObject = model
            modelPopUpButton.menu?.addItem(item)
        }
        modelPopUpButton.selectItem(at: 1 + (models.firstIndex { $0.id == chosen } ?? -1))
        modelPopUpButton.isEnabled = modelPopUpButton.numberOfItems > 1
        modelPopUpButton.toolTip = modelPopUpButton.isEnabled ? nil
            : "Models come from a Copilot session running on this host. "
                + "None had listed any when this panel last looked."
        modelChanged()
    }

    /// Offers what the chosen model lists: its effort levels after "Default", keeping the chosen level if
    /// it is one of them, and long context. What it does not list cannot be chosen, so it is not passed.
    @objc private func modelChanged() {
        let model = modelPopUpButton.selectedItem?.representedObject as? RemoteAvailableModel
        let chosen = effortPopUpButton.selectedItem?.representedObject as? String
        effortPopUpButton.removeAllItems()
        effortPopUpButton.addItem(withTitle: "Default")
        for level in model?.supportedReasoningEfforts ?? [] {
            let item = NSMenuItem(title: level.capitalized, action: nil, keyEquivalent: "")
            item.representedObject = level
            effortPopUpButton.menu?.addItem(item)
        }
        effortPopUpButton.selectItem(at: max(0, effortPopUpButton.indexOfItem(withRepresentedObject: chosen)))
        effortPopUpButton.isEnabled = effortPopUpButton.numberOfItems > 1
        longContextCheckbox.isEnabled = model?.longContextAvailable == true
        if !longContextCheckbox.isEnabled { longContextCheckbox.state = .off }
    }

    @objc private func promptTemplateChanged(_ sender: NSPopUpButton) {
        selectedPromptTemplate = sender.selectedItem?.representedObject as? PromptTemplate
        updateValidation()
    }

    /// Plain-text prompt editor shared by the starting-prompt composer and the
    /// pull request review prompt editor. Smart substitutions stay off so AppKit
    /// cannot rewrite prompt text.
    fileprivate static func makePromptEditorScrollView(
        initialText: String,
        font: NSFont
    ) -> (NSScrollView, NSTextView) {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 440, height: 180))
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = true
        textView.font = font
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        textView.string = initialText

        let scrollView = NSScrollView(frame: textView.frame)
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.documentView = textView
        return (scrollView, textView)
    }

    func textDidChange(_ notification: Notification) {
        updateValidation()
    }

    private func updateValidation() {
        // A template and the prompt after it share one prompt's size.
        let valid = SessionInputValidation.isValidPrompt(textView.string) && (selectedPromptTemplate.map {
            SessionInputValidation.isValidPrompt(PromptTemplates.prompt($0, goal: textView.string))
        } ?? true)
        let limit = selectedPromptTemplate.map(PromptTemplates.goalBytes(with:))
            ?? SessionInputValidation.maximumPromptBytes
        alert.buttons[0].isEnabled = valid
        alert.informativeText = valid || textView.string.isEmpty
            ? instructions
            : "Enter a nonempty prompt of at most \(limit.formatted(.number.locale(Locale(identifier: "en_US")))) "
                + "UTF-8 bytes, without terminal control characters."
    }

    func run(
        present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        start: @MainActor (String) throws -> Void
    ) -> Outcome {
        var offersTerminal = false
        while true {
            alert.buttons[2].isHidden = !offersTerminal
            alert.layout()
            alert.window.initialFirstResponder = textView
            let response = present(alert)
            if response == .alertThirdButtonReturn, offersTerminal {
                return .newTerminal
            }
            guard response == .alertFirstButtonReturn else { return .cancelled }
            do {
                try start(textView.string)
                return .started
            } catch {
                // Keep the same editor and its text on synchronous launch failures.
                alert.informativeText = error.localizedDescription
                switch error as? AppModel.CopilotSessionStartError {
                case .copilotUnavailable, .remoteWrapperUnavailable, .backendUnavailable:
                    offersTerminal = true
                default:
                    offersTerminal = false
                }
            }
        }
    }
}

/// A review prompt that can be launched for every parsed pull request.
///
/// Only `validated(_:)` and `builtIn` create values. Launch paths therefore
/// render the template and do not re-check it.
public struct PullRequestReviewPrompt: Equatable, Sendable {
    public static let urlPlaceholder = "{url}"
    /// Absent means the user has not customized the prompt, so they keep
    /// receiving later edits to `builtIn`. The name has no dots so it can move
    /// into App-scene `@AppStorage` without rebuilding the scene on every write.
    public static let defaultsKey = "pullRequestReviewPrompt"

    public static let builtIn = PullRequestReviewPrompt(
        uncheckedTemplate:
            "Perform a read-only local adversarial review of {url}. "
            + "Use the adversarial-review skill. Inspect the pull request from a local checkout "
            + "or isolated worktree. Do not edit files, push changes, or post anything to GitHub. "
            + "Report the findings in this session."
    )

    public enum ValidationError: Error, Equatable, Sendable {
        case empty
        case missingURLPlaceholder
        case tooLong(maximumBytes: Int)
        case unsupportedCharacters

        public var message: String {
            switch self {
            case .empty:
                return "Enter a review prompt."
            case .missingURLPlaceholder:
                return "Include \(PullRequestReviewPrompt.urlPlaceholder) where the pull request URL should be inserted."
            case .tooLong(let maximumBytes):
                let limit = maximumBytes.formatted(.number.locale(Locale(identifier: "en_US")))
                return "Keep the prompt to at most \(limit) UTF-8 bytes so the pull request URL fits."
            case .unsupportedCharacters:
                return "Remove terminal control characters from the prompt."
            }
        }
    }

    public let template: String

    public var isBuiltIn: Bool { self == .builtIn }

    private init(uncheckedTemplate: String) {
        template = uncheckedTemplate
    }

    public static func validated(_ rawTemplate: String) -> Result<PullRequestReviewPrompt, ValidationError> {
        let normalized = rawTemplate
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return .failure(.empty) }
        let placeholderCount = normalized.components(separatedBy: urlPlaceholder).count - 1
        guard placeholderCount > 0 else { return .failure(.missingURLPlaceholder) }

        let maximumBytes = templateBudget(placeholderCount: placeholderCount)
        if let worstCasePrompt = worstCasePrompt(normalized, placeholderCount: placeholderCount),
           SessionInputValidation.isValidPrompt(worstCasePrompt) {
            return .success(PullRequestReviewPrompt(uncheckedTemplate: normalized))
        }
        if containsUnsupportedControls(normalized) {
            return .failure(.unsupportedCharacters)
        }
        return .failure(.tooLong(maximumBytes: maximumBytes))
    }

    public static func stored(in defaults: UserDefaults = .standard) -> PullRequestReviewPrompt {
        guard let raw = defaults.string(forKey: defaultsKey),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .builtIn
        }
        switch validated(raw) {
        case .success(let prompt):
            return prompt
        case .failure(let error):
            logInvalidStoredPrompt(error.message)
            return .builtIn
        }
    }

    private static let invalidStoredPromptLock = NSLock()
    private static var didLogInvalidStoredPrompt = false

    /// A corrupt setting is read on every review launch. Log the first fallback
    /// only, and never write the key back.
    private static func logInvalidStoredPrompt(_ message: String) {
        invalidStoredPromptLock.lock()
        let shouldLog = !didLogInvalidStoredPrompt
        didLogInvalidStoredPrompt = true
        invalidStoredPromptLock.unlock()
        guard shouldLog else { return }
        NSLog(
            "copilot-projects: stored pull request review prompt is invalid (%@); using the built-in prompt",
            message
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        if self == .builtIn {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(template, forKey: Self.defaultsKey)
        }
    }

    public static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }

    public func prompt(for target: PullRequestReviewTarget) -> String {
        template.replacingOccurrences(of: Self.urlPlaceholder, with: target.url)
    }

    /// Template bytes left after reserving the longest URL `PullRequestReviewTarget.parse`
    /// can produce for every `{url}`. Each placeholder grows by that URL minus `{url}` itself.
    private static func templateBudget(placeholderCount: Int) -> Int {
        let expansion = PullRequestReviewTarget.maximumInputBytes - urlPlaceholder.utf8.count
        let (reserved, overflow) = placeholderCount.multipliedReportingOverflow(by: expansion)
        guard !overflow else { return 0 }
        return max(0, SessionInputValidation.maximumPromptBytes - reserved)
    }

    /// The prompt with every `{url}` replaced by a 2,048-byte URL, or nil when that
    /// rendering cannot fit. Skipping the allocation keeps a corrupt stored template
    /// from building a multi-gigabyte string on the launch path.
    private static func worstCasePrompt(_ template: String, placeholderCount: Int) -> String? {
        let expansion = PullRequestReviewTarget.maximumInputBytes - urlPlaceholder.utf8.count
        let (reserved, overflow) = placeholderCount.multipliedReportingOverflow(by: expansion)
        guard !overflow else { return nil }
        let (renderedCount, renderedOverflow) = template.utf8.count.addingReportingOverflow(reserved)
        guard !renderedOverflow, renderedCount <= SessionInputValidation.maximumPromptBytes else {
            return nil
        }
        let worstCaseURL = String(repeating: "a", count: PullRequestReviewTarget.maximumInputBytes)
        return template.replacingOccurrences(of: urlPlaceholder, with: worstCaseURL)
    }

    private static func containsUnsupportedControls(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .control && scalar != "\n" && scalar != "\t"
        }
    }
}

@MainActor
enum PullRequestReviewPromptEditor {
    static func runModal(
        initialPrompt: PullRequestReviewPrompt,
        present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) -> PullRequestReviewPrompt? {
        var draft = initialPrompt.template
        var errorMessage: String?
        let restoreDefault = NSApplication.ModalResponse(
            rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 2
        )
        while true {
            let alert = NSAlert()
            alert.messageText = "Pull Request Review Prompt"
            alert.informativeText = informativeText(errorMessage: errorMessage)
            let (scrollView, textView) = CopilotPromptComposer.makePromptEditorScrollView(
                initialText: draft,
                font: .systemFont(ofSize: NSFont.systemFontSize)
            )
            textView.setAccessibilityLabel("Pull request review prompt")
            textView.setSelectedRange(NSRange(location: 0, length: (draft as NSString).length))
            alert.accessoryView = scrollView
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            let restore = alert.addButton(withTitle: "Restore Default")
            restore.keyEquivalent = ""
            alert.buttons[0].keyEquivalent = "\r"
            alert.buttons[0].keyEquivalentModifierMask = [.command]
            alert.buttons[1].keyEquivalent = "\u{1b}"
            alert.layout()
            alert.window.initialFirstResponder = textView

            let response = present(alert)
            draft = textView.string
            if response == .alertFirstButtonReturn {
                switch PullRequestReviewPrompt.validated(draft) {
                case .success(let prompt):
                    return prompt
                case .failure(let error):
                    errorMessage = error.message
                }
            } else if response == restoreDefault {
                draft = PullRequestReviewPrompt.builtIn.template
                errorMessage = nil
            } else {
                return nil
            }
        }
    }

    private static func informativeText(errorMessage: String?) -> String {
        guard let errorMessage else {
            return "This prompt is sent to Copilot when you start Review Pull Request… "
                + "Include \(PullRequestReviewPrompt.urlPlaceholder) where the pull request URL should be inserted. "
                + "Command-Return saves."
        }
        return errorMessage + " Command-Return saves."
    }
}

/// The editor for one prompt template: its name above its text. A saved
/// template can also be deleted.
@MainActor
enum PromptTemplateEditor {
    enum Outcome: Equatable {
        case saved(PromptTemplate), deleted, cancelled
    }

    /// `problem` says why a draft cannot be saved; the editor shows it and stays open.
    static func runModal(
        editing existing: PromptTemplate?,
        problem: (PromptTemplate) -> String?,
        present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) -> Outcome {
        var draft = existing ?? PromptTemplate(name: "", text: "")
        var errorMessage: String?
        while true {
            let alert = NSAlert()
            alert.messageText = existing == nil ? "New Prompt Template" : "Edit Prompt Template"
            alert.informativeText = errorMessage
                ?? "A new Copilot session can start with this text, followed by the prompt you give it. "
                + "A pull request URL in the text links every session started with it to that pull request. "
                + "Command-Return saves."
            let nameField = NSTextField(string: draft.name)
            nameField.frame = NSRect(x: 0, y: 188, width: 440, height: 24)
            nameField.placeholderString = "Name"
            nameField.setAccessibilityLabel("Prompt template name")
            let (scrollView, textView) = CopilotPromptComposer.makePromptEditorScrollView(
                initialText: draft.text,
                font: .systemFont(ofSize: NSFont.systemFontSize)
            )
            textView.setAccessibilityLabel("Prompt template text")
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 214))
            container.addSubview(nameField)
            container.addSubview(scrollView)
            alert.accessoryView = container
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            if existing != nil {
                let delete = alert.addButton(withTitle: "Delete")
                delete.keyEquivalent = ""
                delete.hasDestructiveAction = true
            }
            alert.buttons[0].keyEquivalent = "\r"
            alert.buttons[0].keyEquivalentModifierMask = [.command]
            alert.buttons[1].keyEquivalent = "\u{1b}"
            alert.layout()
            alert.window.initialFirstResponder = existing == nil ? nameField : textView

            let response = present(alert)
            draft = PromptTemplate(
                name: nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                text: textView.string
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
            switch response {
            case .alertFirstButtonReturn:
                guard let message = problem(draft) else { return .saved(draft) }
                errorMessage = message + " Command-Return saves."
            case .alertThirdButtonReturn where existing != nil:
                return .deleted
            default:
                return .cancelled
            }
        }
    }
}

/// The dialog of Send to Several Sessions… and of Ask Several Sessions…: a checkbox for every session
/// under its project's name, the quick replies, and the prompt or the question.
@MainActor
final class SendToSeveralEditor: NSObject {
    /// Lays out from its top, so the list opens at its first row.
    private final class Checklist: NSView {
        override var isFlipped: Bool { true }
    }

    private let alert = NSAlert()
    private let textView: NSTextView
    private var boxes: [(session: Session, box: NSButton)] = []
    private let asks: Bool

    /// `projects` holds each project's name and its sessions as the session list orders them. `asks` makes
    /// it the dialog of Ask Several Sessions….
    init(
        projects: [(name: String, sessions: [SessionDisplayItem])], quickReplies: [QuickReplyItem], asks: Bool
    ) {
        let (editor, textView) = CopilotPromptComposer.makePromptEditorScrollView(
            initialText: "",
            font: .systemFont(ofSize: NSFont.systemFontSize)
        )
        self.textView = textView
        self.asks = asks
        super.init()
        textView.setAccessibilityLabel(asks ? "Question" : "Prompt")
        alert.messageText = asks ? "Ask Several Sessions" : "Send to Several Sessions"
        alert.informativeText = asks
            ? "Each session you check answers the question from its conversation, which it reads again and "
                + "leaves as it was: no turn runs. Return adds a line; Command-Return asks."
            : "Each session you check gets the prompt and runs a turn on it. "
                + "A busy session queues it. Return adds a line; Command-Return sends."
        alert.addButton(withTitle: asks ? "Ask" : "Send")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[0].keyEquivalentModifierMask = [.command]
        alert.buttons[1].keyEquivalent = "\u{1b}"

        func label(_ title: String) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            return label
        }
        let list = Checklist()
        var bottom: CGFloat = 0
        for project in projects {
            let name = label(project.name)
            name.textColor = .secondaryLabelColor
            name.frame = NSRect(x: 8, y: bottom + 6, width: 412, height: 16)
            list.addSubview(name)
            bottom += 24
            for item in project.sessions {
                let title = item.session.parked.map { "\(item.session.title) — \($0.label)" } ?? item.session.title
                let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
                box.isEnabled = item.session.parked == nil
                // Tab moves from box to box past the project's name, so the box says it too.
                box.setAccessibilityLabel("\(title), \(project.name)")
                let indent: CGFloat = item.isChild ? 28 : 8
                box.frame = NSRect(x: indent, y: bottom, width: 420 - indent, height: 20)
                list.addSubview(box)
                boxes.append((item.session, box))
                bottom += 22
            }
        }
        // No wider than its rows, which fit what the scroll view shows: wider, a swipe moves the list sideways.
        list.frame = NSRect(x: 0, y: 0, width: 420, height: bottom + 4)
        let listScrollView = NSScrollView()
        listScrollView.hasVerticalScroller = true
        listScrollView.borderType = .bezelBorder
        listScrollView.documentView = list

        // From the bottom: the prompt, the quick replies when there are any, the list.
        editor.frame = NSRect(x: 0, y: 0, width: 440, height: 120)
        var top: CGFloat = 128
        var views: [NSView] = [editor, listScrollView]
        if !quickReplies.isEmpty {
            let popUp = NSPopUpButton(frame: NSRect(x: 80, y: top, width: 220, height: 24), pullsDown: false)
            popUp.addItem(withTitle: "None")
            // `addItem(withTitle:)` removes an item with the same title, and a reply can be labelled "None".
            for reply in quickReplies {
                let item = NSMenuItem(title: reply.label, action: nil, keyEquivalent: "")
                item.representedObject = reply.prompt
                popUp.menu?.addItem(item)
            }
            popUp.target = self
            popUp.action = #selector(quickReplyChosen(_:))
            popUp.setAccessibilityLabel("Quick reply")
            let title = label("Quick reply:")
            title.frame = NSRect(x: 0, y: top + 2, width: 76, height: 20)
            views += [title, popUp]
            top += 32
        }
        listScrollView.frame = NSRect(x: 0, y: top, width: 440, height: 200)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: top + 200))
        views.forEach(container.addSubview)
        alert.accessoryView = container
    }

    /// Puts the chosen reply's prompt in the editor, as an edit of its own that Undo takes back.
    /// Nothing is sent or asked until the dialog's button.
    @objc private func quickReplyChosen(_ sender: NSPopUpButton) {
        guard let prompt = sender.selectedItem?.representedObject as? String else { return }
        // Cut off from the typing before it and after it, so the reply is one undo step.
        textView.breakUndoCoalescing()
        let all = NSRange(location: 0, length: (textView.string as NSString).length)
        textView.insertText(prompt, replacementRange: all)
        textView.breakUndoCoalescing()
    }

    /// The checked sessions in the list's order and the prompt or question, or nil when the dialog is
    /// cancelled. With nothing checked, or with a text that can't be sent or asked, it says so and stays open.
    func run(
        present: @MainActor (NSAlert) -> NSApplication.ModalResponse
    ) -> (sessions: [Session], prompt: String)? {
        while true {
            alert.layout()
            alert.window.initialFirstResponder = textView
            guard present(alert) == .alertFirstButtonReturn else { return nil }
            let checked = boxes.filter { $0.box.state == .on }.map(\.session)
            let problem = checked.isEmpty ? "Check at least one session."
                : SessionInputValidation.isValidPrompt(textView.string) ? nil
                : asks ? "Enter a question of at most 8,192 UTF-8 bytes, without terminal control characters."
                : AppModel.CopilotSessionStartError.invalidPrompt.localizedDescription
            guard let problem else { return (checked, textView.string) }
            alert.informativeText = problem + " Command-Return \(asks ? "asks" : "sends")."
        }
    }
}
