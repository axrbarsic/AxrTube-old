import Foundation
import Testing
@testable import iPocketTubeCore

@Suite("Offline restart and save regressions")
@MainActor
struct OfflineRecoveryRegressionTests {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("offline-regression-\(UUID())", isDirectory: true)
    }

    private func video(_ id: String) -> Video { Video(id: id, title: "Local fixture", channelTitle: "Test") }

    @Test func interruptedAudioCanBeRetriedAndOnlyOwnedScratchIsPurged() throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = DownloadStore(baseDirectory: directory)
        for state in [OfflineDownloadStatus.queued, .fetching, .downloading, .saving, .reconnecting, .finalizationPending] {
            let video = video(state.rawValue)
            #expect(first.begin(video: video, kind: .audio))
            first.update(videoId: video.id, kind: .audio, status: state, progress: 0.4)
        }
        let scratch = first.audioStagingDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try Data([1]).write(to: scratch.appendingPathComponent("audio.aac"))
        let retained = first.partialDownloadsDirectory.appendingPathComponent("unrelated.part")
        try Data([1]).write(to: retained)

        let reopened = DownloadStore(baseDirectory: directory)
        #expect(reopened.entries.count == 6)
        #expect(reopened.entries.allSatisfy { $0.status == .failed && $0.resumePolicy == .manual })
        #expect(reopened.automaticallyResumableEntries.isEmpty)
        #expect(reopened.begin(video: video("downloading"), kind: .audio, reusePartialProgress: false))
        #expect(reopened.entry(videoId: "downloading", kind: .audio)?.progress == 0)
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
        #expect(FileManager.default.fileExists(atPath: retained.path))
    }

    @Test func aacFinalizationNeedsAnInstalledReadableFileOfTheJournaledSize() throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = DownloadStore(baseDirectory: directory)
        // Three AAC/ADTS silence frames generated locally for this test.
        let silentAAC = try #require(Data(base64Encoded: "//FcQAOf/N4CAExhdmM2Mi4yOC4xMDIAAjBADv/xXEABf/wBGCAH//FcQAF//AEYIAc="))
        for id in ["installed", "not-installed", "bad-size", "bad-bytes"] {
            let video = video(id)
            #expect(first.begin(video: video, kind: .audio))
            first.update(videoId: id, kind: .audio, status: .saving, progress: 0.95)
            let destination = first.destinationURL(for: id, kind: .audio, fileExtension: "aac")
            try first.prepareAudioFinalization(videoId: id, destination: destination, fileSizeBytes: Int64(silentAAC.count))
            switch id {
            case "installed": try silentAAC.write(to: destination, options: .atomic)
            case "bad-size": try silentAAC.prefix(10).write(to: destination, options: .atomic)
            case "bad-bytes": try Data(repeating: 0, count: silentAAC.count).write(to: destination, options: .atomic)
            default: break
            }
        }

        let reopened = DownloadStore(baseDirectory: directory)
        let installed = try #require(reopened.entry(videoId: "installed", kind: .audio))
        #expect(installed.status == .completed)
        #expect(installed.fileURL.pathExtension == "aac")
        #expect(installed.fileSizeBytes == Int64(silentAAC.count))
        for id in ["not-installed", "bad-size", "bad-bytes"] {
            #expect(reopened.entry(videoId: id, kind: .audio)?.status == .failed)
        }
    }

    @Test func systemHLSPackageRemainsAtManagedLocationAcrossContainerMove() throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldContainer = directory.appendingPathComponent("old", isDirectory: true)
        let newContainer = directory.appendingPathComponent("new", isDirectory: true)
        let first = DownloadStore(baseDirectory: oldContainer.appendingPathComponent("Downloads"), containerDirectory: oldContainer)
        let oldPackage = oldContainer.appendingPathComponent("Library/simulator-test.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: oldPackage, withIntermediateDirectories: true)
        try Data([1]).write(to: oldPackage.appendingPathComponent("fixture"))
        try first.complete(video: video("managed"), kind: .video, fileURL: oldPackage, fileSizeBytes: 128)
        try FileManager.default.moveItem(at: oldContainer, to: newContainer)

        let reopened = DownloadStore(baseDirectory: newContainer.appendingPathComponent("Downloads"), containerDirectory: newContainer)
        let newPackage = newContainer.appendingPathComponent("Library/simulator-test.movpkg", isDirectory: true)
        let entry = try #require(reopened.entry(videoId: "managed", kind: .video))
        #expect(entry.status == .completed)
        #expect(entry.fileURL.path == newPackage.path)
        #expect(entry.fileSizeBytes == 128)

        try FileManager.default.removeItem(at: newPackage)
        let external = directory.appendingPathComponent("other.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: newPackage, withDestinationURL: external)
        #expect(reopened.reconcileLocalFiles() == 1)
        #expect(reopened.entry(videoId: "managed", kind: .video)?.status == .failed)
        reopened.remove(videoId: "managed", kind: .video)
        #expect(FileManager.default.fileExists(atPath: external.path))
    }

    @Test func videoPlaybackCannotChangeExplicitSoundOnlySave() async throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = StreamSegmentCache(root: directory.appendingPathComponent("cache"))
        let manifest = directory.appendingPathComponent("pinned.json")
        let library = PinnedStreamLibrary(fileURL: manifest, cache: cache)
        #expect(await library.pin(video("sound"), progress: 0, isComplete: false, audioOnly: true))
        await library.updateFromPlayback("sound", progress: 0.6, isComplete: false, audioOnlySession: false)
        #expect(library.entry("sound")?.progress == 0)
        await library.updateFromPlayback("sound", progress: 1, isComplete: true, audioOnlySession: false)
        let saved = try #require(PinnedStreamLibrary(fileURL: manifest, cache: cache).entry("sound"))
        #expect(saved.isAudioOnly)
        #expect(!saved.isComplete)
        #expect(await cache.named(video: "sound", name: PinnedStreamLibrary.audioOnlyMarker) == Data("1".utf8))
    }

    @Test func pinWithoutPersistableMetadataCannotReportAccepted() async throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = StreamSegmentCache(root: directory.appendingPathComponent("cache"))
        let blocked = directory.appendingPathComponent("ordinary-file")
        try Data([1]).write(to: blocked)
        let library = PinnedStreamLibrary(fileURL: blocked.appendingPathComponent("pinned.json"), cache: cache)
        #expect(!(await library.pin(video("blocked"), progress: 1, isComplete: true)))
        #expect(library.entries.isEmpty)
    }

    @Test func offlineRowsDistinguishQueueConnectivityAndReady() throws {
        let directory = root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        for id in ["queued", "waiting", "receiving"] {
            #expect(store.begin(video: video(id), kind: .video))
        }
        store.update(videoId: "waiting", kind: .video, status: .waitingForWiFi, progress: 0.2)
        store.update(videoId: "receiving", kind: .video, status: .downloading, progress: 0.3)
        let items = DownloadLibraryList.items(saved: [], files: store.entries)
        let labels = Dictionary(uniqueKeysWithValues: items.map { ($0.videoID, DownloadLibraryList.status($0)) })
        #expect(labels["queued"] == "В очереди")
        #expect(labels["waiting"] == "Ожидает Wi-Fi · сохранено 20%")
        #expect(labels["receiving"] == "Скачивается · 30%")
        #expect(items.filter(DownloadLibraryList.Filter.downloaded.includes).isEmpty)
    }
}
