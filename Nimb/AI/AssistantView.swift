//
//  AssistantView.swift
//  Nimb
//
//  The mini chat: a floating panel with the provider chosen in Settings › AI,
//  where a message is typed or dictated and files are attached.
//

import AppKit
import NimbCore
import SwiftUI

@MainActor
final class AssistantPanelController {
    static let shared = AssistantPanelController()

    let session = AssistantSession()
    private var panel: NSPanel?
    private var pasteMonitor: Any?

    func show(_ context: AssistantPageContext? = nil) {
        if let context { session.open(context) }
        let panel = panel ?? makePanel()
        self.panel = panel
        WindowStack.shared.add(panel)
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// ⌘V in the chat attaches a picture or files on the clipboard; text goes into the field as usual.
    private func watchPaste(in panel: NSPanel) {
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak panel] event in
            guard let self, let panel, event.window === panel,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "v",
                  !self.session.showsHistory, self.session.isReady else { return event }
            return self.session.paste() ? nil : event
        }
    }

    /// Opens the chat window on its list of past chats.
    func showHistory() {
        session.showsHistory = true
        show()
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
        ScreenSharePrivacy.apply(to: panel)
        watchPaste(in: panel)
        return panel
    }

}

struct AssistantView: View {
    @ObservedObject var session: AssistantSession
    @ObservedObject var store: AIStore
    @StateObject private var dictation = ChatDictation()
    @State private var question = ""
    @State private var isDropTarget = false
    @State private var confirmsClearHistory = false
    @State private var historyQuery = ""
    @State private var renaming: ChatRecord?
    @State private var newName = ""
    @FocusState private var questionFocused: Bool

    private static let tint = LinearGradient(
        colors: [Color(red: 0.30, green: 0.58, blue: 0.95), Color(red: 0.09, green: 0.29, blue: 0.70)],
        startPoint: .top, endPoint: .bottom
    )

