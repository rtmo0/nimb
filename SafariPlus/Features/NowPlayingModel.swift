//
//  NowPlayingModel.swift
//  Safari+
//
//  What Music is playing, for the menu bar and the Features tab; polled only
//  while one of them is on screen. Music is never started just to ask.
//

import SafariPlusCore
import SwiftUI

@MainActor
final class NowPlayingModel: ObservableObject {
    static let shared = NowPlayingModel()

    struct Track: Equatable {
        var name: String
        var artist: String
        var isPlaying: Bool
        var position: Double?
        var duration: Double?
    }

    @Published private(set) var isRunning = false
    @Published private(set) var track: Track?
    @Published private(set) var error: String?

    private var watchers = 0
    private var pollTask: Task<Void, Never>?

    func appeared() {
        watchers += 1
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func disappeared() {
        watchers = max(0, watchers - 1)
        if watchers == 0 {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    func refresh() async {
        apply(await MusicControl.nowPlaying())
    }

    func perform(_ command: MusicControl.Command) {
        Task { apply(await MusicControl.perform(command)) }
    }

    func openMusic() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: MusicControl.bundleIdentifier) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func apply(_ result: [String: Any]) {
        isRunning = result["running"] as? Bool ?? false
        error = result["ok"] as? Bool == false ? result["error"] as? String : nil
        guard isRunning, let name = result["name"] as? String else {
            track = nil
            return
        }
        track = Track(name: name, artist: result["artist"] as? String ?? "",
                      isPlaying: result["state"] as? String == "playing",
                      position: result["position"] as? Double, duration: result["duration"] as? Double)
    }
}

/// A compact player: the track and the three buttons.
struct NowPlayingView: View {
    @ObservedObject var model: NowPlayingModel = .shared

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "music.note")
                .font(.title3)
                .foregroundStyle(.pink)
                .frame(width: 28, height: 28)
                .background(Color.pink.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 1) {
                if let track = model.track {
                    Text(track.name).lineLimit(1)
                    Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if model.isRunning {
                    Text("Nothing is playing").foregroundStyle(.secondary)
                } else {
                    Button("Open Music") { model.openMusic() }
                        .buttonStyle(.link)
                }
            }
            Spacer(minLength: 4)
            if model.track != nil {
                HStack(spacing: 2) {
                    playerButton("backward.fill", .previous)
                    playerButton(model.track?.isPlaying == true ? "pause.fill" : "play.fill", .playpause)
                    playerButton("forward.fill", .next)
                }
            }
        }
        .onAppear { model.appeared() }
        .onDisappear { model.disappeared() }
    }

    private func playerButton(_ symbol: String, _ command: MusicControl.Command) -> some View {
        Button { model.perform(command) } label: {
            Image(systemName: symbol).frame(width: 24, height: 22)
        }
        .buttonStyle(.borderless)
    }
}
