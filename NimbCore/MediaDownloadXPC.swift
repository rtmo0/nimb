//
//  MediaDownloadXPC.swift
//  NimbCore
//
//  The interface between the app and MediaService, the unsandboxed XPC
//  service that downloads audio and video with yt-dlp and adds tracks to
//  Music. Payloads cross the connection as JSON so the models stay plain
//  Codable structs.
//

import Foundation

public enum MediaServiceName {
    public static let value = "com.rtmo0.Nimb.MediaService"
}

@objc public protocol MediaServiceProtocol {
    /// Queues a download. `request` is a JSON `MediaDownloadRequest`; replies with the job id.
    func enqueue(_ request: Data, reply: @escaping (String) -> Void)
    /// Replies with a JSON `MediaServiceSnapshot`.
    func snapshot(_ reply: @escaping (Data) -> Void)
    func cancel(_ jobID: String)
    func retry(_ jobID: String)
    func remove(_ jobID: String)
    func clearFinished()
    func reveal(_ jobID: String)
    /// Downloads or refreshes yt-dlp, ffmpeg, ffprobe and deno.
    func updateTools(_ reply: @escaping (String?) -> Void)

    // MARK: AI by subscription (see AISubscriptionXPC.swift)

    /// Replies with JSON `[AIAccountStatus]`, one per program.
    func aiStatus(_ reply: @escaping (Data) -> Void)
    /// Signs the program in through the browser (OAuth); replies with an error, or nil.
    func aiSignIn(_ program: String, reply: @escaping (String?) -> Void)
    func aiSignOut(_ program: String, reply: @escaping (String?) -> Void)
    /// Replies with JSON `[AIModelInfo]`.
    func aiModels(_ program: String, reply: @escaping (Data) -> Void)
    /// Starts an answer for a JSON `AISubscriptionRequest`; replies with its id.
    func aiStart(_ request: Data, reply: @escaping (String) -> Void)
    /// Replies with a JSON `AIStreamChunk`: the text since the last poll.
    func aiPoll(_ id: String, reply: @escaping (Data) -> Void)
    func aiCancel(_ id: String)

    // Video transcripts (yt-dlp reads the captions)

    /// Replies with a JSON `VideoTranscript`.
    func videoTranscript(_ pageURL: String, reply: @escaping (Data) -> Void)
}

/// A video's captions as plain text, with a time mark at each paragraph.
public struct VideoTranscript: Codable, Sendable, Equatable {
    public var title: String
    public var description: String
    /// Language code of the captions used, such as "en" or "ru".
    public var language: String
    /// True when the captions were made by speech recognition, not by a person.
    public var automatic: Bool
    public var text: String
    public var error: String?

    public init(title: String = "", description: String = "", language: String = "", automatic: Bool = false, text: String = "", error: String? = nil) {
        self.title = title
        self.description = description
        self.language = language
        self.automatic = automatic
        self.text = text
        self.error = error
    }

    /// YouTube watch, shorts, live and youtu.be addresses.
    public static func isVideoPage(_ string: String) -> Bool {
        guard let url = URL(string: string), let host = url.host?.lowercased() else { return false }
        if host == "youtu.be" { return url.path.count > 1 }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { return false }
        if url.path == "/watch" { return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "v" } == true }
        return url.path.hasPrefix("/shorts/") || url.path.hasPrefix("/live/")
    }
}

@frozen public enum MediaKind: String, Codable, Sendable, CaseIterable {
    case audio
    case video
}

@frozen public enum MediaAudioFormat: String, Codable, Sendable, CaseIterable {
    /// AAC in M4A. YouTube serves it directly, so it is not re-encoded.
    case m4a
    case mp3
}

@frozen public enum MediaVideoQuality: String, Codable, Sendable, CaseIterable {
    case best
    case p2160
    case p1080
    case p720

    public var maxHeight: Int? {
        switch self {
        case .best: nil
        case .p2160: 2160
        case .p1080: 1080
        case .p720: 720
        }
    }
}

public struct MediaDownloadRequest: Codable, Sendable {
    public var url: String
    public var kind: MediaKind
    public var audioFormat: MediaAudioFormat
    public var videoQuality: MediaVideoQuality
    public var addToMusic: Bool
    public var playlist: String
    /// Folder for the finished files; nil means ~/Music/Nimb or ~/Movies/Nimb.
    public var outputFolder: String?

    public init(
        url: String,
        kind: MediaKind,
        audioFormat: MediaAudioFormat = .m4a,
        videoQuality: MediaVideoQuality = .p1080,
        addToMusic: Bool = true,
        playlist: String = "Nimb",
        outputFolder: String? = nil
    ) {
        self.url = url
        self.kind = kind
        self.audioFormat = audioFormat
        self.videoQuality = videoQuality
        self.addToMusic = addToMusic
        self.playlist = playlist
        self.outputFolder = outputFolder
    }
}

