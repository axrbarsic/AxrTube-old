import AVFoundation
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Weak-network stall recovery

extension PlaybackViewModel {
    /// Watches a stalled item until it plays again. Seeks in place or reloads
    /// only when the network is up and no bytes arrive (see
    /// `StallRecoveryPolicy`); while offline or on a slow link it waits, so
    /// the partly downloaded segment and the forward buffer are kept.
    /// Single-flight: a new stall on the same item reuses the running watcher.
    func beginStallRecovery(item: AVPlayerItem, source: String) {
        let generation = playbackGeneration
        guard item.status == .readyToPlay, canRecoverStall(item, generation: generation) else { return }
        // A real download (not a loopback URL that can still fetch remote
        // segments) must never enter network-based recovery.
        if currentVideo?.localFileURL?.isFileURL == true, (item.asset as? AVURLAsset)?.url.isFileURL == true {
            watchPlaybackProgress(of: item, timeout: .seconds(5), timeoutError: .localStalled)
            if player.timeControlStatus == .paused, pendingSeekTarget == nil, !isScrubbing {
                requestPlaybackStart(expectedItem: item, reason: "downloaded media stall")
            }
            return
        }
        if stallRecoveryTask != nil, stallRecoveryItem === item { return }
        stallRecoveryTask?.cancel()
        stallRecoveryItem = item
        let id = UUID()
        stallRecoveryID = id
        stallRecoveryTask = Task { @MainActor [weak self, weak item] in
            defer { self?.finishStallRecovery(id: id) }
            guard let item else { return }
            await self?.runStallRecovery(item: item, generation: generation, source: source)
        }
    }

    func cancelStallRecovery() {
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        stallRecoveryItem = nil
        stallRecoveryID = nil
    }

    private func finishStallRecovery(id: UUID) {
        guard stallRecoveryID == id else { return }
        stallRecoveryTask = nil
        stallRecoveryItem = nil
        stallRecoveryID = nil
    }

    private func runStallRecovery(item: AVPlayerItem, generation: UInt, source: String) async {
        let started = Date()
        var lastEnd = Self.bufferedEnd(of: item, at: currentTime)
        var lastGrowth = started
        var lastNudge = started
        var nudges = 0
        var lastResumeAhead: TimeInterval = -1
        // Let AVPlayer keep partial data during a long outage, but do not
        // leave a foreground session silently waiting when the budget ends.
        while !Task.isCancelled, Date().timeIntervalSince(started) < 900 {
            try? await Task.sleep(for: .seconds(1))
            guard canRecoverStall(item, generation: generation) else { return }
            if player.timeControlStatus == .playing { return }
            if isScrubbing || pendingSeekTarget != nil { continue }

            let end = Self.bufferedEnd(of: item, at: currentTime)
            if end > lastEnd + 0.05 { lastEnd = end; lastGrowth = Date() }
            let ahead = end - currentTime
            // Enough data arrived (or the network came back): resume.
            if player.rate == 0, (ahead >= 3 || item.isPlaybackLikelyToKeepUp),
               lastResumeAhead < 0 || ahead > lastResumeAhead + 0.05 {
                lastResumeAhead = ahead
                requestPlaybackStart(expectedItem: item, reason: "\(source) buffered resume")
                // If the graph does not start, continue evaluating the bounded
                // reload policy. A keep-up hint alone is not evidence of progress.
            }

            let now = Date()
            switch StallRecoveryPolicy.decide(
                networkAvailable: NetworkPathObserver.shared.isAvailable,
                secondsSinceBufferGrowth: now.timeIntervalSince(lastGrowth),
                secondsSinceLastNudge: now.timeIntervalSince(lastNudge),
                nudges: nudges,
                secondsStalled: now.timeIntervalSince(started)
            ) {
            case .wait:
                continue
            case .nudge:
                nudges += 1
                lastNudge = now
                lastGrowth = now
                let t = currentTime
                playerLog.notice("[stall] \(source): no data for \(StallRecoveryPolicy.progressWindow)s online — nudge#\(nudges) seek \(Int(t))s")
                await player.seek(
                    to: CMTime(seconds: t, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600)
                )
                guard canRecoverStall(item, generation: generation) else { return }
                requestPlaybackStart(expectedItem: item, reason: "\(source) nudge")
            case .escalate:
                // Перезагрузка выбросила бы недокачанный сегмент.
                if settings.combatMode, now.timeIntervalSince(started) < 60 { continue }
                guard exhaustiveRetryTask == nil, let video = currentVideo else { return }
                playerLog.notice("[stall] \(source): stuck online after \(nudges) nudges — reloading stream")
                let error = NSError(
                    domain: "iPocketTube.PlaybackStall", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Stall without data on a live network — stream reload"]
                )
                startExhaustiveRetry(video: video, error: error)
                return
            }
        }
        if canRecoverStall(item, generation: generation), playbackSceneState == .active,
           player.timeControlStatus != .playing, !isScrubbing, pendingSeekTarget == nil {
            failCurrentPlaybackItem(item, generation: generation, problem: .streamStalled)
        }
    }

    private func canRecoverStall(_ item: AVPlayerItem, generation: UInt) -> Bool {
        ownsPlayback(generation) && player.currentItem === item && !isQualityChangePending
            && !isSwappingItem && !videoEnded && audioInterruptionState.allowsAutomaticPlayback
            && (playbackSceneState != .background || settings.backgroundPlaybackEnabled)
    }

    static func bufferedEnd(of item: AVPlayerItem, at time: TimeInterval) -> Double {
        let ranges: [ClosedRange<Double>] = item.loadedTimeRanges.compactMap {
            let range = $0.timeRangeValue
            let lower = range.start.seconds, upper = CMTimeRangeGetEnd(range).seconds
            guard lower.isFinite, upper.isFinite, upper >= lower else { return nil }
            return lower...upper
        }
        return ContiguousPlaybackBuffer.end(at: time, ranges: ranges)
    }

    func cancelPendingStreamRecovery() {
        cancelStallRecovery()
        exhaustiveRetryTask?.cancel()
        exhaustiveRetryTask = nil
        exhaustiveRetryID = nil
    }

    func startExhaustiveRetry(video: Video, error: Error?) {
        if settings.combatMode { scheduleCombatRecovery(); return }
        exhaustiveRetryTask?.cancel()
        let generation = playbackGeneration
        exhaustiveRetryGeneration = generation
        let id = UUID()
        exhaustiveRetryID = id
        exhaustiveRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.exhaustiveRetryID == id {
                    self.exhaustiveRetryID = nil
                    self.exhaustiveRetryTask = nil
                }
            }
            guard self.ownsPlayback(generation, videoID: video.id) else { return }
            if !self.isLoading, self.currentTime > 0 {
                self.savedPositionToRestore = self.pendingSeekTarget ?? self.currentTime
            }
            self.isLoading = true
            await self.exhaustiveRetry(video: video, originalError: error)
        }
    }

}
