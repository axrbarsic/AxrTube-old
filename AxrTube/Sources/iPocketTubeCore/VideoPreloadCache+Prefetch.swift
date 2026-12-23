import Foundation
import Network
import os

private let cacheLog = Logger(subsystem: appSubsystem, category: "PreloadCache")

extension VideoPreloadCache {
    /// Enqueues a background prefetch for all data types for `videoId`.
    /// Requests are sorted by `priority`; the queue is bounded at `maxQueueDepth`
    /// and evicts the lowest-priority item on overflow (enqueue-not-drop pattern).
    /// Pass the actual `authToken` value (not just a Bool) so the cache can
    /// sync it to its internal API before the tracking URL fetch fires —
    /// eliminating a race where prefetch starts before `setAuthToken` runs.
    public func prefetch(
        videoId: String,
        sponsorCategories: Set<SponsorSegment.Category>,
        authToken: String?,
        priority: PrefetchPriority = .visible
    ) {
        // Global kill-switch: DebugFlags.cachingDisabled covers both the hardcoded flag
        // and the --uitesting-disable-prefetch launch argument.
        if DebugFlags.cachingDisabled || !PlaybackPolicy.current.allows(.preload) { return }
        // Playlist IDs are not video IDs — skip them to avoid wasted /player calls.
        let isPlaylistId = videoId == "WL" || videoId == "LL" || videoId.hasPrefix("PL")
        if isPlaylistId { return }
        // Skip if still fresh
        if let entry = playerInfoCache[videoId], !entry.isExpired { return }
        // Skip if already in-flight
        if prefetchTasks[videoId] != nil { return }
        // If already queued, upgrade priority if higher and re-sort
        if let idx = prefetchQueue.firstIndex(where: { $0.videoId == videoId }) {
            if priority > prefetchQueue[idx].priority {
                prefetchQueue[idx] = PrefetchRequest(
                    videoId: videoId,
                    sponsorCategories: sponsorCategories,
                    authToken: authToken,
                    authGeneration: authSnapshotGeneration,
                    priority: priority,
                    enqueuedAt: prefetchQueue[idx].enqueuedAt
                )
                prefetchQueue.sort { $0.priority > $1.priority }
            }
            return
        }
        // Overflow: evict the lowest-priority queued item before inserting
        if prefetchQueue.count >= Self.maxQueueDepth {
            prefetchQueue.removeLast()
        }
        // Insert maintaining descending-priority sort
        let request = PrefetchRequest(
            videoId: videoId,
            sponsorCategories: sponsorCategories,
            authToken: authToken,
            authGeneration: authSnapshotGeneration,
            priority: priority,
            enqueuedAt: .init()
        )
        let insertIdx = prefetchQueue.firstIndex(where: { $0.priority < priority }) ?? prefetchQueue.endIndex
        prefetchQueue.insert(request, at: insertIdx)
        let qDepth = prefetchQueue.count
        let wCount = activeWorkerCount
        cacheLog.notice("[prefetch] ENQUEUE \(videoId, privacy: .public) priority=\(priority.rawValue, privacy: .public) queueDepth=\(qDepth, privacy: .public) workers=\(wCount, privacy: .public)")
        drainQueue()
    }

    /// Updates the tracked network path and re-evaluates the worker pool.
    func updatePath(_ path: NWPath) {
        currentPath = path
        drainQueue()
    }

    /// Maximum concurrent prefetch workers for the current network path.
    /// Returns 0 when offline — new prefetches are paused but in-flight tasks continue.
    var networkCap: Int {   // internal for tests
        guard let path = currentPath, path.status == .satisfied else {
            // No path yet or path unsatisfied — allow WiFi workers until first update.
            return currentPath == nil ? Self.maxWorkersWiFi : 0
        }
        if path.isConstrained || path.isExpensive {
            return Self.maxWorkersCellular
        }
        return Self.maxWorkersWiFi
    }

    /// Data types allowed for prefetch on the current network path.
    /// Cellular/expensive paths skip large cosmetic fetches (endCards, deArrow).
    var allowedPrefetchDataTypes: Set<String> {   // internal for tests
        guard let path = currentPath, path.status == .satisfied else {
            return currentPath == nil ? ["playerInfo", "nextInfo", "sponsorSegments", "endCards", "deArrowBranding"] : []
        }
        if path.isConstrained || path.isExpensive {
            return ["playerInfo", "nextInfo", "sponsorSegments"]
        }
        return ["playerInfo", "nextInfo", "sponsorSegments", "endCards", "deArrowBranding"]
    }

