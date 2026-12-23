import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

// MARK: - LocalSubscriptionFeedServiceTests

@Suite("Local Subscription Feed Service")
@MainActor
struct LocalSubscriptionFeedServiceTests {

    // MARK: - Helpers

    private func makeStore(suiteName: String? = nil) -> LocalSubscriptionStore {
        LocalSubscriptionStore(suiteName: suiteName ?? "test-feedsvc-\(UUID().uuidString)")
    }

    private func makeCache() -> LocalSubscriptionFeedCache {
        LocalSubscriptionFeedCache()
    }

    private func makeChannel(id: String, title: String = "Channel") -> LocalChannel {
        LocalChannel(id: id, title: title)
    }

    /// Each test owns its routes (including while run concurrently).
    private func makeService(with routes: [String: Data]) -> LocalSubscriptionFeedService {
        LocalSubscriptionFeedService { request in
            guard let key = request.url?.absoluteString, let body = routes[key]
            else { throw URLError(.notConnectedToInternet) }
            return body
        }
    }

    // MARK: - Empty store

    @Test("fetchFeed returns empty array when no channels are followed")
    func fetchFeedEmptyStore() async {
        let store = makeStore()
        let cache = makeCache()
        let api = MockInnerTubeAPI()
        let service = LocalSubscriptionFeedService()

        let videos = await service.fetchFeed(store: store, cache: cache, api: api)
        #expect(videos.isEmpty)
    }

    // MARK: - Cache hit

    @Test("fetchFeed returns cached videos without calling InnerTube API")
    func fetchFeedCacheHit() async {
        let store = makeStore()
        let cache = makeCache()
        let api = MockInnerTubeAPI()

        let channel = makeChannel(id: "UCcache1")
        await store.follow(channel)

        // Pre-populate cache
        let cachedVideo = Video(id: "vid-cached", title: "Cached Video", channelTitle: "Channel")
        await cache.store(videos: [cachedVideo], for: "UCcache1")

        let service = LocalSubscriptionFeedService()
        let videos = await service.fetchFeed(store: store, cache: cache, api: api)

        // Should return the cached video
        #expect(videos.map(\.id).contains("vid-cached"))
        // InnerTube should NOT have been called for channel videos
        let channelVideoCalls = api.calls.filter { $0.method == "fetchChannelVideos" }
        #expect(channelVideoCalls.isEmpty)
    }

    // MARK: - InnerTube fallback (when RSS would fail, InnerTube is tried)

