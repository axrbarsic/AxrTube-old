#if os(iOS)
import Foundation
import iPocketTubeCore

// MARK: - PlayerRouter
//
// Единственная точка «открыть ролик»: лента, поиск, канал, плейлист, история,
// ссылка и Share Extension приходят сюда, а не в PlayerStateStore напрямую.
@MainActor
@Observable
public final class PlayerRouter {
    private let playerState: PlayerStateStore
    public let playbackLiveActivity: PlaybackLiveActivityController

    public init(
        playerState: PlayerStateStore,
        settingsStore: SettingsStore,
        api: InnerTubeAPI
    ) {
        self.playerState = playerState
        let playbackLiveActivity = PlaybackLiveActivityController(settingsStore: settingsStore)
        self.playbackLiveActivity = playbackLiveActivity
    }

    /// One production route owns both streamed and downloaded video playback.
    /// A local file in `video.localFileURL` is consumed by the same AVPlayer
    /// owner, so opening an offline item never starts a second audio pipeline.
    public func open(video: Video, api: InnerTubeAPI) {
        playerState.play(video: video)
    }

    /// Starts playback in the feed thumbnail without presenting PlayerView.
    /// Uses the same AVPlayer owner as full-screen and downloaded playback.
    public func playInline(video: Video) {
        playerState.playInline(video: video)
    }

    /// Sound only, without opening the watch page («Скачанные»).
    public func playAudio(video: Video) {
        playerState.playAudio(video: video)
    }

    /// Watch page with the picture, even under data saver.
    public func openWithVideo(video: Video) {
        playerState.playVideo(video: video)
    }

    public func closePlayback() {
        playerState.stop()
    }
}
#endif // os(iOS)
