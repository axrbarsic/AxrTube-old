import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrYouTube
@testable import iPocketTubeCore
@testable import iPocketTube

@MainActor @Suite("Настройки")
struct SettingsTests {
    private let name = "settings-\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: name)! }
    private func opened() -> SettingsStore { SettingsStore(defaults: defaults, sharedDefaults: defaults) }

    @Test func newInstallLooksLikeYouTube() {
        let fresh = AppSettings()
        #expect(fresh.settingsVersion == 6 && fresh.preferredQuality == .auto && fresh.playbackSpeed == 1)
        #expect(fresh.backgroundPlaybackEnabled && fresh.sponsorBlockEnabled && fresh.showShorts)
        #expect(!fresh.compactSearchCards && !fresh.landscapeAlwaysPlay && !fresh.audioOnlyMode)
        #expect(!fresh.airPlayMixesWithOtherAudio && fresh.offlineAutoSaveMode == .off && fresh.appearance == .system)
    }

    @Test func oldVersionsMoveUpExactlyOnce() {
        var first = AppSettings()
        first.settingsVersion = 1
        first.backgroundPlaybackEnabled = false
        #expect(SettingsStore.migrateToCurrentSchema(first).settings.backgroundPlaybackEnabled)

        var fifth = AppSettings()
        fifth.settingsVersion = 5
        fifth.compactSearchCards = true
        fifth.hideShorts = true
        fifth.landscapeAlwaysPlay = true
        fifth.offlineAutoSaveMode = .video
        fifth.backgroundPlaybackEnabled = false
        var moved = SettingsStore.migrateToCurrentSchema(fifth).settings
        #expect(moved.settingsVersion == 6 && !moved.compactSearchCards && moved.showShorts)
        #expect(!moved.landscapeAlwaysPlay && moved.offlineAutoSaveMode == .off && !moved.backgroundPlaybackEnabled)
        moved.compactSearchCards = true
        let again = SettingsStore.migrateToCurrentSchema(moved)
        #expect(!again.changed && again.settings.compactSearchCards)
    }

    @Test func choicesSurviveRestartUntilReset() {
        let store = opened()
        store.settings.backgroundPlaybackEnabled = false
        store.settings.autoplayEnabled = true
        store.settings.audioOnlyMode = true
        store.settings.offlineAutoSaveMode = .audio
        store.settings.appearance = .light
        let reopened = opened()
        #expect(!reopened.settings.backgroundPlaybackEnabled && reopened.settings.autoplayEnabled && reopened.settings.audioOnlyMode)
        #expect(reopened.settings.offlineAutoSaveMode == .audio && reopened.settings.appearance == .light)
        #expect(defaults.string(forKey: "axrtube_share_appearance") == AppSettings.Appearance.light.rawValue)
        reopened.reset()
        #expect(opened().settings.backgroundPlaybackEnabled && !opened().settings.audioOnlyMode)
        defaults.removePersistentDomain(forName: name)
    }
}
