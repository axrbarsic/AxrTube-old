import AVFoundation
import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

/// Перенос загрузок прежней версии: ни один файл не пропадает, даже если перенос прерван.
@Suite("Перенос старых загрузок", .serialized)
@MainActor
struct LegacyDownloadsImportTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("axr-import-\(UUID().uuidString)")
    private var old: URL { root.appendingPathComponent("Documents/SmartTubeDownloads", isDirectory: true) }
    private let fm = FileManager.default

    private func library() -> PinnedStreamLibrary {
        PinnedStreamLibrary(
            fileURL: root.appendingPathComponent("lib.json"),
            cache: StreamSegmentCache(root: root.appendingPathComponent("c"), pinnedRoot: root.appendingPathComponent("p")),
            files: SavedFileStore(container: root)
        )
    }

    /// Полсекунды настоящего звука: перенос проверяет, что файл открывается.
    @discardableResult
    private func media(_ name: String) throws -> URL {
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        let url = old.appendingPathComponent(name)
        let made = root.appendingPathComponent("make.m4a")
        try? fm.removeItem(at: made)
        do {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
            let file = try AVAudioFile(forWriting: made, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            ])
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
            buffer.frameLength = 22_050
            try file.write(from: buffer)
        }
        try fm.moveItem(at: made, to: url)
        return url
    }

    private func row(_ id: String, _ kind: String, _ file: String, status: String = "completed") -> [String: Any] {
        // Прежний адрес из другого контейнера: после переустановки он всегда устаревший.
        ["videoId": id, "title": "Название \(id)", "channelTitle": "Канал", "duration": 60.0, "kind": kind,
         "status": status, "progress": 1, "fileURL": "file:///var/old/\(file)", "downloadedAt": 700_000_000.0]
    }

    private func manifest(_ rows: [[String: Any]]) throws {
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: rows).write(to: old.appendingPathComponent("manifest.json"))
    }

    @Test func filesMoveIntoLibraryAndOldFolderDisappears() async throws {
        defer { try? fm.removeItem(at: root) }
        let video = "videoAAAAA1-\(UUID().uuidString).mp4"
        try media(video)
        try media("audioAAAAA1.m4a")
        try manifest([row("videoAAAAA1", "video", video), row("audioAAAAA1", "audio", "audioAAAAA1.m4a")])
        let lib = library()
        let report = await LegacyDownloadsImport(library: lib).run()
        #expect(Set(report.moved) == ["videoAAAAA1", "audioAAAAA1"] && report.kept.isEmpty)
        #expect(!fm.fileExists(atPath: old.path))
        // Всё читается и после перезапуска.
        let reopened = library()
        let audio = try #require(reopened.playable("audioAAAAA1"))
        #expect(audio.localMediaKind == .audio && audio.title == "Название audioAAAAA1")
        let moved = try #require(audio.localFileURL)
        #expect(await SavedFileStore.isPlayable(moved))
        #expect(reopened.playable("videoAAAAA1")?.localMediaKind == .video)
        #expect(reopened.entries.allSatisfy { $0.isComplete && $0.bytes > 0 })
        #expect(reopened.pending.isEmpty)
        await reopened.validateCompleted()
        #expect(reopened.entries.allSatisfy { $0.isComplete })
    }

    @Test func forgottenFileReturnsToTheList() async throws {
        defer { try? fm.removeItem(at: root) }
        try media("lost_AAAAA1-\(UUID().uuidString).mp4".replacingOccurrences(of: "-", with: "%2D"))
        try manifest([])
        let lib = library()
        #expect(await LegacyDownloadsImport(library: lib).run().moved == ["lost_AAAAA1"])
        #expect(lib.untitled == ["lost_AAAAA1"])
        #expect((lib.entry("lost_AAAAA1")?.duration ?? 0) > 0.3)
        lib.describe("lost_AAAAA1", title: "Нашёлся", channelTitle: "Канал")
        #expect(library().entry("lost_AAAAA1")?.title == "Нашёлся")
    }

    @Test func damagedFileAndUnreadableListStayInPlace() async throws {
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        let broken = old.appendingPathComponent("brokenAAAA1.mp4")
        try Data("не видео".utf8).write(to: broken)
        try media("audioAAAAA1.m4a")
        try manifest([row("brokenAAAA1", "video", "brokenAAAA1.mp4"), row("audioAAAAA1", "audio", "audioAAAAA1.m4a")])
        let lib = library()
        let report = await LegacyDownloadsImport(library: lib).run()
        #expect(report.kept == ["brokenAAAA1"] && report.moved == ["audioAAAAA1"])
        #expect(fm.fileExists(atPath: broken.path) && lib.entry("brokenAAAA1") == nil)
        // Удалённый пользователем ролик не возвращается при следующем запуске.
        #expect(await lib.remove("audioAAAAA1"))
        _ = await LegacyDownloadsImport(library: lib).run()
        #expect(lib.entries.isEmpty)

        try Data("{".utf8).write(to: old.appendingPathComponent("manifest.json"))
        #expect(await LegacyDownloadsImport(library: lib).run() == .init())
        #expect(fm.fileExists(atPath: broken.path))
    }

    @Test func interruptedImportContinuesWithoutDuplicates() async throws {
        defer { try? fm.removeItem(at: root) }
        let source = try media("audioAAAAA1.m4a")
        try manifest([row("audioAAAAA1", "audio", "audioAAAAA1.m4a")])
        let lib = library()
        // Запись сохранена, но старый файл удалить не успели.
        let file = try await lib.files.adopt(source, videoID: "audioAAAAA1", kind: .audio)
        try await lib.attach(file, to: Video(id: "audioAAAAA1", title: "t", channelTitle: "c"), savedAt: Date())
        _ = await LegacyDownloadsImport(library: lib).run()
        #expect(lib.entries.count == 1 && lib.fileURL("audioAAAAA1") != nil)
        #expect(!fm.fileExists(atPath: old.path))
    }

    @Test func unfinishedDownloadsAreQueuedAndCancelledOnesDropped() async throws {
        defer { try? fm.removeItem(at: root) }
        try manifest([row("videoAAAAA1", "video", "x.mp4", status: "downloading"),
                      row("videoAAAAA2", "video", "y.mp4", status: "cancelled")])
        let lib = library()
        #expect(await LegacyDownloadsImport(library: lib).run().queued == ["videoAAAAA1"])
        #expect(lib.pending == ["videoAAAAA1"])
        #expect(!fm.fileExists(atPath: old.path))
    }

    @Test func oldSoundWaitsWhileTheVideoIsStillDownloading() async throws {
        defer { try? fm.removeItem(at: root) }
        let source = try media("videoAAAAA1.m4a")
        try manifest([row("videoAAAAA1", "audio", "videoAAAAA1.m4a")])
        let lib = library()
        await lib.pin(Video(id: "videoAAAAA1", title: "t", channelTitle: "c"), progress: 0, isComplete: false)
        #expect(await LegacyDownloadsImport(library: lib).run().kept == ["videoAAAAA1"])
        #expect(fm.fileExists(atPath: source.path))
        await lib.update("videoAAAAA1", progress: 1, isComplete: true)
        _ = await LegacyDownloadsImport(library: lib).run()
        #expect(!fm.fileExists(atPath: old.path) && lib.entry("videoAAAAA1")?.isAudioOnly == false)
    }

    @Test func removingEntryDeletesItsFileAndPathCannotEscape() async throws {
        defer { try? fm.removeItem(at: root) }
        try media("audioAAAAA1.m4a")
        try manifest([row("audioAAAAA1", "audio", "audioAAAAA1.m4a")])
        let lib = library()
        _ = await LegacyDownloadsImport(library: lib).run()
        let url = try #require(lib.fileURL("audioAAAAA1"))
        await lib.remove("audioAAAAA1")
        #expect(!fm.fileExists(atPath: url.path))
        #expect(lib.files.location(["..", "secret"]) == nil && lib.files.location([]) == nil)
    }

    /// Контейнер iPhone виден то как `/var`, то как `/private/var`. Из-за этого
    /// файл, которого ещё нет, считался лежащим вне контейнера.
    @Test func bothSpellingsOfTheContainerAreTheSamePlace() throws {
        let name = "axr-import-\(UUID().uuidString)"
        let short = URL(fileURLWithPath: "/tmp/\(name)"), long = URL(fileURLWithPath: "/private/tmp/\(name)")
        try fm.createDirectory(at: long, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: long) }
        for container in [short, long] {
            let files = SavedFileStore(container: container)
            #expect(files.location(["нет", "x.mp4"]) != nil)
            #expect(files.relativePath(of: short.appendingPathComponent("нет/x.mp4")) == ["нет", "x.mp4"])
            #expect(files.relativePath(of: long.appendingPathComponent("нет/x.mp4")) == ["нет", "x.mp4"])
            #expect(files.relativePath(of: URL(fileURLWithPath: "/tmp/чужое.mp4")) == nil)
        }
    }

    /// Прогон на копии настоящей папки: `AXR_IMPORT_CONTAINER=<папка с Documents>`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AXR_IMPORT_CONTAINER"] != nil))
    func realFolderIsImportedCompletely() async throws {
        let container = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AXR_IMPORT_CONTAINER"]))
        let lib = PinnedStreamLibrary(
            fileURL: container.appendingPathComponent("lib.json"),
            cache: StreamSegmentCache(root: container.appendingPathComponent("c"), pinnedRoot: container.appendingPathComponent("p")),
            files: SavedFileStore(container: container)
        )
        let report = await LegacyDownloadsImport(library: lib).run()
        print("ПЕРЕНОС:", report)
        for entry in lib.entries { print("  ", entry.videoId, entry.title.isEmpty ? "без названия" : "с названием", Int(entry.duration), entry.bytes) }
        #expect(report.kept.isEmpty && !fm.fileExists(atPath: container.appendingPathComponent("Documents/SmartTubeDownloads").path))
    }
}
