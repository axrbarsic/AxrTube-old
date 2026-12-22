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

    static func webOrigin(_ url: URL) -> URL? {
        guard url.scheme == "ytwebhls", url.host != nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    static func alternative(_ formats: [VideoFormat], current: URL?, audioOnly: Bool) -> URL? {
        guard !audioOnly else { return nil }
        return formats.filter {
            let mime = $0.mimeType.lowercased()
            return mime.hasPrefix("video/mp4") && mime.contains("avc1") && mime.contains("mp4a")
                && $0.url?.scheme == "https"
        }.max { $0.height < $1.height }.flatMap { $0.url == current ? nil : $0.url }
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
              player.currentItem === item, let video = currentVideo else { return false }
        if currentItemIsProxied {
            applyAudioOnlyDecision()
            return modeRebuildID != nil
        }
        if let url = (item.asset as? AVURLAsset)?.url, let origin = AirPlayRouting.webOrigin(url) {
            installReceiverItem(origin, video: video)
            return true
        }
        if item.asset is AVComposition { return tryAirPlayAlternative(item) }
        return false
    }

    func tryAirPlayAlternative(_ item: AVPlayerItem) -> Bool {
        guard usesAirPlayRoute, !isHandlingAudioInterruption, !settings.combatMode, player.currentItem === item,
              let video = currentVideo, video.localFileURL == nil, !video.isLive,
              let info = playerInfo, info.video.id == video.id,
              let url = AirPlayRouting.alternative(info.formats, current: (item.asset as? AVURLAsset)?.url,
                                                   audioOnly: wantsAudioOnly(video)) else { return false }
        installReceiverItem(url, video: video)
        return true
    }

    private func installReceiverItem(_ url: URL, video: Video) {
        noteAirPlayTimelineTransition()
        let position = pendingSeekTarget ?? savedPositionToRestore ?? airPlayHandoffPosition() ?? currentTime
        playbackSeekDeadlineTask?.cancel()
        pendingSeekTarget = nil
        seekSequence &+= 1
        cancelPlaybackProgressWatch()
        cancelStallRecovery()
        qualityManager.cancel()
        isQualityChangePending = false
        endStreamCacheSession()
        returnFromExternalVideoID = video.id
        savedPositionToRestore = position > 0 ? position : nil
        let receiver = AVPlayerItem(url: url)
        playLocalItem(receiver, video: video, label: "AirPlay HTTPS",
                      readinessTimeout: .seconds(20), resetRecommendations: false)
    }
}
