import AVFoundation
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Weak-network stream cache

extension PlaybackViewModel {
    /// Local proxy URL for VOD HLS, or the origin URL when the cache does not
    /// apply (live, AirPlay — the receiver cannot reach the phone's loopback —
    /// or the loopback server failed to start).
    func streamCachePlaybackURL(
        for video: Video, masterURL: URL, headers: [String: String], isHLS: Bool, maxHeight: Int
    ) async -> URL {
        let generation = playbackGeneration
        guard ownsPlayback(generation, videoID: video.id) else { return masterURL }
        ensureCacheProgressUpdates()
        guard isHLS, !video.isLive, !player.isExternalPlaybackActive else {
            endStreamCacheSession()
            return masterURL
        }
        let local = await HLSCachingProxy.shared.startSession(
            videoID: video.id, masterURL: masterURL, headers: headers,
            preferredMaxHeight: maxHeight > 0 ? maxHeight : nil,
            audioOnly: wantsAudioOnly(video)
        )
        guard ownsPlayback(generation, videoID: video.id), !player.isExternalPlaybackActive else {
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
        if let id = currentVideo?.id, shown != nil, PinnedStreamLibrary.shared.entry(id) != nil {
            let fraction = cachedFraction
            let audioOnly = isAudioOnlyMode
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
        guard settings.prefetchUpNextEnabled, let current = currentVideo,
              upNextPrefetchedFor != current.id else { return }
        let ahead = progress.ranges.first { $0.contains(currentTime) }.map { $0.upperBound - currentTime } ?? 0
        guard progress.isComplete || ahead >= 180 else { return }
        upNextPrefetchedFor = current.id
        let api = api
        let maxHeight = settings.preferredQuality == .auto ? nil : settings.preferredQuality.maxHeight
        Task { [weak self] in
            guard let next = await self?.upNextCandidate(), next.id != current.id, !next.isLive,
                  let info = try? await api.fetchStartupPlayerInfo(videoId: next.id),
                  let hls = info.hlsURL else { return }
            playerLog.notice("[stream-cache] prefetching up next \(next.id)")
            await HLSCachingProxy.shared.prefetchHead(
                videoID: next.id, masterURL: hls,
                headers: [
                    "User-Agent": InnerTubeClients.Web.userAgent,
                    "Origin": "https://www.youtube.com",
                    "Referer": "https://www.youtube.com/",
                ],
                preferredMaxHeight: maxHeight
            )
        }
    }

    /// What «Далее» would play: the next queue item, else the first suggestion.
    func upNextCandidate() async -> Video? {
        if let index = currentVideo?.playlistIndex, currentVideo?.playlistId == CurrentQueueStore.playlistID,
           let next = await CurrentQueueStore.shared.videoAt(index: index + 1) {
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
        guard ownsPlayback(generation, videoID: video.id), !player.isExternalPlaybackActive,
              let data = await StreamSegmentCache.shared.named(video: video.id, name: StreamSource.fileName),
              ownsPlayback(generation, videoID: video.id),
              let source = try? JSONDecoder().decode(StreamSource.self, from: data) else { return false }
        let audioOnly = wantsAudioOnly(video)
        guard let local = await HLSCachingProxy.shared.startSession(
            videoID: video.id, masterURL: source.master, headers: source.headers,
            preferredMaxHeight: nil, audioOnly: audioOnly
        ) else { return false }
        guard ownsPlayback(generation, videoID: video.id), !player.isExternalPlaybackActive,
              wantsAudioOnly(video) == audioOnly else {
            await HLSCachingProxy.shared.endSession(matching: local)
            return false
        }
        ensureCacheProgressUpdates()
        streamCacheDirectSource = (source.master, source.headers)
        isAudioOnlyMode = audioOnly
        isLoading = true
        if let seekTo, seekTo > 0 { savedPositionToRestore = seekTo }
        if let known = video.duration, known > 0 { duration = known }
        let item = AVPlayerItem(asset: AVURLAsset(url: local))
        item.preferredForwardBufferDuration = PlaybackBufferPolicy.steadyForwardBuffer(audioOnly: audioOnly)
        playLocalItem(item, video: video, label: "saved stream \(video.id)")
        return true
    }

    private func refreshBufferedRanges() {
        let buffered: [ClosedRange<Double>] = currentItemIsProxied ? [] : (player.currentItem?.loadedTimeRanges ?? []).compactMap {
            let r = $0.timeRangeValue
            let start = CMTimeGetSeconds(r.start), end = CMTimeGetSeconds(CMTimeRangeGetEnd(r))
            return start.isFinite && end.isFinite && end > start ? start...end : nil
        }
        if bufferedTimeRanges != buffered { bufferedTimeRanges = buffered }
        if let id = currentVideo?.id {
            if id != lastSampledVideoID {
                SavedStreamService.shared.playbackMoved(from: lastSampledVideoID)
                lastSampledVideoID = id
            }
            SavedStreamService.shared.playbackProgress(videoID: id, time: currentTime, duration: duration)
        }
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
        if audioForcedFor == video.id { return true }
        return DataSaverPolicy.streamsAudioOnly(
            mode: settings.dataSaver, audioOnlySetting: settings.audioOnlyMode,
            onMobileNetwork: NetworkPathObserver.shared.isMobile,
            videoRequested: videoRequestedFor == video.id
        )
    }

    /// Recomputes the mode for the current video and, when it changed while a
    /// cached stream is playing, restarts the stream at the same position so
    /// the video track starts or stops downloading.
    func applyAudioOnlyDecision() {
        guard let video = currentVideo else {
            isAudioOnlyMode = settings.audioOnlyMode || settings.dataSaver == .always
            return
        }
        let wanted = video.localMediaKind == .audio || wantsAudioOnly(video)
        guard wanted != isAudioOnlyMode else { return }
        isAudioOnlyMode = wanted
        guard currentItemIsProxied else { return }
        scheduleStreamTransition(video: video)
    }

    private func scheduleStreamTransition(video: Video) {
        guard !isLoading, parkedVideoId == nil else { return }
        cancelPendingStreamRecovery()
        streamTransitionTask?.cancel()
        qualityManager.cancel()
        let generation = playbackGeneration
        let position = pendingSeekTarget ?? currentTime
        streamTransitionTask = Task { @MainActor [weak self] in
            guard let self, self.ownsPlayback(generation, videoID: video.id) else { return }
            if self.playerInfo?.hlsURL != nil {
                await self.reloadHLSItem(seekTo: position, quality: self.settings.preferredQuality)
            } else if !self.player.isExternalPlaybackActive {
                _ = await self.playSavedStreamIfAvailable(video, generation: generation, seekTo: position)
            } else if let source = self.streamCacheDirectSource {
                // A saved stream may not have PlayerInfo; its stored origin is
                // the only valid alternative to a phone-local AirPlay URL.
                let previous = (self.player.currentItem?.asset as? AVURLAsset)?.url
                let asset = AVURLAsset(url: source.url, options: ["AVURLAssetHTTPHeaderFieldsKey": source.headers])
                self.savedPositionToRestore = position > 0 ? position : nil
                self.playLocalItem(AVPlayerItem(asset: asset), video: video, label: "AirPlay origin")
                if let previous { await HLSCachingProxy.shared.endSession(matching: previous) }
            }
        }
    }

    /// Per-video switch from the player: picture on or off for this video.
    func setVideoWanted(_ wanted: Bool) {
        guard let id = currentVideo?.id else { return }
        videoRequestedFor = wanted ? id : nil
        audioForcedFor = wanted ? nil : id
        applyAudioOnlyDecision()
    }

    func endStreamCacheSession() {
        streamCacheDirectSource = nil
        guard let url = (player.currentItem?.asset as? AVURLAsset)?.url,
              url.host == "127.0.0.1" else { return }
        Task { await HLSCachingProxy.shared.endSession(matching: url) }
    }

    /// AirPlay's receiver cannot reach the phone's loopback address.
    func switchToOriginForExternalPlayback() {
        guard currentItemIsProxied, let video = currentVideo else { return }
        scheduleStreamTransition(video: video)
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
                  audioOnly: audioOnly
              ) else {
            return masterURL
        }
        return local
    }
}
