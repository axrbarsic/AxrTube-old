import AVFoundation
import AudioToolbox
import Foundation
import Observation

/// Shared by single-item deletion and collection clearing. Order matters: the
/// player must release removed media before its files leave the collection.
public enum OfflineRemovalTransaction {
    @MainActor
    public static func perform(
        removingFiles: [URL], playingFile: URL?,
        stopPlayback: () -> Void, cancelDownloads: () -> Void, removeFiles: () -> Void
    ) {
        if let playingFile, playingFile.isFileURL,
           removingFiles.contains(where: { $0.isFileURL && OfflineVideoFinalization.same($0, playingFile) }) {
            stopPlayback()
        }
        cancelDownloads()
        removeFiles()
    }
}

public enum OfflineMediaKind: String, Codable, CaseIterable, Sendable {
    case video
    case audio

    public var fileExtension: String {
        switch self {
        case .video: "mp4"
        case .audio: "m4a"
        }
    }
}

public enum OfflineDownloadStatus: String, Codable, Sendable {
    case queued
    case fetching
    case downloading
    case saving
    case reconnecting
    case waitingForWiFi
    case paused
    case finalizationPending
    case completed
    case failed
    case cancelled

    public var isActive: Bool {
        self == .queued || self == .fetching || self == .downloading || self == .saving
            || self == .reconnecting || self == .waitingForWiFi
    }

    public var isResumable: Bool {
        isActive || self == .paused || self == .finalizationPending
            || self == .failed || self == .cancelled
    }
}

/// Distinguishes an explicit user pause from an interruption that the app must
/// reconcile automatically. The default is intentionally automatic so older
/// manifests created before this field existed do not become permanently stuck.
public enum DownloadResumePolicy: String, Codable, Sendable {
    case automatic
    case manual
}

/// Durable, typed reasons for terminal offline failures whose recovery is not a
/// blind retry. The optional field keeps older manifests source-compatible.
public enum OfflineFailureReason: String, Codable, Sendable {
    /// Compatibility value written by the previous combined age/login classifier.
    /// It is intentionally retryable because the original evidence was ambiguous.
    case signInRequired
    case ageRestricted
    case loginRequired
    case botChallenge
    case regionRestricted
    case unavailable
    case transientNetwork
    case resolverFailure
}

public enum OfflineFailurePresentationPolicy {
    public static func reason(for error: Error) -> OfflineFailureReason? {
        if let apiError = error as? APIError {
            switch apiError {
            case .ageRestricted:
                return .ageRestricted
            case .signInRequired, .notAuthenticated:
                return .loginRequired
            case .ipBlocked:
                return .botChallenge
            case .regionRestricted:
                return .regionRestricted
            case .unavailable:
                return .unavailable
            case .httpError(let status):
                if status == 401 { return .loginRequired }
                if status == 404 { return .unavailable }
                return status == 429 ? .botChallenge : .resolverFailure
            case .decodingError, .invalidURL:
                return .resolverFailure
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return .transientNetwork
        }
        if nsError.domain == AudioSourceResolutionFailure.errorDomain {
            return .resolverFailure
        }
        return inferredReason(from: error.localizedDescription)
    }

    public static func inferredReason(from message: String?) -> OfflineFailureReason? {
        guard let message else { return nil }
        let value = message.lowercased()
        if value.contains("age-restricted or requires sign in") {
            return .signInRequired
        }
        if ["age-restricted", "age restricted", "age verification", "confirm your age"]
            .contains(where: value.contains) {
            return .ageRestricted
        }
        if ["not a bot", "confirm you're not", "your ip", "ip address", "vpn", "proxy"]
            .contains(where: value.contains) {
            return .botChallenge
        }
        if ["not available in your country", "not available in your region", "region restriction"]
            .contains(where: value.contains) {
            return .regionRestricted
        }
        if value.contains("sign in") || value.contains("not authenticated") {
            return .loginRequired
        }
        if value.contains("video is unavailable") || value.contains("video unavailable") {
            return .unavailable
        }
        if value.contains("interrupted") || value.contains("resuming") {
            return .transientNetwork
        }
        return nil
    }

    public static func message(for reason: OfflineFailureReason) -> String {
        switch reason {
        case .signInRequired:
            return "YouTube не подтвердил доступ. Повторите попытку."
        case .ageRestricted:
            return "Нужно подтвердить возраст в YouTube."
        case .loginRequired:
            return "Для ролика нужен вход в YouTube."
        case .botChallenge:
            return "YouTube просит проверить запрос. Повторите попытку."
        case .regionRestricted:
            return "Ролик недоступен в вашем регионе."
        case .unavailable:
            return "Не удалось получить офлайн-поток. Повторите попытку."
        case .transientNetwork:
            return "Сеть временно недоступна. Повторите попытку."
        case .resolverFailure:
            return "Источник аудио временно недоступен."
        }
    }

    public static func allowsManualRetry(for reason: OfflineFailureReason?) -> Bool {
        switch reason {
        case .ageRestricted, .loginRequired, .regionRestricted:
            return false
        case .signInRequired, .botChallenge, .transientNetwork, .resolverFailure, .unavailable, nil:
            return true
        }
    }
}

/// One item in iPocketTube's internal offline collection. The historical type name
/// is retained so existing manifests decode in place, but entries can now contain
/// either video (MP4) or audio (M4A) and persist download lifecycle state.
public struct DownloadedVideo: Codable, Sendable, Identifiable {
    public var id: String { "\(videoId)::\(kind.rawValue)" }
    public let videoId: String
    public let title: String
    public let channelTitle: String
    public let thumbnailURL: URL?
    public let duration: Double
    public internal(set) var fileURL: URL
    /// AVFoundation manages its packages at an app-container location that must not be moved.
    var managedHLSPath: [String]?
    var videoFinalization: OfflineVideoFinalization?
    /// Successful local finalization time. `nil` means no trustworthy evidence.
    public var downloadedAt: Date?
    /// Updated only for a user-selected playback activation, never by progress,
    /// interruption recovery, periodic observers, or background auto-resume.
    public var lastPlayedAt: Date?
    public let kind: OfflineMediaKind
    public var status: OfflineDownloadStatus
    public var progress: Double
    public var fileSizeBytes: Int64
    public var errorMessage: String?
    public var failureReason: OfflineFailureReason?
    public var retryCount: Int
    public var resumePolicy: DownloadResumePolicy

