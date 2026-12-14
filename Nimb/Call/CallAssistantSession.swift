//
//  CallAssistantSession.swift
//  Nimb
//
//  A call, live: the audio of both sides turned into text on this Mac,
//  hints from the chosen model as the other side speaks, and a summary
//  when the call is over. No audio is ever saved; the transcript, hints and
//  summary go into the call history on this Mac, where they can be deleted.
//

import AppKit
import AVFoundation
import SwiftUI
import Translation
import UniformTypeIdentifiers

struct CallSegment: Identifiable, Equatable {
    let id = UUID()
    let speaker: CallSpeaker
    var text: String
    let time: Date
    /// The language the words were heard in ("en", "ru").
    var language: String?
    /// The other side's words in the user's language, from Apple's on-device translation.
    var translation: String?
}

struct CallHint: Identifiable, Equatable {
    let id = UUID()
    var text: String
    let time: Date
    /// The words of the transcript the user selected and asked about.
    var quote: String? = nil
}

@MainActor
final class CallAssistantSession: ObservableObject {
    enum State: Equatable {
        case idle
        case preparing(String)
        case running
        case stopping
    }

    @Published private(set) var state: State = .idle

    #if DEBUG
    /// For the README's screenshots (ScreenshotDemo): a call in progress.
    func loadDemoState(startedAt: Date, segments: [CallSegment], hints: [CallHint]) {
        state = .running
        self.startedAt = startedAt
        self.segments = segments
        self.hints = hints
    }
    #endif
    @Published private(set) var segments: [CallSegment] = []
    @Published private(set) var volatile: [CallSpeaker: String] = [:]
    @Published private(set) var hints: [CallHint] = []
    @Published private(set) var isThinking = false
    @Published private(set) var summary = ""
    @Published private(set) var isSummarizing = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var endedAt: Date?
    @Published var error: String?

    /// Past calls, newest first.
    let history = HistoryStore<CallRecord>(name: "calls")
    /// This call's place in the history.
    private var recordID = UUID()

    @Published var sources: [CallAudioSource] = [.safari, .system]
    @Published var languages: [Locale] = []
    @AppStorage("call.source") var sourceID = CallAudioSource.safari.id
    @AppStorage("call.microphone") var includeMicrophone = true
    @AppStorage("call.language") var languageID = Locale.current.identifier(.bcp47)
    /// A hint on every pause of the other side's. Off by default: hints come
    /// when the user selects words in the transcript and asks.
    @AppStorage("call.autoHints") var hintsEnabled = false
    /// The language the call is in, "ru" or "en". One recognizer only: two
    /// at once, guessed between, showed English nonsense for Russian speech
    /// and held lines back for half a minute.
    @AppStorage("call.language.spoken") var spokenLanguage = CallAssistantSession.defaultSpokenLanguage
    /// What the call is about, for better hints: "a job interview for an iOS role".
    @AppStorage("call.context") var context = ""
    @AppStorage("call.translate") var translateEnabled = false
    @AppStorage("call.translateTo") var translateTo = Locale.current.language.languageCode?.identifier ?? "en"
    /// Reads the other side's words aloud in the translation, as an interpreter would.
    @AppStorage("call.speakTranslation") var speakTranslation = false

    /// The other side's draft words, translated as they come.
    @Published private(set) var volatileTranslation: [CallSpeaker: String] = [:]
    private var translatingDraft = false
    private var draftTranslatedAt = Date.distantPast
    private let voice = AVSpeechSynthesizer()
    private var speechChain: Task<Void, Never>?

    /// The language translated into: the call language's other one.
    var translationTarget: String {
        LiveTranscriber.callLanguageCodes.first { $0 != spokenCodes[0] } ?? "en"
    }

    /// Set when the language pair still has to be downloaded: the view's `translationTask` asks macOS for it.
    @Published private(set) var translationDownload: TranslationSession.Configuration?
    @Published private(set) var translationLanguages: [Locale.Language] = []
    private var translator: TranslationSession?
    private var translationChain: Task<Void, Never>?

