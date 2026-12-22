import AVFoundation
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Weak-network stream cache

extension PlaybackViewModel {
    /// Local proxy URL for VOD HLS, or the origin URL when the cache does not
    /// apply (live, AirPlay — the receiver cannot reach the phone's loopback —
    /// or the loopback server failed to start).
    func streamCachePlaybackURL(
        for video: Video, masterURL: URL, headers: [String: String], isHLS: Bool, maxHeight: Int,
        audioOnly: Bool, formats: [VideoFormat] = []
    ) async -> URL {
        let generation = playbackGeneration
        guard ownsPlayback(generation, videoID: video.id) else { return masterURL }
        ensureCacheProgressUpdates()
        if isHLS, !video.isLive, usesAirPlayRoute {
            returnFromExternalVideoID = video.id
            airPlayReturnCoordinator.rememberLocalAudioOnly(audioOnly, videoID: video.id, generation: generation)
        }
        guard isHLS, !video.isLive, !usesAirPlayRoute else {
            endStreamCacheSession()
            return masterURL
        }
        let local = await HLSCachingProxy.shared.startSession(
            videoID: video.id, masterURL: masterURL, headers: headers,
            preferredMaxHeight: maxHeight > 0 ? maxHeight : nil,
            audioOnly: audioOnly, fileMaster: DirectFileHLS.master(formats: formats)
        )
        guard ownsPlayback(generation, videoID: video.id), !usesAirPlayRoute else {
            if let local { await HLSCachingProxy.shared.endSession(matching: local) }
            return masterURL
        }
        if let local {
            streamCacheDirectSource = (masterURL, headers)
            return local
        }
        streamCacheDirectSource = nil
        playerLog.notice("[stream-cache] loopback unavailable — playing origin directly")
        return masterURL
    }

    /// Keeps the progress bar's layers live: the disk layer is pushed by the
    /// proxy the moment a segment is saved; the in-memory buffer (used only
    /// without the cache) is sampled 4× a second.
    func ensureCacheProgressUpdates() {
        guard cacheProgressTask == nil else { return }
        cacheProgressTask = Task { @MainActor [weak self] in
            let updates = await HLSCachingProxy.shared.progressUpdates()
            for await progress in updates {
                guard let self else { return }
                self.applyCacheProgress(progress)
            }
        }
        bufferSampleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshBufferedRanges()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    var currentItemIsProxied: Bool {
        (player.currentItem?.asset as? AVURLAsset)?.url.host == "127.0.0.1"
    }

    private func applyCacheProgress(_ progress: StreamCacheProgress?) {
        let installed = (player.currentItem?.asset as? AVURLAsset)?.url
        let sessionID = installed?.path.split(separator: "/").first.map(String.init)
        let shown = installed?.host == "127.0.0.1" && sessionID != nil && progress?.sessionID == sessionID
            ? progress : nil
        let ranges = shown?.ranges ?? []
        let complete = shown?.isComplete ?? false
        if cachedTimeRanges != ranges { cachedTimeRanges = ranges }
        if isFullyCached != complete { isFullyCached = complete }
        if let shown { prefetchUpNextIfReady(shown) }
        // A saved video downloading through the player reports its progress.
        if let id = currentVideo?.id, shown != nil, let configured = installedProxyMode,
           configured.path == installed?.path, PinnedStreamLibrary.shared.entry(id) != nil {
            let fraction = cachedFraction
            // A newly installed audio-only item can fill its cache before it
            // is ready. Never mark it as a fully cached video based on the UI.
            let audioOnly = configured.audioOnly
            Task {
                await PinnedStreamLibrary.shared.updateFromPlayback(
                    id, progress: fraction, isComplete: complete, audioOnlySession: audioOnly
                )
            }
        }
    }

    /// Opt-in («Загружать следующее видео»): once the current video is safe
    /// (fully cached or 3+ minutes ahead of the playhead), download the
    /// first minute of the next «Далее» video.
    private func prefetchUpNextIfReady(_ progress: StreamCacheProgress) {
        guard !settings.combatMode, settings.prefetchUpNextEnabled, let current = currentVideo,
              upNextPrefetchedFor != current.id else { return }
        let ahead = progress.ranges.first { $0.contains(currentTime) }.map { $0.upperBound - currentTime } ?? 0
        guard progress.isComplete || ahead >= 180 else { return }
        upNextPrefetchedFor = current.id
        let api = api
        let maxHeight = settings.preferredQuality == .auto ? nil : settings.preferredQuality.maxHeight
        combatHeadTask?.cancel()
        combatHeadTask = Task { [weak self] in
            guard let next = await self?.upNextCandidate(), next.id != current.id, !next.isLive,
                  let info = try? await api.fetchStartupPlayerInfo(videoId: next.id),
                  let hls = info.hlsURL, !Task.isCancelled else { return }
            playerLog.notice("[stream-cache] prefetching up next \(next.id)")
            await HLSCachingProxy.shared.prefetchHead(
                videoID: next.id, masterURL: hls,
                headers: [
                    "User-Agent": InnerTubeClients.Web.userAgent,
                    "Origin": "https://www.youtube.com",
                    "Referer": "https://www.youtube.com/",
                ],
                preferredMaxHeight: maxHeight, fileMaster: DirectFileHLS.master(formats: info.formats),
                mayContinue: { !Task.isCancelled && NetworkPathObserver.shared.isAvailable }
            )
        }
    }

    /// What «Далее» would play: the next queue item, else the first suggestion.
    func upNextCandidate() async -> Video? {
        if let index = currentVideo?.playlistIndex, currentVideo?.playlistId == CurrentQueueStore.playlistID,
           let next = await currentQueue.videoAt(index: index + 1) {
            return next
        }
        return relatedVideos.first
    }

    /// Share of the current video that is on disk (0…1), as on the bar.
    var cachedFraction: Double {
        guard duration > 0 else { return 0 }
        if isFullyCached { return 1 }
        return min(cachedTimeRanges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } / duration, 1)
    }

