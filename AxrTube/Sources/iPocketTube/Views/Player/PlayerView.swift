#if os(iOS)
import SwiftUI
import AVFoundation
import AVKit
import iPocketTubeCore
import os
import UIKit

// MARK: - PlayerView
//
// Full-screen video player.  Wraps AVKit's `VideoPlayer` and overlays
// custom controls, chapter markers, and SponsorBlock skip toasts.
// Mirrors the Android `PlaybackFragment`.

public struct PlayerView: View {
    public let video: Video
    let presentationRequestID: UUID?
    @Environment(PlayerStateStore.self) var playerState
    var vm: PlaybackViewModel { playerState.vm }
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.dismiss) var dismiss
    @Environment(SettingsStore.self) var store
    @Environment(AuthService.self) var authService
    @State var showSpeedPicker = false
    @State var showQualityPicker = false
    @State var showCaptionPicker = false
    @State var showAudioTrackPicker = false
    @State var showSleepTimerPicker = false
    @State var showMoreMenu = false
    @State var showDescriptionSheet = false
    @State var showCommentsSheet = false
    @State var showTranscript = false
    @State var slideOffset: CGFloat = 0
    @State var isTransitioning = false
    @State var channelDestination: ChannelDestination?
    @State var pipController: AVPictureInPictureController?
    @State var pipDelegate: PiPDelegate?
    @State var isPiPActive: Bool = false
    @State var isPiPPossible = false
    @State var pipPossibleObservation: NSKeyValueObservation?
    @State var pipObservationGeneration: UUID?
    enum WatchOrientationOverride { case portrait, landscape }
    @State var watchOrientationOverride: WatchOrientationOverride?
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var ownerModel = YTWatchOwnerModel()
    @State var showUpNext = false
    /// Interactive drag of the portrait watch page toward the mini player.
    @State var watchDragOffset: CGFloat = 0
    var playerLayer: AVPlayerLayer { playerState.playerHostView.playerLayer }
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.verticalSizeClass) var verticalSizeClass
    /// True while the app is backgrounded. Prevents `onDisappear` from calling
    /// `suspend()` when iOS fires it as a side-effect of backgrounding rather
    /// than actual navigation away from the player.
    @State var isInBackground = false
    /// True while this PlayerView instance is the top-most visible view.
    /// Guards scenePhase handlers so only the visible instance calls handleForeground/handleBackground,
    /// preventing ghost VMs from resuming audio when a new PlayerView is pushed on top.
    @State var isVisible = false
    /// Drives the brief "Fit" / "Fill" toast shown after a double-tap scale toggle.
    @State var scaleToast: String?
    /// Drives the brief seek-direction toast shown after a double-tap in the left/right zone.
    @State var seekToastMessage: String?
    /// Drives the quality-change toast shown after the user picks a resolution.
    @State var qualityToastMessage: String?

    /// Presentation captures the opening request, while the VM follows queue,
    /// manual navigation and autoplay. Never apply an older video's metadata
    /// to the currently playing item as a new load starts.
    var displayedVideo: Video {
        let selected = vm.currentVideo ?? video
        if let info = vm.playerInfo?.video, info.id == selected.id { return info }
        return selected
    }

    /// Scales player control icon sizes up on iPad so they're easier to tap.
    var controlScale: CGFloat {
        horizontalSizeClass == .regular ? 4.0 / 3.0 : 1.0
    }

    public init(video: Video, api: InnerTubeAPI) {
        self.init(video: video, api: api, presentationRequestID: nil)
    }

    init(video: Video, api: InnerTubeAPI, presentationRequestID: UUID?) {
        self.video = video
        self.presentationRequestID = presentationRequestID
    }

    public var body: some View {
        bodyWithLifecycleModifiers
    }

    // MARK: - Lifecycle + full player body
    // bodyWithLifecycleModifiers, makeControlsOverlay
    // → PlayerView+Lifecycle.swift

    // MARK: - Control elements
    // PlayerControlsOverlay (playPauseButton, seekButton, progressBar, etc.)
    // → PlayerView+ControlElements.swift

    // MARK: - Picker overlays + share sheet
    // qualityPickerOverlay / speedPickerOverlay / sleepTimerPickerOverlay
    // captionPickerOverlay / audioTrackPickerOverlay / presentShareSheet(url:)
    // → PlayerView+PickerOverlays.swift
}
#endif
