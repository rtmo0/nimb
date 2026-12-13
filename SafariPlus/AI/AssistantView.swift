//
//  AssistantView.swift
//  Safari+
//
//  The page assistant: a floating panel that stays beside Safari, with the
//  page, quick actions, the streamed answer and a question field.
//

import AppKit
import SafariPlusCore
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
        if !panel.isVisible { position(panel) }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = String(localized: "Assistant")
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.minSize = NSSize(width: 340, height: 420)
        panel.setFrameAutosaveName("SafariPlusAssistant")
        panel.contentViewController = NSHostingController(rootView: AssistantView(session: session, store: .shared))
        return panel
    }

    /// First time: the right edge of the screen, where it covers the least of Safari.
    private func position(_ panel: NSPanel) {
        guard panel.frameAutosaveName.isEmpty || !panel.setFrameUsingName(panel.frameAutosaveName) else { return }
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 16))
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
            Divider()
            if session.provider == nil {
                noProvider
            } else {
                conversation
            }
            Divider()
            inputBar
        }
        .frame(minWidth: 340, minHeight: 420)
        .task { await store.refresh() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let page = session.page {
                Text(page.title.isEmpty ? page.url : page.title)
                    .font(.headline)
                    .lineLimit(2)
                Text(URL(string: page.url)?.host ?? page.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Ask about a page from the Safari+ button in Safari.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                ForEach(AssistantSession.QuickAction.allCases) { action in
                    Button(action.title) { session.ask(action.prompt) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(session.page == nil || session.isResponding || session.isLoadingTranscript)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 30)
        .padding(.bottom, 10)
    }

    private var noProvider: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text("No model is connected")
                .font(.headline)
            Text("Sign in to ChatGPT or Claude with your subscription in Settings › AI.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            SettingsLink { Text("Open Settings…") }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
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

    private var inputBar: some View {
        HStack(spacing: 8) {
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
                SettingsLink { Text("AI Settings…") }
            } label: {
                Image(systemName: "sparkles")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(session.provider.map(store.displayName) ?? "")

            TextField("Ask about this page", text: $question, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .focused($questionFocused)
                .onSubmit(send)

            if session.isResponding {
                Button { session.stop() } label: { Image(systemName: "stop.circle.fill").font(.title2) }
                    .buttonStyle(.plain)
                    .help("Stop")
            } else {
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .buttonStyle(.plain)
                    .foregroundStyle(question.isEmpty ? Color.secondary : Color.accentColor)
                    .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(10)
    }

    private func send() {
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
