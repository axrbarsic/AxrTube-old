import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

extension PlaybackQualityTests {
    private func qualityCapVideoURL(from formats: [VideoFormat], preferredMaxHeight: Int?) -> URL? {
        let videoOnly = formats.filter {
            $0.mimeType.hasPrefix("video/mp4") && !$0.mimeType.contains(", ") && $0.url != nil
        }
        func preferH264(_ lhs: VideoFormat, _ rhs: VideoFormat) -> Bool {
            let lH264 = lhs.mimeType.contains("avc1")
            let rH264 = rhs.mimeType.contains("avc1")
            if lH264 != rH264 { return lH264 }
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            return (lhs.bitrate ?? 0) > (rhs.bitrate ?? 0)
        }
        guard let maxH = preferredMaxHeight else {
            return videoOnly.sorted(by: preferH264).first?.url
        }
        let capped = videoOnly.filter { $0.height <= maxH }
        return capped.sorted(by: preferH264).first?.url
            ?? videoOnly.sorted(by: preferH264).first?.url
    }

    @Test func adaptiveComposition_qualityCapFiltersHigherFormats() {
        // 2160p VP9 has higher bitrate than 1080p H.264 — old logic picked 2160p even when user wanted 1080p.
        let url2160 = URL(string: "https://example.com/2160p.mp4")!
        let url1080 = URL(string: "https://example.com/1080p.mp4")!
        let formats = [
            VideoFormat(label: "2160p", width: 3840, height: 2160, fps: 30, mimeType: "video/mp4", url: url2160, bitrate: 20_000_000),
            VideoFormat(label: "1080p", width: 1920, height: 1080, fps: 30, mimeType: "video/mp4", url: url1080, bitrate: 8_000_000),
        ]
        let selectedURL = qualityCapVideoURL(from: formats, preferredMaxHeight: 1080)
        #expect(selectedURL == url1080, "Quality cap of 1080p should return 1080p even though 2160p has higher bitrate")
    }

