import AVFoundation
import os
import MediaPlayer
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

extension PlaybackViewModel {
    /// Runs concurrently with playback after Phase 1 completes.
    /// Fetches data that is not needed to start AVPlayer: related videos, end cards,
    /// SponsorBlock segments (cache miss only), tracking URLs, and neighbour prefetch.
    /// All property assignments happen on @MainActor because PlaybackViewModel is @MainActor.
    func loadAsyncPhase2(
        video: Video,
        cached: PreparedVideo,
        info: PlayerInfo,
        cachedTrackingURLs: PlaybackTrackingURLs?,
        authTrackingTask: Task<PlaybackTrackingURLs?, Never>?,
        authGeneration: UInt64?,
        sponsorCached: Bool,
        session: PlaybackSession
    ) async throws {

        // --- SponsorBlock cache miss or stale ---
        if !sponsorCached, settings.sponsorBlockEnabled {
            let channelIsExcluded = video.channelId.map {
                settings.sponsorBlockExcludedChannels.keys.contains($0)
            } ?? false
            if !channelIsExcluded {
                let videoId = video.id
                let cats = settings.activeSponsorCategories
                let minDur = settings.sponsorBlockMinSegmentDuration
                if cached.segments != nil {
                    // Stale data was already applied in Phase 1 — revalidate silently.
                    Task(priority: .background) { [weak self] in
                        guard let self else { return }
                        guard let segments = await self.sponsorBlock.fetchSegments(videoId: videoId, categories: cats) else { return }
                        await VideoPreloadCache.shared.save(segments, for: videoId)
                    }
                } else {
                    // Full miss — fetch now and apply.
                    var segments = try await session.wait {
                        let found = await self.sponsorBlock.fetchSegments(videoId: videoId, categories: cats)
                        if let found { await VideoPreloadCache.shared.save(found, for: videoId) }
                        return found ?? []
                    }
                    if minDur > 0 { segments = segments.filter { ($0.end - $0.start) >= minDur } }
                    sponsorSegments = segments
                    playerLog.notice("[sponsorBlock] phase2 applied \(segments.count) segments for \(videoId)")
                }
            }
        }


        // --- Related videos + like status ---
        // UI testing inject: bypass all network fetches for related videos.
        // Used by testPlayerSwipeRightWorksWhenControlsAreVisible which runs on
        // clone simulators that may lack network access for playerInfo.
        if let relArg = ProcessInfo.processInfo.arguments.first(where: {
            $0.hasPrefix("--uitesting-inject-related-video-ids=")
        }) {
            let raw = String(relArg.dropFirst("--uitesting-inject-related-video-ids=".count))
            let ids = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
            if !ids.isEmpty {
                relatedVideos = ids.map { Video(id: $0, title: $0, channelTitle: "Test Channel") }
                hasNext = true
                playerLog.notice("UI-testing inject: set \(ids.count) related videos synchronously")
                // fall through to remainder of loading (chapters, endCards, etc.)
            }
        } else {

        // Fresh cache hit: use immediately (no network).
        // Stale cache hit: stale data was already returned by consume() — revalidate silently in background.
        // Full miss: live blocking fetch so relatedVideos is populated before the panel opens.
        let nextInfo: NextInfo?
        if let saved = cached.next, !saved.isStale {
            let cachedNext = saved.value
            playerLog.notice("cache HIT: nextInfo chapters=\(cachedNext.chapters.count) (skipping network)")
            nextInfo = cachedNext
        } else if let staleNext = cached.next?.value {
            playerLog.notice("SWR: nextInfo stale chapters=\(staleNext.chapters.count) — using cached, revalidating in background")
            nextInfo = staleNext
            let videoId = video.id
            Task(priority: .background) { [api = self.api] in
                if let fresh = try? await api.fetchNextInfo(videoId: videoId) {
                    await VideoPreloadCache.shared.save(fresh, for: videoId)
                }
            }
        } else {
            nextInfo = try await session.wait {
                let fresh = try? await self.api.fetchNextInfo(videoId: video.id)
                if let fresh { await VideoPreloadCache.shared.save(fresh, for: video.id) }
                return fresh
            }
        }


        if let nextInfo, !nextInfo.relatedVideos.isEmpty {
            relatedVideos = nextInfo.relatedVideos.filter { $0.id != video.id }
            hasNext = !relatedVideos.isEmpty
        } else {
            let fallbackQuery = video.title.isEmpty ? nil : video.title
            if let query = fallbackQuery {
                let searched = try await session.wait { try? await self.api.search(query: query) }
                relatedVideos = searched?.videos.filter { $0.id != video.id }.prefix(20).map { $0 } ?? []
                hasNext = !relatedVideos.isEmpty
            }
        }
        // If the related-videos fetch resolved hasNext=false but this is a queue
        // video that still has a subsequent item, restore hasNext=true so the
        // next button stays enabled for queue playback.
        if !hasNext,
           video.playlistId == CurrentQueueStore.playlistID,
           let idx = video.playlistIndex {
            let next = try await session.wait { await self.currentQueue.videoAt(index: idx + 1) }
            hasNext = next != nil
        }
        if let status = nextInfo?.likeStatus { likeDislike.setLikeStatus(status) }
        if let ch = nextInfo?.chapters, !ch.isEmpty {
            chapters = ch
            playerLog.notice("[chapters] applied \(ch.count) chapters for \(video.id)")
        } else {
            playerLog.notice("[chapters] none for \(video.id) (nextInfo chapters=\(nextInfo?.chapters.count ?? -1))")
        }

        // hasNext is now fully resolved (related videos + queue fallback). Update the
        // lock-screen now-playing info so nextTrackCommand.isEnabled reflects the real
        // state. Without this call the next/prev buttons only appear if hasNext was
        // already true during phase-1 (playlist videos); for home-feed autoplay the
        // buttons are permanently missing.
        updateNowPlayingInfo()

        } // end of non-inject related-videos branch


        // --- End cards ---
        if let saved = cached.endCards, !saved.isStale {
            playerLog.notice("cache HIT: endCards (skipping network)")
            endCards = saved.value
        } else if let staleCards = cached.endCards?.value {
            playerLog.notice("SWR: endCards stale — using cached, revalidating in background")
            endCards = staleCards
            let videoId = video.id
            Task(priority: .background) { [api = self.api] in
                if let fresh = try? await api.fetchEndCards(videoId: videoId) {
                    await VideoPreloadCache.shared.save(fresh, for: videoId)
                }
            }
        } else if !info.endCards.isEmpty {
            endCards = info.endCards
            playerLog.notice("endCards: \(info.endCards.count) from primary response")
            try await session.wait { await VideoPreloadCache.shared.save(info.endCards, for: video.id) }
        } else {
            do {
                let webCards = try await session.wait { try await self.api.fetchEndCards(videoId: video.id) }
                endCards = webCards
                playerLog.notice("endCards: \(webCards.count) from web client fallback")
                try await session.wait { await VideoPreloadCache.shared.save(webCards, for: video.id) }
            } catch {
                try session.check()
                playerLog.error("endCards fetch failed: \(error.localizedDescription)")
                endCards = []
            }
        }


        // --- Tracking URLs ---
        guard authGeneration == authSnapshotGeneration else {
            authTrackingTask?.cancel()
            tracker.setTrackingURLs(nil)
            playerLog.notice("discarded tracking URLs from superseded auth snapshot")
            return
        }
        let resolvedTrackingURLs: PlaybackTrackingURLs?
        if let cachedTracking = cachedTrackingURLs {
            resolvedTrackingURLs = cachedTracking
            playerLog.notice("cache HIT: trackingURLs")
        } else {
            let fresh = try await session.wait { await authTrackingTask?.value ?? info.trackingURLs }
            resolvedTrackingURLs = fresh
            let accepted = try await session.wait {
                await VideoPreloadCache.shared.save(tracking: fresh, for: video.id, generation: authGeneration)
            }
            guard accepted else {
                tracker.setTrackingURLs(nil)
                return
            }
        }
        guard !Task.isCancelled, authGeneration == authSnapshotGeneration else {
            tracker.setTrackingURLs(nil)
            return
        }
        tracker.setTrackingURLs(resolvedTrackingURLs)
        playerLog.notice("activeTrackingURLs resolved: \(resolvedTrackingURLs != nil ? "account-bound" : "none")")

        let neighbourIds = Array(relatedVideos.prefix(3).map(\.id))
        let sponsorCats = settings.activeSponsorCategories
        playerLog.notice("[prefetch] scheduling \(neighbourIds.count) neighbours")
        Task(priority: .background) {
            for videoId in neighbourIds {
                await VideoPreloadCache.shared.prefetch(videoId, categories: sponsorCats, priority: .neighbour)
            }
        }

    }
}
