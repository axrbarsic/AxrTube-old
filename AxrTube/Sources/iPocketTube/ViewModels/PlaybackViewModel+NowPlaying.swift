import AVFoundation
import os
#if canImport(UIKit)
import UIKit
import MediaPlayer
#endif
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// File-scope factory — deliberately nonisolated so MPMediaItemArtwork can invoke the
// returned closure from MediaPlayer's internal serial queue without triggering the
// Swift 6 actor-isolation assertion (_swift_task_checkIsolatedSwift → EXC_BREAKPOINT).
// An inline closure defined inside a @MainActor method inherits @MainActor isolation
// even when it only captures a value-type snapshot; extracting it here breaks that.
#if canImport(UIKit)
private func makeNonisolatedArtworkProvider(image: UIImage) -> (CGSize) -> UIImage {
    { _ in image }
}
#endif

// MARK: - Now Playing (lock screen + Dynamic Island)

#if canImport(UIKit)
extension PlaybackViewModel {

    /// Restores the category and mode that media-services reset or another app may
    /// have cleared, without taking ownership of the route.
    @discardableResult
    nonisolated static func configurePlaybackAudioSession(
        reason: String,
        mixWithOtherAudio: Bool = false
    ) -> Bool {
        let session = AVAudioSession.sharedInstance()
        AudioDiagnostics.shared.record(
            event: "session.configure.request",
            decision: reason
        )
        do {
            // Ask iOS to interrupt this continuous-content session for short spoken
            // prompts (for example AirPods announcements) instead of ducking it.
            if mixWithOtherAudio, session.routeSharingPolicy == .default {
                if session.category != .playback || session.mode != .spokenAudio
                    || !session.categoryOptions.contains(.mixWithOthers) {
                    try session.setCategory(.playback, mode: .spokenAudio, options: .mixWithOthers)
                }
            } else if session.category != .playback || session.mode != .spokenAudio
                || (session.routeSharingPolicy == .default && session.categoryOptions.contains(.mixWithOthers)) {
                try session.setCategory(.playback, mode: .spokenAudio)
            }
            AudioDiagnostics.shared.record(
                event: "session.configure.success",
                decision: reason
            )
            playerLog.notice("[audioSession] configured for \(reason)")
            return true
        } catch {
            AudioDiagnostics.shared.record(
                event: "session.configure.failure",
                decision: reason,
                error: error
            )
            playerLog.error("[audioSession] configuration failed for \(reason): \(error.localizedDescription)")
            return false
        }
    }

    /// Reasserts the complete playback-session contract before any remote resume.
    /// iOS may leave the session inactive after a device-lock transition even though
    /// AVPlayer still accepts a new rate; that produces a moving timeline with no
    /// audible route. This method is nonisolated so the MediaPlayer command callback
    /// can finish activation before it reports `.success` to the Lock Screen.
    @discardableResult
    nonisolated static func activatePlaybackAudioSession(
        reason: String,
        mixWithOtherAudio: Bool = false
    ) -> Bool {
        let session = AVAudioSession.sharedInstance()
        guard configurePlaybackAudioSession(reason: reason, mixWithOtherAudio: mixWithOtherAudio) else { return false }
        AudioDiagnostics.shared.record(
            event: "session.activate.request",
            decision: reason
        )
        do {
            try session.setActive(true)
            AudioDiagnostics.shared.record(
                event: "session.activate.success",
                decision: reason
            )
            playerLog.notice("[audioSession] active for \(reason)")
            return true
        } catch {
            AudioDiagnostics.shared.record(
                event: "session.activate.failure",
                decision: reason,
                error: error
            )
            playerLog.error("[audioSession] activation failed for \(reason): \(error.localizedDescription)")
            return false
        }
    }

    private var wantsAirPlayAudioMixing: Bool {
        let session = AVAudioSession.sharedInstance()
        return AirPlayAudioMixingPolicy.allowsMixing(
            preferenceEnabled: settings.airPlayMixesWithOtherAudio,
            airPlayOutputActive: session.currentRoute.outputs.contains { $0.portType == .airPlay },
            usesDefaultRouteSharing: session.routeSharingPolicy == .default
        )
    }

    func activateCurrentPlaybackAudioSession(reason: String) -> Bool {
        observeAirPlayAudioRouteEvidence()
        return audioSessionActivator?(reason)
            ?? Self.activatePlaybackAudioSession(reason: reason, mixWithOtherAudio: wantsAirPlayAudioMixing)
    }

