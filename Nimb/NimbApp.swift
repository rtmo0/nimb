//
//  NimbApp.swift
//  Nimb
//
//  Created by Alexander Skula on 5/23/25.
//

import SwiftUI
import NimbCore

@MainActor
enum NimbLaunchSetup {
    static func run() async {
        await ProtobufDataManager.shared.waitUntilLoaded()
        await UserScriptManager.shared.waitUntilReady()
    }
}

@main
struct nimbApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    @StateObject private var filterManager = AppFilterManager()

    @Environment(\.scenePhase) private var scenePhase
    @State private var hasStartedLaunchSetup = false
    @State private var hasCompletedLaunchSetup = false

    @State private var showingRestartConfirmation = false

    private func startLaunchSetupIfNeeded() {
        guard !hasStartedLaunchSetup else { return }
        hasStartedLaunchSetup = true

        Task {
            await NimbLaunchSetup.run()
            // Wait for AppFilterManager's launch migrations (retired list cleanup,
            // custom copy folding, and handover recording) before seeding AppMode
            // so it does not see pre-migration 3.2.3 state.
            await filterManager.waitUntilReady()
            await MainActor.run {
                AppMode.seedIfNeeded(
                    hasCompletedOnboarding: ProtobufDataManager.shared.hasCompletedOnboarding,
                    hasCustomContent: AppMode.detectCustomContent(
                        filterLists: filterManager.filterLists,
                        isRetiredBuiltInURL: FilterListLoader.isRetiredBuiltInURL
                    )
                )
                hasCompletedLaunchSetup = true
            }
        }
    }


    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .basic

    var body: some Scene {
        WindowGroup {
            ContentView(filterManager: filterManager)
                .modifier(AppAppearanceModifier(appearance: appearance))
                .onAppear {
                    if HeadlessLaunch.isHeadlessProcess {
                        for window in NSApp.windows { window.orderOut(nil) }
                        return
                    }
                    appDelegate.filterManager = filterManager
                    AppUpdater.shared.startIfNeeded()
                    if appDelegate.hasPendingApplyNotification {
                        appDelegate.hasPendingApplyNotification = false
                        NotificationCenter.default.post(name: .applyNimbChangesNotification, object: nil)
                    }

                    startLaunchSetupIfNeeded()
                    LaunchWindow.closeUnlessFirstLaunch()
                }
                .onChangeCompat(of: scenePhase) { _, newPhase in
                    if newPhase != .active {
                        filterManager.flushBasicAutoApplyIfNeeded()
                        return
                    }
                    guard hasCompletedLaunchSetup else { return }
                    Task { await filterManager.refreshRuleCountsOnForeground() }
                }
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .handlesExternalEvents(
                    preferring: Set(["open", "site-overrides", "call-assistant", "ai-settings", "subscribe", "abp:", "ubo:"]),
                    allowing: Set(["*"])
                )
                .alert("Restart Onboarding?", isPresented: $showingRestartConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Restart", role: .destructive) {
                        Task { @MainActor in
                            await filterManager.completeResetForOnboarding()
                        }
                    }
                } message: {
                    Text("This will remove all filters, userscripts, and preferences, then relaunch the onboarding flow.")
                }
        }
        .handlesExternalEvents(matching: Set(["open", "site-overrides", "call-assistant", "ai-settings", "subscribe", "abp:", "ubo:"]))
        // The macOS and iPadOS menu bars, and hardware-keyboard shortcuts.
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    AppUpdater.shared.checkForUpdates()
                }
                Button("Restart Onboarding") {
                    showingRestartConfirmation = true
                }
            }
            // ⌘N used to open a second copy of the main window, which looked
            // like nothing happened. Repurpose it for the Add sheets.
            CommandGroup(replacing: .newItem) {
                Button("Add Filter List…") {
                    NotificationCenter.default.post(name: .nimbAddFilterListRequest, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(appMode == .basic)
                Button("Add Userscript or Userstyle…") {
                    NotificationCenter.default.post(name: .nimbAddUserScriptRequest, object: nil)
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(appMode == .basic)
            }
            CommandGroup(after: .textEditing) {
                Button("Search") {
                    NotificationCenter.default.post(name: .nimbSearchRequest, object: nil)
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(appMode == .basic)
            }
            CommandGroup(before: .toolbar) {
                Button("Filters") { post(.nimbSelectTabRequest, 0) }
                    .keyboardShortcut("1", modifiers: .command)
                Button(appMode == .basic ? "Extras" : "Userscripts") { post(.nimbSelectTabRequest, 1) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Features") { post(.nimbSelectTabRequest, 2) }
                    .keyboardShortcut("3", modifiers: .command)
                Divider()
                Toggle("Show All Lists", isOn: Binding(
                    get: { appMode == .advanced },
                    set: { showAll in
                        let newMode: AppMode = showAll ? .advanced : .basic
                        guard newMode != appMode else { return }
                        NotificationCenter.default.post(name: .nimbSetAppModeRequest, object: newMode.rawValue)
                    }
                ))
                Button("Show Enabled Only") { post(.nimbToggleEnabledOnlyRequest) }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    .disabled(appMode == .basic)
                OpenDownloadsButton()
                Button("Chat") { AssistantPanelController.shared.show() }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                Button("Call Assistant") { CallPanelController.shared.show() }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Button("Logs") { post(.nimbShowLogsRequest) }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                Button(filterManager.isBlockingPaused ? "Resume Blocking" : "Pause Blocking") {
                    Task { await filterManager.setBlockingPaused(!filterManager.isBlockingPaused) }
                }
                .disabled(filterManager.isReloadBusy)
                Divider()
            }
            CommandGroup(replacing: .help) {
                Link("FAQ", destination: SettingsView.faqURL)
                Link("Report Issues", destination: SettingsView.reportIssueURL)
                Link("Source Code", destination: SettingsView.sourceCodeURL)
            }
            CommandMenu("Updates") {
                UpdatesMenuContent(filterManager: filterManager)
            }
        }

        Window("Downloads", id: DownloadsWindow.id) {
            DownloadsView(manager: MediaDownloadManager.shared)
                .modifier(AppAppearanceModifier(appearance: appearance))
        }
        .defaultSize(width: 560, height: 440)
        .handlesExternalEvents(matching: Set<String>())

        // Nimb lives in the menu bar, never in the Dock: this item is how it
        // is reached. Not for a headless launch (a background filter update).
        MenuBarExtra(isInserted: .constant(!HeadlessLaunch.isHeadlessProcess)) {
            MenuBarContent(filterManager: filterManager)
                .modifier(AppAppearanceModifier(appearance: appearance))
        } label: {
            MenuBarLabel(paused: filterManager.isBlockingPaused)
        }
        .menuBarExtraStyle(.window)

        // Safari-style settings: a separate window with a toolbar of panes (⌘,).
        Settings {
            SettingsView(filterManager: filterManager)
                .modifier(AppAppearanceModifier(appearance: appearance))
        }
        .windowResizability(.contentMinSize)
    }

    private func handleIncomingURL(_ url: URL) {
        if let subscription = FilterListSubscriptionLink.parse(url) {
            filterManager.pendingFilterSubscription = subscription
            return
        }
        guard url.scheme?.lowercased() == "nimb" else { return }
        // nimb://settings/<pane>; nimb://ai-settings is the older AI link.
        if url.host == "settings" || url.host == "ai-settings" {
            let pane = url.host == "ai-settings" ? SettingsPane.ai.rawValue : url.pathComponents.dropFirst().first
            NotificationCenter.default.post(name: .nimbOpenSettingsRequest, object: pane)
            return
        }
        // A download from Safari's popup: queued quietly, never a window.
        if let media = MediaDownloadLink.parse(url) {
            MediaDownloadManager.shared.enqueue(url: media.pageURL, kind: media.kind, format: media.format)
            return
        }
        if let jobID = MediaDownloadLink.parseCancel(url) {
            MediaDownloadManager.shared.cancel(id: jobID)
            return
        }
        if AssistantHandoff.isAssistantLink(url) {
            AssistantPanelController.shared.show(AssistantHandoff.take(from: url))
            return
        }
        if url.host == "assistant" {
            AssistantPanelController.shared.show()
            return
        }
        if url.host == "call-assistant" {
            CallPanelController.shared.show()
            NSApp.activate()
            return
        }
        if url.host == "site-overrides" {
            let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "host" })?.value
            NotificationCenter.default.post(name: .nimbOpenSiteOverridesRequest, object: host)
        }
    }

    private func post(_ name: Notification.Name, _ object: Int? = nil) {
        NotificationCenter.default.post(name: name, object: object)
    }
}