    public init(
        videoId: String,
        title: String,
        channelTitle: String,
        thumbnailURL: URL?,
        duration: Double,
        fileURL: URL,
        downloadedAt: Date?,
        lastPlayedAt: Date? = nil,
        kind: OfflineMediaKind = .video,
        status: OfflineDownloadStatus = .completed,
        progress: Double = 1,
        fileSizeBytes: Int64 = 0,
        errorMessage: String? = nil,
        failureReason: OfflineFailureReason? = nil,
        retryCount: Int = 0,
        resumePolicy: DownloadResumePolicy = .automatic,
        managedHLSPath: [String]? = nil
    ) {
        self.videoId = videoId
        self.title = title
        self.channelTitle = channelTitle
        self.thumbnailURL = thumbnailURL
        self.duration = duration
        self.fileURL = fileURL
        self.managedHLSPath = managedHLSPath
        self.downloadedAt = downloadedAt
        self.lastPlayedAt = lastPlayedAt
        self.kind = kind
        self.status = status
        self.progress = min(max(progress, 0), 1)
        self.fileSizeBytes = fileSizeBytes
        self.errorMessage = errorMessage
        self.failureReason = failureReason
        self.retryCount = retryCount
        self.resumePolicy = resumePolicy
    }

    public var shouldAutomaticallyResume: Bool {
        guard kind == .video, resumePolicy == .automatic, videoFinalization == nil else { return false }
        return status.isActive || status == .paused || status == .finalizationPending
    }

    public var video: Video {
        var value = Video(
            id: videoId,
            title: title,
            channelTitle: channelTitle,
            thumbnailURL: thumbnailURL,
            duration: duration
        )
        value.localFileURL = fileURL
        value.localMediaKind = kind
        return value
    }

    private enum CodingKeys: String, CodingKey {
        case videoId, title, channelTitle, thumbnailURL, duration, fileURL, downloadedAt, lastPlayedAt
        case kind, status, progress, fileSizeBytes, errorMessage, failureReason, retryCount, resumePolicy, managedHLSPath, videoFinalization
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        videoId = try container.decode(String.self, forKey: .videoId)
        title = try container.decode(String.self, forKey: .title)
        channelTitle = try container.decode(String.self, forKey: .channelTitle)
        thumbnailURL = try container.decodeIfPresent(URL.self, forKey: .thumbnailURL)
        duration = try container.decode(Double.self, forKey: .duration)
        fileURL = try container.decode(URL.self, forKey: .fileURL)
        managedHLSPath = try container.decodeIfPresent([String].self, forKey: .managedHLSPath)
        videoFinalization = try container.decodeIfPresent(OfflineVideoFinalization.self, forKey: .videoFinalization)
        downloadedAt = try container.decodeIfPresent(Date.self, forKey: .downloadedAt)
        lastPlayedAt = try container.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        // Defaults migrate the pre-P1 video-only manifest without data loss.
        kind = try container.decodeIfPresent(OfflineMediaKind.self, forKey: .kind) ?? .video
        status = try container.decodeIfPresent(OfflineDownloadStatus.self, forKey: .status) ?? .completed
        progress = try container.decodeIfPresent(Double.self, forKey: .progress) ?? 1
        fileSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .fileSizeBytes) ?? 0
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        failureReason = try container.decodeIfPresent(OfflineFailureReason.self, forKey: .failureReason)
            ?? OfflineFailurePresentationPolicy.inferredReason(from: errorMessage)
        retryCount = try container.decodeIfPresent(Int.self, forKey: .retryCount) ?? 0
        resumePolicy = try container.decodeIfPresent(DownloadResumePolicy.self, forKey: .resumePolicy)
            ?? (status == .cancelled ? .manual : .automatic)
    }
}

