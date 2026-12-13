//
//  main.swift
//  MediaService
//
//  An unsandboxed XPC service inside Safari+.app. It runs yt-dlp and ffmpeg,
//  which the sandboxed app cannot launch, and talks to the Music app.
//

import Foundation
import SafariPlusCore

final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
    // One exported object for every connection, so the queue outlives reconnects.
    private let service = MediaService()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: MediaServiceProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}

let delegate = ServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
