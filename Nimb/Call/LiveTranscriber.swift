//
//  LiveTranscriber.swift
//  Nimb
//
//  Speech to text on this Mac with Apple's SpeechAnalyzer: nothing of the
//  call's audio leaves the Mac. One transcriber per side of the call, each
//  listening in English and Russian at once and showing the better fit.
//

import AVFoundation
import Speech

final class LiveTranscriber: @unchecked Sendable {
    /// A piece of text: volatile ones are replaced by the next result, final ones stay.
    struct Update: Sendable {
        var speaker: CallSpeaker
        var text: String
        var isFinal: Bool
        /// The language the words were heard in ("en", "ru").
        var language: String
        /// The last final text from this side was the same speech heard in the
        /// wrong language: drop it, this text replaces it.
        var replacesPrevious = false
    }

    /// A finished or volatile piece of text from either kind of recognizer.
    private struct Heard: Sendable {
        var text: AttributedString
        var isFinal: Bool
        var range: CMTimeRange
    }

    /// A recognized word with where it was in the audio and how sure the recognizer was.
    private struct Word {
        var text: String
        var start: Double
        var end: Double
        var confidence: Double
    }

    /// The recognizer for one language: SpeechTranscriber where Apple has its
    /// newer model (English), DictationTranscriber otherwise (Russian).
    enum Recognizer {
        case speech(Locale)
        case dictation(Locale)

        var locale: Locale {
            switch self {
            case .speech(let locale), .dictation(let locale): locale
            }
        }

