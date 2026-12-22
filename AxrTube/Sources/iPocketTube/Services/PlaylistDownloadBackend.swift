// Copyright 2020 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// The background file/HLS split and task restoration design are adapted from
// Brave iOS Playlist. AxrTube resolves media through its existing InnerTube
// client because it is a native catalog, not a browser DOM host.

import AVFoundation
import Foundation
import iPocketTubeCore

private let downloadLog = CrashlyticsLogger(category: "PlaylistTransport")

enum PlaylistDownloadError: LocalizedError {
    case noVideoResource
    case storageLimit
    case invalidTemporaryFile
    case unplayableMedia

    var errorDescription: String? {
        switch self {
        case .noVideoResource: "Для этого ролика не найден совместимый видеопоток."
        case .storageLimit: "Видеофайл превышает доступный лимит офлайн-хранилища."
        case .invalidTemporaryFile: "Система не сохранила загруженное видео."
        case .unplayableMedia: "Скачанный файл не воспроизводится как видео."
        }
    }
}

private final class RestoredTaskAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var videoIDs: Set<String> = []

    func insert(_ videoID: String) {
        _ = lock.withLock { videoIDs.insert(videoID) }
    }

    func snapshot() -> Set<String> {
        lock.withLock { videoIDs }
    }
}

final class PlaylistDownloadBackend: NSObject, @unchecked Sendable,
    URLSessionDownloadDelegate, AVAssetDownloadDelegate, PlaylistDownloadTransport {

    typealias Event = PlaylistDownloadEvent

    static let shared = PlaylistDownloadBackend()
    var onEvent: (@Sendable (Event, UInt64) -> Void)? {
        get { lock.withLock { eventHandler } }
        set { lock.withLock { eventHandler = newValue } }
    }

    private let lock = NSRecursiveLock()
    private var eventHandler: (@Sendable (Event, UInt64) -> Void)?
    private var tasksByVideo: [String: URLSessionTask] = [:]
    private var cancelledVideos: Set<String> = []
    private var generations: [String: UInt64] = [:]
    private var playbackPressure = false
    private var hlsLocations: [ObjectIdentifier: URL] = [:]
    private var backgroundCompletionHandlers: [String: () -> Void] = [:]
    private var drainedSessions: Set<String> = []
    private var pendingFinalizations: [String: Int] = [:]
    private let rangeDefaults = UserDefaults.standard

    private func rangeJournal(videoID: String, url: URL) throws -> OfflineRangeJournal? {
        guard !rangeDefaults.bool(forKey: "offline.rangeUnsupported.\(videoID)"),
              let itag = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "itag" })?.value,
              !itag.isEmpty else { return nil }
        let name = videoID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
        let format = itag.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SmartTubeDownloads/.range-pieces", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent(format, isDirectory: true)
        return try OfflineRangeJournal(directory: directory, representation: "\(videoID):\(itag)")
    }

    enum BackgroundSession: String, CaseIterable {
        case file = "com.axrtube.playlist.files"
        case hls = "com.axrtube.playlist.hls"
        case wifiFile = "com.axrtube.playlist.files.wifi"
        case wifiHLS = "com.axrtube.playlist.hls.wifi"

        var isHLS: Bool { self == .hls || self == .wifiHLS }

        func configuration() -> URLSessionConfiguration {
            let config = URLSessionConfiguration.background(withIdentifier: rawValue)
            config.allowsCellularAccess = self != .wifiFile && self != .wifiHLS
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 7 * 24 * 60 * 60
            if !isHLS { config.httpMaximumConnectionsPerHost = 2 }
            return config
        }
    }

    private lazy var fileSession = makeFileSession(.file)
    private lazy var wifiFileSession = makeFileSession(.wifiFile)
    private lazy var hlsSession = makeHLSSession(.hls)
    private lazy var wifiHLSSession = makeHLSSession(.wifiHLS)

    private func makeFileSession(_ session: BackgroundSession) -> URLSession {
        URLSession(configuration: session.configuration(), delegate: self, delegateQueue: nil)
    }

    private func makeHLSSession(_ session: BackgroundSession) -> AVAssetDownloadURLSession {
        AVAssetDownloadURLSession(configuration: session.configuration(), assetDownloadDelegate: self, delegateQueue: nil)
    }

    private func session(for id: BackgroundSession) -> URLSession {
        // The four stable identifiers preserve OS restoration and let new
        // Wi-Fi-only transfers enforce the policy even with the app suspended.
        lock.withLock {
            switch id {
            case .file: fileSession
            case .hls: hlsSession
            case .wifiFile: wifiFileSession
            case .wifiHLS: wifiHLSSession
            }
        }
    }

    @MainActor
    func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard let id = BackgroundSession(rawValue: identifier) else {
            completionHandler()
            return
        }
        lock.withLock { backgroundCompletionHandlers[identifier] = completionHandler }
        _ = session(for: id)
    }

    func startFile(video: Video, url: URL, userAgent: String, wifiOnly: Bool) {
        lock.lock(); defer { lock.unlock() }
        cancelledVideos.remove(video.id)
        generations[video.id, default: 0] &+= 1
        // Kept aligned with Brave Playlist's file downloader. The range header
        // avoids probe-only responses, while the playback session identifier
        // keeps a CDN request internally coherent across redirects.
        var request = PlaylistDownloadPolicy.fileRequest(url: url, userAgent: userAgent, playbackSessionID: UUID().uuidString)
        if let journal = try? rangeJournal(videoID: video.id, url: url) {
            if journal.isComplete {
                publishCompletion(id: video.id, location: journal.dataURL, kind: .file, sessionID: nil)
                return
            }
            request.setValue(journal.rangeHeader, forHTTPHeaderField: "Range")
            if let validator = journal.state.validator {
                request.setValue(validator, forHTTPHeaderField: "If-Range")
            }
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.allowsCellularAccess = !wifiOnly
        let fileSession = wifiOnly ? self.wifiFileSession : self.fileSession
        let task: URLSessionDownloadTask
        if request.value(forHTTPHeaderField: "Range") == "bytes=0-",
           rangeDefaults.string(forKey: "offline.resumeURL.\(video.id)") == url.absoluteString,
           let resumeData = rangeDefaults.data(forKey: "offline.resume.\(video.id)") {
            task = fileSession.downloadTask(withResumeData: resumeData)
        } else {
            task = fileSession.downloadTask(with: request)
        }
        task.taskDescription = PlaylistTaskIdentity(kind: .file, videoID: video.id).taskDescription
        tasksByVideo[video.id] = task
        task.priority = URLSessionTask.lowPriority
        if !holdsTransfers { task.resume() }
    }

    func startHLS(video: Video, url: URL, userAgent: String, wifiOnly: Bool) {
        lock.lock(); defer { lock.unlock() }
        cancelledVideos.remove(video.id)
        generations[video.id, default: 0] &+= 1
        let asset = AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": userAgent]]
        )
        let configuration = AVAssetDownloadConfiguration(asset: asset, title: video.title)
        let hlsSession = wifiOnly ? self.wifiHLSSession : self.hlsSession
        let task = hlsSession.makeAssetDownloadTask(downloadConfiguration: configuration)
        task.taskDescription = PlaylistTaskIdentity(kind: .hls, videoID: video.id).taskDescription
        tasksByVideo[video.id] = task
        task.priority = URLSessionTask.lowPriority
        if !holdsTransfers { task.resume() }
    }

    /// Фоновые сессии система ведёт сама, мимо `TrafficSession`, поэтому политика
    /// спрашивается перед каждым запуском.
    private var holdsTransfers: Bool { playbackPressure || !PlaybackPolicy.current.allows(.download) }

    func setPlaybackPressure(_ pressured: Bool) {
        lock.withLock {
            guard playbackPressure != pressured else { return }
            playbackPressure = pressured
            for task in tasksByVideo.values {
                if pressured, task.state == .running { task.suspend() }
                if !holdsTransfers, task.state == .suspended { task.resume() }
            }
        }
    }

    func cancel(videoID: String) {
        lock.withLock {
            cancelledVideos.insert(videoID)
            generations[videoID, default: 0] &+= 1
            let task = tasksByVideo.removeValue(forKey: videoID)
            task?.cancel()
        }
    }

    func isCurrent(_ videoID: String, generation: UInt64) -> Bool {
        lock.withLock { !cancelledVideos.contains(videoID) && generations[videoID, default: 0] == generation }
    }

    private func emit(_ event: Event) {
        lock.withLock { eventHandler?(event, generations[event.videoID, default: 0]) }
    }

    /// The OS must not suspend a background relaunch before inspection and
    /// manifest commit finish. Every delivered completion acknowledges once.
    private func publishCompletion(id: String, location: URL?, kind: PlaylistTaskIdentity.Kind, sessionID: String?) {
        guard eventHandler != nil else { return }
        if let sessionID { pendingFinalizations[sessionID, default: 0] += 1 }
        emit(.completed(videoID: id, location: location, kind: kind, acknowledge: { [weak self] in
            guard let self, let sessionID else { return }
            let completion = self.lock.withLock {
                let remaining = self.pendingFinalizations[sessionID, default: 1] - 1
                self.pendingFinalizations[sessionID] = remaining > 0 ? remaining : nil
                return self.takeBackgroundCompletion(for: sessionID)
            }
            DispatchQueue.main.async { completion?() }
        }))
    }

    private func takeBackgroundCompletion(for identifier: String) -> (() -> Void)? {
        guard pendingFinalizations[identifier] == nil, drainedSessions.remove(identifier) != nil else { return nil }
        return backgroundCompletionHandlers.removeValue(forKey: identifier)
    }

    private func accepts(_ task: URLSessionTask) -> Bool {
        guard let id = PlaylistTaskIdentity(taskDescription: task.taskDescription)?.videoID,
              !cancelledVideos.contains(id) else { return false }
        return tasksByVideo[id] === task
    }

    func restoreTasks(completion: @escaping @Sendable (Set<String>) -> Void) {
        let group = DispatchGroup()
        let accumulator = RestoredTaskAccumulator()
        let report: @Sendable ([URLSessionTask]) -> Void = { [weak self] tasks in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            for task in tasks where task.state == .running || task.state == .suspended {
                guard let videoID = PlaylistTaskIdentity(taskDescription: task.taskDescription)?.videoID else { continue }
                if self.tasksByVideo[videoID] === task {
                    accumulator.insert(videoID)
                    continue
                }
                guard !self.cancelledVideos.contains(videoID), self.tasksByVideo[videoID] == nil else {
                    task.cancel()
                    continue
                }
                self.tasksByVideo[videoID] = task
                accumulator.insert(videoID)
                self.emit(.restored(videoID: videoID, progress: task.progress.fractionCompleted))
                if task.state == .running, self.holdsTransfers { task.suspend() }
                if task.state == .suspended, !self.holdsTransfers { task.resume() }
            }
        }
        for id in BackgroundSession.allCases {
            group.enter()
            session(for: id).getAllTasks { tasks in
                report(tasks)
                group.leave()
            }
        }
        group.notify(queue: .global(qos: .utility)) {
            completion(accumulator.snapshot())
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        lock.lock(); defer { lock.unlock() }
        guard accepts(downloadTask) else { return }
        guard let videoID = PlaylistTaskIdentity(taskDescription: downloadTask.taskDescription)?.videoID,
              totalBytesExpectedToWrite > 0 else { return }
        if let url = downloadTask.originalRequest?.url,
           let journal = try? rangeJournal(videoID: videoID, url: url) {
            let progress = journal.state.total.map {
                Double(journal.state.committed + totalBytesWritten) / Double(max(1, $0))
            } ?? 0
            emit(.progress(videoID: videoID, progress: min(0.99, progress)))
            return
        }
        emit(.progress(
            videoID: videoID,
            progress: min(0.99, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        ))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock(); defer { lock.unlock() }
        guard accepts(downloadTask) else { return }
        guard let videoID = PlaylistTaskIdentity(taskDescription: downloadTask.taskDescription)?.videoID else { return }
        guard let response = downloadTask.response as? HTTPURLResponse,
              PlaylistDownloadPolicy.acceptsHTTPStatus(response.statusCode) else {
            emit(.failed(
                videoID: videoID,
                source: .file,
                message: PlaylistDownloadPolicy.failureMessage(
                    urlErrorCode: NSURLErrorBadServerResponse,
                    httpStatus: (downloadTask.response as? HTTPURLResponse)?.statusCode
                ),
                errorCode: NSURLErrorBadServerResponse,
                httpStatus: (downloadTask.response as? HTTPURLResponse)?.statusCode
            ))
            return
        }

        if response.statusCode == 206,
           let url = downloadTask.originalRequest?.url,
           let journal = try? rangeJournal(videoID: videoID, url: url),
           downloadTask.originalRequest?.value(forHTTPHeaderField: "Range")?.hasSuffix("-") == false {
            do {
                try journal.commit(piece: location,
                    contentRange: response.value(forHTTPHeaderField: "Content-Range") ?? "",
                    etag: response.value(forHTTPHeaderField: "ETag"))
                emit(.progress(videoID: videoID, progress: min(0.99, journal.progress)))
                if journal.isComplete {
                    publishCompletion(id: videoID, location: journal.dataURL, kind: .file,
                                      sessionID: session.configuration.identifier)
                } else {
                    startFile(video: Video(id: videoID, title: "", channelTitle: ""), url: url,
                        userAgent: downloadTask.originalRequest?.value(forHTTPHeaderField: "User-Agent") ?? InnerTubeClients.Android.userAgent,
                        wifiOnly: !session.configuration.allowsCellularAccess)
                }
            } catch OfflineRangeJournal.Failure.missingValidator {
                // Without a strong validator range recombination is unsafe.
                // Preserve the journal and use the system whole-file fallback.
                rangeDefaults.set(true, forKey: "offline.rangeUnsupported.\(videoID)")
                startFile(video: Video(id: videoID, title: "", channelTitle: ""), url: url,
                    userAgent: downloadTask.originalRequest?.value(forHTTPHeaderField: "User-Agent") ?? InnerTubeClients.Android.userAgent,
                    wifiOnly: !session.configuration.allowsCellularAccess)
            } catch {
                emit(.failed(videoID: videoID, source: .file,
                    message: "Источник изменил содержимое или диапазон файла. Сохранённые куски оставлены для проверки."))
            }
            return
        }

        // A partial response to an open-ended request is not a complete file.
        if response.statusCode == 206 {
            guard let header = response.value(forHTTPHeaderField: "Content-Range"),
                  let range = OfflineRangeJournal.parse(header),
                  range.start == 0, range.end == range.total - 1 else {
                emit(.failed(videoID: videoID, source: .file,
                    message: "Источник вернул неполный файл. Загрузка не отмечена готовой."))
                return
            }
        }

        do {
            let fileExtension = try Self.progressiveFileExtension(
                at: location, source: downloadTask.originalRequest?.url,
                contentType: response.value(forHTTPHeaderField: "Content-Type")
            )
            // Unlike an AVFoundation HLS package, the URLSession file only
            // exists until this delegate method returns. Take ownership now.
            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("axrtube-\(UUID().uuidString).\(fileExtension)")
            try FileManager.default.moveItem(at: location, to: staging)
            publishCompletion(id: videoID, location: staging, kind: .file,
                              sessionID: session.configuration.identifier)
        } catch {
            emit(.failed(videoID: videoID, source: .file, message: error.localizedDescription))
        }
    }

    func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        willDownloadTo location: URL
    ) {
        lock.withLock {
            guard accepts(assetDownloadTask),
                  let id = PlaylistTaskIdentity(taskDescription: assetDownloadTask.taskDescription)?.videoID else { return }
            hlsLocations[ObjectIdentifier(assetDownloadTask)] = location
            emit(.managedDestination(videoID: id, location: location))
        }
    }

    func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didLoad timeRange: CMTimeRange,
        totalTimeRangesLoaded loadedTimeRanges: [NSValue],
        timeRangeExpectedToLoad: CMTimeRange
    ) {
        lock.lock(); defer { lock.unlock() }
        guard accepts(assetDownloadTask) else { return }
        guard let videoID = PlaylistTaskIdentity(taskDescription: assetDownloadTask.taskDescription)?.videoID else { return }
        let expected = timeRangeExpectedToLoad.duration.seconds
        let loaded = loadedTimeRanges.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
        guard expected.isFinite, expected > 0 else { return }
        emit(.progress(videoID: videoID, progress: min(0.99, loaded / expected)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); defer { lock.unlock() }
        // A delayed callback is not authority to delete an AVFoundation package:
        // another generation may have adopted it. Its known path was journaled
        // at assignment; explicit library removal handles the owned package.
        let hlsLocation = task is AVAssetDownloadTask ? hlsLocations.removeValue(forKey: ObjectIdentifier(task)) : nil
        guard accepts(task), let videoID = PlaylistTaskIdentity(taskDescription: task.taskDescription)?.videoID else {
            return
        }
        tasksByVideo.removeValue(forKey: videoID)
        if let error {
            if (error as NSError).code != NSURLErrorCancelled {
                let source = PlaylistTaskIdentity(taskDescription: task.taskDescription)?.kind ?? .file
                let status = (task.response as? HTTPURLResponse)?.statusCode
                if task is URLSessionDownloadTask {
                    let key = "offline.resume.\(videoID)"
                    if status == 401 || status == 403 {
                        rangeDefaults.removeObject(forKey: key)
                    } else if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                        rangeDefaults.set(data, forKey: key)
                        rangeDefaults.set(task.originalRequest?.url?.absoluteString, forKey: "offline.resumeURL.\(videoID)")
                    }
                }
                downloadLog.error(
                    "[playlist] background \(source.rawValue) failed for \(videoID): "
                        + "http=\(status ?? 0) error=\((error as NSError).code)"
                )
                emit(.failed(
                    videoID: videoID,
                    source: source,
                    message: PlaylistDownloadPolicy.failureMessage(
                        urlErrorCode: (error as NSError).code,
                        httpStatus: status
                    ),
                    errorCode: (error as NSError).code,
                    httpStatus: status
                ))
            }
            return
        }
        guard task is AVAssetDownloadTask else {
            rangeDefaults.removeObject(forKey: "offline.resume.\(videoID)")
            return
        }
        publishCompletion(id: videoID, location: hlsLocation, kind: .hls,
                          sessionID: session.configuration.identifier)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        let completion = lock.withLock {
            drainedSessions.insert(identifier)
            return takeBackgroundCompletion(for: identifier)
        }
        DispatchQueue.main.async { completion?() }
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        lock.lock(); defer { lock.unlock() }
        guard accepts(task) else { return }
        guard let id = PlaylistTaskIdentity(taskDescription: task.taskDescription)?.videoID else { return }
        emit(.waiting(videoID: id))
    }

    static func progressiveFileExtension(at location: URL, source: URL?, contentType: String?) throws -> String {
        let signature = try PlaylistMimeTypeDetector.atFileStart(location)
        let content = contentType.map(PlaylistMimeTypeDetector.init(mimeType:))
        guard !signature.isHLS, content?.isHLS != true,
              let fileExtension = signature.fileExtension ?? content?.fileExtension
                  ?? source.flatMap({ PlaylistMimeTypeDetector(url: $0).fileExtension }),
              !["m3u", "m3u8", "movpkg", "pls", "asx", "vtt"].contains(fileExtension) else {
            throw PlaylistDownloadError.unplayableMedia
        }
        return fileExtension
    }

    struct LocalVideo: Sendable {
        let allocatedBytes: Int64
        /// Nil means AVFoundation owns the HLS package at its original URL.
        let fileExtension: String?
    }

    @concurrent
    static func inspectLocalVideo(at source: URL, kind: PlaylistTaskIdentity.Kind) async throws -> LocalVideo {
        guard source.isFileURL else { throw PlaylistDownloadError.invalidTemporaryFile }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let item = try source.resourceValues(forKeys: keys)
        guard item.isSymbolicLink != true else { throw PlaylistDownloadError.invalidTemporaryFile }

        if kind == .hls {
            guard source.pathExtension.lowercased() == "movpkg", item.isDirectory == true,
                  AVURLAsset(url: source).assetCache?.isPlayableOffline == true else {
                throw PlaylistDownloadError.unplayableMedia
            }
            return LocalVideo(allocatedBytes: allocatedSize(at: source), fileExtension: nil)
        }

        guard item.isRegularFile == true, let fileSize = item.fileSize, fileSize > 0 else {
            throw PlaylistDownloadError.invalidTemporaryFile
        }
        let fileExtension = try progressiveFileExtension(at: source, source: source, contentType: nil)
        if ["mp4", "m4v", "mov", "3gp", "3gpp", "3g2", "3gp2"].contains(fileExtension),
           try !Self.hasCompleteISOBoxes(at: source, byteCount: UInt64(fileSize)) {
            throw PlaylistDownloadError.unplayableMedia
        }
        var options: [String: Any] = [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue]
        if fileExtension != source.pathExtension.lowercased() {
            // A completed range journal still has a .part suffix. A MIME hint
            // based on its actual bytes lets us validate it without renaming it.
            guard let mimeType = try PlaylistMimeTypeDetector.atFileStart(source).mimeType else {
                throw PlaylistDownloadError.unplayableMedia
            }
            options[AVURLAssetOverrideMIMETypeKey] = mimeType
        }
        let asset = AVURLAsset(url: source, options: options)
        do {
            let (playable, duration) = try await asset.load(.isPlayable, .duration)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard playable, duration.seconds.isFinite, duration.seconds > 0, !videoTracks.isEmpty else {
                throw PlaylistDownloadError.unplayableMedia
            }
        } catch {
            throw PlaylistDownloadError.unplayableMedia
        }
        return LocalVideo(allocatedBytes: allocatedSize(at: source), fileExtension: fileExtension)
    }

    /// AVFoundation can report `isPlayable` from the metadata of a fast-start
    /// MP4 whose media payload is truncated. Check the declared top-level box
    /// sizes without reading the payload; inspect AV metadata separately.
    private static func hasCompleteISOBoxes(at source: URL, byteCount: UInt64) throws -> Bool {
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        func unsigned(_ bytes: some Sequence<UInt8>) -> UInt64 {
            bytes.reduce(0) { ($0 << 8) | UInt64($1) }
        }
        var offset: UInt64 = 0
        var foundMediaData = false
        for _ in 0..<65_536 {
            if offset == byteCount { return foundMediaData }
            let available = byteCount - offset
            guard available >= 8, let header = try file.read(upToCount: 8), header.count == 8 else { return false }
            var boxSize = unsigned(header.prefix(4))
            var headerSize: UInt64 = 8
            switch boxSize {
            case 0: boxSize = available // This box extends through EOF.
            case 1:
                guard available >= 16, let extended = try file.read(upToCount: 8), extended.count == 8 else { return false }
                boxSize = unsigned(extended)
                headerSize = 16
            default: break
            }
            if header.suffix(4).elementsEqual("uuid".utf8) { headerSize += 16 }
            guard boxSize >= headerSize, boxSize <= available else { return false }
            if header.suffix(4).elementsEqual("mdat".utf8), boxSize > headerSize { foundMediaData = true }
            offset += boxSize
            try file.seek(toOffset: offset)
        }
        // Avoid unbounded I/O for very long fragmented media. AVFoundation
        // still checks format and tracks after this bounded box scan.
        return foundMediaData
    }

    func skipInvalidRangeJournal(videoID: String) {
        lock.withLock { rangeDefaults.set(true, forKey: "offline.rangeUnsupported.\(videoID)") }
    }

    private static func allocatedSize(at url: URL) -> Int64 {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true,
           let bytes = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize {
            return Int64(bytes)
        }
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey]
        ) else { return 0 }
        return enumerator.reduce(into: Int64(0)) { total, value in
            guard let fileURL = value as? URL,
                  let size = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize else { return }
            total += Int64(size)
        }
    }

}
