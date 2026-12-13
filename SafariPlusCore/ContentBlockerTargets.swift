//
//  ContentBlockerTargets.swift
//  Safari+
//
//  Created by Alexander Skula on 5/25/25.
//

import Foundation

public enum Platform: Sendable {
    case macOS
    case iOS
}

public struct ContentBlockerTargetInfo: Hashable, Sendable {
    /// Stable slot index shown to users (e.g. "Safari+ Blocker 1").
    public let slot: Int
    public let platform: Platform
    public let bundleIdentifier: String
    public let rulesFilename: String
    public let displayName: String

    init(slot: Int, platform: Platform, bundleIdentifier: String, rulesFilename: String, displayName: String) {
        self.slot = slot
        self.platform = platform
        self.bundleIdentifier = bundleIdentifier
        self.rulesFilename = rulesFilename
        self.displayName = displayName
    }

    // Implement Hashable
    public func hash(into hasher: inout Hasher) {
        hasher.combine(bundleIdentifier)
    }

    public static func == (lhs: ContentBlockerTargetInfo, rhs: ContentBlockerTargetInfo) -> Bool {
        lhs.bundleIdentifier == rhs.bundleIdentifier
    }
}

public class ContentBlockerTargetManager {
    public static let shared = ContentBlockerTargetManager()

    public let targets: [ContentBlockerTargetInfo]

    private init() {
        targets = [
            // macOS Targets (5 content blockers)
            ContentBlockerTargetInfo(slot: 1, platform: .macOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Ads", rulesFilename: "rules_ads_macos.json", displayName: "Safari+ Blocker 1"),
            ContentBlockerTargetInfo(slot: 2, platform: .macOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Privacy", rulesFilename: "rules_privacy_macos.json", displayName: "Safari+ Blocker 2"),
            ContentBlockerTargetInfo(slot: 3, platform: .macOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Security", rulesFilename: "rules_security_annoyances_macos.json", displayName: "Safari+ Blocker 3"),
            ContentBlockerTargetInfo(slot: 4, platform: .macOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Foreign", rulesFilename: "rules_foreign_experimental_macos.json", displayName: "Safari+ Blocker 4"),
            ContentBlockerTargetInfo(slot: 5, platform: .macOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Custom", rulesFilename: "rules_custom_macos.json", displayName: "Safari+ Blocker 5"),

            // iOS Targets (same 5 slots as macOS)
            ContentBlockerTargetInfo(slot: 1, platform: .iOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Ads-iOS", rulesFilename: "rules_ads_ios.json", displayName: "Safari+ Blocker 1"),
            ContentBlockerTargetInfo(slot: 2, platform: .iOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Privacy-iOS", rulesFilename: "rules_privacy_ios.json", displayName: "Safari+ Blocker 2"),
            ContentBlockerTargetInfo(slot: 3, platform: .iOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Security-iOS", rulesFilename: "rules_security_annoyances_ios.json", displayName: "Safari+ Blocker 3"),
            ContentBlockerTargetInfo(slot: 4, platform: .iOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Foreign-iOS", rulesFilename: "rules_foreign_experimental_ios.json", displayName: "Safari+ Blocker 4"),
            ContentBlockerTargetInfo(slot: 5, platform: .iOS, bundleIdentifier: "com.rtmo0.SafariPlus.Blocker-Custom-iOS", rulesFilename: "rules_custom_ios.json", displayName: "Safari+ Blocker 5")
        ]
    }
    
    public func allTargets(forPlatform platform: Platform) -> [ContentBlockerTargetInfo] {
        targets.filter { $0.platform == platform }.sorted { $0.slot < $1.slot }
    }

    public func targetInfo(forBundleIdentifier bundleIdentifier: String, platform: Platform) -> ContentBlockerTargetInfo? {
        targets.first { $0.platform == platform && $0.bundleIdentifier == bundleIdentifier }
    }
}
