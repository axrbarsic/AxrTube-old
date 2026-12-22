import AVFoundation
#if canImport(UIKit)
import UIKit
#endif
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "PlaybackTransport")

enum PlaybackTransportError: LocalizedError, Equatable {
    case localPreparationTimedOut, localCannotOpen, localStalled
    case startupDidNotAdvance, failedWhilePlaying, streamStalled

    var errorDescription: String? {
        switch self {
        case .localPreparationTimedOut:
            return String(localized: "The saved media took too long to open.", bundle: .module)
        case .localCannotOpen:
            return String(localized: "The saved media could not be opened.", bundle: .module)
        case .localStalled:
            return String(localized: "The saved media stopped playing.", bundle: .module)
        case .startupDidNotAdvance:
            return String(localized: "Playback did not start in time.", bundle: .module)
        case .failedWhilePlaying:
            return String(localized: "Playback could not continue.", bundle: .module)
        case .streamStalled:
            return String(localized: "Playback is still waiting for data.", bundle: .module)
        }
    }
}

extension PlaybackViewModel {
    func ownsPlayback(_ generation: UInt, videoID: String? = nil) -> Bool {
        !Task.isCancelled && playbackGeneration == generation
            && (videoID == nil || currentVideo?.id == videoID)
    }

    /// All deliberate pauses must revoke deferred starts, not just stop AVPlayer.
    func pausePlayback(reason: String) {
        breakWatchedContinuity()
        #if canImport(UIKit)
        performUserPause(reason: reason)
        #else
        cancelPlaybackProgressWatch()
        audioInterruptionState.userPaused()
        cancelStallRecovery()
        player.pause()
        isPlaying = false
        #endif
    }

    /// Invalidate work that may still complete after an async API ignored cancellation.
    func invalidatePlaybackWork() {
        cancelVerifiedAirPlaySeek()
        airPlayReturnCoordinator.reset()
        latestExplicitSeek = nil
        playbackGeneration &+= 1
        combatRecovery.cancel()
        isSwappingItem = false
        detachItemLifecycle()
        localTransportRepairTask?.cancel()
        localTransportRepairTask = nil
        localTransportRepairGeneration = nil
        localTransportRepairTarget = nil
        playbackSeekDeadlineTask?.cancel()
        playbackSeekDeadlineTask = nil
        cancelStreamTransition()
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
        seek(to: position, restoring: true)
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
                              reason: String = "media prepared",
                              sessionAlreadyActivated: Bool = false) -> Bool {
        guard !Task.isCancelled else { return false }
        if let expectedItem, player.currentItem !== expectedItem { return false }
        #if canImport(UIKit)
        observeAirPlayAudioRouteEvidence()
        #endif
        guard let item = player.currentItem, audioInterruptionState.allowsAutomaticPlayback,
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
              (sessionAlreadyActivated || activateCurrentPlaybackAudioSession(reason: reason)),
              audioInterruptionState.allowsAutomaticPlayback else {
            player.pause()
            isPlaying = false
            return false
        }
        #endif
        if usesAirPlayRoute {
            if handOffPrivateAsset(item) { return true }
            if deferStartUntilAirPlaySeek(item, rate: rate) { return false }
            player.rate = rate ?? Float(settings.playbackSpeed)
        } else {
            player.playImmediately(atRate: rate ?? Float(settings.playbackSpeed))
        }
        isPlaying = true
        watchPlaybackProgress(of: item, timeout: startupTimeout)
        return true
    }

    /// На слабой сети один сегмент боевого режима может идти дольше 15 секунд.
    var startupTimeout: Duration {
        if isFullyCached && currentItemIsProxied { return .seconds(5) }
        return .seconds(settings.combatMode ? 60 : 15)
    }

    func cancelPlaybackProgressWatch() {
        playbackProgressTask?.cancel()
        playbackProgressTask = nil
        playbackProgressItem = nil
        playbackProgressIntent = nil
    }

