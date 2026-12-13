//
//  VideoTranscriber.swift
//  MediaService
//
//  Reads a video's captions with yt-dlp: the info JSON names every caption
//  track, the best one is fetched as json3 (or WebVTT) and turned into plain
//  text with a time mark at each paragraph.
//

import Foundation
import SafariPlusCore

enum VideoTranscriber {
    static func transcript(for pageURL: String) async -> VideoTranscript {
        guard VideoTranscript.isVideoPage(pageURL) else {
            return VideoTranscript(error: "Not a video page.")
        }
        do {
            try await MediaTools.shared.ensureReady()
        } catch {
            return VideoTranscript(error: error.localizedDescription)
        }
        let ytDlp = await MediaTools.shared.ytDlp
        let environment = await MediaTools.shared.environment()
        let result: ProcessRunner.Result
        do {
            result = try await ProcessRunner.run(
                ytDlp, arguments: ["--no-playlist", "--skip-download", "--no-warnings", "-J", "--", pageURL],
                environment: environment)
        } catch {
            return VideoTranscript(error: error.localizedDescription)
        }
        guard result.status == 0,
              let data = result.stdout.data(using: .utf8),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let line = result.stderr.split(separator: "\n").last { $0.contains("ERROR") }
            return VideoTranscript(error: line.map(String.init) ?? "yt-dlp could not read the video.")
        }
        var transcript = VideoTranscript(
            title: info["title"] as? String ?? "",
            description: String((info["description"] as? String ?? "").prefix(5_000)))
        guard let track = pickTrack(info) else {
            transcript.error = "This video has no captions."
            return transcript
        }
        transcript.language = track.language
        transcript.automatic = track.automatic
        do {
            let (body, _) = try await URLSession.shared.data(from: track.url)
            let text = track.isJSON3 ? textFromJSON3(body) : textFromVTT(String(decoding: body, as: UTF8.self))
            if text.isEmpty {
                transcript.error = "YouTube sent empty captions."
            } else {
                transcript.text = text
            }
        } catch {
            transcript.error = error.localizedDescription
        }
        return transcript
    }

    // MARK: Choosing a track

    private struct Track {
        var language: String
        var automatic: Bool
        var url: URL
        var isJSON3: Bool
    }

    /// People's captions in the video's language, then any people's captions,
    /// then speech-recognition captions in the original language, then English.
    private static func pickTrack(_ info: [String: Any]) -> Track? {
        let spoken = (info["language"] as? String)?.lowercased() ?? ""
        let manual = (info["subtitles"] as? [String: Any] ?? [:]).filter { $0.key != "live_chat" }
        let automatic = info["automatic_captions"] as? [String: Any] ?? [:]
        func base(_ code: String) -> String { String(code.lowercased().split(separator: "-").first ?? "") }

        var choices: [(String, Bool)] = []
        if !spoken.isEmpty {
            choices += manual.keys.filter { base($0) == base(spoken) }.sorted().map { ($0, false) }
        }
        choices += manual.keys.sorted().map { ($0, false) }
        choices += automatic.keys.filter { $0.hasSuffix("-orig") }.sorted().map { ($0, true) }
        if !spoken.isEmpty, automatic[spoken] != nil { choices.append((spoken, true)) }
        if automatic["en"] != nil { choices.append(("en", true)) }

        for (code, isAutomatic) in choices {
            let formats = (isAutomatic ? automatic[code] : manual[code]) as? [[String: Any]] ?? []
            let json3 = formats.first { $0["ext"] as? String == "json3" }
            let vtt = formats.first { $0["ext"] as? String == "vtt" }
            guard let chosen = json3 ?? vtt,
                  let link = chosen["url"] as? String, let url = URL(string: link) else { continue }
            let language = code.hasSuffix("-orig") ? String(code.dropLast(5)) : code
            return Track(language: language, automatic: isAutomatic, url: url, isJSON3: json3 != nil)
        }
        return nil
    }

    // MARK: Turning captions into text

    /// A new paragraph, with its time, after a pause or about every 40 seconds.
    private static func paragraphs(_ cues: [(start: Double, text: String)]) -> String {
        var output: [String] = []
        var current = ""
        var paragraphStart = -1.0
        var lastStart = 0.0
        for cue in cues {
            let text = cue.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            // A pause after at least 15 seconds of speech also starts a paragraph.
            let pause = cue.start - lastStart > 4 && cue.start - paragraphStart > 15
            if paragraphStart < 0 || cue.start - paragraphStart > 40 || pause {
                if !current.isEmpty { output.append(current) }
                current = "[\(timestamp(cue.start))] "
                paragraphStart = cue.start
            } else if !current.hasSuffix(" ") {
                current += " "
            }
            current += text
            lastStart = cue.start
        }
        if !current.isEmpty { output.append(current) }
        return output.joined(separator: "\n")
    }

    private static func timestamp(_ seconds: Double) -> String {
        let total = Int(seconds)
        let (h, m, s) = (total / 3600, total % 3600 / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func textFromJSON3(_ data: Data) -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = root["events"] as? [[String: Any]] else { return "" }
        var cues: [(Double, String)] = []
        for event in events {
            guard let segments = event["segs"] as? [[String: Any]] else { continue }
            let text = segments.compactMap { $0["utf8"] as? String }.joined()
            // Speech-recognition captions repeat a lone newline between lines.
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let start = (event["tStartMs"] as? Double ?? Double(event["tStartMs"] as? Int ?? 0)) / 1000
            cues.append((start, text))
        }
        return paragraphs(cues)
    }

    static func textFromVTT(_ text: String) -> String {
        var cues: [(Double, String)] = []
        var start: Double?
        var lines: [String] = []
        var previous = ""
        func flush() {
            guard let start else { return }
            let joined = lines.joined(separator: " ")
            // Rolling captions repeat the previous line; keep the new words only.
            if !joined.isEmpty && joined != previous {
                var fresh = joined
                if !previous.isEmpty, joined.hasPrefix(previous) {
                    fresh = String(joined.dropFirst(previous.count)).trimmingCharacters(in: .whitespaces)
                }
                if !fresh.isEmpty { cues.append((start, fresh)) }
                previous = joined
            }
            lines = []
        }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.contains("-->") {
                flush()
                start = seconds(String(line.split(separator: " ").first ?? ""))
            } else if line.isEmpty || line == "WEBVTT" || line.hasPrefix("Kind:") || line.hasPrefix("Language:") {
                continue
            } else if start != nil {
                let plain = line.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                if !plain.isEmpty && !lines.contains(plain) { lines.append(plain) }
            }
        }
        flush()
        return paragraphs(cues)
    }

    private static func seconds(_ stamp: String) -> Double? {
        let parts = stamp.split(separator: ":").map { Double($0.replacingOccurrences(of: ",", with: ".")) ?? 0 }
        guard !parts.isEmpty else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }
}
