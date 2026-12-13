//
//  AssistantView.swift
//  Nimb
//
//  The page assistant: a floating panel that stays beside Safari, with the
//  page, quick actions, the streamed answer and a question field.
//

import AppKit
import NimbCore
import SwiftUI

@MainActor
final class AssistantPanelController {
    static let shared = AssistantPanelController()

    let session = AssistantSession()
    private var panel: NSPanel?

    func show(_ context: AssistantPageContext? = nil) {
        if let context { session.open(context) }
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = String(localized: "Assistant")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.minSize = NSSize(width: 340, height: 420)
        let host = NSHostingController(rootView: AssistantView(session: session, store: .shared))
        host.sizingOptions = []
        panel.contentViewController = host
        panel.setContentSize(NSSize(width: 420, height: 640))
        // Where it was last, or the top right of the screen the first time.
        // The name is set after: setting it saves the current frame at once.
        if !panel.setFrameUsingName("NimbAssistant.v3"), let screen = NSScreen.main?.visibleFrame {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 16))
        }
        panel.setFrameAutosaveName("NimbAssistant.v3")
        return panel
    }

}

struct AssistantView: View {
    @ObservedObject var session: AssistantSession
    @ObservedObject var store: AIStore
    @State private var question = ""
    @FocusState private var questionFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            Group {
                if session.provider == nil {
                    noProvider
                } else if session.page == nil {
                    noPage
                } else {
                    conversation
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            inputBar
        }
        .frame(minWidth: 340, minHeight: 420)
        .task { await store.refresh() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.30, green: 0.58, blue: 0.95), Color(red: 0.09, green: 0.29, blue: 0.70)], startPoint: .top, endPoint: .bottom))
                Image(systemName: session.hasTranscript ? "play.fill" : (session.page == nil ? "sparkles" : "doc.text"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1) {
                if let page = session.page {
                    Text(page.title.isEmpty ? page.url : page.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(URL(string: page.url)?.host ?? page.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("Page Assistant")
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            Spacer(minLength: 8)
            providerMenu
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    private var providerMenu: some View {
        Menu {
            ForEach(AIProviderKind.allCases) { provider in
                Button {
                    session.providerKind = provider
                } label: {
                    if provider == session.provider {
                        Label(store.displayName(provider), systemImage: "checkmark")
                    } else {
                        Text(store.displayName(provider))
                    }
                }
                .disabled(!store.isReady(provider) && !store.status.isEmpty)
            }
            Divider()
            Button("Clear Chat") { session.clearChat() }
                .disabled(session.messages.isEmpty)
            SettingsLink { Text("AI Settings…") }
        } label: {
            Text(session.provider.map(store.displayName) ?? String(localized: "Model"))
                .font(.caption.weight(.medium))
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    // MARK: Empty states

    private func emptyState(symbol: String, title: LocalizedStringKey, message: LocalizedStringKey) -> some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Color(red: 0.30, green: 0.58, blue: 0.95), Color(red: 0.09, green: 0.29, blue: 0.70)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 56, height: 56)
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white)
            }
            .padding(.bottom, 4)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(32)
    }

    private var noPage: some View {
        emptyState(
            symbol: "sparkles",
            title: "Ask about any page",
            message: "In Safari, click the Nimb button, open the AI tab and ask about the page. The answer appears here."
        )
    }

    private var noProvider: some View {
        VStack(spacing: 14) {
            emptyState(
                symbol: "person.crop.circle.badge.plus",
                title: "Connect a model",
                message: "Sign in to ChatGPT or Claude with your subscription."
            )
            SettingsLink { Text("Open AI Settings…") }
                .buttonStyle(.borderedProminent)
                .padding(.top, -20)
        }
    }

    // MARK: Conversation

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if session.isLoadingTranscript {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Reading the video's captions…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let note = session.transcriptNote {
                        Label(note, systemImage: "captions.bubble")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if session.pageWasShortened {
                        Label("This model takes only the beginning of the page.", systemImage: "scissors")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if session.messages.isEmpty {
                        suggestions
                    }
                    ForEach(session.messages) { message in
                        MessageBubble(message: message, isStreaming: session.isResponding && message.id == session.messages.last?.id)
                            .id(message.id)
                    }
                    if let error = session.error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(14)
            }
            .onChange(of: session.messages.last?.text) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private var actionsDisabled: Bool {
        session.page == nil || session.isResponding || session.isLoadingTranscript
    }

    /// The quick actions as cards, before the first question.
    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Start with")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
            ForEach(AssistantSession.QuickAction.allCases) { action in
                Button { session.ask(action.prompt) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: action.symbol)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 22)
                        Text(action.title)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .disabled(actionsDisabled)
            }
        }
        .padding(.top, 4)
    }

    /// The quick actions as a row of chips, once the chat has started.
    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(AssistantSession.QuickAction.allCases) { action in
                    Button { session.ask(action.prompt) } label: {
                        Label(action.title, systemImage: action.symbol)
                            .font(.caption)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                    .disabled(actionsDisabled)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    // MARK: Input

    private var inputBar: some View {
        VStack(spacing: 8) {
            if session.page != nil, !session.messages.isEmpty {
                chips
            }
            HStack(alignment: .bottom, spacing: 6) {
                TextField(session.page == nil ? "Open a page from Safari first" : "Ask about this page", text: $question, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...5)
                    .focused($questionFocused)
                    .onSubmit(send)
                    .disabled(session.page == nil || session.provider == nil)
                    .padding(.vertical, 7)
                    .padding(.leading, 12)

                Group {
                    if session.isResponding {
                        Button { session.stop() } label: { Image(systemName: "stop.circle.fill") }
                            .help("Stop")
                    } else {
                        Button(action: send) { Image(systemName: "arrow.up.circle.fill") }
                            .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.5))
                            .disabled(!canSend)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 22))
                .padding(4)
            }
            .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(Color.primary.opacity(questionFocused ? 0.18 : 0.1)))
            .padding(.horizontal, 12)
        }
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var canSend: Bool {
        session.page != nil && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        guard canSend else { return }
        let text = question
        question = ""
        session.ask(text)
    }
}

private struct MessageBubble: View {
    let message: AIChatMessage
    let isStreaming: Bool

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 4) {
                if message.text.isEmpty && isStreaming {
                    ProgressView().controlSize(.small)
                } else {
                    Text(rendered)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, message.role == .user ? 10 : 0)
            .padding(.vertical, message.role == .user ? 7 : 0)
            .background {
                if message.role == .user {
                    RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.15))
                }
            }
            if message.role == .assistant { Spacer(minLength: 0) }
        }
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.text, forType: .string)
            }
        }
    }

    private var rendered: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: message.text, options: options)) ?? AttributedString(message.text)
    }
}
