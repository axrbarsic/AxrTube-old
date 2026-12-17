import Foundation
import Testing
@testable import iPocketTubeCore

@MainActor
@Suite("AxrTube search pagination regressions")
struct AxrDataSearchRegressionTests {
    @Test func strictSearchCanContinueWhenTheFirstThreePagesAreFiltered() async throws {
        let api = MockInnerTubeAPI()
        let prefix = UUID().uuidString
        let videos = (1...4).map { Video(id: prefix + String($0), title: "Fixture", channelTitle: "Test") }
        for (index, video) in videos.enumerated() {
            api.languageEvidenceByVideoID[video.id] = .init(defaultAudioLanguage: index < 3 ? "en" : "ru")
        }
        api.searchPageHandler = { token in
            let n = Int(token ?? "0") ?? 0
            return VideoGroup(videos: [videos[n]], nextPageToken: n < 3 ? String(n + 1) : nil)
        }
        let vm = SearchViewModel(api: api, historyStore: SearchHistoryStore(suiteName: prefix))
        defer { vm.cancel() }
        vm.query = "strict"
        await vm.refreshSearch()
        #expect(vm.results.isEmpty)
        #expect(vm.canLoadMore)
        vm.loadMore()
        vm.loadMore()
        for _ in 0..<200 where vm.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(vm.results.map(\.id) == [videos[3].id])
        #expect(!vm.canLoadMore)
        #expect(api.calls.filter { $0.method == "search" }.map { $0.args.last } == ["nil", "1", "2", "3"])
    }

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
        #expect(!vm.canLoadMore)
        #expect(api.calls.filter { $0.method == "search" }.count == 2)
    }
}
