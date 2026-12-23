#if os(iOS)
import Foundation
import AVFoundation
import Observation
import os
import MediaPlayer
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

extension PlaybackViewModel {
    func setupAudioScopeObserver() {
        audioScopeItemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            let item = player.currentItem
            Task { @MainActor [weak self, weak item] in
                guard let self, self.player.currentItem === item else { return }
                // Reject stale nil/item events before cancelling the new capture.
                self.audioScopeInstallationTask?.cancel()
                guard let item, self.player.currentItem === item,
                      let videoID = self.currentVideo?.id else { return }
                self.audioScopeInstallationTask = Task { @MainActor [weak self, weak item] in
                    guard let self, let item else { return }
                    do {
                        let attachment = try await RealtimeAudioScopeCapture.makeAttachment(
                            on: item,
                            videoID: videoID
                        )
                        guard !Task.isCancelled,
                              self.player.currentItem === item,
                              self.currentVideo?.id == videoID else { return }
                        item.audioMix = attachment.mix
                        RealtimeAudioScopeRegistry.shared.activate(attachment.context)
                    } catch {
                        // HLS has no audio tap: decode the cached segments instead.
                        if (item.asset as? AVURLAsset)?.url.host == "127.0.0.1", self.settings.policy.allowsVideo {
                            let scope = StreamAudioScope(videoID: videoID, player: self.player)
                            scope.start()
                            self.streamAudioScope = scope
                            RealtimeAudioScopeRegistry.shared.activate(scope)
                            playerLog.notice("[audio-scope] stream envelope for \(videoID)")
                        } else {
                            playerLog.notice("[audio-scope] signal unavailable for \(videoID): \(error.localizedDescription)")
                        }
                    }
                }
            }
        }
    }
}
#endif
