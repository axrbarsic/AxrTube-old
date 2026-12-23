import Foundation
import AVFoundation
import Observation
import os
import MediaPlayer
import iPocketTubeCore

extension PlaybackViewModel {
    public func updateSettings(_ newSettings: AppSettings) {
        let switching = settings.policy != newSettings.policy
        let streamModeChanged = settings.audioOnlyMode != newSettings.audioOnlyMode
            || settings.dataSaver != newSettings.dataSaver
        settings = newSettings
        // Звук на AirPlay отдаёт сам iPhone: приёмнику кэш телефона недоступен.
        let external = newSettings.policy.allowsVideo
        if player.allowsExternalPlayback != external { player.allowsExternalPlayback = external }
        if switching {
            combatRecovery.reset()
            combatHeadTask?.cancel()
            upNextPrefetchedFor = nil
            if let video = currentVideo, parkedVideoId == nil, !videoEnded,
               player.currentItem != nil || isLoading || error != nil {
                let position = pendingSeekTarget ?? modeResumePosition ?? savedPositionToRestore ?? currentTime
                selectVideo(video, recordHistory: false, switchingAt: position)
                applyAudioOnlyDecision()
                return
            }
            if parkedVideoId != nil {
                endStreamCacheSession()
                engine.install(nil)
                parkedVideoId = nil
            }
        }
        applyAudioOnlyDecision(userRequestedMode: streamModeChanged)
    }
}
