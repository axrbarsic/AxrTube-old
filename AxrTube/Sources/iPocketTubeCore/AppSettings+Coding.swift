import Foundation
import SwiftUI

private extension KeyedDecodingContainer {
    /// Decodes T if the key exists and the value is the right type; returns `defaultValue`
    /// for absent keys, null values, or type mismatches — never throws.
    func safeDecode<T: Decodable>(_ type: T.Type, forKey key: Key, default defaultValue: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? defaultValue
    }
}

extension AppSettings {
    // Explicit CodingKeys keep JSON key names stable even if Swift property names change.
    enum CodingKeys: String, CodingKey {
        case settingsVersion
        case preferredQuality
        case playbackSpeed
        case autoplayEnabled
        case subtitlesLanguage
        case backgroundPlaybackEnabled
        case airPlayMixesWithOtherAudio
        case landscapeAlwaysPlay
        case pipEnabled
        case miniPlayerEnabled
        case seekBackSeconds
        case seekForwardSeconds
        case controlsHideTimeout
        case videoGravityMode
        case loopEnabled
        case shuffleEnabled
        case queueShuffleEnabled
        case defaultSection
        case compactThumbnails
        case compactSearchCards
        case compactMediaLibraryCards
        case oscilloscopeEnabled
        case hideShorts
        case hideLiveShorts
        case hideVideoPremieres
        case perDeviceRecommendationsEnabled
        case themeName
        case appearance
        case prefetchUpNextEnabled
        case dataSaver
        case combatMode
        case watchLaterAutoDownload
        case deleteSavedAfterWatching
        case enabledSections
        case historyState
        case sponsorBlockEnabled
        case sponsorBlockActions
        case sponsorBlockMinSegmentDuration
        case sponsorBlockExcludedChannels
        case blockedChannels
        case preferredAudioLanguage
        case preferredCaptionLanguage
        case deArrowEnabled
        case audioOnlyMode
        case offlineAutoSaveMode
        case offlineStorageLimitMB
        case downloadsWiFiOnly
        case lowBandwidthAudioMode
        case iCloudSyncEnabled
        case experimentalEDRPressGlowEnabled
        case dynamicIslandMode
    }