    /// Neither a start command nor .readyToPlay confirms advancing playback.
    /// Sample the media clock; both audio and video can advance, but even an
    /// advancing clock doesn't prove that a layer is displaying video frames.
    func watchPlaybackProgress(of item: AVPlayerItem, timeout: Duration = .seconds(15),
                               timeoutError: PlaybackTransportError = .startupDidNotAdvance) {
        guard player.currentItem === item else { return }
        let intent = audioInterruptionGeneration
        if playbackProgressTask != nil, playbackProgressItem === item, playbackProgressIntent == intent { return }
        cancelPlaybackProgressWatch()
        playbackProgressItem = item
        playbackProgressIntent = intent
        let generation = playbackGeneration
        let baseline = player.currentTime().seconds
        let initialSeekSequence = seekSequence
        playbackProgressTask = Task { @MainActor [weak self, weak item] in
            defer {
                // A cancelled watch cannot clear its replacement's state.
                if !Task.isCancelled {
                    self?.playbackProgressTask = nil
                    self?.playbackProgressItem = nil
                    self?.playbackProgressIntent = nil
                }
            }
            let clock = ContinuousClock()
            let interval = Duration.milliseconds(200)
            let started = clock.now
            var lastSample = started
            var activeWait = Duration.zero
            var reference = baseline
            var seek = initialSeekSequence
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, let item, self.ownsPlayback(generation),
                      self.player.currentItem === item, self.audioInterruptionGeneration == intent,
                      self.parkedVideoId == nil, !self.videoEnded,
                      self.audioInterruptionState.allowsAutomaticPlayback else { return }
                if item.status == .failed {
                    if self.repairLocalTransport(item, generation: generation, seekTo: self.pendingSeekTarget) { return }
                    self.failCurrentPlaybackItem(item, generation: generation, problem: .failedWhilePlaying)
                    return
                }
                let now = clock.now
                let elapsed = lastSample.duration(to: now)
                lastSample = now
                let position = self.player.currentTime().seconds
                let isSeeking = self.pendingSeekTarget != nil || self.isScrubbing || self.isSwappingItem
                    || self.isQualityChangePending
                if self.seekSequence != seek || isSeeking || !reference.isFinite || position < reference {
                    seek = self.seekSequence
                    reference = position
                } else if position.isFinite, position - reference >= 0.05, self.player.timeControlStatus == .playing {
                    self.localTransportRepairGeneration = nil
                    if !self.isPlaying {
                        self.isPlaying = true
                        #if canImport(UIKit)
                        self.updateNowPlayingPlayback()
                        #endif
                    }
                    playerLog.debug("Media clock advanced; not a first-frame measurement (\(started.duration(to: now)))")
                    return
                }
                // Lock, app suspension and an interactive drag are not startup failures.
                guard self.playbackSceneState == .active, !self.isScrubbing else { continue }
                if self.usesAirPlayRoute && isSeeking && self.pendingSeekTarget != nil &&
                   self.playbackSeekDeadlineTask != nil { continue }
                activeWait += min(elapsed, .seconds(1))
                if activeWait >= (self.usesAirPlayRoute ? max(timeout, .seconds(25)) : timeout) {
                    if self.repairLocalTransport(item, generation: generation, seekTo: self.pendingSeekTarget) { return }
                    self.failCurrentPlaybackItem(item, generation: generation, problem: timeoutError)
                    return
                }
            }
        }
    }

    /// Terminal item errors must revoke pending play and late seek/loader work.
    /// Keep the selection so the user can retry, but detach only the failed item.
    func failCurrentPlaybackItem(_ item: AVPlayerItem, generation: UInt, problem: PlaybackTransportError) {
        guard ownsPlayback(generation), player.currentItem === item, parkedVideoId == nil else { return }
        if recoverCombatItem(item) || tryAirPlayAlternative(item) { return }
        // Упавший элемент ещё стоит в плеере, пока запасной путь ищет другой
        // источник. Раньше сторож отменял этот поиск и сразу показывал ошибку.
        if exhaustiveRetryTask != nil { return }
        if item.status == .failed, let video = currentVideo, video.localFileURL == nil,
           exhaustiveRetryGeneration != generation {
            startExhaustiveRetry(video: video, error: item.error)
            return
        }
        // Preserve only system error domain/code before dropping the failed item.
        // Descriptions and userInfo can contain signed media URLs.
        if let error = item.error as NSError? {
            let domain: String
            switch error.domain {
            case AVFoundationErrorDomain, NSURLErrorDomain, NSOSStatusErrorDomain, NSPOSIXErrorDomain, NSCocoaErrorDomain:
                domain = error.domain
            default:
                domain = "Other"
            }
            playerLog.error("Terminal player item error (\(domain): \(error.code))")
        }
        invalidatePlaybackWork()
        cancelPendingStreamRecovery()
        qualityManager.cancel()
        loadTask?.cancel()
        loadTask = nil
        itemObserverTask?.cancel()
        itemObserverTask = nil
        phase2Task?.cancel()
        phase2Task = nil
        endStreamCacheSession()
        player.pause()
        item.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        moveWatchedOwner(to: nil)
        isLoading = false
        isPlaying = false
        error = problem
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = false
        updateNowPlayingPlayback()
        #endif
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
