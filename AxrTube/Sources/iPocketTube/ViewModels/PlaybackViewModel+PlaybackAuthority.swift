import AVFoundation
import iPocketTubeCore

extension PlaybackViewModel {
    func ownsPlayback(_ generation: UInt, videoID: String? = nil) -> Bool {
        !Task.isCancelled && playbackGeneration == generation
            && (videoID == nil || currentVideo?.id == videoID)
    }

    /// All deliberate pauses must revoke deferred starts, not just stop AVPlayer.
    func pausePlayback(reason: String) {
        #if canImport(UIKit)
        performUserPause(reason: reason)
        #else
        audioInterruptionState.userPaused()
        cancelStallRecovery()
        player.pause()
        isPlaying = false
        #endif
    }

    /// Invalidate work that may still complete after an async API ignored cancellation.
    func invalidatePlaybackWork() {
        playbackGeneration &+= 1
        streamTransitionTask?.cancel()
        streamTransitionTask = nil
        navigationTask?.cancel()
        navigationTask = nil
        pendingSeekTarget = nil
        seekSequence &+= 1
        savedPositionToRestore = nil
        cancelScrub()
        cancelStallRecovery()
    }

    func restoreWatchPositionIfNeeded() {
        guard let position = savedPositionToRestore else { return }
        savedPositionToRestore = nil
        seek(to: position)
    }

    /// An AVPlayerItem can remain unknown indefinitely on a broken stream.
    /// AsyncStream's iterator is cancellable, so the losing wait does not
    /// hold the task group open on either timeout or item replacement.
    static func waitForPlaybackItemStatus(_ item: AVPlayerItem,
                                          timeout: Duration = .seconds(10)) async -> AVPlayerItem.Status? {
        let statuses = item.statusStream
        return await withTaskGroup(of: AVPlayerItem.Status?.self) { group in
            group.addTask {
                for await status in statuses where status != .unknown { return status }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// The single rate-writing boundary for asynchronous media preparation.
    /// Returning false for a stale item must never pause the newer item.
    @discardableResult
    func requestPlaybackStart(expectedItem: AVPlayerItem? = nil, rate: Float? = nil,
                              reason: String = "media prepared") -> Bool {
        guard !Task.isCancelled else { return false }
        if let expectedItem, player.currentItem !== expectedItem { return false }
        guard player.currentItem != nil, audioInterruptionState.allowsAutomaticPlayback,
              playbackSceneState != .background || settings.backgroundPlaybackEnabled else {
            player.pause()
            isPlaying = false
            return false
        }
        #if os(iOS)
        guard !localDubbingManager.isPlaying else {
            player.pause()
            isPlaying = false
            return false
        }
        #endif
        #if canImport(UIKit)
        // Remote pause remains authoritative during its short classification
        // window, while we wait to distinguish it from a true interruption.
        guard remotePauseClassificationID == nil,
              Self.activatePlaybackAudioSession(reason: reason) else {
            player.pause()
            isPlaying = false
            return false
        }
        #endif
        player.playImmediately(atRate: rate ?? Float(settings.playbackSpeed))
        isPlaying = true
        return true
    }

    /// Last-line protection for system/KVO and legacy rate writers. It does not
    /// infer silence from quiet media, nor invent a new playback intent.
    @discardableResult
    func enforcePlaybackAuthority() -> Bool {
        guard !audioInterruptionState.allowsAutomaticPlayback else { return false }
        player.pause()
        isPlaying = false
        return true
    }
}
