//
//  AssistantView.swift
//  Nimb
//
//  The mini chat: a floating panel with ChatGPT, where a message is typed or
//  dictated and files or Safari pages are attached.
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
        WindowStack.shared.add(panel)
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = String(localized: "Chat")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.minSize = NSSize(width: 340, height: 380)
        let host = NSHostingController(rootView: AssistantView(session: session, store: .shared))
        host.sizingOptions = []
        panel.contentViewController = LiquidGlassController(content: host)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.setContentSize(NSSize(width: WindowStack.width, height: 480))
        panel.identifier = NSUserInterfaceItemIdentifier(WindowStack.identifierPrefix + "chat")
        return panel
    }

}

struct AssistantView: View {
    @ObservedObject var session: AssistantSession
    @ObservedObject var store: AIStore
    @StateObject private var dictation = ChatDictation()
    @State private var question = ""
    @State private var isDropTarget = false
    @FocusState private var questionFocused: Bool

    private static let tint = LinearGradient(
        colors: [Color(red: 0.30, green: 0.58, blue: 0.95), Color(red: 0.09, green: 0.29, blue: 0.70)],
        startPoint: .top, endPoint: .bottom
    )

    var body: some View {
        VStack(spacing: 0) {
            header
                .layoutPriority(2)
            Group {
                if !session.isReady {
                    signIn
                } else if session.messages.isEmpty && !session.isLoadingTranscript {
                    welcome
                } else {
                    conversation
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            inputBar
                .layoutPriority(1)
        }
        .frame(minWidth: 340, minHeight: 220)
        .ignoresSafeArea(.container, edges: .top)
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: drop)
        .task { await store.refresh() }
        .onAppear {
            dictation.onText = { text in
                question = question.isEmpty || question.hasSuffix(" ") ? question + text : question + " " + text
            }
        }
        .onDisappear { dictation.stop() }
        .onChange(of: session.failedQuestion) { _, text in
            if let text, question.isEmpty { question = text }
        }
    }

    // MARK: Header

    /// One row with the window's buttons: the model menu, then New Chat.
    private var header: some View {
        HStack(spacing: 8) {
            modelMenu
            Spacer(minLength: 8)
            Button { session.clearChat(); question = "" } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.borderless)
            .help("New Chat")
            .disabled(session.messages.isEmpty && session.attachments.isEmpty)
        }
        .padding(.leading, 78)
        .padding(.trailing, 10)
        .frame(height: 32)
        .padding(.top, 0)
    }

    private var chosen: AIProviderSettings { store.settings(for: .chatGPT) }
    private var models: [AIModelInfo] { store.models[.chatGPT] ?? [] }
    private var efforts: [String] {
        models.first { $0.id == chosen.model }?.efforts ?? ["low", "medium", "high"]
    }

    private var modelName: String {
        guard !chosen.model.isEmpty else { return "ChatGPT" }
        return models.first { $0.id == chosen.model }?.name ?? chosen.model
    }

