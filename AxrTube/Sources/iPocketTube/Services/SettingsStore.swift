import Foundation
import Observation
import OSLog
import SwiftUI
import iPocketTubeCore

private let settingsLog = Logger(subsystem: appSubsystem, category: "Settings")

// MARK: - SettingsStore
//
// Persists `AppSettings` in `UserDefaults` and notifies observers via
// `@Observable`.  Used as an `@Environment` value throughout the app.

@MainActor
@Observable
public final class SettingsStore {

    public var settings: AppSettings {
        didSet {
            if oldValue.deleteSavedAfterWatching && !settings.deleteSavedAfterWatching {
                SavedStreamService.shared.autoDeleteDisabled()
            }
            if self.settings.hideShorts != oldValue.hideShorts {
                settingsLog.notice("hideShorts \(oldValue.hideShorts ? "ON" : "OFF", privacy: .public) → \(self.settings.hideShorts ? "ON" : "OFF", privacy: .public)")
            }
            if settings.combatMode != oldValue.combatMode { publishTrafficMode() }
            self.save()
        }
    }

    /// Whether the YouTube IFrame-based TOS-compliant player is used instead of the
    /// AVPlayer-based pipeline on iOS. The native pipeline is the production default:
    /// unlike WKWebView it can keep an audio session alive while the device is locked,
    /// publish Now Playing metadata, and receive Lock Screen commands. The property is
    /// intentionally non-persisted and remains available for targeted TOS UI tests.
    public var useTOSPlayerOnIOS: Bool = false

    private static let key = "smarttube_app_settings"
    private static let appGroup = "group.com.alexlane.smarttube.local"
    private static let sharedAppearanceKey = "ipockettube_appearance"
    private static let shareExtensionAppearanceKey = "axrtube_share_appearance"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let sharedDefaults: UserDefaults?
    @ObservationIgnored private let setICloudSync: (Bool) -> Void

    static func migrateToCurrentSchema(_ stored: AppSettings) -> (settings: AppSettings, changed: Bool) {
        var migrated = stored
        var changed = false
        if migrated.settingsVersion < 3 {
            migrated.backgroundPlaybackEnabled = true
            migrated.audioOnlyMode = false
            migrated.autoplayEnabled = false
            migrated.offlineAutoSaveMode = .video
            changed = true
        }
        if migrated.settingsVersion < 4 {
            // Product default from v4: Shorts are opt-in. This one-time
            // migration also gives existing installs the new default.
            migrated.hideShorts = true
            changed = true
        }
        if migrated.settingsVersion < 5 {
            // Compact cards are the new install/update default. Both historical
            // fields are initialized for decode compatibility; production layout
            // uses compactSearchCards as the single persisted preference.
            migrated.compactSearchCards = true
            migrated.compactMediaLibraryCards = true
            changed = true
        }
        if migrated.settingsVersion < 6 {
            // YouTube iOS parity: full-width cards, Shorts visible, rotation-driven
            // full screen and no automatic offline saving while watching.
            migrated.compactSearchCards = false
            migrated.compactMediaLibraryCards = false
            migrated.hideShorts = false
            migrated.landscapeAlwaysPlay = false
            migrated.offlineAutoSaveMode = .off
            migrated.miniPlayerEnabled = true
            changed = true
        }
        if changed { migrated.settingsVersion = 6 }
        return (migrated, changed)
    }

    public convenience init() {
        self.init(
            defaults: .standard,
            sharedDefaults: UserDefaults(suiteName: Self.appGroup),
            arguments: ProcessInfo.processInfo.arguments,
            setICloudSync: { iCloudSyncManager.shared.syncEnabled = $0 }
        )
    }

    init(
        defaults: UserDefaults,
        sharedDefaults: UserDefaults? = nil,
        arguments: [String] = [],
        setICloudSync: @escaping (Bool) -> Void = { _ in }
    ) {
        self.defaults = defaults
        self.sharedDefaults = sharedDefaults
        self.setICloudSync = setICloudSync
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            let migration = Self.migrateToCurrentSchema(decoded)
            self.settings = migration.settings
            if migration.changed, let data = try? JSONEncoder().encode(migration.settings) {
                defaults.set(data, forKey: Self.key)
            }
        } else {
            self.settings = Self.freshDefaults()
        }
        // Reset settings to defaults when launched for UI testing so each test
        // suite starts from a clean, known state and prior runs cannot bleed in.
        if arguments.contains("--uitesting-reset-settings") {
            self.settings = AppSettings()
        }
        if arguments.contains("--uitesting-disable-sponsorblock") {
            self.settings.sponsorBlockEnabled = false
        }
        if arguments.contains("--uitesting-hide-shorts") {
            self.settings.hideShorts = true
        }
        if arguments.contains("--uitesting-enable-tos-player-on-ios") {
            self.useTOSPlayerOnIOS = true
        }
        // Kept for compatibility with existing AVPlayer-specific UI suites.
        if arguments.contains("--uitesting-disable-tos-player-on-ios") {
            self.useTOSPlayerOnIOS = false
        }
        persistSharedAppearance()
        publishTrafficMode()
    }

    /// Режим публикует только основное хранилище приложения, не временные копии.
    private func publishTrafficMode() {
        guard defaults === UserDefaults.standard else { return }
        TrafficGate.setCombat(settings.combatMode)
        #if canImport(UIKit)
        if settings.combatMode { RemoteImageLoader.shared.cancelTransfers() }
        #endif
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Self.key)
        }
        persistSharedAppearance()
        setICloudSync(settings.iCloudSyncEnabled)
    }

    private func persistSharedAppearance() {
        sharedDefaults?.set(settings.themeName.rawValue, forKey: Self.sharedAppearanceKey)
        sharedDefaults?.set(settings.appearance.rawValue, forKey: Self.shareExtensionAppearanceKey)
    }

    /// Call from the active iPhone scene while legacy "system" still follows
    /// the window trait. The saved explicit choice is the migration marker.
    func pinLegacyPhoneAppearance(systemScheme: ColorScheme) {
        guard settings.appearance == .system else { return }
        settings.appearance = settings.appearance.resolvedPhoneAppearance(systemScheme: systemScheme)
    }

    public func reset() {
        settings = Self.freshDefaults()
    }

    private static func freshDefaults() -> AppSettings {
        var defaults = AppSettings()
        // Preserve the iOS product default for new installs, never override a choice.
        defaults.autoplayEnabled = false
        return defaults
    }
}
