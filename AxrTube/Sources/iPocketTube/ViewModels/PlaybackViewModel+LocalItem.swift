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
    func playLocalItem(_ item: AVPlayerItem, video: Video, label: String,
                       readinessTimeout: Duration = .seconds(10), resetRecommendations: Bool = true) {
        item.audioTimePitchAlgorithm = .spectral
        let generation = playbackGeneration
        itemObserverTask?.cancel()
        player.pause()
        isPlaying = false
        isLoading = true
        player.replaceCurrentItem(with: item)
        observeItemLifecycle(item)
        #if canImport(UIKit)
        setupRemoteCommandCenter()
        #endif
        itemObserverTask = Task { [weak self] in
            let status = await Self.waitForPlaybackItemStatus(item, timeout: readinessTimeout)
            guard let self, self.ownsPlayback(generation, videoID: video.id),
                  self.player.currentItem === item else { return }
            guard status == .readyToPlay else {
                if status == .failed, self.recoverInstalledFileAtStartup(item, generation: generation) {
                    return
                }
                let problem: PlaybackTransportError = status == nil ? .localPreparationTimedOut : .localCannotOpen
                self.failCurrentPlaybackItem(item, generation: generation, problem: problem)
                return
            }
            playerLog.notice("[benchmark] readyToPlay — local asset")
            self.restoreWatchPositionIfNeeded()
            self.loadAudioTracks(from: item)
            self.isLoading = false
            self.applyAudioOnlyDecision()
            // Don't queue a start before readiness. An explicit pause made while
            // preparing is also checked here before creating a new play request.
            self.requestPlaybackStart(expectedItem: item, reason: "local asset ready")
            #if canImport(UIKit)
            self.updateNowPlayingPlayback()
            #endif
        }
        // Downloaded videos have no related videos — clear any stale state from a
        // previous YouTube session so autoplay does not fire a YouTube video when
        // the download ends. (Bug #224: wrong video played after local file ends.)
        if resetRecommendations {
            relatedVideos = []
            hasNext = false
        }
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = true
        updateNowPlayingInfo()
        #endif
        playerLog.notice("[loadAsync] local playback: \(label)")
    }

    /// Reopen only the very same readable file selected for offline playback.
    /// Do not route an early failure for a cache proxy or online asset here.
    @discardableResult
    func recoverInstalledFileAtStartup(_ item: AVPlayerItem, generation: UInt) -> Bool {
        guard player.currentItem === item, ownsPlayback(generation),
              audioInterruptionState.allowsAutomaticPlayback, !currentItemIsProxied,
              let assetURL = (item.asset as? AVURLAsset)?.url, assetURL.isFileURL,
              let installedURL = currentVideo?.localFileURL, installedURL.isFileURL,
              assetURL.standardizedFileURL == installedURL.standardizedFileURL,
              FileManager.default.isReadableFile(atPath: installedURL.path) else { return false }
        return repairLocalTransport(item, generation: generation, seekTo: pendingSeekTarget)
    }

    /// One graph rebuild per stalled playback attempt. This reopens only the
    /// installed file or the same fully cached loopback session. It does not
    /// select a different source or cause a deliberately paused item to play.
    @discardableResult
    func repairLocalTransport(_ item: AVPlayerItem, generation: UInt, seekTo requestedPosition: TimeInterval?) -> Bool {
        guard ownsPlayback(generation), player.currentItem === item,
              playbackSceneState == .active, !isQualityChangePending, !videoEnded,
              parkedVideoId == nil, let video = currentVideo, let url = (item.asset as? AVURLAsset)?.url else { return false }
        let downloadedFile = url.isFileURL && video.localFileURL?.isFileURL == true
        let localCache = currentItemIsProxied && isFullyCached
        guard downloadedFile || localCache else { return false }
        if localTransportRepairTask != nil {
            if let requestedPosition, requestedPosition.isFinite {
                localTransportRepairTarget = (requestedPosition, seekSequence)
            }
            return true
        }
        guard localTransportRepairGeneration != generation else { return false }
        localTransportRepairGeneration = generation
        localTransportRepairTarget = requestedPosition.map { ($0, seekSequence) }
        localTransportRepairTask = Task { @MainActor [weak self, weak item] in
            var replacedItem = false
            defer {
                if !Task.isCancelled {
                    self?.localTransportRepairTask = nil
                    self?.localTransportRepairTarget = nil
                    if !replacedItem { self?.localTransportRepairGeneration = nil }
                }
            }
            let repairedURL = downloadedFile ? url : await HLSCachingProxy.shared.checkedLocalPlaybackURL(for: url)
            guard let self, let item, self.ownsPlayback(generation, videoID: video.id), self.player.currentItem === item,
                  !self.isQualityChangePending, self.playbackSceneState == .active else { return }
            guard let repairedURL else {
                self.failCurrentPlaybackItem(item, generation: generation, problem: .streamStalled)
                return
            }
            // A newer seek wins even if it already finished while the listener
            // was being checked; never replay an older requested position.
            let target = self.localTransportRepairTarget
            let preservedPosition = self.pendingSeekTarget
                ?? (target?.sequence == self.seekSequence ? target?.position : nil) ?? self.currentTime
            self.playbackSeekDeadlineTask?.cancel()
            self.playbackSeekDeadlineTask = nil
            self.seekSequence &+= 1
            self.pendingSeekTarget = nil
            item.cancelPendingSeeks()
            self.savedPositionToRestore = preservedPosition.isFinite ? max(0, preservedPosition) : nil
            let replacement = AVPlayerItem(url: repairedURL)
            replacement.preferredForwardBufferDuration = item.preferredForwardBufferDuration
            replacement.preferredMaximumResolution = item.preferredMaximumResolution
            replacement.preferredPeakBitRate = item.preferredPeakBitRate
            replacement.audioMix = item.audioMix
            replacement.videoComposition = item.videoComposition
            replacedItem = true
            self.playLocalItem(replacement, video: video, label: "local transport recovery", resetRecommendations: false)
        }
        return true
    }
}
