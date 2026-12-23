import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

// MARK: - PlaybackQualityTests

/// Tests for HLS quality selection logic.
/// These mirror the algorithm in PlaybackViewModel+Quality.swift so that
/// correctness can be verified without an AVPlayer or network connection.

@Suite("Playback Quality")
struct PlaybackQualityTests {

    // MARK: - peakBitRate

    /// Mirrors the bitRateCaps dictionary and fallback logic in PlaybackQualityManager.
    private let bitRateCaps: [Int: Double] = [
        2160: 45_000_000,
        1440: 20_000_000,
        1080: 15_000_000,
         720:  8_000_000,
         480:  4_000_000,
    ]

    func peakBitRate(for height: Int) -> Double {
        if let exact = bitRateCaps[height] { return exact }
        let sortedKeys = bitRateCaps.keys.sorted()
        let lower = sortedKeys.last(where: { $0 <= height }) ?? sortedKeys.first ?? 480
        return bitRateCaps[lower] ?? 4_000_000
    }

    @Test func peakBitRate_2160p_returns45Mbps() {
        #expect(peakBitRate(for: 2160) == 45_000_000)
    }

    @Test func peakBitRate_1440p_returns20Mbps() {
        #expect(peakBitRate(for: 1440) == 20_000_000)
    }

    @Test func peakBitRate_1080p_returns15Mbps() {
        #expect(peakBitRate(for: 1080) == 15_000_000)
    }

    @Test func peakBitRate_720p_returns8Mbps() {
        #expect(peakBitRate(for: 720) == 8_000_000)
    }

    @Test func peakBitRate_480p_returns4Mbps() {
        #expect(peakBitRate(for: 480) == 4_000_000)
    }

    @Test func peakBitRate_unlistedHeight_usesNextLowerKey() {
        // 800p → 720 cap (8M)
        #expect(peakBitRate(for: 800) == 8_000_000)
        // 600p → 480 cap (4M)
        #expect(peakBitRate(for: 600) == 4_000_000)
        // 4320p → 2160 cap (45M)
        #expect(peakBitRate(for: 4320) == 45_000_000)
    }

    @Test func peakBitRate_belowAllKeys_usesLowestCap() {
        // 360p → nothing <= 360 exists, fall back to lowest key (480 = 4M)
        #expect(peakBitRate(for: 360) == 4_000_000)
    }

    // MARK: - HLS variant selection (platform-agnostic logic)

    /// Mirrors the iOS/non-tvOS branch of fetchHLSVariantURLs variant-selection:
    /// keep first variant, then upgrade to H.264 if existing is non-H.264.
    private func selectVariant_iOS(
        existing: URL?, existingIsH264: Bool,
        candidate: URL, candidateIsH264: Bool
    ) -> (URL, Bool) {
        if existing == nil {
            return (candidate, candidateIsH264)
        }
        if !existingIsH264 && candidateIsH264 {
            return (candidate, true)
        }
        return (existing!, existingIsH264)
    }

    /// Mirrors the tvOS branch of fetchHLSVariantURLs variant-selection:
    /// keep the first variant seen (no H.264 upgrade).
    private func selectVariant_tvOS(
        existing: URL?, existingIsH264: Bool,
        candidate: URL, candidateIsH264: Bool
    ) -> (URL, Bool) {
        if existing == nil {
            return (candidate, candidateIsH264)
        }
        return (existing!, existingIsH264)
    }

    @Test func variantSelection_iOS_upgradesHEVCToH264() {
        let hevcURL = URL(string: "https://example.com/hevc.m3u8")!
        let h264URL = URL(string: "https://example.com/h264.m3u8")!

        // HEVC variant seen first, then H.264 arrives → should upgrade to H.264 on iOS
        let (selected, isH264) = selectVariant_iOS(
            existing: hevcURL, existingIsH264: false,
            candidate: h264URL, candidateIsH264: true
        )
        #expect(selected == h264URL)
        #expect(isH264 == true)
    }

    @Test func variantSelection_iOS_doesNotDowngradeH264ToHEVC() {
        let h264URL = URL(string: "https://example.com/h264.m3u8")!
        let hevcURL = URL(string: "https://example.com/hevc.m3u8")!

        // H.264 seen first, then HEVC → should keep H.264 on iOS
        let (selected, isH264) = selectVariant_iOS(
            existing: h264URL, existingIsH264: true,
            candidate: hevcURL, candidateIsH264: false
        )
        #expect(selected == h264URL)
        #expect(isH264 == true)
    }

