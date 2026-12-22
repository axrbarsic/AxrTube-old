import Foundation
import iPocketTubeCore

enum PlaylistDownloadEvent: Sendable {
    case managedDestination(videoID: String, location: URL)
    case restored(videoID: String, progress: Double)
    case progress(videoID: String, progress: Double)
    // After a process relaunch AVFoundation may complete without repeating
    // willDownloadTo. In that case HLS uses the previously journaled URL.
    case completed(videoID: String, location: URL?, kind: PlaylistTaskIdentity.Kind = .file,
                   acknowledge: @Sendable () -> Void = {})
    case failed(videoID: String, source: PlaylistTaskIdentity.Kind, message: String, errorCode: Int = 0, httpStatus: Int? = nil)
    case waiting(videoID: String)

    var videoID: String {
        switch self {
        case .managedDestination(let id, _), .restored(let id, _), .progress(let id, _), .completed(let id, _, _, _): id
        case .failed(let id, _, _, _, _): id
        case .waiting(let id): id
        }
    }
}


/// Native transfers publish observations; only the coordinator owns queue state.
protocol PlaylistDownloadTransport: AnyObject, Sendable {
    var onEvent: (@Sendable (PlaylistDownloadEvent, UInt64) -> Void)? { get set }
    func startFile(video: Video, url: URL, userAgent: String, wifiOnly: Bool)
    func startHLS(video: Video, url: URL, userAgent: String, wifiOnly: Bool)
    func cancel(videoID: String)
    func isCurrent(_ videoID: String, generation: UInt64) -> Bool
    func restoreTasks(completion: @escaping @Sendable (Set<String>) -> Void)
    func setPlaybackPressure(_ pressured: Bool)
    func skipInvalidRangeJournal(videoID: String)
}

extension PlaylistDownloadTransport {
    func skipInvalidRangeJournal(videoID: String) {}
}

struct ResolvedOfflineSource: Sendable {
    let media: PlaylistMediaSource
    let userAgent: String
}

enum OfflineSourceRequest: Sendable {
    case preferred
    case refreshedFile
}

typealias OfflineSourceResolver = @Sendable (Video, OfflineSourceRequest) async throws -> ResolvedOfflineSource