    /// Plays a previously cached or saved stream without YouTube metadata —
    /// used offline or when the metadata request fails.
    func playSavedStreamIfAvailable(_ video: Video, generation: UInt,
                                    seekTo: TimeInterval? = nil) async -> Bool {
        let sourceItem = player.currentItem
        let seekAtRequest = seekSequence
        let anchorAtRequest = airPlayHandoffPosition()
        guard ownsPlayback(generation, videoID: video.id), !usesAirPlayRoute,
              let data = await StreamSegmentCache.shared.named(video: video.id, name: StreamSource.fileName),
              ownsPlayback(generation, videoID: video.id), !usesAirPlayRoute,
              seekTo == nil || player.currentItem === sourceItem,
              let source = try? JSONDecoder().decode(StreamSource.self, from: data) else { return false }
        let audioOnly = wantsAudioOnly(video)
        guard let local = await HLSCachingProxy.shared.startSession(
            videoID: video.id, masterURL: source.master, headers: source.headers,
            preferredMaxHeight: nil, audioOnly: audioOnly, cacheOnly: settings.combatMode
        ) else { return false }
        guard ownsPlayback(generation, videoID: video.id), !usesAirPlayRoute,
              seekTo == nil || player.currentItem === sourceItem else {
            await HLSCachingProxy.shared.endSession(matching: local)
            return false
        }
        if let seekTo {
            let newSeek = seekSequence != seekAtRequest
            guard let target = AirPlayReturnCoordinator.handoffPosition(
                pending: pendingSeekTarget, trusted: airPlayHandoffPosition() ?? (newSeek ? nil : anchorAtRequest),
                captured: seekTo, observed: player.currentTime().seconds, newSeek: newSeek
            ) else {
                await HLSCachingProxy.shared.endSession(matching: local)
                return false
            }
            savedPositionToRestore = target
        }
        ensureCacheProgressUpdates()
        streamCacheDirectSource = (source.master, source.headers)
        noteConfiguredProxy(local, audioOnly: audioOnly)
        isLoading = true
        if let known = video.duration, known > 0 { duration = known }
        let item = AVPlayerItem(asset: AVURLAsset(url: local))
        item.preferredForwardBufferDuration = PlaybackBufferPolicy.steadyForwardBuffer(audioOnly: audioOnly)
        playLocalItem(item, video: video, label: "saved stream \(video.id)", resetRecommendations: seekTo == nil)
        return true
    }

    private func refreshBufferedRanges() {
        if mobilePath.observe(isMobile: NetworkPathObserver.shared.isMobile,
                              isForeground: playbackSceneState == .active, now: Date()),
           settings.dataSaver == .cellular { applyAudioOnlyDecision() }
        let buffered: [ClosedRange<Double>] = currentItemIsProxied ? [] : (player.currentItem?.loadedTimeRanges ?? []).compactMap {
            let r = $0.timeRangeValue
            let start = CMTimeGetSeconds(r.start), end = CMTimeGetSeconds(CMTimeRangeGetEnd(r))
            return start.isFinite && end.isFinite && end > start ? start...end : nil
        }
        if bufferedTimeRanges != buffered { bufferedTimeRanges = buffered }
        // An item swap (AirPlay, fallback) must drop the disk layer at once.
        if !currentItemIsProxied, !cachedTimeRanges.isEmpty || isFullyCached {
            cachedTimeRanges = []
            isFullyCached = false
        }
    }

