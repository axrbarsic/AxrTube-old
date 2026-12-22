import Foundation
import Testing
@testable import iPocketTube
@testable import iPocketTubeCore

private final class ControlledDownloadTransport: PlaylistDownloadTransport, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var handler: (@Sendable (PlaylistDownloadEvent, UInt64) -> Void)?
    private var generations: [String: UInt64] = [:]
    private var cancelled: [String] = []
    private var started: [String] = []
    private var wifiChoices: [Bool] = []
    private var skippedJournals: [String] = []
    private var completionAcks = 0
    private var pressure = false
    private var restoreCompletion: (@Sendable (Set<String>) -> Void)?
    var onEvent: (@Sendable (PlaylistDownloadEvent, UInt64) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }
    var starts: [String] { lock.withLock { started } }
    var cancellations: [String] { lock.withLock { cancelled } }
    var usesWiFiOnly: [Bool] { lock.withLock { wifiChoices } }
    var ignoredJournals: [String] { lock.withLock { skippedJournals } }
    var acknowledged: Int { lock.withLock { completionAcks } }
    var isPressured: Bool { lock.withLock { pressure } }
    func startFile(video: Video, url: URL, userAgent: String, wifiOnly: Bool) {
        lock.withLock {
            generations[video.id, default: 0] += 1
            started.append(video.id)
            wifiChoices.append(wifiOnly)
        }
    }
    func startHLS(video: Video, url: URL, userAgent: String, wifiOnly: Bool) {
        startFile(video: video, url: url, userAgent: userAgent, wifiOnly: wifiOnly)
    }
    func cancel(videoID: String) {
        lock.withLock { generations[videoID, default: 0] += 1; cancelled.append(videoID) }
    }
    func isCurrent(_ videoID: String, generation: UInt64) -> Bool {
        lock.withLock { generations[videoID, default: 0] == generation }
    }
    func restoreTasks(completion: @escaping @Sendable (Set<String>) -> Void) {
        lock.withLock { restoreCompletion = completion }
    }
    func finishRestoration(_ ids: Set<String> = []) {
        let completion = lock.withLock { let value = restoreCompletion; restoreCompletion = nil; return value }
        completion?(ids)
    }
    func setPlaybackPressure(_ pressured: Bool) { lock.withLock { pressure = pressured } }
    func skipInvalidRangeJournal(videoID: String) { lock.withLock { skippedJournals.append(videoID) } }
    func recordAcknowledgement() { lock.withLock { completionAcks += 1 } }
    func emit(_ event: PlaylistDownloadEvent, generation: UInt64? = nil) {
        lock.withLock { handler?(event, generation ?? generations[event.videoID, default: 0]) }
    }
}

private actor ControlledOfflineResolver {
    private var continuations: [String: [CheckedContinuation<ResolvedOfflineSource, any Error>]] = [:]
    private var requests: [String] = []
    func resolve(_ video: Video) async throws -> ResolvedOfflineSource {
        requests.append(video.id)
        return try await withCheckedThrowingContinuation { continuation in
            continuations[video.id, default: []].append(continuation)
        }
    }
    func count(_ id: String) -> Int { requests.filter { $0 == id }.count }
    func succeed(_ id: String) {
        guard var pending = continuations[id], !pending.isEmpty else { return }
        let next = pending.removeFirst()
        continuations[id] = pending
        next.resume(returning: ResolvedOfflineSource(media: .file(URL(string: "https://example.com/fixture.mp4")!), userAgent: "Test"))
    }
}

