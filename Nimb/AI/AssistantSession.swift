//
//  AssistantSession.swift
//  Nimb
//
//  The mini chat with ChatGPT: typed or dictated messages, with files and
//  Safari pages attached. A page sent from Safari's Nimb button arrives as an
//  attachment.
//

import AppKit
import Combine
import Foundation
import NimbCore
import PDFKit
import UniformTypeIdentifiers

/// Something attached to the next message.
struct ChatAttachment: Identifiable, Equatable {
    enum Content: Equatable {
        /// Text read from a file, a PDF or a web page.
        case text(String)
        case image(Data)
    }

    var id = UUID()
    var name: String
    var symbol: String
    var content: Content
    /// For a web page: its address.
    var url: String?

    var isImage: Bool {
        if case .image = content { true } else { false }
    }

    /// A file from a past chat: only its name was kept.
    static func placeholder(name: String) -> ChatAttachment {
        ChatAttachment(name: name, symbol: "doc", content: .text(""))
    }

    /// Small local files only: a chat is not the place for a whole archive.
    static let maxFileSize = 20 * 1024 * 1024
    static let maxTextLength = 400_000

    /// Reads a file the user picked or dropped.
    static func load(_ file: URL) throws -> ChatAttachment {
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let name = file.lastPathComponent
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxFileSize else {
            throw AIError(message: String(localized: "\(name) is larger than 20 MB."))
        }
        let ext = file.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        if AIImageInput.fileExtensions.contains(ext) || type?.conforms(to: .image) == true {
            let data = try Data(contentsOf: file)
            return ChatAttachment(name: name, symbol: "photo", content: .image(Self.sendable(image: data)))
        }
        if type?.conforms(to: .pdf) == true {
            guard let document = PDFDocument(url: file), let text = document.string,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIError(message: String(localized: "\(name) has no text to read."))
            }
            return ChatAttachment(name: name, symbol: "doc.richtext", content: .text(String(text.prefix(maxTextLength))))
        }
        let data = try Data(contentsOf: file)
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1251) else {
            throw AIError(message: String(localized: "\(name) is not text, a PDF or a picture."))
        }
        return ChatAttachment(name: name, symbol: "doc.text", content: .text(String(text.prefix(maxTextLength))))
    }

    static func page(_ context: AssistantPageContext) -> ChatAttachment {
        var text = context.text
        if !context.selection.isEmpty {
            text = "Selected on the page:\n\(context.selection)\n\nThe whole page:\n\(text)"
        }
        let name = context.title.isEmpty ? (URL(string: context.url)?.host ?? context.url) : context.title
        return ChatAttachment(name: name, symbol: "safari", content: .text(text), url: context.url)
    }

    /// Big photos are scaled down to what a model reads anyway; HEIC and the like become JPEG.
    /// A picture from the clipboard or a drag, not from a file.
    static func image(_ data: Data, name: String) -> ChatAttachment {
        ChatAttachment(name: name, symbol: "photo", content: .image(sendable(image: data)))
    }

    private static func sendable(image data: Data) -> Data {
        guard let image = NSImage(data: data), let first = NSBitmapImageRep(data: data) ?? image.representations.first as? NSBitmapImageRep else {
            return data
        }
        let width = first.pixelsWide, height = first.pixelsHigh
        let longest = max(width, height)
        let common = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) || data.starts(with: [0xFF, 0xD8])
        guard longest > 2048 || data.count > 4 * 1024 * 1024 || !common, longest > 0 else { return data }
        let scale = min(1, 2048 / Double(longest))
        let size = NSSize(width: (Double(width) * scale).rounded(), height: (Double(height) * scale).rounded())
        guard let scaled = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return data }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: scaled)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return scaled.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) ?? data
    }
}

@MainActor
final class AssistantSession: ObservableObject {
    @Published private(set) var messages: [AIChatMessage] = []
    /// What was attached to each sent message, by message id.
    @Published private(set) var sentAttachments: [UUID: [ChatAttachment]] = [:]
    /// Attached to the next message.
    @Published var attachments: [ChatAttachment] = []
    @Published private(set) var isResponding = false
    /// What the model is doing while it answers, as its program reports it: "thinking", "search", "working".
    @Published private(set) var activity: String?
    @Published var error: String?
    /// True while yt-dlp reads a video's captions.
    @Published private(set) var isLoadingTranscript = false
    /// A question that got no answer, for the field to show again.
    @Published var failedQuestion: String?
    /// The chat window shows the list of past chats in place of the conversation.
    @Published var showsHistory = false

    /// The texts the chat has been given: kept for the whole conversation.
    private var context: [ChatAttachment] = []
    private var task: Task<Void, Never>?
    /// The reply being written; a stopped or left one is no longer it.
    private var currentReply: UUID?
    /// When the reply being written began to think.
    private var thinkingStarted: Date?
    private var transcriptTask: Task<Void, Never>?
    private let store = AIStore.shared

    /// Past chats, newest first.
    let history = HistoryStore<ChatRecord>(name: "chats")
    /// Passes the history's changes on, so views that watch the session redraw its list.
    private var historyRelay: AnyCancellable?