    @Test("fetchFeed falls back to InnerTube when RSS returns no data")
    func fetchFeedInnerTubeFallback() async {
        let store = makeStore()
        let cache = makeCache()
        let api = MockInnerTubeAPI()

        // Configure mock to return a video for channel videos
        let mockVideo = Video(id: "vid-innertube", title: "InnerTube Video", channelTitle: "Channel")
        api.channelVideosResult = VideoGroup(title: "ChVideos", videos: [mockVideo])

        let channel = makeChannel(id: "UCfallback")
        await store.follow(channel)

        // Use a service with a session that will fail all RSS requests
        let session = TrafficSession(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AlwaysFailURLProtocol.self]
            return config
        }())
        let service = LocalSubscriptionFeedService(session: session)
        let videos = await service.fetchFeed(store: store, cache: cache, api: api)

        // InnerTube fallback should have provided the video
        #expect(videos.map(\.id).contains("vid-innertube"))
    }

    // MARK: - Deduplication

    @Test("fetchFeed deduplicates videos that appear in multiple channels")
    func fetchFeedDeduplicates() async {
        let store = makeStore()
        let cache = makeCache()
        let api = MockInnerTubeAPI()

        // Two channels, both with the same video in cache
        await store.follow(makeChannel(id: "UC1"))
        await store.follow(makeChannel(id: "UC2"))

        let sharedVideo = Video(id: "vid-shared", title: "Shared", channelTitle: "A")
        await cache.store(videos: [sharedVideo], for: "UC1")
        await cache.store(videos: [sharedVideo], for: "UC2")

        let service = LocalSubscriptionFeedService()
        let videos = await service.fetchFeed(store: store, cache: cache, api: api)

        let sharedCount = videos.filter { $0.id == "vid-shared" }.count
        #expect(sharedCount == 1)
    }

    // MARK: - Arrival order (no date sort)

    @Test("fetchFeed returns videos in arrival order, not sorted by date")
    func fetchFeedPreservesArrivalOrder() async {
        let store = makeStore()
        let cache = makeCache()
        let api = MockInnerTubeAPI()

        await store.follow(makeChannel(id: "UCsort"))

        // Cache stores them with older first — arrival order, not newest-first.
        let older = Video(id: "vid-old", title: "Old", channelTitle: "C",
                          publishedAt: Date(timeIntervalSince1970: 1_000_000))
        let newer = Video(id: "vid-new", title: "New", channelTitle: "C",
                          publishedAt: Date(timeIntervalSince1970: 2_000_000))
        await cache.store(videos: [older, newer], for: "UCsort")

        let service = LocalSubscriptionFeedService()
        let videos = await service.fetchFeed(store: store, cache: cache, api: api)

        // Arrival order is preserved: older appears before newer because that's
        // how they were stored in the cache (RSS/InnerTube fetch order).
        #expect(videos.first?.id == "vid-old")
        #expect(videos.last?.id == "vid-new")
    }

    // MARK: - Shorts RSS enrichment

    @Test("RSS: video appearing in Shorts playlist feed is marked isShort = true")
    func rssShortMarkedWhenAppearsInShortsPlaylistFeed() async {
        let channelId = "UCtest1111111111111111111"
        let store = makeStore()
        let cache = makeCache()
        let api = MockInnerTubeAPI()
        await store.follow(makeChannel(id: channelId))

        let uploadsXML = rssXML(channelId: channelId, videoIds: ["vid1", "vid2"])
        let shortsXML  = rssXML(channelId: channelId, videoIds: ["vid2"])

        let uploadsURL = YouTubeRSS.feedURL(for: channelId).absoluteString
        let shortsURL  = YouTubeRSS.shortsFeedURL(for: channelId).absoluteString

        let service = makeService(with: [uploadsURL: uploadsXML, shortsURL: shortsXML])
        let videos = await service.fetchFeed(store: store, cache: cache, api: api)

        let vid1 = videos.first(where: { $0.id == "vid1" })
        let vid2 = videos.first(where: { $0.id == "vid2" })
        #expect(vid1?.isShort == false, "vid1 should not be marked as Short")
        #expect(vid2?.isShort == true,  "vid2 appears in Shorts feed — should be marked isShort")
    }

    @Test("RSS: nil Shorts playlist feed does not crash and leaves isShort unchanged")
    func rssShortNilShortsPlaylistDoesNotCrash() async {
        let channelId = "UCtest2222222222222222222"
        let store = makeStore()
        let cache = makeCache()
        let api = MockInnerTubeAPI()
        await store.follow(makeChannel(id: channelId))

        let uploadsXML = rssXML(channelId: channelId, videoIds: ["vid1", "vid2"])
        let uploadsURL = YouTubeRSS.feedURL(for: channelId).absoluteString

        // Shorts URL returns failure; uploads URL returns data normally.
        let service = makeService(with: [uploadsURL: uploadsXML])
        let videos = await service.fetchFeed(store: store, cache: cache, api: api)

        #expect(videos.allSatisfy { !$0.isShort }, "No video should be marked isShort when Shorts feed is unavailable")
    }

    @Test("Manual refresh bypasses both the 15-minute cache and HTTP cache")
    func forcedRefreshReplacesFreshData() async throws {
        let id = "UCforce"
        let store = makeStore(), cache = makeCache(), api = MockInnerTubeAPI()
        await store.follow(makeChannel(id: id))
        await cache.store(videos: [Video(id: "old", title: "Old", channelTitle: "C")], for: id)
        let xml = rssXML(channelId: id, videoIds: ["fresh"])
        let service = LocalSubscriptionFeedService { request in
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            return xml
        }
        #expect(try await service.load(store: store, cache: cache, api: api, forceRefresh: false).videos.map(\.id) == ["old"])
        let fresh = try await service.load(store: store, cache: cache, api: api, forceRefresh: true)
        #expect(fresh.videos.map(\.id) == ["fresh"])
        #expect(fresh.failures.isEmpty)
        #expect(await cache.videos(for: id)?.map(\.id) == ["fresh"])
    }

    @Test("Mixed failures preserve expired good channels; a successful empty Atom feed replaces its own snapshot")
    func outageDoesNotPoisonOtherChannels() async throws {
        let store = makeStore(), api = MockInnerTubeAPI()
        let clock = FeedClock()
        let cache = LocalSubscriptionFeedCache(now: { clock.read() })
        let good = "UCgood", empty = "UCempty", bad = "UCbad", offline = "UCoffline"
        for id in [good, empty, bad, offline] {
            await store.follow(makeChannel(id: id))
            await cache.store(videos: [Video(id: id, title: id, channelTitle: id)], for: id)
        }
        clock.advance(by: 3_600)
        #expect(await cache.videos(for: bad) == nil)
        api.errorToThrow = URLError(.notConnectedToInternet)
        let service = makeService(with: [
            YouTubeRSS.feedURL(for: good).absoluteString: rssXML(channelId: good, videoIds: ["new"]),
            YouTubeRSS.feedURL(for: bad).absoluteString: Data("<html><body>error</body></html>".utf8),
            YouTubeRSS.feedURL(for: empty).absoluteString: rssXML(channelId: empty, videoIds: []),
        ])
        let snapshot = try await service.load(store: store, cache: cache, api: api, forceRefresh: false)
        #expect(Set(snapshot.videos.map(\.id)) == ["new", bad, offline])
        #expect(snapshot.failures == [bad: .invalidFeed, offline: .unavailable])
        #expect(await cache.videos(for: bad) == nil, "failure did not extend the TTL")
        #expect(await cache.videos(for: empty)?.isEmpty == true)
        #expect(!api.calls.contains { $0.method == "fetchChannelVideos" && $0.args.first == empty })
        let healthy = makeService(with: [YouTubeRSS.feedURL(for: bad).absoluteString: rssXML(channelId: bad, videoIds: ["back"])])
        let recovered = try await healthy.load(store: store, cache: cache, api: api, forceRefresh: false)
        #expect(recovered.videos.contains { $0.id == "back" })
    }

    @Test("Incomplete and non-feed XML cannot replace a complete Atom snapshot")
    func rejectsMalformedPrimary() throws {
        for xml in ["<feed xmlns=\"http://www.w3.org/2005/Atom\"><entry></feed>",
                    "<feed xmlns=\"http://www.w3.org/2005/Atom\"><entry/></feed>", "<html/>", "<feed/>", "<feed/><"] {
            #expect(throws: LocalSubscriptionFeedIssue.invalidFeed) {
                try parseCompleteYouTubeRSS(Data(xml.utf8), channelId: "UC")
            }
        }
        #expect(try parseCompleteYouTubeRSS(rssXML(channelId: "UC", videoIds: []), channelId: "UC").videos.isEmpty)
    }

    @Test("Cancellation is propagated, never treated as an empty/fallback result")
    func cancellationIsNotAnEmptyResponse() async throws {
        let store = makeStore(), cache = makeCache(), api = MockInnerTubeAPI()
        let id = "UCcancel"
        await store.follow(makeChannel(id: id))
        await cache.store(videos: [Video(id: "old", title: "Old", channelTitle: "C")], for: id)
        let service = LocalSubscriptionFeedService { _ in throw URLError(.cancelled) }
        await #expect(throws: CancellationError.self) {
            try await service.load(store: store, cache: cache, api: api, forceRefresh: true)
        }
        #expect(api.calls.isEmpty)
        #expect(await cache.videos(for: id)?.map(\.id) == ["old"])
    }

    @Test("A superseded channel request cannot overwrite newer data or resurrect an unfollowed channel")
    func lateResponsesDoNotWin() async throws {
        let cache = makeCache()
        guard case .fetch(let older) = await cache.begin("UC", force: true),
              case .fetch(let newer) = await cache.begin("UC", force: true) else {
            Issue.record("Expected network requests"); return
        }
        let current = Video(id: "new", title: "T", channelTitle: "C")
        #expect(await cache.commit([current], channel: "UC", attempt: newer))
        #expect(await !cache.commit([], channel: "UC", attempt: older))
        guard case .fetch(let unfollowed) = await cache.begin("UC", force: true) else { Issue.record(); return }
        await cache.retainChannels([])
        #expect(await !cache.commit([current], channel: "UC", attempt: unfollowed))
        #expect(await cache.videos(for: "UC") == nil)
    }

    @Test("At 125 channels RSS is bounded and there is no API fan-out")
    func largeLibrariesAreBounded() async throws {
        let store = makeStore(), cache = makeCache(), api = MockInnerTubeAPI()
        for i in 0..<125 { await store.follow(makeChannel(id: "UC\(i)")) }
        let meter = FeedRequestMeter()
        let service = LocalSubscriptionFeedService { request in
            await meter.visit()
            throw URLError(.notConnectedToInternet)
        }
        let result = try await service.load(store: store, cache: cache, api: api, forceRefresh: true)
        #expect(result.failures.count == 125)
        #expect(await meter.peak <= 2 * LocalSubscriptionFeedService.concurrentChannels)
        #expect(api.calls.isEmpty)
    }

    // MARK: - RSS XML builder

    private func rssXML(channelId: String, videoIds: [String]) -> Data {
        let entries = videoIds.map { id in
            """
            <entry>
              <yt:videoId>\(id)</yt:videoId>
              <title>Video \(id)</title>
              <author><name>Channel</name></author>
            </entry>
            """
        }.joined(separator: "\n")
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015"
              xmlns="http://www.w3.org/2005/Atom">
          <title>Channel</title>
          \(entries)
        </feed>
        """
        return Data(xml.utf8)
    }
}

// MARK: - AlwaysFailURLProtocol

/// URLProtocol subclass that fails every request immediately.
/// Used to force the InnerTube fallback path in feed service tests.
private final class AlwaysFailURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

/// Test stores use isolated defaults and never call iCloud. The injected clock
/// makes expiration checks deterministic without sleeping for wall-clock time.
private final class FeedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    func read() -> Date { lock.withLock { value } }
    func advance(by seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

private actor FeedRequestMeter {
    private var current = 0
    private(set) var peak = 0
    func visit() async {
        current += 1
        peak = max(current, peak)
        await Task.yield()
        current -= 1
    }
}
