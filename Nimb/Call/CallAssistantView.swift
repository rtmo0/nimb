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
        panel.makeKeyAndOrderFront(nil)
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
        panel.contentViewController = host
        panel.setContentSize(NSSize(width: 420, height: 680))
        // Where it was last, or the top right of the screen the first time.
        // The name is set after: setting it saves the current frame at once.
        if !panel.setFrameUsingName("NimbCallAssistant.v3"), let screen = NSScreen.main?.visibleFrame {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 16))
        }
        panel.setFrameAutosaveName("NimbCallAssistant.v3")
        return panel
    }

}

struct CallAssistantView: View {
    @ObservedObject var session: CallAssistantSession
    @ObservedObject private var ai = AIStore.shared
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if session.state == .idle && !session.hasTranscript {
                setup
            } else {
                live
            }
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
            Divider()
            controls
        }
        .frame(minWidth: 360, minHeight: 460)
        .task { await session.loadChoices() }
        .translationTask(session.translationDownload) { translation in
            await session.downloadTranslation(translation)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(session.state == .running
                          ? AnyShapeStyle(LinearGradient(colors: [Color(red: 0.98, green: 0.36, blue: 0.33), Color(red: 0.78, green: 0.13, blue: 0.16)], startPoint: .top, endPoint: .bottom))
                          : AnyShapeStyle(LinearGradient(colors: [Color(red: 0.30, green: 0.58, blue: 0.95), Color(red: 0.09, green: 0.29, blue: 0.70)], startPoint: .top, endPoint: .bottom)))
                Image(systemName: session.state == .running ? "waveform" : "phone.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1) {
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
            }
            Spacer(minLength: 8)
            if case .preparing = session.state { ProgressView().controlSize(.small) }
            if session.state == .stopping { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 10)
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
        Form {
            Section("Listen") {
                Picker("App", selection: $session.sourceID) {
                    ForEach(session.sources) { source in
                        Text(source.title).tag(source.id)
                    }
                }
                Toggle("My microphone too", isOn: $session.includeMicrophone)
            }

            Section("Language") {
                LabeledContent("Spoken") {
                    Text(spokenTitle).foregroundStyle(.secondary)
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
                Toggle("Live hints", isOn: $session.hintsEnabled)
                Picker("Model", selection: Binding(
                    get: { ai.assignments[.callAssistant] },
                    set: { ai.assign($0, to: .callAssistant) }
                )) {
                    Text(automaticTitle).tag(AIProviderKind?.none)
                    ForEach(AIProviderKind.allCases) { kind in
                        Text(ai.isReady(kind) ? ai.displayName(kind) : kind.title).tag(AIProviderKind?.some(kind))
                    }
                }
                if !(ai.provider(for: .callAssistant).map(ai.isReady) ?? false) {
                    HStack {
                        Label("Not signed in", systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Sign In…") {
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
    }

    /// The languages are told apart on their own, so there is nothing to pick.
    private var spokenTitle: String {
        let names = (session.languages.isEmpty ? LiveTranscriber.callLanguageCodes : session.languages.compactMap { $0.language.languageCode?.identifier })
            .map(Self.languageTitle)
        return String(localized: "Detected automatically") + " · " + names.joined(separator: ", ")
    }

    private var automaticTitle: String {
        guard let provider = ai.provider(for: .callAssistant), ai.isReady(provider) else {
            return String(localized: "Automatic")
        }
        return String(localized: "Automatic (\(provider.title))")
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
                             ? "Hints appear here when the other side pauses."
                             : "Hints are off. Use Hint Now when you need one.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(session.hints) { hint in
                        let isLatest = hint.id == session.hints.last?.id
                        Text(markdown(hint.text))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(isLatest ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 8))
                            .opacity(isLatest ? 1 : 0.7)
                            .id(hint.id)
                    }
                    if session.isThinking {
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
        }
    }

    private var transcriptPane: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(session.segments) { segment in
                        SegmentRow(speaker: segment.speaker, text: segment.text, translation: segment.translation, isVolatile: false)
                    }
                    ForEach([CallSpeaker.them, .me], id: \.self) { speaker in
                        if let text = session.volatile[speaker], !text.isEmpty {
                            SegmentRow(speaker: speaker, text: text, translation: nil, isVolatile: true)
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            .onChange(of: session.segments.count) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: session.volatile) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
        }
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
                Button("Hint Now") { session.askForHint() }
                    .disabled(session.isThinking || !session.hasTranscript)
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

private struct SegmentRow: View {
    let speaker: CallSpeaker
    let text: String
    let translation: String?
    let isVolatile: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(speaker == .me ? "Me" : "Them")
                .font(.caption.weight(.semibold))
                .foregroundStyle(speaker == .me ? Color.accentColor : Color.orange)
                .frame(width: 44, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                Text(text)
                    .foregroundStyle(isVolatile ? .secondary : .primary)
                    .textSelection(.enabled)
                if let translation, !translation.isEmpty {
                    Text(translation)
                        .font(.callout)
                        .foregroundStyle(.blue)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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