    private var showsHistory: Bool {
        get { session.showsHistory }
        nonmutating set { session.showsHistory = newValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .layoutPriority(2)
                // Above the content: a scroll view below reaches up under the title bar and would take its clicks.
                .contentShape(Rectangle())
                .zIndex(1)
            Group {
                if showsHistory {
                    historyList
                } else if !session.isReady {
                    signIn
                } else if session.messages.isEmpty && !session.isLoadingTranscript {
                    welcome
                } else {
                    conversation
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            // Not touching the title bar: a scroll or split view that does reaches up under the header row,
            // hiding its own top and taking the header's clicks. One point is enough to stop it.
            .padding(.top, 1)
            if !showsHistory {
                inputBar
                    .layoutPriority(1)
            }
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
        .alert("Rename Chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let record = renaming { session.renameInHistory(record.id, to: newName) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("Leave empty to name it by its first message.")
        }
    }

    private func startRenaming(_ record: ChatRecord) {
        newName = record.customTitle ?? record.title
        renaming = record
    }

    private func historyRow(_ record: ChatRecord) -> some View {
        HistoryRow(record: record,
                   isCurrent: session.isCurrent(record),
                   onOpen: { openRecord(record) },
                   onRename: { startRenaming(record) },
                   onDelete: { withAnimation(.snappy) { session.deleteFromHistory(record.id) } })
    }

    // MARK: Header

    /// One row with the window's buttons: History and New Chat. The model is
    /// chosen under the message field.
    private var header: some View {
        HStack(spacing: 2) {
            Spacer(minLength: 8)
            headerButton(showsHistory ? "clock.fill" : "clock.arrow.circlepath", help: "History") {
                withAnimation(.snappy) { showsHistory.toggle() }
            }
            headerButton("square.and.pencil", help: "New Chat") {
                session.clearChat()
                question = ""
                withAnimation(.snappy) { showsHistory = false }
            }
            .disabled(session.messages.isEmpty && session.attachments.isEmpty && !showsHistory)
        }
        .padding(.leading, 78)
        .padding(.trailing, 10)
        .frame(height: 32)
        .padding(.top, 0)
    }

    private func headerButton(_ symbol: String, help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(help)
    }

    private var provider: AIProviderKind { store.activeProvider }
    private var chosen: AIProviderSettings { store.settings(for: provider) }
    private var models: [AIModelInfo] { store.models[provider] ?? [] }
    private var efforts: [String] { store.efforts(for: provider) }

    /// The chosen model's name, or Default: always some text, so the menu
    /// keeps its place and size.
    private var modelName: String {
        guard !chosen.model.isEmpty else { return String(localized: "Default") }
        return models.first { $0.id == chosen.model }?.name ?? chosen.model
    }

    /// The effort, or Auto where the model decides; none where the provider has no efforts.
    private var effortName: String? {
        guard !efforts.isEmpty else { return nil }
        return chosen.effort.isEmpty ? String(localized: "Auto") : Self.effortTitle(chosen.effort)
    }

    private var modelMenu: some View {
        Menu {
            Picker("Provider", selection: Binding(get: { provider }, set: { store.setActiveProvider($0) })) {
                ForEach(AIProviderKind.allCases) { kind in
                    Label {
                        Text(kind.title)
                    } icon: {
                        Image(kind.logo)
                    }
                    .tag(kind)
                }
            }
            .pickerStyle(.inline)
            Picker("Model", selection: Binding(get: { chosen.model }, set: { store.setModel($0, for: provider) })) {
                Text("Default").tag("")
                ForEach(models) { model in
                    Text(model.name).tag(model.id)
                }
                if !chosen.model.isEmpty, !models.contains(where: { $0.id == chosen.model }) {
                    Text(chosen.model).tag(chosen.model)
                }
            }
            .pickerStyle(.inline)
            if !efforts.isEmpty {
                Picker("Effort", selection: Binding(get: { chosen.effort }, set: { store.setEffort($0, for: provider) })) {
                    Text("Auto").tag("")
                    ForEach(efforts, id: \.self) { effort in
                        Text(Self.effortTitle(effort)).tag(effort)
                    }
                }
                .pickerStyle(.inline)
            }
        } label: {
            HStack(spacing: 5) {
                Image(provider.logo)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 13, height: 13)
                    .accessibilityLabel(provider.title)
                Text(modelName)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let effortName {
                    Text(verbatim: "· \(effortName)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary.opacity(0.85))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .frame(maxWidth: 220, alignment: .leading)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(session.isResponding)
        .help("Provider and Model")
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
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(Self.tint)
                .padding(.bottom, 4)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 20)
    }

    /// The full welcome when there is room, just its title in a short window;
    /// under it the last chats, so the history is in plain sight.
    private var welcome: some View {
        VStack(spacing: 0) {
            welcomeTitle
                .frame(maxHeight: .infinity)
            if !session.history.records.isEmpty {
                recentChats
            }
        }
    }

    private var recentChats: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Recent Chats")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Show All") { withAnimation(.snappy) { showsHistory = true } }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 2)
            ForEach(session.history.records.prefix(3)) { record in
                historyRow(record)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
    }

    private func openRecord(_ record: ChatRecord) {
        session.open(record)
        question = ""
        withAnimation(.snappy) { showsHistory = false }
    }

    private var welcomeTitle: some View {
        ViewThatFits(in: .vertical) {
            emptyState(
                symbol: "sparkles",
                title: "Ask anything",
                message: "Type or dictate a message. Attach files, drop them here or paste a picture with ⌘V."
            )
            Text("Ask anything")
                .font(.headline)
                .foregroundStyle(.secondary)
            Color.clear
        }
    }

    private var signIn: some View {
        VStack(spacing: 14) {
            if store.usesKey(provider) {
                emptyState(
                    symbol: "key",
                    title: "Add a \(provider.title) key",
                    message: "The chat uses \(provider.title) with your API key. Add it in Settings › AI."
                )
                Button("Open Settings › AI") { openAISettings() }
                    .buttonStyle(.glassProminent)
                    .padding(.top, -12)
            } else {
                emptyState(
                    symbol: "person.crop.circle.badge.plus",
                    title: "Sign in to \(provider.title)",
                    message: "The chat uses your \(provider.title) subscription."
                )
                Button {
                    store.signIn(provider)
                } label: {
                    if store.working.contains(provider) {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Sign In…")
                    }
                }
                .buttonStyle(.glassProminent)
                .padding(.top, -12)
            }
        }
    }

    private func openAISettings() {
        if let url = URL(string: "nimb://settings/ai") { NSWorkspace.shared.open(url) }
    }

    // MARK: History

    private var historyList: some View {
        VStack(spacing: 0) {
            if session.history.records.isEmpty {
                emptyState(symbol: "clock", title: "No chats yet", message: "Your chats are kept here, on this Mac only.")
                    .frame(maxHeight: .infinity)
            } else {
                HStack {
                    Text("Chat History").font(.headline)
                    Spacer()
                    Button("Done") { withAnimation(.snappy) { showsHistory = false } }
                        .buttonStyle(.borderless)
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search Chats", text: $historyQuery)
                        .textFieldStyle(.plain)
                    if !historyQuery.isEmpty {
                        Button { historyQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(.system(size: 13))
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
                let found = session.history.records.filter { $0.matches(historyQuery) }
                if found.isEmpty {
                    Text("No chats match.")
                        .foregroundStyle(.secondary)
                        .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(found) { record in
                                historyRow(record)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                }
                Divider().opacity(0.5)
                HStack {
                    Text("\(session.history.records.count) chats")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear History…", role: .destructive) { confirmsClearHistory = true }
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
        .confirmationDialog("Delete all chats?", isPresented: $confirmsClearHistory) {
            Button("Delete All", role: .destructive) { session.clearHistory() }
        } message: {
            Text("This cannot be undone.")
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
                            MessageBubble(message: message,
                                          isStreaming: session.isResponding && message.id == session.messages.last?.id,
                                          activity: session.activity)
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
            .onChange(of: session.messages.last?.thinking) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: session.messages.count) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    // MARK: Input

    /// One rounded composer: attachments, the message, and under it the
    /// attach and dictate buttons with Send at the right.
    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if session.messages.isEmpty, let error = session.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
            }
            if let error = dictation.error {
                Label(error, systemImage: "mic.slash")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
            }
            VStack(alignment: .leading, spacing: 8) {
                if !session.attachments.isEmpty {
                    AttachmentChips(attachments: session.attachments, onRemove: session.remove)
                }
                if dictation.isListening || dictation.isStarting {
                    recordingBar
                        .transition(.opacity)
                } else {
                    TextField("Message", text: $question, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .lineLimit(1...8)
                        .focused($questionFocused)
                        .onSubmit(send)
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                }
                HStack(spacing: 2) {
                    toolButton("paperclip", help: "Attach Files", action: pickFiles)
                    toolButton(dictation.isListening ? "mic.fill" : "mic", help: "Dictate",
                               color: dictation.isListening ? .red : .secondary) {
                        withAnimation(.snappy) { dictation.toggle() }
                    }
                    modelMenu
                        .layoutPriority(-1)
                    Spacer(minLength: 0)
                    sendButton
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(questionFocused ? 0.2 : 0.09))
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .onTapGesture { questionFocused = true }
            .disabled(!session.isReady)
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .animation(.snappy, value: dictation.isListening)
        .animation(.snappy, value: session.attachments.count)
    }

    private func toolButton(_ symbol: String, help: LocalizedStringKey, color: Color = .secondary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(color)
        .help(help)
    }

    @ViewBuilder private var sendButton: some View {
        if session.isResponding {
            Button { session.stop() } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.primary.opacity(0.75)))
            }
            .buttonStyle(.plain)
            .help("Stop")
        } else {
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(canSend ? Color.white : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(canSend ? AnyShapeStyle(Self.tint) : AnyShapeStyle(Color.primary.opacity(0.1))))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Send")
        }
    }

    /// While dictating, in place of the text: what is heard, and Done.
    private var recordingBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .foregroundStyle(.red)
                .symbolEffect(.variableColor.iterative, isActive: dictation.isListening)
            Text(dictation.isStarting ? String(localized: "Getting ready…") : (dictation.partial.isEmpty ? String(localized: "Listening…") : dictation.partial))
                .lineLimit(3)
                .foregroundStyle(dictation.partial.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Done") { withAnimation(.snappy) { dictation.stop() } }
                .buttonStyle(.borderless)
                .font(.callout.weight(.semibold))
                .tint(.red)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 4)
        .padding(.top, 2)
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

/// A past chat in the history: its name, when, and who answered; a click
/// opens it, the pencil renames it, the trash button deletes it.
private struct HistoryRow: View {
    let record: ChatRecord
    let isCurrent: Bool
    let onOpen: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onOpen) { label }
                .buttonStyle(.plain)
            Button(action: onRename) {
                Image(systemName: "pencil")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1 : 0)
            .help("Rename")
            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundStyle(isHovered ? Color.red : Color.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete")
        }
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.07 : (isCurrent ? 0.04 : 0)))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Open", action: onOpen)
            Button("Rename…", action: onRename)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
    }

    private var label: some View {
        HStack(spacing: 10) {
            Image(AIProviderKind(rawValue: record.provider)?.logo ?? "ChatGPTLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 14, height: 14)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title)
                    .lineLimit(1)
                    .fontWeight(isCurrent ? .semibold : .regular)
                Text(record.date, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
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
    var activity: String?

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 8) {
                if let thinking = message.thinking, !thinking.isEmpty {
                    ThinkingView(text: thinking, duration: message.thinkingDuration,
                                 isThinking: isStreaming && (message.text.isEmpty || activity != nil))
                }
                if !message.text.isEmpty {
                    Text(rendered)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isStreaming, let label = activityLabel {
                    ActivityRow(label: label)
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

    /// While the reply is written: what the model is doing, when it is not writing words.
    private var activityLabel: String? {
        switch activity {
        case "search": return String(localized: "Searching the web…")
        case "working": return String(localized: "Working…")
        case "thinking": return String(localized: "Thinking…")
        default:
            // Providers that do not say: thinking until the first words come.
            return message.text.isEmpty ? String(localized: "Thinking…") : nil
        }
    }
}

/// A small spinner with what the model is doing, under the reply as it is written.
private struct ActivityRow: View {
    let label: String
    @State private var started = Date()

    var body: some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.small)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(started))
                Text(seconds >= 3 ? "\(label) \(seconds)s" : label)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .onChange(of: label) { _, _ in started = Date() }
        .transition(.opacity)
    }
}

/// The model's thinking above its answer: open and growing while it
/// thinks, and kept open after, so it can be read in full; a click on the
/// title folds it.
private struct ThinkingView: View {
    let text: String
    let duration: Double?
    let isThinking: Bool
    @AppStorage("chatThinkingExpanded") private var isExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "brain")
                        .symbolEffect(.pulse, isActive: isThinking)
                    Text(title)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isExpanded {
                Text(rendered)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.secondary.opacity(0.35)).frame(width: 2)
                    }
            }
        }
        .contextMenu {
            Button("Copy Thinking") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }

    private var title: String {
        // The spinner under the reply says what it is doing; the title stays put.
        if isThinking { return String(localized: "Thoughts") }
        guard let duration, duration >= 1 else { return String(localized: "Thoughts") }
        let seconds = Int(duration.rounded())
        return String(localized: "Thought for \(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))")
    }

    private var rendered: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
