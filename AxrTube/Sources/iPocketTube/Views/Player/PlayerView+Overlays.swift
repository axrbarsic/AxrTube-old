#if os(iOS)
import SwiftUI
import iPocketTubeCore
import os
import UIKit

// MARK: - PlayerView overlay sheets
//
// Pure-SwiftUI overlays rendered inside the player's ZStack so no UIKit
// sheet presentation fires onDisappear and tears down playback.
//
// Includes:
//   • moreMenuOverlay      — all top-bar actions + share/download
//   • descriptionOverlay   — scrollable video description
//   • commentsOverlay      — video comments list
//   • loadComments()       — async comment fetching
//   • descriptionAttributedString(_:) — URL linkification helper

extension PlayerView {

    // MARK: - Overlay stack

    /// All picker / sheet overlays rendered inside the player ZStack.
    /// Consolidating them here caps the 8-branch ModifiedContent type tree in a single
    /// compiled function, reducing __swift5_typeref size in the binary.
    @ViewBuilder var overlayStack: some View {
        if showMoreMenu {
            ytSettingsSheet
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeOut(duration: 0.2), value: showMoreMenu)
        }
        if showSpeedPicker {
            speedPickerOverlay
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeOut(duration: 0.2), value: showSpeedPicker)
        }
        if showQualityPicker {
            qualityPickerOverlay
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeOut(duration: 0.2), value: showQualityPicker)
        }
        if showCaptionPicker {
            captionPickerOverlay
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeOut(duration: 0.2), value: showCaptionPicker)
        }
        if showAudioTrackPicker {
            audioTrackPickerOverlay
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeOut(duration: 0.2), value: showAudioTrackPicker)
        }
        if showSleepTimerPicker {
            sleepTimerPickerOverlay
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeOut(duration: 0.2), value: showSleepTimerPicker)
        }
        if showTranscript {
            PlayerTranscriptPanel(
                captions: vm.captionsManager,
                videoTitle: displayedVideo.title,
                onSeek: { vm.seek(to: $0) },
                onRetry: { vm.retryLoad() },
                onDismiss: { showTranscript = false }
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .animation(.easeOut(duration: 0.2), value: showTranscript)
            .task(id: vm.currentVideo?.id) { await vm.loadCombatTranscriptIfNeeded() }
        }
        if showDescriptionSheet, descriptionUsesOverlay {
            descriptionOverlay
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeOut(duration: 0.2), value: showDescriptionSheet)
        }
        // Portrait shows comments in the details area under the player
        // (PlayerView+Watch); landscape uses the same YouTube panel over video.
        if showUpNext, vm.isLandscape {
            YTUpNextPanel(
                currentID: (displayedVideo).id,
                related: vm.relatedVideos,
                onSelect: { next in showUpNext = false; playerState.play(video: next) },
                onClose: { showUpNext = false }
            )
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .transition(.move(edge: .trailing))
        }
        if showCommentsSheet, vm.isLandscape {
            YTCommentsSheet(videoID: (displayedVideo).id, onClose: { showCommentsSheet = false })
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .transition(.move(edge: .trailing))
        }
    }

    /// The portrait iOS watch page shows the description under the player.
    private var descriptionUsesOverlay: Bool {
        vm.isLandscape
    }

    // MARK: - More menu overlay

    var moreMenuPortraitWidth: CGFloat {
        min(UIScreen.main.bounds.width, UIScreen.main.bounds.height) * 0.8
    }

    // MARK: - Description overlay

    var descriptionOverlay: some View {
        let currentVideo = displayedVideo
        let description = currentVideo.description ?? ""
        return ZStack(alignment: .bottom) {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .onTapGesture { showDescriptionSheet = false }

            VStack(spacing: 0) {
                HStack {
                    Button { showDescriptionSheet = false } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .padding(12)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Text("Описание")
                        .fontWeight(.semibold)
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }
                .padding(.horizontal, 4)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(currentVideo.title)
                            .font(.headline)
                        if !currentVideo.channelTitle.isEmpty {
                            Text(currentVideo.channelTitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if !description.isEmpty {
                            Text(descriptionAttributedString(description))
                                .font(.body)
                        } else {
                            Text("Описания нет")
                                .font(.body)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .frame(maxHeight: 400)
            }
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 8)
            .safeAreaPadding(.horizontal)
            .padding(.bottom, 8)
        }
        .ignoresSafeArea()
    }

    func descriptionAttributedString(_ string: String) -> AttributedString {
        var attributed = AttributedString(string)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return attributed
        }
        let nsString = string as NSString
        let matches = detector.matches(in: string, range: NSRange(location: 0, length: nsString.length))
        for match in matches {
            guard let range = Range(match.range, in: string),
                  let url = match.url,
                  let attrRange = Range(range, in: attributed) else { continue }
            attributed[attrRange].link = url
        }
        // Timestamp linkification: add ipockettube://seek/<seconds> links for MM:SS / HH:MM:SS spans.
        // Only applied where NSDataDetector has not already set a link (URLs take precedence).
        for (range, seconds) in findTimestamps(in: string) {
            guard let attrRange = Range(range, in: attributed) else { continue }
            if attributed[attrRange].link == nil {
                attributed[attrRange].link = URL(string: "ipockettube://seek/\(Int(seconds))")
            }
        }
        return attributed
    }

    // MARK: - Comments overlay

    // MARK: - Comments loading

    // MARK: - More menu rows
    //
    // Each row is a @ViewBuilder var so its type tree is a separate compiled function,
    // reducing moreMenuOverlay from one ~10.5 KB symbol to many ~1 KB symbols.

    var shouldShowAudioTrackInMoreMenu: Bool {
        vm.availableAudioTracks.count > 1 && !vm.controlsVisible
    }

}
#endif