    private var currentAirPlayPort: String? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }?.uid
    }

    /// Call this before reconciling route flags. It never selects an output:
    /// only a same-receiver observation can clear a transient route-only hold.
    func observeAirPlayAudioRouteEvidence() {
        audioInterruptionState.observeExternalOutput(port: currentAirPlayPort)
    }

    /// Consult Apple's live hint on foreground entry, not a timeout or a
    /// guessed phone-call end. This never selects or forces an output route.
    func reconcileForegroundAirPlayHint() -> Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        let session = AVAudioSession.sharedInstance()
        let port = currentAirPlayPort
        guard let action = audioInterruptionState.reconcileAirPlaySecondaryHint(
            stillSilenced: session.secondaryAudioShouldBeSilencedHint, externalPort: port
        ) else { return false }
        AudioDiagnostics.shared.record(event: "airplay.secondaryHint.foreground",
                                      decision: "live hint cleared: \(action)", player: player,
                                      recoveryGeneration: audioInterruptionGeneration)
        if action == .rebuildGraphAndResume {
            startPendingInterruptionResume(generation: audioInterruptionGeneration,
                                           reason: "foreground: AirPlay secondary hint cleared")
        }
        return true
    }

    /// Preference and route changes must not activate playback or touch a
    /// recording session. Repeated route notifications are no-ops once applied.
    func refreshAirPlayAudioMixingPreference(preferenceChanged: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        let shouldMix = wantsAirPlayAudioMixing
        if preferenceChanged {
            let audioAirPlay = session.currentRoute.outputs.contains { $0.portType == .airPlay }
            AudioDiagnostics.shared.record(
                event: "airplay.audioMixing.preference",
                decision: "optIn=\(settings.airPlayMixesWithOtherAudio) audioAirPlay=\(audioAirPlay) "
                    + "externalVideo=\(player.isExternalPlaybackActive) routePolicy=\(session.routeSharingPolicy.rawValue) "
                    + "eligible=\(shouldMix)",
                player: player
            )
        }
        guard !isHandlingAudioInterruption, !audioInterruptionState.mediaServicesAreLost,
              session.category == .playback, session.mode == .spokenAudio,
              session.routeSharingPolicy == .default else { return }
        let original = session.categoryOptions
        guard original.contains(.mixWithOthers) != shouldMix else { return }
        var options = original
        if shouldMix { options.insert(.mixWithOthers) } else { options.remove(.mixWithOthers) }
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: options)
            AudioDiagnostics.shared.record(
                event: "airplay.audioMixing", decision: shouldMix ? "enabled" : "disabled", player: player
            )
        } catch {
            AudioDiagnostics.shared.record(
                event: "airplay.audioMixing.failed", decision: "existing configuration preserved", error: error
            )
        }
    }

    /// Stops owning the route so microphone/call sessions can start without iPocketTube
    /// repeatedly reacquiring audio in the background.
    @discardableResult
    nonisolated static func deactivatePlaybackAudioSession(reason: String) -> Bool {
        AudioDiagnostics.shared.record(
            event: "session.deactivate.request",
            decision: reason
        )
        do {
            try AVAudioSession.sharedInstance().setActive(
                false,
                options: .notifyOthersOnDeactivation
            )
            AudioDiagnostics.shared.record(
                event: "session.deactivate.success",
                decision: reason
            )
            playerLog.notice("[audioSession] yielded route for \(reason)")
            return true
        } catch {
            AudioDiagnostics.shared.record(
                event: "session.deactivate.failure",
                decision: reason,
                error: error
            )
            playerLog.error("[audioSession] deactivation failed for \(reason): \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func resumeAudiblePlayback(
        reason: String,
        countAutomaticResume: Bool = false,
        sessionAlreadyActivated: Bool = false
    ) -> Bool {
        #if os(iOS)
        guard !localDubbingManager.isPlaying else {
            player.pause()
            isPlaying = false
            return false
        }
        #endif
        guard player.currentItem != nil,
              audioInterruptionState.allowsAutomaticPlayback else {
            AudioDiagnostics.shared.record(
                event: "recovery.resume.rejected",
                decision: reason,
                player: player,
                recoveryGeneration: audioInterruptionGeneration
            )
            return false
        }
        if videoEnded {
            videoEnded = false
            seek(to: 0)
        }
        guard requestPlaybackStart(reason: reason, sessionAlreadyActivated: sessionAlreadyActivated) else { return false }
        if countAutomaticResume { audioInterruptionResumeCount &+= 1 }
        updateNowPlayingPlayback()
        AudioDiagnostics.shared.record(
            event: "recovery.resume.commanded",
            decision: reason,
            player: player,
            recoveryGeneration: audioInterruptionGeneration
        )
        scheduleAudioRecoveryVerification(reason: reason)
        return true
    }

    /// Detaches and reattaches the current item after an interruption so AVPlayer
    /// creates a fresh presentation/audio renderer. A media-services reset uses a
    /// new AVPlayerItem backed by the same asset, per Apple's reinitialisation rule.
    @discardableResult
    private func rebuildPlaybackGraph(
        reason: String,
        useFreshItem: Bool,
        resumeAfterRebuild: Bool,
        countAutomaticResume: Bool = false
    ) -> Bool {
        guard let oldItem = player.currentItem else {
            AudioDiagnostics.shared.record(
                event: "recovery.graph.missingItem",
                decision: reason,
                player: player,
                recoveryGeneration: audioInterruptionGeneration
            )
            return false
        }

        let token = audioInterruptionGeneration
        let playback = playbackGeneration
        let position = max(0, pendingSeekTarget ?? savedPositionToRestore ?? airPlayHandoffPosition() ?? currentTime)
        let replacement: AVPlayerItem
        if useFreshItem {
            replacement = AVPlayerItem(asset: oldItem.asset)
            replacement.preferredForwardBufferDuration = oldItem.preferredForwardBufferDuration
            replacement.canUseNetworkResourcesForLiveStreamingWhilePaused =
                oldItem.canUseNetworkResourcesForLiveStreamingWhilePaused
            replacement.audioMix = oldItem.audioMix
            replacement.videoComposition = oldItem.videoComposition
        } else {
            replacement = oldItem
        }

        audioRecoveryVerificationTask?.cancel()
        player.pause()
        isPlaying = false
        isSwappingItem = true
        player.replaceCurrentItem(with: nil)
        player.replaceCurrentItem(with: replacement)
        // This flag covers the synchronous graph swap, not its asynchronous
        // seek. A cancelled seek or a new selection must not strand the flag.
        isSwappingItem = false
        observeItemLifecycle(replacement)
        AudioDiagnostics.shared.record(
            event: "recovery.graph.rebuilt",
            decision: reason,
            player: player,
            recoveryGeneration: token
        )

        let finish: @Sendable () -> Void = { [weak self, weak replacement] in
            Task { @MainActor [weak self, weak replacement] in
                guard let self, let replacement, self.player.currentItem === replacement,
                      self.ownsPlayback(playback) else { return }
                guard self.audioInterruptionGeneration == token else {
                    AudioDiagnostics.shared.record(
                        event: "recovery.graph.staleCompletion",
                        decision: "ignored",
                        player: self.player,
                        recoveryGeneration: token,
                        itemID: self.currentVideo?.id
                    )
                    return
                }
                guard !self.audioInterruptionState.mediaServicesAreLost,
                      (!resumeAfterRebuild || !self.isHandlingAudioInterruption) else {
                    self.player.pause()
                    self.isPlaying = false
                    self.updateNowPlayingPlayback()
                    AudioDiagnostics.shared.record(
                        event: "recovery.graph.completionDiscarded",
                        decision: reason,
                        player: self.player,
                        recoveryGeneration: token
                    )
                    return
                }
                if resumeAfterRebuild {
                    _ = self.resumeAudiblePlayback(
                        reason: reason,
                        countAutomaticResume: countAutomaticResume
                    )
                } else {
                    self.player.pause()
                    self.isPlaying = false
                    self.updateNowPlayingPlayback()
                    AudioDiagnostics.shared.record(
                        event: "recovery.graph.readyPaused",
                        decision: reason,
                        player: self.player,
                        recoveryGeneration: token
                    )
                }
            }
        }

        if position > 0 {
            player.seek(
                to: CMTime(seconds: position, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { finished in
                // An interrupted seek belongs to the newer command.
                if finished { finish() }
            }
        } else {
            finish()
        }
        return true
    }

    private func scheduleAudioRecoveryVerification(reason: String) {
        audioRecoveryVerificationTask?.cancel()
        let token = audioInterruptionGeneration
        let wasExternal = usesAirPlayRoute || isAirPlaying
        guard let checkedItem = player.currentItem else { return }
        audioRecoveryVerificationTask = Task { @MainActor [weak self, weak checkedItem] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, let checkedItem, !Task.isCancelled else { return }
            self.verifyAudioRecovery(reason: reason, token: token, checkedItem: checkedItem,
                                     hadExternalRoute: wasExternal)
        }
    }

    /// Evaluate a single transport sample without treating receiver setup as failure.
    func verifyAudioRecovery(reason: String, token: UInt, checkedItem: AVPlayerItem, hadExternalRoute: Bool) {
        guard player.currentItem === checkedItem,
              audioInterruptionGeneration == token,
              isPlaying,
              !isHandlingAudioInterruption else { return }

        let routeIsAvailable = !AVAudioSession.sharedInstance().currentRoute.outputs.isEmpty
        let playerIsAdvancing = player.rate > 0
            && player.timeControlStatus != .paused
            && player.status != .failed
            && player.currentItem?.status != .failed
        guard routeIsAvailable && playerIsAdvancing else {
            if (hadExternalRoute || usesAirPlayRoute || isAirPlaying),
               player.status != .failed, checkedItem.status != .failed {
                // Receiver negotiation may outlive this local check. Item
                // failure and the existing progress watch own real failures.
                AudioDiagnostics.shared.record(event: "airplay.resume.waitForReceiver",
                                               decision: "preserveItem", player: player)
                return
            }
            player.pause()
            isPlaying = false
            updateNowPlayingPlayback()
            if routeIsAvailable,
               player.currentItem != nil,
               lastAudioGraphRepairGeneration != token {
                lastAudioGraphRepairGeneration = token
                AudioDiagnostics.shared.record(
                    event: "recovery.verify.repairGraph",
                    decision: reason,
                    player: player,
                    recoveryGeneration: token,
                    itemID: currentVideo?.id
                )
                _ = rebuildPlaybackGraph(
                    reason: "\(reason) graph repair",
                    useFreshItem: true,
                    resumeAfterRebuild: true
                )
                return
            }
            audioInterruptionState.invalidatePendingRecovery()
            AudioDiagnostics.shared.record(
                event: "recovery.verify.failed",
                decision: "stayPaused",
                player: player,
                recoveryGeneration: token
            )
            return
        }
        AudioDiagnostics.shared.record(
            event: "recovery.verify.transportHealthy",
            decision: reason,
            player: player,
            recoveryGeneration: token
        )
    }

    private func startPendingInterruptionResume(
        generation: UInt,
        reason: String
    ) {
        guard !audioInterruptionState.pendingResumeAwaitsSeek else { return }
        audioInterruptionResumeTask?.cancel()
        audioInterruptionResumeTask = nil
        endInterruptionBackgroundTask()
        guard let item = player.currentItem else {
            audioInterruptionState.cancelPendingResume()
            return
        }
        guard audioInterruptionState.mayResumeOnOutput(externalPort: currentAirPlayPort) else {
            AudioDiagnostics.shared.record(event: "airplay.resume.waitForRoute",
                                           decision: "neverResumeOnLocalSpeaker", player: player)
            return
        }
        let airPlayAnchor = captureLocalAirPlayResumePosition(item)
        let delays = audioInterruptionRetryDelays
        beginInterruptionBackgroundTask()
        let backgroundID = audioInterruptionBackgroundTaskID
        audioInterruptionResumeTask = Task { @MainActor [weak self, weak item] in
            guard let self else { return }
            defer {
                if self.audioInterruptionBackgroundTaskID == backgroundID { self.endInterruptionBackgroundTask() }
                if !Task.isCancelled, self.audioInterruptionGeneration == generation {
                    self.audioInterruptionResumeTask = nil
                }
            }
            guard let item else { return }
            for attempt in 0...delays.count {
                if attempt > 0 {
                    try? await Task.sleep(for: delays[attempt - 1])
                }
                guard !Task.isCancelled,
                      self.player.currentItem === item,
                      self.audioInterruptionState.acceptsPendingResume(
                        generation: generation
                      ) else {
                    AudioDiagnostics.shared.record(
                        event: "interruption.resume.cancelled",
                        decision: "staleOrUserAction attempt=\(attempt)",
                        player: self.player,
                        recoveryGeneration: generation,
                        itemID: self.currentVideo?.id,
                        commandGeneration: self.nowPlayingSourceState.generation
                    )
                    return
                }

                let attemptReason = "\(reason) attempt \(attempt + 1)"
                guard self.audioInterruptionState.mayResumeOnOutput(externalPort: self.currentAirPlayPort) else { return }
                let activated = self.activateCurrentPlaybackAudioSession(reason: attemptReason)
                AudioDiagnostics.shared.record(
                    event: "interruption.resume.activation",
                    decision: activated
                        ? "success attempt=\(attempt + 1)"
                        : "transientFailure attempt=\(attempt + 1)",
                    player: self.player,
                    recoveryGeneration: generation,
                    itemID: self.currentVideo?.id,
                    commandGeneration: self.nowPlayingSourceState.generation
                )
                guard activated else { continue }
                let heldPort = self.audioInterruptionState.externalRouteWasLost ? self.currentAirPlayPort : nil
                guard self.audioInterruptionState.authorizePendingResume(
                    generation: generation, externalPort: self.currentAirPlayPort
                ) else { return }
                guard self.resumeAudiblePlayback(
                    reason: reason,
                    countAutomaticResume: true, sessionAlreadyActivated: true
                ) else {
                    if let heldPort, self.audioInterruptionState.acceptsPendingResume(generation: generation) {
                        self.audioInterruptionState.noteExternalRouteLoss(port: heldPort)
                    }
                    if self.takeDeferredAirPlayStart(for: item, intent: generation, completion: { [weak self, weak item] verified in
                        guard let self, let item, self.player.currentItem === item,
                              self.audioInterruptionState.acceptsPendingResume(generation: generation) else { return }
                        self.audioInterruptionState.setResumeAwaitingSeek(false, generation: generation)
                        guard verified else {
                            self.audioInterruptionState.cancelPendingResume()
                            return
                        }
                        // This is a later, verified seek. Acquire a fresh audio
                        // session once rather than reusing an old activation.
                        self.startPendingInterruptionResume(generation: generation, reason: "verified AirPlay resume seek")
                    }) {
                        self.audioInterruptionState.setResumeAwaitingSeek(true, generation: generation)
                        return
                    }
                    continue
                }
                guard self.audioInterruptionState.completePendingResume(generation: generation) else { return }
                if let airPlayAnchor {
                    self.verifyLocalAirPlayResumePosition(airPlayAnchor, item: item)
                }
                return
            }

            guard !Task.isCancelled,
                  self.audioInterruptionState.acceptsPendingResume(
                    generation: generation
                  ) else { return }
            self.audioInterruptionState.cancelPendingResume()
            self.player.pause()
            self.isPlaying = false
            self.updateNowPlayingPlayback()
            AudioDiagnostics.shared.record(
                event: "interruption.resume.exhausted",
                decision: "stayPaused attempts=\(delays.count + 1)",
                player: self.player,
                recoveryGeneration: generation,
                itemID: self.currentVideo?.id,
                commandGeneration: self.nowPlayingSourceState.generation
            )
        }
    }

    private func beginInterruptionBackgroundTask() {
        guard audioInterruptionBackgroundTaskID == .invalid else { return }
        audioInterruptionBackgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "iPocketTube audio interruption recovery"
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.audioInterruptionResumeTask?.cancel()
                self.endInterruptionBackgroundTask()
                AudioDiagnostics.shared.record(
                    event: "interruption.resume.expired",
                    decision: "stayPaused",
                    player: self.player,
                    recoveryGeneration: self.audioInterruptionGeneration,
                    itemID: self.currentVideo?.id
                )
            }
        }
    }

    func endInterruptionBackgroundTask() {
        guard audioInterruptionBackgroundTaskID != .invalid else { return }
        let identifier = audioInterruptionBackgroundTaskID
        audioInterruptionBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }

    /// A microphone app can send MediaRemote Pause shortly before the matching
    /// route/interruption notifications. Pause the transport immediately, but
    /// defer classifying it as user intent for one short causal window. If a
    /// system interruption arrives, that event owns the pause instead.
    func cancelRemotePauseClassification() {
        remotePauseClassificationID = nil
        remotePauseClassificationTask?.cancel()
        remotePauseClassificationTask = nil
    }

    func performRemotePause(reason: String) {
        classifyTransportPause(reason: reason, unattributedAirPlayItem: nil)
    }

    func performUnattributedAirPlayPause(item: AVPlayerItem) {
        classifyTransportPause(reason: "AirPlay item stopped without buffer evidence", unattributedAirPlayItem: item)
    }

    private func classifyTransportPause(reason: String, unattributedAirPlayItem: AVPlayerItem?) {
        if isHandlingAudioInterruption {
            performUserPause(reason: reason)
            return
        }
        checkpointPlaybackPosition()
        audioRecoveryVerificationTask?.cancel()
        audioInterruptionResumeTask?.cancel()
        cancelRemotePauseClassification()
        let generation = audioInterruptionGeneration
        let pauseID = UUID()
        remotePauseClassificationID = pauseID
        cancelStallRecovery()
        cancelPlaybackProgressWatch()
        // The unknown AirPlay case already has rate=0; do not issue another
        // command to the receiver solely from that observation.
        if unattributedAirPlayItem == nil { player.pause() }
        isPlaying = false
        updateNowPlayingPlayback()
        let isUnattributedAirPlay = unattributedAirPlayItem != nil
        AudioDiagnostics.shared.record(
            event: isUnattributedAirPlay ? "airplay.pause.pendingClassification" : "remote.pause.pendingClassification",
            decision: reason,
            player: player,
            recoveryGeneration: generation,
            itemID: currentVideo?.id
        )
        remotePauseClassificationTask = Task { @MainActor [weak self, weak unattributedAirPlayItem] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, self.remotePauseClassificationID == pauseID else { return }
            defer {
                self.remotePauseClassificationID = nil
                self.remotePauseClassificationTask = nil
            }
            guard !Task.isCancelled, self.audioInterruptionGeneration == generation,
                  !self.isHandlingAudioInterruption else { return }
            if isUnattributedAirPlay {
                guard let unattributedAirPlayItem, self.player.currentItem === unattributedAirPlayItem,
                      self.hasAirPlayAudioOutput else { return }
                // Do not latch an unknown pause if the transport recovered,
                // entered a real wait, or supplied buffering evidence meanwhile.
                if self.player.timeControlStatus != .paused {
                    if self.player.rate > 0 && self.player.timeControlStatus == .playing {
                        self.isPlaying = true
                        self.updateNowPlayingPlayback()
                    }
                    return
                }
                if self.hasRecentAirPlayBufferStall(for: unattributedAirPlayItem) { return }
            }
            self.audioInterruptionState.userPaused()
            AudioDiagnostics.shared.record(
                event: isUnattributedAirPlay ? "airplay.pause.awaitingExplicitPlay" : "remote.pause.classifiedUser",
                decision: reason,
                player: self.player,
                recoveryGeneration: self.audioInterruptionGeneration,
                itemID: self.currentVideo?.id
            )
        }
    }

    func performUserPause(reason: String) {
        cancelDeferredAirPlayStart()
        cancelStallRecovery()
        cancelPlaybackProgressWatch()
        checkpointPlaybackPosition()
        audioRecoveryVerificationTask?.cancel()
        audioInterruptionResumeTask?.cancel()
        cancelRemotePauseClassification()
        endInterruptionBackgroundTask()
        audioInterruptionState.userPaused()
        player.pause()
        isPlaying = false
        updateNowPlayingPlayback()
        AudioDiagnostics.shared.record(
            event: "user.pause",
            decision: reason,
            player: player,
            recoveryGeneration: audioInterruptionGeneration
        )
    }

    func performUserPlay(reason: String) {
        #if os(iOS)
        localDubbingManager.stopPlayback()
        #endif
        audioInterruptionResumeTask?.cancel()
        cancelRemotePauseClassification()
        endInterruptionBackgroundTask()
        if resumeCombatIfIdle(userInitiated: true) { return }
        guard player.currentItem != nil,
              nowPlayingSourceState.itemKey != nil,
              !audioInterruptionState.mediaServicesAreLost else {
            player.pause()
            isPlaying = false
            updateNowPlayingPlayback()
            AudioDiagnostics.shared.record(
                event: "user.play.rejected",
                decision: "\(reason) missingItemOrMediaServicesLost",
                player: player,
                recoveryGeneration: audioInterruptionGeneration,
                itemID: currentVideo?.id
            )
            return
        }
        // Session activation must succeed before a manual Play can take audio
        // ownership back from a missing-ended interruption.
        guard activateCurrentPlaybackAudioSession(reason: reason) else {
            player.pause()
            isPlaying = false
            updateNowPlayingPlayback()
            return
        }
        let wasRecoveringMissingEnded = isHandlingAudioInterruption
        let action = audioInterruptionState.userRequestedPlay()
        observeAirPlayAudioRouteEvidence()
        allowExplicitStartDuringVerifiedAirPlaySeek()
        if !usesAirPlayRoute { applyAirPlayLocalPlayIntent() }
        // iOS не позволяет приложению само вернуть приёмник, поэтому говорим об этом прямо.
        if airPlayWasInterrupted {
            airPlayWasInterrupted = false
            if !usesAirPlayRoute { toastMessage = "AirPlay отключился: звук идёт с iPhone. Выберите приёмник снова" }
        }
        if wasRecoveringMissingEnded {
            AudioDiagnostics.shared.record(
                event: "interruption.manualRecovery",
                decision: "\(reason) \(action)",
                player: player,
                recoveryGeneration: audioInterruptionGeneration,
                itemID: currentVideo?.id
            )
        }
        let item = player.currentItem
        let anchor = hasAirPlayAudioOutput ? item.flatMap { captureLocalAirPlayResumePosition($0) } : nil
        if resumeAudiblePlayback(reason: reason, sessionAlreadyActivated: true), let item, let anchor, player.currentItem === item {
            verifyLocalAirPlayResumePosition(anchor, item: item)
        }
    }

    func handleAudioInterruption(
        type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions = [],
        reason: UInt? = nil,
        wasSuspended: Bool = false,
        source: AudioInterruptionStateMachine.Source = .systemInterruption
    ) {
        AudioDiagnostics.shared.record(
            event: "interruption.notification",
            decision: "\(source) \(type == .began ? "began" : "ended")",
            player: player,
            interruptionType: type.rawValue,
            interruptionOptions: options.rawValue,
            interruptionReason: reason,
            interruptionWasSuspended: wasSuspended,
            recoveryGeneration: audioInterruptionGeneration
        )
        switch type {
        case .began:
            observeAirPlayAudioRouteEvidence()
            noteAirPlayTimelineTransition()
            if source == .systemInterruption {
                suspendAirPlayLocalReturn()
                if isAirPlaying || usesAirPlayRoute {
                    audioInterruptionState.noteExternalRouteLoss(port: currentAirPlayPort)
                }
            }
            // Duplicate began notifications are possible while voice input negotiates
            // its route. Never overwrite the original was-playing snapshot with the
            // paused state from a later duplicate.
            let previousState = audioInterruptionState.diagnosticSummary
            audioInterruptionResumeTask?.cancel()
            cancelRemotePauseClassification()
            let action = audioInterruptionState.sourceBegan(
                source,
                wasPlaying: isPlaying || player.rate > 0,
                externalPort: currentAirPlayPort
            )
            if source == .systemInterruption {
                routeDisconnectedInterruptionGeneration = reason
                    == AVAudioSession.InterruptionReason.routeDisconnected.rawValue
                    ? audioInterruptionGeneration
                    : nil
            }
            AudioDiagnostics.shared.record(
                event: "interruption.transition",
                decision: "\(previousState) -> \(audioInterruptionState.diagnosticSummary) action=\(action)",
                player: player,
                recoveryGeneration: audioInterruptionGeneration,
                itemID: currentVideo?.id,
                commandGeneration: nowPlayingSourceState.generation
            )
            guard action == .pauseAndYield else {
                enforcePlaybackAuthority()
                playerLog.notice("[interruption] duplicate began ignored")
                return
            }
            checkpointPlaybackPosition()
            // A previously scheduled stall retry must never restart playback while
            // the microphone owns the route.
            exhaustiveRetryTask?.cancel()
            exhaustiveRetryTask = nil
            player.pause()
            isPlaying = false
            updateNowPlayingPlayback()
            // The system has already made the session inactive. Apple explicitly
            // recommends updating playback state here, not competing with another
            // setActive transition while the microphone/prompt owns the route.
            playerLog.notice("[interruption] began — player paused and route yielded; wasPlaying=\(self.wasPlayingBeforeInterruption)")
        case .ended:
            let previousState = audioInterruptionState.diagnosticSummary
            let action = audioInterruptionState.sourceEnded(
                source,
                shouldResume: options.contains(.shouldResume),
                externalOutputIsAbsent: currentAirPlayPort == nil
            )
            AudioDiagnostics.shared.record(
                event: "interruption.transition",
                decision: "\(previousState) -> \(audioInterruptionState.diagnosticSummary) action=\(action)",
                player: player,
                recoveryGeneration: audioInterruptionGeneration,
                itemID: currentVideo?.id,
                commandGeneration: nowPlayingSourceState.generation
            )
            guard action != .ignore else {
                playerLog.notice("[interruption] ended without active interruption — ignored")
                return
            }
            endInterruptionBackgroundTask()
            audioInterruptionResumeTask?.cancel()
            routeDisconnectedInterruptionGeneration = nil
            let shouldResume = action == .rebuildGraphAndResume
            playerLog.notice("[interruption] ended — shouldResume=\(shouldResume)")

            if shouldResume {
                // Preserve the current item and exact position. Session activation
                // is retried only for this versioned, system-approved resume.
                startPendingInterruptionResume(
                    generation: audioInterruptionGeneration,
                    reason: "interruption ended"
                )
            } else {
                // Keep AVPlayer and the public state honestly paused. A later remote
                // Play will activate the session synchronously before changing rate.
                player.pause()
                isPlaying = false
                updateNowPlayingPlayback()
            }

        @unknown default:
            break
        }
    }

    private func checkpointPlaybackPosition() {
        guard settings.historyState == .enabled, let video = currentVideo else { return }
        let position = airPlayHandoffPosition() ?? player.currentTime().seconds
        let currentDuration = duration
        guard position.isFinite, currentDuration.isFinite, currentDuration > 0 else { return }
        Task {
            await VideoStateStore.shared.savePassiveCheckpoint(
                videoId: video.id,
                position: position,
                duration: currentDuration
            )
        }
    }

    func handleAudioRouteChange(reason: AVAudioSession.RouteChangeReason, previousAirPlayPort: String? = nil) {
        let wasExternal = previousAirPlayPort != nil || isAirPlaying || usesAirPlayRoute
        if let previousAirPlayPort, currentAirPlayPort == nil { audioInterruptionState.noteExternalRouteLoss(port: previousAirPlayPort) }
        observeAirPlayAudioRouteEvidence()
        if wasExternal { noteAirPlayTimelineTransition() }
        let lostOutput = reason == .oldDeviceUnavailable || reason == .noSuitableRouteForCategory
        if lostOutput, wasExternal, currentAirPlayPort == nil || (previousAirPlayPort != nil && currentAirPlayPort != previousAirPlayPort) {
            suspendAirPlayLocalReturn()
            audioInterruptionState.noteExternalRouteLoss(port: previousAirPlayPort)
        }
        airPlayWasInterrupted = !usesAirPlayRoute && (airPlayWasInterrupted || (wasExternal && isHandlingAudioInterruption))
        checkpointPlaybackPosition()
        reconcileAirPlayRoute()
        refreshAirPlayAudioMixingPreference()
        AudioDiagnostics.shared.record(
            event: "route.change",
            decision: "reason=\(reason.rawValue) policy=\(AVAudioSession.sharedInstance().routeSharingPolicy.rawValue)",
            player: player,
            recoveryGeneration: audioInterruptionGeneration
        )
        if reason == .newDeviceAvailable || reason == .wakeFromSleep
            || reason == .routeConfigurationChange {
            if reason == .newDeviceAvailable, !wasExternal, !audioInterruptionState.externalRouteWasLost,
               routeDisconnectedInterruptionGeneration == audioInterruptionGeneration,
               isHandlingAudioInterruption {
                // Preserve the existing local microphone recovery. A wake or
                // configuration notification is NOT the end of an interruption.
                // A TV interruption always requires the real system end.
                let generation = audioInterruptionGeneration
                let previousState = audioInterruptionState.diagnosticSummary
                routeDisconnectedInterruptionGeneration = nil
                let action = audioInterruptionState.sourceEnded(
                    .systemInterruption,
                    shouldResume: false
                )
                AudioDiagnostics.shared.record(
                    event: "interruption.routeRestored",
                    decision: "\(previousState) -> \(audioInterruptionState.diagnosticSummary) action=\(action)",
                    player: player,
                    recoveryGeneration: generation,
                    itemID: currentVideo?.id,
                    commandGeneration: nowPlayingSourceState.generation
                )
                if action == .rebuildGraphAndResume {
                    startPendingInterruptionResume(
                        generation: generation,
                        reason: "route restored after microphone capture"
                    )
                }
            } else if audioInterruptionState.externalRouteWasLost,
                      audioInterruptionState.pendingSystemResume,
                      audioInterruptionState.mayResumeOnOutput(externalPort: currentAirPlayPort),
                      audioInterruptionResumeTask?.isCancelled != false {
                startPendingInterruptionResume(generation: audioInterruptionGeneration,
                                               reason: "confirmed external route returned after interruption")
            } else if !AirPlayRoutePausePolicy.preservePauseWindow(
                airPlay: hasAirPlayAudioOutput, ready: player.currentItem?.status == .readyToPlay,
                paused: player.timeControlStatus == .paused && player.rate == 0,
                playingIntent: isPlaying, pendingPause: remotePauseClassificationID != nil
            ) {
                _ = audioInterruptionState.routeBecameAvailable()
            }
            setupRemoteCommandCenter()
            if player.currentItem != nil { updateNowPlayingInfo() }
            AudioDiagnostics.shared.record(
                event: "route.ownerReasserted",
                decision: String(reason.rawValue),
                player: player,
                recoveryGeneration: audioInterruptionGeneration,
                itemID: currentVideo?.id,
                commandGeneration: nowPlayingSourceState.generation
            )
            return
        }
        guard (reason == .oldDeviceUnavailable || reason == .noSuitableRouteForCategory),
              !isHandlingAudioInterruption else { return }
        let playbackWasActive = isPlaying || player.rate > 0
        cancelStallRecovery()
        audioInterruptionResumeTask?.cancel()
        let unavailable = audioInterruptionState.routeBecameUnavailable(
            wasPlaying: playbackWasActive,
            previousExternalPort: reason == .oldDeviceUnavailable ? previousAirPlayPort : nil,
            currentExternalPort: currentAirPlayPort
        )
        audioRecoveryVerificationTask?.cancel()
        player.pause()
        isPlaying = false
        updateNowPlayingPlayback()
        if unavailable == .stayPaused {
            AudioDiagnostics.shared.record(event: "airplay.resume.waitForRoute",
                                          decision: "late unplug for receiver already absent at system end",
                                          player: player, recoveryGeneration: audioInterruptionGeneration)
        }
        // Keep the session active on an unplug route change; this is Apple's media
        // playback guidance and avoids a redundant activation race on the new route.
        playerLog.notice("[audioSession] old output route unavailable — staying paused")
    }

    func handleMediaServicesLost() {
        checkpointPlaybackPosition()
        audioInterruptionResumeTask?.cancel()
        cancelRemotePauseClassification()
        endInterruptionBackgroundTask()
        _ = audioInterruptionState.mediaServicesLost(
            wasPlaying: isPlaying || player.rate > 0
        )
        audioRecoveryVerificationTask?.cancel()
        player.pause()
        isPlaying = false
        updateNowPlayingPlayback()
        AudioDiagnostics.shared.record(
            event: "mediaServices.lost",
            decision: "pause",
            player: player,
            recoveryGeneration: audioInterruptionGeneration
        )
        playerLog.notice("[audioSession] media services lost — paused; wasPlaying=\(self.wasPlayingBeforeMediaServicesLoss)")
    }

    func handleMediaServicesReset() {
        audioInterruptionResumeTask?.cancel()
        cancelRemotePauseClassification()
        endInterruptionBackgroundTask()
        let action = audioInterruptionState.mediaServicesReset()
        audioRecoveryVerificationTask?.cancel()
        player.pause()
        isPlaying = false
        updateNowPlayingPlayback()
        _ = Self.configurePlaybackAudioSession(reason: "media services reset")
        AudioDiagnostics.shared.record(
            event: "mediaServices.reset",
            decision: action == .rebuildGraphAndStayPaused ? "rebuildStayPaused" : "stayPaused",
            player: player,
            recoveryGeneration: audioInterruptionGeneration
        )
        if action == .rebuildGraphAndStayPaused {
            _ = rebuildPlaybackGraph(
                reason: "media services reset",
                useFreshItem: true,
                resumeAfterRebuild: false
            )
        }
    }

    func setupAudioSessionObserver() {
        if audioSessionObserver != nil,
           audioRouteChangeObserver != nil,
           mediaServicesLostObserver != nil,
           mediaServicesResetObserver != nil,
           secondaryAudioHintObserver != nil {
            return
        }
        if let observer = audioSessionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = audioRouteChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = mediaServicesLostObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = mediaServicesResetObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = secondaryAudioHintObserver {
            NotificationCenter.default.removeObserver(observer)
        }

        audioSessionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let reasonValue = notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            let wasSuspended = (notification.userInfo?[AVAudioSessionInterruptionWasSuspendedKey] as? NSNumber)?.boolValue ?? false
            Task { @MainActor [weak self] in
                self?.handleAudioInterruption(
                    type: type,
                    options: options,
                    reason: reasonValue,
                    wasSuspended: wasSuspended
                )
            }
        }

        audioRouteChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
            let previous = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let previousAirPlay = previous?.outputs.first { $0.portType == .airPlay }?.uid
            let wasAirPlay = previous.map { _ in previousAirPlay != nil }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let old = wasAirPlay.map { $0 ? "airplay" : "other" } ?? "unknown"
                AudioDiagnostics.shared.record(
                    event: "airplay.route.observed",
                    decision: "previous=\(old) audio=\(self.hasAirPlayAudioOutput) external=\(self.player.isExternalPlaybackActive) intent=\(self.audioInterruptionState.userWantsPlayback)",
                    player: self.player
                )
                self.handleAudioRouteChange(reason: reason, previousAirPlayPort: previousAirPlay)
            }
        }

        mediaServicesLostObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereLostNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMediaServicesLost()
            }
        }

        mediaServicesResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMediaServicesReset()
            }
        }

        secondaryAudioHintObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
                  let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch type {
                case .begin:
                    // This hint is advisory. Never suppress an actual system interruption.
                    // The voluntary app pause can be skipped even when the
                    // system's routing policy does not allow .mixWithOthers.
                    // Do not skip any real AVAudioSession interruption.
                    if self.settings.airPlayMixesWithOtherAudio, self.hasAirPlayAudioOutput ||
                        (self.player.isExternalPlaybackActive &&
                         AVAudioSession.sharedInstance().routeSharingPolicy == .independent) {
                        AudioDiagnostics.shared.record(event: "airplay.secondaryHint.skipped",
                                                       decision: "preference", player: self.player)
                        return
                    }
                    // Ролик, мелькнувший в чужой ленте, не повод рвать звук.
                    // Звонок приходит отдельным системным прерыванием, без паузы.
                    self.secondaryAudioHintTask?.cancel()
                    self.secondaryAudioHintTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(1500))
                        guard !Task.isCancelled, let self else { return }
                        self.secondaryAudioHintTask = nil
                        self.handleAudioInterruption(
                            type: .began,
                            options: [],
                            reason: nil,
                            wasSuspended: false,
                            source: .secondaryAudioHint
                        )
                    }
                case .end:
                    if let pending = self.secondaryAudioHintTask {
                        pending.cancel()
                        self.secondaryAudioHintTask = nil
                        AudioDiagnostics.shared.record(event: "secondaryHint.ignored", decision: "shorter than 1.5 s", player: self.player)
                        return
                    }
                    self.handleAudioInterruption(
                        type: .ended,
                        options: [.shouldResume],
                        reason: nil,
                        wasSuspended: false,
                        source: .secondaryAudioHint
                    )
                @unknown default:
                    break
                }
            }
        }
    }

    func setupRemoteCommandCenter() {
        // The app-lifetime PlaybackViewModel owns remote commands. Repeated loads,
        // ordinary pause, scene background and device lock must not tear down the
        // process-wide MediaPlayer handlers.
        setupAudioSessionObserver()
        let center = MPRemoteCommandCenter.shared()
        guard remotePlayTarget == nil else {
            AudioDiagnostics.shared.record(
                event: "remote.handlers.preserved",
                decision: "already installed",
                player: player,
                recoveryGeneration: audioInterruptionGeneration,
                itemID: currentVideo?.id,
                commandGeneration: nowPlayingSourceState.generation
            )
            return
        }

        remotePlayTarget = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                AudioDiagnostics.shared.record(
                    event: "remote.play",
                    decision: "received",
                    player: self.player,
                    recoveryGeneration: self.audioInterruptionGeneration,
                    itemID: self.currentVideo?.id,
                    commandGeneration: self.nowPlayingSourceState.generation
                )
                self.performUserPlay(reason: "Lock Screen Play")
            }
            return .success
        }
        remotePauseTarget = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                AudioDiagnostics.shared.record(
                    event: "remote.pause",
                    decision: "received",
                    player: self.player,
                    recoveryGeneration: self.audioInterruptionGeneration,
                    itemID: self.currentVideo?.id,
                    commandGeneration: self.nowPlayingSourceState.generation
                )
                self.performRemotePause(reason: "Lock Screen Pause")
            }
            return .success
        }
        remoteToggleTarget = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                AudioDiagnostics.shared.record(
                    event: "remote.toggle",
                    decision: self.isPlaying ? "pause" : "play",
                    player: self.player,
                    recoveryGeneration: self.audioInterruptionGeneration,
                    itemID: self.currentVideo?.id,
                    commandGeneration: self.nowPlayingSourceState.generation
                )
                if self.isPlaying {
                    self.performRemotePause(reason: "Lock Screen Toggle Pause")
                } else {
                    self.performUserPlay(reason: "Lock Screen Toggle Play")
                }
            }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [10]
        remoteSkipForwardTarget = center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor [weak self] in self?.seekRelative(seconds: interval) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [10]
        remoteSkipBackwardTarget = center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor [weak self] in self?.seekRelative(seconds: -interval) }
            return .success
        }
        remotePositionTarget = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
            Task { @MainActor [weak self] in self?.seek(to: position) }
            return .success
        }
        remoteNextTarget = center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.playNext() }
            return .success
        }
        remotePreviousTarget = center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.playPrevious() }
            return .success
        }
        AudioDiagnostics.shared.record(
            event: "remote.handlers.installed",
            decision: "app lifetime owner",
            player: player,
            recoveryGeneration: audioInterruptionGeneration,
            itemID: currentVideo?.id,
            commandGeneration: nowPlayingSourceState.generation
        )
    }

    func updateNowPlayingInfo() {
        guard parkedVideoId == nil else { return }
        let video = playerInfo?.video ?? currentVideo
        guard let video else {
            clearNowPlayingInfo()
            return
        }
        let sourceGeneration = nowPlayingSourceState.activate(itemKey: video.id)
        let activeSummary = nowPlayingSummaryVideoID == video.id
            ? nowPlayingSummaryText.flatMap(TranscriptSummaryPolicy.sanitizedDisplayText)
            : nil
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: activeSummary.map { "Кратко: \($0)" } ?? video.channelTitle,
            MPNowPlayingInfoPropertyMediaType: NSNumber(
                value: (audioOnlyItemActive || video.localMediaKind == .audio
                    ? MPNowPlayingInfoMediaType.audio
                    : MPNowPlayingInfoMediaType.video).rawValue
            ),
            MPNowPlayingInfoPropertyIsLiveStream: NSNumber(value: video.isLive),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: NSNumber(value: currentTime),
            MPNowPlayingInfoPropertyPlaybackRate: NSNumber(value: isPlaying ? Double(player.rate) : 0.0),
        ]
        if activeSummary != nil, !video.channelTitle.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = video.channelTitle
        }
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = NSNumber(value: duration)
        }
        nowPlayingInfoCache = info

        // Artwork — capture the current image by value so the MPMediaItemArtwork closure
        // never captures self. MediaPlayer calls the closure on its private serial queue;
        // capturing self (a @MainActor-isolated type) causes Swift 6 to assert actor
        // isolation via dispatch_assert_queue and throw EXC_BREAKPOINT (fix238).
        if !settings.combatMode, let thumbURL = video.thumbnailURL {
            let snapshot: UIImage = cachedArtwork ?? UIImage()
            let artwork = MPMediaItemArtwork(boundsSize: CGSize(width: 600, height: 600),
                                             requestHandler: makeNonisolatedArtworkProvider(image: snapshot))
            nowPlayingInfoCache[MPMediaItemPropertyArtwork] = artwork

            // Kick off fetch only when the video changes to avoid redundant network hits.
            if cachedArtworkVideoID != video.id {
                cachedArtworkVideoID = video.id
                cachedArtwork = nil
                Task { [weak self, url = thumbURL, videoID = video.id, sourceGeneration] in
                    guard let (data, _) = try? await URLSession.shared.data(from: url),
                          let image = UIImage(data: data) else { return }
                    await MainActor.run { [weak self] in
                        guard let self,
                              self.cachedArtworkVideoID == videoID,
                              self.nowPlayingSourceState.accepts(
                                generation: sourceGeneration,
                                itemKey: videoID
                              ) else {
                            AudioDiagnostics.shared.record(
                                event: "nowPlaying.artwork.stale",
                                decision: "discarded",
                                player: self?.player,
                                itemID: videoID,
                                commandGeneration: sourceGeneration
                            )
                            return
                        }
                        self.cachedArtwork = image
                        // Update the artwork key in the cache with the real image. Use the
                        // nonisolated factory so MediaPlayer can call the closure from its
                        // internal background queue without hitting the Swift 6 actor-isolation
                        // assertion (same fix as the initial artwork registration above).
                        self.nowPlayingInfoCache[MPMediaItemPropertyArtwork] =
                            MPMediaItemArtwork(boundsSize: image.size,
                                               requestHandler: makeNonisolatedArtworkProvider(image: image))
                        self.setNowPlayingInfo(self.nowPlayingInfoCache)
                    }
                }
            }
        }

        // Update next/previous button enabled state.
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = hasNext
        center.previousTrackCommand.isEnabled = hasPrevious

        setNowPlayingInfo(nowPlayingInfoCache)
    }

    func updateNowPlayingPlayback() {
        guard parkedVideoId == nil else { return }
        guard !nowPlayingInfoCache.isEmpty else {
            // Never publish a title-less dictionary: iOS renders it as the ghost
            // Lock Screen card "No Audio". Rehydrate metadata when an item still
            // exists; explicit stop remains the only path that writes nil.
            if currentVideo != nil, player.currentItem != nil {
                updateNowPlayingInfo()
            }
            return
        }
        nowPlayingInfoCache[MPNowPlayingInfoPropertyElapsedPlaybackTime] = NSNumber(value: currentTime)
        nowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: isPlaying ? Double(player.rate) : 0.0)
        setNowPlayingInfo(nowPlayingInfoCache)
    }

    /// Publishes one bounded summary line into the system-owned subtitle slot.
    /// The title, artwork, progress, remote commands, and AirPods contract remain
    /// standard Now Playing metadata. A stale summary can never cross video IDs.
    public func applyNowPlayingSummary(videoID: String, text: String) {
        guard currentVideo?.id == videoID,
              let clean = TranscriptSummaryPolicy.sanitizedDisplayText(text),
              !nowPlayingInfoCache.isEmpty else { return }
        nowPlayingSummaryVideoID = videoID
        nowPlayingSummaryText = clean
        nowPlayingInfoCache[MPMediaItemPropertyArtist] = "Кратко: \(clean)"
        if let channel = currentVideo?.channelTitle, !channel.isEmpty {
            nowPlayingInfoCache[MPMediaItemPropertyAlbumTitle] = channel
        }
        setNowPlayingInfo(nowPlayingInfoCache)
    }

    func clearNowPlayingInfo(expectedGeneration: UInt64? = nil) {
        let generation = expectedGeneration ?? nowPlayingSourceState.generation
        guard nowPlayingSourceState.clear(generation: generation) else {
            AudioDiagnostics.shared.record(
                event: "nowPlaying.clear.stale",
                decision: "discarded",
                player: player,
                recoveryGeneration: audioInterruptionGeneration,
                itemID: currentVideo?.id,
                commandGeneration: generation
            )
            return
        }
        cachedArtwork = nil
        cachedArtworkVideoID = nil
        nowPlayingSummaryVideoID = nil
        nowPlayingSummaryText = nil
        nowPlayingInfoCache = [:]
        setNowPlayingInfo(nil)
    }

    /// Writes to `MPNowPlayingInfoCenter` directly on `@MainActor` (= main thread).
    /// Do NOT use DispatchQueue.main.async here — dispatching async from @MainActor
    /// creates a new GCD block that may lack the proper queue-specific context that
    /// MediaPlayer's internal accessQueue asserts, causing EXC_BREAKPOINT.
    /// Since every caller is already @MainActor-isolated this call is always
    /// synchronous on the main thread.
    private func setNowPlayingInfo(_ info: [String: Any]?) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        AudioDiagnostics.shared.record(
            event: info == nil ? "nowPlaying.clear" : "nowPlaying.publish",
            decision: info == nil ? "explicit stop" : (isPlaying ? "playing" : "paused recoverable"),
            player: player,
            recoveryGeneration: audioInterruptionGeneration,
            itemID: currentVideo?.id,
            commandGeneration: nowPlayingSourceState.generation
        )
    }
}
#endif
