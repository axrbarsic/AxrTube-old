import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@MainActor
final class MockInnerTubeAPI: InnerTubeAPIProtocol {

    // MARK: - Call recorder

    struct Call: Equatable {
        let method: String
        let args: [String]
    }
    var calls: [Call] = []

    // MARK: - Configurable return values

    var homeResult: VideoGroup = VideoGroup(title: "Home", videos: [])
    var homeRowsResult: [VideoGroup] = []
    var subscriptionsResult: VideoGroup = VideoGroup(title: "Subs", videos: [])
    var queuedHomeRows: [(result: [VideoGroup], delayMilliseconds: Int)] = []
    var queuedSubscriptions: [(result: VideoGroup, delayMilliseconds: Int)] = []
    var historyResult: VideoGroup = VideoGroup(title: "History", videos: [])
    var shortsResult: VideoGroup = VideoGroup(title: "Shorts", videos: [])
    var shortsMoreResult: VideoGroup = VideoGroup(title: "Shorts", videos: [])
    /// When set, overrides `shortsMoreResult` and is called for each
    /// `fetchShortsMore` invocation — lets tests vary the response per call
    /// (e.g. to simulate a multi-page continuation sequence).
    var shortsMoreHandler: ((String) -> VideoGroup)? = nil
    var musicResult: VideoGroup = VideoGroup(title: "Music", videos: [])
    var gamingResult: VideoGroup = VideoGroup(title: "Gaming", videos: [])
    var newsResult: VideoGroup = VideoGroup(title: "News", videos: [])
    var liveResult: VideoGroup = VideoGroup(title: "Live", videos: [])
    var sportsResult: VideoGroup = VideoGroup(title: "Sports", videos: [])
    var playlistsResult: [PlaylistInfo] = []
    var channelsResult: [Channel] = []
    var channelThumbnailResult: URL? = nil
    var channelResult: (channel: Channel, videos: VideoGroup) = (
        Channel(id: "ch1", title: "Channel"), VideoGroup(title: "Ch", videos: [])
    )
    var channelVideosResult: VideoGroup = VideoGroup(title: "ChVideos", videos: [])
    var searchResult: VideoGroup = VideoGroup(title: "Search", videos: [])
    var searchPageHandler: ((String?) -> VideoGroup)? = nil
    var exactPublicationDatesByVideoID: [String: Date] = [:]
    var exactPublicationDelayMillisecondsByVideoID: [String: Int] = [:]
    var suggestionsResult: [String] = []
    var playlistVideosResult: VideoGroup = VideoGroup(title: "Playlist", videos: [])
    var errorToThrow: Error? = nil

    // MARK: - Protocol conformance

    func setAuthToken(_ token: String?) async {
        calls.append(Call(method: "setAuthToken", args: [token ?? "nil"]))
    }

    func setSAPISID(_ value: String?) async {
        calls.append(Call(method: "setSAPISID", args: [value ?? "nil"]))
    }

    func fetchHome(continuationToken: String?) async throws -> VideoGroup {
        calls.append(Call(method: "fetchHome", args: [continuationToken ?? "nil"]))
        if let e = errorToThrow { throw e }
        return homeResult
    }

    func fetchHomeRows(continuationToken: String?) async throws -> [VideoGroup] {
        calls.append(Call(method: "fetchHomeRows", args: [continuationToken ?? "nil"]))
        if let e = errorToThrow { throw e }
        if !queuedHomeRows.isEmpty {
            let queued = queuedHomeRows.removeFirst()
            if queued.delayMilliseconds > 0 {
                // Deliberately return the captured response even after cancellation;
                // this models a transport callback that arrives late.
                try? await Task.sleep(for: .milliseconds(queued.delayMilliseconds))
            }
            return queued.result
        }
        return homeRowsResult
    }