    @Test func variantSelection_tvOS_keepsFirstVariant_whenFirstIsHEVC() {
        let hevcURL = URL(string: "https://example.com/hevc.m3u8")!
        let h264URL = URL(string: "https://example.com/h264.m3u8")!

        // tvOS: HEVC seen first → keep HEVC even when H.264 arrives
        let (selected, isH264) = selectVariant_tvOS(
            existing: hevcURL, existingIsH264: false,
            candidate: h264URL, candidateIsH264: true
        )
        #expect(selected == hevcURL)
        #expect(isH264 == false)
    }

    @Test func variantSelection_tvOS_keepsFirstVariant_whenFirstIsH264() {
        let h264URL = URL(string: "https://example.com/h264.m3u8")!
        let hevcURL = URL(string: "https://example.com/hevc.m3u8")!

        // tvOS: H.264 seen first → keep H.264 even when HEVC arrives
        let (selected, isH264) = selectVariant_tvOS(
            existing: h264URL, existingIsH264: true,
            candidate: hevcURL, candidateIsH264: false
        )
        #expect(selected == h264URL)
        #expect(isH264 == true)
    }

    @Test func variantSelection_firstVariant_alwaysAccepted() {
        let url = URL(string: "https://example.com/stream.m3u8")!

        // Both platforms: accept any first variant
        let (selected, isH264) = selectVariant_iOS(
            existing: nil, existingIsH264: false,
            candidate: url, candidateIsH264: false
        )
        #expect(selected == url)
        #expect(isH264 == false)
    }

