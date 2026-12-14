//
//  ChatDictation.swift
//  Nimb
//
//  Dictation for the chat: the microphone through Apple's on-device speech
//  recognition, English and Russian at once, as in the call assistant.
//

import AVFoundation
import Foundation

@MainActor
final class ChatDictation: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var isStarting = false
    /// Words heard but not settled yet.
    @Published private(set) var partial = ""
    @Published var error: String?

    /// Called with each finished piece of speech.
    var onText: ((String) -> Void)?

    private var engine: AVAudioEngine?
    private var transcriber: LiveTranscriber?

    func toggle() {
        if isListening || isStarting { stop() } else { start() }
    }

    func start() {
        guard !isListening, !isStarting else { return }
        error = nil
        isStarting = true
        Task { [weak self] in
            guard let self else { return }
            do {
                guard await AVAudioApplication.requestRecordPermission() else {
                    throw AIError(message: String(localized: "Nimb may not use the microphone. Allow it in System Settings › Privacy & Security › Microphone."))
                }
                let recognizers = try await LiveTranscriber.prepare()
                let transcriber = LiveTranscriber(speaker: .me) { [weak self] update in
                    Task { @MainActor in self?.received(update) }
                }
                try await transcriber.start(recognizers: recognizers, preferred: nil)
                guard isStarting else {
                    await transcriber.finish()
                    return
                }
                let engine = AVAudioEngine()
                let input = engine.inputNode
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate > 0 else {
                    throw AIError(message: String(localized: "No microphone found."))
                }
                input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
                    transcriber.append(buffer)
                }
                engine.prepare()
                try engine.start()
                self.engine = engine
                self.transcriber = transcriber
                isStarting = false
                isListening = true
            } catch {
                isStarting = false
                self.error = error.localizedDescription
            }
        }
    }

    func stop() {
        isStarting = false
        guard isListening else { return }
        isListening = false
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        let finishing = transcriber
        transcriber = nil
        Task {
            // The last words come in as the recognizer finishes.
            await finishing?.finish()
            partial = ""
        }
    }

    private func received(_ update: LiveTranscriber.Update) {
        if update.isFinal {
            partial = ""
            let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { onText?(text) }
        } else {
            partial = update.text
        }
    }
}
