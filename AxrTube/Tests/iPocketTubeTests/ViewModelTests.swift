import Foundation
import Testing
@testable import iPocketTubeCore

// MARK: - MockInnerTubeAPI
//
// Synchronous, controllable stand-in for InnerTubeAPI.
// Set `*Result` properties to control what each fetch returns.
// All calls record themselves in `calls` for assertion.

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

// MARK: - Helpers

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
private func waitForTasks(timeout: TimeInterval = 20, until condition: (@MainActor () -> Bool)? = nil) async {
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

private func makeVideo(_ id: String) -> Video {
    Video(id: id, title: "Video \(id)", channelTitle: "Channel")
}

/// Creates a `SearchViewModel` backed by a uniquely-suited `SearchHistoryStore`
/// instead of `.shared`, so tests don't read/write the same `UserDefaults`
/// search-history entries across the suite.
@MainActor
private func makeSearchViewModel(api: any InnerTubeAPIProtocol) -> SearchViewModel {
    SearchViewModel(api: api, historyStore: SearchHistoryStore(suiteName: "test-\(UUID().uuidString)"))
}

// MARK: - BrowseViewModelTests

@Suite("BrowseViewModel")
@MainActor
struct BrowseViewModelTests {

    @Test("loadContent for .subscriptions calls fetchSubscriptions and populates videoGroups")
    func loadSubscriptionsPopulatesGroups() async {
        let mock = MockInnerTubeAPI()
        mock.subscriptionsResult = VideoGroup(title: "Subs", videos: [makeVideo("subvid_AAAA")])

        let section = BrowseSection(id: "subscriptions", title: "Subscriptions", type: .subscriptions)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        await vm.updateAuthToken("fake-token")  // authenticated path
        vm.loadContent(for: section, refresh: true, source: "test")
        await waitForTasks(until: { !vm.videoGroups.isEmpty })

        #expect(mock.calls.contains { $0.method == "fetchSubscriptions" })
        #expect(!vm.videoGroups.isEmpty)
        #expect(vm.videoGroups[0].videos[0].id == "subvid_AAAA")
    }

    @Test("loadContent for .history calls fetchHistory")
    func loadHistoryCallsFetch() async {
        let mock = MockInnerTubeAPI()
        mock.historyResult = VideoGroup(title: "History", videos: [makeVideo("histvid_AAAA")])

        let section = BrowseSection(id: "history", title: "History", type: .history)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        vm.loadContent(for: section, refresh: true, source: "test")
        await waitForTasks(until: { vm.videoGroups.first?.videos.first != nil })

        #expect(mock.calls.contains { $0.method == "fetchHistory" })
        #expect(vm.videoGroups.first?.videos.first?.id == "histvid_AAAA")
    }

    @Test("A private history model does not fetch history when authenticated or refreshed")
    func disabledHistoryDoesNotFetch() async {
        let mock = MockInnerTubeAPI()
        mock.historyResult = VideoGroup(title: "History", videos: [makeVideo("histvid_private")])
        let section = BrowseSection(type: .history)
        let vm = BrowseViewModel(api: mock, initialSection: section, historyEnabled: false)
        await vm.applyAuthSnapshot(.init(generation: 1, phase: .signedIn, accessToken: "test", sapisid: nil))
        await vm.refreshContent(for: section)
        #expect(vm.videoGroups.isEmpty)
        #expect(!vm.isLoading)
        #expect(!mock.calls.contains { $0.method == "fetchHistory" })

        vm.updateHistoryEnabled(true)
        await waitForTasks(until: { !vm.videoGroups.isEmpty })
        #expect(vm.videoGroups.first?.videos.first?.id == "histvid_private")
        vm.updateHistoryEnabled(false)
        #expect(vm.videoGroups.isEmpty)
        #expect(!vm.canLoadMore)
    }

    @Test("Channels use the authenticated fetcher and shared stable catalogue policy")
    func loadChannelsUsesAuthenticatedSortedDeduplicatedResult() async {
        let mock = MockInnerTubeAPI()
        let avatar = URL(string: "https://example.invalid/avatar.jpg")!
        mock.channelsResult = [
            Channel(id: "z", title: "Яблоко", thumbnailURL: avatar),
            Channel(id: "a", title: "альфа", thumbnailURL: avatar),
            Channel(id: "a", title: "", thumbnailURL: avatar),
            Channel(id: "b", title: "Бета", thumbnailURL: avatar),
        ]

        let section = BrowseSection(type: .channels)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        await vm.updateAuthToken("fake-token")
        await waitForTasks(until: { vm.subscribedChannels.count == 3 })

        #expect(mock.calls.contains { $0.method == "fetchSubscribedChannels" })
        #expect(vm.subscribedChannels.map(\.id) == ["a", "b", "z"])
        #expect(vm.videoGroups.isEmpty)
    }

    @Test("Empty subscriptions (local path) does not set isAuthRequired")
    func emptyLocalSubscriptionsDoNotSetAuthRequired() async {
        let mock = MockInnerTubeAPI()
        // No auth token → takes local path; local follows are empty

        let section = BrowseSection(id: "subscriptions", title: "Subscriptions", type: .subscriptions)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        vm.loadContent(for: section, refresh: true, source: "test")
        await waitForTasks(until: { !vm.isLoading })

        // Local path never gates on auth — empty means "no follows yet", not "sign in"
        #expect(!vm.isAuthRequired)
    }

    @Test("loadContent for .shorts calls fetchShorts")
    func loadShortsCallsFetch() async {
        let mock = MockInnerTubeAPI()
        mock.shortsResult = VideoGroup(title: "Shorts", videos: [makeVideo("shortvid_AAAA")])

        let section = BrowseSection(id: "shorts", title: "Shorts", type: .shorts)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        vm.loadContent(for: section, refresh: true, source: "test")
        await waitForTasks(until: { mock.calls.contains { $0.method == "fetchShorts" } })

        #expect(mock.calls.contains { $0.method == "fetchShorts" })
    }

    @Test("loadContent for .shorts with zero results normalizes videoGroups to empty")
    func loadShortsWithEmptyResultClearsVideoGroups() async {
        let mock = MockInnerTubeAPI()
        mock.shortsResult = VideoGroup(title: "Shorts", videos: [])

        let section = BrowseSection(id: "shorts", title: "Shorts", type: .shorts)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        vm.loadContent(for: section, refresh: true, source: "test")
        await waitForTasks(until: { mock.calls.contains { $0.method == "fetchShorts" } && !vm.isLoading })

        // videoGroups must be [] (not [VideoGroup(videos: [])]) so the Home
        // Shorts chip's empty state ("Nothing here yet") can render — a
        // 1-element array with no videos is indistinguishable from "has content"
        // to sectionFeed's videoGroups.isEmpty check.
        #expect(vm.videoGroups.isEmpty)
    }

    @Test("Error on non-auth section sets error property")
    func errorOnFetchSetsErrorProperty() async {
        struct TestError: Error {}
        let mock = MockInnerTubeAPI()
        mock.errorToThrow = TestError()

        let section = BrowseSection(id: "shorts", title: "Shorts", type: .shorts)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        vm.loadContent(for: section, refresh: true, source: "test")
        await waitForTasks(until: { vm.error != nil })

        #expect(vm.error != nil)
    }

    @Test("isLoading is false after fetch completes")
    func isLoadingFalseAfterFetch() async {
        let mock = MockInnerTubeAPI()
        mock.subscriptionsResult = VideoGroup(title: "Subs", videos: [makeVideo("vid_AAAAAAA")])

        let section = BrowseSection(id: "subscriptions", title: "Subscriptions", type: .subscriptions)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        vm.loadContent(for: section, refresh: true, source: "test")
        // isLoading is false both before the fetch starts and after it ends, so
        // it can't be the polling condition on its own — and requiring a
        // recorded mock call doesn't work either, since unauthenticated
        // .subscriptions takes a local-store path that never calls the mock API
        // at all (see "Empty subscriptions (local path)" above). loadedAt is set
        // inside fetchSection's withThrowingTaskGroup body (BrowseViewModel.swift:475),
        // which can fire before the outer function (and its `defer { isLoading = false }`)
        // actually returns if other group children are still running — so require
        // both signals together rather than relying on loadedAt alone.
        await waitForTasks(until: { vm.loadedAt != nil && !vm.isLoading })

        #expect(!vm.isLoading)
    }
}

// MARK: - SearchViewModelTests

@Suite("SearchViewModel")
@MainActor
struct SearchViewModelTests {

    @Test("Search rank survives date enrichment and continuation deduplication")
    func serverRankSurvivesEnrichmentAndPagination() async {
        let suffix = UUID().uuidString
        let first = "relevant-old-\(suffix)"
        let second = "unknown-\(suffix)"
        let third = "new-page-\(suffix)"
        let mock = MockInnerTubeAPI()
        mock.searchPageHandler = { continuation in
            continuation == "next"
                ? VideoGroup(title: "Page", videos: [makeVideo(first), makeVideo(third)])
                : VideoGroup(title: "Search", videos: [makeVideo(first), makeVideo(second)], nextPageToken: "next")
        }
        mock.exactPublicationDatesByVideoID = [
            first: Date(timeIntervalSince1970: 100),
            second: Date(timeIntervalSince1970: 200),
            third: Date(timeIntervalSince1970: 300),
        ]
        let vm = makeSearchViewModel(api: mock)
        // Test explicit page loading; strict mode can pre-scan multiple pages.
        vm.query = "ranked results"
        vm.search()
        await waitForTasks(until: {
            vm.results.count == 2 && vm.results.allSatisfy { $0.publishedAt != nil } && !vm.isLoading
        })
        #expect(vm.results.map(\.id) == [first, second])
        #expect(vm.canLoadMore)
        vm.loadMore()
        await waitForTasks(until: {
            vm.results.count == 3 && vm.results.allSatisfy { $0.publishedAt != nil } && !vm.isLoading
        })
        #expect(vm.results.map(\.id) == [first, second, third])
    }

    @Test("search() with non-empty query populates results")
    func searchPopulatesResults() async {
        let mock = MockInnerTubeAPI()
        mock.searchResult = VideoGroup(title: "Results", videos: [makeVideo("result_AAAAA")])

        let vm = makeSearchViewModel(api: mock)
        vm.query = "swift programming"
        vm.search()
        await waitForTasks(until: { !vm.results.isEmpty })

        #expect(!vm.results.isEmpty)
        #expect(vm.results[0].id == "result_AAAAA")
    }

    @Test("search() with whitespace-only query is a no-op")
    func searchWithWhitespaceOnlyIsNoOp() async {
        let mock = MockInnerTubeAPI()
        mock.searchResult = VideoGroup(title: "Results", videos: [makeVideo("result_AAAAA")])

        let vm = makeSearchViewModel(api: mock)
        vm.query = "   "
        vm.search()
        await waitForTasks()

        #expect(vm.results.isEmpty)
        #expect(!mock.calls.contains { $0.method == "search" })
    }

    @Test("loadMore() with nextPageToken appends results")
    func loadMoreAppendsResults() async {
        let mock = MockInnerTubeAPI()
        let page1 = VideoGroup(title: "R", videos: [makeVideo("p1_0000001")], nextPageToken: "token123")
        let page2 = VideoGroup(title: "R", videos: [makeVideo("p2_0000002")])
        mock.searchPageHandler = { $0 == "token123" ? page2 : page1 }

        let vm = makeSearchViewModel(api: mock)
        vm.query = "test"
        vm.search()
        await waitForTasks(until: { vm.canLoadMore })

        #expect(vm.canLoadMore)
        vm.loadMore()
        await waitForTasks(until: { vm.results.count == 2 })

        #expect(vm.results.count == 2)
        let ids = vm.results.map(\.id)
        #expect(ids.contains("p1_0000001"))
        #expect(ids.contains("p2_0000002"))
        #expect(!vm.canLoadMore)
        #expect(mock.calls.filter { $0.method == "search" }.map { $0.args.last } == ["nil", "token123"])
    }

    @Test("isLoading is false after search completes")
    func isLoadingFalseAfterSearch() async {
        let mock = MockInnerTubeAPI()
        mock.searchResult = VideoGroup(title: "R", videos: [])

        let vm = makeSearchViewModel(api: mock)
        vm.query = "query"
        vm.search()
        await waitForTasks(until: { mock.calls.contains { $0.method == "search" } && !vm.isLoading })

        #expect(!vm.isLoading)
    }

    @Test("applyFilter reruns search with new filter")
    func applyFilterReruns() async {
        let mock = MockInnerTubeAPI()
        mock.searchResult = VideoGroup(title: "R", videos: [makeVideo("vid_AAAAAAA")])

        let vm = makeSearchViewModel(api: mock)
        vm.query = "swift"
        vm.search()
        await waitForTasks(until: { mock.calls.contains { $0.method == "search" } && !vm.isLoading })

        let beforeCount = mock.calls.filter { $0.method == "search" }.count
        var filter = SearchFilter()
        filter.sortOrder = .viewCount
        vm.applyFilter(filter)
        await waitForTasks(until: { mock.calls.filter { $0.method == "search" }.count > beforeCount })

        let afterCount = mock.calls.filter { $0.method == "search" }.count
        #expect(afterCount > beforeCount)
    }

    @Test("Clearing a completed query resets results pagination filter and discovery route")
    func clearQueryRestoresDiscovery() async {
        let mock = MockInnerTubeAPI()
        mock.searchResult = VideoGroup(
            title: "Results",
            videos: [makeVideo("old_result")],
            nextPageToken: "stale-token"
        )
        let vm = makeSearchViewModel(api: mock)
        vm.query = "Michael Naki"
        vm.search()
        await waitForTasks(until: { vm.results.count == 1 })
        var nonDefault = SearchFilter.default
        nonDefault.sortOrder = .viewCount
        vm.filter = nonDefault
        let previousDiscoveryGeneration = vm.discoveryGeneration

        vm.resetToDiscovery()
        vm.loadMore()

        #expect(vm.query.isEmpty)
        #expect(vm.activeQuery == nil)
        #expect(vm.results.isEmpty)
        #expect(vm.filter.isDefault)
        #expect(vm.discoveryGeneration == previousDiscoveryGeneration + 1)
        #expect(mock.calls.filter { $0.method == "search" }.count == 1)
    }

    @Test("Pull to refresh repeats a nonempty search from its first page")
    func refreshActiveQueryFromFirstPage() async {
        let mock = MockInnerTubeAPI()
        mock.searchResult = VideoGroup(
            title: "Results",
            videos: [makeVideo("old_result")],
            nextPageToken: "page-two"
        )
        let vm = makeSearchViewModel(api: mock)
        vm.query = "query"
        vm.search()
        await waitForTasks(until: { vm.results.first?.id == "old_result" })

        mock.searchResult = VideoGroup(title: "Results", videos: [makeVideo("fresh_result")])
        await vm.refreshSearch()

        #expect(vm.results.map(\.id) == ["fresh_result"])
        let searchCalls = mock.calls.filter { $0.method == "search" }
        #expect(searchCalls.count == 2)
        #expect(searchCalls.last?.args.last == "nil")
    }

    @Test("Empty-query refresh stays on discovery and never replays stale search")
    func refreshEmptyQueryUsesDiscoveryRoute() async {
        let mock = MockInnerTubeAPI()
        let vm = makeSearchViewModel(api: mock)
        vm.query = "   "
        await vm.refreshSearch()

        #expect(!vm.hasActiveSearch)
        #expect(vm.results.isEmpty)
        #expect(!mock.calls.contains { $0.method == "search" })
    }

    @Test("Initial search page compacts duplicate video IDs before SwiftUI layout")
    func firstPageDeduplicatesStableIDs() async {
        let mock = MockInnerTubeAPI()
        mock.searchResult = VideoGroup(title: "Results", videos: [
            makeVideo("same-id"),
            makeVideo("same-id"),
            makeVideo("unique-id"),
        ])
        let vm = makeSearchViewModel(api: mock)
        vm.query = "duplicates"
        vm.search()
        await waitForTasks(until: { !vm.isLoading && !vm.results.isEmpty })

        #expect(vm.results.map(\.id) == ["same-id", "unique-id"])
    }

    @Test("Search shows the service page without per-video language lookups")
    func searchIsUnfiltered() async {
        let mock = MockInnerTubeAPI()
        mock.searchResult = VideoGroup(title: "Results", videos: [makeVideo("any-en"), makeVideo("any-unknown")])
        let vm = makeSearchViewModel(api: mock)
        vm.query = "King Kong"
        vm.search()
        await waitForTasks(until: { !vm.isLoading })
        #expect(Set(vm.results.map(\.id)) == ["any-en", "any-unknown"])
        #expect(mock.calls.filter { $0.method == "search" }.count == 1)
    }
}

// MARK: - PlaylistViewModelTests

@Suite("PlaylistViewModel")
@MainActor
struct PlaylistViewModelTests {

    @Test("load() fetches playlist videos and populates videos array")
    func loadPopulatesVideos() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(title: "PL", videos: [
            makeVideo("plvid_AAAAA"),
            makeVideo("plvid_BBBBB"),
        ])

        let vm = PlaylistViewModel(api: mock)
        vm.load(playlistId: "PLtest1234567")
        await waitForTasks(until: { vm.videos.count == 2 })

        #expect(vm.videos.count == 2)
        #expect(mock.calls.contains { $0.method == "fetchPlaylistVideos" })
    }

    @Test("load() tags each video with playlistId")
    func loadTagsVideosWithPlaylistId() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(title: "PL", videos: [makeVideo("vid_AAAAAAA")])

        let vm = PlaylistViewModel(api: mock)
        vm.load(playlistId: "PLtest1234567")
        await waitForTasks(until: { vm.videos.first != nil })

        #expect(vm.videos.first?.playlistId == "PLtest1234567")
    }

    @Test("load(refresh: true) clears videos and reloads")
    func loadRefreshClearsAndReloads() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(title: "PL", videos: [makeVideo("vid_AAAAAAA")])

        let vm = PlaylistViewModel(api: mock)
        vm.load(playlistId: "PLtest1234567")
        await waitForTasks(until: { !vm.videos.isEmpty })

        // Refresh — should clear and re-fetch
        mock.playlistVideosResult = VideoGroup(title: "PL", videos: [makeVideo("vid_BBBBBBB")])
        vm.load(playlistId: "PLtest1234567", refresh: true)
        await waitForTasks(until: { vm.videos.first?.id == "vid_BBBBBBB" })

        #expect(vm.videos.count == 1)
        #expect(vm.videos[0].id == "vid_BBBBBBB")
    }

    @Test("loadMoreIfNeeded appends next page when on last video")
    func loadMoreAppendsNextPage() async {
        let mock = MockInnerTubeAPI()
        let page1Video = makeVideo("page1_AAAAA")
        mock.playlistVideosResult = VideoGroup(
            title: "PL", videos: [page1Video], nextPageToken: "token_page2"
        )

        let vm = PlaylistViewModel(api: mock)
        vm.load(playlistId: "PLtest1234567")
        await waitForTasks(until: { !vm.videos.isEmpty })

        // Set up page 2
        mock.playlistVideosResult = VideoGroup(title: "PL", videos: [makeVideo("page2_BBBBB")])
        guard let lastVisible = vm.videos.last else {
            Issue.record("First page should contain a video tagged with its position")
            return
        }
        vm.loadMoreIfNeeded(lastVideo: lastVisible)
        await waitForTasks(until: { vm.videos.count == 2 })

        #expect(vm.videos.count == 2)
    }

    @Test("Selection uses filtered positions without confusing duplicate videos")
    func filteredPlaylistSelection() {
        var hidden = makeVideo("hidden")
        hidden.playlistIndex = 0
        var early = makeVideo("duplicate")
        early.playlistIndex = 1
        var later = early
        later.playlistIndex = 2
        #expect(PlaylistSelectionPolicy.visibleIndex(of: later, in: [early, later]) == 1)
        #expect(PlaylistSelectionPolicy.visibleIndex(of: early, in: [early, later]) == 0)
        #expect(PlaylistSelectionPolicy.visibleIndex(of: hidden, in: [early, later]) == nil)
    }

    @Test("Manual playlist pagination preserves distinct duplicate rows and stops a repeated cursor")
    func playlistContinuationKeepsDuplicatesAndStopsLoop() async {
        let mock = MockInnerTubeAPI()
        let repeatedVideo = makeVideo("same_video")
        mock.playlistVideosResult = VideoGroup(title: "PL", videos: [repeatedVideo], nextPageToken: "cursor")
        let vm = PlaylistViewModel(api: mock)
        await vm.refresh(playlistId: "playlist")
        #expect(vm.canLoadMore)
        vm.loadMore()
        vm.loadMore()
        await waitForTasks(until: { !vm.isLoading })
        #expect(vm.videos.map(\.playlistIndex) == [0, 1])
        #expect(!vm.canLoadMore)
    }

    @Test("isLoading is false after fetch completes")
    func isLoadingFalseAfterFetch() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(title: "PL", videos: [])

        let vm = PlaylistViewModel(api: mock)
        vm.load(playlistId: "PLtest1234567")
        await waitForTasks(until: { !vm.isLoading && !mock.calls.isEmpty })

        #expect(!vm.isLoading)
    }
}
