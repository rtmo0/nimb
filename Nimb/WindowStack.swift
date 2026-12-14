//
//  WindowStack.swift
//  Nimb
//
//  Nimb's small windows line up in one column at the right of the screen,
//  under the menu bar, where the widgets and Notification Center come out:
//  always in the same order (Settings, Downloads, Chat, Call Assistant), all
//  the same size, sharing the screen's height. A window slides in from the
//  right edge and back out when closed; the others slide into its room.
//

import AppKit

@MainActor
final class WindowStack {
    static let shared = WindowStack()

    /// As wide as the widgets and Notification Center column.
    static let width: CGFloat = 360
    private static let margin: CGFloat = 10
    private static let gap: CGFloat = 10
    private static let duration: TimeInterval = 0.28

    /// Panels Nimb makes itself carry this identifier prefix.
    static let identifierPrefix = "nimb.stack."

    private var windows: [NSWindow] = []
    private var targets: [ObjectIdentifier: NSRect] = [:]
    private var observers: [ObjectIdentifier: [NSObjectProtocol]] = [:]
    private var isApplying = false
    private var started = false
    private let closer = Closer()

    /// Watches for Settings and Downloads, which SwiftUI opens on its own.
    func start() {
        guard !started else { return }
        started = true
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated {
                    let stack = WindowStack.shared
                    if Self.belongs(window), !stack.windows.contains(window) { stack.add(window) }
                }
            }
        }
    }

    static func belongs(_ window: NSWindow) -> Bool {
        guard let id = window.identifier?.rawValue else { return false }
        return id.hasPrefix(identifierPrefix) || id.contains("Settings") || id.hasPrefix(DownloadsWindow.id)
    }

    /// Where a window goes in the column, top first.
    private static func rank(_ window: NSWindow) -> Int {
        let id = window.identifier?.rawValue ?? ""
        if id.contains("Settings") { return 0 }
        if id.hasPrefix(DownloadsWindow.id) { return 1 }
        if id == identifierPrefix + "chat" { return 2 }
        if id == identifierPrefix + "call" { return 3 }
        return 4
    }

    /// Puts a window into the column; call before showing it so it slides in.
    func add(_ window: NSWindow) {
        if windows.contains(window) {
            animate()
            return
        }
        windows.append(window)
        windows.sort { Self.rank($0) < Self.rank($1) }
        window.animationBehavior = .none
        window.minSize = NSSize(width: 300, height: 200)
        if let close = window.standardWindowButton(.closeButton) {
            close.target = closer
            close.action = #selector(Closer.close(_:))
        }
        let id = ObjectIdentifier(window)
        let center = NotificationCenter.default
        observers[id] = [
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { WindowStack.shared.remove(window) } }
            },
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { WindowStack.shared.remove(window) } }
            },
            // SwiftUI sizes Settings to its content; the column keeps it in its place.
            center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { WindowStack.shared.keepInPlace(window) } }
            },
        ]
        computeTargets()
        // The new window waits just past the screen's right edge, then slides in.
        if let target = targets[id] {
            isApplying = true
            window.alphaValue = 0
            window.setFrame(target.offsetBy(dx: target.width + Self.margin * 2, dy: 0), display: false)
            isApplying = false
        }
        DispatchQueue.main.async { self.animate() }
    }

    func remove(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard windows.contains(window) else { return }
        observers.removeValue(forKey: id)?.forEach(NotificationCenter.default.removeObserver)
        targets.removeValue(forKey: id)
        windows.removeAll { $0 === window }
        computeTargets()
        animate()
    }

    /// The close button: the window slides out to the right, the rest move into its room.
    func slideOut(_ window: NSWindow) {
        remove(window)
        let gone = window.frame.offsetBy(dx: window.frame.width + Self.margin * 2, dy: 0)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().setFrame(gone, display: true)
            window.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated {
                window.close()
                window.alphaValue = 1
            }
        }
    }

    private func keepInPlace(_ window: NSWindow) {
        guard !isApplying, !window.inLiveResize, let target = targets[ObjectIdentifier(window)],
              window.frame.integral != target.integral else { return }
        DispatchQueue.main.async { [weak window] in
            guard let window, !self.isApplying, self.windows.contains(window) else { return }
            self.isApplying = true
            window.setFrame(target, display: true)
            self.isApplying = false
        }
    }

    /// Each window's place: the column's width, the screen's height shared evenly.
    private func computeTargets() {
        guard !windows.isEmpty,
              let screen = (NSScreen.main ?? windows.first?.screen)?.visibleFrame else { return }
        let count = CGFloat(windows.count)
        let height = floor((screen.height - Self.margin * 2 - Self.gap * (count - 1)) / count)
        let width = min(Self.width, screen.width - Self.margin * 2)
        var top = screen.maxY - Self.margin
        for window in windows {
            targets[ObjectIdentifier(window)] = NSRect(x: screen.maxX - Self.margin - width, y: top - height, width: width, height: height)
            top -= height + Self.gap
        }
    }

    private func animate() {
        computeTargets()
        isApplying = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            for window in windows {
                guard let frame = targets[ObjectIdentifier(window)] else { continue }
                window.animator().setFrame(frame, display: true)
                window.animator().alphaValue = 1
            }
        } completionHandler: {
            MainActor.assumeIsolated { WindowStack.shared.isApplying = false }
        }
    }
}

/// Target for the windows' close buttons, which must be an Objective-C object.
private final class Closer: NSObject {
    @MainActor @objc func close(_ sender: NSButton) {
        guard let window = sender.window else { return }
        WindowStack.shared.slideOut(window)
    }
}
