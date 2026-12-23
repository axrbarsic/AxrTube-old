import Foundation
import SwiftUI

// MARK: - AppSettings

/// Persisted app-wide preferences (mirrors Android `PlayerData`, `MainUIData`, `GeneralData`, etc.).
public struct AppSettings: Codable {
    // MARK: Player
    public var preferredQuality: VideoQuality
    public var playbackSpeed: Double
    public var autoplayEnabled: Bool
    public var subtitlesLanguage: String?
    public var backgroundPlaybackEnabled: Bool
    public var airPlayMixesWithOtherAudio: Bool
    /// When `true`, the player automatically rotates to landscape when a video starts on iPhone.
    public var landscapeAlwaysPlay: Bool
    /// When `true`, Picture-in-Picture is available and the PiP button is shown in the player.
    public var pipEnabled: Bool
    /// When `true` (default), pressing back or swiping down minimizes the player to the
    /// in-app mini-player bar instead of stopping playback. When `false`, the player is
    /// dismissed and playback stops — mirrors the behaviour of a standalone player app.
    public var miniPlayerEnabled: Bool
    /// Seconds to seek backward (configurable; default 10 mirrors Android's default).
    public var seekBackSeconds: Int
    /// Seconds to seek forward (configurable; default 30 mirrors Android's default).
    public var seekForwardSeconds: Int
    /// Seconds before the player controls auto-hide after the last interaction.
    /// Mirrors Android's `PlayerData.controlsHideTimeoutMs`. Default: 4.
    public var controlsHideTimeout: Int

    public var videoGravityMode: VideoGravityMode

    /// When `true`, the current video replays from the start instead of advancing.
    public var loopEnabled: Bool
    /// When `true`, autoplay picks a random video from the related-videos list.
    public var shuffleEnabled: Bool
    /// When `true`, playing from the Current Queue picks a random remaining video instead of the next sequential one.
    /// Independent from `shuffleEnabled` (which shuffles YouTube recommendations after non-queue playback).
    public var queueShuffleEnabled: Bool

    // MARK: UI
    public var defaultSection: String
    public var compactThumbnails: Bool
    /// Shared compact-card preference for Search, Media Library, and Downloads.
    public var compactSearchCards: Bool
    /// Legacy persisted compatibility field. Production layout reads
    /// `compactSearchCards` as its single source of truth.
    public var compactMediaLibraryCards: Bool
    public var oscilloscopeEnabled: Bool
    public var hideShorts: Bool
    /// User-facing positive form of the persisted legacy `hideShorts` flag.
    /// Keeping the stored key preserves existing settings compatibility.
    public var showShorts: Bool {
        get { !combatMode && !hideShorts }
        set { hideShorts = !newValue }
    }
    public var hideLiveShorts: Bool
    public var hideVideoPremieres: Bool
    /// When `true` (default), a per-device `visitorData` token is included in home-feed
    /// requests so YouTube tailors recommendations to this device.
    /// When `false`, the token is cleared and YouTube returns its default shared feed.
    public var perDeviceRecommendationsEnabled: Bool
    public var themeName: ThemeName
    /// iPhone appearance; `themeName` remains independent for older layouts.
    public var appearance: Appearance
    /// Download the start of the next «Далее» video while the current one is
    /// already cached. Off by default: the next suggestion is often skipped.
    public var prefetchUpNextEnabled: Bool
    /// «Экономия трафика»: stream only the audio track.
    public var dataSaver: DataSaverMode
    public var combatMode = false
    /// Download new «Смотреть позже» videos to the phone automatically.
    public var watchLaterAutoDownload: Bool
    /// Remove a saved video from the phone once it is watched.
    public var deleteSavedAfterWatching: Bool

    /// Ordered list of section types visible in the sidebar/tab bar.
    /// When empty, all default sections are shown.
    public var enabledSections: [BrowseSection.SectionType]

    // MARK: General

    public var historyState: HistoryState

    // MARK: SponsorBlock

    public var sponsorBlockEnabled: Bool
    /// Per-category action. Categories absent from this dict are treated as `.nothing`.
    public var sponsorBlockActions: [SponsorSegment.Category: SponsorBlockAction]
    /// Minimum segment length (seconds). Segments shorter than this value are ignored.
    /// 0 means "accept all" (no filtering). Mirrors Android's `SponsorBlockData.minSegmentDuration`.
    public var sponsorBlockMinSegmentDuration: Double
    /// Channels where SponsorBlock is disabled. Key = channelId, value = display title.
    /// Mirrors Android's `SponsorBlockData.excludedChannels`.
    public var sponsorBlockExcludedChannels: [String: String]
    /// Channels hidden from the feed via "Don't Recommend Channel". Key = channelId, value = channel title.
    /// Persists across sessions and syncs via iCloud when `iCloudSyncEnabled` is true.
    public var blockedChannels: [String: String]

    /// Convenience: the set of categories whose action is not `.nothing`.
    /// Passed to `SponsorBlockService.fetchSegments` so we only fetch relevant segments.
    public var activeSponsorCategories: Set<SponsorSegment.Category> {
        Set(sponsorBlockActions.compactMap { $0.value != .nothing ? $0.key : nil })
    }

    /// Returns the action for a given category (`.nothing` if not configured).
    public func sponsorAction(for category: SponsorSegment.Category) -> SponsorBlockAction {
        sponsorBlockActions[category] ?? .nothing
    }

    // MARK: Audio
    /// BCP 47 language code of the user's preferred audio track (e.g. "es", "fr", "pt-BR").
    /// `nil` means use the HLS default. Set implicitly when the user picks a track in the player.
    public var preferredAudioLanguage: String?

