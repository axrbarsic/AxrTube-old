import Foundation
import os

/// Local caching proxy for HLS playback on weak networks.
///
/// The player loads `http://127.0.0.1:<port>/<session>/master.m3u8`. The
/// proxy exposes one variant (picked for the measured throughput), saves
/// every segment to `StreamSegmentCache`, and runs parallel workers that
/// download the rest of the video ahead of the playhead. When the network
/// drops, the player keeps reading from disk; when it returns, downloading
/// resumes. Segments are keyed by video/rendition/index, so reopening the
/// video later (even offline) reuses them.
public actor HLSCachingProxy {
    public static let shared = HLSCachingProxy(cache: .shared)

    struct Playlist {
        var origin: URL
        var rendition: String
        var segments: [URL] = []
        var starts: [Double] = []
        var durations: [Double] = []
        var done: Set<Int> = []
        var cursor = 0
        var touched = Date.distantPast
        var mime = "video/mp2t"
        var isAudio = false
        var isFinite = false
        var resources: Set<String> = []
        var savedResources: Set<String> = []
    }

    struct Session {
        var id: String
        var video: String
        var master: URL
        var headers: [String: String]
        var maxHeight: Int
        /// The exposed variant takes audio from a separate rendition.
        var expectedAudioRendition: String?
        /// «Экономия трафика»: expose only the audio rendition.
        var audioOnly = false
        var cacheOnly = false
        /// «Боевой режим»: заранее выбранная дорожка с ограниченным запасом.
        var direct: CombatAudioTrack?
        var refresh: (@Sendable () async -> URL?)?
        var refreshedAt = Date.distantPast
        var window = CombatPrefetchWindow()
        var live = LivePlaylistPacer()
        /// Позиция продолжения: не качаем начало ролика зря.
        var startAt = 0.0
        /// Мастер из прямых файлов на случай, когда YouTube не отдаёт HLS-дорожки.
        var fileMaster: String?
        var usesFiles = false
        /// Плейлисты, уже полученные при проверке: плеер берёт их без второго запроса.
        var prepared: [URL: Data] = [:]
        var playlists: [Int: Playlist] = [:]
        var others: [Int: (url: URL, name: String)] = [:]
        var retryAt: [String: Date] = [:]
        var attempts: [String: Int] = [:]
    }

    let cache: StreamSegmentCache
    let log = Logger(subsystem: "com.void.ipockettube.app", category: "StreamCache")
    let http: TrafficSession
    var server: LoopbackHTTPServer?
    private var serverStartTask: Task<UInt16?, Never>?
    private var serverHealthTask: Task<UInt16?, Never>?
    private var startGeneration: UInt = 0
    var session: Session?
    var workers: [Task<Void, Never>] = []
    private struct SegmentResponse: Sendable {
        let data: Data
        let mime: String
        let stored: Bool

        var payload: (Data, String) { (data, mime) }
    }
    var refreshTask: Task<Void, Never>?
    private var inFlight: [String: Task<SegmentResponse?, Never>] = [:]
    var estimate: ThroughputEstimate
    var progressContinuation: AsyncStream<StreamCacheProgress?>.Continuation?
    /// «Лимит кэша просмотра» from settings.
    var cacheCeiling: Int64 = 2 * 1024 * 1024 * 1024

    public func setCacheCeiling(megabytes: Int) async {
        cacheCeiling = Int64(max(megabytes, 256)) * 1024 * 1024
        await cache.applyCeiling(cacheCeiling)
    }
    public static let estimateKey = "axr.streamCache.throughput"
    let estimateStorageKey: String

    public init(cache: StreamSegmentCache, configuration: URLSessionConfiguration = .default, estimateKey: String = HLSCachingProxy.estimateKey,
                policy: @escaping @Sendable () -> PlaybackPolicy = { .current }) {
        self.cache = cache
        self.estimateStorageKey = estimateKey
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.httpMaximumConnectionsPerHost = 8
        http = TrafficSession(configuration: configuration, policy: policy)
        estimate = UserDefaults.standard.data(forKey: estimateKey)
            .flatMap { try? JSONDecoder().decode(ThroughputEstimate.self, from: $0) } ?? ThroughputEstimate()
    }

    // MARK: Sessions

    /// Starts caching playback of `videoID`; returns the URL to give AVPlayer,
    /// or nil when the loopback server cannot start (play directly then).
    public func startSession(
        videoID: String, masterURL: URL, headers: [String: String], preferredMaxHeight: Int?,
        audioOnly: Bool = false, cacheOnly: Bool = false,
        direct: CombatAudioTrack? = nil, isLive: Bool = false, startAt: Double = 0,
        fileMaster: String? = nil, filesOnly: Bool = false, refresh: (@Sendable () async -> URL?)? = nil
    ) async -> URL? {
        guard !Task.isCancelled else { return nil }
        startGeneration &+= 1
        let generation = startGeneration
        if server == nil {
            server = LoopbackHTTPServer { [weak self] request in
                await self?.handle(request) ?? .init(status: 404)
            }
        }
        let port: UInt16?
        if let checking = serverHealthTask {
            port = await checking.value
        } else if let activePort = server?.port {
            port = activePort
        } else if let starting = serverStartTask {
            port = await starting.value
        } else if let server {
            let starting = Task { await server.start() }
            serverStartTask = starting
            port = await starting.value
            serverStartTask = nil
        } else {
            return nil
        }
        guard let port, generation == startGeneration, !Task.isCancelled else { return nil }
        await cache.markPlaying(videoID)
        guard generation == startGeneration, !Task.isCancelled else { return nil }
        await cache.applyCeiling(cacheCeiling)
        guard generation == startGeneration, !Task.isCancelled else { return nil }

        stopInstalledSession()
        let id = UUID().uuidString
        let budget = estimate.variantBudget(parallelConnections: StreamCachePolicy.prefetchConnections)
        let maxHeight = preferredMaxHeight
            ?? (budget == nil ? StreamCachePolicy.unknownNetworkMaxHeight : StreamCachePolicy.autoMaxHeight)
        session = Session(id: id, video: videoID, master: masterURL, headers: headers, maxHeight: maxHeight,
                          audioOnly: audioOnly, cacheOnly: cacheOnly, direct: direct, refresh: refresh,
                          startAt: startAt, fileMaster: fileMaster, usesFiles: filesOnly && fileMaster != nil)
        workers = (0..<(cacheOnly || isLive ? 0 : direct != nil ? 2 : StreamCachePolicy.prefetchConnections)).map { _ in
            Task { [weak self] in await self?.workLoop(session: id) }
        }
        log.notice("[stream-cache] session \(id) video=\(videoID) maxH=\(maxHeight) budget=\(budget ?? -1)")
        return URL(string: "http://127.0.0.1:\(port)/\(id)/\(isLive ? "live" : "master").m3u8")
    }

    /// Stops background downloading (the cache stays on disk).
    public func endSession() {
        startGeneration &+= 1
        stopInstalledSession()
    }

    /// Late cleanup for a superseded player must not close a newer session.
    public func endSession(matching url: URL) {
        guard isProxied(url) else { return }
        stopInstalledSession()
    }

    private func stopInstalledSession() {
        workers.forEach { $0.cancel() }
        workers = []
        inFlight.values.forEach { $0.cancel() }
        inFlight = [:]
        refreshTask?.cancel()
        refreshTask = nil
        session = nil
        notifyProgress()
    }

    /// The viewing cache is disposable. Pinned media and its progress survive.
    public func clearCache() async {
        await cache.removeAll()
        guard let snapshot = session else { return }
        for (pid, playlist) in snapshot.playlists {
            let done = await cache.cachedIndices(video: snapshot.video, rendition: playlist.rendition)
            let resources = await availableResources(video: snapshot.video, names: playlist.resources)
            guard session?.id == snapshot.id else { return }
            session?.playlists[pid]?.done = done
            session?.playlists[pid]?.savedResources = resources
        }
        notifyProgress()
    }

    func availableResources(video: String, names: Set<String>) async -> Set<String> {
        var present = Set<String>()
        for name in names where await cache.hasNamed(video: video, name: name) { present.insert(name) }
        return present
    }

    // MARK: Progress

    /// Pushes a new value the moment a segment is saved (single subscriber).
    public func progressUpdates() -> AsyncStream<StreamCacheProgress?> {
        progressContinuation?.finish()
        let (stream, continuation) = AsyncStream.makeStream(of: StreamCacheProgress?.self,
                                                            bufferingPolicy: .bufferingNewest(1))
        progressContinuation = continuation
        continuation.yield(progress())
        return stream
    }

    func notifyProgress() {
        progressContinuation?.yield(progress())
    }

    /// Marks a segment as on disk only after the write succeeded.
    private func segmentStored(session id: String, playlist pid: Int, index: Int) {
        guard session?.id == id, session?.playlists[pid] != nil else { return }
        session?.playlists[pid]?.done.insert(index)
        notifyProgress()
    }

    /// Call when the app returns to the foreground.
    public func ensureServerAlive() async {
        guard session != nil else { return }
        _ = await checkedServerPort()
    }

    /// Rebind only the loopback endpoint of the same installed session. Some
    /// listener restarts cannot reclaim the old port; an old asset URL then
    /// cannot reach the cache, even when every media segment is on disk.
    public func checkedLocalPlaybackURL(for url: URL) async -> URL? {
        guard url.scheme == "http", isProxied(url), let port = await checkedServerPort(), isProxied(url),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.port = Int(port)
        return components.url
    }

    private func checkedServerPort() async -> UInt16? {
        if let starting = serverStartTask { return await starting.value }
        if let checking = serverHealthTask { return await checking.value }
        guard let server else { return nil }
        let checking = Task { await server.ensureAlive() }
        serverHealthTask = checking
        defer { serverHealthTask = nil }
        return await checking.value
    }

    /// Video whose session is downloading right now.
    public var activeVideoID: String? { session?.video }
    /// The running session streams audio only.
    public var isAudioOnlySession: Bool { session?.audioOnly ?? false }

    public func isProxied(_ url: URL?) -> Bool {
        guard let url, url.host == "127.0.0.1", let id = session?.id else { return false }
        return url.path.hasPrefix("/\(id)/")
    }

    /// Disk coverage of what the player is using right now: the video
    /// rendition intersected with the audio rendition it plays. Nothing is
    /// reported until every rendition needed for playback is known, so the
    /// bar never shows more than can actually play offline.
    public func progress() -> StreamCacheProgress? {
        guard let s = session else { return nil }
        let loaded = s.playlists.values.filter { !$0.segments.isEmpty && $0.touched != .distantPast }
        let latestAudio = loaded.filter { $0.isAudio }.max(by: { $0.touched < $1.touched })
        // Audio-only sessions have no video rendition: the audio is the track.
        guard let video = loaded.filter({ !$0.isAudio }).max(by: { $0.touched < $1.touched })
                ?? (s.audioOnly ? latestAudio : nil) else { return nil }
        let audio = video.isAudio ? nil : latestAudio
        if s.expectedAudioRendition != nil && audio == nil && !video.isAudio { return nil }
        func ranges(_ playlist: Playlist) -> [ClosedRange<Double>] {
            guard playlist.resources.isSubset(of: playlist.savedResources) else { return [] }
            return StreamCacheCoverage.ranges(starts: playlist.starts, durations: playlist.durations, done: playlist.done)
        }
        func complete(_ playlist: Playlist) -> Bool {
            playlist.isFinite && playlist.resources.isSubset(of: playlist.savedResources)
                && playlist.segments.indices.allSatisfy(playlist.done.contains)
        }
        let coverage = audio.map { StreamCacheCoverage.intersect(ranges(video), ranges($0)) } ?? ranges(video)
        return StreamCacheProgress(ranges: coverage, duration: video.durations.reduce(0, +),
                                   isComplete: complete(video) && (audio.map { complete($0) && $0.rendition == s.expectedAudioRendition } ?? true), sessionID: s.id)
    }

    /// Where the audible track of the current video lives on disk: the
    /// separate audio rendition if there is one, else the muxed video.
    public func audioTimeline() -> StreamAudioTimeline? {
        guard let s = session else { return nil }
        let loaded = s.playlists.values.filter { !$0.segments.isEmpty && $0.touched != .distantPast }
        let audio = loaded.filter { $0.isAudio }.max { $0.touched < $1.touched }
        guard let pl = audio ?? loaded.filter({ !$0.isAudio }).max(by: { $0.touched < $1.touched }) else { return nil }
        return StreamAudioTimeline(video: s.video, rendition: pl.rendition, starts: pl.starts, durations: pl.durations)
    }

    // MARK: Origin

    static func originRequest(_ url: URL, headers: [String: String], allowsMobileNetwork: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.assumesHTTP3Capable = true
        request.allowsCellularAccess = allowsMobileNetwork
        request.allowsConstrainedNetworkAccess = allowsMobileNetwork
        request.allowsExpensiveNetworkAccess = allowsMobileNetwork
        return request
    }

    func fetch(_ url: URL, _ purpose: TrafficPurpose, headers: [String: String], allowsMobileNetwork: Bool = true) async throws -> (Data, String) {
        let request = Self.originRequest(url, headers: headers, allowsMobileNetwork: allowsMobileNetwork)
        let started = Date()
        let (data, response) = try await http.data(for: request, purpose)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 403 || status == 410 { throw URLError(.noPermissionsToReadFile) }
        guard !data.isEmpty, (200...299).contains(status) else {
            throw URLError(.badServerResponse)
        }
        record(bytes: data.count, seconds: Date().timeIntervalSince(started))
        return (data, response.mimeType ?? "application/octet-stream")
    }

    private func record(bytes: Int, seconds: TimeInterval) {
        estimate.record(bytes: bytes, seconds: seconds)
        if let data = try? JSONEncoder().encode(estimate) {
            UserDefaults.standard.set(data, forKey: estimateStorageKey)
        }
    }

    // MARK: Segments

    private func matchesSession(_ id: String) -> Bool { session?.id == id }

    static func key(_ playlist: Int, _ index: Int) -> String { "\(playlist):\(index)" }

    /// Disk, then a running download, then a new download. Deduplicated.
    func loadSegment(session id: String, playlist pid: Int, index: Int) async -> (Data, String)? {
        guard let s = session, s.id == id, let pl = s.playlists[pid], pl.segments.indices.contains(index) else { return nil }
        let key = Self.key(pid, index)
        if let running = inFlight[key] { return await running.value?.payload }
        let url = pl.segments[index], headers = s.headers, video = s.video
        let rendition = pl.rendition, cachedMime = pl.mime
        let purpose: TrafficPurpose = s.audioOnly || pl.isAudio ? .audio : .video
        // Registered before any suspension so concurrent callers share it.
        let task = Task<SegmentResponse?, Never> { [weak self] in
            guard let self else { return nil }
            if pl.isFinite, let data = await self.cache.segment(video: video, rendition: rendition, index: index) {
                return SegmentResponse(data: data, mime: cachedMime, stored: true)
            }
            guard !s.cacheOnly, !Task.isCancelled, await self.matchesSession(id) else { return nil }
            let data: Data, mime: String
            do { (data, mime) = try await self.fetch(url, purpose, headers: headers) } catch {
                if (error as? URLError)?.code == .noPermissionsToReadFile {
                    await self.originRejected(session: id, playlist: pid)
                }
                return nil
            }
            guard !Task.isCancelled, await self.matchesSession(id) else { return nil }
            // A sliding manifest reuses indices for different data; never reuse
            // those bytes as though they were the first segment of a VOD.
            let stored = pl.isFinite
                ? await self.cache.storeSegment(data, video: video, rendition: rendition, index: index) : false
            return SegmentResponse(data: data, mime: mime, stored: stored)
        }
        inFlight[key] = task
        let result = await task.value
        guard session?.id == id else { return nil }
        inFlight[key] = nil
        if let result, result.stored {
            segmentStored(session: id, playlist: pid, index: index)
            session?.attempts[key] = nil
            session?.retryAt[key] = nil
        } else {
            let attempt = min((session?.attempts[key] ?? 0) + 1, 6)
            session?.attempts[key] = attempt
            session?.retryAt[key] = Date().addingTimeInterval(StreamCachePolicy.retryDelay(attempt: attempt))
        }
        if let result, session?.playlists[pid]?.mime != result.mime {
            session?.playlists[pid]?.mime = result.mime
            if result.stored { await cache.storeNamed(Data(result.mime.utf8), video: s.video, name: "mime-" + rendition) }
        }
        return session?.id == id ? result?.payload : nil
    }

    // MARK: Prefetch workers

    /// Next missing segment, preferring the rendition that is furthest
    /// behind in time so video and audio stay level.
    func claimJob(session id: String) -> (playlist: Int, index: Int)? {
        guard let s = session, s.id == id else { return nil }
        let now = Date()
        var best: (playlist: Int, index: Int, start: Double)?
        // Дорожка, с которой плеер уже ушёл, больше не качается.
        let currentAudio = s.playlists.filter(\.value.isAudio).max { $0.value.touched < $1.value.touched }?.key
        for (pid, pl) in s.playlists where pl.isFinite && (!pl.isAudio || pid == currentAudio) && now.timeIntervalSince(pl.touched) < 600 {
            let busy = Set(inFlight.keys.compactMap { k -> Int? in
                let parts = k.split(separator: ":")
                return parts.first == Substring(String(pid)) ? Int(parts[1]) : nil
            })
            let waiting = Set(s.retryAt.compactMap { k, at -> Int? in
                let parts = k.split(separator: ":")
                return at > now && parts.first == Substring(String(pid)) ? Int(parts[1]) : nil
            })
            if s.direct != nil {
                let index = session?.window.next(cursor: pl.cursor, starts: pl.starts, done: pl.done,
                                                 unavailable: busy.union(waiting))
                return index.map { (pid, $0) }
            }
            guard let index = SegmentPrefetchPlanner.next(
                count: pl.segments.count, cursor: pl.cursor, done: pl.done,
                busy: busy.union(waiting), slots: 1
            ).first else { continue }
            let start = index < pl.starts.count ? pl.starts[index] : 0
            if best == nil || start < best!.start { best = (pid, index, start) }
        }
        return best.map { ($0.playlist, $0.index) }
    }

    private func workLoop(session id: String) async {
        while !Task.isCancelled, session?.id == id {
            guard NetworkPathObserver.shared.isAvailable, let job = claimJob(session: id) else {
                try? await Task.sleep(for: .seconds(session?.direct != nil ? 3 : 1))
                continue
            }
            if await loadSegment(session: id, playlist: job.playlist, index: job.index) == nil {
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}
