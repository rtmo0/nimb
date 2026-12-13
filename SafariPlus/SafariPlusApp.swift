//
//  SafariPlusApp.swift
//  Safari+
//
//  Created by Alexander Skula on 5/23/25.
//

import SwiftUI
import SafariPlusCore

@MainActor
enum SafariPlusLaunchSetup {
    static func run() async {
        await ProtobufDataManager.shared.waitUntilLoaded()
        await UserScriptManager.shared.waitUntilReady()
    }
}

@main
struct safariPlusApp: App {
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
            await SafariPlusLaunchSetup.run()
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
    @AppStorage(MenuBarPreference.key) private var showsMenuBarItem = true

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
                        NotificationCenter.default.post(name: .applySafariPlusChangesNotification, object: nil)
                    }

                    startLaunchSetupIfNeeded()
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
                    preferring: Set(["open", "site-overrides", "subscribe", "abp:", "ubo:"]),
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
        .handlesExternalEvents(matching: Set(["open", "site-overrides", "subscribe", "abp:", "ubo:"]))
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
                    NotificationCenter.default.post(name: .safariPlusAddFilterListRequest, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(appMode == .basic)
                Button("Add Userscript or Userstyle…") {
                    NotificationCenter.default.post(name: .safariPlusAddUserScriptRequest, object: nil)
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(appMode == .basic)
            }
            CommandGroup(after: .textEditing) {
                Button("Search") {
                    NotificationCenter.default.post(name: .safariPlusSearchRequest, object: nil)
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(appMode == .basic)
            }
            CommandGroup(before: .toolbar) {
                Button("Filters") { post(.safariPlusSelectTabRequest, 0) }
                    .keyboardShortcut("1", modifiers: .command)
                Button(appMode == .basic ? "Extras" : "Userscripts") { post(.safariPlusSelectTabRequest, 1) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Features") { post(.safariPlusSelectTabRequest, 2) }
                    .keyboardShortcut("3", modifiers: .command)
                Divider()
                Toggle("Show All Lists", isOn: Binding(
                    get: { appMode == .advanced },
                    set: { showAll in
                        let newMode: AppMode = showAll ? .advanced : .basic
                        guard newMode != appMode else { return }
                        NotificationCenter.default.post(name: .safariPlusSetAppModeRequest, object: newMode.rawValue)
                    }
                ))
                Button("Show Enabled Only") { post(.safariPlusToggleEnabledOnlyRequest) }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    .disabled(appMode == .basic)
                OpenDownloadsButton()
                Button("Assistant") { AssistantPanelController.shared.show() }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                Button("Call Assistant") { CallPanelController.shared.show() }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Button("Logs") { post(.safariPlusShowLogsRequest) }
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
                Button("Update") { post(.safariPlusUpdateRequest) }
                    .keyboardShortcut("r", modifiers: .command)
                Button("Check for Filter Updates") {
                    NotificationCenter.default.post(name: .safariPlusCheckFilterUpdatesRequest, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                Button("Check for Userscript Updates") {
                    NotificationCenter.default.post(name: .safariPlusCheckScriptUpdatesRequest, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .option, .shift])
                Divider()
                Button("Apply Without Checking for Updates") { filterManager.forceApplyChanges() }
                Divider()
                Button(filterManager.isBlockingPaused ? "Resume Blocking" : "Pause Blocking") {
                    Task { await filterManager.setBlockingPaused(!filterManager.isBlockingPaused) }
                }
                .disabled(filterManager.isReloadBusy)
            }
        }

        Window("Downloads", id: DownloadsWindow.id) {
            DownloadsView(manager: MediaDownloadManager.shared)
                .modifier(AppAppearanceModifier(appearance: appearance))
        }
        .defaultSize(width: 560, height: 440)
        .handlesExternalEvents(matching: Set<String>())

        // Not for a headless launch (a background filter update).
        // Writes only real changes: SwiftUI hands back the same value while it
        // builds the scene, and storing it again re-renders the whole app,
        // which hands it back again — a loop that pinned the main thread.
        MenuBarExtra(isInserted: Binding(
            get: { showsMenuBarItem && !HeadlessLaunch.isHeadlessProcess },
            set: { newValue in
                guard !HeadlessLaunch.isHeadlessProcess, newValue != showsMenuBarItem else { return }
                showsMenuBarItem = newValue
            }
        )) {
            MenuBarContent(filterManager: filterManager)
                .modifier(AppAppearanceModifier(appearance: appearance))
        } label: {
            Image(systemName: filterManager.isBlockingPaused ? "shield.slash" : "plus.square.on.square")
        }
        .menuBarExtraStyle(.window)

        // Safari-style settings: a separate window with a toolbar of panes (⌘,).
        Settings {
            SettingsView(filterManager: filterManager)
                .modifier(AppAppearanceModifier(appearance: appearance))
        }
    }

    private func handleIncomingURL(_ url: URL) {
        if let subscription = FilterListSubscriptionLink.parse(url) {
            filterManager.pendingFilterSubscription = subscription
            return
        }
        guard url.scheme?.lowercased() == "safariplus" else { return }
        if url.host == "site-overrides" {
            let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "host" })?.value
            NotificationCenter.default.post(name: .safariPlusOpenSiteOverridesRequest, object: host)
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