    /// Regression test for the Android-client AV1 HTTP 403 bug.
    /// `qualityCapVideoURL` must prefer H.264 (avc1) over AV1 (av01) even when AV1 has
    /// higher bitrate, because Android-client AV1 streams require a pot token and 403.
    @Test func qualityCapVideoURL_prefersH264OverAV1_forAutoQuality() {
        let urlAV1_2160 = URL(string: "https://cdn.example.com/av1_2160p.mp4")!
        let urlH264_1080 = URL(string: "https://cdn.example.com/h264_1080p.mp4")!
        let formats = [
            VideoFormat(label: "2160p", width: 3840, height: 2160, fps: 30,
                        mimeType: "video/mp4; codecs=\"av01.0.12M.08\"",
                        url: urlAV1_2160, bitrate: 20_000_000),
            VideoFormat(label: "1080p", width: 1920, height: 1080, fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.640028\"",
                        url: urlH264_1080, bitrate: 8_000_000),
        ]
        // Auto quality (nil cap): H.264 1080p must win over AV1 2160p.
        let selected = qualityCapVideoURL(from: formats, preferredMaxHeight: nil)
        #expect(selected == urlH264_1080,
                "H.264 must be preferred over AV1 to avoid Android-client HTTP 403")
    }

    @Test func qualityCapVideoURL_picksHighestH264WhenMultipleAvailable() {
        let url1080 = URL(string: "https://cdn.example.com/h264_1080p.mp4")!
        let url720  = URL(string: "https://cdn.example.com/h264_720p.mp4")!
        let urlAV1  = URL(string: "https://cdn.example.com/av1_2160p.mp4")!
        let formats = [
            VideoFormat(label: "2160p", width: 3840, height: 2160, fps: 30,
                        mimeType: "video/mp4; codecs=\"av01.0.12M.08\"",
                        url: urlAV1, bitrate: 20_000_000),
            VideoFormat(label: "1080p", width: 1920, height: 1080, fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.640028\"",
                        url: url1080, bitrate: 8_000_000),
            VideoFormat(label: "720p",  width: 1280, height: 720,  fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.4d401f\"",
                        url: url720,  bitrate: 4_000_000),
        ]
        let selected = qualityCapVideoURL(from: formats, preferredMaxHeight: nil)
        #expect(selected == url1080,
                "Among H.264 formats, the highest resolution (1080p) must be picked")
    }

    @Test func qualityCapVideoURL_fallsBackToAV1WhenNoH264Available() {
        let urlAV1_2160 = URL(string: "https://cdn.example.com/av1_2160p.mp4")!
        let urlAV1_1080 = URL(string: "https://cdn.example.com/av1_1080p.mp4")!
        let formats = [
            VideoFormat(label: "2160p", width: 3840, height: 2160, fps: 30,
                        mimeType: "video/mp4; codecs=\"av01.0.12M.08\"",
                        url: urlAV1_2160, bitrate: 20_000_000),
            VideoFormat(label: "1080p", width: 1920, height: 1080, fps: 30,
                        mimeType: "video/mp4; codecs=\"av01.0.09M.08\"",
                        url: urlAV1_1080, bitrate: 8_000_000),
        ]
        // When only AV1 is available, picks the best (highest resolution) AV1.
        let selected = qualityCapVideoURL(from: formats, preferredMaxHeight: nil)
        #expect(selected == urlAV1_2160,
                "When no H.264 is available, highest-resolution AV1 should be picked")
    }

    /// Mirror of PlaybackQualityManager.deduplicatedVideoFormats used to validate the
    /// shared algorithm without importing the full app target.
    private func deduplicatedVideoFormats(_ formats: [VideoFormat]) -> [VideoFormat] {
        let candidates = formats.filter {
            $0.url != nil && $0.height > 0 && $0.mimeType.hasPrefix("video/mp4")
        }
        return candidates.sorted(by: {
            if $0.height != $1.height { return $0.height > $1.height }
            if $0.fps != $1.fps { return $0.fps > $1.fps }
            let lhsH264 = $0.mimeType.contains("avc1")
            let rhsH264 = $1.mimeType.contains("avc1")
            if lhsH264 != rhsH264 { return lhsH264 }
            return ($0.bitrate ?? 0) > ($1.bitrate ?? 0)
        })
    }

    /// VP9/WebM formats must be excluded from the quality picker.
    /// AVFoundation cannot decode VP9/WebM on iOS; YouTube VP9 DASH URLs
    /// return HTTP 403, causing quality switches to hang in .unknown status forever.
    @Test func deduplicatedVideoFormats_excludesVP9WebM() {
        let mp4URL  = URL(string: "https://r1.example.com/144p.mp4")!
        let webmURL = URL(string: "https://r2.example.com/144p.webm")!
        let formats = [
            VideoFormat(label: "144p",    width: 256, height: 144, fps: 15,
                        mimeType: "video/mp4; codecs=\"avc1.4d400c\"",
                        url: mp4URL, bitrate: 100_000),
            VideoFormat(label: "144p VP9", width: 256, height: 144, fps: 30,
                        mimeType: "video/webm; codecs=\"vp09.00.10.08\"",
                        url: webmURL, bitrate: 120_000),
        ]
        let result = deduplicatedVideoFormats(formats)
        #expect(result.count == 1, "VP9/WebM must be excluded from the quality picker")
        #expect(result.first?.url == mp4URL, "Only the H.264 MP4 format must survive")
    }

    /// H.264 and AV1 at the same height are BOTH shown as separate picker entries.
    /// The picker labels them distinctly ("144p H.264", "144p AV1"), and tapping either
    /// selects that specific codec's URL for playback.
    @Test func deduplicatedVideoFormats_showsBothH264AndAV1AtSameHeight() {
        let mp4URL = URL(string: "https://r1.example.com/144p_h264.mp4")!
        let av1URL = URL(string: "https://r2.example.com/144p_av1.mp4")!
        let formats = [
            VideoFormat(label: "144p", width: 256, height: 144, fps: 15,
                        mimeType: "video/mp4; codecs=\"avc1.4d400c\"",
                        url: mp4URL, bitrate: 100_000),
            VideoFormat(label: "144p", width: 256, height: 144, fps: 30,
                        mimeType: "video/mp4; codecs=\"av01.0.00M.08\"",
                        url: av1URL, bitrate: 120_000),
        ]
        let result = deduplicatedVideoFormats(formats)
        #expect(result.count == 2, "Both H.264 and AV1 at 144p must appear as separate picker entries")
        let urls = result.map(\.url)
        #expect(urls.contains(mp4URL), "H.264 entry must be present")
        #expect(urls.contains(av1URL), "AV1 entry must be present")
    }

    /// At the same height and fps, H.264 sorts first (before AV1/other codecs).
    @Test func deduplicatedVideoFormats_sortsH264BeforeAV1_sameFps() {
        let mp4H264URL = URL(string: "https://r1.example.com/1080p_h264.mp4")!
        let mp4AV1URL  = URL(string: "https://r2.example.com/1080p_av1.mp4")!
        let formats = [
            VideoFormat(label: "1080p", width: 1920, height: 1080, fps: 30,
                        mimeType: "video/mp4; codecs=\"av01.0.09M.08\"",
                        url: mp4AV1URL, bitrate: 7_000_000),
            VideoFormat(label: "1080p", width: 1920, height: 1080, fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.640028\"",
                        url: mp4H264URL, bitrate: 8_000_000),
        ]
        let result = deduplicatedVideoFormats(formats)
        #expect(result.count == 2, "Both codecs must appear")
        #expect(result.first?.url == mp4H264URL, "H.264 must sort before AV1 at the same height and fps")
    }

    /// Formats without a URL or with height=0 must be excluded even if they are video/mp4.
    @Test func deduplicatedVideoFormats_excludesFormatsWithNilUrlOrZeroHeight() {
        let validURL = URL(string: "https://example.com/720p.mp4")!
        let formats = [
            VideoFormat(label: "720p", width: 1280, height: 720, fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.4d401f\"",
                        url: validURL, bitrate: 4_000_000),
            VideoFormat(label: "??", width: 0, height: 0, fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.4d401f\"",
                        url: URL(string: "https://example.com/0p.mp4")!, bitrate: 1_000),
        ]
        let result = deduplicatedVideoFormats(formats)
        #expect(result.count == 1)
        #expect(result.first?.url == validURL, "Zero-height entries must be excluded")
    }

    @Test func selectBestVideoFormat_returnsNilForEmptyFormats() {
        let result = qualityCapVideoURL(from: [], preferredMaxHeight: nil)
        #expect(result == nil, "Empty format list must return nil")
    }

    @Test func selectBestVideoFormat_ignoresNonMP4Formats() {
        let hlsURL = URL(string: "https://example.com/master.m3u8")!
        let mp4URL = URL(string: "https://example.com/1080p.mp4")!
        let formats = [
            VideoFormat(label: "1080p HLS", width: 1920, height: 1080, fps: 30,
                        mimeType: "application/x-mpegURL", url: hlsURL, bitrate: 8_000_000),
            VideoFormat(label: "1080p MP4", width: 1920, height: 1080, fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.640028\"",
                        url: mp4URL, bitrate: 8_000_000),
        ]
        let result = qualityCapVideoURL(from: formats, preferredMaxHeight: nil)
        #expect(result == mp4URL, "Non-mp4 formats (HLS, WebM, etc.) must be excluded from adaptive selection")
    }

    @Test func selectBestVideoFormat_fallsBackWhenCapExcludesAll() {
        // Cap is 480p but only 1080p and 720p are available — fall back to best available.
        let url720 = URL(string: "https://example.com/720p.mp4")!
        let url1080 = URL(string: "https://example.com/1080p.mp4")!
        let formats = [
            VideoFormat(label: "1080p", width: 1920, height: 1080, fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.640028\"",
                        url: url1080, bitrate: 8_000_000),
            VideoFormat(label: "720p",  width: 1280, height: 720,  fps: 30,
                        mimeType: "video/mp4; codecs=\"avc1.4d401f\"",
                        url: url720,  bitrate: 4_000_000),
        ]
        let result = qualityCapVideoURL(from: formats, preferredMaxHeight: 480)
        #expect(result == url1080, "When cap excludes all formats, fall back to highest available")
    }
}
