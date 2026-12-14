//
//  CallAssistantView.swift
//  Nimb
//
//  The call assistant's panel. It floats beside the call and, like every
//  Nimb window, shows up in screen sharing: it is never hidden from the
//  other side. While it listens, a red indicator says so, and macOS shows
//  its own recording indicator in the menu bar.
//

import AppKit
import SwiftUI
import Translation

@MainActor
final class CallPanelController: NSObject, NSWindowDelegate {
    static let shared = CallPanelController()

    let session = CallAssistantSession()
    private var panel: NSPanel?

    /// Listening goes on only while its indicator can be seen: closing the panel stops it.
    func windowWillClose(_ notification: Notification) {
        session.stop()
    }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        WindowStack.shared.add(panel)
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        // No field takes the keyboard on its own: the form stays at its top.
        DispatchQueue.main.async { panel.makeFirstResponder(nil) }
        NSApp.activate()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = String(localized: "Call Assistant")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.minSize = NSSize(width: 360, height: 460)
        panel.delegate = self
        let host = NSHostingController(rootView: CallAssistantView(session: session))
        host.sizingOptions = []
        panel.contentViewController = LiquidGlassController(content: host)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.setContentSize(NSSize(width: WindowStack.width, height: 480))
        // The name is set after: setting it saves the current frame at once.
        panel.identifier = NSUserInterfaceItemIdentifier(WindowStack.identifierPrefix + "call")
        return panel
    }

}

struct CallAssistantView: View {
    @ObservedObject var session: CallAssistantSession
    @ObservedObject private var ai = AIStore.shared
    @Environment(\.openSettings) private var openSettings
    @State private var showsHistory = false
    @State private var openedRecord: CallRecord?
    @State private var confirmsClearHistory = false
    /// Words selected in the transcript, to ask the model about.
    @State private var transcriptSelection = ""

    var body: some View {
        VStack(spacing: 0) {
            header
                .layoutPriority(2)
                // Above the content: a scroll view below reaches up under the title bar and would take its clicks.
                .contentShape(Rectangle())
                .zIndex(1)
            Group {
                if showsHistory {
                    CallHistoryView(history: session.history, opened: $openedRecord, confirmsClear: $confirmsClearHistory)
                } else if session.state == .idle && !session.hasTranscript {
                    setup
                } else {
                    live
                }
            }
            .frame(maxHeight: .infinity)
            .clipped()
            // Not touching the title bar: a scroll or split view that does reaches up under the header row,
            // hiding its own top and taking the header's clicks. One point is enough to stop it.
            .padding(.top, 1)
            if let error = session.error {
                Divider()
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button { session.error = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                }
                .padding(10)
            }
            if !showsHistory {
                Divider()
                controls
                    .layoutPriority(1)
            }
        }
        .frame(minWidth: 360, minHeight: 220)
        .ignoresSafeArea(.container, edges: .top)
        .task { await session.loadChoices() }
        // Whether the chosen provider is signed in: asked each time the window opens, as the chat does.
        .task { await ai.refresh() }
        .translationTask(session.translationDownload) { translation in
            await session.downloadTranslation(translation)
        }
    }

    // MARK: Header