        func makeModule(live: Bool) -> any SpeechModule {
            switch self {
            case .speech(let locale):
                return SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                         reportingOptions: live ? [.volatileResults] : [],
                                         attributeOptions: [.transcriptionConfidence, .audioTimeRange])
            case .dictation(let locale):
                // With punctuation: unpunctuated speech is hard to read and to select from.
                return DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                            reportingOptions: live ? [.volatileResults] : [],
                                            attributeOptions: [.transcriptionConfidence, .audioTimeRange])
            }
        }
    }

    /// One language's analyzer for this side of the call.
    private final class Lane {
        let language: String
        let analyzer: SpeechAnalyzer
        let format: AVAudioFormat
        let input: AsyncStream<AnalyzerInput>.Continuation
        var converter: AVAudioConverter?
        var task: Task<Void, Never>?
        /// Words the recognizer has settled on, and the ones it is still working out.
        var committed: [Word] = []
        var pending: [Word] = []

        init(language: String, analyzer: SpeechAnalyzer,
             format: AVAudioFormat, input: AsyncStream<AnalyzerInput>.Continuation) {
            self.language = language
            self.analyzer = analyzer
            self.format = format
            self.input = input
        }
    }

    /// A sentence the first recognizer finished, waiting for the language to be decided.
    private struct Sentence {
        var text: String
        var words: [Word]
        var start: Double
        var end: Double
        var arrived: Date
    }

    let speaker: CallSpeaker
    private let onUpdate: @Sendable (Update) -> Void
    private let lock = NSLock()
    /// The first lane (English, the quicker model) marks where sentences end;
    /// the others are compared with it over the same stretch of audio.
    private var lanes: [Lane] = []
    private var queue: [Sentence] = []
    /// Audio time up to which text has been shown.
    private var shownUpTo = 0.0
    private var lastVolatile = ""
    private var recheck: Task<Void, Never>?
    /// False once finishing: no more audio goes in, the last results still come out.
    private var accepting = true

    // Russian dictation settles its words only after a long pause, so a
    // talker's words would stay a draft for a minute: they are settled at
    // each short pause in the audio, or after a while of speech without one.
    /// Seconds of quiet audio until now.
    private var quiet = 0.0
    /// Seconds of audio given to the recognizers: their clock.
    private var heard = 0.0
    private var lastSettled = Date()
    /// The first lane has draft words it has not settled.
    private var hasDraft = false
    private var settling = false
    /// Quieter than this (RMS) is a pause; speech in a call is far louder.
    private static let quietLevel: Float = 0.008
    private static let pauseLength = 0.3
    /// After this long a draft is settled at any breath, however short.
    private static let longestDraft: TimeInterval = 8
    private static let breathLength = 0.12

    /// Below this, a sentence in the first language is probably another language.
    private static let doubtful = 0.6
    /// How long a sentence may wait for the other language's words.
    private static let patience: TimeInterval = 1.5

    init(speaker: CallSpeaker, onUpdate: @escaping @Sendable (Update) -> Void) {
        self.speaker = speaker
        self.onUpdate = onUpdate
    }

    // MARK: Languages

    /// DictationTranscriber works wherever dictation does, so speech is always there to try.
    static var isAvailable: Bool { true }

    /// The call languages Nimb listens for at once: English and Russian.
    static let callLanguageCodes = ["en", "ru"]

    /// The best recognizer this Mac has for each call language, or for the given ones.
    static func recognizers(_ codes: [String] = callLanguageCodes) async -> [Recognizer] {
        var found: [Recognizer] = []
        for code in codes {
            let preferred = Locale(identifier: code == "en" ? "en-US" : "ru-RU")
            if SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) {
                found.append(.speech(locale))
            } else if let locale = await DictationTranscriber.supportedLocale(equivalentTo: preferred) {
                found.append(.dictation(locale))
            }
        }
        return found
    }

    static func supportedLocales() async -> [Locale] {
        await recognizers().map(\.locale)
    }

    /// The languages' speech models, downloaded once when they are not on this Mac yet.
    static func prepare(_ codes: [String] = callLanguageCodes) async throws -> [Recognizer] {
        try await requestSpeechPermission()
        let found = await recognizers(codes)
        guard !found.isEmpty else {
            throw CallCaptureError(message: String(localized: "This language is not supported for transcription."))
        }
        for recognizer in found {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [recognizer.makeModule(live: false)]) {
                try await request.downloadAndInstall()
            }
        }
        return found
    }

    /// Asks once for Speech Recognition, so Nimb shows up in System Settings ›
    /// Privacy & Security › Speech Recognition. The speech stays on this Mac.
    static func requestSpeechPermission() async throws {
        let status: SFSpeechRecognizerAuthorizationStatus
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        } else {
            status = SFSpeechRecognizer.authorizationStatus()
        }
        if status == .denied || status == .restricted {
            throw CallCaptureError(message: String(localized: "Nimb may not use speech recognition. Allow it in System Settings › Privacy & Security › Speech Recognition."))
        }
    }

    // MARK: Running

    /// Listens in every given language at once and shows, sentence by
    /// sentence, the language its recognizer was surer of.
    /// `words` are names and terms the call is likely to use, from its topic:
    /// the recognizer favours them.
    func start(recognizers: [Recognizer], preferred: String?, words: [String] = []) async throws {
        var made: [Lane] = []
        var streams: [AsyncThrowingStream<Heard, Error>] = []
        for recognizer in recognizers {
            let locale = recognizer.locale
            let module = recognizer.makeModule(live: true)
            streams.append(Self.results(of: module))
            let analyzer = SpeechAnalyzer(modules: [module])
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
                throw CallCaptureError(message: String(localized: "Speech recognition has no audio format for this language."))
            }
            let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
            let lane = Lane(language: locale.language.languageCode?.identifier ?? locale.identifier,
                            analyzer: analyzer, format: format, input: continuation)
            if !words.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = words
                try? await analyzer.setContext(context)
            }
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: stream)
            made.append(lane)
        }
        lock.withLock {
            lanes = made
            volatileLanguage = preferred ?? ""
        }
        for (index, lane) in made.enumerated() {
            let results = streams[index]
            lane.task = Task.detached { [weak self] in
                do {
                    for try await result in results {
                        self?.received(result, lane: index)
                    }
                } catch {
                    // The analyzer was finished or cancelled.
                }
            }
        }
    }

    /// Either recognizer's results, as one kind of value.
    private static func results(of module: any SpeechModule) -> AsyncThrowingStream<Heard, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if let speech = module as? SpeechTranscriber {
                        for try await r in speech.results {
                            continuation.yield(Heard(text: r.text, isFinal: r.isFinal, range: r.range))
                        }
                    } else if let dictation = module as? DictationTranscriber {
                        for try await r in dictation.results {
                            continuation.yield(Heard(text: r.text, isFinal: r.isFinal, range: r.range))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func received(_ result: Heard, lane index: Int) {
        var updates: [Update] = []
        var finalizeThrough: CMTime?
        var others: [SpeechAnalyzer] = []
        lock.withLock {
            guard index < lanes.count else { return }
            let lane = lanes[index]
            let words = Self.words(in: result.text)
            if index == 0 {
                hasDraft = !result.isFinal && !words.isEmpty
                if result.isFinal { lastSettled = Date() }
            }
            if result.isFinal {
                lane.committed.removeAll { $0.end <= shownUpTo - 30 }
                lane.committed += words
                lane.pending = []
            } else {
                lane.pending = words
            }
            if index == 0, result.isFinal {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    let end = result.range.end.seconds.isFinite ? result.range.end.seconds : (words.last?.end ?? shownUpTo)
                    let start = words.first?.start ?? (result.range.start.seconds.isFinite ? result.range.start.seconds : shownUpTo)
                    queue.append(Sentence(text: text, words: words, start: start, end: end, arrived: Date()))
                    // Word timings come only with final results, and dictation
                    // finalizes on long pauses: have it settle the same stretch now.
                    finalizeThrough = result.range.end
                    others = lanes.dropFirst().map(\.analyzer)
                }
            }
            updates += decide(force: false)
            if let volatile = volatileText(), volatile != lastVolatile {
                lastVolatile = volatile
                updates.append(Update(speaker: speaker, text: volatile, isFinal: false, language: volatileLanguage))
            }
            scheduleRecheck()
        }
        for update in updates { onUpdate(update) }
        if let finalizeThrough, finalizeThrough.isNumeric {
            for analyzer in others {
                Task { try? await analyzer.finalize(through: finalizeThrough) }
            }
        }
    }

    private var volatileLanguage = ""

    /// Settles the queued sentences in order, each once the other languages
    /// have caught up with it (or it has waited long enough).
    private func decide(force: Bool) -> [Update] {
        var updates: [Update] = []
        while let sentence = queue.first {
            let ownConfidence = Self.confidence(sentence.words)
            // Wait for the other languages to reach the end of the sentence,
            // unless the first language is sure of it or it waited long enough.
            let waiting = !force && Date().timeIntervalSince(sentence.arrived) < Self.patience
                && lanes.dropFirst().contains { ($0.committed.last?.end ?? 0) < sentence.end - 0.3 }
            if waiting { break }
            queue.removeFirst()

            // Speech before the sentence that the first language missed altogether.
            if let gap = bestSpan(from: shownUpTo - 0.05, to: sentence.start - 0.1), gap.confidence >= Self.doubtful {
                updates.append(Update(speaker: speaker, text: gap.text, isFinal: true, language: gap.language))
            }
            if let other = bestSpan(from: sentence.start - 0.1, to: sentence.end), other.confidence > ownConfidence + 0.05 {
                updates.append(Update(speaker: speaker, text: other.text, isFinal: true, language: other.language))
            } else {
                updates.append(Update(speaker: speaker, text: sentence.text, isFinal: true, language: lanes[0].language))
            }
            shownUpTo = max(shownUpTo, sentence.end)
            if let language = updates.last?.language { volatileLanguage = language }
            lastVolatile = ""
        }
        return updates
    }

    /// The other languages' words that start between two audio times, from
    /// the language whose recognizer was surest of them.
    private func bestSpan(from start: Double, to end: Double) -> (language: String, text: String, confidence: Double)? {
        guard end > start else { return nil }
        var best: (language: String, text: String, confidence: Double)?
        for lane in lanes.dropFirst() {
            // Only settled words: drafts carry no word timings.
            let span = lane.committed.filter { $0.start >= start && $0.start < end }
            guard !span.isEmpty else { continue }
            let confidence = Self.confidence(span)
            if confidence > (best?.confidence ?? -1) {
                best = (lane.language, Self.join(span), confidence)
            }
        }
        return best
    }

    /// What is being said right now, in the language of the last settled
    /// sentence: drafts carry no confidence to compare.
    private func volatileText() -> String? {
        guard let lane = lanes.first(where: { $0.language == volatileLanguage }) ?? lanes.first else { return nil }
        volatileLanguage = lane.language
        let words = lane.committed.filter { $0.start >= shownUpTo - 0.05 } + lane.pending
        return words.isEmpty ? nil : Self.join(words)
    }

    /// Settles a sentence that waited long enough, even with no new results.
    private func scheduleRecheck() {
        guard !queue.isEmpty, recheck == nil else { return }
        recheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.patience + 0.1))
            guard let self else { return }
            let updates = self.lock.withLock { () -> [Update] in
                self.recheck = nil
                let updates = self.decide(force: true)
                self.scheduleRecheck()
                return updates
            }
            for update in updates { onUpdate(update) }
        }
    }

    private static func words(in text: AttributedString) -> [Word] {
        var words: [Word] = []
        for run in text.runs {
            let piece = String(text[run.range].characters)
            guard let range = run.audioTimeRange else {
                // Spaces and punctuation without a time belong to the word before.
                if !words.isEmpty { words[words.count - 1].text += piece }
                continue
            }
            words.append(Word(text: piece, start: range.start.seconds, end: range.end.seconds,
                              confidence: run.transcriptionConfidence ?? 0.5))
        }
        return words
    }

    private static func join(_ words: [Word]) -> String {
        words.map(\.text).joined()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The recognizer's confidence over the words, weighted by length.
    private static func confidence(_ words: [Word]) -> Double {
        var total = 0.0
        var weight = 0.0
        for word in words {
            let length = Double(max(1, word.text.count))
            total += word.confidence * length
            weight += length
        }
        return weight > 0 ? total / weight : 0
    }

    /// Called on the capture queue with each buffer of the side's audio.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return }
        settleAtPause(after: buffer)
        for lane in lanes {
            if buffer.format == lane.format {
                lane.input.yield(AnalyzerInput(buffer: buffer))
                continue
            }
            if lane.converter?.inputFormat != buffer.format {
                lane.converter = AVAudioConverter(from: buffer.format, to: lane.format)
            }
            guard let converter = lane.converter else { continue }
            let ratio = lane.format.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
            guard let output = AVAudioPCMBuffer(pcmFormat: lane.format, frameCapacity: capacity) else { continue }
            var given = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if given {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                given = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if status != .error, output.frameLength > 0 {
                lane.input.yield(AnalyzerInput(buffer: output))
            }
        }
    }

    /// Has the recognizers settle their drafts at a pause in the speech.
    /// Called with the lock held.
    private func settleAtPause(after buffer: AVAudioPCMBuffer) {
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        heard += seconds
        if Self.level(of: buffer) < Self.quietLevel { quiet += seconds } else { quiet = 0 }
        let long = Date().timeIntervalSince(lastSettled) > Self.longestDraft
        // Never in the middle of a sound: that would cut a word in two.
        guard hasDraft, !settling, quiet >= (long ? Self.breathLength : Self.pauseLength) else { return }
        settling = true
        lastSettled = Date()
        let analyzers = lanes.map(\.analyzer)
        // Through the middle of the pause, not up to now: audio after it may
        // already hold the start of the next word.
        let through = CMTime(seconds: heard - quiet / 2, preferredTimescale: 48_000)
        Task { [weak self] in
            for analyzer in analyzers { try? await analyzer.finalize(through: through) }
            self?.lock.withLock { self?.settling = false }
        }
    }

    /// The buffer's loudness: the RMS of its first channel.
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        if let data = buffer.floatChannelData?[0] {
            for i in 0..<count { sum += data[i] * data[i] }
        } else if let data = buffer.int16ChannelData?[0] {
            for i in 0..<count { let v = Float(data[i]) / 32768; sum += v * v }
        } else {
            return 1
        }
        return (sum / Float(count)).squareRoot()
    }

    /// Lets the last words through, then stops.
    func finish() async {
        let finishing = lock.withLock { () -> [Lane] in
            accepting = false
            return lanes
        }
        await withTaskGroup(of: Void.self) { group in
            for lane in finishing {
                group.addTask {
                    lane.input.finish()
                    try? await lane.analyzer.finalizeAndFinishThroughEndOfInput()
                    await lane.task?.value
                }
            }
        }
        let updates = lock.withLock { () -> [Update] in
            recheck?.cancel()
            recheck = nil
            var updates = decide(force: true)
            // Speech after the last finished sentence, heard only by another language.
            for lane in lanes.dropFirst() {
                let rest = lane.committed.filter { $0.start >= shownUpTo - 0.05 }
                if !rest.isEmpty, Self.confidence(rest) >= Self.doubtful {
                    updates.append(Update(speaker: speaker, text: Self.join(rest), isFinal: true, language: lane.language))
                    shownUpTo = rest.last?.end ?? shownUpTo
                }
            }
            lanes = []
            return updates
        }
        for update in updates { onUpdate(update) }
    }
}
