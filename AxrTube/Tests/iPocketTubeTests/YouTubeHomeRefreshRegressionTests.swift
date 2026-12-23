import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@MainActor
@Suite("Home refresh and pagination regressions")
struct YouTubeHomeRefreshRegressionTests {
    private func rows(_ ids: [String], next: String? = nil) -> [VideoGroup] {
        [VideoGroup(
            title: "Home",
            videos: ids.map { Video(id: $0, title: $0, channelTitle: "Fixture") },
            nextPageToken: next
        )]
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test func supersededPullCompletesBeforeLateResultAndKeepsLatestOrder() async {
        let api = MockInnerTubeAPI()
        let model = YouTubeHomeFeedModel(api: api)
        api.homeRowsResult = rows(["old-2", "old-1"])
        await model.refresh()
        let before = model.replacementID

        api.queuedHomeRows = [(rows(["late"]), 400)]
        var olderPullFinished = false
        let olderPull = Task {
            await model.refresh()
            olderPullFinished = true
        }
        #expect(await waitUntil { api.queuedHomeRows.isEmpty })
        #expect(model.isLoading)
        #expect(model.videos.map(\.id) == ["old-2", "old-1"])

        api.homeRowsResult = rows(["new-2", "new-1", "new-2"])
        await model.refresh()
        #expect(await waitUntil { olderPullFinished })
        await olderPull.value
        try? await Task.sleep(for: .milliseconds(500))
        await Task.yield()

        #expect(model.videos.map(\.id) == ["new-2", "new-1"])
        #expect(model.replacementID == before + 1)
        #expect(!model.isLoading)
    }

    @Test func staleRefreshDoesNotRequestScrollToTop() async {
        let api = MockInnerTubeAPI()
        let model = YouTubeHomeFeedModel(api: api)
        api.homeRowsResult = rows(["old"])
        await model.refresh()
        let before = model.replacementID

        api.homeRowsResult = rows(["new"])
        model.refreshIfStale(threshold: 0, now: Date().addingTimeInterval(2))
        #expect(await waitUntil { !model.isLoading })
        #expect(model.videos.map(\.id) == ["new"])
        #expect(model.replacementID == before)
    }

    @Test func failedPaginationCanRetryAndCyclicCursorStops() async {
        let api = MockInnerTubeAPI()
        let model = YouTubeHomeFeedModel(api: api)
        api.homeRowsResult = rows(["first"], next: "a")
        await model.refresh()

        api.errorToThrow = URLError(.notConnectedToInternet)
        model.loadMore()
        #expect(await waitUntil { !model.isLoadingMore })
        #expect(model.didFailLoadingMore)
        #expect(model.videos.map(\.id) == ["first"])
        #expect(model.hasMore)

        api.errorToThrow = nil
        api.homeRowsResult = rows(["first", "next"], next: "b")
        model.loadMore()
        #expect(await waitUntil { !model.isLoadingMore })
        #expect(!model.didFailLoadingMore)
        #expect(model.hasMore)
        api.homeRowsResult = rows(["last", "next"], next: "a")
        model.loadMore()
        #expect(await waitUntil { !model.isLoadingMore })
        #expect(model.videos.map(\.id) == ["first", "next", "last"])
        #expect(!model.hasMore, "The server returned a cursor already consumed across pages.")
    }

}
