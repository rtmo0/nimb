//
//  MediaSettingsPane.swift
//  Safari+
//

import SafariPlusCore
import SwiftUI

struct MediaSettingsPane: View {
    @ObservedObject var manager = MediaDownloadManager.shared
    @AppStorage(MediaSettings.audioFormatKey) private var audioFormat = MediaAudioFormat.m4a.rawValue
    @AppStorage(MediaSettings.videoQualityKey) private var videoQuality = MediaVideoQuality.p1080.rawValue
    @AppStorage(MediaSettings.addToMusicKey) private var addToMusic = true
    @AppStorage(MediaSettings.playlistKey) private var playlist = "Safari+"
    @AppStorage(MediaSettings.notifyKey) private var notify = true
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        SettingsPaneLayout {
            SettingsRow("Audio format") {
                Picker("Audio format", selection: $audioFormat) {
                    Text("M4A (AAC, original quality)").tag(MediaAudioFormat.m4a.rawValue)
                    Text("MP3 (converted)").tag(MediaAudioFormat.mp3.rawValue)
                }
                .labelsHidden()
                .fixedSize()
                SettingsNote("M4A keeps the sound exactly as the site streams it. MP3 is converted at the highest quality.")
            }

            SettingsRow("Music") {
                SettingsCheckbox(title: "Add audio to the Music library", isOn: $addToMusic)
                HStack(spacing: 6) {
                    Text("Playlist:")
                    TextField("None", text: $playlist)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 180)
                }
                .disabled(!addToMusic)
                SettingsNote("The first time, macOS asks to let Safari+ control Music. Without it, tracks still reach the library, but not the playlist.")
            }

            SettingsDivider()

            SettingsRow("Video quality") {
                Picker("Video quality", selection: $videoQuality) {
                    Text("Best Available").tag(MediaVideoQuality.best.rawValue)
                    Text(verbatim: "4K (2160p)").tag(MediaVideoQuality.p2160.rawValue)
                    Text(verbatim: "1080p").tag(MediaVideoQuality.p1080.rawValue)
                    Text(verbatim: "720p").tag(MediaVideoQuality.p720.rawValue)
                }
                .labelsHidden()
                .fixedSize()
                SettingsNote("Videos are saved as MP4, with H.264 preferred so QuickTime and Photos open them.")
            }

            SettingsRow("Folders") {
                Text(verbatim: "~/Music/Safari+ · ~/Movies/Safari+")
                    .textSelection(.enabled)
                SettingsCheckbox(title: "Notify when a download finishes", isOn: $notify)
            }

            SettingsDivider()

            SettingsRow("Download tools") {
                ToolsStatusLabel(tools: manager.tools, isUpdating: manager.isUpdatingTools || manager.tools.isUpdating)
                HStack(spacing: 8) {
                    Button("Update Tools") { manager.updateTools() }
                        .disabled(manager.isUpdatingTools || manager.tools.isUpdating)
                    Button("Show Downloads") { openWindow(id: DownloadsWindow.id) }
                }
                SettingsNote("yt-dlp, ffmpeg and deno are downloaded from their official releases and checked against published checksums. yt-dlp updates itself once a day. DRM-protected streams cannot be saved.")
            }
        }
        .onAppear { manager.viewAppeared() }
        .onDisappear { manager.viewDisappeared() }
    }
}

enum DownloadsWindow {
    static let id = "downloads"
}
