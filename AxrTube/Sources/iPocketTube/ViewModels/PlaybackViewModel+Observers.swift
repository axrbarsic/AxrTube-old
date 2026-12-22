import AVFoundation
import os
#if canImport(UIKit)
import MediaPlayer
#endif
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - AVPlayer Observers

private enum PlaybackItemEvent: Sendable {
    case ended
    case timeJumped
    case stalled
    case failed(domain: String, code: Int)
}

/// Opaque tokens are only used by NotificationCenter's thread-safe removal API.
private struct PlaybackItemNotificationTokens: @unchecked Sendable {
    let values: [NSObjectProtocol]
}

private func playbackItemEvents(_ item: AVPlayerItem) -> AsyncStream<PlaybackItemEvent> {
    // Register synchronously, before the caller can issue a playback command.
    AsyncStream { continuation in
        let center = NotificationCenter.default
        let tokens = PlaybackItemNotificationTokens(values: [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: nil) { _ in
                continuation.yield(.ended)
            },
            center.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: item, queue: nil) { _ in
                continuation.yield(.timeJumped)
            },
            center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: nil) { _ in
                continuation.yield(.stalled)
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: nil) { note in
                let underlying = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                continuation.yield(.failed(domain: underlying?.domain ?? "AVPlayerItem", code: underlying?.code ?? 0))
            }
        ])
        continuation.onTermination = { _ in
            for token in tokens.values { center.removeObserver(token) }
        }
    }
}

extension PlaybackViewModel {

    func detachItemLifecycle() {
        itemLifecycleTask?.cancel()
        itemLifecycleTask = nil
        #if canImport(UIKit)
        recentAirPlayBufferStall = nil
        #endif
        breakWatchedContinuity()
        watchedPlayerItem = nil
        watchedGeneration = nil
        cancelPlaybackProgressWatch()
    }

    /// Transport subscriptions follow the installed AVPlayerItem, regardless of
    /// whether it came from a local file, quality switch or a fallback.
    func observeItemLifecycle(_ item: AVPlayerItem) {
        detachItemLifecycle()
        let generation = playbackGeneration
        if player.currentItem === item {
            moveWatchedOwner(to: currentVideo?.id)
            watchedPlayerItem = item
            watchedGeneration = generation
        }
        let events = playbackItemEvents(item)
        itemLifecycleTask = Task { @MainActor [weak self, weak item] in
            for await event in events {
                guard let self, let item, self.ownsPlayback(generation),
                      self.player.currentItem === item else { return }
                switch event {
                case .ended:
                    self.handlePlaybackEnd()
                case .timeJumped:
                    self.breakWatchedContinuity()
                case .stalled:
                    guard self.audioInterruptionState.allowsAutomaticPlayback else { continue }
                    #if canImport(UIKit)
                    if self.hasAirPlayAudioOutput && self.player.timeControlStatus == .playing { continue }
                    self.noteAirPlayTimelineTransition()
                    self.noteAirPlayBufferStall(for: item)
                    #endif
                    self.stallCount += 1
                    playerLog.notice("[stall] active item stalled #\(self.stallCount) at \(self.currentTime)s")
                    self.beginStallRecovery(item: item, source: "item stalled")
                case .failed(let domain, let code):
                    playerLog.error("AVPlayerItem failed before end (\(domain): \(code))")
                    if self.repairLocalTransport(item, generation: generation, seekTo: self.pendingSeekTarget) { continue }
                    self.failCurrentPlaybackItem(item, generation: generation, problem: .failedWhilePlaying)
                    return
                }
            }
        }
    }