    private var modelMenu: some View {
        Menu {
            Picker("Model", selection: Binding(get: { chosen.model }, set: { store.setModel($0, for: .chatGPT) })) {
                Text("Default").tag("")
                ForEach(models) { model in
                    Text(model.name).tag(model.id)
                }
                if !chosen.model.isEmpty, !models.contains(where: { $0.id == chosen.model }) {
                    Text(chosen.model).tag(chosen.model)
                }
            }
            .pickerStyle(.inline)
            Picker("Effort", selection: Binding(get: { chosen.effort }, set: { store.setEffort($0, for: .chatGPT) })) {
                Text("Default").tag("")
                ForEach(efforts, id: \.self) { effort in
                    Text(Self.effortTitle(effort)).tag(effort)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(modelName)
                    .font(.system(size: 13, weight: .semibold))
                if !chosen.effort.isEmpty {
                    Text(Self.effortTitle(chosen.effort))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .help("Model and Effort")
    }

    static func effortTitle(_ effort: String) -> String {
        switch effort {
        case "minimal": String(localized: "Minimal")
        case "low": String(localized: "Low")
        case "medium": String(localized: "Medium")
        case "high": String(localized: "High")
        case "xhigh": String(localized: "Extra High")
        case "max": String(localized: "Max")
        default: effort.capitalized
        }
    }

    // MARK: Empty states

    private func emptyState(symbol: String, title: LocalizedStringKey, message: LocalizedStringKey) -> some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(Self.tint).frame(width: 56, height: 56)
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

    /// The full welcome when there is room, just its title in a short window.
    private var welcome: some View {
        ViewThatFits(in: .vertical) {
            emptyState(
                symbol: "bubble.left.and.text.bubble.right",
                title: "Ask anything",
                message: "Type or dictate a message. Attach files or drop them here."
            )
            Text("Ask anything")
                .font(.headline)
                .foregroundStyle(.secondary)
            Color.clear
        }
    }

    private var signIn: some View {
        VStack(spacing: 14) {
            emptyState(
                symbol: "person.crop.circle.badge.plus",
                title: "Sign in to ChatGPT",
                message: "The chat uses your ChatGPT subscription."
            )
            Button {
                store.signIn(.chatGPT)
            } label: {
                if store.working.contains(.chatGPT) {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Sign In…")
                }
            }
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
                    ForEach(session.messages) { message in
                        VStack(alignment: .trailing, spacing: 6) {
                            if let files = session.sentAttachments[message.id] {
                                AttachmentChips(attachments: files)
                            }
                            MessageBubble(message: message, isStreaming: session.isResponding && message.id == session.messages.last?.id)
                        }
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
            .onChange(of: session.messages.count) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    // MARK: Input

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.messages.isEmpty, let error = session.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            if let error = dictation.error {
                Label(error, systemImage: "mic.slash")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            if !session.attachments.isEmpty {
                AttachmentChips(attachments: session.attachments, onRemove: session.remove)
                    .padding(.horizontal, 14)
            }
            if dictation.isListening || dictation.isStarting {
                recordingBar
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button(action: pickFiles) {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help("Attach Files")

                HStack(alignment: .bottom, spacing: 4) {
                    TextField("Message", text: $question, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...6)
                        .focused($questionFocused)
                        .onSubmit(send)
                        .padding(.vertical, 8)
                        .padding(.leading, 14)
                    Button { withAnimation(.snappy) { dictation.toggle() } } label: {
                        Image(systemName: "mic")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Dictate")
                    .opacity(dictation.isListening || dictation.isStarting ? 0 : 1)
                    .padding(.trailing, 3)
                    .padding(.bottom, 2)
                }
                .frame(minHeight: 34)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(questionFocused ? 0.22 : 0.1)))

                Group {
                    if session.isResponding {
                        Button { session.stop() } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 12, weight: .bold))
                                .frame(width: 34, height: 34)
                        }
                        .help("Stop")
                    } else {
                        Button(action: send) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 15, weight: .bold))
                                .frame(width: 34, height: 34)
                        }
                        .disabled(!canSend)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help("Send")
                    }
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
            }
            .padding(.horizontal, 12)
            .disabled(!session.isReady)
        }
        .padding(.top, 8)
        .padding(.bottom, 12)
        .animation(.snappy, value: dictation.isListening)
        .animation(.snappy, value: session.attachments.count)
    }

    /// While dictating: what is heard, and a clear way to stop.
    private var recordingBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .foregroundStyle(.red)
                .symbolEffect(.variableColor.iterative, isActive: dictation.isListening)
            Text(dictation.isStarting ? String(localized: "Getting ready…") : (dictation.partial.isEmpty ? String(localized: "Listening…") : dictation.partial))
                .lineLimit(2)
                .foregroundStyle(dictation.partial.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { withAnimation(.snappy) { dictation.stop() } } label: {
                Text("Done")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.glass)
            .tint(.red)
        }
        .font(.callout)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.red.opacity(0.10)))
    }

    private var canSend: Bool {
        session.isReady && session.canSend
            && (!question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !session.attachments.isEmpty)
    }

    private func send() {
        guard canSend else { return }
        if dictation.isListening { dictation.stop() }
        let text = question
        question = ""
        session.ask(text)
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = String(localized: "Text, code, PDF or pictures")
        panel.begin { response in
            guard response == .OK else { return }
            session.attach(panel.urls)
        }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !files.isEmpty else { return false }
        for provider in files {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.isFileURL else { return }
                Task { @MainActor in session.attach([url]) }
            }
        }
        return true
    }
}

/// Files attached to a message, as small capsules.
private struct AttachmentChips: View {
    let attachments: [ChatAttachment]
    var onRemove: ((ChatAttachment) -> Void)?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { attachment in
                    HStack(spacing: 5) {
                        if case .image(let data) = attachment.content, let image = NSImage(data: data) {
                            Image(nsImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 18, height: 18)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        } else {
                            Image(systemName: attachment.symbol)
                                .foregroundStyle(.secondary)
                        }
                        Text(attachment.name)
                            .lineLimit(1)
                            .frame(maxWidth: 160, alignment: .leading)
                        if let onRemove {
                            Button { onRemove(attachment) } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove")
                        }
                    }
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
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
