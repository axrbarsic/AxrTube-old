import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

extension CurrentQueueStoreTests {
    @Test("replaceAll replaces existing videos with new set")
    func replaceAllReplacesAllVideos() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.append(makeVideo(id: "bbb22222222"))
        await store.append(makeVideo(id: "ccc33333333"))
        let newVideos = [makeVideo(id: "ddd44444444"), makeVideo(id: "eee55555555")]
        await store.replaceAll(with: newVideos)
        let count = await store.videos.count
        #expect(count == 2)
        #expect(await store.videos[0].id == "ddd44444444")
        #expect(await store.videos[1].id == "eee55555555")
    }

    @Test("replaceAll assigns correct playlistIndex via videoAt")
    func replaceAllAssignsCorrectPlaylistIndexViaVideoAt() async {
        let store = makeStore()
        let v0 = makeVideo(id: "aaa11111111")
        let v1 = makeVideo(id: "bbb22222222")
        let v2 = makeVideo(id: "ccc33333333")
        await store.replaceAll(with: [v0, v1, v2])
        let queued = await store.videoAt(index: 1)
        #expect(queued?.playlistIndex == 1)
        #expect(queued?.playlistId == CurrentQueueStore.playlistID)
    }

    @Test("replaceAll respects maxCount")
    func replaceAllRespectsMaxCount() async {
        let store = makeStore()
        let videos = (0..<501).map { makeVideo(id: String(format: "v%011d", $0)) }
        await store.replaceAll(with: videos)
        let count = await store.videos.count
        #expect(count == 500)
    }

    @Test("replaceAll allows duplicate video IDs")
    func replaceAllAllowsDuplicateVideoIds() async {
        let store = makeStore()
        let v = makeVideo(id: "aaa11111111")
        await store.replaceAll(with: [v, v])
        let count = await store.videos.count
        #expect(count == 2)
    }

    @Test("queue populated from search results: videoAt returns queue-tagged video and next advances in order")
    func queueFromSearchResultsAdvancesInOrder() async {
        let store = makeStore()
        let videos = [
            makeVideo(id: "aaa11111111"),
            makeVideo(id: "bbb22222222"),
            makeVideo(id: "ccc33333333"),
        ]
        // Simulate SearchView.resultsView onSelect: replaceAll with visible results, play index 1
        await store.replaceAll(with: videos)
        let startIdx = videos.firstIndex(where: { $0.id == "bbb22222222" }) ?? 0
        let toPlay = await store.videoAt(index: startIdx)
        #expect(toPlay?.id == "bbb22222222")
        #expect(toPlay?.playlistId == CurrentQueueStore.playlistID)
        #expect(toPlay?.playlistIndex == 1)
        // Simulate handlePlaybackEnd: next video is index + 1
        let next = await store.videoAt(index: (toPlay?.playlistIndex ?? 0) + 1)
        #expect(next?.id == "ccc33333333")
        #expect(next?.playlistIndex == 2)
    }

    @Test("queue populated from search results: videoAt tags video with queue playlistId not raw search playlistId")
    func queueFromSearchResultsUsesQueuePlaylistId() async {
        let store = makeStore()
        var v = makeVideo(id: "aaa11111111")
        v.playlistId = "some_raw_playlist_id"  // as if fetched from YouTube search
        await store.replaceAll(with: [v])
        let queued = await store.videoAt(index: 0)
        #expect(queued?.playlistId == CurrentQueueStore.playlistID)
    }

    @Test("remainingVideos: empty queue returns empty array")
    func remainingVideosEmptyQueue() async {
        let store = makeStore()
        let result = await store.remainingVideos(after: 0)
        #expect(result.isEmpty)
    }

    @Test("remainingVideos: after last index returns empty array")
    func remainingVideosAfterLastIndex() async {
        let store = makeStore()
        for id in ["aaa11111111", "bbb22222222", "ccc33333333"] {
            await store.append(makeVideo(id: id))
        }
        let result = await store.remainingVideos(after: 2)
        #expect(result.isEmpty)
    }

    @Test("remainingVideos: after out-of-bounds index returns empty array")
    func remainingVideosOutOfBounds() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        let result = await store.remainingVideos(after: 99)
        #expect(result.isEmpty)
    }

    @Test("remainingVideos: returns correct slice from middle of queue")
    func remainingVideosMiddleSlice() async {
        let store = makeStore()
        for id in ["aaa11111111", "bbb22222222", "ccc33333333", "ddd44444444"] {
            await store.append(makeVideo(id: id))
        }
        let result = await store.remainingVideos(after: 1)
        #expect(result.count == 2)
        #expect(result[0].id == "ccc33333333")
        #expect(result[1].id == "ddd44444444")
    }

    @Test("remainingVideos: all returned videos have queue playlistId")
    func remainingVideosTaggedWithPlaylistId() async {
        let store = makeStore()
        for id in ["aaa11111111", "bbb22222222", "ccc33333333"] {
            await store.append(makeVideo(id: id))
        }
        let result = await store.remainingVideos(after: 0)
        #expect(result.allSatisfy { $0.playlistId == CurrentQueueStore.playlistID })
    }

    @Test("remainingVideos: returned videos carry correct sequential playlistIndex values")
    func remainingVideosPlaylistIndexTags() async {
        let store = makeStore()
        for id in ["aaa11111111", "bbb22222222", "ccc33333333", "ddd44444444"] {
            await store.append(makeVideo(id: id))
        }
        let result = await store.remainingVideos(after: 1)
        // after index 1, videos are at original positions 2 and 3
        #expect(result[0].playlistIndex == 2)
        #expect(result[1].playlistIndex == 3)
    }

    @Test("remainingVideos: single-video queue returns empty (no video after last)")
    func remainingVideosSingleVideoQueue() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        let result = await store.remainingVideos(after: 0)
        #expect(result.isEmpty)
    }
}
