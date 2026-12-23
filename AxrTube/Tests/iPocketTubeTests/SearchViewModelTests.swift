import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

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
