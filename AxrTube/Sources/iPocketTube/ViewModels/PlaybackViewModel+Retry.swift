import AVFoundation
import os
import MediaPlayer
import iPocketTubeCore

extension PlaybackViewModel {
    /// User-initiated retry after all automatic fallbacks have been exhausted.
    /// Resets the retry guard and reloads the current video from scratch.
    public func retryLoad() {
        guard let video = currentVideo else { return }
        // «Повторить» продолжает с места остановки, а не с последней записи истории.
        if settings.policy.keepsSource, !video.isLive {
            let position = pendingSeekTarget ?? savedPositionToRestore ?? currentTime
            modeResumePosition = position > 0 ? position : modeResumePosition
        }
        invalidatePlaybackWork()
        let session = session
        route.interruption.selectedItem()
        parkedVideoId = nil
        videoLoadStartedAt = Date()
        timeToPlayMs = 0
        qualityManager.cancel()
        detachItemLifecycle()
        isQualityChangePending = false
        cancelPendingStreamRecovery()
        sourceAttempts = StreamAttempts()
        playingSource = nil
        loadTask?.cancel()
        engine.prepare()
        loadTask = session.run { [weak self] in
            try await session.wait { await VideoPreloadCache.shared.invalidatePlayerInfo(for: video.id) }
            try await self?.loadAsync(video: video, session: session)
        }
    }
}