    // MARK: Data saver (audio only)

    /// Sound only for `video`: the user's per-video choice wins, otherwise
    /// «Экономия трафика» decides (always, or on a mobile network).
    func wantsAudioOnly(_ video: Video) -> Bool {
        if settings.combatMode { return true }
        if audioForcedFor == video.id { return true }
        return DataSaverPolicy.streamsAudioOnly(
            mode: settings.dataSaver, audioOnlySetting: settings.audioOnlyMode,
            onMobileNetwork: mobilePath.settled ?? NetworkPathObserver.shared.isMobile,
            videoRequested: videoRequestedFor == video.id
        )
    }

    /// A session's path is its unique ID; the listener port can change during
    /// foreground recovery. An unrelated local URL must never inherit this receipt.
    func noteConfiguredProxy(_ url: URL, audioOnly: Bool) {
        installedProxyMode = url.host == "127.0.0.1" ? (url.path, audioOnly) : nil
    }

    /// Preserve the request even if no ready item exists yet. Readiness of
    /// *every* primary/saved/quality item reconciles it against the actual route.
    func applyAudioOnlyDecision(userRequestedMode: Bool = false) {
        if settings.combatMode {
            requestedAudioOnlyMode = true
            isAudioOnlyMode = true
            return
        }
        guard let video = currentVideo else {
            requestedAudioOnlyMode = settings.audioOnlyMode || settings.dataSaver == .always
            isAudioOnlyMode = requestedAudioOnlyMode
            return
        }
        let wanted = video.localMediaKind == .audio || wantsAudioOnly(video)
        let external = usesAirPlayRoute
        let wasReceiverSource = returnFromExternalVideoID == video.id
        let localReturnBlocked = isHandlingAudioInterruption || audioInterruptionState.externalRouteWasLost
        if userRequestedMode, wasReceiverSource {
            if wanted != requestedAudioOnlyMode, let id = airPlayReturnCoordinator.transition,
               modeRebuildID == id { cancelStreamTransition() }
            airPlayReturnCoordinator.requestMode(videoID: video.id, generation: playbackGeneration,
                from: requestedAudioOnlyMode, to: wanted, onPhone: !external && !localReturnBlocked)
        }
        requestedAudioOnlyMode = wanted
        let url = (player.currentItem?.asset as? AVURLAsset)?.url
        let receipt = url?.host == "127.0.0.1" && installedProxyMode?.path == url?.path
            ? installedProxyMode?.audioOnly : nil
        // For direct/nonproxy media the toggle is presentation-only. A bare
        // local audio file cannot be turned into a video by changing a setting.
        if player.currentItem == nil || (!isLoading && !isQualityChangePending) {
            isAudioOnlyMode = receipt ?? wanted
        }
        // A receiver cannot make a loopback item ready. Escape immediately;
        // ordinary audio/video changes instead wait for the owning item.
        let mustLeaveLoopback = external && currentItemIsProxied
        if isHandlingAudioInterruption, external || wasReceiverSource {
            suspendAirPlayLocalReturn()
            return
        }
        guard parkedVideoId == nil, modeRebuildID == nil,
              mustLeaveLoopback || (!isLoading && !isQualityChangePending && player.currentItem?.status == .readyToPlay)
        else { return }
        let leavingExternal = wasReceiverSource && airPlayReturnCoordinator.shouldReturnToLocal(
            videoID: video.id, generation: playbackGeneration, audioOnly: wanted,
            external: external, interrupted: localReturnBlocked
        )
        guard mustLeaveLoopback || (receipt != nil && receipt != wanted) || leavingExternal else { return }
        if mustLeaveLoopback {
            returnFromExternalVideoID = video.id
            airPlayReturnCoordinator.rememberLocalAudioOnly(wanted, videoID: video.id, generation: playbackGeneration)
        }
        scheduleStreamTransition(video: video, returningFromExternal: leavingExternal)
    }

    /// Release ownership synchronously even if a cancelled builder has not
    /// returned. Its late completion cannot clear a subsequently acquired ID.
    func cancelStreamTransition() {
        if let id = modeRebuildID { airPlayReturnCoordinator.finish(id, installedMode: nil) }
        streamTransitionTask?.cancel()
        streamTransitionTask = nil
        modeRebuildID = nil
    }

