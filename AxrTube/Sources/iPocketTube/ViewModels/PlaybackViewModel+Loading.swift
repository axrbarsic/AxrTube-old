import AVFoundation
import os
#if canImport(UIKit)
import UIKit
import MediaPlayer
#endif
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Load Video Lifecycle

extension PlaybackViewModel {

    public func load(video: Video) {
        selectVideo(video, recordHistory: true)
    }

    func selectVideo(_ video: Video, recordHistory: Bool, switchingAt: TimeInterval? = nil) {
        playerLog.notice("[load] load() called — id=\(video.id) currentVideo=\(self.currentVideo?.id ?? "nil") isLoading=\(self.isLoading) player.item=\(self.player.currentItem != nil)")
        playerLog.notice("[benchmark] load started — videoId=\(video.id) title=\(video.title)")
        if currentVideo?.id == video.id, !isLoading {
            playerLog.notice("[load] re-opening same video \(video.id) — stop() may have released the audio session")
        } else if let prev = currentVideo, prev.id != video.id, !isLoading {
            playerLog.notice("[load] switching from \(prev.id) to \(video.id) after stop()")
        }
        // If the exact same video is already being loaded, ignore the duplicate call.
        // SwiftUI can trigger load() multiple times during a single navigation (e.g.
        // selectedVideo binding re-evaluated while a queue autoplay is in flight).
        // Each duplicate spawns its own loadAsync → its own Crashlytics event storm.
        if switchingAt == nil, currentVideo?.hasSamePlaybackSource(as: video) == true, isLoading {
            playerLog.notice("[load] already loading \(video.id) — ignoring duplicate call")
            return
        }
        if currentVideo?.id != video.id { TrafficMeter.shared.startVideo() }
        videoLoadStartedAt = Date()
        lastSuccessfulStreamType = "unknown"
        timeToPlayMs = 0
        timeToHighQualityMs = 0
        cacheStatusSummary = ""
        invalidatePlaybackWork()
        let session = session
        modeResumePosition = switchingAt
        mobilePath.reset()
        if switchingAt == nil { route.interruption.selectedItem() }
        // A cancelled quality swap belongs to the old video, not the new clock.
        isQualityChangePending = false
        CrashlyticsLogger.setVideoContext(id: video.id, title: video.title)
        // Cancel any previous in-flight load so we never have two concurrent API
        // fetches for the same (or different) video running at the same time.
        loadTask?.cancel()
        // fix12: Same-video re-open fast path — if stop() parked the AVPlayerItem and it is
        // still .readyToPlay, bypass the whole load (~1.27s saved per hot
        // cycle). Re-activates AVAudioSession, wires end/stall observers, and resumes.
        // Expected: <0.1s in-app → ~0.5s reported (XCTest polling overhead only).
        if let parked = parkedVideoId,
           parked == video.id,
           currentVideo?.hasSamePlaybackSource(as: video) == true,
           let parkedItem = player.currentItem,
           parkedItem.status == .readyToPlay {
            playerLog.notice("[fix12] same-video re-open — reusing parked AVPlayerItem for \(video.id)")
            parkedVideoId = nil
            let replay = videoEnded
            currentVideo = video
            engine.pause()
            engine.finishPreparing()
            videoEnded = false
            wasPlayingBeforeSuspend = false
            setupRateObserver()
            observeItemLifecycle(parkedItem)
            applyAudioOnlyDecision()
            #if canImport(UIKit)
            setupRemoteCommandCenter()
            UIApplication.shared.isIdleTimerDisabled = true
            #endif
            if replay { seek(to: 0) }
            requestPlaybackStart(expectedItem: parkedItem, reason: "same-video resume")
            updateNowPlayingInfo()
            return
        }
        endStreamCacheSession()
        // Different video or parked item expired — clear parked state and tear down old item.
        if parkedVideoId != nil {
            engine.install(nil)
            parkedVideoId = nil
        }

        // Report watchtime for the video being replaced before tearing it down.
        // This is the only opportunity when switching via load() directly (e.g. autoplay),
        // since stop()/suspend() are not called in that path.
        if settings.historyState == .enabled, duration > 0 {
            let pos = self.currentTime
            let dur = self.duration
            let flush = tracker.transition(to: video.id, cpn: InnerTubeAPI.generateCPN(),
                                           flushPosition: pos, flushDuration: dur)
            Task { await flush() }
        } else {
            tracker.transition(to: video.id, cpn: InnerTubeAPI.generateCPN(),
                               flushPosition: 0, flushDuration: 0)
        }

        // Stop and clear the current item immediately so the previous frame
        // is not visible while the next video is loading.
        engine.pause()
        engine.install(nil)
        route.cancelPendingWork()
        // Preserve any active system interruption while replacing the item.
        videoEnded = false
        wasPlayingBeforeSuspend = false
        currentTime = 0
        duration = 0
        playerInfo = nil
        controlsVisible = false
        controlsTimer?.cancel()
        relatedVideos = []
        hasNext = false
        chapters = []
        captionsManager.reset()
        audioManager.reset()
        endCards = []

        // Push the currently playing video onto the history stack before switching
        if recordHistory, let prev = currentVideo, prev.id != video.id {
            history.append(prev)
        }
        if currentVideo?.id != video.id { returnFromExternalVideoID = nil }
        moveWatchedOwner(to: video.id)
        currentVideo = video
        _ = captionsManager.beginPlaybackItem(
            video.id,
            bookMetadata: transcriptBookMetadata(for: video)
        )
        // fix236: Record the intended video at load() time so checkWrongVideoOnFirstPlay()
        // can detect if a stale task swaps currentVideo before readyToPlay fires.
        intendedVideoId = video.id
        intendedVideoTitle = video.title
        pendingWrongVideoCheck = true
        hasPrevious = !history.isEmpty
        cancelPendingStreamRecovery()
        sourceAttempts = StreamAttempts()
        playingSource = nil
        qualityManager.reset()
        phase2Task?.cancel()
        phase2Task = nil

        // UI-testing synchronous inject for related videos.
        // Checked here (before the Task is created) so that hasNext = true is set
        // before the first XCTest accessibility-tree snapshot.  The async path in
        // loadAsync contains the same check and is kept as a belt-and-suspenders
        // guard in case load() is ever called without going through this entry point.
        if let relArg = ProcessInfo.processInfo.arguments.first(where: {
            $0.hasPrefix("--uitesting-inject-related-video-ids=")
        }) {
            let raw = String(relArg.dropFirst("--uitesting-inject-related-video-ids=".count))
            let ids = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
            if !ids.isEmpty {
                relatedVideos = ids.map { Video(id: $0, title: $0, channelTitle: "Test Channel") }
                hasNext = true
                playerLog.notice("UI-testing sync inject: set \(ids.count) related videos before Task")
            }
        }

        // Show the loading spinner synchronously — set before the Task starts so the
        // first frame of PlayerView already has isLoading=true. Without this, there is a
        // one-frame gap (one run-loop cycle) where the PlayerView renders with isLoading=false,
        // making the spinner invisible until the Task runs and sets it inside loadAsync().
        engine.prepare()
        // UI-testing: re-show controls after load() resets controlsVisible=false.
        // Mirrors the onAppear --uitesting-show-controls handling so controls remain
        // visible across queue advances without relying on a second onAppear trigger.
        #if !os(iOS)
        if ProcessInfo.processInfo.arguments.contains("--uitesting-show-controls") {
            showControls()
            cancelControlsHide()
        }
        #endif
        loadTask = session.run { [weak self] in
            try await self?.loadAsync(video: video, session: session)
        }

        // Kick off a background prefetch for the next video in the queue
        // so its PlayerInfo is warm in VideoPreloadCache before it is needed.
        // This fires immediately on load() so the full video duration is
        // available as warm-up time, rather than waiting until playback ends.
        if video.playlistId == CurrentQueueStore.playlistID,
           let nextIndex = video.playlistIndex.map({ $0 + 1 }) {
            prefetchQueueVideo(at: nextIndex)
            // The queue has a next item — enable the next button immediately so
            // the user can advance before related videos finish loading.
            hasNext = true
        }
    }

