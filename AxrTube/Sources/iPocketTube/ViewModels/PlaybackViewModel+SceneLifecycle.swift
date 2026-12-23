import AVFoundation
import os
#if canImport(UIKit)
import UIKit
#endif
import MediaPlayer
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

extension PlaybackViewModel {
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
        route.record("lifecycle.foreground", route.interruption.userWantsPlayback ? "playIntent" : "pausedIntent")
        if route.retireMissedSilenceHint() { return }
        guard !videoEnded, !isQualityChangePending, route.allowsPlayback else { return }
        if route.hasAirPlayAudio, item.status == .readyToPlay {
            // Возврат в приложение не разрешает запускать приёмник, вставший
            // по неизвестной причине: следующее касание должно быть «Play».
            if route.isClassifyingPause { return }
            if player.timeControlStatus == .paused, route.zeroRateDecision(for: item) == .preserveUnattributedPause {
                if isPlaying, player.rate == 0, !isLoading, !isScrubbing, pendingSeekTarget == nil {
                    route.unattributedAirPlayPause(item: item)
                }
                return
            }
        }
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
        noteAirPlayTimelineTransition()
        synchronizePlaybackTimeFromPlayer(reason: "scene inactive")
        route.record("lifecycle.inactive", isPlaying ? "playing" : "paused")
        if player.currentItem != nil { updateNowPlayingInfo() }
    }

    /// Call when the app enters the background.
    /// Pauses playback when the user has disabled background audio.
    public func handleBackground() {
        playbackSceneState = .background
        noteAirPlayTimelineTransition()
        synchronizePlaybackTimeFromPlayer(reason: "background")
        let action = route.interruption.enteredBackground(
            playbackAllowed: settings.backgroundPlaybackEnabled, wasPlaying: isPlaying)
        route.record("lifecycle.background", "\(action)")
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
        route.cancelPendingWork()
        route.interruption.userPaused()
        engine.pause()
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
        engine.finishPreparing()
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
        setupRemoteCommandCenter()
        // Re-establish the rate KVO observer (invalidated in suspend()) so isPlaying
        // stays in sync with the player again for this resumed session.
        setupRateObserver()
        if let item = player.currentItem { observeItemLifecycle(item) }
        route.userPlay(reason: "player resume")
        showControls()
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = true
        updateNowPlayingPlayback()
        #endif
    }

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
        engine.stop()
        // fix12: Do NOT call engine.install(nil) — keep the AVPlayerItem
        // alive so load() can detect and reuse it if the same video is re-opened within
        // a short window. Saves the ~1.27s load for hot same-video replays.
        // load() calls replaceCurrentItem(nil) when a different video is requested.
        parkedVideoId = discardItem ? nil : currentVideo?.id
        if discardItem {
            endStreamCacheSession()
            engine.install(nil)
            moveWatchedOwner(to: nil)
        }
        route.cancelPendingWork()
        route.interruption.userPaused()
        route.audio.deactivate(reason: "player stop")
        loadTask?.cancel()
        loadTask = nil
        // Поиск источника не должен поставить элемент после остановки.
        cancelPendingStreamRecovery()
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
}
