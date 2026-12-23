import Foundation
import Network
import os

private let cacheLog = Logger(subsystem: appSubsystem, category: "PreloadCache")

// MARK: - PrefetchRequest

public actor VideoPreloadCache {

    // MARK: - Singleton

    public static let shared = VideoPreloadCache()

    // MARK: - Owned service instances
    //
    // The cache owns lightweight service instances so callers (e.g. VideoCardView)
    // only need to supply `videoId`, `isAuthenticated`, and `sponsorCategories` —
    // no service references need to flow through the view hierarchy.
    // Auth token is kept in sync via `setAuthToken(_:)`.
    // Services are injected via init so tests can substitute pre-configured instances.

    package let api:          InnerTubeAPI
    package let sponsorBlock: SponsorBlockService
    package let deArrow:      DeArrowService

    // MARK: - TTL constants

    /// iOS-client CDN stream URLs expire after ~6 h; use 5 h 30 m to be safe.
    public static let playerInfoTTL:     TimeInterval = 5.5 * 3600
    /// Tracking URLs are account-bound; token lifetime is typically 1 h.
    public static let trackingTTL:       TimeInterval = 3600
    /// Related-video list can change; 20-min window covers typical session length.
    public static let nextInfoTTL:       TimeInterval = 20 * 60
    /// End cards and SponsorBlock/DeArrow data are stable for hours.
    public static let endCardsTTL:       TimeInterval = 4 * 3600
    public static let sponsorTTL:        TimeInterval = 2 * 3600
    public static let deArrowTTL:        TimeInterval = 4 * 3600

    // MARK: - LRU cap

    /// Maximum number of distinct video IDs kept in memory.
    private static let maxVideoEntries = 30

    // MARK: - Cache entry

    package struct CacheEntry<T: Sendable>: Sendable {
        let value: T
        let storedAt: Date
        let ttl: TimeInterval
        var isExpired: Bool { Date().timeIntervalSince(storedAt) > ttl }
    }

    // MARK: - Sub-caches (keyed by videoId)

    var playerInfoCache:  [String: CacheEntry<PlayerInfo>]               = [:]
    private var trackingCache:    [String: CacheEntry<PlaybackTrackingURLs?>]    = [:]
    private var nextInfoCache:    [String: CacheEntry<NextInfo>]                 = [:]
    private var endCardsCache:    [String: CacheEntry<[EndCard]>]                = [:]
    private var sponsorCache:     [String: CacheEntry<[SponsorSegment]>]         = [:]
    private var deArrowCache:     [String: CacheEntry<DeArrowService.BrandingInfo>] = [:]

    // MARK: - Access order (LRU)

    /// Ordered from oldest to newest access.
    private var accessOrder: [String] = []

    // MARK: - Active prefetch tasks

    var prefetchTasks: [String: Task<Void, Never>] = [:]

    // MARK: - In-flight coalescing
    //
    // Ensures concurrent live-load and prefetch calls for the same video ID
    // share a single network request rather than duplicating it.

    private var inFlightPlayerFetches: [String: Task<PlayerInfo?, Never>] = [:]

    // MARK: - Priority queue + worker pool
    //
    // Replaces the old activePrefetchCount + silent-drop guard (FM-1).
    // Enqueues requests sorted by priority; drains the queue with a worker pool.
    // Phase K (task #30) will make the cap network-aware.

    var prefetchQueue: [PrefetchRequest] = []
    internal static let maxQueueDepth      = 20   // internal for tests + Phase K
    internal static let maxWorkersWiFi     = 5    // internal for Phase K override
    internal static let maxWorkersCellular = 2    // internal for Phase K override
    var activeWorkerCount = 0

    // MARK: - Disk cache (Phase J)

    private let disk: VideoDiskCache
    package var authSnapshotGeneration: UInt64?

    // MARK: - Network-aware throttling (Phase K)

    nonisolated private let pathMonitor = NWPathMonitor()
    var currentPath: NWPath? = nil

    package init(
        api: InnerTubeAPI = InnerTubeAPI(),
        sponsorBlock: SponsorBlockService = SponsorBlockService(),
        deArrow: DeArrowService = DeArrowService(),
        disk: VideoDiskCache = VideoDiskCache()
    ) {
        self.api          = api
        self.sponsorBlock = sponsorBlock
        self.deArrow      = deArrow
        self.disk         = disk
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { await self?.updatePath(path) }
        }
        pathMonitor.start(queue: .global(qos: .background))
    }

    // MARK: - Public: auth token

    /// Forward the current auth token so prefetch requests can make authenticated calls.
    /// Call this from PlaybackViewModel.updateAuthToken and at app launch.
    public func setAuthToken(_ token: String?) async {
        guard authSnapshotGeneration == nil else { return }
        cacheLog.notice("[auth] setAuthToken: \(token != nil ? "present" : "nil", privacy: .public)")
        await api.setAuthToken(token)
    }

    /// Forward the SAPISID cookie so prefetch WEB_CREATOR requests use SAPISIDHASH auth.
    public func setSAPISID(_ value: String?) async {
        guard authSnapshotGeneration == nil else { return }
        await api.setSAPISID(value)
    }

    public func applyAuthSnapshot(_ snapshot: AuthSessionSnapshot) async {
        if let current = authSnapshotGeneration, snapshot.generation <= current { return }
        authSnapshotGeneration = snapshot.generation
        await api.applyAuthSnapshot(snapshot)
        if snapshot.accessToken == nil {
            cancelAuthSensitiveWork()
            evictAuthSensitiveData()
        }
    }

    // MARK: - Public: in-flight coalescing

    /// Returns a shared Task that resolves to the player info for `videoId`.
    /// If a fetch is already in-flight (from a concurrent prefetch or live load),
    /// the existing Task is returned — no duplicate network request is made.
    public func getOrFetchPlayerInfo(videoId: String) -> Task<PlayerInfo?, Never> {
        if let existing = inFlightPlayerFetches[videoId] {
            cacheLog.notice("[coalesce] returning existing in-flight task for \(videoId, privacy: .public)")
            return existing
        }
        cacheLog.notice("[coalesce] creating new in-flight task for \(videoId, privacy: .public)")
        let task = Task<PlayerInfo?, Never>(priority: .userInitiated) {
            let result = try? await self.api.fetchStartupPlayerInfo(videoId: videoId)
            self.inFlightPlayerFetches.removeValue(forKey: videoId)
            return result
        }
        inFlightPlayerFetches[videoId] = task
        return task
    }

    /// Returns the in-flight player fetch task for `videoId`, or `nil` if none is running.
    /// Used by `loadAsync` to coalesce with a concurrent prefetch without losing error context.
    public func inFlightPlayerFetch(videoId: String) -> Task<PlayerInfo?, Never>? {
        inFlightPlayerFetches[videoId]
    }

    // MARK: - Public: consume (cache-first read)

    /// Returns whatever fresh cached data exists for `videoId`, or `nil` fields
    /// for data that is missing or expired. Callers fetch only the missing pieces.
    /// SWR-eligible types (nextInfo, endCards, sponsorSegments, deArrowBranding) are
    /// returned even when stale, with the type added to `staleFields` — so callers can
    /// use the value immediately and revalidate in the background.
    public func consume(videoId: String) -> CachedVideoData {
        if DebugFlags.cachingDisabled {
            cacheLog.notice("[consume] caching disabled — returning empty for \(videoId, privacy: .public)")
            return CachedVideoData(playerInfo: nil, trackingURLs: nil, nextInfo: nil,
                                   endCards: nil, sponsorSegments: nil, deArrowBranding: nil,
                                   staleFields: [])
        }
        touch(videoId)
        // Disk warm-up (Phase J): populate in-memory cache from disk on cold path.
        // Disk-loaded entries use storedAt: .distantPast so SWR treats them as stale
        // and schedules background revalidation via Phase 2.
        if nextInfoCache[videoId] == nil,
           let fromDisk = disk.load(NextInfo.self, videoId: videoId, dataType: "nextInfo") {
            nextInfoCache[videoId] = CacheEntry(value: fromDisk, storedAt: .distantPast, ttl: Self.nextInfoTTL)
        }
        if endCardsCache[videoId] == nil,
           let fromDisk = disk.load([EndCard].self, videoId: videoId, dataType: "endCards") {
            endCardsCache[videoId] = CacheEntry(value: fromDisk, storedAt: .distantPast, ttl: Self.endCardsTTL)
        }
        if sponsorCache[videoId] == nil,
           let fromDisk = disk.load([SponsorSegment].self, videoId: videoId, dataType: "sponsorSegments") {
            sponsorCache[videoId] = CacheEntry(value: fromDisk, storedAt: .distantPast, ttl: Self.sponsorTTL)
        }
        if deArrowCache[videoId] == nil,
           let fromDisk = disk.load(DeArrowService.BrandingInfo.self, videoId: videoId, dataType: "deArrowBranding") {
            deArrowCache[videoId] = CacheEntry(value: fromDisk, storedAt: .distantPast, ttl: Self.deArrowTTL)
        }
        var staleFields = Set<CachedVideoData.DataType>()
        let data = CachedVideoData(
            playerInfo:      fresh(playerInfoCache[videoId]),
            trackingURLs:    trackingCache[videoId].flatMap { $0.isExpired ? nil : $0.value },
            nextInfo:        staleOrFresh(nextInfoCache[videoId],    dataType: .nextInfo,        into: &staleFields),
            endCards:        staleOrFresh(endCardsCache[videoId],    dataType: .endCards,        into: &staleFields),
            sponsorSegments: staleOrFresh(sponsorCache[videoId],     dataType: .sponsorSegments, into: &staleFields),
            deArrowBranding: staleOrFresh(deArrowCache[videoId],     dataType: .deArrowBranding, into: &staleFields),
            staleFields:     staleFields
        )
        cacheLog.notice("[consume] \(videoId, privacy: .public) — player=\(data.playerInfo != nil, privacy: .public) tracking=\(data.trackingURLs != nil, privacy: .public) next=\(data.nextInfo != nil, privacy: .public) endCards=\(data.endCards != nil, privacy: .public) sponsor=\(data.sponsorSegments != nil, privacy: .public) deArrow=\(data.deArrowBranding != nil, privacy: .public) stale=\(staleFields.count, privacy: .public) complete=\(data.isComplete, privacy: .public)")
        return data
    }

    // MARK: - Public: store (write after live fetch)

    public func store(playerInfo: PlayerInfo, for videoId: String) {
        cacheLog.notice("[store] playerInfo \(videoId, privacy: .public) formats=\(playerInfo.formats.count, privacy: .public) hls=\(playerInfo.hlsURL != nil, privacy: .public) adaptive=\(playerInfo.bestAdaptiveVideoURL != nil, privacy: .public)")
        playerInfoCache[videoId] = CacheEntry(value: playerInfo, storedAt: .init(), ttl: Self.playerInfoTTL)
        touch(videoId)
    }

    public func store(trackingURLs: PlaybackTrackingURLs?, for videoId: String) {
        cacheLog.debug("[store] trackingURLs \(videoId, privacy: .public) present=\(trackingURLs != nil, privacy: .public)")
        trackingCache[videoId] = CacheEntry(value: trackingURLs, storedAt: .init(), ttl: Self.trackingTTL)
        touch(videoId)
    }

    /// Commits account-bound metadata only while the originating auth
    /// snapshot is still current.
    @discardableResult
    public func store(
        trackingURLs: PlaybackTrackingURLs?,
        nextInfo: NextInfo?,
        for videoId: String,
        authGeneration: UInt64?
    ) -> Bool {
        guard authGeneration == authSnapshotGeneration else { return false }
        store(trackingURLs: trackingURLs, for: videoId)
        if let nextInfo { store(nextInfo: nextInfo, for: videoId) }
        return true
    }

    public func store(nextInfo: NextInfo, for videoId: String) {
        cacheLog.debug("[store] nextInfo \(videoId, privacy: .public) related=\(nextInfo.relatedVideos.count, privacy: .public) chapters=\(nextInfo.chapters.count, privacy: .public)")
        nextInfoCache[videoId] = CacheEntry(value: nextInfo, storedAt: .init(), ttl: Self.nextInfoTTL)
        disk.store(nextInfo, videoId: videoId, dataType: "nextInfo")
        touch(videoId)
    }

    public func store(endCards: [EndCard], for videoId: String) {
        cacheLog.debug("[store] endCards \(videoId, privacy: .public) count=\(endCards.count, privacy: .public)")
        endCardsCache[videoId] = CacheEntry(value: endCards, storedAt: .init(), ttl: Self.endCardsTTL)
        disk.store(endCards, videoId: videoId, dataType: "endCards")
        touch(videoId)
    }

    public func store(sponsorSegments: [SponsorSegment], for videoId: String) {
        cacheLog.debug("[store] sponsorSegments \(videoId, privacy: .public) count=\(sponsorSegments.count, privacy: .public)")
        sponsorCache[videoId] = CacheEntry(value: sponsorSegments, storedAt: .init(), ttl: Self.sponsorTTL)
        disk.store(sponsorSegments, videoId: videoId, dataType: "sponsorSegments")
        touch(videoId)
    }

    public func store(deArrowBranding: DeArrowService.BrandingInfo, for videoId: String) {
        cacheLog.debug("[store] deArrowBranding \(videoId, privacy: .public) hasTitle=\(deArrowBranding.title != nil, privacy: .public)")
        deArrowCache[videoId] = CacheEntry(value: deArrowBranding, storedAt: .init(), ttl: Self.deArrowTTL)
        disk.store(deArrowBranding, videoId: videoId, dataType: "deArrowBranding")
        touch(videoId)
    }

    // MARK: - Public: auth invalidation

    /// Call on sign-out: tracking URLs and like-status in nextInfo are account-bound.
    public func evictAuthSensitiveData() {
        cacheLog.notice("[evict] auth sign-out — clearing trackingCache (\(self.trackingCache.count, privacy: .public) entries) + nextInfoCache (\(self.nextInfoCache.count, privacy: .public) entries)")
        trackingCache.removeAll()
        nextInfoCache.removeAll()
        // PlayerInfo can embed playbackTracking URLs from an authenticated
        // response. Drop it at the same boundary rather than retaining a hidden
        // account-bound value after Sign Out.
        playerInfoCache.removeAll()
        // BUG-013 fix: also purge disk so nextInfo (likeStatus) cannot be read back after sign-out.
        disk.removeAll()
    }

    /// Call after a token refresh: tracking URLs bound to the old token are stale.
    public func evictTrackingURLs() {
        cacheLog.notice("[evict] token refresh — clearing trackingCache (\(self.trackingCache.count, privacy: .public) entries)")
        trackingCache.removeAll()
    }

    private func cancelAuthSensitiveWork() {
        prefetchQueue.removeAll()
        for task in prefetchTasks.values { task.cancel() }
        prefetchTasks.removeAll()
        for task in inFlightPlayerFetches.values { task.cancel() }
        inFlightPlayerFetches.removeAll()
    }

    /// Call when a 403 is received for a cached player-info URL.
    /// The cached URL is IP-bound and is now stale; evicting forces a fresh fetch on next load.
    public func invalidatePlayerInfo(for videoId: String) {
        guard playerInfoCache[videoId] != nil else { return }
        cacheLog.notice("[evict] 403 — invalidating playerInfoCache for \(videoId, privacy: .public)")
        playerInfoCache.removeValue(forKey: videoId)
    }

    // MARK: - Private: LRU helpers

    private func touch(_ videoId: String) {
        accessOrder.removeAll { $0 == videoId }
        accessOrder.append(videoId)
        if accessOrder.count > Self.maxVideoEntries {
            let evict = accessOrder.removeFirst()
            cacheLog.notice("[lru] EVICT \(evict, privacy: .public) — cache full (\(Self.maxVideoEntries, privacy: .public) entries)")
            playerInfoCache.removeValue(forKey: evict)
            trackingCache.removeValue(forKey: evict)
            nextInfoCache.removeValue(forKey: evict)
            endCardsCache.removeValue(forKey: evict)
            sponsorCache.removeValue(forKey: evict)
            deArrowCache.removeValue(forKey: evict)
            prefetchTasks[evict]?.cancel()
            prefetchTasks.removeValue(forKey: evict)
        }
    }

    private func fresh<T: Sendable>(_ entry: CacheEntry<T>?) -> T? {
        guard let entry, !entry.isExpired else { return nil }
        return entry.value
    }

    /// Returns the cached value regardless of expiry, adding `dataType` to `staleFields`
    /// if the entry is expired. Returns `nil` only when no entry exists at all.
    private func staleOrFresh<T: Sendable>(
        _ entry: CacheEntry<T>?,
        dataType: CachedVideoData.DataType,
        into staleFields: inout Set<CachedVideoData.DataType>
    ) -> T? {
        guard let entry else { return nil }
        if entry.isExpired { staleFields.insert(dataType) }
        return entry.value
    }
}
