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
            inputBar
        }
        .frame(minWidth: 340, minHeight: 380)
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

    private var welcome: some View {
        emptyState(
            symbol: "bubble.left.and.text.bubble.right",
            title: "Ask anything",
            message: "Type or dictate a message. Attach files or drop them here."
        )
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
        VStack(alignment: .leading, spacing: 6) {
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
            VStack(alignment: .leading, spacing: 0) {
                TextField(dictation.isListening ? "Listening…" : "Message", text: $question, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .focused($questionFocused)
                    .onSubmit(send)
                    .padding(.top, 9)
                    .padding(.horizontal, 12)
                if !dictation.partial.isEmpty {
                    Text(dictation.partial)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, 12)
                        .padding(.top, 2)
                }
                HStack(spacing: 2) {
                    Button(action: pickFiles) {
                        Image(systemName: "paperclip")
                    }
                    .help("Attach Files")
                    Button { dictation.toggle() } label: {
                        if dictation.isStarting {
                            ProgressView().controlSize(.small).frame(width: 18)
                        } else {
                            Image(systemName: dictation.isListening ? "mic.fill" : "mic")
                                .foregroundStyle(dictation.isListening ? Color.red : Color.secondary)
                                .symbolEffect(.pulse, isActive: dictation.isListening)
                        }
                    }
                    .help(dictation.isListening ? "Stop Dictation" : "Dictate")
                    Spacer()
                    if session.isResponding {
                        Button { session.stop() } label: {
                            Image(systemName: "stop.circle.fill").font(.system(size: 22))
                        }
                        .help("Stop")
                    } else {
                        Button(action: send) {
                            Image(systemName: "arrow.up.circle.fill").font(.system(size: 22))
                        }
                        .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.5))
                        .disabled(!canSend)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help("Send")
                    }
                }
                .buttonStyle(.borderless)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 5)
                .padding(.top, 2)
            }
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(questionFocused ? 0.2 : 0.1)))
            .padding(.horizontal, 12)
            .disabled(!session.isReady)
        }
        .padding(.top, 8)
        .padding(.bottom, 12)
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

/// The panel's background: Liquid Glass, which follows the Liquid Glass look
/// chosen in System Settings › Appearance (clear or tinted).
final class LiquidGlassController: NSViewController {
    private let content: NSViewController

    init(content: NSViewController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
        addChild(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let glass = NSGlassEffectView()
        glass.cornerRadius = 16
        content.view.translatesAutoresizingMaskIntoConstraints = true
        content.view.autoresizingMask = [.width, .height]
        glass.contentView = content.view
        view = glass
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        guard let window = view.window else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
    }
}
