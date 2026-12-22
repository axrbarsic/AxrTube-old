import AVFoundation
import Foundation

extension DownloadStore {
    public func rememberedManagedVideoURL(_ videoID: String) -> URL? {
        guard let path = entry(videoId: videoID, kind: .video)?.managedHLSPath else { return nil }
        return managedHLSURL(for: path)
    }

    /// Also persist AVFoundation's managed URL when it is first announced. An
    /// interrupted delegate delivery must not lose the package's identity.
    public func rememberManagedVideoDestination(videoID: String, location: URL) throws {
        guard let path = containerPath(of: location), managedHLSURL(for: path) != nil,
              let index = entries.firstIndex(where: { $0.videoId == videoID && $0.kind == .video }),
              entries[index].status.isActive, entries[index].videoFinalization == nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        guard entries[index].managedHLSPath != path else { return }
        var snapshot = entries
        snapshot[index].managedHLSPath = path
        try persist(snapshot)
    }

    /// Write-ahead record after format/playability validation but before taking
    /// the staged file out of its current location. Report no success on error.
    public func prepareVideoFinalization(videoID: String, validatedSource: URL,
                                         fileExtension: String?, allocatedBytes: Int64) throws {
        guard let index = entries.firstIndex(where: { $0.videoId == videoID && $0.kind == .video }),
              entries[index].status.isActive, entries[index].videoFinalization == nil else { throw CocoaError(.fileWriteUnknown) }
        var snapshot = entries
        let final: URL
        if let fileExtension {
            let alreadyInstalled = OfflineVideoFinalization.same(validatedSource.deletingLastPathComponent(), downloadsDirectory)
                && OfflineVideoFinalization.validDestinationName(validatedSource.lastPathComponent, id: videoID)
                && validatedSource.pathExtension.lowercased() == fileExtension.lowercased()
            final = alreadyInstalled ? validatedSource : destinationURL(for: videoID + "-" + UUID().uuidString,
                                                                       fileExtension: fileExtension)
            guard OfflineVideoFinalization.validDestinationName(final.lastPathComponent, id: videoID),
                  OfflineVideoFinalization.same(final.deletingLastPathComponent(), downloadsDirectory)
            else { throw CocoaError(.fileWriteInvalidFileName) }
            snapshot[index].managedHLSPath = nil
        } else {
            guard let path = containerPath(of: validatedSource), let managed = managedHLSURL(for: path),
                  OfflineVideoFinalization.same(managed, validatedSource)
            else { throw CocoaError(.fileWriteInvalidFileName) }
            final = managed
            snapshot[index].managedHLSPath = path
        }
        snapshot[index].videoFinalization = try OfflineVideoFinalization(
            source: validatedSource, root: downloadsDirectory, id: videoID, managed: fileExtension == nil)
        snapshot[index].fileURL = final
        snapshot[index].fileSizeBytes = allocatedBytes
        snapshot[index].status = .finalizationPending
        snapshot[index].errorMessage = nil
        try persist(snapshot)
    }

    /// Idempotent for both process-crash windows. A checked, same-volume
    /// rename never replaces an unrelated file. A package is never moved.
    public func finishPreparedVideo(videoID: String, liveSource: URL? = nil) throws {
        guard let entry = entry(videoId: videoID, kind: .video), let journal = entry.videoFinalization
        else { throw CocoaError(.fileNoSuchFile) }
        let fm = FileManager.default
        let destination: URL
        if let path = entry.managedHLSPath {
            guard journal.witness == nil, let package = managedHLSURL(for: path),
                  fm.fileExists(atPath: package.path),
                  AVURLAsset(url: package).assetCache?.isPlayableOffline == true
            else { throw CocoaError(.fileReadCorruptFile) }
            destination = package
        } else {
            let name = entry.fileURL.lastPathComponent
            guard journal.witness != nil, OfflineVideoFinalization.validDestinationName(name, id: videoID)
            else { throw CocoaError(.fileReadCorruptFile) }
            destination = downloadsDirectory.appendingPathComponent(name)
            if !fm.fileExists(atPath: destination.path) {
                guard let stage = liveSource ?? journal.stagingURL(root: downloadsDirectory, id: videoID),
                      fm.fileExists(atPath: stage.path) else { throw CocoaError(.fileNoSuchFile) }
                guard journal.matches(stage) else { throw CocoaError(.fileReadCorruptFile) }
                try fm.moveItem(at: stage, to: destination)
            }
            guard journal.matches(destination) else { throw CocoaError(.fileReadCorruptFile) }
        }
        try complete(video: entry.video, kind: .video, fileURL: destination, fileSizeBytes: entry.fileSizeBytes)
    }
}
