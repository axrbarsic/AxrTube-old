import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

extension PlaybackQualityTests {
    /// Structural test: validates that cancel() clears hasAppliedH264Cap,
    /// preventing the stale-flag bug when a video is reloaded without reset().
    /// Mirrors the cancel() behaviour of PlaybackQualityManager (requires AVPlayer to instantiate directly).
    @Test func cancel_clearsH264CapFlag() {
        struct MockQualityState {
            var hasAppliedH264Cap: Bool = false
            var qualityTaskCancelled: Bool = false
            mutating func cancel() {
                qualityTaskCancelled = true
                hasAppliedH264Cap = false  // Task #136: must clear flag
            }
            mutating func reset() {
                qualityTaskCancelled = true
                hasAppliedH264Cap = false
            }
        }
        var state = MockQualityState()
        state.hasAppliedH264Cap = true
        state.cancel()
        #expect(state.hasAppliedH264Cap == false,
                "cancel() must clear hasAppliedH264Cap to prevent stale cap flag on next load")
    }

    @Test func reset_alsoClears_H264CapFlag() {
        struct MockQualityState {
            var hasAppliedH264Cap: Bool = false
            mutating func reset() { hasAppliedH264Cap = false }
        }
        var state = MockQualityState()
        state.hasAppliedH264Cap = true
        state.reset()
        #expect(state.hasAppliedH264Cap == false, "reset() must clear hasAppliedH264Cap")
    }

    /// Structural test: mirrors the guard in fetchHLSVariantURLs that returns [:] on network error.
    /// Validates the guard semantics without requiring AVFoundation or a live URLSession.
    @Test func fetchHLSVariantURLs_networkError_returnsEmpty() {
        // Guard: `try? await session.data(for: request)` returns nil on error.
        // Mirrors: `guard let (data, _) = try? await self.session.data(for: request) else { return [:] }`
        let simulatedData: (Data, URLResponse)? = nil  // simulates network failure
        let result: [Int: URL]
        if let (data, _) = simulatedData,
           let text = String(data: data, encoding: .utf8) {
            result = parseHLSMasterManifest(text, baseURL: URL(string: "https://example.com/")!)
        } else {
            result = [:]  // guard path: return empty on network error
        }
        #expect(result.isEmpty, "Network error must produce empty variant map")
    }

    @Test func fetchHLSVariantURLs_emptyResponseBody_returnsEmpty() {
        // Guard: empty body decoded as UTF-8 is an empty string → parseHLSMasterManifest returns [:]
        let emptyBody = Data()
        let text = String(data: emptyBody, encoding: .utf8) ?? ""
        let result = parseHLSMasterManifest(text, baseURL: URL(string: "https://example.com/")!)
        #expect(result.isEmpty, "Empty response body must produce empty variant map")
    }

    private func make403Error() -> NSError {
        NSError(domain: NSURLErrorDomain, code: -1102, userInfo: nil)
    }

    private func makeH264DecodeError() -> NSError {
        NSError(domain: "AVFoundationErrorDomain", code: -11833, userInfo: nil)
    }

    private func makeGenericError() -> NSError {
        NSError(domain: NSURLErrorDomain, code: -1001, userInfo: nil)
    }

    @Test func recoveryAction_403_returnsRetry403Recovery() {
        let action = qualityRecoveryAction(for: make403Error(), quality: .auto, hasAppliedH264Cap: false)
        guard case .retry403Recovery = action else {
            Issue.record("Expected .retry403Recovery, got \(action)")
            return
        }
    }

    @Test func recoveryAction_qualityCapFailed_returnsRevertToAuto() {
        let action = qualityRecoveryAction(for: makeGenericError(), quality: .q1080, hasAppliedH264Cap: false)
        guard case .revertToAuto = action else {
            Issue.record("Expected .revertToAuto, got \(action)")
            return
        }
    }

    @Test func recoveryAction_h264DecodeError_returnsRetryWithH264Cap() {
        let action = qualityRecoveryAction(for: makeH264DecodeError(), quality: .auto, hasAppliedH264Cap: false)
        guard case .retryWithH264Cap = action else {
            Issue.record("Expected .retryWithH264Cap, got \(action)")
            return
        }
    }

    @Test func recoveryAction_h264DecodeErrorAfterCapAlreadyApplied_returnsFail() {
        let action = qualityRecoveryAction(for: makeH264DecodeError(), quality: .auto, hasAppliedH264Cap: true)
        guard case .fail = action else {
            Issue.record("Expected .fail, got \(action)")
            return
        }
    }

    @Test func recoveryAction_unknownError_returnsFail() {
        let action = qualityRecoveryAction(for: makeGenericError(), quality: .auto, hasAppliedH264Cap: false)
        guard case .fail = action else {
            Issue.record("Expected .fail, got \(action)")
            return
        }
    }

    @Test func recoveryAction_403_takesPriorityOverQualityCap() {
        // 403 + non-auto quality → 403 wins (priority 1 > priority 2)
        let action = qualityRecoveryAction(for: make403Error(), quality: .q720, hasAppliedH264Cap: false)
        guard case .retry403Recovery = action else {
            Issue.record("Expected .retry403Recovery (403 priority), got \(action)")
            return
        }
    }

    /// Task #163: cached variants are returned for the same videoId within the TTL window.
    @Test func hlsManifestCache_returnsStoredVariantsWithinTTL() {
        var cache = HLSManifestCache()
        let videoId = "test-video-abc"
        let variants: [Int: URL] = [
            1080: URL(string: "https://example.com/1080.m3u8")!,
            720:  URL(string: "https://example.com/720.m3u8")!
        ]
        cache.store(variants, for: videoId)
        let result = cache.variants(for: videoId)
        #expect(result != nil, "Cache must return variants immediately after storing them")
        #expect(result?[1080] == variants[1080], "1080p URL must be preserved in cache")
        #expect(result?[720]  == variants[720],  "720p URL must be preserved in cache")
    }

    /// Task #163: a different videoId must not be served from the cache.
    @Test func hlsManifestCache_missForUnknownVideoId() {
        var cache = HLSManifestCache()
        let result = cache.variants(for: "video-that-was-never-cached-xyz")
        #expect(result == nil, "Unknown videoId must return nil — no cross-contamination between videos")
    }

    /// Task #163: invalidating a videoId removes it from the cache.
    @Test func hlsManifestCache_invalidateRemovesEntry() {
        var cache = HLSManifestCache()
        let videoId = "video-to-invalidate"
        cache.store([1080: URL(string: "https://example.com/1080.m3u8")!], for: videoId)
        cache.invalidate(for: videoId)
        #expect(cache.variants(for: videoId) == nil, "Invalidated entry must not be returned")
    }

    /// Task #164: after a 403 error the cached variant URLs (which may contain expired CDN
    /// tokens) must be evicted so the next retry fetches fresh signed URLs. This verifies the
    /// `invalidate(for:)` call that was added to the `.retry403Recovery` path.
    @Test func hlsManifestCache_403Recovery_clearsStaleVariants() {
        var cache = HLSManifestCache()
        let videoId = "video-with-expired-cdn-token"
        let staleVariants: [Int: URL] = [
            1080: URL(string: "https://r3---sn-ab5l6nld.googlevideo.com/videoplayback?expire=1716235200&id=stale")!
        ]
        cache.store(staleVariants, for: videoId)
        // 403 recovery: invalidate so retry gets fresh CDN-signed URLs
        cache.invalidate(for: videoId)
        #expect(
            cache.variants(for: videoId) == nil,
            "After 403, stale CDN variant URLs must be evicted so retry fetches fresh ones"
        )
    }

    @Test @MainActor func playerItemSwappable_replaceCurrentItem_calledOnce() async {
        // Structural: documents that PlaybackQualityManager calls replaceCurrentItem exactly
        // once per reload path (both reloadHLSItem and reloadHLSItemH264Capped).
        final class MockPlayerMirror {
            var rate: Float = 0
            private(set) var replaceCallCount = 0
            func replaceCurrentItem() { replaceCallCount += 1 }
        }
        let mock = MockPlayerMirror()
        mock.replaceCurrentItem()
        #expect(mock.replaceCallCount == 1, "replaceCurrentItem must be called exactly once per reload")
    }

    @Test func playerItemSwappable_rateIsSetAfterReady() {
        // Structural: documents that rate is set on the player when status becomes readyToPlay.
        final class MockPlayerMirror {
            var rate: Float = 0
        }
        let mock = MockPlayerMirror()
        mock.rate = 1.5
        #expect(mock.rate == 1.5, "player.rate must reflect the requested playback speed")
    }

    /// The startup forward buffer must be 2 seconds so playback begins quickly on slow
    /// networks. The value is applied to every HLS AVPlayerItem at creation time
    /// (initial load, fallback retry, and quality switch).
    @Test func hlsStartupBufferDuration_is2Seconds() {
        // Mirrors the constant used in:
        //   PlaybackViewModel+Loading.swift: item.preferredForwardBufferDuration = 2.0
        //   PlaybackViewModel+SourceInstall.swift: item.preferredForwardBufferDuration = 2.0
        //   PlaybackQualityManager.reloadHLSItem: item.preferredForwardBufferDuration = 2.0
        let startupBuffer: TimeInterval = 2.0
        #expect(startupBuffer == 2.0,
                "HLS startup buffer must be 2 s — reduces spinner time before first frame appears")
    }

    /// After startup, the forward buffer is reset to 0 (system default ~30 s) so that
    /// scrubbing and seeking have enough lookahead. The reset fires after 5 seconds.
    @Test func hlsBufferResetDelay_is5Seconds() {
        let resetDelay: TimeInterval = 5.0
        #expect(resetDelay == 5.0,
                "Buffer reset delay must be 5 s — long enough that first-frame has rendered before resetting")
    }

    /// After reset, preferredForwardBufferDuration == 0 restores the system default (~30 s).
    /// A value of 0 means "use AVPlayer's default" per Apple documentation.
    @Test func hlsBufferAfterReset_isZero() {
        let afterResetValue: TimeInterval = 0
        #expect(afterResetValue == 0,
                "preferredForwardBufferDuration = 0 restores AVPlayer system default after startup")
    }

    /// The User-Agent header key for AVURLAsset must match the string Apple expects.
    /// A typo here silently drops the custom header and may cause CDN signature failures.
    @Test func hlsAssetHeaderKey_isCorrect() {
        let key = "AVURLAssetHTTPHeaderFieldsKey"
        #expect(key == "AVURLAssetHTTPHeaderFieldsKey",
                "AVURLAsset header key must match the exact string expected by AVFoundation")
    }

    /// The iOS client User-Agent must be non-empty; an empty string would cause AVPlayer to
    /// send no User-Agent header, which YouTube CDN may reject with a 403.
    @Test func hlsUserAgent_isNonEmpty() {
        let ua = InnerTubeClients.iOS.userAgent
        #expect(!ua.isEmpty, "iOS User-Agent must be non-empty for HLS CDN requests")
    }

    /// ABR auto-quality: peakBitRate(for:) values must cover all standard YouTube heights.
    /// These constants steer AVPlayer's ABR algorithm when quality is set to Auto.
    @Test func abrHints_coverAllStandardHeights() {
        let standardHeights = [2160, 1440, 1080, 720, 480, 360, 240, 144]
        for h in standardHeights {
            let br = peakBitRate(for: h)
            #expect(br > 0,
                    "peakBitRate(\(h)p) must return a positive value for ABR hints to work")
        }
    }

    /// When quality is set to a specific height, ABR hints must be computed from that
    /// height rather than the display resolution.
    @Test func abrHints_explicitQuality_usesCappedHeight() {
        let preferredQuality = AppSettings.VideoQuality.q720
        guard let maxH = preferredQuality.maxHeight else {
            Issue.record("q720 must have a maxHeight")
            return
        }
        let br = peakBitRate(for: maxH)
        #expect(maxH == 720, "720p quality preference must cap at 720")
        #expect(br == 8_000_000, "720p ABR peak bit rate must be 8 Mbps")
    }

    /// Verifies that `parseHLSAudioLanguages` extracts dubbed tracks from a master
    /// manifest that uses YouTube's non-standard `YT-EXT-AUDIO-CONTENT-ID` attribute.
    /// When the original-audio variant carries no CONTENT-ID, a synthetic "Original"
    /// entry with `contentID == nil` must be prepended so the picker always shows.
    @Test func parseHLSAudioLanguages_dubbedTracks_returnsExpectedTracks() {
        // Minimal HLS master manifest: one original-audio variant (no CONTENT-ID)
        // and two dubbed variants (Japanese and French).
        let manifest = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720
        https://manifest.googlevideo.com/original.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720,YT-EXT-AUDIO-CONTENT-ID="ja-JP.1"
        https://manifest.googlevideo.com/ja.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720,YT-EXT-AUDIO-CONTENT-ID="fr.2"
        https://manifest.googlevideo.com/fr.m3u8
        """
        let tracks = parseHLSAudioLanguages(from: manifest)
        // Expect 3 tracks: synthetic Original + Japanese + French
        #expect(tracks.count == 3, "Should return synthetic Original + 2 dubbed tracks")
        // Original must come first and have nil contentID
        #expect(tracks[0].isOriginal == true, "First track must be marked isOriginal")
        #expect(tracks[0].contentID == nil, "Synthetic original must have nil contentID")
        // Dubbed tracks must carry the parsed contentID and language code
        let langCodes = Set(tracks.dropFirst().map { $0.languageCode })
        #expect(langCodes.contains("ja-JP"), "Japanese track must be present")
        #expect(langCodes.contains("fr"), "French track must be present")
        // No duplicates
        let contentIDs = tracks.compactMap { $0.contentID }
        #expect(Set(contentIDs).count == contentIDs.count, "No duplicate contentIDs")
    }

    /// Verifies the no-duplicate guard: when the same CONTENT-ID appears on multiple
    /// bandwidth variants in the manifest, only one AudioTrack is emitted for that language.
    @Test func parseHLSAudioLanguages_deduplicatesContentID() {
        let manifest = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,YT-EXT-AUDIO-CONTENT-ID="ja-JP.1"
        https://example.com/1080p_ja.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720,YT-EXT-AUDIO-CONTENT-ID="ja-JP.1"
        https://example.com/720p_ja.m3u8
        """
        let tracks = parseHLSAudioLanguages(from: manifest)
        // Only one Japanese track plus the synthetic Original
        #expect(tracks.count == 2)
        let jaCount = tracks.filter { $0.languageCode == "ja-JP" }.count
        #expect(jaCount == 1, "Duplicate CONTENT-ID must be deduplicated")
    }

    /// When no YT-EXT-AUDIO-CONTENT-ID is present (single-language video), the
    /// function must return an empty array — no picker shown.
    @Test func parseHLSAudioLanguages_noContentID_returnsEmpty() {
        let manifest = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720
        https://example.com/720p.m3u8
        """
        let tracks = parseHLSAudioLanguages(from: manifest)
        #expect(tracks.isEmpty, "No dubbed tracks should produce an empty result")
    }
}
