import Foundation
import Testing
@testable import iPocketTubeCore

@Suite("Crash-safe offline video finalization") @MainActor
struct OfflineVideoFinalizationTests {
    private let id = "video_with-dashes"
    private var video: Video { Video(id: id, title: "Fixture", channelTitle: "Fixture") }
    private var fm: FileManager { .default }
    private var bytes: Data { Data((0..<255).map { UInt8($0) }) }

    private func storage() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func stage() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("axrtube-" + UUID().uuidString + ".mp4")
        try bytes.write(to: url)
        return url
    }
    private func prepare(_ store: DownloadStore, _ staged: URL) throws -> URL {
        #expect(store.begin(video: video, kind: .video))
        try store.prepareVideoFinalization(videoID: id, validatedSource: staged, fileExtension: "mp4", allocatedBytes: 4096)
        return try #require(store.entry(videoId: id, kind: .video)?.fileURL)
    }
    /// Interpose a directory at the write target without destroying the
    /// previous manifest. This exercises real atomic-write failure even as root.
    private func failManifestWrites(_ root: URL, _ body: () throws -> Void) throws {
        let manifest = root.appendingPathComponent("manifest.json")
        let saved = root.appendingPathComponent("previous.json")
        try fm.moveItem(at: manifest, to: saved)
        try fm.createDirectory(at: manifest, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: manifest); try? fm.moveItem(at: saved, to: manifest) }
        try body()
    }

    @Test func preparationFailureDoesNotInstallOrPublish() throws {
        let root = try storage(), staged = try stage()
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: staged) }
        let store = DownloadStore(baseDirectory: root)
        #expect(store.begin(video: video, kind: .video))
        try failManifestWrites(root) {
            #expect(throws: (any Error).self) {
                try store.prepareVideoFinalization(videoID: id, validatedSource: staged,
                                                   fileExtension: "mp4", allocatedBytes: 4096)
            }
            #expect(store.entry(videoId: id, kind: .video)?.status == .queued)
            #expect(fm.fileExists(atPath: staged.path))
        }
    }

    @Test(arguments: [false, true])
    func restartOnEitherSideOfRenameRestoresExactlyOneFile(installed: Bool) throws {
        let root = try storage(), staged = try stage()
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: staged) }
        let first = DownloadStore(baseDirectory: root)
        let dest = try prepare(first, staged)
        if installed { try fm.moveItem(at: staged, to: dest) }
        let reopened = DownloadStore(baseDirectory: root)
        let restored = try #require(reopened.entry(videoId: id, kind: .video))
        #expect(restored.status == .completed)
        #expect(restored.fileURL.lastPathComponent == dest.lastPathComponent)
        #expect(try Data(contentsOf: dest) == bytes)
        #expect(!fm.fileExists(atPath: staged.path))
        #expect(reopened.automaticallyResumableEntries.isEmpty)
        #expect(!reopened.begin(video: video, kind: .video))
        #expect(try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "mp4" }.count == 1)
    }

    @Test func commitFailureNeverReportsSuccessOrSchedulesAnotherTransfer() throws {
        let root = try storage(), staged = try stage()
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: staged) }
        let store = DownloadStore(baseDirectory: root)
        let dest = try prepare(store, staged)
        try failManifestWrites(root) {
            #expect(throws: (any Error).self) { try store.finishPreparedVideo(videoID: id, liveSource: staged) }
            let installedBytes = try Data(contentsOf: dest)
            #expect(installedBytes == bytes)
            #expect(store.entry(videoId: id, kind: .video)?.status == .finalizationPending)
            #expect(store.automaticallyResumableEntries.isEmpty)
        }
        #expect(store.reconcileLocalFiles() == 1)
        #expect(store.containsCompleted(videoId: id, kind: .video))
        #expect(DownloadStore(baseDirectory: root).containsCompleted(videoId: id, kind: .video))
    }

    @Test func wrongDestinationFailsClosedAndDoesNotDeleteEitherFile() throws {
        let root = try storage(), staged = try stage()
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: staged) }
        let store = DownloadStore(baseDirectory: root)
        let dest = try prepare(store, staged)
        var other = bytes
        other[127] ^= 1 // Same length, same first and last 64 bytes, different object.
        try other.write(to: dest)
        let reopened = DownloadStore(baseDirectory: root)
        #expect(!reopened.containsCompleted(videoId: id, kind: .video))
        #expect(reopened.automaticallyResumableEntries.isEmpty)
        #expect(try Data(contentsOf: dest) == other)
        #expect(try Data(contentsOf: staged) == bytes)
    }

    @Test func missingAndInvalidManagedPackagesNeverCompleteOrMove() throws {
        let root = try storage()
        defer { try? fm.removeItem(at: root) }
        let store = DownloadStore(baseDirectory: root.appendingPathComponent("downloads"), containerDirectory: root)
        let package = root.appendingPathComponent("Library/owned.movpkg", isDirectory: true)
        #expect(store.begin(video: video, kind: .video))
        try store.rememberManagedVideoDestination(videoID: id, location: package)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        try store.prepareVideoFinalization(videoID: id, validatedSource: package, fileExtension: nil, allocatedBytes: 4096)
        #expect(throws: (any Error).self) { try store.finishPreparedVideo(videoID: id) }
        #expect(fm.fileExists(atPath: package.path))
        let reopened = DownloadStore(baseDirectory: root.appendingPathComponent("downloads"), containerDirectory: root)
        #expect(!reopened.containsCompleted(videoId: id, kind: .video))
        #expect(reopened.automaticallyResumableEntries.isEmpty)
        #expect(fm.fileExists(atPath: package.path))
    }
}
