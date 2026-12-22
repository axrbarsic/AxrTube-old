import AVFoundation

/// Куда смена качества ставит собранный элемент.
@MainActor
protocol PlaybackItemHost: AnyObject {
    var player: AVPlayer { get }
    func install(_ item: AVPlayerItem?)
}

/// Единственный владелец AVPlayer. Элемент меняется только здесь
/// (следит `Tools/check_architecture.py`), а работа привязана к `session`.
@MainActor
final class PlaybackEngine: PlaybackItemHost {
    nonisolated let player = AVPlayer()
    private(set) var session = PlaybackSession(number: 0)

    /// Завершает прежнюю сессию вместе с её задачами и начинает новую.
    @discardableResult
    func beginSession() -> PlaybackSession {
        session.end()
        session = PlaybackSession(number: session.number &+ 1)
        return session
    }

    func install(_ item: AVPlayerItem?) {
        player.replaceCurrentItem(with: item)
    }

    /// Пересобирает звуковой тракт: тот же элемент надо сначала снять.
    func reinstall(_ item: AVPlayerItem) {
        player.replaceCurrentItem(with: nil)
        player.replaceCurrentItem(with: item)
    }
}