    func setupTimeObserver() {
        guard timeObserver == nil else { return }
        let interval = CMTime(
            seconds: CaptionTranscriptPolicy.activeCueObserverInterval,
            preferredTimescale: 600
        )
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sampleWatchedPlayback()
                let seconds = time.seconds
                // Don't overwrite the slider position or trigger SponsorBlock auto-seeks
                // while the user is scrubbing. Auto-seeks call seek() → showControls() →
                // scheduleControlsHide(), which cancels and restarts the 4 s hide-timer
                // every 0.5 s, preventing controls from ever auto-hiding post-scrub.
                guard self.player.currentItem != nil, !self.isScrubbing, self.pendingSeekTarget == nil else { return }
                guard !self.sponsorBlockManager.isSkippingSegment else { return }
                // Suspend time updates during a quality-change transition: the new
                // AVPlayerItem is not yet ready and player.currentTime() may return 0
                // or a stale value. currentTime is restored by qualityItemDidBecomeReady.
                guard !self.isQualityChangePending else { return }
                let rawPositionAccepted = self.applyObservedPlaybackTime(seconds)
                // A transient receiver clock reset is not a reason to skip a
                // segment at the start of the video or move its captions.
                if rawPositionAccepted { self.checkSponsorSkip(at: self.currentTime) }
                self.updateCaptionCue(for: self.currentTime)
                if self.statsForNerdsVisible { self.updateStatsSnapshot() }
            }
        }
    }

    /// Synchronizes UI and Now Playing from the actual long-lived AVPlayer item.
    /// This is safe to call repeatedly on foreground and Downloads appearance and
    /// never installs a second periodic observer.
    func synchronizePlaybackTimeFromPlayer(reason: String) {
        guard player.currentItem != nil, !isScrubbing, !isQualityChangePending, pendingSeekTarget == nil else { return }
        let observed = player.currentTime().seconds
        applyObservedPlaybackTime(observed)
        #if canImport(UIKit)
        updateNowPlayingPlayback()
        AudioDiagnostics.shared.record(
            event: "timeline.lifecycleSync",
            decision: reason,
            player: player,
            recoveryGeneration: audioInterruptionGeneration,
            itemID: currentVideo?.id,
            commandGeneration: nowPlayingSourceState.generation
        )
        #endif
    }

    @discardableResult
    private func applyObservedPlaybackTime(_ observed: TimeInterval) -> Bool {
        #if canImport(UIKit)
        let sample = airPlayObservedPosition(observed)
        #else
        let sample = observed
        #endif
        currentTime = PlaybackPositionPolicy.reconciledObservedPosition(
            observed: sample,
            current: currentTime
        )
        return observed.isFinite && currentTime == observed
    }

    func setupRateObserver() {
        guard rateObserver == nil else { return }
        // KVO on player.rate so isPlaying stays in sync when the system externally
        // pauses the player (e.g. headphones removed, audio session interruption ends
        // without shouldResume). Without this, isPlaying stays true while the player
        // is actually silent, causing handleForeground() to re-start a ghost session.
        rateObserver = player.observe(\.rate, options: [.new]) { [weak self] observed, change in
            guard let newRate = change.newValue else { return }
            let item = observed.currentItem
            Task { @MainActor [weak self, weak item] in
                guard let self, self.player.currentItem === item else { return }
                if self.player.rate > 0, self.enforcePlaybackAuthority() {
                    #if canImport(UIKit)
                    AudioDiagnostics.shared.record(event: "rate.unauthorized.blocked",
                        decision: "interruptionOrUserPauseWins", player: self.player,
                        recoveryGeneration: self.audioInterruptionGeneration)
                    #endif
                    return
                }
                #if os(iOS)
                if LocalDubbingAudioOwnershipPolicy.shouldSuppressSourceRate(
                    localPlaybackIsActive: self.localDubbingManager.isPlaying,
                    sourceRate: newRate
                ) {
                    self.player.pause()
                    self.isPlaying = false
                    return
                }
                #endif
                // Ignore rate changes that we ourselves triggered (load/pause/resume/stop)
                // by only acting when the player goes silent unexpectedly while we
                // believed it was playing.
                //
                // Also ignore rate→0 when currentTime is within 1 s of the total
                // duration: that's the video naturally reaching its end, not a stall.
                // In that case AVFoundation will post didPlayToEndTimeNotification
                // immediately after, which calls handlePlaybackEnd() correctly.
                // Without this guard the recovery logic seeks back by ~1 s and fights
                // the natural ending, causing repeated spurious stall reports and
                // blocking the end-of-video / autoplay-next flow (crash log confirmed
                // via Crashlytics: stall #1–4 at t=15s for a 15.3 s video).
                let nearEnd = self.duration > 0 && self.currentTime >= self.duration - 1.0
                let playerWentSilent = newRate == 0 && self.isPlaying && !self.isLoading && !self.isSwappingItem
                    && !self.isQualityChangePending && !self.isHandlingAudioInterruption && !nearEnd
                if playerWentSilent {
                    // AVPlayer is allowed to publish rate=0 before iOS delivers the
                    // matching interruption notification. Classifying synchronously
                    // erased the original play intent and scheduled a stall retry that
                    // later fought the microphone session. Give the notification one
                    // short main-run-loop window; a began/reset/route event increments
                    // generation and cancels this classification causally.
                    let classificationGeneration = self.audioInterruptionGeneration
                    let playbackGeneration = self.playbackGeneration
                    let observedItem = self.player.currentItem
                    #if canImport(UIKit)
                    let startingOnAirPlay = self.hasAirPlayAudioOutput
                    self.noteAirPlayTimelineTransition()
                    AudioDiagnostics.shared.record(
                        event: "rate.zero.pendingClassification",
                        decision: "waitForSystemAudioEvent",
                        player: self.player,
                        recoveryGeneration: classificationGeneration
                    )
                    #endif
                    try? await Task.sleep(for: .milliseconds(150))
                    guard self.audioInterruptionGeneration == classificationGeneration,
                          self.ownsPlayback(playbackGeneration), self.player.currentItem === observedItem,
                          self.isPlaying,
                          self.player.rate == 0,
                          !self.isSwappingItem, !self.isQualityChangePending,
                          !self.isHandlingAudioInterruption else {
                        #if canImport(UIKit)
                        AudioDiagnostics.shared.record(
                            event: "rate.zero.classificationCancelled",
                            decision: "systemAudioEventWon",
                            player: self.player,
                            recoveryGeneration: self.audioInterruptionGeneration
                        )
                        #endif
                        return
                    }
                    #if canImport(UIKit)
                    // A dropped AirPlay route owns this episode; a stale zero
                    // from that receiver must not start playback on a speaker.
                    if startingOnAirPlay, !self.hasAirPlayAudioOutput { return }
                    if let observedItem, self.hasAirPlayAudioOutput, observedItem.status == .readyToPlay {
                        let bufferEmpty = observedItem.isPlaybackBufferEmpty
                        let recentStall = self.hasRecentAirPlayBufferStall(for: observedItem)
                        let decision = AirPlayZeroRatePolicy.decide(
                            airPlayAudioOutput: true, itemReady: true,
                            timeControl: self.player.timeControlStatus,
                            waitingReason: self.player.reasonForWaitingToPlay,
                            bufferIsEmpty: bufferEmpty, recentMatchingStall: recentStall
                        )
                        let seconds = self.player.currentTime().seconds
                        let bucket = seconds.isFinite && seconds >= 0 && seconds < 86_400
                            ? String(Int(seconds) / 5 * 5) : "unavailable"
                        AudioDiagnostics.shared.record(
                            event: "airplay.rate.zero.classified",
                            decision: "\(decision) bufferEmpty=\(bufferEmpty) itemStalled=\(recentStall) t5=\(bucket)",
                            player: self.player, recoveryGeneration: classificationGeneration
                        )
                        switch decision {
                        case .preserveUnattributedPause:
                            self.performUnattributedAirPlayPause(item: observedItem)
                            return
                        case .leavePlayerAlone:
                            return // Retain a native wait or an already-playing transport.
                        case .useExistingRecovery:
                            break
                        }
                    }
                    #endif
                    if !PlaybackLifecyclePolicy.shouldRunStallRecovery(
                        scene: self.playbackSceneState,
                        hasTrueAudioInterruption: self.isHandlingAudioInterruption,
                        isReplacingItem: self.isSwappingItem
                    ) {
                        // Side-button lock is a scene transition, not proof that the
                        // AVPlayerItem or output graph is corrupt. Keep the same item,
                        // session and play intent. Reassert the rate after a brief
                        // zero; the local AirPlay verifier may correct a proven rewind.
                        #if canImport(UIKit)
                        AudioDiagnostics.shared.record(
                            event: "rate.zero.sceneTransition",
                            decision: "preserveItemSessionNowPlaying",
                            player: self.player,
                            recoveryGeneration: classificationGeneration,
                            itemID: self.currentVideo?.id
                        )
                        #endif
                        #if canImport(UIKit)
                        let airPlayAnchor = observedItem.flatMap { self.captureLocalAirPlayResumePosition($0) }
                        #endif
                        let resumed = self.requestPlaybackStart(reason: "scene or buffer recovery")
                        #if canImport(UIKit)
                        if resumed, let airPlayAnchor, let observedItem {
                            self.verifyLocalAirPlayResumePosition(airPlayAnchor, item: observedItem)
                        }
                        self.updateNowPlayingInfo()
                        self.updateNowPlayingPlayback()
                        #endif
                        return
                    }
                    if self.audioOnlyItemActive {
                        // Progressive audio owns its range loader and retry policy.
                        // Escalating into the legacy video/HLS extractor here creates
                        // a second source owner and can replace a still-valid sparse
                        // item after a temporary range wait.
                        #if canImport(UIKit)
                        AudioDiagnostics.shared.record(
                            event: "rate.zero.progressiveAudio",
                            decision: "rangeLoaderOwnsRecovery",
                            player: self.player,
                            recoveryGeneration: classificationGeneration,
                            itemID: self.currentVideo?.id
                        )
                        #endif
                        self.requestPlaybackStart(reason: "scene or buffer recovery")
                        return
                    }
                    self.isPlaying = false
                    #if canImport(UIKit)
                    AudioDiagnostics.shared.record(
                        event: "rate.zero.confirmedStall",
                        decision: "stallRecovery",
                        player: self.player,
                        recoveryGeneration: classificationGeneration
                    )
                    #endif
                    playerLog.notice("[rateObserver] player.rate→0 while isPlaying=true — syncing isPlaying=false")
                    self.stallCount += 1
                    if self.firstRapidStallTime == nil { self.firstRapidStallTime = Date() }
                    let t = Int(self.currentTime)
                    let stallError = NSError(
                        domain: "iPocketTube.PlaybackStall",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "player.rate→0 while isPlaying=true at t=\(t)s (stall #\(self.stallCount))"]
                    )
                    playerLog.recordNonFatal(stallError, userInfo: [
                        "video_id":       self.currentVideo?.id ?? "unknown",
                        "stall_at_time":  String(t),
                        "stall_count":    String(self.stallCount),
                        "video_duration": String(Int(self.duration)),
                        "stall_trigger":  "rateObserver"
                    ])
                    #if canImport(UIKit)
                    self.updateNowPlayingPlayback()
                    #endif
                    // Weak-network aware recovery: no seek or reload while offline
                    // or while bytes still arrive, so the buffer survives drop-outs.
                    if let item = self.player.currentItem {
                        self.beginStallRecovery(item: item, source: "rateObserver")
                    }
                }
            }
        }
    }

    #if canImport(UIKit)
    func setupAirPlayObserver() {
        airPlayObserver = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, change in
            guard let self, let active = change.newValue else { return }
            Task { @MainActor [weak self] in
                guard let self, self.player.isExternalPlaybackActive == active else { return }
                AudioDiagnostics.shared.record(
                    event: "airplay.external.changed", decision: "external=\(active)", player: self.player
                )
                self.reconcileAirPlayRoute()
            }
        }
    }
    #endif
}
