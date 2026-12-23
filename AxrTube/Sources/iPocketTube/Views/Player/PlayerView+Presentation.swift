#if os(iOS)
import SwiftUI
import AVFoundation
import AVKit
import iPocketTubeCore
import os
import UIKit

extension PlayerView {
    /// Constructs the platform-appropriate `PlayerControlsOverlay` for this view.
    func setWatchFullScreen(_ fullScreen: Bool) {
        watchDragOffset = 0
        watchOrientationOverride = fullScreen ? .landscape : .portrait
        updateWatchOrientation(physicallyLandscape: UIDevice.current.orientation.isLandscape)
    }

    func updateWatchOrientation(physicallyLandscape: Bool) {
        let landscape: Bool
        switch watchOrientationOverride {
        case .landscape: landscape = true
        case .portrait: landscape = false
        case nil: landscape = store.settings.landscapeAlwaysPlay || physicallyLandscape
        }
        vm.isLandscape = landscape
        OrientationManager.shared.playerIsActive = landscape
    }

    func dismissPlayerLevel(isFullScreen: Bool) {
        watchDragOffset = 0
        if isFullScreen {
            setWatchFullScreen(false)
        } else if store.settings.miniPlayerEnabled {
            playerState.minimize()
        } else {
            playerState.stop()
        }
    }

    func configurePictureInPicture() {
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

    func releasePictureInPicture() {
        pipObservationGeneration = nil
        pipPossibleObservation = nil
        pipController = nil
        pipDelegate = nil
        isPiPActive = false
        isPiPPossible = false
    }

    @ViewBuilder
    func makeControlsOverlay(size: CGSize, safeAreaInsets: EdgeInsets, isFullScreen: Bool) -> some View {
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

    var playbackLoadingOverlay: some View {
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
