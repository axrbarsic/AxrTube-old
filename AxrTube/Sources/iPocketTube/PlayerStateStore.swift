#if os(iOS)
import AVFoundation
import UIKit
import Observation
import iPocketTubeCore
import OSLog

private let storeLog = Logger(subsystem: "com.void.ipockettube.app", category: "PlayerStateStore")

// MARK: - PersistentPlayerHostView

/// A UIView that owns an AVPlayerLayer for the lifetime of the app.
/// Its reference lives in PlayerStateStore, so the layer — and the AVPlayer
/// connection — survive PlayerView dismiss/re-present cycles (mini-player).
///
/// Embed it as a subview in full-screen and mini-player contexts.
/// UIView.addSubview automatically removes it from the previous parent,
/// so no explicit removeFromSuperview is needed when transplanting.
final class PersistentPlayerHostView: UIView {

    let playerLayer = AVPlayerLayer()

    var videoGravity: AVLayerVideoGravity {
        get { playerLayer.videoGravity }
        set { playerLayer.videoGravity = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

// MARK: - PlayerStateStore

/// Centralised iOS playback state for the in-app mini-player.
///
/// Owns the single `PlaybackViewModel` and `PersistentPlayerHostView` so they
/// survive PlayerView presentation/dismiss cycles. Injected as an environment
/// object at the `AppEntry` level; accessed via `@Environment(PlayerStateStore.self)`.
@MainActor
@Observable
public final class PlayerStateStore {

    // MARK: - Presentation state

    public enum Presentation: Equatable {
        case hidden
        case inline
        case miniPlayer
        case fullScreen
    }

    public private(set) var presentation: Presentation = .hidden
    /// Stable for one visit to the watch page, even as the queue changes items.
    private(set) var fullScreenRequestID: UUID?

    /// Selection belongs to the playback session, including internal queue,
    /// previous/next, and autoplay transitions. A parked item is not presented.
    var currentVideo: Video? {
        presentation == .hidden ? nil : vm.currentVideo
    }

    // MARK: - Imperative dismiss hook

    /// Set by LandscapePresenter's coordinator when a full-screen player is presented.
    /// Fired imperatively by minimize() / stop() to bypass the SwiftUI update-propagation
    /// pause that occurs when the presenting VC's view is removed from the window by
    /// UIKit's .fullScreen presentation style (so updateUIViewController never fires).
    var dismissPlayerAction: (() -> Void)?

    // MARK: - Owned objects

    /// The single PlaybackViewModel for the app. Lives for the app's lifetime.
    public let vm: PlaybackViewModel

    /// The UIView that owns the AVPlayerLayer. Never deallocated; transplanted
    /// between full-screen and mini-player containers via UIView.addSubview.
    let playerHostView: PersistentPlayerHostView
    private var lifecycleObservers: [NSObjectProtocol] = []
    private let settingsStore: SettingsStore?
    @ObservationIgnored private var lastObservedAirPlayMixingPreference: Bool?

    // MARK: - Init

    public init(api: InnerTubeAPI, settingsStore: SettingsStore? = nil) {
        self.settingsStore = settingsStore
        let vm = PlaybackViewModel(api: api, settings: settingsStore?.settings ?? AppSettings())
        self.vm = vm
        let hostView = PersistentPlayerHostView()
        hostView.playerLayer.player = vm.player
        self.playerHostView = hostView
        // Inline/mini playback never mounts PlayerView, so its scene handlers
        // cannot own the lifecycle of this app-lifetime player.
        for name in [UIApplication.willResignActiveNotification,
                     UIApplication.didEnterBackgroundNotification,
                     UIApplication.didBecomeActiveNotification] {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let name = notification.name
                MainActor.assumeIsolated {
                    guard let self, self.presentation == .inline || self.presentation == .miniPlayer else { return }
                    switch name {
                    case UIApplication.willResignActiveNotification: self.vm.handleSceneInactive()
                    case UIApplication.didEnterBackgroundNotification: self.vm.handleBackground()
                    case UIApplication.didBecomeActiveNotification: self.vm.handleForeground()
                    default: break
                    }
                }
            }
            lifecycleObservers.append(observer)
        }
        observeSettings()
    }

    private func observeSettings() {
        guard let settingsStore else { return }
        let settings = withObservationTracking {
            settingsStore.settings
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeSettings() }
        }
        let speedChanged = vm.settings.playbackSpeed != settings.playbackSpeed
        vm.updateSettings(settings)
        // Track the app-lifetime owner's observed preference independently of
        // updates to the VM copy from PlayerView and presentation changes.
        let mixes = settings.airPlayMixesWithOtherAudio
        if lastObservedAirPlayMixingPreference != mixes {
            lastObservedAirPlayMixingPreference = mixes
            vm.refreshAirPlayAudioMixingPreference(preferenceChanged: true)
        }
        if speedChanged { vm.setPlaybackSpeed(settings.playbackSpeed) }
    }

    // MARK: - Actions

    /// Load `video` (if not already loaded) and present the full-screen player.
    public func play(video: Video) {
        storeLog.notice("[PlayerStateStore] play — id=\(video.id) currentPresentation=\(String(describing: self.presentation))")
        // Stamp intended_video_id immediately — before load() runs and before the
        // breadcrumb buffer can fill. Comparing with active_video_id in a report
        // reveals prefetch-race / wrong-card-tap scenarios.
        CrashlyticsLogger.setIntendedVideo(id: video.id, title: video.title)
        // Also reload when:
        //   1. Different video — always load
        //   2. No current item — item was cleared by stop() (legacy path)
        //   3. Parked item — load() restores ownership, observers and transport.
        vm.loopsCurrentItem = false
        // Opening the watch page ends a sound-only request made in «Скачанные».
        if vm.audioForcedFor == video.id { vm.audioForcedFor = nil }
        // Re-tapping the video already in the player continues it (YouTube
        // expands the mini player); only a different or dead item reloads.
        if needsLoad(video) {
            vm.load(video: video)
        } else if !vm.isPlaying, !vm.isLoading {
            vm.togglePlayPause()
        }
        vm.applyAudioOnlyDecision()
        setPresentation(.fullScreen)
        storeLog.notice("[PlayerStateStore] play — presentation set to .fullScreen")
    }

    /// Plays `video` as sound only and stays on the current screen: the mini
    /// player appears, the watch page does not open. Used by «Скачанные».
    public func playAudio(video: Video) {
        storeLog.notice("[PlayerStateStore] playAudio — id=\(video.id)")
        CrashlyticsLogger.setIntendedVideo(id: video.id, title: video.title)
        vm.loopsCurrentItem = false
        let changeOfMode = !needsLoad(video) && !vm.requestedAudioOnlyMode
        vm.videoRequestedFor = nil
        vm.audioForcedFor = video.id
        if needsLoad(video) {
            vm.load(video: video)
        } else {
            vm.applyAudioOnlyDecision()
            // Changing format on the selected item isn't a new Play command.
            if !changeOfMode, !vm.isPlaying, !vm.isLoading { vm.togglePlayPause() }
        }
        if presentation != .fullScreen { setPresentation(.miniPlayer) }
    }

    /// Opens the watch page with the picture, even under data saver.
    public func playVideo(video: Video) {
        if !needsLoad(video), vm.requestedAudioOnlyMode || vm.isAudioOnlyMode {
            vm.loopsCurrentItem = false
            vm.setVideoWanted(true)
            setPresentation(.fullScreen)
            return
        }
        vm.audioForcedFor = nil
        vm.videoRequestedFor = video.id
        play(video: video)
        vm.applyAudioOnlyDecision()
    }

    /// Load `video` into the shared player without presenting PlayerView. The
    /// persistent AVPlayerLayer is hosted by the matching feed thumbnail, so
    /// playback remains inside the banner and no second player is created.
    public func playInline(video: Video) {
        storeLog.notice("[PlayerStateStore] playInline — id=\(video.id) currentPresentation=\(String(describing: self.presentation))")
        CrashlyticsLogger.setIntendedVideo(id: video.id, title: video.title)
        vm.loopsCurrentItem = true
        if needsLoad(video) {
            vm.load(video: video)
        } else if !vm.isPlaying, !vm.isLoading {
            vm.togglePlayPause()
        }
        setPresentation(.inline)
        storeLog.notice("[PlayerStateStore] playInline — presentation set to .inline")
    }

    private func needsLoad(_ video: Video) -> Bool {
        vm.currentVideo?.hasSamePlaybackSource(as: video) != true
            || vm.player.currentItem == nil || vm.error != nil
            || vm.player.currentItem?.status == .failed || vm.parkedVideoId != nil
    }

    private func setPresentation(_ next: Presentation) {
        guard presentation != next else { return }
        let dismiss = presentation == .fullScreen ? dismissPlayerAction : nil
        if presentation == .fullScreen { dismissPlayerAction = nil }
        fullScreenRequestID = next == .fullScreen ? UUID() : nil
        presentation = next
        dismiss?()
    }

    /// Collapse the full-screen player to the mini-player bar. Playback continues.
    func minimize() {
        storeLog.notice("[PlayerStateStore] minimize — currentPresentation=\(String(describing: self.presentation))")
        guard presentation == .fullScreen else {
            storeLog.notice("[PlayerStateStore] minimize — ignored duplicate request")
            return
        }
        setPresentation(.miniPlayer)
        storeLog.notice("[PlayerStateStore] minimize — presentation set to .miniPlayer")
    }

    /// Expand the mini-player back to full-screen.
    func expand() {
        storeLog.notice("[PlayerStateStore] expand — currentPresentation=\(String(describing: self.presentation))")
        setPresentation(.fullScreen)
        storeLog.notice("[PlayerStateStore] expand — presentation set to .fullScreen")
    }

    /// Stop playback completely and hide the player UI.
    func stop(discardItem: Bool = false) {
        storeLog.notice("[PlayerStateStore] stop — currentPresentation=\(String(describing: self.presentation))")
        guard presentation != .hidden || discardItem else {
            storeLog.notice("[PlayerStateStore] stop — ignored duplicate request")
            return
        }
        vm.stop(discardItem: discardItem)
        setPresentation(.hidden)
        storeLog.notice("[PlayerStateStore] stop — presentation set to .hidden")
    }
}
#endif