@frozen public enum MediaJobState: String, Codable, Sendable {
    case queued
    case preparingTools
    case downloading
    case converting
    case addingToMusic
    case finished
    case failed
    case cancelled

    public var isActive: Bool {
        switch self {
        case .queued, .preparingTools, .downloading, .converting, .addingToMusic: true
        case .finished, .failed, .cancelled: false
        }
    }
}

public struct MediaJob: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var request: MediaDownloadRequest
    public var title: String?
    public var state: MediaJobState
    /// 0...1 while downloading; nil when unknown.
    public var progress: Double?
    public var speedBytesPerSecond: Double?
    public var outputPath: String?
    public var addedToMusic: Bool
    public var error: String?
    public var createdAt: Date
    public var finishedAt: Date?

    public init(id: String = UUID().uuidString, request: MediaDownloadRequest) {
        self.id = id
        self.request = request
        state = .queued
        addedToMusic = false
        createdAt = Date()
    }

    public static func == (lhs: MediaJob, rhs: MediaJob) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.state == rhs.state
            && lhs.progress == rhs.progress && lhs.speedBytesPerSecond == rhs.speedBytesPerSecond
            && lhs.outputPath == rhs.outputPath && lhs.addedToMusic == rhs.addedToMusic
            && lhs.error == rhs.error && lhs.finishedAt == rhs.finishedAt
    }
}

public struct MediaToolsStatus: Codable, Sendable, Equatable {
    public var ytDlpVersion: String?
    public var ffmpegInstalled: Bool
    public var denoInstalled: Bool
    public var isUpdating: Bool
    public var lastError: String?
    public var lastUpdated: Date?

    public init(ytDlpVersion: String? = nil, ffmpegInstalled: Bool = false, denoInstalled: Bool = false,
                isUpdating: Bool = false, lastError: String? = nil, lastUpdated: Date? = nil) {
        self.ytDlpVersion = ytDlpVersion
        self.ffmpegInstalled = ffmpegInstalled
        self.denoInstalled = denoInstalled
        self.isUpdating = isUpdating
        self.lastError = lastError
        self.lastUpdated = lastUpdated
    }

    public var isReady: Bool { ytDlpVersion != nil && ffmpegInstalled && denoInstalled }
}

public struct MediaServiceSnapshot: Codable, Sendable, Equatable {
    public var jobs: [MediaJob]
    public var tools: MediaToolsStatus

    public init(jobs: [MediaJob], tools: MediaToolsStatus) {
        self.jobs = jobs
        self.tools = tools
    }
}

/// The link the extension opens to hand a page to the app:
/// `nimb://media-download?url=<page>&kind=audio|video`.
public enum MediaDownloadLink {
    public static let host = "media-download"
    public static let cancelHost = "media-cancel"

    /// `format` is an audio format (m4a, mp3) or a video quality (best, p2160, p1080, p720);
    /// nil keeps the one in Settings › Media.
    public static func url(for pageURL: String, kind: MediaKind, format: String? = nil) -> URL? {
        var components = URLComponents()
        components.scheme = "nimb"
        components.host = host
        components.queryItems = [
            URLQueryItem(name: "url", value: pageURL),
            URLQueryItem(name: "kind", value: kind.rawValue),
        ]
        if let format, !format.isEmpty { components.queryItems?.append(URLQueryItem(name: "format", value: format)) }
        return components.url
    }

    public static func parse(_ url: URL) -> (pageURL: String, kind: MediaKind, format: String?)? {
        guard url.scheme?.lowercased() == "nimb", url.host == host,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let page = items.first(where: { $0.name == "url" })?.value,
              isDownloadablePage(page) else { return nil }
        let kind = items.first(where: { $0.name == "kind" })?.value.flatMap(MediaKind.init(rawValue:)) ?? .audio
        return (page, kind, items.first(where: { $0.name == "format" })?.value)
    }

    /// A link that stops a download, by its job id.
    public static func cancelURL(jobID: String) -> URL? {
        var components = URLComponents()
        components.scheme = "nimb"
        components.host = cancelHost
        components.queryItems = [URLQueryItem(name: "id", value: jobID)]
        return components.url
    }

    public static func parseCancel(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "nimb", url.host == cancelHost else { return nil }
        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
        return id?.isEmpty == false ? id : nil
    }

    public static func isDownloadablePage(_ string: String) -> Bool {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return false }
        return true
    }
}