    private func scheduleStreamTransition(video: Video, returningFromExternal: Bool) {
        cancelPlaybackProgressWatch()
        cancelPendingStreamRecovery()
        cancelStreamTransition()
        qualityManager.cancel()
        let generation = playbackGeneration
        let id = UUID()
        modeRebuildID = id
        if returningFromExternal { airPlayReturnCoordinator.begin(id) }
        let requested = requestedAudioOnlyMode
        let external = usesAirPlayRoute
        let startingSeek = seekSequence
        let startPosition = pendingSeekTarget ?? savedPositionToRestore ?? airPlayHandoffPosition() ?? currentTime
        streamTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.modeRebuildID == id {
                    if returningFromExternal {
                        let installed = self.currentItemIsProxied && !self.usesAirPlayRoute ? self.installedProxyMode?.audioOnly : nil
                        self.airPlayReturnCoordinator.finish(id, installedMode: installed)
                        if installed != nil { self.returnFromExternalVideoID = nil }
                    }
                    self.modeRebuildID = nil
                    if self.ownsPlayback(generation, videoID: video.id),
                       (self.requestedAudioOnlyMode != requested || self.usesAirPlayRoute != external) {
                        self.applyAudioOnlyDecision()
                    }
                }
            }
            guard self.ownsPlayback(generation, videoID: video.id) else { return }
            if returningFromExternal, !self.airPlayReturnCoordinator.shouldReturnToLocal(videoID: video.id,
                generation: generation, audioOnly: requested, external: self.usesAirPlayRoute,
                interrupted: self.isHandlingAudioInterruption || self.audioInterruptionState.externalRouteWasLost) { return }
            // Several taps can coalesce before this task even begins. Never
            // tear down a perfectly good session if the user came back to it.
            if !returningFromExternal, !self.usesAirPlayRoute,
               let installed = self.installedProxyMode,
               let url = (self.player.currentItem?.asset as? AVURLAsset)?.url,
               url.host == "127.0.0.1", installed.path == url.path,
               installed.audioOnly == self.wantsAudioOnly(video) { return }
            guard let position = AirPlayReturnCoordinator.handoffPosition(
                pending: self.pendingSeekTarget, trusted: self.savedPositionToRestore ?? self.airPlayHandoffPosition(),
                captured: startPosition, observed: self.player.currentTime().seconds,
                newSeek: self.seekSequence != startingSeek
            ) else { return }
            if self.playerInfo?.hlsURL != nil {
                await self.reloadHLSItem(seekTo: position, quality: self.settings.preferredQuality)
            } else if !self.usesAirPlayRoute {
                _ = await self.playSavedStreamIfAvailable(video, generation: generation, seekTo: position)
            } else if let source = self.streamCacheDirectSource {
                // A saved stream may not have PlayerInfo; its stored origin is
                // the only valid alternative to a phone-local AirPlay URL.
                let previous = (self.player.currentItem?.asset as? AVURLAsset)?.url
                let asset = AVURLAsset(url: source.url, options: ["AVURLAssetHTTPHeaderFieldsKey": source.headers])
                self.savedPositionToRestore = position > 0 ? position : nil
                self.playLocalItem(AVPlayerItem(asset: asset), video: video, label: "AirPlay origin", resetRecommendations: false)
                if let previous { await HLSCachingProxy.shared.endSession(matching: previous) }
            }
        }
    }

    /// Per-video switch from the player: picture on or off for this video.
    func setVideoWanted(_ wanted: Bool) {
        guard !settings.combatMode else { return }
        guard let video = currentVideo else { return }
        let id = video.id
        guard video.localMediaKind != .audio else {
            applyAudioOnlyDecision()
            return
        }
        videoRequestedFor = wanted ? id : nil
        audioForcedFor = wanted ? nil : id
        applyAudioOnlyDecision(userRequestedMode: true)
    }

    func endStreamCacheSession() {
        streamCacheDirectSource = nil
        guard let url = (player.currentItem?.asset as? AVURLAsset)?.url,
              url.host == "127.0.0.1" else { return }
        Task { await HLSCachingProxy.shared.endSession(matching: url) }
    }

}

/// Shared decision for every HLS item builder: proxy VOD through the cache
/// unless the receiver is external (AirPlay) or the video is live.
enum StreamCacheRouting {
    static func playbackURL(
        info: PlayerInfo?, masterURL: URL, headers: [String: String], maxHeight: Int?,
        audioOnly: Bool, externalPlayback: Bool
    ) async -> URL {
        guard let video = info?.video, !video.isLive, !externalPlayback,
              let local = await HLSCachingProxy.shared.startSession(
                  videoID: video.id, masterURL: masterURL, headers: headers, preferredMaxHeight: maxHeight,
                  audioOnly: audioOnly, fileMaster: DirectFileHLS.master(formats: info?.formats ?? [])
              ) else {
            return masterURL
        }
        return local
    }
}
