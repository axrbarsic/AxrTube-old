import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@MainActor
@Suite("AxrTube search pagination regressions")
struct AxrDataSearchRegressionTests {
    @Test func repeatedContinuationTokenIsNotRequestedInALoop() async {
        let api = MockInnerTubeAPI()
        let prefix = UUID().uuidString
        api.searchResult = VideoGroup(videos: [Video(id: prefix, title: "Fixture", channelTitle: "Test")],
                                      nextPageToken: "repeating")
        let vm = SearchViewModel(api: api, historyStore: SearchHistoryStore(suiteName: prefix))
        defer { vm.cancel() }
        vm.query = "loop"
        await vm.refreshSearch()
        #expect(vm.results.map(\.id) == [prefix])
        #expect(vm.canLoadMore)
        vm.loadMore()
        for _ in 0..<200 where vm.isLoading { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(!vm.canLoadMore)
        #expect(api.calls.filter { $0.method == "search" }.count == 2)
    }
}
