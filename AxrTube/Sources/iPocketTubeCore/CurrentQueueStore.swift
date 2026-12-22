import Foundation

// MARK: - CurrentQueueStore
//
// Ordered list of videos the user has queued to play one after another.
// Surfaced in the Library as a synthetic "Current Queue" playlist.
//
// Thread-safe: implemented as a Swift actor — mirrors VideoStateStore and
// LocalSubscriptionStore.

public actor CurrentQueueStore: UserDefaultsBackedStore {

    // MARK: - Singleton

    public static let shared = CurrentQueueStore()

    // MARK: - Storage

    static let defaultsKey = "st_current_queue"
    private static let maxCount = 500

    /// The synthetic playlist ID used to tag queued videos. Declared `nonisolated`
    /// so it can be read from any actor context (e.g. @MainActor views) without `await`.
    public nonisolated static let playlistID = "__current_queue__"

    // MARK: - State

    public private(set) var videos: [Video] = []
    let defaults: UserDefaults
    private let syncsToCloud: Bool

    // MARK: - Init

    private init() {
        self.defaults = .standard
        self.syncsToCloud = true
        if let loaded = Self.loadFrom(.standard) { videos = loaded }
    }

    /// Designated initializer for unit tests.
    /// Pass a unique `suiteName` to get a fully isolated store with no shared
    /// UserDefaults state — mirrors VideoStateStore(suiteName:).
    init(suiteName: String) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
        self.syncsToCloud = false
        if let loaded = Self.loadFrom(self.defaults) { videos = loaded }
    }

    // MARK: - Public API

    /// Appends `video` to the end of the queue. No-op if the queue is at capacity or already contains the video.
    public func append(_ video: Video) {
        _ = ensureAppended(video)
    }

    /// Treat an existing entry as success. An external share request can
    /// acknowledge this operation without a second, racing read.
    @discardableResult
    public func ensureAppended(_ video: Video) -> Bool {
        if videos.contains(where: { $0.id == video.id }) { return true }
        guard videos.count < Self.maxCount else { return false }
        videos.append(video)
        persist()
        return true
    }

    /// Inserts `video` immediately after `afterIndex` so it plays next.
    /// Pass `-1` to insert at position 0. No-op if already in the queue.
    public func insertNext(_ video: Video, afterIndex: Int) {
        guard videos.count < Self.maxCount else { return }
        guard !videos.contains(where: { $0.id == video.id }) else { return }
        guard afterIndex >= -1 else { return }
        let insertAt = afterIndex >= videos.count ? videos.count : afterIndex + 1
        videos.insert(video, at: insertAt)
        persist()
    }

    /// Removes the video at `index`. Safe to call with an out-of-range index.
    public func remove(at index: Int) {
        guard videos.indices.contains(index) else { return }
        videos.remove(at: index)
        persist()
    }

    /// Moves a video — same semantics as `Array.move(fromOffsets:toOffset:)` used by SwiftUI List.
    public func move(from source: IndexSet, to destination: Int) {
        // The UI may still hold offsets from before another task replaced the queue.
        guard let first = source.first, let last = source.last,
              videos.indices.contains(first), videos.indices.contains(last),
              (0...videos.count).contains(destination) else { return }
        videos.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    /// Empties the queue and removes the UserDefaults entry.
    public func clear() {
        videos = []
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    /// Atomically replaces the queue with `newVideos`, preserving playlist order
    /// and allowing duplicate video IDs (a real playlist can contain the same video
    /// at two different positions). Caps at `maxCount`. Persists immediately.
    public func replaceAll(with newVideos: [Video]) {
        videos = Array(newVideos.prefix(Self.maxCount))
        persist()
    }

    /// Resolves the selection in the same actor turn as replacing the queue.
    public func replaceAll(with newVideos: [Video], selecting index: Int) -> Video? {
        replaceAll(with: newVideos)
        return videoAt(index: index)
    }

    // MARK: - Playlist adapter

    /// Returns the video at `index` tagged with the queue's synthetic `playlistId`
    /// and the correct `playlistIndex`. This is what the player receives.
    public func videoAt(index: Int) -> Video? {
        guard videos.indices.contains(index) else { return nil }
        var copy           = videos[index]
        copy.playlistId    = Self.playlistID
        copy.playlistIndex = index
        return copy
    }

    /// Returns all queue videos after `index`, each tagged with `playlistId` and `playlistIndex`.
    /// Used by shuffle logic in `PlaybackViewModel` to pick a random remaining video.
    public func remainingVideos(after index: Int) -> [Video] {
        guard index >= -1, index < videos.count - 1 else { return [] }
        let startIdx = index + 1
        return (startIdx..<videos.count).map { i in
            var copy = videos[i]
            copy.playlistId    = Self.playlistID
            copy.playlistIndex = i
            return copy
        }
    }

    /// A `PlaylistInfo` stub for rendering the queue row in LibraryView.
    public var asPlaylistInfo: PlaylistInfo {
        PlaylistInfo(
            id:           Self.playlistID,
            title:        "Current Queue",
            videoCount:   videos.count,
            thumbnailURL: videos.first?.thumbnailURL
        )
    }

    // MARK: - UserDefaultsBackedStore

    func encodedValue() -> [Video] { videos }
    func decodeValue(_ decoded: [Video]) { videos = decoded }

    func afterPersist() {
        guard syncsToCloud else { return }
        let value = videos
        Task { await iCloudSyncManager.shared.push(.currentQueue, value) }
    }
}