    /// BCP 47 language code of the user's last selected caption track (e.g. "en", "es").
    /// `nil` means captions are off. Set implicitly when the user picks a caption track in the player.
    /// Applied automatically to each new video on load.
    public var preferredCaptionLanguage: String?

    // MARK: DeArrow
    public var deArrowEnabled: Bool

    // MARK: Audio-only mode
    /// When `true`, videos load only the audio stream and display the thumbnail.
    /// ~90% data reduction vs 1080p. Live streams are excluded automatically.
    public var audioOnlyMode: Bool

    // MARK: Offline collection
    /// Automatic internal saving starts once playback begins. Disabled by default.
    public var offlineAutoSaveMode: OfflineAutoSaveMode
    /// Hard collection ceiling in MiB. New saves fail clearly instead of silently
    /// evicting items or filling the device.
    public var offlineStorageLimitMB: Int
    /// When enabled, progressive audio downloads wait for an unmetered Wi-Fi path.
    public var downloadsWiFiOnly: Bool
    /// Opt-in constrained-network mode. Audio-first playback and offline audio
    /// choose the smallest natively playable representation to minimize startup
    /// bytes and make progress on very slow links.
    public var lowBandwidthAudioMode: Bool

    // MARK: iCloud sync
    /// When `true`, local user data (subscriptions, RSS feeds, video state, queue) is
    /// synced to iCloud via `NSUbiquitousKeyValueStore`. Defaults to `false` (opt-in).
    public var iCloudSyncEnabled: Bool

    // MARK: Experimental (macOS / iOS)
    /// Enables local EDR-capable press pulses on selected dark-mode controls.
    /// Unsupported displays and Simulator use a restrained SDR outline fallback.
    public var experimentalEDRPressGlowEnabled: Bool
    /// Legacy persisted playback Live Activity experiment. Production policy
    /// disables every value so playback has one system Now Playing surface.
    public var dynamicIslandMode: PlaybackLiveActivityMode

    // MARK: Schema version
    /// Persisted schema version. Version 2 enables background playback by default.
    /// Old JSON lacking this key decodes as 0, signalling a pre-migration store.
    /// Increment when a breaking schema change requires a migration step.
    public var settingsVersion: Int

    // MARK: Types

    /// Canonical ordered list of selectable playback speeds — single source of truth.
    public static let availableSpeeds: [Double] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    /// Canonical ordered list of selectable seek-interval values (seconds) — used by Stepper on iOS and Picker on tvOS.
    public static let availableSeekOptions: [Int] = [5, 10, 15, 20, 30, 45, 60]

    // MARK: Defaults

    public init() {
        preferredQuality     = .auto
        playbackSpeed        = 1.0
        autoplayEnabled      = true
        subtitlesLanguage    = nil
        backgroundPlaybackEnabled = true
        airPlayMixesWithOtherAudio = false
        landscapeAlwaysPlay  = false
        pipEnabled           = true
        miniPlayerEnabled    = true
        seekBackSeconds      = 10
        seekForwardSeconds   = 30
        controlsHideTimeout  = 4
        videoGravityMode     = .fit
        loopEnabled          = false
        shuffleEnabled       = false
        queueShuffleEnabled  = false
        defaultSection       = BrowseSection.SectionType.home.rawValue
        compactThumbnails    = false
        compactSearchCards   = false
        compactMediaLibraryCards = false
        oscilloscopeEnabled = false
        hideShorts           = false
        hideLiveShorts       = false
        hideVideoPremieres   = false
        perDeviceRecommendationsEnabled = true
        themeName            = .matrix
        appearance           = .system
        prefetchUpNextEnabled = false
        dataSaver = .cellular
        watchLaterAutoDownload = true
        deleteSavedAfterWatching = false
        enabledSections      = BrowseSection.defaultSections.map(\.type)
        historyState         = .enabled
        sponsorBlockEnabled  = true
        // Default actions mirror Android's SponsorBlockData defaults:
        //   sponsor / selfPromo → auto-skip; interaction / intro / preview / musicOfftopic → show toast; others → nothing
        sponsorBlockActions = [
            .sponsor:       .skip,
            .selfPromo:     .skip,
            .interaction:   .showToast,
            .intro:         .showToast,
            .outro:         .nothing,
            .preview:       .showToast,
            .filler:        .nothing,
            .musicOfftopic: .showToast,
            .poiHighlight:  .nothing,
        ]
        sponsorBlockMinSegmentDuration = 0
        sponsorBlockExcludedChannels   = [:]
        blockedChannels                = [:]
        preferredAudioLanguage = nil
        preferredCaptionLanguage = nil
        deArrowEnabled       = false
        audioOnlyMode        = false
        offlineAutoSaveMode  = .off
        offlineStorageLimitMB = 4096
        downloadsWiFiOnly     = false
        lowBandwidthAudioMode = false
        iCloudSyncEnabled    = false
        experimentalEDRPressGlowEnabled = true
        dynamicIslandMode     = .off
        settingsVersion      = 6
    }
}

// MARK: - Forward-compatible Codable

// The synthesized init(from:) requires ALL non-Optional properties to be present in the
// stored JSON. If any property is added, renamed, or type-changed in a new app version,
// the decode throws and SettingsStore silently resets all settings to defaults (bug #181).
//
// This custom init(from:) uses decodeIfPresent with per-field defaults so that:
//  - New fields get their default value when absent from old JSON (forward compatibility).
//  - Renamed/type-changed fields fall back to defaults rather than wiping everything.
//  - settingsVersion = 0 in old JSON signals a pre-migration store for future use.