    func loadAsync(video: Video, session: PlaybackSession) async throws {
        try session.check()
        // Defensive re-establish: guarantees rateObserver is live for every load,
        // even if this view model instance went through suspend() (which
        // invalidates it) and is now loading a different video directly via
        // load()/loadAsync() rather than resume(). Idempotent — safe to call even
        // when already set up.
        setupRateObserver()
        engine.prepare()
        stallCount = 0
        firstRapidStallTime = nil
        cancelStallRecovery()
        applyAudioOnlyDecision()
        // Note: finishPreparing() is called in the AVPlayerItem .readyToPlay observer so the
        // spinner stays visible until the first frame is actually ready. It was previously
        // cleared after player.rate was set, which dismissed the spinner before buffering
        // completed on slow networks (GitHub issue #53).
        playerLog.notice("[loadAsync] start id=\(video.id) title=\(video.title) player.rate=\(self.player.rate) timeControlStatus=\(self.player.timeControlStatus.rawValue)")

        #if canImport(UIKit)
        // Seed the lock-screen Now Playing widget BEFORE the ~10 s network phase so
        // the user sees the title/channel on the lock screen immediately.
        // stop() calls setActive(false) which tears down the MediaRemote XPC connection;
        // re-activating here (rather than waiting until readyToPlay) closes the gap
        // during which PlayerRemoteXPC reports err=-12860/-12785 and the widget is absent.
        setupRemoteCommandCenter()
        if route.allowsPlayback,
           route.activateSession(reason: "load pre-seed") {
            playerLog.notice("[loadAsync] audio session activated early (lock-screen pre-seed)")
        }
        updateNowPlayingInfo()
        #endif

        let savedPosition = try await session.wait {
            await VideoStateStore.shared.restoredPosition(for: video.id, actualDuration: video.duration ?? 0)
        }
        let resumePosition = modeResumePosition ?? savedPosition
        modeResumePosition = nil
        savedPositionToRestore = resumePosition > 0 ? resumePosition : nil

        // Готовый файл из библиотеки открывается без сети. Путь берётся из самой
        // библиотеки, а не из объекта ролика: чужой адрес сюда попасть не может.
        let offline = !NetworkPathObserver.shared.isAvailable
        if video.localFileURL != nil || offline,
           let saved = library.playable(video.id), let file = saved.localFileURL {
            currentVideo?.localFileURL = file
            currentVideo?.localMediaKind = saved.localMediaKind
            applyAudioOnlyDecision()
            playLocalItem(AVPlayerItem(url: file), video: currentVideo ?? saved, label: file.lastPathComponent)
            return
        }
        // Offline: play what the stream cache saved for this video.
        var usesPinned = false
        if !settings.policy.allowsVideo, library.entry(video.id)?.isComplete == true {
            usesPinned = try await session.wait { await HLSCachingProxy.shared.pinnedAudioIsOriginal(video: video.id) }
        }
        if offline || usesPinned,
           try await playSavedStreamIfAvailable(video, session: session) { return }

        if !settings.policy.allowsVideo {
            try await loadCombatAudio(video, session: session)
            return
        }
        do {
            // --- Cache-first load ---
            // Check VideoPreloadCache for all data types. Fresh hits skip the network
            // call entirely; partial hits fill only the missing pieces in parallel.
            let cached = try await session.wait { await VideoPreloadCache.shared.consume(videoId: video.id) }
            // Log the full cache verdict as a single breadcrumb so wrong-video / prefetch-race
            // scenarios are immediately visible in Firebase reports.
            let cacheVerdict = "playerInfo=\(cached.playerInfo != nil) nextInfo=\(cached.nextInfo != nil) sponsor=\(cached.sponsorSegments != nil) endCards=\(cached.endCards != nil) tracking=\(cached.trackingURLs != nil) complete=\(cached.isComplete)"
            if cached.playerInfo != nil {
                playerLog.notice("PREFETCH_HIT: \(video.id) — \(cacheVerdict)")
            } else {
                playerLog.notice("PREFETCH_MISS: \(video.id) — \(cacheVerdict)")
            }
            self.cacheStatusSummary = "pi:\(cached.playerInfo != nil ? "HIT" : "MISS")"

            // Apply cached DeArrow overrides (community title / thumbnail timestamp).
            // Done immediately after consume() so VideoCardView can show the override
            // as soon as the player screen appears, before Phase 2 completes.
            if settings.deArrowEnabled, let deArrow = cached.deArrowBranding {
                currentVideo?.deArrowTitle = deArrow.title
                currentVideo?.deArrowThumbnailTimestamp = deArrow.thumbnailTimestamp
            }

            // --- Player info (stream URLs + metadata) ---
            // Kick off an authenticated TV-client player request in parallel with the
            // primary iOS player fetch when the cache doesn't already have tracking URLs.
            // cached.trackingURLs is PlaybackTrackingURLs?? — .some(nil) means the prefetch
            // ran before auth was ready; treat that as a miss so we still get live URLs.
            let cachedTrackingURLs: PlaybackTrackingURLs? = cached.trackingURLs.flatMap { $0 }
            let trackingAuthGeneration = authSnapshotGeneration
            let authTrackingTask: Task<PlaybackTrackingURLs?, Never>?
            if cachedTrackingURLs != nil {
                // Tracking URLs came from the cache; no need for a parallel TV-client call.
                authTrackingTask = nil
            } else {
                authTrackingTask = Task<PlaybackTrackingURLs?, Never> { [api = self.api] in
                    await api.fetchAuthenticatedTrackingURLs(videoId: video.id)
                }
            }

            // --- Источник ---
            // Заранее полученный ответ без HLS бесполезен: быстрее спросить заново.
            var known = cached.playerInfo
            if known?.hlsURL == nil {
                known = try await session.wait {
                    await VideoPreloadCache.shared.inFlightPlayerFetch(videoId: video.id)?.value
                }
            }
            var request = sourceRequest(for: video)
            request.known = known?.hlsURL == nil ? nil : known
            // Дорожки проверит прокси; приёмник AirPlay ходит в YouTube мимо него.
            request.trustsFirstHLS = !usesAirPlayRoute
            sourceAttempts.beginSearch()
            let source = try await session.wait { try await self.sourceResolver.resolve(request) }
            let info = source.info
            if source.key.client == .startup {
                try await session.wait { await VideoPreloadCache.shared.store(playerInfo: info, for: video.id) }
            }
            adoptSource(source, session: session)
            autoApplyCaptionPreference(tracks: info.captionTracks)

            // --- SponsorBlock ---
            // Segments from the cache are applied inline (fast path, zero network cost).
            // Stale segments are applied immediately and revalidated in Phase 2.
            // When not cached, the fetch is deferred to Phase 2 (runs concurrently with
            // AVPlayer buffering) so it does not block the spinner.
            sponsorSegments = []
            let channelIsExcluded = video.channelId.map {
                settings.sponsorBlockExcludedChannels.keys.contains($0)
            } ?? false
            playerLog.notice("[sponsorBlock] enabled=\(settings.sponsorBlockEnabled) channelExcluded=\(channelIsExcluded) categories=\(settings.activeSponsorCategories.count)")
            var sponsorCached = false
            if settings.sponsorBlockEnabled, !channelIsExcluded {
                if let cachedSegments = cached.sponsorSegments {
                    // Cache hit (fresh or stale) — apply immediately.
                    let isStaleSponsor = cached.staleFields.contains(.sponsorSegments)
                    let minDur = settings.sponsorBlockMinSegmentDuration
                    let filtered = minDur > 0
                        ? cachedSegments.filter { ($0.end - $0.start) >= minDur }
                        : cachedSegments
                    sponsorSegments = filtered
                    let sbCacheLabel = isStaleSponsor ? "STALE" : "HIT"
                    playerLog.notice("[sponsorBlock] cache \(sbCacheLabel): \(cachedSegments.count) raw -> \(filtered.count) applied")
                    // Mark as "not fully cached" only when stale so Phase 2 revalidates.
                    sponsorCached = !isStaleSponsor
                } else {
                    playerLog.notice("[sponsorBlock] cache MISS — will fetch in phase2")
                }
                // Full miss or stale: Phase 2 will fetch or revalidate.
            } else {
                playerLog.notice("[sponsorBlock] skipped (disabled or channel excluded)")
                sponsorCached = true  // disabled/excluded — no fetch needed in Phase 2
            }

            if !(try await installSource(source, video: video, session: session)) {
                startSourceSearch(video: video, error: nil)
            }

            // Phase 2 as a cancellable utility Task. Cancelled on the next load()
            // or stop() so stale network callbacks never write to a new video's state.
            let p2Cached = cached
            let p2Info = info
            let p2CachedTracking = cachedTrackingURLs
            let p2AuthTask = authTrackingTask
            let p2AuthGeneration = trackingAuthGeneration
            let p2SponsorCached = sponsorCached
            let p2Video = video
            phase2Task = session.run(priority: .utility) { [weak self] in
                try await self?.loadAsyncPhase2(
                    video: p2Video,
                    cached: p2Cached,
                    info: p2Info,
                    cachedTrackingURLs: p2CachedTracking,
                    authTrackingTask: p2AuthTask,
                    authGeneration: p2AuthGeneration,
                    sponsorCached: p2SponsorCached,
                    session: session
                )
            }
        } catch {
            try session.check()
            engine.finishPreparing()
            // Ignore CancellationError — it is expected when stop() or a new load()
            // cancels an in-flight loadTask. Surfacing it would show a spurious error
            // banner on the next video open.
            guard !(error is CancellationError) else { return }
            playerLog.error("❌ loadAsync error: \(String(describing: error))")
            // Metadata failed (flaky network): fall back to the saved stream.
            if try await playSavedStreamIfAvailable(video, session: session) { return }
            engine.fail(error)
        }
    }
}
