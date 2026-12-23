import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@Suite("Subscription filters and continuation")
@MainActor
struct SubscriptionFeedRegressionTests {
    private func waitForRequest(_ model: BrowseViewModel) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (model.isLoadingMore || model.isLoading), ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(!model.isLoadingMore && !model.isLoading)
    }

    @Test("Visible filters apply after fetching; hidden Shorts never reappear under another chip")
    func filters() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 2)))
        let regular = Video(id: "v", title: "A", channelTitle: "C", publishedAt: now)
        let short = Video(id: "s", title: "B", channelTitle: "C", publishedAt: now, isShort: true)
        let live = Video(id: "l", title: "C", channelTitle: "C", publishedTimeText: "1 час назад", isLive: true)
        let beforeMidnight = Video(id: "y", title: "D", channelTitle: "C", publishedTimeText: "3 hours ago")
        let future = Video(id: "f", title: "E", channelTitle: "C", publishedAt: now.addingTimeInterval(3600))
        let videos = [regular, short, live, beforeMidnight, future, regular]
        func ids(_ filter: SubscriptionFeedFilter, shorts: Bool = true) -> [String] {
            filter.apply(to: videos, showShorts: shorts, now: now, calendar: calendar).map(\.id)
        }
        #expect(ids(.all) == ["v", "s", "l", "y", "f"])
        #expect(ids(.all, shorts: false) == ["v", "l", "y", "f"])
        #expect(ids(.today) == ["v", "s", "l"])
        #expect(ids(.today, shorts: false) == ["v", "l"])
        #expect(ids(.shorts) == ["s"])
        #expect(ids(.shorts, shorts: false) == [])
        #expect(ids(.videos) == ["v", "y", "f"])
        #expect(ids(.live) == ["l"])
    }

    @Test("Empty or filtered pages preserve continuation; a cursor cycle terminates")
    func nextVisiblePage() async {
        let api = MockInnerTubeAPI()
        let model = BrowseViewModel(api: api, initialSection: BrowseSection(type: .subscriptions))
        api.subscriptionsResult = VideoGroup(title: "Subs", videos: [], nextPageToken: "A")
        await model.updateAuthToken("mock")
        await model.refreshContent()
        #expect(model.hasNextPage && model.canLoadMore)
        #expect(!model.isAuthRequired)
        let short = Video(id: "skip", title: "Short", channelTitle: "C", isShort: true)
        api.subscriptionsResult = VideoGroup(title: "Subs", videos: [short], nextPageToken: "B")
        model.loadMore()
        model.loadMore()   // identical simultaneous tap must not start a second page
        await waitForRequest(model)
        #expect(SubscriptionFeedFilter.videos.apply(to: model.videoGroups.flatMap(\.videos), showShorts: false).isEmpty)
        #expect(model.canLoadMore)
        let video = Video(id: "show", title: "Video", channelTitle: "C")
        api.subscriptionsResult = VideoGroup(title: "Subs", videos: [short, video], nextPageToken: "A")
        model.loadMore()
        await waitForRequest(model)
        #expect(SubscriptionFeedFilter.videos.apply(to: model.videoGroups.flatMap(\.videos), showShorts: false).map(\.id) == ["show"])
        #expect(!model.canLoadMore)
        #expect(api.calls.filter { $0.method == "fetchSubscriptions" && $0.args == ["A"] }.count == 1)
        #expect(api.calls.filter { $0.method == "fetchSubscriptions" && $0.args == ["B"] }.count == 1)
    }

    @Test("Failed manual refresh keeps the existing catalogue; sign-out still resets private state")
    func failedRefreshKeepsCatalogue() async {
        let api = MockInnerTubeAPI()
        let section = BrowseSection(type: .subscriptions)
        let model = BrowseViewModel(api: api, initialSection: section)
        let video = Video(id: "keep", title: "Keep", channelTitle: "C",
                          publishedAt: Date(timeIntervalSince1970: 100))
        api.subscriptionsResult = VideoGroup(title: "Subs", videos: [video], nextPageToken: "more")
        await model.updateAuthToken("mock")
        await model.refreshContent()
        let oldDate = model.loadedAt
        api.errorToThrow = URLError(.notConnectedToInternet)
        await model.refreshContent()
        #expect(model.videoGroups.flatMap(\.videos).map(\.id) == ["keep"])
        #expect(model.error != nil && model.canLoadMore)
        #expect(model.loadedAt == oldDate && !model.isLoading)
        model.refreshIfStale(threshold: -1)
        #expect(model.videoGroups.flatMap(\.videos).map(\.id) == ["keep"])
        await waitForRequest(model)
        #expect(model.videoGroups.flatMap(\.videos).map(\.id) == ["keep"])
        await model.applyAuthSnapshot(.signedOut(generation: 90))
        #expect(model.videoGroups.isEmpty)
        #expect(!model.canLoadMore)
    }
}
