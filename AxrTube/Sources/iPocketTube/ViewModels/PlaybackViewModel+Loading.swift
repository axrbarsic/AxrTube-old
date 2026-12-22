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
            playerLog.notice("[load] re-opening same video \(video.id) — stop() may have deactivated AVAudioSession")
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
        let generation = playbackGeneration
        modeResumePosition = switchingAt
        mobilePath.reset()
        if switchingAt == nil { audioInterruptionState.selectedItem() }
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
            isLoading = false
            isPlaying = false
            videoEnded = false
            error = nil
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
            #if canImport(UIKit)
            updateNowPlayingInfo()
            #endif
            return
        }
        endStreamCacheSession()
        // Different video or parked item expired — clear parked state and tear down old item.
        if parkedVideoId != nil {
            player.replaceCurrentItem(with: nil)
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
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        #if canImport(UIKit)
        audioInterruptionResumeTask?.cancel()
        cancelRemotePauseClassification()
        endInterruptionBackgroundTask()
        #endif
        // Preserve any active system interruption while replacing the item.
        videoEnded = false
        wasPlayingBeforeSuspend = false
        currentTime = 0
        duration = 0
        error = nil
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
        isLoading = true
        // UI-testing: re-show controls after load() resets controlsVisible=false.
        // Mirrors the onAppear --uitesting-show-controls handling so controls remain
        // visible across queue advances without relying on a second onAppear trigger.
        #if !os(iOS)
        if ProcessInfo.processInfo.arguments.contains("--uitesting-show-controls") {
            showControls()
            cancelControlsHide()
        }
        #endif
        loadTask = Task { [weak self] in
            await self?.loadAsync(video: video, generation: generation)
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

    /// User-initiated retry after all automatic fallbacks have been exhausted.
    /// Resets the retry guard and reloads the current video from scratch.
    public func retryLoad() {
        guard let video = currentVideo else { return }
        // «Повторить» продолжает с места остановки, а не с последней записи истории.
        if settings.combatMode, !video.isLive {
            let position = pendingSeekTarget ?? savedPositionToRestore ?? currentTime
            modeResumePosition = position > 0 ? position : modeResumePosition
        }
        invalidatePlaybackWork()
        let generation = playbackGeneration
        audioInterruptionState.selectedItem()
        parkedVideoId = nil
        videoLoadStartedAt = Date()
        timeToPlayMs = 0
        qualityManager.cancel()
        detachItemLifecycle()
        isQualityChangePending = false
        error = nil
        cancelPendingStreamRecovery()
        sourceAttempts = StreamAttempts()
        playingSource = nil
        loadTask?.cancel()
        isLoading = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            await VideoPreloadCache.shared.invalidatePlayerInfo(for: video.id)
            await self.loadAsync(video: video, generation: generation)
        }
    }

    /// Call when the app returns to the foreground and this PlayerView is the visible one.
    /// Reactivates the AVAudioSession and resumes the player if it was playing
    /// before the interruption/background transition.
    public func handleForeground() {
        playbackSceneState = .active
        if resumeCombatIfIdle(userInitiated: false) { return }
        guard let item = player.currentItem, parkedVideoId == nil else { return }
        setupRateObserver()
        if itemLifecycleTask == nil { observeItemLifecycle(item) }
        if currentItemIsProxied { Task { await HLSCachingProxy.shared.ensureServerAlive() } }
        synchronizePlaybackTimeFromPlayer(reason: "foreground")
        #if canImport(UIKit)
        _ = audioInterruptionState.enteredForeground()
        AudioDiagnostics.shared.record(
            event: "lifecycle.foreground",
            decision: audioInterruptionState.userWantsPlayback ? "playIntent" : "pausedIntent",
            player: player,
            recoveryGeneration: audioInterruptionGeneration
        )
        if reconcileForegroundAirPlayHint() { return }
        guard !isHandlingAudioInterruption,
              !audioInterruptionState.mediaServicesAreLost else { return }
        #endif
        guard !videoEnded, !isQualityChangePending, audioInterruptionState.allowsAutomaticPlayback else { return }
        #if canImport(UIKit)
        if hasAirPlayAudioOutput, item.status == .readyToPlay {
            // Foreground can arrive during the rate observer's causal window.
            // Returning to the app is not affirmative permission to turn an
            // unexplained AirPlay pause into a new start or a recovery watch.
            if remotePauseClassificationID != nil { return }
            let decision = AirPlayZeroRatePolicy.decide(
                airPlayAudioOutput: true, itemReady: true, timeControl: player.timeControlStatus,
                waitingReason: player.reasonForWaitingToPlay, bufferIsEmpty: item.isPlaybackBufferEmpty,
                recentMatchingStall: hasRecentAirPlayBufferStall(for: item)
            )
            if player.timeControlStatus == .paused && decision == .preserveUnattributedPause {
                // KVO may have been superseded by a route change. The next
                // tap must be Play, not a second Pause against a silent item.
                if isPlaying, player.rate == 0, !isLoading, !isSwappingItem,
                   !isScrubbing, pendingSeekTarget == nil {
                    performUnattributedAirPlayPause(item: item)
                }
                return
            }
        }
        #endif
        // Player rate may remain nonzero while the renderer/loopback stream is
        // stalled. Require real media-clock progress even in that case, without
        // starting a video that was explicitly paused before backgrounding.
        if player.timeControlStatus == .paused {
            requestPlaybackStart(expectedItem: item, reason: "foreground transition")
        }
        watchPlaybackProgress(of: item, timeout: startupTimeout)
    }

    /// Scene inactivity is commonly the first phase of pressing the side button.
    /// It is observational only: no pause, session deactivation, item replacement,
    /// or Now Playing reset is allowed here.
    public func handleSceneInactive() {
        playbackSceneState = .inactive
        #if canImport(UIKit)
        noteAirPlayTimelineTransition()
        #endif
        synchronizePlaybackTimeFromPlayer(reason: "scene inactive")
        #if canImport(UIKit)
        AudioDiagnostics.shared.record(
            event: "lifecycle.inactive",
            decision: isPlaying ? "preservePlaybackAndMetadata" : "preservePausedMetadata",
            player: player,
            recoveryGeneration: audioInterruptionGeneration,
            itemID: currentVideo?.id
        )
        if player.currentItem != nil { updateNowPlayingInfo() }
        #endif
    }

    /// Call when the app enters the background.
    /// Pauses playback when the user has disabled background audio.
    public func handleBackground() {
        playbackSceneState = .background
        #if canImport(UIKit)
        noteAirPlayTimelineTransition()
        #endif
        synchronizePlaybackTimeFromPlayer(reason: "background")
        #if canImport(UIKit)
        let action = audioInterruptionState.enteredBackground(
            playbackAllowed: settings.backgroundPlaybackEnabled,
            wasPlaying: isPlaying
        )
        AudioDiagnostics.shared.record(
            event: "lifecycle.background",
            decision: String(describing: action),
            player: player,
            recoveryGeneration: audioInterruptionGeneration,
            itemID: currentVideo?.id
        )
        #endif
        guard !settings.backgroundPlaybackEnabled else { return }
        pausePlayback(reason: "background playback disabled")
        playerLog.notice("[handleBackground] background playback disabled — paused")
    }

    /// Pauses playback and saves the watch position without tearing down the AVPlayerItem.
    /// Called when the PlayerView temporarily disappears (e.g. a sheet slides over it).
    /// Use `resume()` to restart playback, or `load(video:)` to switch videos.
    public func suspend() {
        playerLog.notice("[suspend] suspend() called — currentVideo=\(self.currentVideo?.id ?? "nil") currentTime=\(Int(self.currentTime))s")
        if settings.historyState == .enabled, duration > 0 {
            let pos = self.currentTime
            let dur = self.duration
            Task {
                await self.tracker.checkpoint(position: pos, duration: dur)
                playerLog.notice("Saved position \(Int(pos))s for suspend")
            }
        }
        wasPlayingBeforeSuspend = isPlaying
        invalidatePlaybackWork()
        detachItemLifecycle()
        qualityManager.cancel()
        isQualityChangePending = false
        #if canImport(UIKit)
        audioRecoveryVerificationTask?.cancel()
        audioInterruptionResumeTask?.cancel()
        cancelRemotePauseClassification()
        endInterruptionBackgroundTask()
        audioInterruptionState.userPaused()
        #endif
        player.pause()
        isPlaying = false
        controlsTimer?.cancel()
        // Cancel in-flight load tasks so their @Observable state mutations do not
        // fire after the PlayerView has been removed from the SwiftUI hierarchy.
        // Without this, source-search callbacks crash with "No Observable object of
        // type SettingsStore found" when a sub-view rebuilds after dismiss.
        // Firebase: a013be1c (EXC_BREAKPOINT in EnvironmentValues.subscript.getter).
        loadTask?.cancel()
        loadTask = nil
        cancelPendingStreamRecovery()
        // rateObserver's KVO closure can independently re-spawn a brand-new
        // sourceSearchTask (see setupRateObserver()'s "rapid stall loop"
        // escalation) — it was never invalidated outside deinit, so it kept firing
        // after suspend() and undoing the cancellation above, recreating the same
        // crash task-190 was supposed to have fixed. Re-established in resume().
        // Firebase: a013be1c, regressed June 8 in 4.4(2) — still happening in 4.6.
        rateObserver?.invalidate()
        rateObserver = nil
        isLoading = false
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = false
        updateNowPlayingPlayback()
        // Remote handlers are owned by the app-lifetime PlaybackViewModel. A
        // temporary view suspension must leave the saved track recoverable from
        // AirPods and the Lock Screen.
        #endif
    }

    /// Resumes playback after a `suspend()`. If the player has no current item
    /// (e.g. `stop()` was called), this is a no-op — use `load(video:)` instead.
    public func resume() {
        guard player.currentItem != nil else {
            playerLog.notice("[resume] no item — skipping resume")
            return
        }
        playerLog.notice("[resume] resume() called — currentVideo=\(self.currentVideo?.id ?? "nil")")
        wasPlayingBeforeSuspend = false
        #if canImport(UIKit)
        // Idempotently verify the app-lifetime Lock Screen owner.
        setupRemoteCommandCenter()
        #endif
        // Re-establish the rate KVO observer (invalidated in suspend()) so isPlaying
        // stays in sync with the player again for this resumed session.
        setupRateObserver()
        if let item = player.currentItem { observeItemLifecycle(item) }
        #if canImport(UIKit)
        performUserPlay(reason: "player resume")
        #else
        player.rate = Float(settings.playbackSpeed)
        isPlaying = true
        #endif
        showControls()
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = true
        updateNowPlayingPlayback()
        #endif
    }

    func loadAsync(video: Video) async {
        await loadAsync(video: video, generation: playbackGeneration)
    }

    private func loadAsync(video: Video, generation: UInt) async {
        guard ownsPlayback(generation, videoID: video.id) else { return }
        // Defensive re-establish: guarantees rateObserver is live for every load,
        // even if this view model instance went through suspend() (which
        // invalidates it) and is now loading a different video directly via
        // load()/loadAsync() rather than resume(). Idempotent — safe to call even
        // when already set up.
        setupRateObserver()
        isLoading = true
        stallCount = 0
        firstRapidStallTime = nil
        cancelStallRecovery()
        applyAudioOnlyDecision()
        // Note: isLoading = false is set in the AVPlayerItem .readyToPlay observer so the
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
        if audioInterruptionState.allowsAutomaticPlayback,
           activateCurrentPlaybackAudioSession(reason: "load pre-seed") {
            playerLog.notice("[loadAsync] AVAudioSession activated early (lock-screen pre-seed)")
        }
        updateNowPlayingInfo()
        #endif

        let savedPosition = await VideoStateStore.shared.restoredPosition(
            for: video.id,
            actualDuration: video.duration ?? 0
        )
        guard ownsPlayback(generation, videoID: video.id) else { return }
        let resumePosition = modeResumePosition ?? savedPosition
        modeResumePosition = nil
        savedPositionToRestore = resumePosition > 0 ? resumePosition : nil

        // Local-file fast path — bypass all network fetches for downloaded videos.
        // The legacy directory name is retained for install-over data compatibility.
        // The path must be inside Documents/SmartTubeDownloads/ to prevent path-traversal
        // from a crafted Video object.
        if let localURL = video.localFileURL, localURL.isFileURL {
            let downloadsDir = FileManager.default
                .urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("SmartTubeDownloads", isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
            let resolvedFile = localURL.resolvingSymlinksInPath().standardizedFileURL
            let isManagedHLSAsset = localURL.pathExtension == "movpkg"
                && DownloadStore.shared.entry(videoId: video.id, kind: .video)?.fileURL.standardizedFileURL == localURL.standardizedFileURL
            if (resolvedFile.path.hasPrefix(downloadsDir.path + "/") || isManagedHLSAsset),
               FileManager.default.fileExists(atPath: resolvedFile.path) {
                // A local M4A uses the exact same AVPlayer/audio-session/remote-command
                // path as video, but keeps the thumbnail visible as player chrome.
                applyAudioOnlyDecision()
                let item = AVPlayerItem(url: resolvedFile)
                playLocalItem(item, video: video, label: localURL.lastPathComponent)
                return
            }
            // File missing or path invalid — fall through to network re-stream.
            playerLog.notice("[loadAsync] localFileURL set but file not accessible, falling through: \(localURL.path)")
        }
        // Offline: play what the stream cache saved for this video.
        let offline = !NetworkPathObserver.shared.isAvailable
        var usesPinned = false
        if settings.combatMode, PinnedStreamLibrary.shared.entry(video.id)?.isComplete == true {
            usesPinned = await HLSCachingProxy.shared.pinnedAudioIsOriginal(video: video.id)
        }
        if offline || usesPinned,
           await playSavedStreamIfAvailable(video, generation: generation) { return }
        guard ownsPlayback(generation, videoID: video.id) else { return }


        if settings.combatMode {
            await loadCombatAudio(video, generation: generation)
            return
        }
        do {
            // --- Cache-first load ---
            // Check VideoPreloadCache for all data types. Fresh hits skip the network
            // call entirely; partial hits fill only the missing pieces in parallel.
            let cached = await VideoPreloadCache.shared.consume(videoId: video.id)
            // Log the full cache verdict as a single breadcrumb so wrong-video / prefetch-race
            // scenarios are immediately visible in Firebase reports.
            let cacheVerdict = "playerInfo=\(cached.playerInfo != nil) nextInfo=\(cached.nextInfo != nil) sponsor=\(cached.sponsorSegments != nil) endCards=\(cached.endCards != nil) tracking=\(cached.trackingURLs != nil) complete=\(cached.isComplete)"
            if cached.playerInfo != nil {
                playerLog.notice("PREFETCH_HIT: \(video.id) — \(cacheVerdict)")
            } else {
                playerLog.notice("PREFETCH_MISS: \(video.id) — \(cacheVerdict)")
            }
            guard ownsPlayback(generation, videoID: video.id) else { return }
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
                known = await VideoPreloadCache.shared.inFlightPlayerFetch(videoId: video.id)?.value
            }
            guard ownsPlayback(generation, videoID: video.id) else { return }
            var request = sourceRequest(for: video)
            request.known = known?.hlsURL == nil ? nil : known
            // Дорожки проверит прокси; приёмник AirPlay ходит в YouTube мимо него.
            request.trustsFirstHLS = !usesAirPlayRoute
            sourceAttempts.beginSearch()
            let source = try await sourceResolver.resolve(request)
            guard ownsPlayback(generation, videoID: video.id) else { return }
            let info = source.info
            if source.key.client == .startup {
                await VideoPreloadCache.shared.store(playerInfo: info, for: video.id)
                guard ownsPlayback(generation, videoID: video.id) else { return }
            }
            adoptSource(source, video: video, generation: generation)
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

            if !(await installSource(source, video: video, generation: generation)) {
                guard ownsPlayback(generation, videoID: video.id) else { return }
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
            phase2Task = Task(priority: .utility) { [weak self] in
                await self?.loadAsyncPhase2(
                    video: p2Video,
                    cached: p2Cached,
                    info: p2Info,
                    cachedTrackingURLs: p2CachedTracking,
                    authTrackingTask: p2AuthTask,
                    authGeneration: p2AuthGeneration,
                    sponsorCached: p2SponsorCached
                )
            }
        } catch {
            guard ownsPlayback(generation, videoID: video.id) else { return }
            isLoading = false
            // Ignore CancellationError — it is expected when stop() or a new load()
            // cancels an in-flight loadTask. Surfacing it would show a spurious error
            // banner on the next video open.
            guard !(error is CancellationError) else { return }
            playerLog.error("❌ loadAsync error: \(String(describing: error))")
            // Metadata failed (flaky network): fall back to the saved stream.
            if await playSavedStreamIfAvailable(video, generation: generation) { return }
            guard ownsPlayback(generation, videoID: video.id) else { return }
            self.error = error
        }
    }

    // MARK: - Cleanup

    public func stop(discardItem: Bool = false) {
        playerLog.notice("[stop] stop() called — currentVideo=\(self.currentVideo?.id ?? "nil") currentTime=\(Int(self.currentTime))s isLoading=\(self.isLoading)")
        // Save watch position before stopping (mirrors VideoStateController)
        if settings.historyState == .enabled, duration > 0 {
            let pos = self.currentTime
            let dur = self.duration
            Task {
                await self.tracker.checkpoint(position: pos, duration: dur)
                playerLog.notice("Saved position \(Int(pos))s for stop")
            }
        }
        invalidatePlaybackWork()
        detachItemLifecycle()
        qualityManager.cancel()
        isQualityChangePending = false
        setSleepTimer(minutes: nil)
        player.pause()
        // fix12: Do NOT call player.replaceCurrentItem(with: nil) — keep the AVPlayerItem
        // alive so load() can detect and reuse it if the same video is re-opened within
        // a short window. Saves the ~1.27s load for hot same-video replays.
        // load() calls replaceCurrentItem(nil) when a different video is requested.
        parkedVideoId = discardItem ? nil : currentVideo?.id
        if discardItem {
            endStreamCacheSession()
            player.replaceCurrentItem(with: nil)
            moveWatchedOwner(to: nil)
        }
        isPlaying = false
        #if canImport(UIKit)
        audioInterruptionResumeTask?.cancel()
        cancelRemotePauseClassification()
        endInterruptionBackgroundTask()
        #endif
        audioInterruptionState.userPaused()
        #if canImport(UIKit)
        Self.deactivatePlaybackAudioSession(reason: "player stop")
        #endif
        loadTask?.cancel()
        loadTask = nil
        // Поиск источника не должен поставить элемент после остановки.
        cancelPendingStreamRecovery()
        // Reset isLoading immediately so a same-video re-open via play() does not hit
        // the early-return guard in load() before the cancelled task cleans up.
        isLoading = false
        phase2Task?.cancel()
        phase2Task = nil
        itemObserverTask?.cancel()
        itemObserverTask = nil
        // Defense-in-depth, same reasoning as suspend(): a live rateObserver's KVO
        // closure can independently spawn a new sourceSearchTask after this
        // function returns. stop()'s synchronous pause()/isPlaying=false ordering
        // happens to make that unreachable today, but invalidating here removes the
        // dependency on that ordering. Re-established defensively in loadAsync().
        rateObserver?.invalidate()
        rateObserver = nil
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = false
        clearNowPlayingInfo()
        #endif
        // Audio observers and remote handlers are app-lifetime infrastructure.
        // Explicit stop clears the current source/session but does not destroy
        // the machinery needed by the next saved item.
    }

    // MARK: - Phase 2: Background enrichment

    /// Runs concurrently with playback after Phase 1 completes.
    /// Fetches data that is not needed to start AVPlayer: related videos, end cards,
    /// SponsorBlock segments (cache miss only), tracking URLs, and neighbour prefetch.
    /// All property assignments happen on @MainActor because PlaybackViewModel is @MainActor.
    func loadAsyncPhase2(
        video: Video,
        cached: CachedVideoData,
        info: PlayerInfo,
        cachedTrackingURLs: PlaybackTrackingURLs?,
        authTrackingTask: Task<PlaybackTrackingURLs?, Never>?,
        authGeneration: UInt64?,
        sponsorCached: Bool
    ) async {
        let generation = playbackGeneration
        guard ownsPlayback(generation, videoID: video.id) else { return }

        // --- SponsorBlock cache miss or stale ---
        if !sponsorCached, settings.sponsorBlockEnabled {
            let channelIsExcluded = video.channelId.map {
                settings.sponsorBlockExcludedChannels.keys.contains($0)
            } ?? false
            if !channelIsExcluded {
                let videoId = video.id
                let cats = settings.activeSponsorCategories
                let minDur = settings.sponsorBlockMinSegmentDuration
                if cached.staleFields.contains(.sponsorSegments) {
                    // Stale data was already applied in Phase 1 — revalidate silently.
                    Task(priority: .background) { [weak self] in
                        guard let self else { return }
                        let segments = await self.sponsorBlock.fetchSegments(videoId: videoId, categories: cats)
                        await VideoPreloadCache.shared.store(sponsorSegments: segments, for: videoId)
                    }
                } else {
                    // Full miss — fetch now and apply.
                    var segments = await sponsorBlock.fetchSegments(videoId: videoId, categories: cats)
                    await VideoPreloadCache.shared.store(sponsorSegments: segments, for: videoId)
                    guard ownsPlayback(generation, videoID: video.id) else { return }
                    if minDur > 0 { segments = segments.filter { ($0.end - $0.start) >= minDur } }
                    sponsorSegments = segments
                    playerLog.notice("[sponsorBlock] phase2 applied \(segments.count) segments for \(videoId)")
                }
            }
        }

        guard ownsPlayback(generation, videoID: video.id) else { return }

        // --- Related videos + like status ---
        // UI testing inject: bypass all network fetches for related videos.
        // Used by testPlayerSwipeRightWorksWhenControlsAreVisible which runs on
        // clone simulators that may lack network access for playerInfo.
        if let relArg = ProcessInfo.processInfo.arguments.first(where: {
            $0.hasPrefix("--uitesting-inject-related-video-ids=")
        }) {
            let raw = String(relArg.dropFirst("--uitesting-inject-related-video-ids=".count))
            let ids = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
            if !ids.isEmpty {
                relatedVideos = ids.map { Video(id: $0, title: $0, channelTitle: "Test Channel") }
                hasNext = true
                playerLog.notice("UI-testing inject: set \(ids.count) related videos synchronously")
                // fall through to remainder of loading (chapters, endCards, etc.)
            }
        } else {

        // Fresh cache hit: use immediately (no network).
        // Stale cache hit: stale data was already returned by consume() — revalidate silently in background.
        // Full miss: live blocking fetch so relatedVideos is populated before the panel opens.
        let nextInfo: NextInfo?
        if let cachedNext = cached.nextInfo, !cached.staleFields.contains(.nextInfo) {
            playerLog.notice("cache HIT: nextInfo chapters=\(cachedNext.chapters.count) (skipping network)")
            nextInfo = cachedNext
        } else if let staleNext = cached.nextInfo, cached.staleFields.contains(.nextInfo) {
            playerLog.notice("SWR: nextInfo stale chapters=\(staleNext.chapters.count) — using cached, revalidating in background")
            nextInfo = staleNext
            let videoId = video.id
            Task(priority: .background) { [api = self.api] in
                if let fresh = try? await api.fetchNextInfo(videoId: videoId) {
                    await VideoPreloadCache.shared.store(nextInfo: fresh, for: videoId)
                }
            }
        } else {
            nextInfo = try? await api.fetchNextInfo(videoId: video.id)
            if let nextInfo { await VideoPreloadCache.shared.store(nextInfo: nextInfo, for: video.id) }
        }

        guard ownsPlayback(generation, videoID: video.id) else { return }

        if let nextInfo, !nextInfo.relatedVideos.isEmpty {
            relatedVideos = nextInfo.relatedVideos.filter { $0.id != video.id }
            hasNext = !relatedVideos.isEmpty
        } else {
            let fallbackQuery = video.title.isEmpty ? nil : video.title
            if let query = fallbackQuery {
                let searched = try? await api.search(query: query)
                guard ownsPlayback(generation, videoID: video.id) else { return }
                relatedVideos = searched?.videos.filter { $0.id != video.id }.prefix(InnerTubeClients.maxVideoResults).map { $0 } ?? []
                hasNext = !relatedVideos.isEmpty
            }
        }
        // If the related-videos fetch resolved hasNext=false but this is a queue
        // video that still has a subsequent item, restore hasNext=true so the
        // next button stays enabled for queue playback.
        if !hasNext,
           video.playlistId == CurrentQueueStore.playlistID,
           let idx = video.playlistIndex {
            let next = await currentQueue.videoAt(index: idx + 1)
            guard ownsPlayback(generation, videoID: video.id) else { return }
            hasNext = next != nil
        }
        if let status = nextInfo?.likeStatus { likeDislike.setLikeStatus(status) }
        if let ch = nextInfo?.chapters, !ch.isEmpty {
            chapters = ch
            playerLog.notice("[chapters] applied \(ch.count) chapters for \(video.id)")
        } else {
            playerLog.notice("[chapters] none for \(video.id) (nextInfo chapters=\(nextInfo?.chapters.count ?? -1))")
        }

        // hasNext is now fully resolved (related videos + queue fallback). Update the
        // lock-screen now-playing info so nextTrackCommand.isEnabled reflects the real
        // state. Without this call the next/prev buttons only appear if hasNext was
        // already true during phase-1 (playlist videos); for home-feed autoplay the
        // buttons are permanently missing.
        #if canImport(UIKit)
        updateNowPlayingInfo()
        #endif

        } // end of non-inject related-videos branch

        guard ownsPlayback(generation, videoID: video.id) else { return }

        // --- End cards ---
        if let cachedCards = cached.endCards, !cached.staleFields.contains(.endCards) {
            playerLog.notice("cache HIT: endCards (skipping network)")
            endCards = cachedCards
        } else if let staleCards = cached.endCards, cached.staleFields.contains(.endCards) {
            playerLog.notice("SWR: endCards stale — using cached, revalidating in background")
            endCards = staleCards
            let videoId = video.id
            Task(priority: .background) { [api = self.api] in
                if let fresh = try? await api.fetchEndCards(videoId: videoId) {
                    await VideoPreloadCache.shared.store(endCards: fresh, for: videoId)
                }
            }
        } else if !info.endCards.isEmpty {
            endCards = info.endCards
            playerLog.notice("endCards: \(info.endCards.count) from primary response")
            await VideoPreloadCache.shared.store(endCards: info.endCards, for: video.id)
        } else {
            do {
                let webCards = try await api.fetchEndCards(videoId: video.id)
                guard ownsPlayback(generation, videoID: video.id) else { return }
                endCards = webCards
                playerLog.notice("endCards: \(webCards.count) from web client fallback")
                await VideoPreloadCache.shared.store(endCards: webCards, for: video.id)
            } catch {
                guard ownsPlayback(generation, videoID: video.id) else { return }
                playerLog.error("endCards fetch failed: \(error.localizedDescription)")
                endCards = []
            }
        }

        guard ownsPlayback(generation, videoID: video.id) else { return }

        // --- Tracking URLs ---
        guard authGeneration == authSnapshotGeneration else {
            authTrackingTask?.cancel()
            tracker.setTrackingURLs(nil)
            playerLog.notice("discarded tracking URLs from superseded auth snapshot")
            return
        }
        let resolvedTrackingURLs: PlaybackTrackingURLs?
        if let cachedTracking = cachedTrackingURLs {
            resolvedTrackingURLs = cachedTracking
            playerLog.notice("cache HIT: trackingURLs")
        } else {
            resolvedTrackingURLs = await authTrackingTask?.value ?? info.trackingURLs
            let accepted = await VideoPreloadCache.shared.store(
                trackingURLs: resolvedTrackingURLs,
                nextInfo: nil,
                for: video.id,
                authGeneration: authGeneration
            )
            guard accepted else {
                tracker.setTrackingURLs(nil)
                return
            }
        }
        guard !Task.isCancelled, authGeneration == authSnapshotGeneration else {
            tracker.setTrackingURLs(nil)
            return
        }
        tracker.setTrackingURLs(resolvedTrackingURLs)
        playerLog.notice("activeTrackingURLs resolved: \(resolvedTrackingURLs != nil ? "account-bound" : "none")")

        // BUG-015 fix: read currentAuthToken per-prefetch-call so a token refresh mid-loop
        // uses the fresh token rather than a stale snapshot captured before the loop starts.
        let neighbourIds = Array(relatedVideos.prefix(3).map(\.id))
        let sponsorCats = settings.activeSponsorCategories
        playerLog.notice("[prefetch] scheduling \(neighbourIds.count) neighbours")
        Task(priority: .background) { [weak self] in
            for videoId in neighbourIds {
                let token = await MainActor.run { self?.currentAuthToken }
                await VideoPreloadCache.shared.prefetch(
                    videoId: videoId,
                    sponsorCategories: sponsorCats,
                    authToken: token,
                    priority: .speculative
                )
            }
        }

    }
}
