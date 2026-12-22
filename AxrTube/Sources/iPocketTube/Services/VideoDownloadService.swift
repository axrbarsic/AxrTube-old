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
import Observation
import Network
import OSLog
import iPocketTubeCore
#if canImport(UIKit)
import UIKit
#endif

/// One owner for durable requests. Presentation state never advances the queue.
@MainActor
@Observable
public final class VideoDownloadService {
    private struct Request {
        let token = UUID()
        let video: Video
        let storageLimitMB: Int
        let isAutomatic: Bool
        var retryAttempt = 0
        var usesRefreshedFile = false
        var limitBytes: Int64 { Int64(max(256, storageLimitMB)) * 1_024 * 1_024 }
    }

    public enum DownloadState: Equatable {
        case idle, fetching, downloading(progress: Double), saving, done, failed(String)
        public var isActive: Bool {
            switch self {
            case .fetching, .downloading, .saving: true
            default: false
            }
        }
    }

    public private(set) var state: DownloadState = .idle
    public private(set) var lastCompletedKind: OfflineMediaKind?
    public private(set) var lastSavedToPhotos = false
    public private(set) var lastWasAutomatic = false
    public private(set) var playbackIsRunning = false
    public var activeVideoID: String? { currentRequest?.video.id }
    public var activeProgress: Double? {
        if case let .downloading(progress) = state { return progress }
        return nil
    }

    private let store: DownloadStore
    private let backend: any PlaylistDownloadTransport
    private let resolveSource: OfflineSourceResolver
    private let restoredStorageLimitMB: @MainActor () -> Int
    private let wifiOnly: @MainActor () -> Bool
    private var currentRequest: Request?
    private var pendingRequests: [Request] = []
    private var restoredVideoIDs: Set<String> = []
    private var isRestoring = false
    private var resolverTask: Task<Void, Never>?
    private var deferredRequests: [String: Request] = [:]
    private var retryTasks: [String: Task<Void, Never>] = [:]
    private var networkAvailable = true
    private var networkMonitor: NWPathMonitor?
    private var foregroundObserver: NSObjectProtocol?
    private var maintenanceTask: Task<Void, Never>?
    private var playbackObservation: NSKeyValueObservation?
    private weak var observedPlayer: AVPlayer?
    private var playbackPreparing = false
    private var playbackHasStarted = false
    private var pressureEpisodeActive = false
    private var pressureReleaseTask: Task<Void, Never>?
    private let playbackGracePeriod: Duration

    public convenience init(api: InnerTubeAPI = InnerTubeAPI(), settingsStore: SettingsStore? = nil) {
        let settings = settingsStore ?? SettingsStore()
        self.init(store: .shared, backend: PlaylistDownloadBackend.shared,
                  resolver: Self.nativeResolver(api: api), observeSystem: true,
                  restoredStorageLimitMB: { settings.settings.offlineStorageLimitMB },
                  combatMode: settings.settings.combatMode, wifiOnly: { settings.settings.downloadsWiFiOnly })
    }

    /// Internal injection point exercises the production coordinator, not a copy
    /// of its policy. Native sessions and API requests remain production defaults.
    init(store: DownloadStore, backend: any PlaylistDownloadTransport,
         resolver: @escaping OfflineSourceResolver, observeSystem: Bool = false,
         playbackGracePeriod: Duration = .seconds(3),
         restoredStorageLimitMB: @escaping @MainActor () -> Int = { 4_096 },
         combatMode: Bool = false, wifiOnly: @escaping @MainActor () -> Bool = { false }) {
        self.store = store
        self.backend = backend
        self.resolveSource = resolver
        self.playbackGracePeriod = playbackGracePeriod
        self.restoredStorageLimitMB = restoredStorageLimitMB
        self.wifiOnly = wifiOnly
        backend.onEvent = { [weak self] event, generation in
            Task { @MainActor [weak self] in
                defer {
                    if case .completed(_, _, _, let acknowledge) = event { acknowledge() }
                }
                await self?.handle(event, generation: generation)
            }
        }
        setCombatMode(combatMode)
        restoreTransfers()
        if observeSystem { observeLifecycle() }
    }

