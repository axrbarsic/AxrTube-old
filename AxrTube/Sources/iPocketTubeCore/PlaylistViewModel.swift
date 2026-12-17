import Foundation
import Observation
import os

private let playlistLog = ViewModelLogger(category: "Playlist")

// MARK: - QueuedPlaylistLoader
//
// Seam that decouples PlaylistViewModel from CurrentQueueStore's concrete type.
// The default adapter (`CurrentQueuePlaylistLoader`) delegates to the store;
// tests inject a mock that returns controlled video arrays.

public protocol QueuedPlaylistLoader: Sendable {
    /// Returns the current play-queue videos tagged with playlist metadata,
    /// or `nil` if the given playlist ID is not the play queue.
    func loadQueuedVideos(for playlistId: String) async -> [Video]?
}

public struct CurrentQueuePlaylistLoader: QueuedPlaylistLoader {
    public init() {}
    public func loadQueuedVideos(for playlistId: String) async -> [Video]? {
        guard playlistId == CurrentQueueStore.playlistID else { return nil }
        let videos = await CurrentQueueStore.shared.videos
        return videos.enumerated().map { index, v in
            var copy           = v
            copy.playlistId    = CurrentQueueStore.playlistID
            copy.playlistIndex = index
            return copy
        }
    }
}

// MARK: - PlaylistSelectionPolicy

public enum PlaylistSelectionPolicy {
    /// Queue positions must refer to the displayed ordering after filtering.
    /// The original index still distinguishes copies of the same video.
    public static func visibleIndex(of selected: Video, in displayed: [Video]) -> Int? {
        displayed.firstIndex { $0.id == selected.id && $0.playlistIndex == selected.playlistIndex }
    }
}

// MARK: - PlaylistViewModel
//
// Fetches and paginates the videos inside a single playlist.
// Mirrors the Android `PlaylistPresenter`.

@MainActor
@Observable
public final class PlaylistViewModel {
    public private(set) var videos: [Video] = []
    public private(set) var isLoading = false
    public var error: Error?

    private var playlistId: String = ""
    private var nextPageToken: String?
    private var fetchGeneration: UInt64 = 0
    private var nextPosition = 0
    private var seenPageTokens = Set<String>()
    private var fetchTask: Task<Void, Never>?
    private var publicationTask: Task<Void, Never>?
    private let api: any InnerTubeAPIProtocol
    private let queueLoader: any QueuedPlaylistLoader
    @ObservationIgnored private var hideObserverTasks: [Task<Void, Never>] = []

    public init(
        api: any InnerTubeAPIProtocol = InnerTubeAPI(),
        queueLoader: any QueuedPlaylistLoader = CurrentQueuePlaylistLoader()
    ) {
        self.api = api
        self.queueLoader = queueLoader
        observeFeedHideNotifications()
    }

    deinit {
        hideObserverTasks.forEach { $0.cancel() }
    }

    /// Cancels in-flight data work without disabling observers on a view that can reappear.
    public func cancel() {
        fetchGeneration &+= 1
        fetchTask?.cancel()
        publicationTask?.cancel()
        isLoading = false
    }

    public func load(playlistId: String, refresh: Bool = false) {
        let isQueue = playlistId == CurrentQueueStore.playlistID
        if !refresh, !isQueue, self.playlistId == playlistId, !videos.isEmpty { return }
        cancel()
        self.playlistId = playlistId
        self.error = nil
        self.nextPageToken = nil
        self.nextPosition = 0
        self.seenPageTokens = []
        if !isQueue { videos = [] }
        isLoading = true
        let generation = fetchGeneration
        fetchTask = Task {
            defer { if fetchGeneration == generation { isLoading = false } }
            if let queuedVideos = await queueLoader.loadQueuedVideos(for: playlistId) {
                guard !Task.isCancelled, fetchGeneration == generation else { return }
                videos = queuedVideos
                schedulePublicationEnrichment()
            } else {
                await fetch(playlistID: playlistId, token: nil, generation: generation)
            }
        }
    }

    public func refresh(playlistId: String) async {
        load(playlistId: playlistId, refresh: true)
        await fetchTask?.value
    }

    public var canLoadMore: Bool { nextPageToken != nil && !isLoading }

    public func loadMore() {
        guard let token = nextPageToken, !isLoading else { return }
        error = nil
        isLoading = true
        let generation = fetchGeneration
        let id = playlistId
        fetchTask = Task {
            defer { if fetchGeneration == generation { isLoading = false } }
            await fetch(playlistID: id, token: token, generation: generation)
        }
    }

    public func loadMoreIfNeeded(lastVideo: Video) {
        guard let last = videos.last, last.id == lastVideo.id, last.playlistIndex == lastVideo.playlistIndex else { return }
        loadMore()
    }

    private func fetch(playlistID: String, token: String?, generation: UInt64) async {
        guard !Task.isCancelled, fetchGeneration == generation else { return }
        playlistLog.notice("fetchPlaylistVideos id=\(playlistID) page=\(token == nil ? "first" : "continuation")")
        do {
            let group = try await retryWithBackoff(label: "PlaylistVM") {
                try await api.fetchPlaylistVideos(playlistId: playlistID, continuationToken: token)
            }
            guard !Task.isCancelled, fetchGeneration == generation else { return }
            // Retain duplicate videos intentionally, with independent identities.
            // Hiding a row must not cause reuse of any earlier position.
            let offset = nextPosition
            let tagged = group.videos.enumerated().map { (idx, video) -> Video in
                var copy = video
                copy.playlistId = playlistID
                copy.playlistIndex = offset + idx
                return copy
            }
            nextPosition += tagged.count
            videos.append(contentsOf: tagged)
            if let token { seenPageTokens.insert(token) }
            nextPageToken = group.nextPageToken.flatMap { seenPageTokens.contains($0) ? nil : $0 }
            schedulePublicationEnrichment()
            playlistLog.notice("fetchPlaylistVideos → \(tagged.count) videos (total \(self.videos.count))")
        } catch {
            guard !Task.isCancelled, fetchGeneration == generation else { return }
            playlistLog.error("fetchPlaylistVideos error: \(String(describing: error))")
            self.error = error
        }
    }

    private func schedulePublicationEnrichment() {
        publicationTask?.cancel()
        let snapshot = videos
        let expectedIDs = snapshot.map(\.id)
        publicationTask = Task { [weak self, api] in
            let enriched = await VideoPublicationDateEnricher.shared.enrich(snapshot) { id in
                try? await api.fetchExactPublicationDate(videoId: id)
            }
            guard let self, !Task.isCancelled, self.videos.map(\.id) == expectedIDs else { return }
            // `.playlist` deliberately preserves server/user order.
            self.videos = VideoPublicationSortPolicy.sorted(enriched, for: .playlist)
        }
    }

    // MARK: - Feed hide handling

    private func observeFeedHideNotifications() {
        hideObserverTasks.append(Task { [weak self] in
            for await note in NotificationCenter.default.notifications(named: .hideVideoFromFeed) {
                guard let self else { return }
                guard let videoId = note.userInfo?["videoId"] as? String else { continue }
                self.videos.removeAll { $0.id == videoId }
            }
        })
        hideObserverTasks.append(Task { [weak self] in
            for await note in NotificationCenter.default.notifications(named: .hideChannelFromFeed) {
                guard let self else { return }
                guard let channelId = note.userInfo?["channelId"] as? String else { continue }
                self.videos.removeAll { $0.channelId == channelId }
            }
        })
    }
}