@Suite("Production download coordinator") @MainActor
struct DownloadCoordinatorTests {
    // Self-generated 32×32 solid blue H.264 fixture, 0.5 s. A fake ftyp box
    // is deliberately no longer sufficient to report a download as ready.
    private static let playableMP4 = Data(base64Encoded: """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMybW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAAfQAAQAA
        AQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAgAAAlx0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAAfQAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAA
        AAAAAAABAAAAAAAAAAAAAAAAAABAAAAAACAAAAAgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAH0AAAAAAABAAAAAAHU
        bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAIABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRl
        b0hhbmRsZXIAAAABf21pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAA
        AQAAAT9zdGJsAAAAt3N0c2QAAAAAAAAAAQAAAKdhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAACAAIABIAAAASAAAAAAA
        AAABFUxhdmM2Mi4yOC4xMDIgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAALWF2Y0MBQsAK/+EAFWdCwArZCWwEQAAAAwBAAAAE
        A8SJkgEABWjLg8sgAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAA3AAAAAAAAAAGHN0dHMAAAAAAAAAAQAAAAQAAAgA
        AAAAFHN0c3MAAAAAAAAAAQAAAAEAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAQAAAABAAAAJHN0c3oAAAAAAAAAAAAAAAQAAAAa
        AAAACgAAAAoAAAAJAAAAFHN0Y28AAAAAAAAAAQAAA2IAAABidWR0YQAAAFptZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGly
        YXBwbAAAAAAAAAAAAAAAAC1pbHN0AAAAJal0b28AAAAdZGF0YQAAAAEAAAAATGF2ZjYyLjEyLjEwMgAAAAhmcmVlAAAAP21k
        YXQAAAAWZYiEBDxGKAAL48cAAWEI4AAhsyddeAAAAAZBmjgf5YAAAAAGQZpUB/lgAAAABUGaYDvL
        """, options: .ignoreUnknownCharacters)!

