//
//  AssistantSession.swift
//  Nimb
//
//  A conversation about one web page: the page's text goes into the system
//  prompt, the user's questions and the model's streamed answers form the chat.
//

import Foundation
import NimbCore

@MainActor
final class AssistantSession: ObservableObject {
    @Published private(set) var page: AssistantPageContext?
    @Published private(set) var messages: [AIChatMessage] = []
    @Published private(set) var isResponding = false
    @Published var error: String?
    @Published private(set) var pageWasShortened = false
    @Published var providerKind: AIProviderKind?

    private var task: Task<Void, Never>?
    private let store = AIStore.shared

    var provider: AIProviderKind? {
        providerKind ?? store.provider(for: .pageAssistant)
    }

    // MARK: Quick actions

    enum QuickAction: CaseIterable, Identifiable {
        case summary, keyPoints, simpler, translate

        var id: Self { self }

        var title: String {
            switch self {
            case .summary: String(localized: "Summary")
            case .keyPoints: String(localized: "Key Points")
            case .simpler: String(localized: "Explain Simply")
            case .translate: String(localized: "Translate")
            }
        }

        var symbol: String {
            switch self {
            case .summary: "text.alignleft"
            case .keyPoints: "list.bullet"
            case .simpler: "lightbulb"
            case .translate: "character.bubble"
            }
        }

        var prompt: String {
            switch self {
            case .summary:
                String(localized: "Summarize this page in a few short paragraphs. Start with the single most important point.")
            case .keyPoints:
                String(localized: "List the key points of this page as short bullet points, with numbers and names where the page gives them.")
            case .simpler:
                String(localized: "Explain what this page says in plain words, as to someone new to the topic.")
            case .translate:
                String(localized: "Translate the main text of this page into my language. Keep headings and lists.")
            }
        }
    }

    // MARK: Actions

    /// True while yt-dlp reads a video's captions.
    @Published private(set) var isLoadingTranscript = false
    /// The page is a video and its captions are in `page.text`.
    @Published private(set) var hasTranscript = false
    @Published private(set) var transcriptNote: String?
    private var transcriptTask: Task<Void, Never>?

    func open(_ context: AssistantPageContext) {
        task?.cancel()
        transcriptTask?.cancel()
        page = context
        messages = []
        error = nil
        isResponding = false
        hasTranscript = false
        transcriptNote = nil
        isLoadingTranscript = false
        guard VideoTranscript.isVideoPage(context.url) else {
            start(context)
            return
        }
        // A video page's text is mostly comments; its captions say what the video does.
        isLoadingTranscript = true
        transcriptTask = Task { [weak self] in
            let transcript = await AIServiceClient.shared.videoTranscript(context.url)
            guard let self, !Task.isCancelled, self.page == context else { return }
            self.isLoadingTranscript = false
            var updated = context
            if transcript.text.isEmpty {
                self.transcriptNote = String(localized: "No captions for this video: \(transcript.error ?? "unknown reason"). The assistant reads the page instead.")
            } else {
                if !transcript.title.isEmpty { updated.title = transcript.title }
                var body = ""
                if !transcript.description.isEmpty { body += "Video description:\n\(transcript.description)\n\n" }
                body += "Transcript (\(transcript.language)\(transcript.automatic ? ", automatic captions" : "")):\n\(transcript.text)"
                updated.text = String(body.prefix(AssistantHandoff.maxTextLength))
                self.page = updated
                self.hasTranscript = true
            }
            self.start(updated)
        }
    }

    private func start(_ context: AssistantPageContext) {
        let request = context.request.trimmingCharacters(in: .whitespacesAndNewlines)
        if !request.isEmpty {
            ask(request)
        } else if !context.selection.isEmpty {
            ask(String(localized: "Explain the selected text."))
        } else {
            ask(hasTranscript ? Self.videoSummaryPrompt : QuickAction.summary.prompt)
        }
    }

    static let videoSummaryPrompt = String(localized: "Summarize this video: first the main idea in one or two sentences, then the key moments as a list with their times.")

    func ask(_ question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isResponding else { return }
        guard let provider else {
            error = String(localized: "Sign in to ChatGPT or Claude in Settings › AI first.")
            return
        }
        error = nil
        messages.append(AIChatMessage(role: .user, text: trimmed))
        messages.append(AIChatMessage(role: .assistant, text: ""))
        let client = store.client(for: provider)
        let request = AIRequest(system: systemPrompt(budget: client.contextCharacterBudget), messages: Array(messages.dropLast()))
        isResponding = true
        task = Task { [weak self] in
            do {
                for try await fragment in client.stream(request) {
                    guard let self else { return }
                    if let index = self.messages.indices.last { self.messages[index].text += fragment }
                }
            } catch {
                self?.error = error.localizedDescription
            }
            guard let self else { return }
            if let last = self.messages.last, last.role == .assistant, last.text.isEmpty {
                self.messages.removeLast()
                self.messages.removeLast()
            }
            self.isResponding = false
        }
    }

    func stop() {
        task?.cancel()
        transcriptTask?.cancel()
        isLoadingTranscript = false
        isResponding = false
    }

    func clearChat() {
        stop()
        messages = []
        error = nil
    }

    // MARK: Prompt

    private func systemPrompt(budget: Int?) -> String {
        let language = Locale.preferredLanguages.first.flatMap { Locale.current.localizedString(forIdentifier: $0) } ?? "English"
        var text = """
        You are the reading assistant in Nimb, a Safari companion app. The user is reading the web page below and asks about it.
        Answer from the page. When the page does not cover something, say so briefly, then answer from general knowledge and mark that part as such.
        Write in \(language) unless the user writes in another language. Be concise; use Markdown lists only when they help.
        """
        guard let page else { return text }
        var body = page.text
        pageWasShortened = false
        if let budget, body.count > budget {
            // Small local models cannot take a long page; keep its beginning.
            body = String(body.prefix(budget))
            pageWasShortened = true
        }
        text += "\n\n<page title=\"\(page.title)\" url=\"\(page.url)\">\n\(body)\n</page>"
        if hasTranscript {
            text += "\nThis page is a video; the page text is its transcript, with [m:ss] times. Give times when you point to a moment."
        }
        if !page.selection.isEmpty {
            text += "\n\n<selection>\n\(page.selection)\n</selection>\nThe user selected this text on the page; questions are likely about it."
        }
        return text
    }
}
