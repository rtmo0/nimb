//
//  DockPresence.swift
//  Safari+
//
//  Safari+ shows in the Dock only while one of its windows is open. With the
//  last window closed it leaves the Dock and keeps running in the background
//  while there is work (a download, the call or page assistant panel, its menu
//  bar item); with nothing to do it quits. Opening Safari+ again brings the
//  window and the Dock icon back.
//

import AppKit

@MainActor
final class DockPresence {
    static let shared = DockPresence()

    private var observers: [NSObjectProtocol] = []
    private var idleTimer: Timer?

    func install() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in DockPresence.shared.update() }
        })
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
            // The closing window is still listed until this returns.
            DispatchQueue.main.async { Task { @MainActor in DockPresence.shared.update() } }
        })
    }

    /// A window that belongs in the Dock: a titled, visible app window, not a
    /// panel, a menu bar extra or a status item.
    private var hasAppWindow: Bool {
        NSApp.windows.contains { window in
            window.isVisible && !(window is NSPanel) && window.styleMask.contains(.titled) && window.canBecomeMain
        }
    }

    private var hasWork: Bool {
        if MediaDownloadManager.shared.activeCount > 0 { return true }
        if UserDefaults.standard.bool(forKey: MenuBarPreference.key) { return true }
        return NSApp.windows.contains { $0 is NSPanel && $0.isVisible }
    }

    func update() {
        if hasAppWindow {
            idleTimer?.invalidate()
            idleTimer = nil
            if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
            return
        }
        if NSApp.activationPolicy() != .accessory { NSApp.setActivationPolicy(.accessory) }
        scheduleIdleCheck()
    }

    /// In the background, quit once nothing is left to do.
    private func scheduleIdleCheck() {
        guard idleTimer == nil else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
            Task { @MainActor in
                let presence = DockPresence.shared
                guard !presence.hasAppWindow else {
                    presence.idleTimer?.invalidate()
                    presence.idleTimer = nil
                    return
                }
                if !presence.hasWork {
                    presence.idleTimer?.invalidate()
                    presence.idleTimer = nil
                    NSApp.terminate(nil)
                }
            }
        }
    }
}
