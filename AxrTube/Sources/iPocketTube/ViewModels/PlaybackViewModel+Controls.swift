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
        seek(to: time, restoring: false)
    }

    /// A restore may defer the automatic start of its replacement. An explicit
    /// seek always wins and a normal scrub on an already-playing item never pauses it.
    func seek(to time: TimeInterval, restoring: Bool) {
        guard time.isFinite, let item = player.currentItem else { return }
        if !restoring { cancelAirPlayTimelineEpisode() }
        let prior = airPlaySeekOwner
        if restoring, let prior, ownsAirPlaySeek(prior) { return }
        let intended = restoring ? (pendingSeekTarget ?? time) : time
        let transfer = prior.flatMap { ownsAirPlaySeek($0) && !isQualityChangePending && usesAirPlayRoute ? $0 : nil }
        let deferred = transfer?.deferredStart
        let systemCallback = transfer?.takeVerificationCallback()
        cancelVerifiedAirPlaySeek()
        breakWatchedContinuity()
        savedPositionToRestore = nil
        let target = duration.isFinite && duration > 0 ? min(max(0, intended), duration) : max(0, intended)
        pendingSeekTarget = target
        if duration > 0, target < duration - 0.5 { videoEnded = false }
        playbackSeekDeadlineTask?.cancel()
        playbackSeekDeadlineTask = nil
        seekSequence &+= 1
        if !restoring { latestExplicitSeek = (seekSequence, target) }
        if isQualityChangePending { return }
        let sequence = seekSequence
        let generation = playbackGeneration
        if usesAirPlayRoute {
            let hold = deferred != nil || (target > 2 && (restoring || transfer?.holdsStart == true))
            let owner = AirPlaySeekOwner(item: item, generation: generation, sequence: sequence,
                                         target: target, holdsStart: hold)
            owner.deferredStart = deferred
            owner.onVerified = systemCallback
            beginVerifiedAirPlaySeek(owner)
        } else {
            issuePlaybackSeek(item, generation: generation, sequence: sequence, target: target)
        }
    }

    /// Only local seeks use AVFoundation completion as their success boundary.
    private func issuePlaybackSeek(_ item: AVPlayerItem, generation: UInt, sequence: UInt, target: TimeInterval) {
        playbackSeekDeadlineTask = Task { @MainActor [weak self, weak item] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, let item, !Task.isCancelled else { return }
            self.finishPlaybackSeek(item, generation: generation, sequence: sequence, target: target, finished: false,
                                    cancelPending: true)
        }
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self, weak item] finished in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item else { return }
                self.finishPlaybackSeek(item, generation: generation, sequence: sequence, target: target, finished: finished)
            }
        }
    }

    func finishPlaybackSeek(_ item: AVPlayerItem, generation: UInt, sequence: UInt, target: TimeInterval,
                            finished: Bool, cancelPending: Bool = false) {
        guard ownsPlayback(generation), seekSequence == sequence, player.currentItem === item,
              pendingSeekTarget != nil, airPlaySeekOwner == nil else { return }
        // A local seek may have been submitted immediately before route handoff.
        // Do not accept its late success or repair a different transport underneath it.
        if usesAirPlayRoute, !isQualityChangePending {
            playbackSeekDeadlineTask?.cancel()
            let owner = AirPlaySeekOwner(item: item, generation: generation, sequence: sequence,
                                         target: target, holdsStart: false)
            beginVerifiedAirPlaySeek(owner)
            return
        }
        if !cancelPending { playbackSeekDeadlineTask?.cancel() }
        playbackSeekDeadlineTask = nil
        guard !isQualityChangePending else { return }
        pendingSeekTarget = nil
        if cancelPending { item.cancelPendingSeeks() }
        if finished {
            let seconds = player.currentTime().seconds
            currentTime = PlaybackPositionPolicy.displayedPosition(observed: seconds.isFinite ? seconds : target,
                                                                  duration: duration)
            synchronizePlaybackTimeFromPlayer(reason: "seek completed")
        } else if !repairLocalTransport(item, generation: generation, seekTo: target), playbackSceneState == .active {
            toastMessage = String(localized: "Couldn’t jump to that position. Try again.", bundle: .module)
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
