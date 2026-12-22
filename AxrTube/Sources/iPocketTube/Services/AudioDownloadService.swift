import AVFoundation
import Foundation
import Observation
import iPocketTubeCore
#if canImport(UIKit)
import UIKit
#endif

/// Saves a video's audio track as an offline `.m4a`.
///
/// Direct audio URLs need a PO token for most videos, while the HLS audio
/// rendition does not. The service downloads that rendition's packed-AAC
/// segments, joins them and remuxes the result into an M4A container without
/// re-encoding. Video downloads keep their own queue in `VideoDownloadService`.
@MainActor
@Observable
public final class AudioDownloadService {
    public private(set) var activeVideoIDs: Set<String> = []
    /// Short user-facing outcome for a toast; cleared by the presenter.
    public var lastMessage: String?

    typealias Fetch = @Sendable (String, URL, @escaping @Sendable (Double) -> Void) async throws -> Void
    typealias Export = @Sendable (URL, URL) async throws -> URL
    private let fetch: Fetch
    private let export: Export
    private let store: DownloadStore
    private struct Transfer {
        let id: UUID
        let task: Task<Void, Never>
        #if canImport(UIKit)
        let backgroundLease: BackgroundLease
        #endif
    }
    #if canImport(UIKit)
    @MainActor
    private final class BackgroundLease {
        private var identifier: UIBackgroundTaskIdentifier = .invalid
        func begin(expired: @escaping @MainActor @Sendable () -> Void) {
            identifier = UIApplication.shared.beginBackgroundTask(withName: "AxrTube.AudioDownload") { [weak self] in
                expired()
                self?.end()
            }
        }
        func end() {
            guard identifier != .invalid else { return }
            let old = identifier
            identifier = .invalid
            UIApplication.shared.endBackgroundTask(old)
        }
    }
    #endif
    private var tasks: [String: Transfer] = [:]

    public convenience init(api: InnerTubeAPI, store: DownloadStore = .shared) {
        self.init(store: store, fetch: { id, url, progress in
            try await Self.fetchAudio(videoId: id, api: api, to: url, progress: progress)
        }, export: { source, destination in
            try await Self.remuxToM4A(source: source, destination: destination)
        })
    }

    init(store: DownloadStore, fetch: @escaping Fetch, export: @escaping Export) {
        self.store = store
        self.fetch = fetch
        self.export = export
    }

    /// Await only the operation captured now, never a later save of the same ID.
    func activeTask(for id: String) -> Task<Void, Never>? { tasks[id]?.task }

    public func isDownloading(videoID: String) -> Bool { activeVideoIDs.contains(videoID) }

    private var combatActive = false
    func setCombatMode(_ active: Bool) {
        combatActive = active
        guard active else { return }
        for id in Array(activeVideoIDs) where store.entry(videoId: id, kind: .audio)?.status != .finalizationPending {
            guard cancelTransfer(videoID: id) else { continue }
            store.update(videoId: id, kind: .audio, status: .paused, progress: 0, resumePolicy: .manual)
        }
    }

