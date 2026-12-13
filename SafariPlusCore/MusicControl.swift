//
//  MusicControl.swift
//  SafariPlusCore
//
//  The popup's Music mini-player: reads what Music is playing and sends it
//  play/pause, next and previous. Runs in the Safari extension, whose sandbox
//  allows Apple Events to Music only.
//

import AppKit
import Foundation

public enum MusicControl {
    public static let bundleIdentifier = "com.apple.Music"

    public enum Command: String, Sendable {
        case playpause
        case next = "next track"
        case previous = "back track"

        public init?(name: String) {
            switch name {
            case "playpause": self = .playpause
            case "next": self = .next
            case "previous": self = .previous
            default: return nil
            }
        }
    }

    public static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    /// Music's current track, or `["running": false]` without starting Music.
    public static func nowPlaying() async -> [String: Any] {
        guard isRunning else { return ["ok": true, "running": false] }
        let script = """
        tell application "Music"
            set playerState to player state as text
            if playerState is "stopped" then return playerState
            try
                set t to current track
                return playerState & tab & (name of t) & tab & (artist of t) & tab & (album of t) & tab & (player position as text) & tab & (duration of t as text)
            on error
                return playerState
            end try
        end tell
        """
        switch await run(script) {
        case .failure(let message):
            return ["ok": false, "running": true, "error": message]
        case .success(let output):
            let fields = output.components(separatedBy: "\t")
            var result: [String: Any] = ["ok": true, "running": true, "state": fields[0]]
            if fields.count >= 6 {
                result["name"] = fields[1]
                result["artist"] = fields[2]
                result["album"] = fields[3]
                // AppleScript writes reals with the locale's decimal comma.
                result["position"] = Double(fields[4].replacingOccurrences(of: ",", with: "."))
                result["duration"] = Double(fields[5].replacingOccurrences(of: ",", with: "."))
            }
            return result
        }
    }

    public static func perform(_ command: Command) async -> [String: Any] {
        switch await run("tell application \"Music\" to \(command.rawValue)") {
        case .success: return await nowPlaying()
        case .failure(let message): return ["ok": false, "error": message]
        }
    }

    /// Opens an Apple Music link in the Music app rather than in Safari.
    public static func open(_ link: String) async -> Bool {
        guard let url = URL(string: link), url.scheme == "https",
              url.host == "music.apple.com" || url.host == "itunes.apple.com",
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    private enum ScriptResult {
        case success(String)
        case failure(String)
    }

    /// NSAppleScript belongs on the main thread.
    private static func run(_ source: String) async -> ScriptResult {
        await MainActor.run {
            var error: NSDictionary?
            guard let script = NSAppleScript(source: source) else { return .failure("Invalid script.") }
            let output = script.executeAndReturnError(&error)
            if let error {
                let number = error[NSAppleScript.errorNumber] as? Int ?? 0
                if number == -1743 {
                    return .failure("Allow Safari+ to control Music in System Settings › Privacy & Security › Automation.")
                }
                return .failure(error[NSAppleScript.errorMessage] as? String ?? "Music did not respond.")
            }
            return .success(output.stringValue ?? "")
        }
    }
}