    public init(from decoder: Decoder) throws {
        let d = AppSettings()   // defaults for any missing/mismatched field
        let c = try decoder.container(keyedBy: CodingKeys.self)
        settingsVersion              = c.safeDecode(Int.self,               forKey: .settingsVersion,              default: 0)
        preferredQuality             = c.safeDecode(VideoQuality.self,      forKey: .preferredQuality,             default: d.preferredQuality)
        playbackSpeed                = c.safeDecode(Double.self,            forKey: .playbackSpeed,                default: d.playbackSpeed)
        autoplayEnabled              = c.safeDecode(Bool.self,              forKey: .autoplayEnabled,              default: d.autoplayEnabled)
        subtitlesLanguage            = c.safeDecode(String?.self,           forKey: .subtitlesLanguage,            default: d.subtitlesLanguage)
        backgroundPlaybackEnabled    = c.safeDecode(Bool.self,              forKey: .backgroundPlaybackEnabled,    default: d.backgroundPlaybackEnabled)
        airPlayMixesWithOtherAudio   = c.safeDecode(Bool.self,              forKey: .airPlayMixesWithOtherAudio,   default: d.airPlayMixesWithOtherAudio)
        landscapeAlwaysPlay          = c.safeDecode(Bool.self,              forKey: .landscapeAlwaysPlay,          default: d.landscapeAlwaysPlay)
        pipEnabled                   = c.safeDecode(Bool.self,              forKey: .pipEnabled,                   default: d.pipEnabled)
        miniPlayerEnabled            = c.safeDecode(Bool.self,              forKey: .miniPlayerEnabled,            default: d.miniPlayerEnabled)
        seekBackSeconds              = c.safeDecode(Int.self,               forKey: .seekBackSeconds,              default: d.seekBackSeconds)
        seekForwardSeconds           = c.safeDecode(Int.self,               forKey: .seekForwardSeconds,           default: d.seekForwardSeconds)
        controlsHideTimeout          = c.safeDecode(Int.self,               forKey: .controlsHideTimeout,         default: d.controlsHideTimeout)
        videoGravityMode             = c.safeDecode(VideoGravityMode.self,  forKey: .videoGravityMode,             default: d.videoGravityMode)
        loopEnabled                  = c.safeDecode(Bool.self,              forKey: .loopEnabled,                  default: d.loopEnabled)
        shuffleEnabled               = c.safeDecode(Bool.self,              forKey: .shuffleEnabled,               default: d.shuffleEnabled)
        queueShuffleEnabled          = c.safeDecode(Bool.self,              forKey: .queueShuffleEnabled,          default: d.queueShuffleEnabled)
        defaultSection               = c.safeDecode(String.self,            forKey: .defaultSection,               default: d.defaultSection)
        compactThumbnails            = c.safeDecode(Bool.self,              forKey: .compactThumbnails,            default: d.compactThumbnails)
        compactSearchCards           = c.safeDecode(Bool.self,              forKey: .compactSearchCards,           default: d.compactSearchCards)
        compactMediaLibraryCards     = c.safeDecode(Bool.self,              forKey: .compactMediaLibraryCards,     default: d.compactMediaLibraryCards)
        oscilloscopeEnabled = c.safeDecode(Bool.self, forKey: .oscilloscopeEnabled, default: false)
        hideShorts                   = c.safeDecode(Bool.self,              forKey: .hideShorts,                   default: d.hideShorts)
        hideLiveShorts               = c.safeDecode(Bool.self,              forKey: .hideLiveShorts,               default: d.hideLiveShorts)
        hideVideoPremieres           = c.safeDecode(Bool.self,              forKey: .hideVideoPremieres,           default: d.hideVideoPremieres)
        perDeviceRecommendationsEnabled = c.safeDecode(Bool.self,           forKey: .perDeviceRecommendationsEnabled, default: d.perDeviceRecommendationsEnabled)
        themeName                    = c.safeDecode(ThemeName.self,         forKey: .themeName,                    default: d.themeName)
        appearance                   = c.safeDecode(Appearance.self,        forKey: .appearance,                   default: d.appearance)
        prefetchUpNextEnabled        = c.safeDecode(Bool.self, forKey: .prefetchUpNextEnabled, default: d.prefetchUpNextEnabled)
        // iOS: the old «Только аудио» toggle only hid the picture; it becomes
        // the real audio-only mode («Экономия трафика: Всегда»).
        let legacyAudioOnly = c.safeDecode(Bool.self, forKey: .audioOnlyMode, default: d.audioOnlyMode)
        #if os(iOS)
        let migrateAudioOnly = legacyAudioOnly && !c.contains(.dataSaver)
        #else
        let migrateAudioOnly = false
        #endif
        dataSaver = migrateAudioOnly ? .always
            : c.safeDecode(DataSaverMode.self, forKey: .dataSaver, default: d.dataSaver)
        combatMode = c.safeDecode(Bool.self, forKey: .combatMode, default: false)
        enabledSections              = c.safeDecode([BrowseSection.SectionType].self, forKey: .enabledSections,   default: d.enabledSections)
        historyState                 = c.safeDecode(HistoryState.self,      forKey: .historyState,                 default: d.historyState)
        sponsorBlockEnabled          = c.safeDecode(Bool.self,              forKey: .sponsorBlockEnabled,          default: d.sponsorBlockEnabled)
        sponsorBlockActions          = c.safeDecode([SponsorSegment.Category: SponsorBlockAction].self, forKey: .sponsorBlockActions, default: d.sponsorBlockActions)
        sponsorBlockMinSegmentDuration = c.safeDecode(Double.self,          forKey: .sponsorBlockMinSegmentDuration, default: d.sponsorBlockMinSegmentDuration)
        sponsorBlockExcludedChannels = c.safeDecode([String: String].self,  forKey: .sponsorBlockExcludedChannels, default: d.sponsorBlockExcludedChannels)
        blockedChannels              = c.safeDecode([String: String].self,  forKey: .blockedChannels,              default: d.blockedChannels)
        preferredAudioLanguage       = c.safeDecode(String?.self,           forKey: .preferredAudioLanguage,       default: d.preferredAudioLanguage)
        preferredCaptionLanguage     = c.safeDecode(String?.self,           forKey: .preferredCaptionLanguage,     default: d.preferredCaptionLanguage)
        deArrowEnabled               = c.safeDecode(Bool.self,              forKey: .deArrowEnabled,               default: d.deArrowEnabled)
        audioOnlyMode                = migrateAudioOnly ? false : legacyAudioOnly
        watchLaterAutoDownload       = c.safeDecode(Bool.self, forKey: .watchLaterAutoDownload, default: d.watchLaterAutoDownload)
        deleteSavedAfterWatching     = c.safeDecode(Bool.self, forKey: .deleteSavedAfterWatching, default: d.deleteSavedAfterWatching)
        offlineAutoSaveMode          = c.safeDecode(OfflineAutoSaveMode.self, forKey: .offlineAutoSaveMode,       default: d.offlineAutoSaveMode)
        offlineStorageLimitMB        = c.safeDecode(Int.self,               forKey: .offlineStorageLimitMB,        default: d.offlineStorageLimitMB)
        downloadsWiFiOnly            = c.safeDecode(Bool.self,              forKey: .downloadsWiFiOnly,            default: d.downloadsWiFiOnly)
        lowBandwidthAudioMode         = c.safeDecode(Bool.self,              forKey: .lowBandwidthAudioMode,         default: d.lowBandwidthAudioMode)
        iCloudSyncEnabled            = c.safeDecode(Bool.self,              forKey: .iCloudSyncEnabled,            default: d.iCloudSyncEnabled)
        experimentalEDRPressGlowEnabled = c.safeDecode(Bool.self,           forKey: .experimentalEDRPressGlowEnabled, default: d.experimentalEDRPressGlowEnabled)
        dynamicIslandMode             = c.safeDecode(PlaybackLiveActivityMode.self, forKey: .dynamicIslandMode, default: d.dynamicIslandMode)
    }
}
