import Foundation
import Testing
@testable import iPocketTube
@testable import iPocketTubeCore

private actor AudioFetchGate {
    private var entered = 0
    private var arrivals: [Int: CheckedContinuation<Void, Never>] = [:]
    private var releases: [Int: CheckedContinuation<Void, Never>] = [:]
    func hold() async {
        entered += 1
        let n = entered
        await withCheckedContinuation { release in
            releases[n] = release
            arrivals.removeValue(forKey: n)?.resume()
        }
    }
    func waitFor(_ n: Int) async {
        if entered >= n { return }
        await withCheckedContinuation { arrivals[n] = $0 }
    }
    func release(_ n: Int) { releases.removeValue(forKey: n)?.resume() }
}

@Suite("Offline deletion isolation") @MainActor
struct OfflineRemovalRegressionTests {
    @Test func differentRepresentationOrStreamingSameIDDoesNotStopPlayback() {
        let audio = URL(fileURLWithPath: "/fixture/item.m4a")
        let video = URL(fileURLWithPath: "/fixture/item.mp4")
        let remote = URL(string: "https://example.invalid/item.mp4")!
        for playing in [audio, remote] {
            var events: [String] = []
            OfflineRemovalTransaction.perform(removingFiles: [video], playingFile: playing,
                stopPlayback: { events.append("stop") },
                cancelDownloads: { events.append("cancel") },
                removeFiles: { events.append("remove") })
            #expect(events == ["cancel", "remove"])
        }
    }

    @Test func removingLegacyCollectionLeavesUnownedAndAmbiguousFilesAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(baseDirectory: root)
        let video = Video(id: "lex", title: "Fixture", channelTitle: "")
        #expect(store.begin(video: video, kind: .video))
        let unknown = store.partialDownloadsDirectory.appendingPathComponent("lex-video-personal.txt")
        let missingManifest = store.partialDownloadsDirectory.appendingPathComponent("lex-video-maybe.part")
        try FileManager.default.createDirectory(at: store.partialDownloadsDirectory, withIntermediateDirectories: true)
        try Data([1]).write(to: unknown)
        try Data([2]).write(to: missingManifest)
        store.clearAll()
        #expect(try Data(contentsOf: unknown) == Data([1]))
        #expect(try Data(contentsOf: missingManifest) == Data([2]))
        #expect(store.entries.isEmpty)
    }

    private func audioService(_ store: DownloadStore, _ gate: AudioFetchGate) -> AudioDownloadService {
        AudioDownloadService(store: store, fetch: { _, input, _ in
            try FileManager.default.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: input)
        }, export: { _, output in
            await gate.hold()
            let fixture = try #require(Bundle.module.url(forResource: "progressive-audio", withExtension: "m4a"))
            try FileManager.default.copyItem(at: fixture, to: output)
            return output
        })
    }

    @Test func vanishedRowStillReleasesTheAudioOperation() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(baseDirectory: root), gate = AudioFetchGate()
        let service = audioService(store, gate)
        let video = Video(id: "audio", title: "Offline fixture", channelTitle: "")
        service.download(video: video)
        await gate.waitFor(1)
        store.remove(videoId: video.id, kind: .audio)
        await gate.release(1)
        await service.activeTask(for: video.id)?.value
        #expect(!service.isDownloading(videoID: video.id))
        #expect(store.entry(videoId: video.id, kind: .audio) == nil)
    }

    @Test func lateExportCannotReleaseOrDeleteItsReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(baseDirectory: root), gate = AudioFetchGate()
        let service = audioService(store, gate)
        let video = Video(id: "same", title: "Offline fixture", channelTitle: "")
        service.download(video: video)
        await gate.waitFor(1)
        // Capture the original Task synchronously before revoking it.
        let firstTask = try #require(service.activeTask(for: video.id))
        service.cancel(videoID: video.id)
        service.download(video: video)
        await gate.waitFor(2)
        await gate.release(1)
        await firstTask.value
        #expect(service.isDownloading(videoID: video.id))
        #expect(store.entry(videoId: video.id, kind: .audio)?.status == .saving)
        await gate.release(2)
        await service.activeTask(for: video.id)?.value
        #expect(!service.isDownloading(videoID: video.id))
        #expect(store.containsCompleted(videoId: video.id, kind: .audio))
    }
}
