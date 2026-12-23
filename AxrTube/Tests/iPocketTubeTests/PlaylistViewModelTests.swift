import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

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
