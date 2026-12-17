import AVFoundation
#if canImport(UIKit)
import UIKit
#endif
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Local playback (downloaded files and saved streams)

extension PlaybackViewModel {
    /// Plays an item that needs no YouTube metadata request: a downloaded file
    /// or a saved stream served by the local cache proxy.
    func playLocalItem(_ item: AVPlayerItem, video: Video, label: String) {
        item.audioTimePitchAlgorithm = .spectral
        let generation = playbackGeneration
        itemObserverTask?.cancel()
        itemObserverTask = Task { [weak self] in
            let status = await Self.waitForPlaybackItemStatus(item) ?? .failed
            guard let self, self.ownsPlayback(generation, videoID: video.id),
                  self.player.currentItem === item else { return }
            switch status {
            case .readyToPlay:
                playerLog.notice("[benchmark] readyToPlay — local-file — videoId=\(video.id) title=\(video.title)")
                self.restoreWatchPositionIfNeeded()
                self.loadAudioTracks(from: item)
                self.isLoading = false
            case .failed:
                playerLog.error("❌ local-file AVPlayerItem failed: \(String(describing: item.error))")
                self.isLoading = false
                self.isPlaying = false
                self.error = item.error ?? NSError(
                    domain: "iPocketTube.LocalPlayback", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Не удалось открыть сохранённое видео."]
                )
            case .unknown:
                break
            @unknown default:
                break
            }
        }
        player.replaceCurrentItem(with: item)
        observeItemLifecycle(item)
        #if canImport(UIKit)
        setupRemoteCommandCenter()
        #endif
        requestPlaybackStart(expectedItem: item, reason: "local-file playback")
        // Downloaded videos have no related videos — clear any stale state from a
        // previous YouTube session so autoplay does not fire a YouTube video when
        // the download ends. (Bug #224: wrong video played after local file ends.)
        relatedVideos = []
        hasNext = false
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = true
        updateNowPlayingInfo()
        #endif
        playerLog.notice("[loadAsync] local playback: \(label)")
    }
}
