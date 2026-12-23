#if os(iOS)
import SwiftUI
import AVFoundation
import UIKit
import iPocketTubeCore

// MARK: - Shared Now Playing accessory

// MARK: - MiniPlayerView

/// Compact bar overlaid at the bottom of MainTabView when the player is minimized.
/// Shows a live video thumbnail (the shared PersistentPlayerHostView), title,
/// channel, play/pause button, and a close button.
/// Tapping the bar expands back to full-screen.
struct MiniPlayerView: View {
    @Environment(PlayerStateStore.self) private var playerState
    @Environment(PlayerRouter.self) private var playerRouter
    let openDetails: () -> Void
    @State private var dragOffset: CGFloat = 0

    private var vm: PlaybackViewModel { playerState.vm }

    /// YouTube mini player: video, title and channel, play/pause and close,
    /// a progress line on top. Drag up opens the watch page, drag down closes.
    var body: some View {
        let video = playerState.currentVideo
        VStack(spacing: 0) {
            YTThinProgress(vm: vm).frame(height: YTThinProgress.height)
            HStack(spacing: 10) {
                Button(action: openDetails) {
                    HStack(spacing: 10) {
                        Group {
                            if vm.settings.combatMode {
                                Image(systemName: "bolt.shield.fill").foregroundStyle(.orange)
                            } else if vm.isAudioOnlyMode {
                                ThumbnailFillView(primaryURL: video?.thumbnailURL,
                                                  fallbackURLs: video?.thumbnailFallbackURLs ?? [])
                                    .overlay(alignment: .bottomLeading) {
                                        Image(systemName: "headphones")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(3)
                                            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 3))
                                            .padding(3)
                                    }
                            } else {
                                FullScreenPlayerLayerView(hostView: playerState.playerHostView, videoGravity: .resizeAspect,
                                                          ownsLayer: playerState.presentation == .miniPlayer)
                            }
                        }
                            .frame(width: 107, height: 60)
                            .background(Color.black)
                            .clipped()
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(video?.title ?? "Текущее видео")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(YTColor.primaryText)
                                .lineLimit(1)
                            Text(video?.channelTitle ?? "")
                                .font(.system(size: 12))
                                .foregroundStyle(YTColor.secondaryText)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(video?.title ?? "Текущее видео")
                .accessibilityHint("Открыть видео")
                .accessibilityIdentifier("nowPlayingAccessory.detailsButton")

                Button {
                    iPocketTubeHaptics.shared.perform(.playbackTransport)
                    vm.togglePlayPause()
                } label: {
                    Image(systemName: vm.videoEnded ? "arrow.counterclockwise" : (vm.isPlaying ? "pause.fill" : "play.fill"))
                        .font(.system(size: 20))
                        .foregroundStyle(YTColor.primaryText)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(vm.player.currentItem == nil)
                .accessibilityLabel(vm.videoEnded ? "Повторить" : (vm.isPlaying ? "Пауза" : "Воспроизвести"))
                .accessibilityIdentifier("nowPlayingAccessory.playPauseButton")

                Button {
                    iPocketTubeHaptics.shared.perform(.primaryAction)
                    playerRouter.closePlayback()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 18))
                        .foregroundStyle(YTColor.primaryText)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Закрыть")
                .accessibilityIdentifier("nowPlayingAccessory.closeButton")
            }
            .padding(.trailing, 4)
        }
        .background(YTColor.elevated)
        .offset(y: max(dragOffset, 0))
        .opacity(1 - Double(min(max(dragOffset, 0) / 120, 0.7)))
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { dragOffset = $0.translation.height }
                .onEnded { value in
                    let dy = value.translation.height
                    if dy < -40 {
                        openDetails()
                    } else if dy > 50 {
                        iPocketTubeHaptics.shared.perform(.primaryAction)
                        playerRouter.closePlayback()
                    }
                    withAnimation(.easeOut(duration: 0.2)) { dragOffset = 0 }
                }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingAccessory.bar")
    }
}
#endif
