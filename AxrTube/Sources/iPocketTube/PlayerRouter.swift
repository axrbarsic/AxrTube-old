#if os(iOS)
import Observation
import iPocketTubeCore

/// Единственный способ начать воспроизведение: экраны, ссылки и «Поделиться» приходят сюда.
@MainActor
@Observable
public final class PlayerRouter {
    public let playbackLiveActivity: PlaybackLiveActivityController
    private let player: PlayerStateStore

    public init(playerState: PlayerStateStore, settingsStore: SettingsStore) {
        player = playerState
        playbackLiveActivity = PlaybackLiveActivityController(settingsStore: settingsStore)
    }

    /// Страница ролика. Сохранённый на телефоне ролик открывается так же.
    public func open(video: Video) { player.play(video: video) }
    /// Прямо в карточке ленты.
    public func playInline(video: Video) { player.playInline(video: video) }
    /// Только звук, без страницы ролика.
    public func playAudio(video: Video) { player.playAudio(video: video) }
    /// Страница ролика с картинкой, даже если включён «Только звук».
    public func openWithVideo(video: Video) { player.playVideo(video: video) }
    public func closePlayback() { player.stop() }
}
#endif