    private func video(_ id: String) -> Video { Video(id: id, title: id, channelTitle: "Fixture") }
    private func eventually(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition(), "Coordinator did not reach the expected state")
    }

    @Test func cancellingQueuedRowDoesNotCancelPlayingDownloadAndResetDoesNotOwnQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let resolver = ControlledOfflineResolver()
        let service = VideoDownloadService(store: store, backend: transport, resolver: { video, _ in try await resolver.resolve(video) })
        service.download(video: video("A"))
        service.download(video: video("B"))
        service.download(video: video("C"))
        #expect(store.entries.count == 3)
        #expect(transport.starts.isEmpty)
        transport.finishRestoration()
        try await eventually { await resolver.count("A") == 1 }
        service.pause(videoID: "B")
        service.reset()
        #expect(service.activeVideoID == "A")
        #expect(transport.cancellations == ["B"])
        #expect(store.entry(videoId: "B", kind: .video)?.status == .paused)
        await resolver.succeed("A")
        try await eventually { transport.starts == ["A"] }
        transport.emit(.progress(videoID: "A", progress: 0.42))
        try await eventually { store.entry(videoId: "A", kind: .video)?.progress == 0.42 }
        service.pause(videoID: "A")
        try await eventually { await resolver.count("C") == 1 }
        #expect(service.activeVideoID == "C")
        #expect(store.entries.count == 3)
        service.cancelAll()
        await resolver.succeed("C")
    }

    @Test func staleResolverAndTransferCannotAffectNewRequestForSameVideo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let resolver = ControlledOfflineResolver()
        let service = VideoDownloadService(store: store, backend: transport, resolver: { video, _ in try await resolver.resolve(video) })
        transport.finishRestoration()
        service.download(video: video("A"))
        try await eventually { await resolver.count("A") == 1 }
        service.pause(videoID: "A")
        service.download(video: video("A"))
        try await eventually { await resolver.count("A") == 2 }
        await resolver.succeed("A")
        await resolver.succeed("A")
        try await eventually { transport.starts == ["A"] }
        transport.emit(.failed(videoID: "A", source: .file, message: "old error"), generation: 0)
        transport.emit(.progress(videoID: "A", progress: 0.6))
        try await eventually { store.entry(videoId: "A", kind: .video)?.progress == 0.6 }
        #expect(store.entry(videoId: "A", kind: .video)?.errorMessage == nil)
        #expect(service.activeVideoID == "A")
        service.cancelAll()
    }

    @Test func storageFailurePreservesAcceptedRowAndDoesNotBlockNextRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let old = video("existing")
        let file = store.destinationURL(for: old.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([0, 0, 0, 16, 102, 116, 121, 112, 105, 115, 111, 109, 0, 0, 0, 0]).write(to: file)
        try store.complete(video: old, kind: .video, fileURL: file, fileSizeBytes: 300 * 1_024 * 1_024)
        let transport = ControlledDownloadTransport()
        let resolver = ControlledOfflineResolver()
        let service = VideoDownloadService(store: store, backend: transport, resolver: { video, _ in try await resolver.resolve(video) })
        service.download(video: video("no-space"), storageLimitMB: 256)
        service.download(video: video("fits"), storageLimitMB: 1024)
        transport.finishRestoration()
        try await eventually { await resolver.count("fits") == 1 }
        #expect(store.entry(videoId: "no-space", kind: .video)?.status == .failed)
        #expect(store.entry(videoId: "no-space", kind: .video)?.resumePolicy == .manual)
        #expect(store.entries.count == 3)
        service.cancelAll()
        await resolver.succeed("fits")
    }

    @Test func restorationCannotResurrectDeletedOrManuallyPausedRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let service = VideoDownloadService(store: store, backend: transport, resolver: { _, _ in throw CancellationError() })
        service.download(video: video("deleted"))
        service.download(video: video("paused"))
        service.cancel(videoIDs: ["deleted"])
        store.remove(videoId: "deleted", kind: .video)
        service.pause(videoID: "paused")
        transport.finishRestoration(["deleted", "paused"])
        try await eventually { transport.cancellations.count == 4 }
        #expect(service.activeVideoID == nil)
        #expect(transport.starts.isEmpty)
        #expect(store.entries.count == 1)
        #expect(store.entries.first?.status == .paused)
    }

    @Test func failedTransferWaitsWithoutBlockingAnotherVideo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let resolver = ControlledOfflineResolver()
        let service = VideoDownloadService(store: store, backend: transport, resolver: { video, _ in try await resolver.resolve(video) })
        transport.finishRestoration()
        service.download(video: video("A"))
        service.download(video: video("B"))
        try await eventually { await resolver.count("A") == 1 }
        await resolver.succeed("A")
        try await eventually { transport.starts == ["A"] }
        transport.emit(.progress(videoID: "A", progress: 0.3))
        transport.emit(.failed(videoID: "A", source: .file, message: "connection lost", errorCode: NSURLErrorNetworkConnectionLost))
        try await eventually { await resolver.count("B") == 1 }
        #expect(store.entry(videoId: "A", kind: .video)?.status == .reconnecting)
        #expect(store.entry(videoId: "A", kind: .video)?.progress == 0.3)
        service.pause(videoID: "A")
        #expect(service.activeVideoID == "B")
        await resolver.succeed("B")
        try await eventually { transport.starts == ["A", "B"] }
        let staged = directory.appendingPathComponent("fixture.mp4")
        try Self.playableMP4.write(to: staged)
        transport.emit(.completed(videoID: "B", location: staged))
        try await eventually { store.entry(videoId: "B", kind: .video)?.status == .completed }
        service.reset()
        #expect(store.entry(videoId: "A", kind: .video)?.status == .paused)
        #expect(store.entries.count == 2)
        #expect(service.activeVideoID == nil)
    }

    @Test func unifiedRemovalOnlyRemovesRequestedRepresentationAndCollectionStopsTheActiveFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DownloadStore(baseDirectory: dir)
        let item = video("both-formats")
        let transport = ControlledDownloadTransport()
        let service = VideoDownloadService(store: store, backend: transport, resolver: { _, _ in throw CancellationError() })
        let audio = AudioDownloadService(store: store, fetch: { _, _, _ in throw CancellationError() },
                                         export: { _, _ in throw CancellationError() })
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mp4 = store.destinationURL(for: item.id)
        let m4a = store.destinationURL(for: item.id, kind: .audio)
        try Data([1]).write(to: m4a)
        try Data([2]).write(to: mp4)
        try store.complete(video: item, kind: .audio, fileURL: m4a, fileSizeBytes: 1)
        try store.complete(video: item, kind: .video, fileURL: mp4, fileSizeBytes: 1)
        let row = try #require(store.entry(videoId: item.id, kind: .audio))
        var stops = 0
        OfflineDownloadRemoval.perform([row], store: store, video: service, audio: audio, playingFile: mp4) { stops += 1 }
        #expect(stops == 0 && transport.cancellations.isEmpty)
        #expect(store.containsCompleted(videoId: item.id, kind: .video))
        #expect(store.entry(videoId: item.id, kind: .audio) == nil)
        #expect(FileManager.default.fileExists(atPath: mp4.path))
        #expect(!FileManager.default.fileExists(atPath: m4a.path))
        OfflineDownloadRemoval.perform(store.entries, store: store, video: service, audio: audio,
                                       collection: true, playingFile: mp4) { stops += 1 }
        #expect(stops == 1)
        #expect(store.entries.isEmpty && !FileManager.default.fileExists(atPath: mp4.path))
    }

    @Test func legacyInstalledFileIsValidatedAndRegisteredWithoutResolvingOrRedownloading() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prior = DownloadStore(baseDirectory: directory)
        let item = video("old-crash")
        #expect(prior.begin(video: item, kind: .video))
        let installed = prior.destinationURL(for: item.id + "-" + UUID().uuidString)
        try Self.playableMP4.write(to: installed)
        let recovered = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let service = VideoDownloadService(store: recovered, backend: transport, resolver: { _, _ in
            Issue.record("Validated installed movie should bypass upstream resolution")
            throw CancellationError()
        })
        transport.finishRestoration()
        try await eventually { recovered.containsCompleted(videoId: item.id, kind: .video) }
        #expect(recovered.entry(videoId: item.id, kind: .video)?.fileURL.lastPathComponent == installed.lastPathComponent)
        #expect(transport.starts.isEmpty)
        #expect(service.activeVideoID == nil)
    }

    @Test func restoredTransferUsesConfiguredCapacityInsteadOfFourGBDefault() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        _ = store.begin(video: video("restored"), kind: .video)
        let existingURL = store.destinationURL(for: "existing")
        try Data([0, 0, 0, 16, 102, 116, 121, 112, 105, 115, 111, 109, 0, 0, 0, 0]).write(to: existingURL)
        try store.complete(video: video("existing"), kind: .video, fileURL: existingURL, fileSizeBytes: 5 * 1_024 * 1_024 * 1_024)
        let transport = ControlledDownloadTransport()
        let service = VideoDownloadService(store: store, backend: transport,
            resolver: { _, _ in throw CancellationError() }, restoredStorageLimitMB: { 16 * 1_024 })
        transport.finishRestoration(["restored"])
        try await eventually { service.activeVideoID == "restored" }
        let staged = directory.appendingPathComponent("fixture.mp4")
        try Self.playableMP4.write(to: staged)
        transport.emit(.completed(videoID: "restored", location: staged))
        try await eventually { store.entry(videoId: "restored", kind: .video)?.status == .completed }
        #expect(service.activeVideoID == nil)
    }

    @Test func restoredTransferCompletesWithoutResolvingOrDroppingQueuedRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldStore = DownloadStore(baseDirectory: directory)
        _ = oldStore.begin(video: video("restored"), kind: .video)
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let resolver = ControlledOfflineResolver()
        let service = VideoDownloadService(store: store, backend: transport, resolver: { video, _ in try await resolver.resolve(video) })
        service.download(video: video("new"))
        transport.emit(.restored(videoID: "restored", progress: 0.8))
        transport.finishRestoration(["restored"])
        try await eventually { service.activeVideoID == "restored" }
        #expect(await resolver.count("restored") == 0)
        let staged = directory.appendingPathComponent("fixture.mp4")
        try Self.playableMP4.write(to: staged)
        transport.emit(.completed(videoID: "restored", location: staged))
        try await eventually { await resolver.count("new") == 1 }
        #expect(store.entry(videoId: "restored", kind: .video)?.status == .completed)
        #expect(store.entries.count == 2)
        service.cancelAll()
        await resolver.succeed("new")
    }

    @Test func htmlCannotBecomeACompletedDownload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let fixtureURL = directory.appendingPathComponent("response.mp4")
        let service = VideoDownloadService(store: store, backend: transport, resolver: { _, _ in
            ResolvedOfflineSource(media: .file(fixtureURL), userAgent: "Fixture")
        })
        transport.finishRestoration()
        service.download(video: video("html"))
        try await eventually { transport.starts == ["html"] }
        try Data("<html>File not found</html>".utf8).write(to: fixtureURL)
        transport.emit(.completed(videoID: "html", location: fixtureURL,
                                  acknowledge: { transport.recordAcknowledgement() }))
        try await eventually { transport.acknowledged == 1 }
        #expect(store.entry(videoId: "html", kind: .video)?.status == .failed)
        #expect(store.entry(videoId: "html", kind: .video)?.resumePolicy == .manual)
        #expect(service.lastCompletedKind == nil)
    }

    @Test func aCompletedProgressiveJournalIsValidatedBeforeRenaming() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let pieces = directory.appendingPathComponent(".range-pieces", isDirectory: true)
        try FileManager.default.createDirectory(at: pieces, withIntermediateDirectories: true)
        let journal = pieces.appendingPathComponent("media.part")
        let service = VideoDownloadService(store: store, backend: transport, resolver: { _, _ in
            ResolvedOfflineSource(media: .file(journal), userAgent: "Fixture")
        }, wifiOnly: { true })
        transport.finishRestoration()
        service.download(video: video("range"))
        try await eventually { transport.starts == ["range"] }
        #expect(transport.usesWiFiOnly == [true])
        try Self.playableMP4.write(to: journal)
        transport.emit(.completed(videoID: "range", location: journal))
        try await eventually { store.containsCompleted(videoId: "range", kind: .video) }
        let finalURL = try #require(store.entry(videoId: "range", kind: .video)?.fileURL)
        #expect(finalURL.pathExtension == "mp4")
        #expect(try Data(contentsOf: finalURL) == Self.playableMP4)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
    }

    @Test func invalidCompletedJournalIsPreservedButNotReused() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let pieces = directory.appendingPathComponent(".range-pieces", isDirectory: true)
        try FileManager.default.createDirectory(at: pieces, withIntermediateDirectories: true)
        let journal = pieces.appendingPathComponent("media.part")
        let service = VideoDownloadService(store: store, backend: transport, resolver: { _, _ in
            ResolvedOfflineSource(media: .file(journal), userAgent: "Fixture")
        })
        transport.finishRestoration()
        service.download(video: video("truncated"))
        try await eventually { transport.starts == ["truncated"] }
        // Keep ftyp and the complete moov: AVFoundation alone reports this
        // fixture playable, even though the final mdat is missing bytes.
        let incompleteData = Self.playableMP4.dropLast(21)
        try incompleteData.write(to: journal)
        transport.emit(.completed(videoID: "truncated", location: journal))
        try await eventually { store.entry(videoId: "truncated", kind: .video)?.status == .failed }
        #expect(transport.ignoredJournals == ["truncated"])
        #expect(try Data(contentsOf: journal) == incompleteData)
    }

    @Test func systemHLSCompletionNeedsAnOfflinePlayableAssetNotJustAPackageName() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let fixtureURL = directory.appendingPathComponent("empty.movpkg", isDirectory: true)
        let service = VideoDownloadService(store: store, backend: transport, resolver: { _, _ in
            ResolvedOfflineSource(media: .hls(fixtureURL), userAgent: "Fixture")
        }, wifiOnly: { true })
        transport.finishRestoration()
        service.download(video: video("hls"))
        try await eventually { transport.starts == ["hls"] }
        #expect(transport.usesWiFiOnly == [true])
        try FileManager.default.createDirectory(at: fixtureURL, withIntermediateDirectories: true)
        transport.emit(.completed(videoID: "hls", location: fixtureURL, kind: .hls))
        try await eventually { store.entry(videoId: "hls", kind: .video)?.status == .failed }
    }

    @Test func combatPressureSurvivesPlaybackRelease() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = ControlledDownloadTransport()
        let service = VideoDownloadService(store: DownloadStore(baseDirectory: directory), backend: transport,
            resolver: { _, _ in throw CancellationError() }, combatMode: true)
        #expect(transport.isPressured)
        transport.finishRestoration()
        service.setPlaybackDemand(preparing: false, waiting: false, hasPlaybackStarted: true)
        #expect(transport.isPressured)
        service.setCombatMode(false)
        #expect(!transport.isPressured)
    }

    @Test func startupBufferingKeepsOfflineTransfersPausedUntilPlaybackStarts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadStore(baseDirectory: directory)
        let transport = ControlledDownloadTransport()
        let service = VideoDownloadService(store: store, backend: transport,
            resolver: { _, _ in throw CancellationError() }, playbackGracePeriod: .milliseconds(10))
        transport.finishRestoration()
        service.setPlaybackDemand(preparing: true, waiting: true, hasPlaybackStarted: false)
        #expect(transport.isPressured)
        try await Task.sleep(for: .milliseconds(40))
        #expect(transport.isPressured)
        service.setPlaybackDemand(preparing: true, waiting: true, hasPlaybackStarted: false)
        #expect(transport.isPressured)
        service.setPlaybackDemand(preparing: false, waiting: true, hasPlaybackStarted: true)
        #expect(transport.isPressured)
        try await eventually { !transport.isPressured }
        service.setPlaybackDemand(preparing: false, waiting: false, hasPlaybackStarted: true)
        #expect(!transport.isPressured)
    }
}