    init() {
        historyRelay = history.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }
    /// This conversation's place in the history.
    private var conversationID = UUID()

    /// The provider chosen in Settings › AI.
    var provider: AIProviderKind { store.activeProvider }

    var isReady: Bool {
        if store.usesKey(provider) { return store.hasKey(provider) }
        return store.isReady(provider) || store.status.isEmpty
    }

    // MARK: Safari pages

    /// A page from Safari's Nimb button: attached to a new chat and asked about at once.
    func open(_ page: AssistantPageContext) {
        clearChat()
        showsHistory = false
        let isVideo = VideoTranscript.isVideoPage(page.url)
        let request = page.request.trimmingCharacters(in: .whitespacesAndNewlines)
        let question: String = if !request.isEmpty {
            request
        } else if !page.selection.isEmpty {
            String(localized: "Explain the selected text.")
        } else {
            isVideo ? Self.videoSummaryPrompt : Self.pageSummaryPrompt
        }
        guard isVideo else {
            attachments = [.page(page)]
            ask(question)
            return
        }
        // A video page's text is mostly comments; its captions say what the video does.
        isLoadingTranscript = true
        transcriptTask = Task { [weak self] in
            let transcript = await AIServiceClient.shared.videoTranscript(page.url)
            guard let self, !Task.isCancelled else { return }
            self.isLoadingTranscript = false
            var updated = page
            if !transcript.text.isEmpty {
                if !transcript.title.isEmpty { updated.title = transcript.title }
                var body = ""
                if !transcript.description.isEmpty { body += "Video description:\n\(transcript.description)\n\n" }
                body += "Transcript (\(transcript.language)\(transcript.automatic ? ", automatic captions" : ""), with [m:ss] times):\n\(transcript.text)"
                updated.text = String(body.prefix(AssistantHandoff.maxTextLength))
            }
            var attachment = ChatAttachment.page(updated)
            attachment.symbol = transcript.text.isEmpty ? "safari" : "play.rectangle"
            self.attachments = [attachment]
            self.ask(question)
        }
    }

    static let pageSummaryPrompt = String(localized: "Summarize this page in a few short paragraphs. Start with the single most important point.")
    static let videoSummaryPrompt = String(localized: "Summarize this video: first the main idea in one or two sentences, then the key moments as a list with their times.")

    // MARK: Files

