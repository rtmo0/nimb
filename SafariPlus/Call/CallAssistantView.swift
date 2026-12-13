//
//  CallAssistantView.swift
//  Safari+
//
//  The call assistant's panel. It floats beside the call and, like every
//  Safari+ window, shows up in screen sharing: it is never hidden from the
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
        if !panel.isVisible { position(panel) }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 680),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = String(localized: "Call Assistant")
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.minSize = NSSize(width: 360, height: 460)
        panel.setFrameAutosaveName("SafariPlusCallAssistant")
        panel.delegate = self
        panel.contentViewController = NSHostingController(rootView: CallAssistantView(session: session))
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard panel.frameAutosaveName.isEmpty || !panel.setFrameUsingName(panel.frameAutosaveName) else { return }
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 16))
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
        HStack(spacing: 8) {
            switch session.state {
            case .running:
                RecordingDot()
                if let started = session.startedAt {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text("Transcribing · \(Self.elapsed(from: started, to: context.date))")
                            .font(.headline)
                            .monospacedDigit()
                    }
                }
            case .preparing(let message):
                ProgressView().controlSize(.small)
                Text(message).foregroundStyle(.secondary)
            case .stopping:
                ProgressView().controlSize(.small)
                Text("Finishing…").foregroundStyle(.secondary)
            case .idle:
                Image(systemName: "phone.bubble")
                    .foregroundStyle(.secondary)
                Text(session.hasTranscript ? "Call ended" : "Call Assistant")
                    .font(.headline)
            }
            Spacer()
            if session.state != .idle || session.hasTranscript {
                Text(session.source.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 30)
        .padding(.bottom, 10)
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
            Picker("Their audio:", selection: $session.sourceID) {
                ForEach(session.sources) { source in
                    Text(source.title).tag(source.id)
                }
            }
            Toggle("Transcribe my microphone too", isOn: $session.includeMicrophone)
            Picker("Language:", selection: $session.languageID) {
                if !session.languages.contains(where: { $0.identifier(.bcp47) == session.languageID }) {
                    Text(Locale.current.localizedString(forIdentifier: session.languageID) ?? session.languageID)
                        .tag(session.languageID)
                }
                ForEach(session.languages, id: \.self) { locale in
                    Text(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
                        .tag(locale.identifier(.bcp47))
                }
            }
            Toggle("Translate what they say", isOn: $session.translateEnabled)
            if session.translateEnabled {
                Picker("Into:", selection: $session.translateTo) {
                    if !session.translationLanguages.contains(where: { $0.minimalIdentifier == session.translateTo }) {
                        Text(Locale.current.localizedString(forIdentifier: session.translateTo) ?? session.translateTo)
                            .tag(session.translateTo)
                    }
                    ForEach(session.translationLanguages, id: \.minimalIdentifier) { language in
                        Text(CallAssistantSession.languageName(language)).tag(language.minimalIdentifier)
                    }
                }
            }
            Toggle("Hints from the model as they speak", isOn: $session.hintsEnabled)
            Picker("Model:", selection: Binding(
                get: { ai.assignments[.callAssistant] },
                set: { ai.assign($0, to: .callAssistant) }
            )) {
                Text("Automatic").tag(AIProviderKind?.none)
                ForEach(AIProviderKind.allCases) { kind in
                    Text(kind.title).tag(AIProviderKind?.some(kind))
                }
            }
            if let provider = ai.provider(for: .callAssistant), ai.isReady(provider) {
                LabeledContent("Hints and the summary come from:") {
                    Text(ai.displayName(provider)).foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Label("Sign in to ChatGPT or Claude for hints and the summary.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("AI Settings…") {
                        SettingsRouter.shared.pane = .ai
                        openSettings()
                        NSApp.activate()
                    }
                }
            }
            TextField("What is the call about?", text: $session.context, prompt: Text("For example: a job interview for an iOS role"), axis: .vertical)
                .lineLimit(1...3)

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Let the people on the call know it is being transcribed. In many places recording or transcribing a call needs everyone’s consent.", systemImage: "hand.raised")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Copy a Notice for the Chat") { session.copyConsentNotice() }
                }
                Text("Speech is turned into text and translated on this Mac; no audio is saved. Hints and the summary send the text to the model chosen above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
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
                    Label(session.hasTranscript ? "New Call" : "Start", systemImage: "waveform")
                }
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
        .padding(10)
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
