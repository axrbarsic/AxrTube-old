import Foundation
import Observation

/// A video the user saved with «Скачать», built from the stream cache.
public struct PinnedStream: Codable, Identifiable, Equatable, Sendable {
    public var id: String { videoId }
    public let videoId: String
    public let title: String
    public let channelTitle: String
    public let thumbnailURL: URL?
    public let duration: Double
    public let pinnedAt: Date
    public var progress: Double
    public var isComplete: Bool
    public var bytes: Int64
    /// Saved under data saver: only the audio track is kept.
    public var audioOnly: Bool?
    /// Played to (almost) the end.
    public var watchedAt: Date?

    public var isAudioOnly: Bool { audioOnly ?? false }

    public var video: Video {
        Video(id: videoId, title: title, channelTitle: channelTitle, thumbnailURL: thumbnailURL, duration: duration)
    }
}

/// Saved videos. Pinning moves what is cached into permanent storage, so a
/// watched video is saved without downloading it again.
@MainActor
@Observable
public final class PinnedStreamLibrary {
    public static let shared = PinnedStreamLibrary(
        fileURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AxrPinnedStreams.json"),
        cache: .shared
    )

    public private(set) var entries: [PinnedStream] = []
    private let fileURL: URL
    private let cache: StreamSegmentCache
    private var mutations: [String: UUID] = [:]

    public init(fileURL: URL, cache: StreamSegmentCache) {
        self.fileURL = fileURL
        self.cache = cache
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([PinnedStream].self, from: data) {
            var seen = Set<String>()
            entries = stored.filter { seen.insert($0.videoId).inserted }
        }
    }

    public func entry(_ videoID: String) -> PinnedStream? {
        entries.first { $0.videoId == videoID }
    }

    public var pending: [String] {
        entries.filter { !$0.isComplete }.map(\.videoId)
    }

    /// Saves to finish now: on a mobile network with «видео только по Wi-Fi»
    /// only sound-only saves continue.
    public func pending(onMobileNetwork: Bool, videoOverWiFiOnly: Bool) -> [String] {
        entries.filter { !$0.isComplete && (!onMobileNetwork || !videoOverWiFiOnly || $0.isAudioOnly) }.map(\.videoId)
    }

    public func markWatched(_ videoID: String) {
        guard let index = entries.firstIndex(where: { $0.videoId == videoID }), entries[index].watchedAt == nil else { return }
        entries[index].watchedAt = Date()
        save()
    }

    /// Marker the background completer reads: "1" = finish the audio only.
    public static let audioOnlyMarker = "pin-audio-only"

    @discardableResult
    public func pin(_ video: Video, progress: Double, isComplete: Bool, audioOnly: Bool = false,
                    whileAuthorized: @MainActor () -> Bool = { true }) async -> Bool {
        guard whileAuthorized(), entry(video.id) == nil, mutations[video.id] == nil else { return false }
        let operation = UUID()
        mutations[video.id] = operation
        defer { if mutations[video.id] == operation { mutations[video.id] = nil } }
        guard await cache.pin(video.id), mutations[video.id] == operation,
              let pin = await cache.pinGeneration(video.id),
              mutations[video.id] == operation else { return false }
        let wroteMarker = await cache.storeNamed(Data((audioOnly ? "1" : "0").utf8), video: video.id,
                                                name: Self.audioOnlyMarker, expectedPin: pin)
        guard mutations[video.id] == operation else { return false }
        guard wroteMarker, whileAuthorized() else {
            await cache.unpin(video.id)
            return false
        }
        var complete = false
        if isComplete, let manifest = await PinnedStreamManifest.read(video.id, cache: cache) {
            (_, complete) = await manifest.state(video.id, cache: cache)
        }
        let bytes = await cache.pinnedBytes(video.id)
        guard mutations[video.id] == operation else { return false }
        guard whileAuthorized() else { await cache.unpin(video.id); return false }
        entries.insert(PinnedStream(
            videoId: video.id, title: video.title, channelTitle: video.channelTitle,
            thumbnailURL: video.thumbnailURL, duration: video.duration ?? 0, pinnedAt: Date(),
            progress: Self.clamped(progress, complete: complete), isComplete: complete, bytes: bytes,
            audioOnly: audioOnly
        ), at: 0)
        save()
        return true
    }

    public func remove(_ videoID: String) async {
        let operation = UUID()
        mutations[videoID] = operation
        entries.removeAll { $0.videoId == videoID }
        save()
        await cache.unpin(videoID)
        if mutations[videoID] == operation { mutations[videoID] = nil }
    }

    /// Rechecks entries written by earlier builds, which counted segments but
    /// did not check the full master, audio, init files or the end marker.
    public func validateCompleted() async {
        for entry in entries where entry.isComplete {
            let manifest = await PinnedStreamManifest.read(entry.videoId, cache: cache)
            let (progress, complete) = await manifest?.state(entry.videoId, cache: cache) ?? (0, false)
            guard self.entry(entry.videoId)?.pinnedAt == entry.pinnedAt else { continue }
            if !complete { await update(entry.videoId, progress: progress, isComplete: false) }
        }
    }

    /// Progress from a playing session. A sound-only session cannot report
    /// for a video save; a video session upgrades a sound-only save.
    public func updateFromPlayback(_ videoID: String, progress: Double, isComplete: Bool, audioOnlySession: Bool) async {
        guard let entry = entry(videoID), let pin = await cache.pinGeneration(videoID),
              self.entry(videoID)?.pinnedAt == entry.pinnedAt else { return }
        if audioOnlySession, !entry.isAudioOnly { return }
        if !audioOnlySession, entry.isAudioOnly {
            guard await cache.storeNamed(Data("0".utf8), video: videoID, name: Self.audioOnlyMarker, expectedPin: pin),
                  let index = entries.firstIndex(where: { $0.videoId == videoID && $0.pinnedAt == entry.pinnedAt }) else { return }
            entries[index].audioOnly = false
            entries[index].isComplete = false
            save()
        }
        var complete = false
        if isComplete, let manifest = await PinnedStreamManifest.read(videoID, cache: cache) {
            (_, complete) = await manifest.state(videoID, cache: cache)
        }
        guard self.entry(videoID)?.pinnedAt == entry.pinnedAt else { return }
        await update(videoID, progress: progress, isComplete: complete)
    }

    public func update(_ videoID: String, progress: Double, isComplete: Bool, expectedPin: UUID? = nil) async {
        if let expectedPin, await cache.pinGeneration(videoID) != expectedPin { return }
        guard let index = entries.firstIndex(where: { $0.videoId == videoID }) else { return }
        let clamped = Self.clamped(progress, complete: isComplete)
        guard entries[index].progress != clamped || entries[index].isComplete != isComplete else { return }
        // Re-measure disk usage on completion and every 5 %, not per segment.
        let old = entries[index].progress
        let remeasure = isComplete || !old.isFinite || Int(clamped * 20) != Int(min(max(old, 0), 1) * 20)
        let pinnedAt = entries[index].pinnedAt
        entries[index].progress = clamped
        entries[index].isComplete = isComplete
        if remeasure {
            let bytes = await cache.pinnedBytes(videoID)
            if let i = entries.firstIndex(where: { $0.videoId == videoID && $0.pinnedAt == pinnedAt }) { entries[i].bytes = bytes }
        }
        save()
    }

    private static func clamped(_ progress: Double, complete: Bool) -> Double {
        complete ? 1 : (progress.isFinite ? min(max(progress, 0), 0.99) : 0)
    }

    public var totalBytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }

    private func save() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: fileURL, options: .atomic) }
    }
}