/// View › Downloads (⌥⌘D). Commands cannot read the environment, so a view does.
private struct OpenDownloadsButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Downloads") { openWindow(id: DownloadsWindow.id) }
            .keyboardShortcut("d", modifiers: [.command, .option])
    }
}

/// Nimb lives in the menu bar: its main window opens by itself only on the very
/// first launch, for the Safari setup. On later launches (an update relaunches
/// it too) the window SwiftUI opens at launch is closed at once; the menu bar's
/// Filter Lists… and nimb://open bring it back.
@MainActor
enum LaunchWindow {
    private static let launchedBeforeKey = "Nimb.launchedBefore"
    private static var handled = false

    static func closeUnlessFirstLaunch() {
        guard !handled else { return }
        handled = true
        // Only the window that came with the launch; one opened later from the menu stays.
        if let launched = NSRunningApplication.current.launchDate, Date().timeIntervalSince(launched) > 5 { return }
        let defaults = UserDefaults.standard
        // Installs from before this key existed have already stored their mode.
        let launchedBefore = defaults.bool(forKey: launchedBeforeKey) || defaults.object(forKey: AppMode.storageKey) != nil
        defaults.set(true, forKey: launchedBeforeKey)
        guard launchedBefore else { return }
        for window in NSApp.windows where isMainWindow(window) {
            window.orderOut(nil)
            window.close()
        }
    }

    private static func isMainWindow(_ window: NSWindow) -> Bool {
        window.canBecomeMain && !(window is NSPanel)
            && window.identifier?.rawValue.contains("Settings") != true
            && window.identifier?.rawValue.hasPrefix(DownloadsWindow.id) != true
            && window.identifier?.rawValue.hasPrefix(WindowStack.identifierPrefix) != true
    }
}