/// Persistent internal media collection with duplicate prevention, lifecycle
/// persistence, explicit storage accounting, and atomic manifest writes.
@Observable
@MainActor
public final class DownloadStore {
    public static let shared = DownloadStore()

    public private(set) var entries: [DownloadedVideo] = []
    public private(set) var isHydrated = false
    // Only cold-start candidates from versions that moved files before they
    // journaled them. Never adopt a file from a currently running producer.
    private var legacyInstalledVideos: [String: URL] = [:]
    public func legacyInstalledVideo(_ videoID: String) -> URL? {
        legacyInstalledVideos[videoID]
    }
    let downloadsDirectory: URL
    private let containerDirectory: URL
    private var manifestURL: URL { downloadsDirectory.appendingPathComponent("manifest.json") }

    /// Durable partial media lives beside the manifest rather than in Library/Caches,
    /// because iOS may purge Caches while an item is paused or the app is suspended.
    public var partialDownloadsDirectory: URL {
        downloadsDirectory.appendingPathComponent(".partial", isDirectory: true)
    }

    /// Only audio export scratch space, never resumable media or completed files.
    public var audioStagingDirectory: URL {
        partialDownloadsDirectory.appendingPathComponent(".audio-staging", isDirectory: true)
    }

    public init(baseDirectory: URL? = nil, containerDirectory: URL? = nil) {
        downloadsDirectory = baseDirectory ?? FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            // Legacy on-disk directory retained so existing offline manifests remain addressable.
            .appendingPathComponent("SmartTubeDownloads")
        self.containerDirectory = containerDirectory ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        // No foreground audio operations survive a process restart. Leave legacy
        // sparse caches and anything outside our dedicated scratch root untouched.
        try? FileManager.default.removeItem(at: audioStagingDirectory)
        loadManifest()
        reconcileLocalFiles()
    }

