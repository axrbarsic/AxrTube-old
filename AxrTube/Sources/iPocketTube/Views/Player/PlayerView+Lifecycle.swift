#if os(iOS)
import SwiftUI
import AVFoundation
import AVKit
import iPocketTubeCore
import os
import UIKit

private let swipeLog = CrashlyticsLogger(category: "Player")

// MARK: - PlayerView Lifecycle
extension PlayerView {

    // MARK: - Title and back-button overlay
    //
    // Extracted from bodyWithLifecycleModifiers to keep the Swift type-checker from
    // timing out on the cumulative modifier chain in that var (compiler error:
    // "unable to type-check this expression in reasonable time").
    @ViewBuilder
    private var titleAndBackButtonOverlay: some View {
        HStack(spacing: 0) {
            let title = watchVideo.title
            Text(title)
                .font(.caption)
                .opacity(0)   // visually invisible (including emoji), accessible
                .accessibilityIdentifier("player.titleLabel")
                .accessibilityLabel(title)
                // macOS AX prunes opacity-0 elements by default — force the element
                // into the accessibility tree so XCUITest can always read it.
                .accessibilityHidden(false)
                .allowsHitTesting(false)
            // Probe stream result — only present during single-method probe runs.
            // Exposes the stream type + max resolution so StreamMethodProbeUITests
            // can read it without needing to parse device logs.
            if let result = vm.probeStreamResult {
                Text(result)
                    .font(.caption)
                    .opacity(0)
                    .accessibilityIdentifier("player.probeStreamResult")
                    .accessibilityLabel(result)
                    .accessibilityHidden(false)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, 60)
    }

    // MARK: - Player content base view
    //
    // Contains the GeometryReader / ZStack with AVLayer, controls, and iOS swipe gesture.
    // Extracted from bodyWithLifecycleModifiers so the Swift type-checker handles each
    // property in a separate inference scope (compiler error: "unable to type-check
    // this expression in reasonable time").
    func playerContentView(showsOverlays: Bool, isFullScreen: Bool = false) -> some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                // FullScreenPlayerLayerView: wraps PersistentPlayerHostView so the AVPlayerLayer
                // survives PlayerView dismiss/re-present cycles (mini-player feature).
                FullScreenPlayerLayerView(
                    hostView: playerState.playerHostView,
                    videoGravity: store.settings.videoGravityMode.avGravity,
                    ownsLayer: playerState.presentation == .fullScreen
                )
                .ignoresSafeArea()
                .accessibilityHidden(true)
                // Audio-only mode: overlay the thumbnail over the (hidden) player layer.
                // The AVPlayerLayer stays in the hierarchy so PiP attachment is undisturbed.
                if vm.isAudioOnlyMode {
                    audioOnlyThumbnailOverlay
                }

                // UIKit gesture layer above AVPlayerLayer: tap, double-tap seek,
                // hold for 2×, swipe down to the mini player (YouTube gestures).
                PlayerSwipeGestureOverlay(
                    // YouTube has no horizontal next/previous swipe on the player.
                    onSwipeLeft: {},
                    onSwipeRight: {},
                    onTap: {
                        // Suppress toggle-controls when end cards are active — taps belong to the cards.
                        if !vm.hasVisibleEndCards {
                            iPocketTubeHaptics.shared.perform(.primaryAction)
                            vm.toggleControls()
                        }
                    },
                    onDoubleTap: { normalizedX in
                        // YouTube: left half rewinds, right half fast-forwards.
                        iPocketTubeHaptics.shared.perform(.seekCommit)
                        if normalizedX < 0.5 {
                            vm.seekRelative(seconds: -Double(store.settings.seekBackSeconds))
                            seekToastMessage = "« \(store.settings.seekBackSeconds) с"
                        } else {
                            vm.seekRelative(seconds: Double(store.settings.seekForwardSeconds))
                            seekToastMessage = "\(store.settings.seekForwardSeconds) с »"
                        }
                    },
                    onTwoFingerTap: {},
                    onPanChanged: { _ in },
                    onSwipeCancelled: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            slideOffset = 0
                            watchDragOffset = 0
                        }
                    },
                    onLongPressStart: { vm.beginHoldSpeed() },
                    onLongPressEnd:   { vm.endHoldSpeed() },
                    onSwipeDown: { dismissPlayerLevel(isFullScreen: isFullScreen) },
                    onSwipeUp: {
                        if !isFullScreen { setWatchFullScreen(true) }
                    },
                    onVerticalPanChanged: { dy in
                        if !isFullScreen, !reduceMotion { watchDragOffset = max(dy, 0) }
                    },
                    // Disabled during scrubbing so the Slider can claim touches uncontested.
                    // Also disabled when controls are visible so SwiftUI buttons (Menu, etc.)
                    // receive touches directly without UIKit gesture interference.
                    isEnabled: !vm.isScrubbing && !vm.controlsVisible
                )
                .ignoresSafeArea()
                .accessibilityHidden(true)

                if vm.isLoading {
                    playbackLoadingOverlay
                }

                // Hold-to-speed badge — shown while user long-presses to boost to 2×
                if vm.isHoldingToSpeed {
                    HoldSpeedBadge()
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        .animation(.easeOut(duration: 0.15), value: vm.isHoldingToSpeed)
                }

                // Custom overlay controls
                if vm.controlsVisible {
                    makeControlsOverlay(size: geo.size, safeAreaInsets: geo.safeAreaInsets, isFullScreen: isFullScreen)
                        .ignoresSafeArea()
                        .transition(.opacity)
                        .animation(.easeInOut(duration: 0.25), value: vm.controlsVisible)
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 50)
                                .onEnded { value in
                                    let dx = value.translation.width
                                    let dy = value.translation.height
                                    guard !isTransitioning, !vm.isScrubbing,
                                          value.startLocation.y < geo.size.height - (isFullScreen ? 114 : YTScrubber.hitHeight + 40),
                                          abs(dy) > max(abs(dx), 50) else { return }
                                    if dy > 0 {
                                        dismissPlayerLevel(isFullScreen: isFullScreen)
                                    } else if !isFullScreen {
                                        setWatchFullScreen(true)
                                    }
                                }
                        )
                }

                // Error banner
                if let err = vm.error {
                    errorBanner(err)
                }

                // SponsorBlock skip toast
                sponsorSkipToast

                // Caption cue overlay — shown when a track is selected and a cue is active
                if vm.selectedCaption != nil, let cue = vm.currentCaptionCue {
                    VStack(spacing: 0) {
                        Spacer()
                        CaptionCueView(text: cue.text)
                            // When controls are visible the scrub bar + bottom controls
                            // occupy ~130pt. Push captions above that area. When controls
                            // are hidden, a small margin from the safe-area bottom is enough.
                            .padding(.bottom, vm.controlsVisible ? 130 : 24)
                            .animation(.easeInOut(duration: 0.2), value: vm.controlsVisible)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }

                // End cards — shown in the final seconds of a video.
                // Displayed regardless of controls visibility, matching official YouTube behaviour.
                if !vm.endCards.isEmpty {
                    EndCardOverlay(
                        cards: vm.endCards,
                        currentTime: vm.currentTime,
                        onSelect: { card in
                            guard let videoId = card.videoId else { return }
                            let video = Video(
                                id: videoId,
                                title: card.title,
                                channelTitle: "",
                                thumbnailURL: card.thumbnailURL
                            )
                            CrashlyticsLogger.setIntendedVideo(id: videoId, title: card.title)
                            vm.load(video: video)
                        }
                    )
                    .transition(.opacity)
                    .animation(.easeInOut(duration: 0.25), value: vm.controlsVisible)
                }

                // Stats for Nerds overlay (toggled by two-finger tap)
                if vm.statsForNerdsVisible {
                    StatsForNerdsOverlay(snapshot: vm.statsSnapshot)
                        .transition(.opacity)
                        .animation(.easeInOut(duration: 0.2), value: vm.statsForNerdsVisible)
                }

                // Picker / sheet overlays — see PlayerView+Overlays.swift.
                // The portrait watch page hosts them over the whole screen instead.
                if showsOverlays { overlayStack }
            }
            .offset(x: slideOffset)
        }
        .background(Color.black.ignoresSafeArea())
        .toast(message: $scaleToast)
        .toast(message: $seekToastMessage)
        .toast(message: $qualityToastMessage)
        .toast(message: Binding(get: { vm.toastMessage }, set: { vm.toastMessage = $0 }))
    }

    // MARK: - Full player body with lifecycle modifiers
    //
    // Extracted from body so the compiled symbol for `body` shrinks from ~16 KB to ~100 bytes.
    // All lifecycle wiring (onAppear, onChange, tvOS focus, navigation, alerts) lives here
    // as its own compiled function, keeping the type tree out of PlayerView.body.

    var bodyWithLifecycleModifiers: some View {
        // Group branches by platform so each branch has its own type-inference scope.
        // Platform-specific toolbar and nav-bar modifiers live inside each branch to
        // avoid conditional-compilation mid-chain (not allowed outside @ViewBuilder).
        Group {
            watchLayout
                .navigationBarHidden(true)
                .statusBarHidden(vm.isLandscape)
                .toolbar(.hidden, for: .tabBar)
        }
        // Always-visible title badge so XCUITest can read the current video title
        // without waiting for the controls overlay to be shown.
        // Also provides an always-accessible back button for UI automation.
        .overlay(alignment: .topLeading) {
            titleAndBackButtonOverlay
        }
        .onAppear {
            swipeLog.notice("[PlayerView] onAppear id=\(video.id)")
            isVisible = true
            // fix12: Post UIAccessibility.screenChanged so XCTest's accessibility engine
            // immediately re-checks the hierarchy after this view appears. Without this,
            // XCTest polls at ~0.25s intervals and may take 1.0-1.5s to find player.titleLabel
            // even when it is already in the tree. With this notification, XCTest wakes and
            // finds the element in the next snapshot (~0.1-0.2s). Harmless in production.
            UIAccessibility.post(notification: .screenChanged, argument: nil)
            swipeLog.notice("[orientation] onAppear — calling beginGeneratingDeviceOrientationNotifications")
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            let rawOrientation = UIDevice.current.orientation
            let physicallyLandscape: Bool
            if rawOrientation.isLandscape || rawOrientation.isPortrait {
                // OS has delivered a definitive device orientation.
                physicallyLandscape = rawOrientation.isLandscape
            } else {
                // rawOrientation is .unknown, .faceUp, or .faceDown — OS has not yet
                // delivered the first orientation notification. Fall back to the window
                // scene's interface orientation, which is always valid (it reflects the
                // status-bar orientation rather than the physical device sensor).
                let windowScene = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first
                physicallyLandscape = windowScene?.interfaceOrientation.isLandscape ?? false
                swipeLog.notice("[orientation] onAppear — rawOrientation=\(rawOrientation.rawValue) is ambiguous; using windowScene interfaceOrientation=\(windowScene?.interfaceOrientation.rawValue ?? -1)")
            }
            updateWatchOrientation(physicallyLandscape: physicallyLandscape)
            // On iOS, PlayerStateStore.play(video:) already called vm.load() before
            // presenting. Only sync current user preferences; the video is already loading.
            vm.setPlaybackSpeed(store.settings.playbackSpeed)
            vm.updateSettings(store.settings)
            vm.applyAuthSnapshot(authService.authSnapshot)
            if ProcessInfo.processInfo.arguments.contains("--uitesting-open-more-menu") {
                swipeLog.notice("[PlayerView] --uitesting-open-more-menu launch arg detected — scheduling showMoreMenu=true")
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    swipeLog.notice("[PlayerView] --uitesting-open-more-menu: setting showMoreMenu=true")
                    showMoreMenu = true
                }
            }
            // UI testing only: force-show controls and cancel the auto-hide timer so
            // the controls overlay stays on screen for the duration of the test.
            // Works correctly because vm.load() was already called from PlayerStateStore.play()
            // before this view appears, so controlsVisible was reset to false by load()
            // and we can unconditionally restore it here.
            if ProcessInfo.processInfo.arguments.contains("--uitesting-show-controls") {
                swipeLog.notice("[PlayerView] --uitesting-show-controls launch arg detected — showing controls")
                vm.showControls()
                vm.cancelControlsHide()
            }
        }
        .onDisappear {
            swipeLog.notice("[PlayerView] onDisappear id=\(video.id) isInBackground=\(isInBackground)")
            isVisible = false
            guard !isInBackground else { return }
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            // A disappearing older cover cannot reset or suspend the shared
            // player after a newer watch-page request has already opened it.
            if let presentationRequestID, let activeID = playerState.fullScreenRequestID,
               presentationRequestID != activeID {
                releasePictureInPicture()
                return
            }
            let rawOrientationOnDisappear = UIDevice.current.orientation
            swipeLog.notice("[orientation] onDisappear — rawOrientation=\(rawOrientationOnDisappear.rawValue) isLandscape was \(vm.isLandscape), playerIsActive was \(OrientationManager.shared.playerIsActive)")
            OrientationManager.shared.playerIsActive = false
            vm.isLandscape = false
            // Playback continues in either of the app's compact presentations.
            guard playerState.presentation != .miniPlayer, playerState.presentation != .inline else { return }
            // Player view is being fully dismissed — release PiP controller so the
            // next play session creates a fresh one bound to the current playerLayer.
            releasePictureInPicture()
            vm.suspend()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .inactive:
                vm.cancelScrub()
                if isVisible { vm.handleSceneInactive() }
            case .background:
                isInBackground = true
                vm.cancelScrub()
                if isVisible { vm.handleBackground() }
            case .active:
                isInBackground = false
                if isVisible { vm.handleForeground() }
            default:
                break
            }
        }
        // The persistent AVPlayerLayer survives new items and lets AVKit reuse the
        // controller after returning from PiP. Expanding an already playing mini
        // player must also attach it, without waiting for a pause/resume.
        .onChange(of: vm.isPlaying, initial: true) { _, _ in configurePictureInPicture() }
        .onChange(of: store.settings.pipEnabled) { _, enabled in
            if enabled {
                configurePictureInPicture()
            } else {
                if isPiPActive { pipController?.stopPictureInPicture() }
                releasePictureInPicture()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            let orientation = UIDevice.current.orientation
            guard isVisible, orientation.isValidInterfaceOrientation else { return }
            if orientation == .portrait, watchOrientationOverride == .portrait, !store.settings.landscapeAlwaysPlay {
                watchOrientationOverride = nil
            }
            updateWatchOrientation(physicallyLandscape: orientation.isLandscape)
        }
        .onChange(of: store.settings.landscapeAlwaysPlay) { _, _ in
            watchOrientationOverride = nil
            updateWatchOrientation(physicallyLandscape: UIDevice.current.orientation.isLandscape)
        }
        .navigationDestination(item: $channelDestination) { dest in
            ChannelView(channelId: dest.channelId, catalogContext: .standard)
        }
        // iOS follows YouTube: videos are saved only by an explicit "Download" action,
        // never automatically while watching (that competed with playback bandwidth).
        // Intercept ipockettube://seek/<seconds> links emitted by timestamp spans in
        // descriptions and comments, and forward them to the player seek function.
        .environment(\.openURL, OpenURLAction { url in
            if ["ipockettube", "smarttube"].contains(url.scheme ?? ""), url.host == "seek",
               let seconds = TimeInterval(url.lastPathComponent) {
                vm.seek(to: seconds)
                return .handled
            }
            return .systemAction
        })
    }

    // MARK: - Controls overlay

    /// Constructs the platform-appropriate `PlayerControlsOverlay` for this view.
    private func setWatchFullScreen(_ fullScreen: Bool) {
        watchDragOffset = 0
        watchOrientationOverride = fullScreen ? .landscape : .portrait
        updateWatchOrientation(physicallyLandscape: UIDevice.current.orientation.isLandscape)
    }

    private func updateWatchOrientation(physicallyLandscape: Bool) {
        let landscape: Bool
        switch watchOrientationOverride {
        case .landscape: landscape = true
        case .portrait: landscape = false
        case nil: landscape = store.settings.landscapeAlwaysPlay || physicallyLandscape
        }
        vm.isLandscape = landscape
        OrientationManager.shared.playerIsActive = landscape
    }

    private func dismissPlayerLevel(isFullScreen: Bool) {
        watchDragOffset = 0
        if isFullScreen {
            setWatchFullScreen(false)
        } else if store.settings.miniPlayerEnabled {
            playerState.minimize()
        } else {
            playerState.stop()
        }
    }

    private func configurePictureInPicture() {
        guard vm.isPlaying, pipController == nil, playerLayer.player != nil,
              store.settings.pipEnabled,
              (ProcessInfo.processInfo.arguments.contains("--uitesting-enable-pip")
                || AVPictureInPictureController.isPictureInPictureSupported()),
              let controller = AVPictureInPictureController(playerLayer: playerLayer) else { return }
        let delegate = PiPDelegate(
            onActiveChange: { active in isPiPActive = active },
            onDidStart: { vm.updateNowPlayingInfo() }
        )
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = delegate
        pipDelegate = delegate
        pipController = controller
        let generation = UUID()
        pipObservationGeneration = generation
        pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { _, change in
            let possible = change.newValue ?? false
            Task { @MainActor in
                guard pipObservationGeneration == generation else { return }
                isPiPPossible = possible
            }
        }
    }

    private func releasePictureInPicture() {
        pipObservationGeneration = nil
        pipPossibleObservation = nil
        pipController = nil
        pipDelegate = nil
        isPiPActive = false
        isPiPPossible = false
    }

    @ViewBuilder
    private func makeControlsOverlay(size: CGSize, safeAreaInsets: EdgeInsets, isFullScreen: Bool) -> some View {
        YTPlayerControls(
            isLandscape: isFullScreen,
            safeAreaInsets: safeAreaInsets,
            isFullScreen: isFullScreen,
            onToggleFullScreen: { setWatchFullScreen(!isFullScreen) },
            onMinimize: { dismissPlayerLevel(isFullScreen: isFullScreen) },
            isPiPAvailable: isPiPPossible || isPiPActive,
            isPiPActive: isPiPActive,
            onTogglePiP: {
                guard let pipController else { return }
                if isPiPActive {
                    pipController.stopPictureInPicture()
                } else if pipController.isPictureInPicturePossible {
                    pipController.startPictureInPicture()
                }
            },
            onSettings: { showMoreMenu = true },
            onCaptions: { showCaptionPicker = true },
            landscapeActions: .init(
                likeStatus: vm.likeStatus,
                likeCount: ownerModel.info.likeCountText,
                like: {
                    guard authService.isSignedIn else { vm.toastMessage = "Войдите, чтобы оценить видео"; return }
                    vm.like()
                },
                dislike: {
                    guard authService.isSignedIn else { vm.toastMessage = "Войдите, чтобы оценить видео"; return }
                    vm.dislike()
                },
                comments: { vm.cancelControlsHide(); vm.controlsVisible = false; showCommentsSheet = true },
                share: {
                    let id = watchVideo.id
                    if let url = URL(string: "https://www.youtube.com/watch?v=\(id)") { presentShareSheet(url: url) }
                },
                upNext: { vm.cancelControlsHide(); vm.controlsVisible = false; showUpNext = true }
            )
        )
    }

    // MARK: - Playback status and audio-only art

    private var playbackLoadingOverlay: some View {
        VStack(spacing: 12) {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
                .scaleEffect(1.5)
                .accessibilityLabel(Text("Loading…", bundle: .module))
            if let message = vm.retryStatusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .animation(.easeInOut(duration: 0.3), value: vm.retryStatusMessage)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: vm.isLoading)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("player.playbackLoading")
    }

    /// Shown in place of the video layer when `vm.isAudioOnlyMode == true`.
    /// The AVPlayerLayer is kept in the hierarchy (for PiP continuity) but covered by this view.
    @ViewBuilder
    var audioOnlyThumbnailOverlay: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if store.settings.combatMode {
                // Пока ролик подключается, место занимает индикатор загрузки.
                if !vm.isLoading { YTTrafficPanel(vm: vm) }
            } else if let thumb = vm.playerInfo?.video.thumbnailURL ?? vm.currentVideo?.thumbnailURL {
                GatedAsyncImage(url: thumb) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .iPocketTubeVideoPreviewAppearance()
                            .scaledToFit()
                            .frame(maxWidth: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    default:
                        audioOnlyThumbnailPlaceholder
                    }
                }
            } else {
                audioOnlyThumbnailPlaceholder
            }
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(store.settings.combatMode ? Text("Боевой режим: расход трафика") : Text("Audio only — thumbnail"))
        .accessibilityIdentifier("player.audioOnlyOverlay")
    }

    @ViewBuilder
    private var audioOnlyThumbnailPlaceholder: some View {
        // Artwork is decorative. It must never compete with playback's loading indicator.
        if !vm.isLoading {
            Image(systemName: "music.note")
                .font(.system(size: 48))
                .foregroundStyle(.white.opacity(0.6))
        }
    }
}
#endif
