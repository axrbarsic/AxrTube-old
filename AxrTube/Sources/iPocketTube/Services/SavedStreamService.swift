import Foundation
import Observation
import iPocketTubeCore

/// Keeps an on-device library independently from the active account's remote
/// Watch Later list. Network work is bound to a single auth generation.
@MainActor
@Observable
final class SavedStreamService {
    static let shared = SavedStreamService()

    private(set) var watchLater: [Video] = []
    private(set) var isSyncing = false
    private(set) var syncError: Error?

    private let library: PinnedStreamLibrary
    private let completer: PinnedStreamCompleter
    private let defaults: UserDefaults
    private var configured = false
    private var api: InnerTubeAPI?
    private var settings: () -> AppSettings = { AppSettings() }
    private var auth: () -> AuthSessionSnapshot = { .signedOut(generation: 0) }
    private var acceptedGeneration: UInt64?
    private var lastSync: Date?
    private var syncTask: Task<Void, Never>?
    private var mutations: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var mutationRevision: UInt = 0
    private var pendingAutoDelete: [String: Date] = [:]
    private var excludedFromAutoDownload: Set<String>

    private static let exclusionsKey = "axr.savedStreams.explicitlyRemoved"
    static let autoDownloadLimit = 8

    init(library: PinnedStreamLibrary = .shared, completer: PinnedStreamCompleter = .shared,
         defaults: UserDefaults = .standard) {
        self.library = library
        self.completer = completer
        self.defaults = defaults
        excludedFromAutoDownload = Set(defaults.stringArray(forKey: Self.exclusionsKey) ?? [])
    }

    func start(api: InnerTubeAPI, settings: @escaping () -> AppSettings, auth: @escaping () -> AuthSessionSnapshot) {
        self.api = api
        self.settings = settings
        self.auth = auth
        authenticationChanged()
        if !configured {
            configured = true
            Task { [weak self, completer, library] in
                await completer.setResolver { videoID in
                    guard let info = try? await api.fetchStartupPlayerInfo(videoId: videoID),
                          let hls = info.hlsURL else { return nil }
                    return StreamSource(master: hls, headers: [
                        "User-Agent": InnerTubeClients.Web.userAgent,
                        "Origin": "https://www.youtube.com",
                        "Referer": "https://www.youtube.com/",
                    ])
                }
                await library.validateCompleted()
                self?.resume()
            }
        } else {
            resume()
            Task { await syncWatchLater() }
        }
    }

    func authenticationChanged() {
        let snapshot = auth()
        guard resetRemoteStateIfNeeded(snapshot) else { return }
        if snapshot.isSignedIn { Task { await syncWatchLater() } }
    }

    private func resetRemoteStateIfNeeded(_ snapshot: AuthSessionSnapshot) -> Bool {
        guard acceptedGeneration != snapshot.generation else { return false }
        acceptedGeneration = snapshot.generation
        watchLater = []
        lastSync = nil
        syncError = nil
        isSyncing = false
        syncTask?.cancel()
        syncTask = nil
        mutations.values.forEach { $0.task.cancel() }
        mutations.removeAll()
        mutationRevision &+= 1
        return true
    }

    func resume() {
        guard !library.pending.isEmpty else { return }
        Task { [weak self, library, completer] in
            await completer.startVerified(
                pending: { await library.pending },
                allowsMobileVideo: { @MainActor [weak self] in
                    guard let self else { return false }
                    return !self.settings().downloadsWiFiOnly
                },
                report: { id, pin, progress, complete in
                    await library.update(id, progress: progress, isComplete: complete, expectedPin: pin)
                }
            )
        }
    }

    func isSaved(_ videoID: String) -> Bool { library.entry(videoID) != nil }

    /// Explicit Save keeps the video on this phone and adds it to Watch Later.
    func save(_ video: Video, audioOnly: Bool, cachedFraction: Double = 0, isComplete: Bool = false) {
        _ = resetRemoteStateIfNeeded(auth())
        setExcluded(video.id, false)
        keepOnPhone(video, audioOnly: audioOnly, cachedFraction: cachedFraction, isComplete: isComplete)
        if !watchLater.contains(where: { $0.id == video.id }) {
            mutateWatchLater(video.id, adding: video)
        }
    }

    /// The download action on a remote-only row has no remote side effect.
    func download(_ video: Video) {
        setExcluded(video.id, false)
        keepOnPhone(video, audioOnly: wantsAudioOnlyDownload)
    }

    private func keepOnPhone(_ video: Video, audioOnly: Bool, cachedFraction: Double = 0, isComplete: Bool = false) {
        Task {
            await library.pin(video, progress: cachedFraction, isComplete: isComplete, audioOnly: audioOnly,
                              whileAuthorized: { !self.excludedFromAutoDownload.contains(video.id) })
            resume()
        }
    }

    /// Explicit removal from the combined list: phone and, if known, Watch Later.
    func remove(_ videoID: String) {
        _ = resetRemoteStateIfNeeded(auth())
        removeLocal(videoID)
        if watchLater.contains(where: { $0.id == videoID }) || mutations[videoID] != nil {
            mutateWatchLater(videoID, adding: nil)
        }
    }

