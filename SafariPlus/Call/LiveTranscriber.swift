//
//  LiveTranscriber.swift
//  Safari+
//
//  Speech to text on this Mac with Apple's SpeechAnalyzer: nothing of the
//  call's audio leaves the Mac. One transcriber per side of the call.
//

import AVFoundation
import Speech

final class LiveTranscriber: @unchecked Sendable {
    /// A piece of text: volatile ones are replaced by the next result, final ones stay.
    struct Update: Sendable {
        var speaker: CallSpeaker
        var text: String
        var isFinal: Bool
    }

    let speaker: CallSpeaker
    private let onUpdate: @Sendable (Update) -> Void
    private let lock = NSLock()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var resultsTask: Task<Void, Never>?

    init(speaker: CallSpeaker, onUpdate: @escaping @Sendable (Update) -> Void) {
        self.speaker = speaker
        self.onUpdate = onUpdate
    }

    // MARK: Languages

    static var isAvailable: Bool { SpeechTranscriber.isAvailable }

    /// The call languages Safari+ offers: English and Russian, one locale each.
    static let callLanguageCodes = ["en", "ru"]

    static func supportedLocales() async -> [Locale] {
        let supported = await SpeechTranscriber.supportedLocales
        return callLanguageCodes.compactMap { code in
            let matches = supported.filter { $0.language.languageCode?.identifier == code }
            let preferred = code == "en" ? "en-US" : "ru-RU"
            return matches.first { $0.identifier(.bcp47) == preferred } ?? matches.first
        }
    }

    /// The language's speech model, downloaded once when it is not on this Mac yet.
    static func prepare(_ locale: Locale) async throws -> Locale {
        guard isAvailable else {
            throw CallCaptureError(message: String(localized: "Speech recognition is not available on this Mac."))
        }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw CallCaptureError(message: String(localized: "This language is not supported for transcription."))
        }
        let module = SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        return supported
    }

    // MARK: Running

    func start(locale: Locale) async throws {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults], attributeOptions: [])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw CallCaptureError(message: String(localized: "Speech recognition has no audio format for this language."))
        }
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        lock.withLock {
            self.analyzer = analyzer
            self.format = format
            self.input = continuation
        }
        let speaker = speaker
        let onUpdate = onUpdate
        resultsTask = Task.detached {
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    onUpdate(Update(speaker: speaker, text: text, isFinal: result.isFinal))
                }
            } catch {
                // The analyzer was finished or cancelled.
            }
        }
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: stream)
    }

    /// Called on the capture queue with each buffer of the side's audio.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let input, let format else { return }
        if buffer.format == format {
            input.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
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
            input.yield(AnalyzerInput(buffer: output))
        }
    }

    /// Lets the last words through, then stops.
    func finish() async {
        let (analyzer, input) = lock.withLock { () -> (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?) in
            defer {
                self.input = nil
                self.analyzer = nil
            }
            return (self.analyzer, self.input)
        }
        input?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
        resultsTask = nil
    }
}
