import Foundation
import AVFoundation
import Observation
import os
import MediaPlayer
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

extension PlaybackViewModel: SponsorBlockDelegate {
    public func snapCurrentTime(to seconds: Double) { currentTime = seconds }
}

extension PlaybackViewModel: QualityContext {
    var streamsAudioOnlyNow: Bool { currentVideo.map(wantsAudioOnly) ?? false }
    /// Источник, который можно собрать заново в другом качестве или режиме.
    var reloadableSource: ResolvedStream? {
        if let playingSource { return playingSource.kind == .muxed ? nil : playingSource }
        return playerInfo.flatMap(ResolvedStream.init(startup:))
    }
}

extension PlaybackViewModel: QualityEventHandler {
    func loadAudioTracks(from item: AVPlayerItem) {
        audioManager.loadAudioTracks(from: item)
    }

    func qualityItemDidBecomeReady(_ item: AVPlayerItem, seekTo time: TimeInterval) {
        guard player.currentItem === item else { return }
        isQualityChangePending = false
        engine.finishPreparing()
        let userTarget = pendingSeekTarget
        let seekTarget = userTarget ?? savedPositionToRestore ?? time
        observeItemLifecycle(item)
        // The transition captured the original position before swapping items.
        // A low time tick from the replacement is not a new user command.
        if userTarget != nil || !usesAirPlayRoute || seekTarget > 0 {
            seek(to: seekTarget, restoring: userTarget == nil)
        }
        requestPlaybackStart(expectedItem: item, reason: "quality ready")
        loadAudioTracks(from: item)
        applyAudioOnlyDecision()
    }

    func qualityItemDidFail(error: Error?, quality: AppSettings.VideoQuality, hasAppliedH264Cap: Bool) async {
        guard !Task.isCancelled, settings.policy.allowsVideo else { return }
        isQualityChangePending = false
        let nsErr = (error as? NSError) ?? NSError(domain: "", code: 0)
        let action = qualityRecoveryAction(
            for: nsErr,
            quality: quality,
            hasAppliedH264Cap: hasAppliedH264Cap
        )
        switch action {
        case .retry403Recovery:
            if let video = currentVideo {
                playerLog.notice("Quality-switch 403 — looking for another source")
                startSourceSearch(video: video, error: error)
            }
        case .revertToAuto:
            playerLog.notice("Quality-switch failed — reverting selectedFormat to Auto")
            qualityManager.selectedFormat = nil
            toastMessage = "Quality unavailable — reverting to Auto"
            await qualityManager.reloadHLSItem(seekTo: currentTime, quality: .auto)
        case .retryWithH264Cap:
            guard playingSource?.kind != .files else {
                if let video = currentVideo { startSourceSearch(video: video, error: error) }
                return
            }
            playerLog.notice("Auto HLS Cannot Decode — retrying with H.264 bitrate cap")
            qualityManager.hasAppliedH264Cap = true
            toastMessage = "Adjusting quality for this device…"
            await qualityManager.reloadHLSItemH264Capped(seekTo: currentTime)
        case .fail(let e):
            pendingSeekTarget = nil
            engine.fail(e ?? PlaybackTransportError.failedWhilePlaying)
        }
    }

    // MARK: - Wrong-video detection (fix236)

    /// Fires once per `load()` cycle when `isPlaying` transitions to `true`.
    /// Compares `currentVideo.id` against `intendedVideoId` set at `load()` time.
    /// On mismatch: records a `iPocketTube.WrongVideo` non-fatal to Crashlytics and
    /// shows the user a toast so they know a report was filed automatically.
    func checkWrongVideoOnFirstPlay() {
        guard pendingWrongVideoCheck else { return }
        pendingWrongVideoCheck = false
        guard let intended = intendedVideoId,
              let active = currentVideo,
              active.id != intended else { return }
        playerLog.error("[WrongVideo] MISMATCH at readyToPlay — intended=\(intended) active=\(active.id)")
        CrashlyticsLogger.sendWrongVideoReport(
            intendedId: intended,
            intendedTitle: intendedVideoTitle ?? intended,
            activeId: active.id,
            activeTitle: active.title
        )
        toastMessage = "⚠️ Wrong video loaded — report sent"
    }
}

extension PlaybackViewModel: AudioTrackDelegate {}