    private static func nativeResolver(api: InnerTubeAPI) -> OfflineSourceResolver {
        { video, strategy in
            if case .preferred = strategy {
                do {
                    let info = try await api.fetchPlayerInfoForDownload(videoId: video.id)
                    try Task.checkCancellation()
                    if let media = PlaylistDownloadPolicy.source(
                        hlsURL: info.hlsURL, muxedFileURL: info.bestMuxedDownloadURL
                    ) { return ResolvedOfflineSource(media: media, userAgent: InnerTubeClients.iOS.userAgent) }
                } catch is CancellationError { throw CancellationError() }
                catch { /* A different native client may have a valid media source. */ }
            }
            let info = try await api.fetchPlayerInfoAndroid(videoId: video.id)
            try Task.checkCancellation()
            let media: PlaylistMediaSource?
            switch strategy {
            case .preferred:
                media = PlaylistDownloadPolicy.source(hlsURL: info.hlsURL, muxedFileURL: info.bestMuxedDownloadURL)
            case .refreshedFile:
                media = info.bestMuxedDownloadURL.map(PlaylistMediaSource.file)
            }
            guard let media else { throw PlaylistDownloadError.noVideoResource }
            return ResolvedOfflineSource(media: media, userAgent: InnerTubeClients.Android.userAgent)
        }
    }

    public static func handleBackgroundEvents(
        identifier: String, completionHandler: @escaping () -> Void
    ) {
        PlaylistDownloadBackend.shared.handleBackgroundEvents(identifier: identifier, completionHandler: completionHandler)
    }

    public func download(video: Video, kind: OfflineMediaKind = .video,
                         saveVideoToPhotos: Bool = false, storageLimitMB: Int = 4_096,
                         isAutomatic: Bool = false, preferLowBandwidthAudio: Bool = false) {
        guard kind == .video else { return }
        guard !store.containsCompleted(videoId: video.id, kind: .video) else { return }
        guard currentRequest?.video.id != video.id,
              !pendingRequests.contains(where: { $0.video.id == video.id }),
              deferredRequests[video.id] == nil,
              !restoredVideoIDs.contains(video.id) else { return }
        // Persist BEFORE capacity checks or suspension. An accepted request must
        // remain visible even when the transport cannot start.
        _ = store.begin(video: video, kind: .video)
        guard store.entry(videoId: video.id, kind: .video)?.shouldAutomaticallyResume == true else { return }
        pendingRequests.append(Request(video: video, storageLimitMB: storageLimitMB, isAutomatic: isAutomatic))
        advanceQueue()
    }

    public func retry(entry: DownloadedVideo, storageLimitMB: Int = 4_096) {
        download(video: entry.video, storageLimitMB: storageLimitMB)
    }

    /// Pause the requested row, never whichever transfer happens to be active.
    public func pause(videoID: String) {
        guard store.entry(videoId: videoID, kind: .video)?.status != .completed else { return }
        let progress = store.entry(videoId: videoID, kind: .video)?.progress ?? 0
        store.update(videoId: videoID, kind: .video, status: .paused, progress: progress,
                     errorMessage: "Загрузка приостановлена.", resumePolicy: .manual)
        cancel(videoIDs: [videoID])
    }

    public func cancel(videoIDs: Set<String>) {
        pendingRequests.removeAll { videoIDs.contains($0.video.id) }
        restoredVideoIDs.subtract(videoIDs)
        for id in videoIDs {
            deferredRequests.removeValue(forKey: id)
            retryTasks.removeValue(forKey: id)?.cancel()
            backend.cancel(videoID: id)
        }
        if let request = currentRequest, videoIDs.contains(request.video.id) {
            releaseCurrentRequest()
            state = .idle
        }
        advanceQueue()
    }

    public func cancelAll() {
        let ids = Set(store.entries.filter { $0.kind == .video }.map(\.videoId))
        pendingRequests.removeAll()
        restoredVideoIDs.removeAll()
        deferredRequests.removeAll()
        for task in retryTasks.values { task.cancel() }
        retryTasks.removeAll()
        for id in ids { backend.cancel(videoID: id) }
        releaseCurrentRequest()
        state = .idle
    }