    /// Starts worker tasks up to the current cap until the queue is empty.
    /// Called by `prefetch()` and by each worker on completion.
    func drainQueue(workerCap: Int? = nil) {
        let cap = workerCap ?? networkCap
        guard cap > 0 else { return }  // paused when offline
        while activeWorkerCount < cap, !prefetchQueue.isEmpty {
            let request = prefetchQueue.removeFirst()
            guard prefetchTasks[request.videoId] == nil else { continue }
            activeWorkerCount += 1
            let task = Task(priority: .background) {
                await TrafficSession.$scope.withValue(.preload) {
                    await self.runPrefetch(
                        videoId: request.videoId, sponsorCategories: request.sponsorCategories,
                        authToken: request.authToken, authGeneration: request.authGeneration
                    )
                }
                self.prefetchTasks.removeValue(forKey: request.videoId)
                self.activeWorkerCount = max(0, self.activeWorkerCount - 1)
                self.drainQueue()
            }
            prefetchTasks[request.videoId] = task
        }
    }

    private func runPrefetch(
        videoId: String,
        sponsorCategories: Set<SponsorSegment.Category>,
        authToken: String?,
        authGeneration: UInt64?
    ) async {
        guard !Task.isCancelled, authGeneration == authSnapshotGeneration else { return }
        let startedAt = Date()
        let allowed = allowedPrefetchDataTypes
        cacheLog.notice("[prefetch] START \(videoId, privacy: .public) allowed=\(allowed.sorted().joined(separator: ","), privacy: .public)")

        // Route through getOrFetchPlayerInfo so a concurrent live-load for the
        // same video reuses this in-flight task instead of issuing a second request.
        let playerFetchTask = getOrFetchPlayerInfo(videoId: videoId)
        // Gate optional fetches on the current network path (Phase K).
        async let nextResult     = allowed.contains("nextInfo")          ? (try? await api.fetchNextInfo(videoId: videoId))  : nil
        async let endCardsResult = allowed.contains("endCards")          ? (try? await api.fetchEndCards(videoId: videoId))  : nil
        async let sponsorResult  = await sponsorBlock.fetchSegments(videoId: videoId, categories: sponsorCategories)
        async let deArrowResult  = allowed.contains("deArrowBranding")   ? await deArrow.fetchBranding(videoId: videoId) : nil

        // Pass the caller-supplied token directly — no dependency on api.authToken being set —
        // eliminating the actor-timing race that caused tracking=false on browse-phase prefetch.
        // This runs concurrently with the 5 child tasks above (all are in flight by this point).
        //
        // Tracking URLs: prefer the `playbackTracking` URLs from the iOS-client player
        // response (which `getOrFetchPlayerInfo` already obtained) over a separate dedicated
        // fetch. The previous approach (a separate `fetchAuthenticatedTrackingURLs` call hitting
        // a separate endpoint) failed for device-code-signed-in users because YouTube's web
        // client rejects the TV device-code Bearer with HTTP 400, and the cookie-exchange paths
        // (OAuthLogin + Multilogin) are blocked by Google policy (INVALID_TOKENS / RECOVERABLE).
        // The iOS client's response reliably includes `playbackTracking` URLs in
        // `PlayerInfo.trackingURLs` — they are the right shape (full c=IOS, cver=, plid=, etc.
        // params from a real YouTube response). Previously these URLs were thrown away
        // (replaced by a nil from the failing dedicated call), forcing the pings onto the
        // constructed fallback URLs which return 200 but are not credited. The dedicated
        // `fetchAuthenticatedTrackingURLs` call is no longer used here; it remains in the API
        // for callers that have a working web-session auth context (SAPISID or web OAuth
        // Bearer) where it can return real account-bound URLs.

        let (next, cards, sponsor, dearrow) =
            await (nextResult, endCardsResult, sponsorResult, deArrowResult)
        let player = await playerFetchTask.value

        guard !Task.isCancelled else { return }

        let elapsed = String(format: "%.2fs", Date().timeIntervalSince(startedAt))

        if let player  { store(playerInfo: player,          for: videoId) }
        let tracking: PlaybackTrackingURLs? = player?.trackingURLs
        _ = store(
            trackingURLs: tracking,
            nextInfo: next,
            for: videoId,
            authGeneration: authGeneration
        )
        if let cards   { store(endCards: cards,              for: videoId) }
        store(sponsorSegments: sponsor,                      for: videoId)
        if let dearrow { store(deArrowBranding: dearrow,     for: videoId) }

        cacheLog.notice("[prefetch] DONE \(videoId, privacy: .public) elapsed=\(elapsed, privacy: .public) playerInfo=\(player != nil, privacy: .public) tracking=\(tracking != nil, privacy: .public) next=\(next != nil, privacy: .public) endCards=\(cards != nil, privacy: .public) sponsor=\(sponsor.count, privacy: .public) deArrow=\(dearrow != nil, privacy: .public)")
    }
}
