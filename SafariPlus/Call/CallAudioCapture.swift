//
//  CallAudioCapture.swift
//  Safari+
//
//  Captures a call's audio with ScreenCaptureKit: what the other side says
//  (the sound of Safari or of the whole Mac) and what the user says (the
//  microphone), as two separate sources so each gets its own transcript.
//  macOS shows its recording indicator in the menu bar the whole time.
//

import AVFoundation
import CoreMedia
import ScreenCaptureKit

enum CallSpeaker: String, Codable, Sendable {
    case them
    case me
}

enum CallAudioSource: Hashable, Identifiable {
    /// One app's sound, for example Safari during a Meet or Zoom web call.
    case app(bundleID: String, name: String)
    /// Everything the Mac plays except Safari+ itself.
    case system

    var id: String {
        switch self {
        case .app(let bundleID, _): bundleID
        case .system: "system"
        }
    }

    var title: String {
        switch self {
        case .app(_, let name): name
        case .system: String(localized: "All Mac Sound")
        }
    }

    static let safari = CallAudioSource.app(bundleID: "com.apple.Safari", name: "Safari")
}

struct CallCaptureError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

final class CallAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "com.rtmo0.SafariPlus.call-audio")
    private let onBuffer: @Sendable (CallSpeaker, AVAudioPCMBuffer) -> Void
    private let onStop: @Sendable (Error?) -> Void

    init(onBuffer: @escaping @Sendable (CallSpeaker, AVAudioPCMBuffer) -> Void,
         onStop: @escaping @Sendable (Error?) -> Void) {
        self.onBuffer = onBuffer
        self.onStop = onStop
    }

    /// Apps that are running now, for the source picker.
    static func runningApps() async -> [CallAudioSource] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return [] }
        let own = Bundle.main.bundleIdentifier
        return content.applications
            .filter { !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier != own && !$0.applicationName.isEmpty }
            .filter { NSRunningApplication(processIdentifier: $0.processID)?.activationPolicy == .regular }
            .map { CallAudioSource.app(bundleID: $0.bundleIdentifier, name: $0.applicationName) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func start(source: CallAudioSource, includeMicrophone: Bool) async throws {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw CallCaptureError(message: String(localized: "Allow Safari+ in System Settings › Privacy & Security › Screen & System Audio Recording, then try again."))
        }
        guard let display = content.displays.first else { throw CallCaptureError(message: "No display.") }

        let filter: SCContentFilter
        switch source {
        case .app(let bundleID, let name):
            guard let app = content.applications.first(where: { $0.bundleIdentifier == bundleID }) else {
                throw CallCaptureError(message: String(localized: "\(name) is not running."))
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        case .system:
            let own = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        }

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.captureMicrophone = includeMicrophone
        configuration.sampleRate = 48_000
        configuration.channelCount = 1
        // Audio is all we need; keep the video side as small and rare as allowed.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        if includeMicrophone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        }
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let speaker: CallSpeaker
        switch type {
        case .audio: speaker = .them
        case .microphone: speaker = .me
        default: return
        }
        guard sampleBuffer.isValid, let buffer = Self.pcmBuffer(from: sampleBuffer) else { return }
        onBuffer(speaker, buffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        onStop(error)
    }

    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sampleBuffer.formatDescription else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList
        )
        return status == noErr ? buffer : nil
    }
}
