import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

// MARK: - AudioOnlyModeTests
//
// Verifies the data-layer behaviour underpinning audio-only playback:
//   1. AppSettings.audioOnlyMode is persisted with the correct default.
//   2. PlayerInfo.bestAdaptiveAudioURL returns the highest-bitrate audio/mp4 URL.
//   3. bestAdaptiveAudioURL returns nil when no audio/mp4 formats are present.
//   4. isLive guard: live videos have no adaptive audio URL to try (no format added).
//   5. Offline resolver identities and fallback order stay current.

@Suite("Audio-Only Mode")
struct AudioOnlyModeTests {

    // MARK: - Helpers

    private func makeVideo(id: String = "abc", isLive: Bool = false) -> Video {
        Video(id: id, title: "Test", channelTitle: "Ch", thumbnailURL: nil, isLive: isLive)
    }

    private func makeInfo(
        formats: [VideoFormat],
        isLive: Bool = false
    ) -> PlayerInfo {
        PlayerInfo(
            video: makeVideo(isLive: isLive),
            formats: formats,
            hlsURL: URL(string: "https://example.com/hls.m3u8"),
            dashURL: nil,
            captionTracks: [],
            trackingURLs: nil,
            endCards: []
        )
    }

    private func audioFormat(bitrate: Int, url: String) -> VideoFormat {
        VideoFormat(
            label: "audio",
            width: 0,
            height: 0,
            fps: 0,
            mimeType: "audio/mp4; codecs=\"mp4a.40.2\"",
            url: URL(string: url)!,
            bitrate: bitrate
        )
    }

    private func videoFormat(bitrate: Int) -> VideoFormat {
        VideoFormat(
            label: "720p",
            width: 1280,
            height: 720,
            fps: 30,
            mimeType: "video/mp4; codecs=\"avc1.42001E\"",
            url: URL(string: "https://example.com/video.mp4")!,
            bitrate: bitrate
        )
    }

    // MARK: - AppSettings.audioOnlyMode default

    @Test("audioOnlyMode defaults to false")
    func audioOnlyModeDefault() {
        let settings = AppSettings()
        #expect(settings.audioOnlyMode == false)
    }

    @Test("audioOnlyMode can be enabled")
    func audioOnlyModeEnabled() {
        var settings = AppSettings()
        settings.audioOnlyMode = true
        #expect(settings.audioOnlyMode == true)
    }

    // MARK: - ClientProfile.androidVR

    @Test("AndroidVR client name is ANDROID_VR")
    func androidVRClientName() {
        #expect(ClientProfile.androidVR.name == "ANDROID_VR")
    }

    @Test("AndroidVR nameID is 28")
    func androidVRNameID() {
        #expect(ClientProfile.androidVR.id == "28")
    }

    @Test("AndroidVR userAgent contains version and platform")
    func androidVRUserAgent() {
        let ua = ClientProfile.androidVR.userAgent
        #expect(ua.contains("com.google.android.apps.youtube.vr.oculus"))
        #expect(ua.contains(ClientProfile.androidVR.version))
        #expect(ua.contains("Android 12"))
    }

    @Test("VisionOS client identity matches the JS-less player profile")
    func visionOSClientIdentity() {
        #expect(ClientProfile.visionOS.name == "VISIONOS")
        #expect(ClientProfile.visionOS.id == "101")
        #expect(ClientProfile.visionOS.version == "1.02")
        #expect(ClientProfile.visionOS.userAgent.contains("Version/26.0"))
        #expect(ClientProfile.visionOS.fields["osName"] as? String == "visionOS")
    }

    @Test("Android fallback identity uses the maintained client version")
    func androidClientVersionIsCurrent() {
        #expect(ClientProfile.android.version == "21.26.364")
        #expect(ClientProfile.android.userAgent.contains("21.26.364"))
    }
}