    /// Repair metadata only. Never remove media, start a transfer, or change an
    /// active download. Container UUIDs can change after an install-over.
    @discardableResult
    public func reconcileLocalFiles() -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: downloadsDirectory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        )) ?? []
        var repaired = 0
        for pending in entries where pending.kind == .audio && pending.status == .finalizationPending {
            if let audio = recoveredAudioFinalization(pending) {
                do {
                    try complete(video: pending.video, kind: .audio, fileURL: audio.url, fileSizeBytes: audio.size)
                    repaired += 1
                } catch { /* Leave the durable journal intact until persistence becomes available. */ }
            }
        }
        for pending in entries where pending.videoFinalization != nil {
            do {
                try finishPreparedVideo(videoID: pending.videoId)
                repaired += 1
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadCorruptFile {
                // Preserve unknown files and the journal. Do not restart a network
                // transfer unattended. An explicit retry may start a fresh job.
                if pending.status != .failed, let index = entries.firstIndex(where: { $0.id == pending.id }) {
                    var snapshot = entries
                    snapshot[index].status = .failed
                    snapshot[index].resumePolicy = .manual
                    snapshot[index].errorMessage = "Не удалось подтвердить локальное видео. Повторите загрузку вручную."
                    do { try persist(snapshot); repaired += 1 } catch { /* Durable journal remains authoritative. */ }
                }
            } catch { /* Transient file protection / full disk: leave pending for the next pass. */ }
        }
        for index in entries.indices {
            let entry = entries[index]
            guard entry.videoFinalization == nil, !entry.status.isActive, entry.status != .paused, entry.status != .cancelled else { continue }
            guard entry.status == .completed || entry.errorMessage == Self.missingFileMessage else { continue }
            guard let file = recoveredLocalURL(for: entry, files: files),
                  let size = localMediaSize(at: file, recordedSize: entry.fileSizeBytes) else {
                if entry.status == .completed {
                    Self.markMissing(&entries[index])
                    repaired += 1
                }
                continue
            }
            guard entry.fileURL.resolvingSymlinksInPath() != file.resolvingSymlinksInPath()
                    || entry.status != .completed else { continue }
            restoreCompleted(&entries[index], file: file, byteCount: size)
            repaired += 1
        }
        if repaired > 0 { saveManifest() }
        return repaired
    }

    private func recoveredLocalURL(for entry: DownloadedVideo, files: [URL]) -> URL? {
        if let path = entry.managedHLSPath {
            guard let package = managedHLSURL(for: path),
                  (try? package.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            return package
        }
        // Rebase a known filename into the current container before any search.
        let rebased = downloadsDirectory.appendingPathComponent(entry.fileURL.lastPathComponent)
        if FileManager.default.fileExists(atPath: rebased.path) { return rebased }
        let expected = destinationURL(for: entry.videoId, kind: entry.kind)
        if FileManager.default.fileExists(atPath: expected.path) { return expected }
        guard entry.kind == .video else { return nil }
        let candidates = files.filter { url in
            guard url.pathExtension == "mp4",
                  let name = url.deletingPathExtension().lastPathComponent.removingPercentEncoding,
                  name.hasPrefix(entry.videoId + "-"),
                  UUID(uuidString: String(name.dropFirst(entry.videoId.count + 1))) != nil,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 12,
                  let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            // Finalized ISO media only. Partial files and unrelated names are
            // not recovery candidates; ambiguity never chooses the newest file.
            guard let header = try? handle.read(upToCount: 12), header.count >= 8 else { return false }
            return String(data: header[4..<8], encoding: .ascii) == "ftyp"
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    func containerPath(of file: URL) -> [String]? {
        guard file.isFileURL else { return nil }
        let root = containerDirectory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let path = file.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard path.count > root.count, path.starts(with: root) else { return nil }
        return Array(path.dropFirst(root.count))
    }

    func managedHLSURL(for path: [String]) -> URL? {
        guard !path.isEmpty, path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }) else { return nil }
        let url = path.reduce(containerDirectory) { $0.appendingPathComponent($1) }
        guard url.pathExtension.lowercased() == "movpkg", containerPath(of: url) == path else { return nil }
        return url
    }

    private func localMediaSize(at file: URL, recordedSize: Int64) -> Int64? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isSymbolicLink != true else { return nil }
        if values.isDirectory == true, file.pathExtension.lowercased() == "movpkg" {
            if recordedSize > 0 { return recordedSize }
            let bytes = allocatedBytes(in: file)
            return bytes > 0 ? bytes : nil
        }
        guard values.isRegularFile == true, let size = values.fileSize, size > 0 else { return nil }
        return Int64(size)
    }

    public func destinationURL(
        for videoId: String,
        kind: OfflineMediaKind = .video,
        fileExtension: String? = nil
    ) -> URL {
        let encoded = videoId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? videoId
        let resolvedExtension = fileExtension?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ".", with: "")
        let safeExtension = resolvedExtension.flatMap { $0.isEmpty ? nil : $0 } ?? kind.fileExtension
        return downloadsDirectory.appendingPathComponent("\(encoded).\(safeExtension)")
    }

    public var completedSizeBytes: Int64 {
        entries.reduce(into: 0) { total, entry in
            guard entry.status == .completed else { return }
            if entry.fileSizeBytes > 0 {
                total += entry.fileSizeBytes
            } else if let bytes = try? entry.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(bytes)
            }
        }
    }

    /// Actual bytes owned by unfinished sparse caches. This is derived from the
    /// atomically persisted verified range maps, never from a volatile UI value
    /// or the sparse file's logical length.
    public var partialSizeBytes: Int64 {
        partialSnapshots().reduce(0) { $0 + $1.allocatedBytes }
            + allocatedBytes(in: rangePiecesDirectory) + allocatedBytes(in: audioStagingDirectory)
    }

    private var rangePiecesDirectory: URL { downloadsDirectory.appendingPathComponent(".range-pieces", isDirectory: true) }
    private func allocatedBytes(in directory: URL) -> Int64 {
        guard let files = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.fileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
        return files.reduce(Int64(0)) { sum, item in
            guard let url = item as? URL,
                  let values = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return sum }
            return sum + Int64(values.fileAllocatedSize ?? 0)
        }
    }
    private func removeRangePieces(videoId: String) {
        let name = videoId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? videoId
        try? FileManager.default.removeItem(at: rangePiecesDirectory.appendingPathComponent(name, isDirectory: true))
        UserDefaults.standard.removeObject(forKey: "offline.resume.\(videoId)")
    }

    /// Storage UI and the storage cap must include both final assets and durable
    /// partial/in-flight caches. A failed export can therefore never look like 0 KB.
    public var totalSizeBytes: Int64 { completedSizeBytes + partialSizeBytes }

    public func entry(videoId: String, kind: OfflineMediaKind) -> DownloadedVideo? {
        entries.first { $0.videoId == videoId && $0.kind == kind }
    }

    public func containsCompleted(videoId: String, kind: OfflineMediaKind) -> Bool {
        entry(videoId: videoId, kind: kind)?.status == .completed
    }

    @discardableResult
    public func begin(video: Video, kind: OfflineMediaKind, reusePartialProgress: Bool = true) -> Bool {
        if entry(videoId: video.id, kind: kind)?.videoFinalization != nil {
            _ = reconcileLocalFiles()
        }
        if let index = entries.firstIndex(where: { $0.videoId == video.id && $0.kind == kind }) {
            if entries[index].videoFinalization != nil {
                guard entries[index].status == .failed else { return false }
                entries[index].videoFinalization = nil
                entries[index].managedHLSPath = nil
                entries[index].fileURL = destinationURL(for: video.id, kind: kind)
                entries[index].progress = 0
                entries[index].fileSizeBytes = 0
            }
            if entries[index].status == .completed || entries[index].status.isActive {
                return false
            }
            // A retry/relaunch continues the same logical item and preserves its
            // verified sparse progress. Fresh stream URLs are resolved by the caller.
            entries[index].status = .queued
            entries[index].errorMessage = nil
            entries[index].failureReason = nil
            entries[index].retryCount += 1
            entries[index].resumePolicy = .automatic
            if kind == .audio, reusePartialProgress, let partial = bestPartialSnapshot(videoID: video.id) {
                entries[index].fileSizeBytes = partial.verifiedBytes
                entries[index].progress = partial.progress
            } else if kind == .audio {
                entries[index].fileSizeBytes = 0
                entries[index].progress = 0
            }
            saveManifest()
            return true
        }
        entries.append(DownloadedVideo(
            videoId: video.id,
            title: video.title,
            channelTitle: video.channelTitle,
            thumbnailURL: video.thumbnailURL,
            duration: video.duration ?? 0,
            fileURL: destinationURL(for: video.id, kind: kind),
            downloadedAt: nil,
            kind: kind,
            status: .queued,
            progress: 0
        ))
        saveManifest()
        return true
    }

    /// A user playback command atomically takes ownership from foreground
    /// reconciliation without deleting verified sparse ranges. Unlike `begin`,
    /// this succeeds for an active persisted job so the first tap after launch
    /// cannot become a no-op while a supervisor is resolving fresh metadata.
    @discardableResult
    public func claimForPlayback(video: Video, kind: OfflineMediaKind) -> Bool {
        if let index = entries.firstIndex(where: { $0.videoId == video.id && $0.kind == kind }) {
            guard entries[index].status != .completed, entries[index].videoFinalization == nil else { return false }
            entries[index].status = .queued
            entries[index].errorMessage = nil
            entries[index].failureReason = nil
            entries[index].resumePolicy = .automatic
            if kind == .audio, let partial = bestPartialSnapshot(videoID: video.id) {
                entries[index].fileSizeBytes = max(entries[index].fileSizeBytes, partial.verifiedBytes)
                entries[index].progress = max(entries[index].progress, partial.progress)
            }
            saveManifest()
            return true
        }
        return begin(video: video, kind: kind)
    }

    public func update(
        videoId: String,
        kind: OfflineMediaKind,
        status: OfflineDownloadStatus,
        progress: Double,
        errorMessage: String? = nil,
        failureReason: OfflineFailureReason? = nil,
        retryCount: Int? = nil,
        fileSizeBytes: Int64? = nil,
        resumePolicy: DownloadResumePolicy? = nil
    ) {
        guard let index = entries.firstIndex(where: {
            $0.videoId == videoId && $0.kind == kind
        }) else { return }
        guard entries[index].videoFinalization == nil else { return }
        entries[index].status = status
        // Verified download progress is monotonic for one representation. Resetting
        // happens only in begin() after proving that no compatible range map exists.
        entries[index].progress = max(entries[index].progress, min(max(progress, 0), 1))
        entries[index].errorMessage = errorMessage
        entries[index].failureReason = failureReason
        if let retryCount { entries[index].retryCount = retryCount }
        if let fileSizeBytes {
            entries[index].fileSizeBytes = max(entries[index].fileSizeBytes, fileSizeBytes)
        }
        if let resumePolicy { entries[index].resumePolicy = resumePolicy }
        saveManifest()
    }

    public func markUserPaused(videoId: String, kind: OfflineMediaKind) {
        guard let entry = entry(videoId: videoId, kind: kind) else { return }
        update(
            videoId: videoId,
            kind: kind,
            status: .paused,
            progress: entry.progress,
            errorMessage: "Download paused by you.",
            resumePolicy: .manual
        )
    }

    public func markAutomaticRecoveryPending(videoId: String, kind: OfflineMediaKind) {
        guard let entry = entry(videoId: videoId, kind: kind), entry.status != .completed else { return }
        update(
            videoId: videoId,
            kind: kind,
            status: .reconnecting,
            progress: entry.progress,
            errorMessage: "Resuming automatically…",
            resumePolicy: .automatic
        )
    }

    public var automaticallyResumableEntries: [DownloadedVideo] {
        entries.filter(\.shouldAutomaticallyResume)
    }

    /// Journal the already validated export before its atomic install. A restart
    /// can then distinguish an installed .aac fallback from an unfinished job.
    public func prepareAudioFinalization(videoId: String, destination: URL, fileSizeBytes: Int64) throws {
        guard let index = entries.firstIndex(where: { $0.videoId == videoId && $0.kind == .audio }),
              entries[index].status == .saving, fileSizeBytes > 0,
              audioDestinations(videoId).contains(where: { $0.standardizedFileURL == destination.standardizedFileURL }) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let previous = entries[index]
        entries[index].fileURL = destination
        entries[index].status = .finalizationPending
        entries[index].fileSizeBytes = fileSizeBytes
        do { try writeManifest() } catch {
            entries[index] = previous
            throw error
        }
    }

    public func complete(
        video: Video,
        kind: OfflineMediaKind,
        fileURL: URL,
        fileSizeBytes: Int64
    ) throws {
        let existing = entry(videoId: video.id, kind: kind)
        let completionDate = existing?.status == .completed
            ? existing?.downloadedAt
            : Date()
        var snapshot = entries.filter { $0.videoId != video.id || $0.kind != kind }
        let managedPath = kind == .video && fileURL.pathExtension.lowercased() == "movpkg"
            && fileURL.deletingLastPathComponent().resolvingSymlinksInPath() != downloadsDirectory.resolvingSymlinksInPath()
            ? containerPath(of: fileURL) : nil
        snapshot.append(DownloadedVideo(
            videoId: video.id,
            title: video.title,
            channelTitle: video.channelTitle,
            thumbnailURL: video.thumbnailURL,
            duration: video.duration ?? 0,
            fileURL: fileURL,
            downloadedAt: completionDate,
            lastPlayedAt: existing?.lastPlayedAt,
            kind: kind,
            status: .completed,
            progress: 1,
            fileSizeBytes: fileSizeBytes,
            managedHLSPath: managedPath
        ))
        try persist(snapshot)
        if kind == .video { legacyInstalledVideos.removeValue(forKey: video.id) }
    }

    public func markPlaybackActivated(
        videoId: String,
        kind: OfflineMediaKind,
        at date: Date = Date()
    ) {
        guard let index = entries.firstIndex(where: {
            $0.videoId == videoId && $0.kind == kind
        }) else { return }
        entries[index].lastPlayedAt = date
        saveManifest()
    }

    /// Backward-compatible completed-video registration.
    public func add(_ entry: DownloadedVideo) {
        entries.removeAll { $0.videoId == entry.videoId && $0.kind == entry.kind }
        entries.append(entry)
        saveManifest()
    }

    public func canStore(additionalBytes: Int64, limitBytes: Int64) -> Bool {
        limitBytes > 0 && totalSizeBytes + max(0, additionalBytes) <= limitBytes
    }

    public func remove(videoId: String, kind: OfflineMediaKind) {
        if kind == .video {
            legacyInstalledVideos.removeValue(forKey: videoId)
            removeRangePieces(videoId: videoId)
        }
        if let entry = entry(videoId: videoId, kind: kind) {
            removeMedia(for: entry)
        }
        entries.removeAll { $0.videoId == videoId && $0.kind == kind }
        removePartialArtifacts(videoId: videoId, kind: kind)
        saveManifest()
    }

    /// Historical API removes every representation of the video.
    public func remove(videoId: String) {
        legacyInstalledVideos.removeValue(forKey: videoId)
        removeRangePieces(videoId: videoId)
        for entry in entries where entry.videoId == videoId {
            removeMedia(for: entry)
        }
        entries.removeAll { $0.videoId == videoId }
        for kind in OfflineMediaKind.allCases {
            removePartialArtifacts(videoId: videoId, kind: kind)
        }
        saveManifest()
    }

    public func clearAll() {
        legacyInstalledVideos.removeAll()
        for entry in entries {
            if entry.kind == .video { removeRangePieces(videoId: entry.videoId) }
            removeMedia(for: entry)
            removePartialArtifacts(videoId: entry.videoId, kind: entry.kind)
        }
        entries.removeAll()
        saveManifest()
    }

    private func removeMedia(for entry: DownloadedVideo) {
        if let path = entry.managedHLSPath {
            // Recheck containment at deletion time; a stale/purged package is
            // not permission to follow a replaced parent outside the container.
            guard let safeURL = managedHLSURL(for: path) else { return }
            try? FileManager.default.removeItem(at: safeURL)
        } else {
            let url = entry.fileURL
            if let journal = entry.videoFinalization, !journal.matches(url) { return }
            let name = url.lastPathComponent
            let expected = destinationURL(for: entry.videoId, kind: entry.kind)
            let allowedName = entry.kind == .audio
                ? audioDestinations(entry.videoId).contains { $0.lastPathComponent == name }
                : (name == expected.lastPathComponent || OfflineVideoFinalization.validDestinationName(name, id: entry.videoId))
            guard url.isFileURL, allowedName, OfflineVideoFinalization.same(url.deletingLastPathComponent(), downloadsDirectory),
                  (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func loadManifest() {
        defer { isHydrated = true }
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([DownloadedVideo].self, from: data) else {
            return
        }
        let fileManager = FileManager.default
        let localFiles = (try? fileManager.contentsOfDirectory(
            at: downloadsDirectory, includingPropertiesForKeys: nil
        )) ?? []
        entries = decoded.map { stored in
            if stored.videoFinalization != nil { return stored }
            let expectedURL = destinationURL(for: stored.videoId, kind: stored.kind)
            let actualURL = recoveredLocalURL(for: stored, files: localFiles)
            var restored = stored
            let knownAudioURL = stored.kind == .audio
                ? audioDestinations(stored.videoId).first(where: { $0.lastPathComponent == stored.fileURL.lastPathComponent }) : nil
            restored.fileURL = actualURL ?? knownAudioURL ?? expectedURL
            restored.progress = min(max(stored.progress, 0), 1)
            if stored.kind == .video, stored.status.isActive, let path = stored.managedHLSPath,
               let package = managedHLSURL(for: path), AVURLAsset(url: package).assetCache?.isPlayableOffline == true,
               let journal = try? OfflineVideoFinalization(source: package, root: downloadsDirectory, id: stored.videoId, managed: true) {
                restored.status = .finalizationPending
                restored.fileURL = package
                restored.videoFinalization = journal
                restored.fileSizeBytes = allocatedBytes(in: package)
            } else if let finalAudio = recoveredAudioFinalization(stored) {
                restoreCompleted(&restored, file: finalAudio.url, byteCount: finalAudio.size)
            } else if restored.kind == .audio && (restored.status.isActive || restored.status == .finalizationPending) {
                // The foreground audio producer no longer exists. A queued or
                // reconnecting row would be unclaimable by both retry and restore.
                restored.status = .failed
                restored.progress = 0
                restored.fileSizeBytes = 0
                restored.errorMessage = "Загрузка звука прервана. Нажмите «Повторить»."
                restored.failureReason = nil
                restored.resumePolicy = .manual
            } else if restored.status.isActive {
                if stored.kind == .video, stored.managedHLSPath == nil, let candidate = actualURL,
                   OfflineVideoFinalization.validDestinationName(candidate.lastPathComponent, id: stored.videoId),
                   localFiles.filter({ OfflineVideoFinalization.validDestinationName($0.lastPathComponent, id: stored.videoId) }).count == 1 {
                    legacyInstalledVideos[stored.videoId] = candidate
                }
                restored.status = .reconnecting
                restored.errorMessage = "Resuming automatically…"
                restored.resumePolicy = .automatic
            } else if restored.status == .paused, restored.resumePolicy == .automatic {
                if restored.kind == .audio {
                    restored.resumePolicy = .manual
                } else {
                    restored.status = .reconnecting
                    restored.errorMessage = "Resuming automatically…"
                }
            } else if restored.status == .completed {
                if let file = actualURL, let size = localMediaSize(at: file, recordedSize: stored.fileSizeBytes) {
                    restoreCompleted(&restored, file: file, byteCount: size)
                } else {
                    Self.markMissing(&restored)
                }
            } else if let file = actualURL,
                      (restored.errorMessage == Self.missingFileMessage
                        || (restored.kind == .video && restored.status == .finalizationPending
                            && file.standardizedFileURL == expectedURL.standardizedFileURL)),
                      let size = localMediaSize(at: file, recordedSize: stored.fileSizeBytes) {
                restoreCompleted(&restored, file: file, byteCount: size)
            }
            return restored
        }
        for completed in entries where completed.status == .completed {
            removePartialArtifacts(videoId: completed.videoId, kind: completed.kind)
        }
        reconcilePartialProgress()
        saveManifest()
    }

    private static let missingFileMessage = "Offline file is missing. Tap Retry."

    private static func markMissing(_ entry: inout DownloadedVideo) {
        entry.status = .failed
        entry.progress = 0
        entry.fileSizeBytes = 0
        entry.errorMessage = missingFileMessage
        entry.failureReason = nil
        entry.resumePolicy = .manual
    }

    private func restoreCompleted(_ entry: inout DownloadedVideo, file: URL, byteCount: Int64) {
        entry.fileURL = file
        entry.status = .completed
        entry.progress = 1
        entry.fileSizeBytes = byteCount
        entry.errorMessage = nil
        entry.failureReason = nil
        entry.resumePolicy = .automatic
        entry.downloadedAt = entry.downloadedAt ?? inferredFinalizationDate(for: file, status: .completed, fileExists: true)
    }

    private func audioDestinations(_ videoID: String) -> [URL] {
        [destinationURL(for: videoID, kind: .audio), destinationURL(for: videoID, kind: .audio, fileExtension: "aac")]
    }

    private func recoveredAudioFinalization(_ entry: DownloadedVideo) -> (url: URL, size: Int64)? {
        guard entry.kind == .audio, entry.status == .saving || entry.status == .finalizationPending else { return nil }
        let destinations = audioDestinations(entry.videoId)
        if entry.status == .finalizationPending {
            // Current exports are checked before journaling. A mismatch is not an
            // installed result and must not be mistaken for a completed audio file.
            guard let url = destinations.first(where: { $0.lastPathComponent == entry.fileURL.lastPathComponent }),
                  let size = localMediaSize(at: url, recordedSize: 0), size == entry.fileSizeBytes,
                  hasAudioPackets(at: url) else { return nil }
            return (url, size)
        }
        // Migration from the old atomic installer, which had no finalization
        // record. Accept only one canonical path with a recognizable audio file.
        let found = destinations.compactMap { file -> (URL, Int64)? in
            guard let size = localMediaSize(at: file, recordedSize: 0), hasAudioPackets(at: file) else { return nil }
            return (file, size)
        }
        return found.count == 1 ? found[0] : nil
    }

    private func hasAudioPackets(at file: URL) -> Bool {
        var handle: AudioFileID?
        guard AudioFileOpenURL(file as CFURL, .readPermission, 0, &handle) == noErr, let handle else { return false }
        defer { AudioFileClose(handle) }
        var packets: UInt64 = 0
        var length = UInt32(MemoryLayout<UInt64>.size)
        return AudioFileGetProperty(handle, kAudioFilePropertyAudioDataPacketCount, &length, &packets) == noErr && packets > 0
    }

    private func inferredFinalizationDate(
        for fileURL: URL,
        status: OfflineDownloadStatus,
        fileExists: Bool
    ) -> Date? {
        guard status == .completed, fileExists,
              let values = try? fileURL.resourceValues(forKeys: [
                .creationDateKey,
                .contentModificationDateKey,
              ]) else { return nil }
        let candidate = values.creationDate ?? values.contentModificationDate
        guard let candidate,
              candidate.timeIntervalSince1970 > 978_307_200,
              candidate <= Date().addingTimeInterval(300) else { return nil }
        return candidate
    }

    private struct PartialSnapshot {
        let videoID: String
        let profile: String
        let verifiedBytes: Int64
        let expectedBytes: Int64
        let allocatedBytes: Int64

        var progress: Double {
            guard expectedBytes > 0 else { return 0 }
            return min(1, max(0, Double(verifiedBytes) / Double(expectedBytes)))
        }
    }

    private func partialSnapshots() -> [PartialSnapshot] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: partialDownloadsDirectory,
            includingPropertiesForKeys: nil
        ) else { return [] }
        return files.compactMap { file in
            guard file.lastPathComponent.hasSuffix(".ranges.json"),
                  let data = try? Data(contentsOf: file),
                  let manifest = try? JSONDecoder().decode(SparseCacheManifest.self, from: data),
                  manifest.version == SparseCacheManifest.currentVersion,
                  let expected = manifest.fingerprint.contentLength,
                  expected > 0 else { return nil }
            let verified = min(expected, manifest.index.cachedByteCount)
            let name = file.lastPathComponent
            let cacheName = String(name.dropLast(".ranges.json".count)) + ".part"
            let cacheURL = file.deletingLastPathComponent().appendingPathComponent(cacheName)
            let values = try? cacheURL.resourceValues(forKeys: [
                .fileAllocatedSizeKey,
                .totalFileAllocatedSizeKey,
            ])
            let allocated = Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
            return PartialSnapshot(
                videoID: manifest.fingerprint.videoID,
                profile: manifest.fingerprint.profile,
                verifiedBytes: verified,
                expectedBytes: expected,
                allocatedBytes: allocated > 0 ? allocated : verified
            )
        }
    }

    private func bestPartialSnapshot(videoID: String) -> PartialSnapshot? {
        partialSnapshots()
            .filter { $0.videoID == videoID }
            .max { lhs, rhs in lhs.verifiedBytes < rhs.verifiedBytes }
    }

    private func reconcilePartialProgress() {
        let snapshots = Dictionary(grouping: partialSnapshots(), by: \PartialSnapshot.videoID)
        for index in entries.indices where entries[index].kind == .audio && entries[index].status != .completed {
            guard let best = snapshots[entries[index].videoId]?.max(by: {
                $0.verifiedBytes < $1.verifiedBytes
            }) else { continue }
            entries[index].fileSizeBytes = best.verifiedBytes
            entries[index].progress = max(entries[index].progress, best.progress)
        }
    }

    private func saveManifest() {
        try? writeManifest()
    }

    private func writeManifest(_ snapshot: [DownloadedVideo]? = nil) throws {
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot ?? entries).write(to: manifestURL, options: .atomic)
    }

    func persist(_ snapshot: [DownloadedVideo]) throws {
        try writeManifest(snapshot)
        entries = snapshot
    }

    private func removePartialArtifacts(videoId: String, kind: OfflineMediaKind) {
        let safeID = videoId.replacingOccurrences(of: "/", with: "_")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: partialDownloadsDirectory,
            includingPropertiesForKeys: nil
        ) else { return }
        let prefix = "\(safeID)-\(kind.rawValue)-"
        for file in files where file.lastPathComponent.hasPrefix(prefix) && file.lastPathComponent.hasSuffix(".ranges.json") {
            guard let properties = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  properties.isRegularFile == true, properties.isSymbolicLink != true,
                  let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(SparseCacheManifest.self, from: data),
                  record.version == SparseCacheManifest.currentVersion, record.fingerprint.videoID == videoId else { continue }
            let name = String(file.lastPathComponent.dropLast(".ranges.json".count)) + ".part"
            let part = partialDownloadsDirectory.appendingPathComponent(name)
            if let properties = try? part.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
               properties.isRegularFile == true, properties.isSymbolicLink != true {
                try? FileManager.default.removeItem(at: part)
            }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