    public func download(video: Video) {
        guard !combatActive else {
            lastMessage = "Для скачивания выключите боевой режим"
            return
        }
        guard !store.containsCompleted(videoId: video.id, kind: .audio),
              !activeVideoIDs.contains(video.id),
              store.begin(video: video, kind: .audio, reusePartialProgress: false) else {
            if store.containsCompleted(videoId: video.id, kind: .audio) { lastMessage = "Аудио уже сохранено" }
            return
        }
        activeVideoIDs.insert(video.id)
        lastMessage = "Сохраняем аудио…"
        store.update(videoId: video.id, kind: .audio, status: .fetching, progress: 0, resumePolicy: .manual)
        let fetch = fetch, export = export, store = store
        let operation = UUID()
        #if canImport(UIKit)
        let lease = BackgroundLease()
        lease.begin { [weak self] in self?.backgroundTimeExpired(video.id, operation: operation) }
        #endif
        let temporary = store.audioStagingDirectory.appendingPathComponent(operation.uuidString, isDirectory: true)
        let input = temporary.appendingPathComponent("audio.aac")
        let staged = temporary.appendingPathComponent("export.m4a")
        let task = Task { [weak self] in
            var message: String?
            defer {
                try? FileManager.default.removeItem(at: temporary)
                // Every exit, including a deleted row after await, releases only
                // this generation's task, identifier and background assertion.
                self?.finish(video.id, operation: operation, message: message)
                #if canImport(UIKit)
                lease.end() // Also release if the service itself was deallocated.
                #endif
            }
            do {
                try await fetch(video.id, input) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard self?.tasks[video.id]?.id == operation,
                              let entry = store.entry(videoId: video.id, kind: .audio),
                              entry.status == .fetching || entry.status == .downloading else { return }
                        store.update(videoId: video.id, kind: .audio, status: .downloading,
                                     progress: max(entry.progress, progress * 0.95), resumePolicy: .manual)
                    }
                }
                try Task.checkCancellation()
                guard self?.tasks[video.id]?.id == operation else { return }
                store.update(videoId: video.id, kind: .audio, status: .saving, progress: 0.95, resumePolicy: .manual)
                let exported = try await export(input, staged)
                let audioTracks = try await AVURLAsset(url: exported).loadTracks(withMediaType: .audio)
                guard !audioTracks.isEmpty else { throw AudioDownloadError.emptyAudio }
                try Task.checkCancellation()
                guard self?.tasks[video.id]?.id == operation,
                      store.entry(videoId: video.id, kind: .audio) != nil else { return }
                let bytes = Int64(try exported.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                guard bytes > 0 else { throw AudioDownloadError.emptyAudio }
                let destination = store.destinationURL(for: video.id, kind: .audio, fileExtension: exported.pathExtension)
                try store.prepareAudioFinalization(videoId: video.id, destination: destination, fileSizeBytes: bytes)
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: exported)
                } else {
                    try FileManager.default.moveItem(at: exported, to: destination)
                }
                try store.complete(video: video, kind: .audio, fileURL: destination, fileSizeBytes: bytes)
                message = "Аудио сохранено и доступно без интернета"
            } catch {
                guard self?.tasks[video.id]?.id == operation else { return }
                if store.entry(videoId: video.id, kind: .audio)?.status == .finalizationPending {
                    message = "Не удалось завершить сохранение аудио: " + error.localizedDescription
                } else if Task.isCancelled || error is CancellationError {
                    store.remove(videoId: video.id, kind: .audio)
                } else {
                    store.update(videoId: video.id, kind: .audio, status: .failed, progress: 0,
                                 errorMessage: error.localizedDescription, resumePolicy: .manual)
                    message = "Не удалось сохранить аудио"
                }
            }
        }
        #if canImport(UIKit)
        tasks[video.id] = Transfer(id: operation, task: task, backgroundLease: lease)
        #else
        tasks[video.id] = Transfer(id: operation, task: task)
        #endif
    }

    public func cancel(videoID: String) {
        if cancelTransfer(videoID: videoID) { store.remove(videoId: videoID, kind: .audio) }
    }

    @discardableResult
    func cancelTransfer(videoID: String) -> Bool {
        guard let active = release(videoID) else { return false }
        active.task.cancel()
        return true
    }

    #if canImport(UIKit)
    private func backgroundTimeExpired(_ id: String, operation: UUID) {
        guard tasks[id]?.id == operation, let transfer = release(id) else { return }
        transfer.task.cancel()
        store.update(videoId: id, kind: .audio, status: .failed, progress: 0,
                     errorMessage: "Загрузка звука остановилась в фоне. Нажмите «Повторить».", resumePolicy: .manual)
    }
    #endif

    private func finish(_ id: String, operation: UUID, message: String?) {
        guard tasks[id]?.id == operation else { return }
        _ = release(id)
        if let message { lastMessage = message }
    }

    private func release(_ id: String) -> Transfer? {
        guard let transfer = tasks.removeValue(forKey: id) else { return nil }
        activeVideoIDs.remove(id)
        #if canImport(UIKit)
        transfer.backgroundLease.end()
        #endif
        return transfer
    }

    // MARK: - Pipeline (static so it can be exercised without the app store)

    enum AudioDownloadError: LocalizedError {
        case noHLS, noAudioRendition, emptyAudio, unsupportedAudio, exportFailed

        var errorDescription: String? {
            switch self {
            case .noHLS: "YouTube не выдал поток для этого ролика."
            case .noAudioRendition: "В потоке нет отдельной аудиодорожки."
            case .emptyAudio: "Аудиодорожка пуста."
            case .unsupportedAudio: "Этот формат аудиопотока нельзя сохранить отдельным файлом."
            case .exportFailed: "Не удалось упаковать аудио в M4A."
            }
        }
    }

    nonisolated static func fetchAudio(
        videoId: String,
        api: InnerTubeAPI,
        to output: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let info = try await api.fetchStartupPlayerInfo(videoId: videoId)
        guard let master = info.hlsURL else { throw AudioDownloadError.noHLS }
        let masterText = try await text(at: master)
        guard let playlistURL = HLSAudioExtraction.bestAudioPlaylistURL(masterText: masterText, masterURL: master)
        else { throw AudioDownloadError.noAudioRendition }
        let playlist = HLSPlaylistText.mediaPlaylist(try await text(at: playlistURL), base: playlistURL)
        guard playlist.isComplete, playlist.resources.isEmpty else { throw AudioDownloadError.unsupportedAudio }
        let segments = playlist.segments

        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }

        // A small window of parallel requests keeps order while hiding latency.
        let window = 4
        var index = 0
        while index < segments.count {
            try Task.checkCancellation()
            let batch = Array(segments[index ..< min(index + window, segments.count)])
            let parts = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                for (offset, url) in batch.enumerated() {
                    group.addTask { (offset, try await segment(at: url)) }
                }
                var result = [Data](repeating: Data(), count: batch.count)
                for try await (offset, data) in group { result[offset] = data }
                return result
            }
            for part in parts {
                let frames = HLSAudioExtraction.stripID3(part)
                guard HLSAudioExtraction.startsWithCompleteADTSFrame(frames) else { throw AudioDownloadError.unsupportedAudio }
                try handle.write(contentsOf: frames)
            }
            index += batch.count
            progress(Double(index) / Double(segments.count))
        }
    }

    nonisolated static func remuxToM4A(source: URL, destination: URL) async throws -> URL {
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let asset = AVURLAsset(url: source)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw AudioDownloadError.exportFailed
        }
        do {
            try await export.export(to: destination, as: .m4a)
            return destination
        } catch {
            try Task.checkCancellation()
            // Keep the playable ADTS stream rather than losing the download.
            let fallback = destination.deletingPathExtension().appendingPathExtension("aac")
            try? FileManager.default.removeItem(at: fallback)
            try FileManager.default.copyItem(at: source, to: fallback)
            return fallback
        }
    }

    private nonisolated static func text(at url: URL) async throws -> String {
        String(decoding: try await segment(at: url), as: UTF8.self)
    }

    private nonisolated static func segment(at url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(InnerTubeClients.Web.userAgent, forHTTPHeaderField: "User-Agent")
        var lastError: Error = URLError(.unknown)
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let (data, response) = try await TrafficSession.shared.data(for: request, .download)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw URLError(.badServerResponse)
                }
                guard !data.isEmpty else { throw URLError(.zeroByteResource) }
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                try await Task.sleep(for: .milliseconds(400 * (attempt + 1)))
            }
        }
        throw lastError
    }
}
