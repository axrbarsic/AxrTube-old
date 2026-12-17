import AVFoundation
import os
#if canImport(UIKit)
import MediaPlayer
#endif
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Transport Controls & Scrubbing

extension PlaybackViewModel {

    public func togglePlayPause() {
        if videoEnded {
            videoEnded = false
            seek(to: 0)
            #if canImport(UIKit)
            performUserPlay(reason: "Player Controls Replay")
            #else
            _ = audioInterruptionState.userRequestedPlay()
            requestPlaybackStart(reason: "replay")
            #endif
            showControls()
            #if canImport(UIKit)
            updateNowPlayingPlayback()
            #endif
            return
        }
        #if canImport(UIKit)
        if isPlaying {
            performUserPause(reason: "Player Controls Pause")
        } else {
            performUserPlay(reason: "Player Controls Play")
        }
        #else
        if isPlaying {
            audioInterruptionState.userPaused()
            player.pause()
            isPlaying = false
        } else {
            _ = audioInterruptionState.userRequestedPlay()
            requestPlaybackStart(reason: "play control")
        }
        #endif
        showControls()
        #if canImport(UIKit)
        updateNowPlayingPlayback()
        #endif
    }

    // MARK: - Scrubbing (slider drag)

    /// Called when the user starts dragging the progress slider.
    public func beginScrubbing() {
        guard !isScrubbing else { return }
        isScrubbing = true
        scrubTime = pendingSeekTarget ?? currentTime
    }

    /// Updates the tentative slider position without queuing seeks on every drag event.
    public func updateScrub(to time: TimeInterval) {
        guard time.isFinite else { return }
        scrubTime = time
    }

    public func commitScrub() {
        guard isScrubbing else { return }
        isScrubbing = false
        seek(to: scrubTime)
        showControls()
    }

    public func cancelScrub() {
        isScrubbing = false
    }

    /// A single pending target accumulates rapid relative seeks, rather than
    /// repeatedly seeking from an AVPlayer callback that has not arrived yet.
    public func seek(to time: TimeInterval) {
        guard time.isFinite, let item = player.currentItem else { return }
        let target = duration.isFinite && duration > 0 ? min(max(0, time), duration) : max(0, time)
        pendingSeekTarget = target
        if duration > 0, target < duration - 0.5 { videoEnded = false }
        if isQualityChangePending { return }

        seekSequence &+= 1
        let sequence = seekSequence
        let generation = playbackGeneration
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self, weak item] finished in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.ownsPlayback(generation),
                      self.seekSequence == sequence, self.player.currentItem === item else { return }
                // If quality swapped during the seek, its ready handler applies
                // the same target to the replacement.
                guard !self.isQualityChangePending else { return }
                self.pendingSeekTarget = nil
                if finished { self.synchronizePlaybackTimeFromPlayer(reason: "seek completed") }
            }
        }
    }

    public func seekRelative(seconds: TimeInterval) {
        seek(to: (pendingSeekTarget ?? currentTime) + seconds)
        showControls()
    }

    public func setPlaybackSpeed(_ speed: Double) {
        // Setting player.rate to a non-zero value on a paused AVPlayer restarts
        // playback — only apply the rate while actively playing.
        if isPlaying {
            requestPlaybackStart(rate: Float(speed), reason: "playback speed")
        }
    }

    /// Called when the user begins a long-press on the video surface (controls hidden).
    /// Temporarily boosts playback to 2× until `endHoldSpeed()` is called.
    public func beginHoldSpeed() {
        guard isPlaying, !isHoldingToSpeed else { return }
        isHoldingToSpeed = true
        requestPlaybackStart(rate: 2.0, reason: "hold speed")
        playerLog.notice("[hold-speed] began — boosting to 2×")
    }

    /// Called when the user lifts their finger after a long-press speed boost.
    /// Restores playback to the configured speed.
    public func endHoldSpeed() {
        guard isHoldingToSpeed else { return }
        isHoldingToSpeed = false
        if isPlaying {
            requestPlaybackStart(reason: "restore speed")
        }
        playerLog.notice("[hold-speed] ended — restored to \(self.settings.playbackSpeed)×")
    }
}