    func fetchSubscriptions(continuationToken: String?) async throws -> VideoGroup {
        calls.append(Call(method: "fetchSubscriptions", args: [continuationToken ?? "nil"]))
        if let e = errorToThrow { throw e }
        if !queuedSubscriptions.isEmpty {
            let queued = queuedSubscriptions.removeFirst()
            if queued.delayMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(queued.delayMilliseconds))
            }
            return queued.result
        }
        return subscriptionsResult
    }

    func fetchHistory(continuationToken: String?) async throws -> VideoGroup {
        calls.append(Call(method: "fetchHistory", args: [continuationToken ?? "nil"]))
        if let e = errorToThrow { throw e }
        return historyResult
    }

    func fetchShorts() async throws -> VideoGroup {
        calls.append(Call(method: "fetchShorts", args: []))
        if let e = errorToThrow { throw e }
        return shortsResult
    }

    func fetchShortsMore(continuationToken: String) async throws -> VideoGroup {
        calls.append(Call(method: "fetchShortsMore", args: [continuationToken]))
        if let e = errorToThrow { throw e }
        if let handler = shortsMoreHandler { return handler(continuationToken) }
        return shortsMoreResult
    }

    func fetchMusic() async throws -> VideoGroup {
        calls.append(Call(method: "fetchMusic", args: []))
        if let e = errorToThrow { throw e }
        return musicResult
    }

    func fetchGaming() async throws -> VideoGroup {
        calls.append(Call(method: "fetchGaming", args: []))
        if let e = errorToThrow { throw e }
        return gamingResult
    }

    func fetchNews() async throws -> VideoGroup {
        calls.append(Call(method: "fetchNews", args: []))
        if let e = errorToThrow { throw e }
        return newsResult
    }

    func fetchLive() async throws -> VideoGroup {
        calls.append(Call(method: "fetchLive", args: []))
        if let e = errorToThrow { throw e }
        return liveResult
    }

    func fetchSports() async throws -> VideoGroup {
        calls.append(Call(method: "fetchSports", args: []))
        if let e = errorToThrow { throw e }
        return sportsResult
    }

    func fetchUserPlaylists() async throws -> [PlaylistInfo] {
        calls.append(Call(method: "fetchUserPlaylists", args: []))
        if let e = errorToThrow { throw e }
        return playlistsResult
    }

    func fetchSubscribedChannels() async throws -> [Channel] {
        calls.append(Call(method: "fetchSubscribedChannels", args: []))
        if let e = errorToThrow { throw e }
        return channelsResult
    }

    func fetchChannelThumbnailURL(channelId: String) async throws -> URL? {
        calls.append(Call(method: "fetchChannelThumbnailURL", args: [channelId]))
        return channelThumbnailResult
    }

    func fetchChannel(channelId: String) async throws -> (channel: Channel, videos: VideoGroup) {
        calls.append(Call(method: "fetchChannel", args: [channelId]))
        if let e = errorToThrow { throw e }
        return channelResult
    }

    func fetchChannelVideos(channelId: String, continuationToken: String?) async throws -> VideoGroup {
        calls.append(Call(method: "fetchChannelVideos", args: [channelId, continuationToken ?? "nil"]))
        if let e = errorToThrow { throw e }
        return channelVideosResult
    }

    func search(query: String, continuationToken: String?, filter: SearchFilter) async throws -> VideoGroup {
        calls.append(Call(method: "search", args: [query, continuationToken ?? "nil"]))
        if let e = errorToThrow { throw e }
        if let searchPageHandler { return searchPageHandler(continuationToken) }
        return searchResult
    }

    func fetchExactPublicationDate(videoId: String) async throws -> Date? {
        calls.append(Call(method: "fetchExactPublicationDate", args: [videoId]))
        if let e = errorToThrow { throw e }
        if let delay = exactPublicationDelayMillisecondsByVideoID[videoId], delay > 0 {
            try? await Task.sleep(for: .milliseconds(delay))
        }
        return exactPublicationDatesByVideoID[videoId]
    }

    func fetchSearchSuggestions(query: String) async throws -> [String] {
        calls.append(Call(method: "fetchSearchSuggestions", args: [query]))
        if let e = errorToThrow { throw e }
        return suggestionsResult
    }

    func fetchPlaylistVideos(playlistId: String, continuationToken: String?) async throws -> VideoGroup {
        calls.append(Call(method: "fetchPlaylistVideos", args: [playlistId, continuationToken ?? "nil"]))
        if let e = errorToThrow { throw e }
        return playlistVideosResult
    }

    func addToWatchLater(videoId: String) async throws {
        calls.append(Call(method: "addToWatchLater", args: [videoId]))
        if let e = errorToThrow { throw e }
    }

    func removeFromWatchLater(videoId: String) async throws {
        calls.append(Call(method: "removeFromWatchLater", args: [videoId]))
        if let e = errorToThrow { throw e }
    }

    func sendFeedback(token: String) async throws {
        calls.append(Call(method: "sendFeedback", args: [token]))
        if let e = errorToThrow { throw e }
    }

    func sendFeedbackForVideo(videoId: String, iconType: String) async throws {
        calls.append(Call(method: "sendFeedbackForVideo", args: [videoId, iconType]))
        if let e = errorToThrow { throw e }
    }
}

/// Yields control enough times so internal @MainActor Tasks spawned by
/// the ViewModel can complete against an immediately-returning mock API.
///
/// Without `until:`, this is a fixed delay (3 yields + 50ms) — fine when the
/// global executor is lightly loaded, but flaky under heavy parallel test
/// contention (confirmed: running the full `swift test` suite reliably
/// produced failures here that a `--filter ViewModelTests --no-parallel` run
/// never does — the underlying async work just hadn't completed yet when the
/// fixed delay elapsed). Pass `until:` for any assertion that depends on a
/// specific condition to poll for it directly instead of guessing a delay.
@MainActor
func waitForTasks(timeout: TimeInterval = 20, until condition: (@MainActor () -> Bool)? = nil) async {
    guard let condition else {
        for _ in 0..<3 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
        return
    }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        await Task.yield()
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

func makeVideo(_ id: String) -> Video {
    Video(id: id, title: "Video \(id)", channelTitle: "Channel")
}

/// Creates a `SearchViewModel` backed by a uniquely-suited `SearchHistoryStore`
/// instead of `.shared`, so tests don't read/write the same `UserDefaults`
/// search-history entries across the suite.
@MainActor
func makeSearchViewModel(api: any InnerTubeAPIProtocol) -> SearchViewModel {
    SearchViewModel(api: api, historyStore: SearchHistoryStore(suiteName: "test-\(UUID().uuidString)"))
}