    /// Local removals must not delete from Watch Later or immediately repin the
    /// same item on the next sync. An explicit download clears this exclusion.
    func removeLocal(_ videoID: String) {
        setExcluded(videoID, true)
        pendingAutoDelete[videoID] = nil
        Task { await library.remove(videoID) }
    }

    private func setExcluded(_ videoID: String, _ excluded: Bool) {
        if excluded { excludedFromAutoDownload.insert(videoID) }
        else { excludedFromAutoDownload.remove(videoID) }
        defaults.set(excludedFromAutoDownload.sorted(), forKey: Self.exclusionsKey)
    }

    var wantsAudioOnlyDownload: Bool {
        let s = settings()
        return DataSaverPolicy.streamsAudioOnly(mode: s.dataSaver, audioOnlySetting: s.audioOnlyMode,
                                                onMobileNetwork: NetworkPathObserver.shared.isMobile, videoRequested: false)
    }

    func playbackProgress(videoID: String, time: Double, duration: Double) {
        guard duration > 30, time / duration >= 0.92,
              let entry = library.entry(videoID), entry.watchedAt == nil else { return }
        library.markWatched(videoID)
        // Removing mid-play would cut off the ending.
        if settings().deleteSavedAfterWatching { pendingAutoDelete[videoID] = entry.pinnedAt }
    }

    func playbackMoved(from videoID: String?) {
        guard let videoID, let pinDate = pendingAutoDelete.removeValue(forKey: videoID),
              library.entry(videoID)?.pinnedAt == pinDate else { return }
        removeLocal(videoID)
    }

    func syncWatchLater(force: Bool = false) async {
        let snapshot = auth()
        _ = resetRemoteStateIfNeeded(snapshot)
        guard snapshot.isSignedIn, let api else { return }
        if let syncTask { await syncTask.value; return }
        if !force, let lastSync, Date().timeIntervalSince(lastSync) < 120 { return }
        isSyncing = true
        syncError = nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.fetchWatchLater(api: api, snapshot: snapshot)
        }
        syncTask = task
        await task.value
    }

    private func fetchWatchLater(api: InnerTubeAPI, snapshot: AuthSessionSnapshot) async {
        defer {
            if isCurrent(snapshot) { isSyncing = false; syncTask = nil }
        }
        let expectedRevision = mutationRevision
        await api.applyAuthSnapshot(snapshot)
        guard isCurrent(snapshot), !Task.isCancelled else { return }
        do {
            let group = try await api.fetchWatchLaterPage(expectedAuthGeneration: snapshot.generation)
            guard isCurrent(snapshot), !Task.isCancelled, expectedRevision == mutationRevision else { return }
            lastSync = Date()
            var seen = Set<String>()
            watchLater = group.videos.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
            guard settings().watchLaterAutoDownload else { return }
            let audioOnly = wantsAudioOnlyDownload
            for video in watchLater.prefix(Self.autoDownloadLimit) {
                let eligible: @MainActor @Sendable () -> Bool = {
                    self.isCurrent(snapshot) && !Task.isCancelled && self.settings().watchLaterAutoDownload
                        && !self.excludedFromAutoDownload.contains(video.id)
                }
                guard isCurrent(snapshot), !Task.isCancelled else { return }
                await library.pin(video, progress: 0, isComplete: false, audioOnly: audioOnly, whileAuthorized: eligible)
            }
            resume()
        } catch {
            if isCurrent(snapshot), !Task.isCancelled { syncError = error }
        }
    }

    private func mutateWatchLater(_ videoID: String, adding video: Video?) {
        let snapshot = auth()
        guard snapshot.isSignedIn, let api else { return }
        let previous = mutations[videoID]?.task
        let mutationID = UUID()
        mutationRevision &+= 1
        lastSync = nil
        syncError = nil
        let task = Task { [weak self] in
            await previous?.value
            guard let self, self.isCurrent(snapshot), !Task.isCancelled else { return }
            defer {
                if self.mutations[videoID]?.id == mutationID { self.mutations[videoID] = nil }
            }
            await api.applyAuthSnapshot(snapshot)
            guard self.isCurrent(snapshot), !Task.isCancelled else { return }
            do {
                if video != nil {
                    try await api.addToWatchLater(videoId: videoID, expectedAuthGeneration: snapshot.generation)
                } else {
                    try await api.removeFromWatchLater(videoId: videoID, expectedAuthGeneration: snapshot.generation)
                }
                guard self.isCurrent(snapshot), !Task.isCancelled else { return }
                self.mutationRevision &+= 1
                self.lastSync = nil
                self.watchLater.removeAll { $0.id == videoID }
                if let video { self.watchLater.insert(video, at: 0) }
            } catch {
                if self.isCurrent(snapshot), !Task.isCancelled { self.syncError = error }
            }
        }
        mutations[videoID] = (mutationID, task)
    }

    private func isCurrent(_ snapshot: AuthSessionSnapshot) -> Bool {
        acceptedGeneration == snapshot.generation && auth().generation == snapshot.generation
    }
}