    /// One row with the window's buttons: what is happening, and where from.
    private var header: some View {
        HStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                switch session.state {
                case .running:
                    HStack(spacing: 6) {
                        RecordingDot()
                        if let started = session.startedAt {
                            TimelineView(.periodic(from: started, by: 1)) { context in
                                Text("Transcribing · \(Self.elapsed(from: started, to: context.date))")
                                    .font(.system(size: 13, weight: .semibold))
                                    .monospacedDigit()
                            }
                        }
                    }
                case .preparing(let message):
                    Text(message).font(.system(size: 13, weight: .semibold))
                case .stopping:
                    Text("Finishing…").font(.system(size: 13, weight: .semibold))
                case .idle:
                    Text(session.hasTranscript ? "Call ended" : "Call Assistant")
                        .font(.system(size: 13, weight: .semibold))
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if case .preparing = session.state { ProgressView().controlSize(.small) }
            if session.state == .stopping { ProgressView().controlSize(.small) }
            Button {
                withAnimation(.snappy) {
                    if openedRecord != nil { openedRecord = nil } else { showsHistory.toggle() }
                }
            } label: {
                Image(systemName: openedRecord != nil ? "chevron.backward" : (showsHistory ? "clock.fill" : "clock.arrow.circlepath"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(openedRecord != nil ? "Back" : "Call History")
        }
        .padding(.leading, 78)
        .padding(.trailing, 12)
        .frame(height: 32)
    }

    private var subtitle: String {
        if session.state != .idle || session.hasTranscript { return session.source.title }
        return String(localized: "Live transcript, translation and hints")
    }

    static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: Setup

    private var setup: some View {
        ScrollViewReader { proxy in
        Form {
            Section("Listen") {
                Picker("App", selection: $session.sourceID) {
                    ForEach(session.sources) { source in
                        Text(source.title).tag(source.id)
                    }
                }
                Toggle("My microphone too", isOn: $session.includeMicrophone)
            }
            .id("call.listen")

            Section("Language") {
                Picker("Spoken", selection: $session.spokenLanguage) {
                    ForEach(LiveTranscriber.callLanguageCodes, id: \.self) { code in
                        Text(Self.languageTitle(code)).tag(code)
                    }
                    Divider()
                    Text(spokenTitle).tag("auto")
                }
                Toggle("Translate them", isOn: $session.translateEnabled)
                if session.translateEnabled {
                    Picker("Into", selection: $session.translateTo) {
                        if !session.translationLanguages.contains(where: { $0.minimalIdentifier == session.translateTo }) {
                            Text(Self.languageTitle(session.translateTo)).tag(session.translateTo)
                        }
                        ForEach(session.translationLanguages, id: \.minimalIdentifier) { language in
                            Text(CallAssistantSession.languageName(language)).tag(language.minimalIdentifier)
                        }
                    }
                }
            }

            Section {
                Toggle("Hint after each pause", isOn: $session.hintsEnabled)
                Picker("Provider", selection: Binding(get: { ai.activeProvider }, set: { ai.setActiveProvider($0) })) {
                    ForEach(AIProviderKind.allCases) { kind in
                        Text(ai.isReady(kind) ? ai.displayName(kind) : kind.title).tag(kind)
                    }
                }
                if ai.needsConnecting(ai.activeProvider) {
                    HStack {
                        Label("Not connected", systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Settings…") {
                            SettingsRouter.shared.pane = .ai
                            openSettings()
                            NSApp.activate()
                        }
                    }
                }
                TextField("Topic", text: $session.context, prompt: Text("e.g. a job interview for an iOS role"), axis: .vertical)
                    .lineLimit(1...3)
            } header: {
                Text("AI")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Select words in the transcript and press ⌘↩ to get a hint on them.")
                    Text("Speech stays on this Mac and no audio is saved. Tell the people on the call it is transcribed.")
                    Button("Copy a Notice for the Chat") { session.copyConsentNotice() }
                        .buttonStyle(.link)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // The panel opens at the column's size after the form has laid out;
        // start reading from the top.
        .task {
            for delay in [0.05, 0.4] {
                try? await Task.sleep(for: .seconds(delay))
                proxy.scrollTo("call.listen", anchor: .top)
            }
        }
        }
    }

    /// Both languages at once, told apart sentence by sentence: less accurate than one.
    private var spokenTitle: String {
        let names = LiveTranscriber.callLanguageCodes.map(Self.languageTitle)
        return String(localized: "Both, detected") + " · " + names.joined(separator: ", ")
    }

    /// "English", "Русский": the language alone, without the region.
    static func languageTitle(_ identifier: String) -> String {
        let locale = Locale(identifier: identifier)
        let code = locale.language.languageCode?.identifier ?? identifier
        let name = Locale.current.localizedString(forLanguageCode: code) ?? identifier
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    // MARK: Live

    private var live: some View {
        VSplitView {
            hintsPane
                .frame(minHeight: 90, idealHeight: 170)
            transcriptPane
                .frame(minHeight: 160)
        }
    }

    private var hintsPane: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !session.summary.isEmpty || session.isSummarizing {
                        Label("Summary", systemImage: "list.bullet.rectangle")
                            .font(.subheadline.weight(.semibold))
                        Text(markdown(session.summary.isEmpty ? "…" : session.summary))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                    if session.hints.isEmpty && !session.isThinking {
                        Text(session.hintsEnabled
                             ? "Hints appear here when the other side pauses. Select words in the transcript and press ⌘↩ for a hint on them."
                             : "Select words in the transcript and press ⌘↩ for a hint on them, or use Hint Now for the last thing said.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(session.hints) { hint in
                        let isLatest = hint.id == session.hints.last?.id
                        VStack(alignment: .leading, spacing: 6) {
                            if let quote = hint.quote {
                                Text(quote)
                                    .font(.caption)
                                    .italic()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                    .truncationMode(.middle)
                                    .padding(.leading, 8)
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(Color.secondary.opacity(0.4)).frame(width: 2)
                                    }
                            }
                            if hint.text.isEmpty {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("Thinking…").font(.callout).foregroundStyle(.secondary)
                                }
                            } else {
                                Text(markdown(hint.text))
                                    .textSelection(.enabled)
                            }
                        }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(isLatest ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 8))
                            .opacity(isLatest ? 1 : 0.7)
                            .id(hint.id)
                    }
                    if session.isThinking, session.hints.last?.text.isEmpty == false {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Thinking…").font(.callout).foregroundStyle(.secondary)
                        }
                        .id("thinking")
                    }
                }
                .padding(12)
            }
            .onChange(of: session.hints.count) { _, _ in
                if let last = session.hints.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            .onChange(of: session.hints.last?.text) { _, _ in
                if let last = session.hints.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private var transcriptPane: some View {
        TranscriptTextView(segments: session.segments, volatile: session.volatile,
                           selection: $transcriptSelection, onHint: askForHint)
            .background(Color.primary.opacity(0.03))
    }

    /// On the selected words, or else on what was said last.
    private func askForHint() {
        if transcriptSelection.isEmpty {
            session.askForHint()
        } else {
            session.hint(about: transcriptSelection)
        }
    }

    private var hintButton: some View {
        Button {
            askForHint()
        } label: {
            Label(transcriptSelection.isEmpty ? "Hint Now" : "Hint for Selection", systemImage: "sparkles")
        }
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!session.hasTranscript || (transcriptSelection.isEmpty && session.isThinking))
        .help("A hint on the words selected in the transcript, or on the last thing said (⌘↩)")
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 8) {
            switch session.state {
            case .running:
                Button(role: .destructive) { session.stop() } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .keyboardShortcut(".", modifiers: .command)
                hintButton
            case .idle:
                Button { session.start() } label: {
                    Label(session.hasTranscript ? "New Call" : "Start Listening", systemImage: "waveform")
                        .frame(maxWidth: session.hasTranscript ? nil : .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(session.hasTranscript && session.isSummarizing)
                if session.hasTranscript {
                    Button("Summary") { session.summarize() }
                        .disabled(session.isSummarizing)
                    if !transcriptSelection.isEmpty { hintButton }
                }
            case .preparing, .stopping:
                ProgressView().controlSize(.small)
            }
            Spacer()
            Menu {
                Button("Copy Transcript") { session.copyTranscript() }
                Button("Save Transcript…") { session.saveTranscript() }
                Divider()
                Button("Copy a Notice for the Chat") { session.copyConsentNotice() }
                Divider()
                Button("Clear") { session.clear() }
                    .disabled(session.state != .idle)
                SettingsLink { Text("AI Settings…") }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

/// The red dot that says the call is being listened to.
private struct RecordingDot: View {
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 10, height: 10)
            .opacity(dim ? 0.35 : 1)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: dim)
            .onAppear { dim = true }
            .accessibilityLabel(Text("Transcribing"))
    }
}

/// Past calls: a list, and one call's summary and transcript.
private struct CallHistoryView: View {
    @ObservedObject var history: HistoryStore<CallRecord>
    @Binding var opened: CallRecord?
    @Binding var confirmsClear: Bool

    var body: some View {
        Group {
            if let record = opened {
                detail(record)
            } else if history.records.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                    Text("No calls yet").font(.title3.weight(.semibold))
                    Text("Transcripts and summaries of your calls are kept here, on this Mac only.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
        }
        .confirmationDialog("Delete all calls?", isPresented: $confirmsClear) {
            Button("Delete All", role: .destructive) {
                history.deleteAll()
                opened = nil
            }
        } message: {
            Text("This cannot be undone.")
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            List {
                ForEach(history.records) { record in
                    HStack(spacing: 6) {
                    Button { withAnimation(.snappy) { opened = record } } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.title).lineLimit(1)
                            Text("\(record.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(record.duration)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button { history.delete(record.id) } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Delete")
                    }
                    .contextMenu {
                        Button("Delete", role: .destructive) { history.delete(record.id) }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { history.delete(record.id) }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            Divider().opacity(0.5)
            HStack {
                Text("\(history.records.count) calls")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear History…", role: .destructive) { confirmsClear = true }
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func detail(_ record: CallRecord) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.title).font(.headline)
                        Text("\(record.startedAt.formatted(date: .long, time: .shortened)) · \(record.duration)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !record.summary.isEmpty {
                        Text("Summary").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        Text((try? AttributedString(markdown: record.summary, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(record.summary))
                            .textSelection(.enabled)
                    }
                    Text("Transcript").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(Array(record.lines.enumerated()), id: \.offset) { _, line in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.isMe ? "Me" : "Them")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(line.isMe ? Color.accentColor : Color.secondary)
                            Text(line.text).textSelection(.enabled)
                            if let translation = line.translation, !translation.isEmpty {
                                Text(translation)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider().opacity(0.5)
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(record.markdown, forType: .string)
                }
                Spacer()
                Button("Delete", role: .destructive) {
                    history.delete(record.id)
                    withAnimation(.snappy) { opened = nil }
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }
}
