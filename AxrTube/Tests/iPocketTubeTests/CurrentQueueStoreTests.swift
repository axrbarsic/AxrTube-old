import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

// MARK: - CurrentQueueStoreTests
//
// Uses an isolated UserDefaults suite per test to avoid cross-test pollution.
// Mirrors VideoStateStoreTests patterns exactly.

@Suite("Current Queue Store")
struct CurrentQueueStoreTests {

    // MARK: - Helpers

    func makeStore() -> CurrentQueueStore {
        CurrentQueueStore(suiteName: "test-\(UUID().uuidString)")
    }

    func makeVideo(id: String) -> Video {
        Video(id: id, title: "Video \(id)", channelTitle: "Channel")
    }

    // MARK: - Append & tag

    @Test("Appended video receives queue playlistId")
    func appendTagsPlaylistId() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        let v = await store.videoAt(index: 0)
        #expect(v?.playlistId == CurrentQueueStore.playlistID)
    }

    @Test("Appended video receives correct playlistIndex")
    func appendTagsPlaylistIndex() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        let v = await store.videoAt(index: 0)
        #expect(v?.playlistIndex == 0)
    }

    @Test("Three appended videos receive sequential playlistIndex values")
    func appendThreeIndexed() async {
        let store = makeStore()
        for id in ["aaa11111111", "bbb22222222", "ccc33333333"] {
            await store.append(makeVideo(id: id))
        }
        for i in 0..<3 {
            #expect(await store.videoAt(index: i)?.playlistIndex == i)
        }
    }

    @Test("videos.count increases with each append")
    func appendIncreasesCount() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.append(makeVideo(id: "bbb22222222"))
        let count = await store.videos.count
        #expect(count == 2)
    }

    // MARK: - insertNext

    @Test("insertNext inserts video after specified index")
    func insertNextAfterIndex() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.append(makeVideo(id: "ccc33333333"))
        await store.insertNext(makeVideo(id: "bbb22222222"), afterIndex: 0)
        let count = await store.videos.count
        #expect(count == 3)
        #expect(await store.videos[1].id == "bbb22222222")
    }

    @Test("insertNext with afterIndex -1 inserts at position 0")
    func insertNextAtStart() async {
        let store = makeStore()
        await store.append(makeVideo(id: "bbb22222222"))
        await store.insertNext(makeVideo(id: "aaa11111111"), afterIndex: -1)
        #expect(await store.videos[0].id == "aaa11111111")
    }

    // MARK: - remove

    @Test("remove(at:) shrinks the queue")
    func removeShrinksQueue() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.append(makeVideo(id: "bbb22222222"))
        await store.remove(at: 0)
        let count = await store.videos.count
        #expect(count == 1)
        #expect(await store.videos[0].id == "bbb22222222")
    }

    @Test("remove(at:) with out-of-range index does not crash")
    func removeOutOfRangeNoCrash() async {
        let store = makeStore()
        await store.remove(at: 99)  // passes if no crash
    }

    // MARK: - move

    @Test("move(from:to:) reorders videos")
    func moveReorders() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.append(makeVideo(id: "bbb22222222"))
        await store.append(makeVideo(id: "ccc33333333"))
        await store.move(from: IndexSet(integer: 0), to: 3)  // move first to last
        #expect(await store.videos[0].id == "bbb22222222")
        #expect(await store.videos[2].id == "aaa11111111")
    }

    @Test("A delayed reorder cannot index into a shorter replacement queue")
    func staleMoveDoesNotChangeQueue() async {
        let store = makeStore()
        let first = makeVideo(id: "first")
        await store.replaceAll(with: [first, makeVideo(id: "second")])
        let stale = IndexSet(integer: 1)
        await store.replaceAll(with: [first])
        await store.move(from: stale, to: 0)
        await store.move(from: IndexSet(integer: 0), to: 2)
        #expect(await store.videos.map(\.id) == ["first"])
    }

    @Test("Invalid offsets cannot underflow, overflow, or drop existing items")
    func validatesQueueOffsets() async {
        let store = makeStore()
        await store.append(makeVideo(id: "first"))
        await store.insertNext(makeVideo(id: "bad"), afterIndex: Int.min)
        await store.insertNext(makeVideo(id: "tail"), afterIndex: Int.max)
        #expect(await store.videos.map(\.id) == ["first", "tail"])
        #expect(await store.remainingVideos(after: Int.min).isEmpty)
        #expect(await store.remainingVideos(after: Int.max).isEmpty)
        #expect(await store.remainingVideos(after: -1).map(\.id) == ["first", "tail"])
    }

    // MARK: - clear

    @Test("clear() empties the queue")
    func clearEmptiesQueue() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.clear()
        let count = await store.videos.count
        #expect(count == 0)
    }

    @Test("clear() on already-empty queue does not crash")
    func clearEmptyNoCrash() async {
        let store = makeStore()
        await store.clear()  // passes if no crash
    }

    // MARK: - videoAt

    @Test("videoAt(index:) returns nil for out-of-range index")
    func videoAtOutOfRange() async {
        let store = makeStore()
        let v = await store.videoAt(index: 99)
        #expect(v == nil)
    }

    @Test("videoAt(index:) returns nil on empty queue")
    func videoAtEmptyQueue() async {
        let store = makeStore()
        let v = await store.videoAt(index: 0)
        #expect(v == nil)
    }

    // MARK: - asPlaylistInfo

    @Test("asPlaylistInfo uses the reserved playlistID")
    func asPlaylistInfoId() async {
        let store = makeStore()
        let info = await store.asPlaylistInfo
        #expect(info.id == CurrentQueueStore.playlistID)
    }

    @Test("asPlaylistInfo reflects current video count")
    func asPlaylistInfoVideoCount() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.append(makeVideo(id: "bbb22222222"))
        let info = await store.asPlaylistInfo
        #expect(info.videoCount == 2)
    }

    @Test("asPlaylistInfo thumbnailURL matches first video's thumbnailURL")
    func asPlaylistInfoThumbnail() async {
        let store = makeStore()
        let v = makeVideo(id: "aaa11111111")
        await store.append(v)
        let info = await store.asPlaylistInfo
        #expect(info.thumbnailURL == v.thumbnailURL)
    }

    // MARK: - Persistence

    @Test("Persistence round-trip restores videos in order")
    func persistenceRoundTrip() async {
        let suiteName = "test-\(UUID().uuidString)"
        let storeA = CurrentQueueStore(suiteName: suiteName)
        await storeA.append(makeVideo(id: "aaa11111111"))
        await storeA.append(makeVideo(id: "bbb22222222"))

        let storeB = CurrentQueueStore(suiteName: suiteName)
        let count = await storeB.videos.count
        #expect(count == 2)
        #expect(await storeB.videos[0].id == "aaa11111111")
        #expect(await storeB.videos[1].id == "bbb22222222")
    }

    @Test("clear() removes persisted data so a new store starts empty")
    func clearRemovesPersistence() async {
        let suiteName = "test-\(UUID().uuidString)"
        let storeA = CurrentQueueStore(suiteName: suiteName)
        await storeA.append(makeVideo(id: "aaa11111111"))
        await storeA.clear()

        let storeB = CurrentQueueStore(suiteName: suiteName)
        let count = await storeB.videos.count
        #expect(count == 0)
    }

    // MARK: - Duplicate guard

    @Test("Appending the same video ID twice keeps count at 1")
    func appendDuplicateIgnored() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.append(makeVideo(id: "aaa11111111"))
        let count = await store.videos.count
        #expect(count == 1)
    }

    @Test("insertNext with duplicate ID is a no-op")
    func insertNextDuplicateIgnored() async {
        let store = makeStore()
        await store.append(makeVideo(id: "aaa11111111"))
        await store.insertNext(makeVideo(id: "aaa11111111"), afterIndex: 0)
        let count = await store.videos.count
        #expect(count == 1)
    }

    // MARK: - Capacity

    @Test("Appending beyond maxCount is silently ignored")
    func maxCountEnforced() async {
        let store = makeStore()
        for i in 0..<501 {
            await store.append(makeVideo(id: String(format: "v%011d", i)))
        }
        let count = await store.videos.count
        #expect(count == 500)
    }
}