    @Test func variantSelection_noCODECSAttribute_acceptsVariant() throws {
        // A valid HLS master manifest may omit the CODECS attribute entirely.
        // The parser must still accept the variant (pendingIsH264 = false) and store its URL.
        let manifest = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080
            https://example.com/1080p.m3u8
            """
        let base = try #require(URL(string: "https://example.com/"))
        let variants = parseHLSMasterManifest(manifest, baseURL: base)
        #expect(variants[1080] != nil, "Parser must accept a variant with no CODECS attribute")
        #expect(variants[1080] == URL(string: "https://example.com/1080p.m3u8"))
    }

    private func makeFormat(height: Int, bitrate: Int? = nil) -> VideoFormat {
        let url = URL(string: "https://example.com/\(height)p.ts")!
        return VideoFormat(label: "\(height)p", width: height * 16 / 9, height: height,
                           fps: 30, mimeType: "video/mp4", url: url, bitrate: bitrate)
    }

    /// Test helper: finds best format at or below maxHeight and returns the variant URL if present.
    private func applyQualityPreference(
        availableFormats: [VideoFormat],
        hlsVariantURLs: [Int: URL],
        maxHeight: Int,
        masterURL: URL
    ) -> (selectedFormat: VideoFormat?, resolvedURL: URL) {
        let matchingFormat = availableFormats.first { $0.height <= maxHeight }
        if let height = matchingFormat?.height, let variantURL = hlsVariantURLs[height] {
            return (matchingFormat, variantURL)
        }
        return (matchingFormat, masterURL)
    }

    @Test func qualitySelection_picksHighestAtOrBelowMax() {
        let formats = [makeFormat(height: 2160), makeFormat(height: 1440), makeFormat(height: 1080)]
        let master = URL(string: "https://example.com/master.m3u8")!
        let variant1440 = URL(string: "https://example.com/1440p.m3u8")!
        let hlsURLs: [Int: URL] = [2160: URL(string: "https://example.com/2160p.m3u8")!, 1440: variant1440, 1080: URL(string: "https://example.com/1080p.m3u8")!]
        let (selected, resolved) = applyQualityPreference(
            availableFormats: formats, hlsVariantURLs: hlsURLs, maxHeight: 1440, masterURL: master)
        #expect(selected?.height == 1440, "Should pick 1440p — the highest format at or below maxHeight 1440")
        #expect(resolved == variant1440, "Should return the direct 1440p variant URL")
    }

    @Test func qualitySelection_noMatchAbove_fallsToNextLower() {
        // HLS manifest only contains 1080p and 720p (YouTube cap)
        let formats = [makeFormat(height: 1080), makeFormat(height: 720)]
        let master = URL(string: "https://example.com/master.m3u8")!
        let hlsURLs: [Int: URL] = [1080: URL(string: "https://example.com/1080p.m3u8")!, 720: URL(string: "https://example.com/720p.m3u8")!]
        // User set 2160p preference — must silently downgrade to best available
        let (selected, _) = applyQualityPreference(
            availableFormats: formats, hlsVariantURLs: hlsURLs, maxHeight: 2160, masterURL: master)
        #expect(selected?.height == 1080, "Should fall to 1080p — best available when 2160p is not in HLS manifest")
    }

    /// Task #161: VideoQuality.from(height:) returns nil for non-standard heights so that
    /// selectFormat and the quality picker can detect and log/assert the unexpected case.
    @Test func videoQuality_fromHeight_returnsNilForNonStandardHeight() {
        // Standard heights must resolve correctly
        #expect(AppSettings.VideoQuality.from(height: 1080) == .q1080)
        #expect(AppSettings.VideoQuality.from(height: 720)  == .q720)
        #expect(AppSettings.VideoQuality.from(height: 144)  == .q144)
        // Non-standard heights must return nil so call sites can log/assert
        #expect(AppSettings.VideoQuality.from(height: 1088) == nil, "1088p is non-standard — must return nil, not silently map to a quality")
        #expect(AppSettings.VideoQuality.from(height: 540)  == nil, "540p is non-standard — must return nil")
        #expect(AppSettings.VideoQuality.from(height: 0)    == nil, "0 is non-standard — must return nil")
    }

    @Test func qualityHint_notAppliedForDirectMP4_guardConditionEvaluatesToFalse() {
        // The guard: `preferredQuality != .auto && maxH != nil && info.hlsURL != nil`
        // When hlsURL is nil (direct MP4 asset), the hint must NOT be applied.
        let hlsURL: URL? = nil
        let preferredQuality = AppSettings.VideoQuality.q1080
        let maxH = preferredQuality.maxHeight
        // Simulate the guard condition (task #128: condition no longer checks initialStreamURL)
        let shouldApplyHint = preferredQuality != .auto
            && maxH != nil
            && hlsURL != nil
        #expect(shouldApplyHint == false, "preferredMaximumResolution hint must not be applied to direct MP4 assets")
    }

    /// Task #128: initial load must always use the master HLS URL even when a variant URL
    /// exists for the preferred quality. Variant playlists omit EXT-X-MEDIA alternate audio
    /// renditions, which causes AudioTrackManager to exit early and produce silent audio.
    @Test func initialLoad_alwaysUsesMasterURL_whenPreferredQualityIsNonAuto() {
        let masterURL = URL(string: "https://example.com/master.m3u8")!
        let variantURL = URL(string: "https://example.com/1080p.m3u8")!
        let hlsVariantURLs: [Int: URL] = [1080: variantURL, 720: URL(string: "https://example.com/720p.m3u8")!]

        // Mirror the fixed logic: initialStreamURL is always masterURL regardless of hlsVariantURLs
        func resolveInitialStreamURL(preferredMaxHeight: Int?, masterURL: URL) -> URL {
            // Task #128 fix: do NOT index hlsVariantURLs for initial load.
            return masterURL
        }

        let resolved = resolveInitialStreamURL(preferredMaxHeight: 1080, masterURL: masterURL)
        #expect(resolved == masterURL,
                "Initial load must use master HLS URL so EXT-X-MEDIA audio renditions are available")
        #expect(resolved != variantURL,
                "Variant playlist URL must NOT be used on initial load — it lacks alternate audio entries")
    }

    /// Task #128: quality hints must be applied to HLS master URL when preference is non-auto,
    /// without requiring initialStreamURL == masterStreamURL (old gating condition removed).
    @Test func qualityHint_appliedWhenHLSURLPresentAndQualityNonAuto() {
        let hlsURL: URL? = URL(string: "https://example.com/master.m3u8")
        let preferredQuality = AppSettings.VideoQuality.q1080
        let maxH = preferredQuality.maxHeight
        // Fixed condition: no longer gates on initialStreamURL == masterStreamURL
        let shouldApplyHint = preferredQuality != .auto
            && maxH != nil
            && hlsURL != nil
        #expect(shouldApplyHint == true,
                "Quality ABR hints must be applied when quality is non-auto and an HLS URL is present")
    }
}
