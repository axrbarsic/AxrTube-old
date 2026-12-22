#if os(iOS)
import SwiftUI
import iPocketTubeCore

// MARK: - YouTube watch page layout
//
// Portrait: 16:9 player on top, details and related videos below; comments
// slide over the details area while the video keeps playing above.
// Landscape (device rotated): the player alone fills the screen.
extension PlayerView {

    var watchLayout: some View {
        GeometryReader { geo in
            let isFullScreen = geo.size.width > geo.size.height
            VStack(spacing: 0) {
                // Keep the representable and its AVPlayerLayer mounted during
                // rotation; only the viewport size and chrome should change.
                playerContentView(showsOverlays: false, isFullScreen: isFullScreen)
                    .frame(height: isFullScreen ? geo.size.height : (geo.size.width * 9 / 16).rounded())
                    .clipped()
                    .overlay(alignment: .bottom) {
                        if !isFullScreen && !vm.controlsVisible {
                            YTThinProgress(vm: vm).frame(height: YTThinProgress.height)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if !isFullScreen && vm.isAudioOnlyMode && vm.requestedAudioOnlyMode && !vm.controlsVisible && watchVideo.localMediaKind != .audio {
                            Button {
                                if store.settings.combatMode { store.settings.combatMode = false }
                                else { vm.setVideoWanted(true) }
                            } label: {
                                Label(store.settings.combatMode ? "Боевой режим · Выключить" : "Только звук · Включить видео", systemImage: store.settings.combatMode ? "bolt.shield.fill" : "headphones")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(height: 32)
                                    .padding(.horizontal, 12)
                                    .background(.black.opacity(0.7), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 12)
                            .accessibilityIdentifier("player.enableVideo")
                        }
                    }
                if !isFullScreen {
                    ZStack {
                        watchDetails
                        if showDescriptionSheet {
                            ytDescriptionPanel
                                .transition(.move(edge: .bottom))
                        }
                        if showCommentsSheet {
                            YTCommentsSheet(videoID: watchVideo.id, onClose: { showCommentsSheet = false })
                                .transition(.move(edge: .bottom))
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showCommentsSheet)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showDescriptionSheet)
                }
            }
            .background(YTColor.background)
            .scaleEffect(1 - min(watchDragOffset / 1600, 0.15), anchor: .top)
            .offset(y: watchDragOffset)
            .opacity(1 - min(watchDragOffset / 900, 0.35))
            .overlay { overlayStack }
            .onChange(of: audioDownloadService.lastMessage) { _, message in
                guard let message else { return }
                vm.toastMessage = message
                audioDownloadService.lastMessage = nil
            }
        }
        .background(Color.black.ignoresSafeArea(edges: .top))
        .task(id: WatchOwnerRequest(videoID: watchVideo.id, auth: authService.authSnapshot, isCombat: store.settings.combatMode)) {
            let snapshot = authService.authSnapshot
            await ownerModel.load(video: watchVideo, api: vm.api, auth: snapshot, allowsNetwork: !store.settings.combatMode)
        }
        .onChange(of: watchVideo.id) { _, _ in
            showCommentsSheet = false
            showUpNext = false
            showDescriptionSheet = false
            showTranscript = false
        }
    }

    /// Show readiness only after the pinned library verifies this rendition.
    /// A filled playback cache is not itself an offline save.
    func ytSaveState(for video: Video) -> YTWatchDetails.SaveState {
        guard let saved = PinnedStreamLibrary.shared.entry(video.id) else { return .none }
        return saved.isComplete ? .saved : .saving(saved.progress)
    }

    private func saveFromWatch(_ video: Video, audioOnly: Bool) {
        SavedStreamService.shared.save(video, audioOnly: audioOnly) { result in
            guard watchVideo.id == video.id, let message = result.message else { return }
            vm.toastMessage = message
        }
    }

    private struct WatchOwnerRequest: Equatable {
        let videoID: String
        let auth: AuthSessionSnapshot
    var isCombat = false
    }

    var watchVideo: Video { displayedVideo }

    private var watchDetails: some View {
        let current = watchVideo
        let signedIn = authService.isSignedIn
        return YTWatchDetails(
            video: current,
            related: vm.relatedVideos,
            likeStatus: vm.likeStatus,
            owner: ownerModel.info,
            isSubscribed: ownerModel.isSubscribed,
            isSignedIn: signedIn,
            saveState: ytSaveState(for: current),
            isDownloadingAudio: audioDownloadService.isDownloading(videoID: current.id),
            actions: .init(
                like: {
                    guard signedIn else { vm.toastMessage = "Войдите, чтобы оценить видео"; return }
                    iPocketTubeHaptics.shared.perform(.primaryAction)
                    vm.like()
                },
                dislike: {
                    guard signedIn else { vm.toastMessage = "Войдите, чтобы оценить видео"; return }
                    iPocketTubeHaptics.shared.perform(.primaryAction)
                    vm.dislike()
                },
                share: {
                    if let url = URL(string: "https://www.youtube.com/watch?v=\(current.id)") {
                        presentShareSheet(url: url)
                    }
                },
                downloadVideo: {
                    saveFromWatch(current, audioOnly: vm.isAudioOnlyMode)
                },
                downloadAudio: {
                    saveFromWatch(current, audioOnly: true)
                },
                removeSaved: {
                    SavedStreamService.shared.remove(current.id)
                    vm.toastMessage = "Удалено из сохранённого"
                },
                saveToWatchLater: {
                    let api = vm.api
                    Task {
                        do {
                            try await api.addToWatchLater(videoId: current.id)
                            vm.toastMessage = "Сохранено в «Смотреть позже»"
                        } catch {
                            vm.toastMessage = "Не удалось сохранить видео"
                        }
                    }
                },
                transcript: { showTranscript = true },
                description: { showDescriptionSheet = true },
                comments: { showCommentsSheet = true },
                channel: {
                    guard let cid = ownerModel.info.channelId ?? current.channelId, !cid.isEmpty else { return }
                    NotificationCenter.default.post(name: .openChannel, object: nil, userInfo: ["channelId": cid])
                    playerState.minimize()
                },
                subscribe: {
                    iPocketTubeHaptics.shared.perform(.primaryAction)
                    let api = vm.api
                    Task {
                        if let message = await ownerModel.toggleSubscription(api: api, signedIn: signedIn) {
                            vm.toastMessage = message
                        }
                    }
                },
                selectRelated: { next in
                    iPocketTubeHaptics.shared.perform(.contentSelection)
                    playerState.play(video: next)
                }
            )
        )
        .id(current.id)
    }
}
#endif