    func attach(_ files: [URL]) {
        for file in files {
            do {
                attachments.append(try ChatAttachment.load(file))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// ⌘V in the chat: pictures and files on the clipboard are attached. Returns false for
    /// anything else, such as text, which the message field pastes as usual.
    func paste(from pasteboard: NSPasteboard = .general) -> Bool {
        // Files copied in Finder.
        let files = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty {
            attach(files)
            return true
        }
        // A picture: a screenshot, Copy Image in Safari, a copy from Preview. Text that brings a
        // picture along (a web page's selection, cells from Numbers) is pasted as text; only a
        // bare address, which Safari puts next to a copied image, gives way to the picture.
        let types = pasteboard.types ?? []
        if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            let isAddress = !text.contains(where: \.isWhitespace) && URL(string: text)?.scheme != nil
            if !isAddress { return false }
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, NSPasteboard.PasteboardType("public.jpeg"),
                                                         NSPasteboard.PasteboardType("public.heic")]
        guard let type = imageTypes.first(where: types.contains), let data = pasteboard.data(forType: type) else {
            return false
        }
        guard data.count <= ChatAttachment.maxFileSize else {
            error = String(localized: "The picture is larger than 20 MB.")
            return true
        }
        let count = attachments.filter(\.isImage).count + 1
        attachments.append(.image(data, name: String(localized: "Pasted Image \(count)")))
        return true
    }

    func remove(_ attachment: ChatAttachment) {
        attachments.removeAll { $0.id == attachment.id }
    }

    // MARK: Chat

    var canSend: Bool { !isResponding && !isLoadingTranscript }

    func ask(_ text: String) {
        var question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        if question.isEmpty, !attachments.isEmpty {
            question = String(localized: "Look at what I attached and tell me what matters in it.")
        }
        guard !question.isEmpty else { return }
        guard isReady else {
            error = String(localized: "Connect \(provider.title) in Settings › AI first.")
            return
        }
        error = nil
        failedQuestion = nil
        let sent = attachments
        attachments = []
        let message = AIChatMessage(role: .user, text: question)
        if !sent.isEmpty { sentAttachments[message.id] = sent }
        context += sent.filter { !$0.isImage }
        messages.append(message)
        messages.append(AIChatMessage(role: .assistant, text: ""))

        let pictures = sent.filter(\.isImage)
        let images = pictures.compactMap { attachment -> AIImageInput? in
            guard case .image(let data) = attachment.content else { return nil }
            return AIImageInput(name: attachment.name, data: data)
        }
        var history = Array(messages.dropLast())
        if !pictures.isEmpty, let last = history.indices.last {
            history[last].text += "\n\n(Pictures attached: \(pictures.map(\.name).joined(separator: ", ")).)"
        }
        let client = store.client(for: provider)
        let request = AIRequest(system: systemPrompt(), messages: history, images: images)
        isResponding = true
        let replyID = messages[messages.count - 1].id
        currentReply = replyID
        thinkingStarted = nil
        activity = nil
        let conversation = conversationID
        task = Task { [weak self] in
            do {
                for try await event in client.events(request) {
                    // A reply that was stopped, or whose chat was left, writes nothing more.
                    guard let self, self.currentReply == replyID,
                          let index = self.messages.lastIndex(where: { $0.id == replyID }) else { return }
                    switch event {
                    case .status(let status):
                        self.activity = status
                    case .thinking(let text):
                        if self.thinkingStarted == nil { self.thinkingStarted = Date() }
                        self.messages[index].thinking = (self.messages[index].thinking ?? "") + text
                    case .text(let text):
                        if let started = self.thinkingStarted, self.messages[index].thinkingDuration == nil {
                            self.messages[index].thinkingDuration = Date().timeIntervalSince(started)
                        }
                        self.messages[index].text += text
                    }
                }
            } catch {
                guard let self, self.currentReply == replyID else { return }
                self.error = error.localizedDescription
            }
            guard let self, self.currentReply == replyID, self.conversationID == conversation else { return }
            self.finishReply(replyID)
        }
    }

    /// The reply is over, finished or stopped: its thinking time is noted, an empty one gives its
    /// question back to the field, and the chat is saved.
    private func finishReply(_ replyID: UUID) {
        currentReply = nil
        isResponding = false
        activity = nil
        if let index = messages.lastIndex(where: { $0.id == replyID }), messages[index].thinkingDuration == nil,
           let started = thinkingStarted {
            messages[index].thinkingDuration = Date().timeIntervalSince(started)
        }
        thinkingStarted = nil
        if let last = messages.last, last.id == replyID, last.text.isEmpty, (last.thinking ?? "").isEmpty {
            // Nothing came back: the message and its files go back to the field.
            messages.removeLast()
            if let question = messages.popLast() {
                let returned = sentAttachments.removeValue(forKey: question.id) ?? []
                context.removeAll { item in returned.contains { $0.id == item.id } }
                attachments = returned + attachments
                failedQuestion = question.text
            }
        }
        saveToHistory()
    }

    func stop() {
        task?.cancel()
        task = nil
        transcriptTask?.cancel()
        isLoadingTranscript = false
        if let reply = currentReply {
            // What came before Stop stays, and is kept in the history.
            finishReply(reply)
        }
        isResponding = false
    }

    // MARK: History

    private func saveToHistory() {
        guard messages.contains(where: { $0.role == .assistant && !($0.text.isEmpty && ($0.thinking ?? "").isEmpty) }) else { return }
        let names = sentAttachments.mapValues { $0.map(\.name) }
        let title = history.records.first { $0.id == conversationID }?.customTitle
        history.save(ChatRecord(id: conversationID, date: Date(), provider: provider.rawValue,
                                messages: messages, attachmentNames: names, customTitle: title))
    }

    /// Opens a past chat to read or go on with. Its files are not kept, only their names.
    func open(_ record: ChatRecord) {
        clearChat()
        conversationID = record.id
        messages = record.messages
        for (id, names) in record.attachmentNames {
            sentAttachments[id] = names.map { ChatAttachment.placeholder(name: $0) }
        }
    }

    func renameInHistory(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        history.update(id) { $0.customTitle = name.isEmpty ? nil : name }
    }

    /// True for the chat on screen.
    func isCurrent(_ record: ChatRecord) -> Bool { record.id == conversationID && !messages.isEmpty }

    func deleteFromHistory(_ id: UUID) {
        history.delete(id)
        if id == conversationID { clearChat() }
    }

    func clearHistory() {
        history.deleteAll()
        clearChat()
    }

    func clearChat() {
        stop()
        conversationID = UUID()
        messages = []
        sentAttachments = [:]
        attachments = []
        context = []
        error = nil
        failedQuestion = nil
    }

    #if DEBUG
    /// For the README's screenshots (ScreenshotDemo).
    func replaceMessagesForDemo(_ demo: [AIChatMessage]) { messages = demo }
    #endif

    // MARK: Prompt

    private func systemPrompt() -> String {
        let language = Locale.preferredLanguages.first.flatMap { Locale.current.localizedString(forIdentifier: $0) } ?? "English"
        var text = """
        You are the chat in Nimb, a small Mac assistant. Answer the user's messages directly and concisely.
        Write in \(language) unless the user writes in another language. Use Markdown lists only when they help.
        When files or web pages are attached below, answer from them; when they do not cover something, say so briefly, then answer from general knowledge.
        """
        for item in context {
            guard case .text(let body) = item.content else { continue }
            if let url = item.url {
                text += "\n\n<page title=\"\(item.name)\" url=\"\(url)\">\n\(body)\n</page>"
            } else {
                text += "\n\n<file name=\"\(item.name)\">\n\(body)\n</file>"
            }
        }
        return text
    }
}