    /// UI acknowledgement only. It cannot discard an active request or retry.
    public func reset() {
        guard currentRequest == nil else { return }
        state = .idle
    }

    private func accepts(_ request: Request) -> Bool {
        currentRequest?.token == request.token
            && store.entry(videoId: request.video.id, kind: .video)?.shouldAutomaticallyResume == true
    }

    private var combatActive = false
    private var transientPressure = false

    func setCombatMode(_ active: Bool) {
        guard active != combatActive else { return }
        combatActive = active
        backend.setPlaybackPressure(active || transientPressure)
        if !active { advanceQueue() }
    }

    private func setTransientPressure(_ value: Bool) {
        transientPressure = value
        backend.setPlaybackPressure(value || combatActive)
    }

    private func advanceQueue() {
        guard !combatActive else { return }
        guard !isRestoring, currentRequest == nil else { return }
        if let id = restoredVideoIDs.sorted().first,
           let entry = store.entry(videoId: id, kind: .video) {
            currentRequest = Request(video: entry.video, storageLimitMB: restoredStorageLimitMB(), isAutomatic: true)
            state = .downloading(progress: entry.progress)
            return
        }
        while !pendingRequests.isEmpty {
            let request = pendingRequests.removeFirst()
            guard store.entry(videoId: request.video.id, kind: .video)?.shouldAutomaticallyResume == true else { continue }
            currentRequest = request
            lastWasAutomatic = request.isAutomatic
            lastSavedToPhotos = false
            guard store.canStore(additionalBytes: 0, limitBytes: request.limitBytes) else {
                finishFailure(request.video.id, message: PlaylistDownloadError.storageLimit.localizedDescription)
                return
            }
            beginResolution(request)
            return
        }
    }

