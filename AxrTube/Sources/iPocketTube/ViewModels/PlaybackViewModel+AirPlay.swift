import AVFoundation
import iPocketTubeCore

enum AirPlayRouting {
    @MainActor static func isSelected(_ player: AVPlayer?) -> Bool {
        guard let player else { return false }
        if player.isExternalPlaybackActive { return true }
        #if os(iOS)
        // iOS can select the receiver before AVPlayer has handed off an item.
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #else
        return false
        #endif
    }
}

extension PlaybackViewModel {
    var usesAirPlayRoute: Bool { AirPlayRouting.isSelected(player) }

    func reconcileAirPlayRoute() {
        let selected = usesAirPlayRoute
        var physical: AirPlayReturnCoordinator.ReceiverEvent = .unchanged
        #if os(iOS)
        observeAirPlayAudioRouteEvidence()
        if let id = currentVideo?.id {
            let port = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }?.uid
            physical = airPlayReturnCoordinator.observeReceiver(videoID: id, generation: playbackGeneration, port: port)
        }
        #endif
        if selected != isAirPlaying || physical != .unchanged {
            noteAirPlayTimelineTransition(confirmedExternalReturn: physical == .sameReceiverReturned)
        }
        guard selected != isAirPlaying else { return }
        isAirPlaying = selected
        if selected || isHandlingAudioInterruption { suspendAirPlayLocalReturn() }
        if selected, let item = player.currentItem, handOffPrivateAsset(item) { return }
        #if canImport(UIKit)
        if !selected, let id = currentVideo?.id, returnFromExternalVideoID == id {
            AudioDiagnostics.shared.record(event: "airplay.source.retained", decision: "route loss alone does not replace the item", player: player)
        }
        #endif
        applyAudioOnlyDecision()
    }

    /// A returned receiver or a real system interruption revokes a queued
    /// phone-only rebuild, never an unrelated quality selection.
    func suspendAirPlayLocalReturn() {
        airPlayReturnCoordinator.suspendLocalIntent()
        guard let id = airPlayReturnCoordinator.transition, modeRebuildID == id else { return }
        cancelStreamTransition()
    }

    /// Only explicit local Play may release a mode choice queued on the TV.
    /// This hook itself never resumes playback or reselects an output.
    func applyAirPlayLocalPlayIntent() {
        guard !usesAirPlayRoute, !isHandlingAudioInterruption, !audioInterruptionState.externalRouteWasLost,
              let id = currentVideo?.id, returnFromExternalVideoID == id else { return }
        airPlayReturnCoordinator.userChosePhone(videoID: id, generation: playbackGeneration)
        applyAudioOnlyDecision()
    }

    func handOffPrivateAsset(_ item: AVPlayerItem) -> Bool {
        guard usesAirPlayRoute, !isHandlingAudioInterruption, !settings.combatMode, parkedVideoId == nil,
              player.currentItem === item, currentVideo != nil else { return false }
        if currentItemIsProxied {
            applyAudioOnlyDecision()
            return modeRebuildID != nil
        }
        return false
    }
}
