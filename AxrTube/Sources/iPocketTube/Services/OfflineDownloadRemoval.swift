import AVFoundation
import Foundation
import iPocketTubeCore

/// File-library deletion only. Does not unpin streams, clear the viewing cache,
/// or mutate YouTube. Snapshot and revoke transfer ownership on MainActor
/// before deleting the exact requested representations.
@MainActor
enum OfflineDownloadRemoval {
    static func perform(_ entries: [DownloadedVideo], store: DownloadStore, video: VideoDownloadService,
                        audio: AudioDownloadService, collection: Bool = false,
                        playingFile: URL? = nil, stop: () -> Void = {}) {
        let files = collection ? store.entries : entries
        guard collection || !files.isEmpty else { return }
        OfflineRemovalTransaction.perform(
            removingFiles: files.map(\.fileURL), playingFile: playingFile, stopPlayback: stop,
            cancelDownloads: {
                if collection {
                    video.cancelAll()
                    for id in audio.activeVideoIDs { audio.cancelTransfer(videoID: id) }
                } else {
                    let ids = Set(files.filter { $0.kind == .video }.map(\.videoId))
                    if !ids.isEmpty { video.cancel(videoIDs: ids) }
                    for entry in files where entry.kind == .audio { audio.cancelTransfer(videoID: entry.videoId) }
                }
            },
            removeFiles: {
                if collection { store.clearAll() }
                else { for entry in files { store.remove(videoId: entry.videoId, kind: entry.kind) } }
            }
        )
    }

    #if os(iOS)
    static func perform(_ entries: [DownloadedVideo], store: DownloadStore, video: VideoDownloadService,
                        audio: AudioDownloadService, collection: Bool = false, player: PlayerStateStore) {
        // The actual AV item wins: an unavailable local selection can have
        // fallen back to streaming, and the same ID can have both M4A and MP4.
        let playing = (player.vm.player.currentItem?.asset as? AVURLAsset)?.url ?? player.vm.currentVideo?.localFileURL
        perform(entries, store: store, video: video, audio: audio, collection: collection, playingFile: playing) {
            player.stop(discardItem: true)
        }
    }
    #endif
}