    private func beginResolution(_ request: Request) {
        guard accepts(request) else { return }
        let strategy: OfflineSourceRequest = request.usesRefreshedFile ? .refreshedFile : .preferred
        let progress = store.entry(videoId: request.video.id, kind: .video)?.progress ?? 0
        state = .fetching
        store.update(videoId: request.video.id, kind: .video, status: .fetching, progress: progress, resumePolicy: .automatic)
        resolverTask?.cancel()
        resolverTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Migrate the earlier move-before-manifest window without
                // trusting its filename alone or touching a live session.
                if let legacy = store.legacyInstalledVideo(request.video.id),
                   let media = try? await PlaylistDownloadBackend.inspectLocalVideo(at: legacy, kind: .file),
                   let ext = media.fileExtension, ext.lowercased() == legacy.pathExtension.lowercased() {
                    try Task.checkCancellation()
                    guard accepts(request) else { return }
                    do {
                        try store.prepareVideoFinalization(videoID: request.video.id, validatedSource: legacy,
                                                           fileExtension: ext, allocatedBytes: media.allocatedBytes)
                        try store.finishPreparedVideo(videoID: request.video.id)
                        lastCompletedKind = .video
                        finish(request.video.id, result: .done)
                    } catch {
                        if store.entry(videoId: request.video.id, kind: .video)?.status == .finalizationPending {
                            finish(request.video.id, result: .failed(error.localizedDescription))
                        } else {
                            finishFailure(request.video.id, message: error.localizedDescription)
                        }
                    }
                    return
                }
                try Task.checkCancellation()
                guard accepts(request) else { return }
                let source = try await resolveSource(request.video, strategy)
                try Task.checkCancellation()
                guard accepts(request) else { return }
                let wifiOnly = self.wifiOnly()
                switch source.media {
                case .hls(let url): backend.startHLS(video: request.video, url: url, userAgent: source.userAgent, wifiOnly: wifiOnly)
                case .file(let url): backend.startFile(video: request.video, url: url, userAgent: source.userAgent, wifiOnly: wifiOnly)
                }
            } catch is CancellationError { return }
            catch {
                guard accepts(request), !Task.isCancelled else { return }
                handleFailure(request.video.id, message: error.localizedDescription, errorCode: (error as NSError).code, httpStatus: nil)
            }
        }
    }

    private func handle(_ event: PlaylistDownloadEvent, generation: UInt64) async {
        guard ownsTransfer(event.videoID, generation: generation),
              let entry = store.entry(videoId: event.videoID, kind: .video) else {
            if case .completed(let id, let location?, let kind, _) = event {
                discardUnclaimedLocation(location, videoID: id, kind: kind)
            }
            return
        }
        switch event {
        case .managedDestination(let id, let url):
            do { try store.rememberManagedVideoDestination(videoID: id, location: url) }
            catch { Logger(subsystem: "AxrTube", category: "offline").error("Could not persist managed HLS location; will retry at completion.") }
        case .restored(let id, let progress):
            restoredVideoIDs.insert(id)
            store.update(videoId: id, kind: .video, status: .downloading, progress: progress, resumePolicy: .automatic)
        case .progress(let id, let progress):
            if activeVideoID == id, state == .saving { return }
            store.update(videoId: id, kind: .video, status: .downloading, progress: progress, resumePolicy: .automatic)
            if activeVideoID == id { state = .downloading(progress: progress) }
        case .waiting(let id):
            store.update(videoId: id, kind: .video, status: .reconnecting, progress: entry.progress,
                         errorMessage: "Ожидаем соединение. Скачанные данные сохранены.", resumePolicy: .automatic)
        case .failed(let id, _, let message, let errorCode, let httpStatus):
            handleFailure(id, message: message, errorCode: errorCode, httpStatus: httpStatus)
        case .completed(let id, let supplied, let kind, _):
            guard let location = supplied ?? (kind == .hls ? store.rememberedManagedVideoURL(id) : nil) else {
                finishFailure(id, message: PlaylistDownloadError.invalidTemporaryFile.localizedDescription)
                return
            }
            await finalizeLocalVideo(entry, id: id, location: location, kind: kind, generation: generation)
        }
    }

    private func ownsTransfer(_ id: String, generation: UInt64) -> Bool {
        backend.isCurrent(id, generation: generation)
            && store.entry(videoId: id, kind: .video)?.shouldAutomaticallyResume == true
    }

    private func finalizeLocalVideo(_ entry: DownloadedVideo, id: String, location: URL,
                                    kind: PlaylistTaskIdentity.Kind, generation: UInt64) async {
        if activeVideoID == id { state = .saving }
        var journaled = false
        do {
            let media = try await PlaylistDownloadBackend.inspectLocalVideo(at: location, kind: kind)
            guard ownsTransfer(id, generation: generation) else {
                discardUnclaimedLocation(location, videoID: id, kind: kind)
                return
            }
            let bytes = media.allocatedBytes
            let limit = currentRequest.flatMap { $0.video.id == id ? $0.limitBytes : nil }
                ?? Int64(max(256, restoredStorageLimitMB())) * 1_024 * 1_024
            guard store.canStore(additionalBytes: isRangeJournal(location) ? 0 : bytes, limitBytes: limit) else {
                throw PlaylistDownloadError.storageLimit
            }
            try store.prepareVideoFinalization(videoID: id, validatedSource: location,
                                               fileExtension: media.fileExtension, allocatedBytes: bytes)
            journaled = true
            try store.finishPreparedVideo(videoID: id, liveSource: location)
            lastCompletedKind = .video
            finish(id, result: .done)
        } catch {
            if journaled {
                // Keep both the durable intent and any installed/staged bytes.
                // Foreground/relaunch reconciliation retries locally, not via the network.
                finish(id, result: .failed("Не удалось завершить сохранение: " + error.localizedDescription))
                return
            }
            // Keep a valid managed package at the system-owned destination even
            // if its first manifest write failed. Do not delete it here.
            if kind != .hls { discardUnclaimedLocation(location, videoID: id, kind: kind) }
            guard ownsTransfer(id, generation: generation) else { return }
            if isRangeJournal(location), case PlaylistDownloadError.unplayableMedia = error {
                // Preserve accumulated bytes, but do not serve the same
                // invalid completed journal again on explicit Retry.
                backend.skipInvalidRangeJournal(videoID: id)
            }
            finishFailure(id, message: error.localizedDescription)
        }
    }

    private func isRangeJournal(_ location: URL) -> Bool {
        location.lastPathComponent == "media.part" && location.pathComponents.contains(".range-pieces")
    }

    private func discardUnclaimedLocation(_ location: URL, videoID: String, kind: PlaylistTaskIdentity.Kind) {
        guard location.isFileURL, !isRangeJournal(location),
              store.entry(videoId: videoID, kind: .video)?.fileURL.standardizedFileURL != location.standardizedFileURL else { return }
        // A stale completion no longer proves exclusive ownership of a system
        // package. Only an identified library entry may remove it.
        guard kind != .hls, location.lastPathComponent.hasPrefix("axrtube-"),
              location.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: location)
    }

    private func handleFailure(_ id: String, message: String, errorCode: Int, httpStatus: Int?) {
        guard let request = currentRequest, request.video.id == id else {
            // Restored native tasks can finish out of order. Preserve their entry
            // and enqueue a new resolver without taking over the selected job.
            restoredVideoIDs.remove(id)
            if let entry = store.entry(videoId: id, kind: .video) {
                store.update(videoId: id, kind: .video, status: .reconnecting, progress: entry.progress,
                             errorMessage: message, resumePolicy: .automatic)
                if !pendingRequests.contains(where: { $0.video.id == id }) {
                    pendingRequests.append(Request(video: entry.video, storageLimitMB: restoredStorageLimitMB(), isAutomatic: true))
                }
            }
            advanceQueue()
            return
        }
        if let delay = PlaylistDownloadPolicy.retryDelay(errorCode: errorCode, httpStatus: httpStatus, attempt: request.retryAttempt) {
            let progress = store.entry(videoId: id, kind: .video)?.progress ?? 0
            store.update(videoId: id, kind: .video, status: .reconnecting, progress: progress,
                         errorMessage: "Соединение прервано. Повторим автоматически с доступной точки восстановления.",
                         resumePolicy: .automatic)
            var retry = request
            if networkAvailable { retry.retryAttempt += 1 }
            deferredRequests[id] = retry
            restoredVideoIDs.remove(id)
            releaseCurrentRequest()
            state = .idle
            if networkAvailable {
                retryTasks[id]?.cancel()
                retryTasks[id] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    self?.enqueueDeferredRequest(id, token: request.token)
                }
            }
            advanceQueue()
        } else if !request.usesRefreshedFile {
            var refreshed = request
            refreshed.usesRefreshedFile = true
            currentRequest = refreshed
            beginResolution(refreshed)
        } else {
            finishFailure(id, message: message)
        }
    }

    private func enqueueDeferredRequest(_ id: String, token: UUID) {
        guard let request = deferredRequests[id], request.token == token else { return }
        retryTasks.removeValue(forKey: id)
        guard networkAvailable else { return }
        deferredRequests.removeValue(forKey: id)
        guard store.entry(videoId: id, kind: .video)?.shouldAutomaticallyResume == true else { return }
        pendingRequests.append(request)
        advanceQueue()
    }

    private func finishFailure(_ id: String, message: String) {
        let progress = store.entry(videoId: id, kind: .video)?.progress ?? 0
        store.update(videoId: id, kind: .video, status: .failed, progress: progress,
                     errorMessage: message, resumePolicy: .manual)
        finish(id, result: .failed(message))
    }

    private func finish(_ id: String, result: DownloadState) {
        restoredVideoIDs.remove(id)
        if activeVideoID == id {
            releaseCurrentRequest()
            state = result
        }
        // A toast can acknowledge state synchronously. Neither it nor an older
        // completion owns the next request.
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.advanceQueue()
        }
    }

    private func releaseCurrentRequest() {
        resolverTask?.cancel()
        resolverTask = nil
        currentRequest = nil
    }

    private func restoreTransfers() {
        guard !isRestoring else { return }
        isRestoring = true
        backend.restoreTasks { [weak self] ids in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let eligible = Set(store.automaticallyResumableEntries.filter { $0.kind == .video }.map(\.videoId))
                for id in ids.subtracting(eligible) {
                    // If an already offline-playable AV package was recovered
                    // at cold start, let the system finish its remaining work.
                    let status = store.entry(videoId: id, kind: .video)?.status
                    if (status == .completed || status == .finalizationPending), store.rememberedManagedVideoURL(id) != nil { continue }
                    backend.cancel(videoID: id)
                }
                restoredVideoIDs.formUnion(ids.intersection(eligible))
                // A task may have completed before this callback reached MainActor.
                restoredVideoIDs.formIntersection(eligible)
                for entry in store.automaticallyResumableEntries where entry.kind == .video {
                    guard entry.videoId != activeVideoID, !restoredVideoIDs.contains(entry.videoId),
                          deferredRequests[entry.videoId] == nil,
                          !pendingRequests.contains(where: { $0.video.id == entry.videoId }) else { continue }
                    pendingRequests.append(Request(video: entry.video, storageLimitMB: restoredStorageLimitMB(), isAutomatic: true))
                }
                pendingRequests.removeAll { restoredVideoIDs.contains($0.video.id) }
                isRestoring = false
                advanceQueue()
            }
        }
    }

    private func observeLifecycle() {
        let monitor = NWPathMonitor()
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                networkAvailable = available
                if available {
                    for request in Array(deferredRequests.values) where retryTasks[request.video.id] == nil {
                        enqueueDeferredRequest(request.video.id, token: request.token)
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "AxrTube.Offline.Network"))
        #if canImport(UIKit)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                store.reconcileLocalFiles()
                if currentRequest == nil { restoreTransfers() }
            }
        }
        maintenanceTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self else { return }
                if UIApplication.shared.applicationState == .active { store.reconcileLocalFiles() }
            }
        }
        #endif
    }

    public func prioritizePlayback(_ player: AVPlayer, preparing: Bool) {
        if preparing && !playbackPreparing { playbackHasStarted = false }
        playbackPreparing = preparing
        if observedPlayer !== player {
            observedPlayer = player
            playbackObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.updatePlaybackPriority() }
            }
        }
        updatePlaybackPriority()
    }

    private func updatePlaybackPriority() {
        let status = observedPlayer?.timeControlStatus
        playbackIsRunning = status == .playing
        if playbackIsRunning { playbackHasStarted = true }
        setPlaybackDemand(preparing: playbackPreparing,
                          waiting: status == .waitingToPlayAtSpecifiedRate,
                          hasPlaybackStarted: playbackHasStarted)
    }

    func setPlaybackDemand(preparing: Bool, waiting: Bool, hasPlaybackStarted: Bool) {
        playbackHasStarted = hasPlaybackStarted
        let pressured = PlaylistDownloadPolicy.shouldYieldToPlayback(preparing: preparing, waitingForBuffer: waiting)
        if !pressured {
            pressureEpisodeActive = false
            pressureReleaseTask?.cancel()
            pressureReleaseTask = nil
            setTransientPressure(false)
        } else if !pressureEpisodeActive {
            pressureEpisodeActive = true
            setTransientPressure(true)
            if hasPlaybackStarted { schedulePlaybackPressureRelease() }
        } else if hasPlaybackStarted, pressureReleaseTask == nil {
            schedulePlaybackPressureRelease()
        } else if !hasPlaybackStarted {
            pressureReleaseTask?.cancel()
            pressureReleaseTask = nil
        }
    }

    private func schedulePlaybackPressureRelease() {
        pressureReleaseTask = Task { [weak self, playbackGracePeriod] in
            do { try await Task.sleep(for: playbackGracePeriod) } catch { return }
            guard let self, self.pressureEpisodeActive, self.playbackHasStarted else { return }
            // A later rebuffer gets a short grace period, but initial playback never does.
            self.setTransientPressure(false)
        }
    }
}