    private var capture: CallAudioCapture?
    private var transcribers: [CallSpeaker: LiveTranscriber] = [:]
    /// Each side's last final words, in case they turn out to be the wrong language.
    private var lastAppended: [CallSpeaker: (segment: UUID, text: String)] = [:]
    private var hintTask: Task<Void, Never>?
    private var hintDebounce: Task<Void, Never>?
    private var summaryTask: Task<Void, Never>?
    /// Segments already shown to the model for hints.
    private var hintedUpTo = 0
    private var stopRequested = false

    /// Russian for whoever has Russian among their languages, else English.
    static var defaultSpokenLanguage: String {
        let codes = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        return codes.contains("ru") ? "ru" : "en"
    }

    /// The language to listen for.
    var spokenCodes: [String] {
        [LiveTranscriber.callLanguageCodes.contains(spokenLanguage) ? spokenLanguage : Self.defaultSpokenLanguage]
    }

    /// Names and terms from the topic, for the recognizer to favour.
    private var topicWords: [String] {
        let words = context.split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "+" && $0 != "#" }
            .map(String.init)
            .filter { $0.count >= 2 }
        var seen = Set<String>()
        return words.filter { seen.insert($0.lowercased()).inserted }.prefix(100).map { $0 }
    }

    var isRunning: Bool { state == .running }
    var hasTranscript: Bool { !segments.isEmpty }

    var source: CallAudioSource {
        sources.first { $0.id == sourceID } ?? .safari
    }

    // MARK: Setup

    /// Desktop apps people take calls in.
    static let meetingAppIDs: Set<String> = [
        "com.microsoft.teams2", "com.microsoft.teams", "us.zoom.xos", "com.cisco.webexmeetingsapp",
        "Cisco-Systems.Spark", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "ru.keepcoder.Telegram",
        "org.telegram.desktop", "com.apple.FaceTime", "com.skype.skype", "net.whatsapp.WhatsApp",
        "ru.yandex.desktop.telemost",
    ]

    func loadChoices() async {
        let apps = await CallAudioCapture.runningApps()
        var list: [CallAudioSource] = [.safari]
        list += apps.filter { $0.id != CallAudioSource.safari.id }
        list.append(.system)
        sources = list
        // A meeting app that is running is almost always the call: pick it,
        // unless the user already chose another app that is running.
        let chosenIsRunningApp = apps.contains { $0.id == sourceID }
        if !chosenIsRunningApp || sourceID == CallAudioSource.safari.id,
           let meeting = apps.first(where: { Self.meetingAppIDs.contains($0.id) }) {
            sourceID = meeting.id
        }
        if languages.isEmpty { languages = await LiveTranscriber.supportedLocales() }
        if !languages.isEmpty, !languages.contains(where: { $0.identifier(.bcp47) == languageID }) {
            let code = Locale(identifier: languageID).language.languageCode?.identifier
            languageID = (languages.first { $0.language.languageCode?.identifier == code } ?? languages[0]).identifier(.bcp47)
        }
        if translationLanguages.isEmpty {
            let supported = Set(await LanguageAvailability().supportedLanguages.compactMap { $0.languageCode?.identifier })
            translationLanguages = LiveTranscriber.callLanguageCodes
                .filter(supported.contains)
                .map { Locale.Language(identifier: $0) }
        }
        if !LiveTranscriber.callLanguageCodes.contains(translateTo) {
            translateTo = Locale(identifier: languageID).language.languageCode?.identifier == "ru" ? "en" : "ru"
        }
    }

    // MARK: Start and stop

    func start() {
        guard state == .idle else { return }
        error = nil
        segments = []
        lastAppended = [:]
        volatile = [:]
        hints = []
        summary = ""
        hintedUpTo = 0
        endedAt = nil
        stopRequested = false
        state = .preparing(String(localized: "Preparing speech recognition…"))
        Task { [weak self] in
            guard let self else { return }
            do {
                if includeMicrophone, !(await AVAudioApplication.requestRecordPermission()) {
                    throw CallCaptureError(message: String(localized: "Nimb may not use the microphone. Allow it in System Settings › Privacy & Security › Microphone."))
                }
                let recognizers = try await LiveTranscriber.prepare(spokenCodes)
                let locales = recognizers.map(\.locale)
                let preferred = spokenCodes.count == 1 ? spokenCodes[0] : Locale(identifier: languageID).language.languageCode?.identifier
                let words = topicWords
                translator = nil
                // Whatever language is heard, it is translated into the chosen one.
                volatileTranslation = [:]
                if translateEnabled, let source = locales.first {
                    translateTo = translationTarget
                    await prepareTranslation(from: source.language)
                }
                state = .preparing(String(localized: "Starting capture…"))
                var made: [CallSpeaker: LiveTranscriber] = [:]
                let sides: [CallSpeaker] = includeMicrophone ? [.them, .me] : [.them]
                for side in sides {
                    let transcriber = LiveTranscriber(speaker: side) { [weak self] update in
                        Task { @MainActor in self?.received(update) }
                    }
                    transcribers[side] = transcriber
                    try await transcriber.start(recognizers: recognizers, preferred: preferred, words: words)
                    made[side] = transcriber
                }
                let byside = made
                let capture = CallAudioCapture(
                    onBuffer: { speaker, buffer in byside[speaker]?.append(buffer) },
                    onStop: { [weak self] error in
                        Task { @MainActor in self?.captureStopped(error) }
                    }
                )
                try await capture.start(source: source, includeMicrophone: includeMicrophone)
                self.capture = capture
                startedAt = Date()
                state = .running
                // Stopped, or the panel closed, while it was getting ready.
                if stopRequested { stop() }
            } catch {
                self.error = error.localizedDescription
                for transcriber in transcribers.values { await transcriber.finish() }
                transcribers = [:]
                state = .idle
            }
        }
    }

    func stop() {
        if case .preparing = state { stopRequested = true }
        guard state == .running else { return }
        state = .stopping
        Task {
            await capture?.stop()
            capture = nil
            await finishTranscribers()
        }
    }

    private func captureStopped(_ error: Error?) {
        guard state == .running else { return }
        if let error { self.error = error.localizedDescription }
        state = .stopping
        capture = nil
        Task { await finishTranscribers() }
    }

    private func finishTranscribers() async {
        for transcriber in transcribers.values { await transcriber.finish() }
        transcribers = [:]
        // Words still volatile at the end are kept as they stand.
        for (speaker, text) in volatile where !text.isEmpty {
            segments.append(CallSegment(speaker: speaker, text: text, time: Date()))
        }
        volatile = [:]
        volatileTranslation = [:]
        voice.stopSpeaking(at: .word)
        speechChain?.cancel()
        speechChain = nil
        hintDebounce?.cancel()
        endedAt = Date()
        state = .idle
        saveToHistory()
    }

    /// Each hint as text, after the words it was asked about.
    private var hintTexts: [String] {
        hints.filter { !$0.text.isEmpty }.map { hint in
            guard let quote = hint.quote else { return hint.text }
            return "> " + quote.replacingOccurrences(of: "\n", with: "\n> ") + "\n\n" + hint.text
        }
    }

    /// Keeps the call in the history; again after its summary is written.
    private func saveToHistory() {
        guard hasTranscript, let startedAt else { return }
        let lines = segments.map {
            CallRecord.Line(isMe: $0.speaker == .me, text: $0.text, time: $0.time, translation: $0.translation)
        }
        history.save(CallRecord(id: recordID, startedAt: startedAt, endedAt: endedAt ?? Date(), context: context,
                                lines: lines, hints: hintTexts, summary: summary))
    }

    // MARK: Transcript

    private func received(_ update: LiveTranscriber.Update) {
        guard state == .running || state == .stopping else { return }
        if update.isFinal {
            volatile[update.speaker] = nil
            volatileTranslation[update.speaker] = nil
            guard !update.text.isEmpty else { return }
            // The same words were shown in the wrong language: take them back.
            if update.replacesPrevious, let previous = lastAppended[update.speaker],
               let index = segments.firstIndex(where: { $0.id == previous.segment }) {
                if segments[index].text == previous.text {
                    segments.remove(at: index)
                } else if segments[index].text.hasSuffix(" " + previous.text) {
                    segments[index].text.removeLast(previous.text.count + 1)
                }
                lastAppended[update.speaker] = nil
            }
            languageID = update.language
            // A side's words close together, in one language, read as one line.
            if let last = segments.indices.last, segments[last].speaker == update.speaker,
               segments[last].language == update.language,
               Date().timeIntervalSince(segments[last].time) < 8, segments[last].text.count < 600 {
                segments[last].text += " " + update.text
            } else {
                segments.append(CallSegment(speaker: update.speaker, text: update.text, time: Date(), language: update.language))
            }
            if let last = segments.last { lastAppended[update.speaker] = (last.id, update.text) }
            if update.speaker == .them {
                if let last = segments.last { translate(last.id) }
                if speakTranslation { speak(update.text, language: update.language) }
                scheduleHint()
            }
        } else {
            volatile[update.speaker] = update.text
            if update.speaker == .them { translateDraft() }
        }
    }

    func transcriptText(includeTimes: Bool = true) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return segments.map { segment in
            let who = segment.speaker == .me ? String(localized: "Me") : String(localized: "Them")
            var line = includeTimes ? "[\(formatter.string(from: segment.time))] \(who): \(segment.text)" : "\(who): \(segment.text)"
            if let translation = segment.translation, !translation.isEmpty { line += "\n    → \(translation)" }
            return line
        }.joined(separator: "\n")
    }

    // MARK: Translation (Apple, on this Mac)

    static func languageName(_ language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }

    private func prepareTranslation(from source: Locale.Language) async {
        let target = Locale.Language(identifier: translateTo)
        guard source.languageCode != target.languageCode else { return }
        switch await LanguageAvailability().status(from: source, to: target) {
        case .installed:
            translator = TranslationSession(installedSource: source, target: target)
        case .supported:
            // Downloaded once, after macOS asks; the call starts meanwhile and is translated from then on.
            translationDownload = TranslationSession.Configuration(source: source, target: target)
        case .unsupported:
            error = String(localized: "Translation between these languages is not available.")
        @unknown default:
            break
        }
    }

    /// Called from the view's `translationTask` with the session macOS made for the download.
    func downloadTranslation(_ session: TranslationSession) async {
        guard let configuration = translationDownload, let source = configuration.source else { return }
        do {
            try await session.prepareTranslation()
            translator = TranslationSession(installedSource: source, target: configuration.target)
            for segment in segments where segment.speaker == .them && segment.translation == nil { translate(segment.id) }
        } catch {
            self.error = String(localized: "The translation languages were not downloaded.")
        }
        translationDownload = nil
    }

    /// Translates a line of the other side's, one at a time so the lines come back in order.
    private func translate(_ id: UUID) {
        guard let translator else { return }
        let previous = translationChain
        translationChain = Task { [weak self] in
            await previous?.value
            guard let self, let segment = segments.first(where: { $0.id == id }) else { return }
            // Words already in the chosen language need no translation.
            guard segment.language != translateTo else { return }
            let text = segment.text
            guard let response = try? await translator.translate(text) else { return }
            // The line may have grown meanwhile; its next translation will catch up.
            if let index = segments.firstIndex(where: { $0.id == id }) {
                segments[index].translation = response.targetText
            }
        }
    }

    /// The other side's draft, translated while they are still speaking: at
    /// most about once a second, never two at a time.
    private func translateDraft() {
        guard let translator, !translatingDraft, Date().timeIntervalSince(draftTranslatedAt) > 0.8,
              let text = volatile[.them], !text.isEmpty else { return }
        translatingDraft = true
        draftTranslatedAt = Date()
        Task { [weak self] in
            let response = try? await translator.translate(text)
            guard let self else { return }
            translatingDraft = false
            // Not once the words have settled into a line, which has its own translation.
            if let response, volatile[.them] != nil {
                volatileTranslation[.them] = response.targetText
            }
        }
    }

    /// Says a piece of the other side's speech in the translation, one after
    /// another. Nimb's own sound is left out of what it listens to.
    private func speak(_ text: String, language: String) {
        guard let translator, language != translateTo else { return }
        let previous = speechChain
        let target = translateTo
        speechChain = Task { [weak self] in
            guard let response = try? await translator.translate(text) else { return }
            await previous?.value
            guard let self, !Task.isCancelled, state == .running else { return }
            let utterance = AVSpeechUtterance(string: response.targetText)
            utterance.voice = Self.bestVoice(for: target)
            // A little quicker when behind, so the voice keeps up with the call.
            utterance.rate = voice.isSpeaking ? 0.56 : 0.52
            voice.speak(utterance)
        }
    }

    /// The best-sounding voice this Mac has for the language.
    private static func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(language) }
        return voices.max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: language == "ru" ? "ru-RU" : "en-US")
    }

    // MARK: Hints

    /// Once the other side has paused for a moment, the model looks at what was said.
    private func scheduleHint() {
        guard hintsEnabled else { return }
        hintDebounce?.cancel()
        hintDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.askForHint()
        }
    }

    /// A hint on what the other side said last.
    func askForHint() {
        guard hintTask == nil, segments.count > hintedUpTo else { return }
        requestHint(about: nil)
    }

    /// A hint on the words the user selected in the transcript. Asked for,
    /// so it replaces a hint the model was writing on its own.
    func hint(about selection: String) {
        let quote = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return askForHint() }
        hintDebounce?.cancel()
        if let task = hintTask {
            task.cancel()
            hintTask = nil
            if let last = hints.last, last.text.isEmpty { hints.removeLast() }
        }
        requestHint(about: quote)
    }

    private func requestHint(about quote: String?) {
        guard let provider = AIStore.shared.provider(for: .callAssistant) else {
            error = String(localized: "Sign in to ChatGPT or Claude in Settings › AI to get hints.")
            return
        }
        hintedUpTo = segments.count
        let transcript = segments.suffix(80).map { "\($0.speaker == .me ? "ME" : "THEM"): \($0.text)" }.joined(separator: "\n")
        let earlierHints = hints.suffix(4).map(\.text).filter { !$0.isEmpty }.joined(separator: "\n---\n")
        var system = """
        You are the user's silent assistant during a live call. ME is the user, THEM is the other side. \
        The transcript comes from on-device speech recognition: words are often misheard or split wrongly. \
        Work out what was really said from the sound of the words and the context, and never comment on the \
        transcript's quality.

        """
        if quote != nil {
            system += """
            The user selected part of the transcript and wants help with exactly that, right now. Give what they \
            can use at once:
            - A question or request to the user: a ready answer to say aloud, in the first person, natural spoken \
            language, 2–4 sentences, concrete (facts, numbers, an example from practice). Then at most two short \
            bullets with points worth adding.
            - A term, name, technology or claim: what it is in one or two sentences, and what to say about it.
            - Anything else: the most useful thing to say or ask next.
            """
        } else {
            system += """
            Look at what THEM said last. If it is a question to the user or something they should react to, give \
            a ready answer to say aloud (first person, 2–3 sentences, concrete), then at most two short bullets. \
            If nothing useful can be said, reply with exactly: -
            """
        }
        system += """


        Be specific to this conversation, never generic advice. No preamble, do not restate the question, do \
        not repeat earlier hints. Markdown, short; bold the key phrase. Write in the language of the call.
        """
        if !context.trimmingCharacters(in: .whitespaces).isEmpty {
            system += "\n\nWhat the call is about, from the user: \(context)"
        }
        if translateEnabled {
            let language = Locale(identifier: "en").localizedString(forIdentifier: translateTo) ?? translateTo
            system += "\n\nThe user follows the call through a translation: explain in \(language), and quote what to say in the language of the call."
        }
        var prompt = "<transcript>\n\(transcript)\n</transcript>"
        if !earlierHints.isEmpty { prompt += "\n\n<earlier_hints>\n\(earlierHints)\n</earlier_hints>" }
        if let quote { prompt += "\n\n<selected>\n\(quote)\n</selected>\n\nHelp me with the selected part." }
        let client = AIStore.shared.client(for: provider)
        isThinking = true
        let hint = CallHint(text: "", time: Date(), quote: quote)
        hints.append(hint)
        hintTask = Task { [weak self] in
            var reply = ""
            do {
                for try await fragment in client.stream(AIRequest(system: system, messages: [AIChatMessage(role: .user, text: prompt)])) {
                    guard !Task.isCancelled else { return }
                    reply += fragment
                    // Shown as it is written; a lone "-" (nothing to say) is not.
                    let shown = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                    if shown != "-", shown != "—", let self, let index = self.hints.firstIndex(where: { $0.id == hint.id }) {
                        self.hints[index].text = shown
                        self.isThinking = false
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            guard let self, !Task.isCancelled else { return }
            let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || text == "-" || text == "—" {
                hints.removeAll { $0.id == hint.id }
            }
            isThinking = false
            hintTask = nil
            if state == .idle { saveToHistory() }
            // More was said while the model thought.
            if state == .running, segments.count > hintedUpTo, segments.last?.speaker == .them { scheduleHint() }
        }
    }

    // MARK: After the call

    func summarize() {
        guard summaryTask == nil, hasTranscript else { return }
        guard let provider = AIStore.shared.provider(for: .callAssistant) else {
            error = String(localized: "Connect a provider in Settings › AI to get a summary.")
            return
        }
        let system = """
        Summarize a call from its transcript (THEM is the other side, ME is the user; speech recognition makes \
        mistakes). Write in the language of the call, in Markdown: a two-sentence overview, then the key points, \
        decisions, and action items with who does what. Leave out sections that would be empty.
        """
        let transcript = segments.map { "\($0.speaker == .me ? "ME" : "THEM"): \($0.text)" }.joined(separator: "\n")
        var prompt = "<transcript>\n\(transcript)\n</transcript>"
        if !context.isEmpty { prompt = "What the call was about: \(context)\n\n" + prompt }
        let client = AIStore.shared.client(for: provider)
        summary = ""
        isSummarizing = true
        summaryTask = Task { [weak self] in
            do {
                for try await fragment in client.stream(AIRequest(system: system, messages: [AIChatMessage(role: .user, text: prompt)])) {
                    self?.summary += fragment
                }
            } catch {
                self?.error = error.localizedDescription
            }
            self?.isSummarizing = false
            self?.summaryTask = nil
            self?.saveToHistory()
        }
    }

    func clear() {
        guard state == .idle else { return }
        recordID = UUID()
        segments = []
        hints = []
        summary = ""
        startedAt = nil
        endedAt = nil
        error = nil
    }

    // MARK: Export

    var markdown: String {
        var parts: [String] = []
        let date = (startedAt ?? Date()).formatted(date: .long, time: .shortened)
        parts.append("# " + String(localized: "Call \(date)"))
        if !context.isEmpty { parts.append("_\(context)_") }
        if !summary.isEmpty { parts.append("## " + String(localized: "Summary") + "\n\n" + summary) }
        if !hints.isEmpty { parts.append("## " + String(localized: "Hints") + "\n\n" + hintTexts.joined(separator: "\n\n---\n\n")) }
        parts.append("## " + String(localized: "Transcript") + "\n\n" + transcriptText().replacingOccurrences(of: "\n", with: "  \n"))
        return parts.joined(separator: "\n\n") + "\n"
    }

    func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }

    func saveTranscript() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        let stamp = (startedAt ?? Date()).formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "Call \(stamp).md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// A line to paste into the call's chat, so everyone knows the call is being transcribed.
    static var consentNotice: String {
        String(localized: "Heads-up: I'm using an assistant that transcribes this call on my Mac to help me take notes.")
    }

    func copyConsentNotice() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.consentNotice, forType: .string)
    }
}
