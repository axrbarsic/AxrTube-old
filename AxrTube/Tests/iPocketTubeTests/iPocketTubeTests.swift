import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

// MARK: - VideoModelTests

@Suite("Video Model")
struct VideoModelTests {

    @Test func formattedDurationMinutesSeconds() {
        let video = Video(id: "test", title: "Test", channelTitle: "Channel", duration: 125)
        #expect(video.formattedDuration == "2:05")
    }

    @Test func formattedDurationWithHours() {
        let video = Video(id: "test", title: "Test", channelTitle: "Channel", duration: 3661)
        #expect(video.formattedDuration == "1:01:01")
    }

    @Test func formattedDurationNil() {
        let video = Video(id: "test", title: "Test", channelTitle: "Channel")
        #expect(video.formattedDuration == "")
    }

    @Test func formattedViewCountThousands() {
        let video = Video(id: "v", title: "T", channelTitle: "C", viewCount: 1_500)
        #expect(video.formattedViewCount == "1.5K views")
    }

    @Test func formattedViewCountMillions() {
        let video = Video(id: "v", title: "T", channelTitle: "C", viewCount: 2_000_000)
        #expect(video.formattedViewCount == "2.0M views")
    }

    @Test func highQualityThumbnailURL() {
        let video = Video(id: "dQw4w9WgXcQ", title: "T", channelTitle: "C")
        #expect(video.highQualityThumbnailURL == URL(string: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"))
    }

    @Test func videoHashableAndEquatable() {
        let v1 = Video(id: "abc", title: "A", channelTitle: "X")
        let v2 = Video(id: "abc", title: "A", channelTitle: "X")
        let v3 = Video(id: "xyz", title: "B", channelTitle: "Y")
        #expect(v1 == v2)
        #expect(v1 != v3)
    }
}

// MARK: - VideoGroupTests

@Suite("Video Group")
struct VideoGroupTests {

    @Test func defaultSections() {
        let sections = BrowseSection.defaultSections
        #expect(!sections.isEmpty)
        #expect(sections.first?.type == .home)
    }

    @Test func videoGroupAppend() {
        var group = VideoGroup(title: "Home", videos: [
            Video(id: "1", title: "V1", channelTitle: "C"),
        ])
        group.videos.append(Video(id: "2", title: "V2", channelTitle: "C"))
        #expect(group.videos.count == 2)
    }
}

// MARK: - AppSettingsTests

@Suite("App Settings")
struct AppSettingsTests {

    @Test func defaultSettings() {
        let settings = AppSettings()
        #expect(settings.preferredQuality == .auto)
        #expect(settings.playbackSpeed == 1.0)
        #expect(settings.autoplayEnabled)
        #expect(settings.sponsorBlockEnabled)
        #expect(!settings.deArrowEnabled)
        #expect(settings.themeName == .matrix)
        #expect(settings.perDeviceRecommendationsEnabled == true)
    }

    @Test func settingsEncodeDecode() throws {
        var settings = AppSettings()
        settings.preferredQuality    = .q1080
        settings.playbackSpeed       = 1.5
        settings.sponsorBlockEnabled = false

        let data    = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)

        #expect(decoded.preferredQuality == AppSettings.VideoQuality.q1080)
        #expect(decoded.playbackSpeed == 1.5)
        #expect(!decoded.sponsorBlockEnabled)
    }
}

// MARK: - SponsorSegmentTests

@Suite("Sponsor Segment")
struct SponsorSegmentTests {

    @Test func segmentInRange() {
        let seg = SponsorSegment(start: 30.0, end: 60.0, category: .sponsor)
        #expect(45.0 >= seg.start && 45.0 < seg.end)
        #expect(!(25.0 >= seg.start && 25.0 < seg.end))
    }

    @Test func allCategoryRawValuesUnique() {
        let raws = SponsorSegment.Category.allCases.map { $0.rawValue }
        #expect(Set(raws).count == raws.count)
    }
}

// MARK: - VideoFormatTests

@Suite("Video Format")
struct VideoFormatTests {

    @Test func qualityLabel30fps() {
        let f = VideoFormat(label: "720p", width: 1280, height: 720, fps: 30, mimeType: "video/mp4")
        #expect(f.qualityLabel == "720p")
    }

    @Test func qualityLabel60fps() {
        let f = VideoFormat(label: "1080p60", width: 1920, height: 1080, fps: 60, mimeType: "video/mp4")
        #expect(f.qualityLabel == "1080p60")
    }
}

// MARK: - TimeFormattingTests

@Suite("Time Formatting")
struct TimeFormattingTests {

    @Test("Zero seconds formats as 0:00")
    func zeroSeconds() {
        #expect(formatDuration(0) == "0:00")
    }

    @Test("Negative value is clamped to 0:00")
    func negativeClampedToZero() {
        #expect(formatDuration(-10) == "0:00")
    }

    @Test("Exactly one minute formats as 1:00")
    func exactlyOneMinute() {
        #expect(formatDuration(60) == "1:00")
    }

    @Test("59 minutes 59 seconds has no hours component")
    func hoursThreshold() {
        #expect(formatDuration(3599) == "59:59")
    }

    @Test("Exactly one hour shows H:MM:SS")
    func exactlyOneHour() {
        #expect(formatDuration(3600) == "1:00:00")
    }

    @Test("Large value 23:59:59 formats correctly")
    func largeValue() {
        #expect(formatDuration(86399) == "23:59:59")
    }

    @Test("Single digit seconds are zero-padded")
    func singleDigitSecondsPadded() {
        #expect(formatDuration(65) == "1:05")
    }

    @Test("Single digit minutes in hour format are zero-padded")
    func singleDigitMinuteInHourFormat() {
        #expect(formatDuration(3661) == "1:01:01")
    }
}

// MARK: - AudioTrackTests

@Suite("Audio Track")
struct AudioTrackTests {

    @Test("Init preserves all fields")
    func initPreservesFields() {
        let track = AudioTrack(id: "en", name: "English", languageCode: "en", isOriginal: true)
        #expect(track.id == "en")
        #expect(track.name == "English")
        #expect(track.languageCode == "en")
        #expect(track.isOriginal == true)
    }

    @Test("Tracks with same values are equal")
    func equalTracksAreEqual() {
        let a = AudioTrack(id: "en", name: "English", languageCode: "en", isOriginal: true)
        let b = AudioTrack(id: "en", name: "English", languageCode: "en", isOriginal: true)
        #expect(a == b)
    }

    @Test("Tracks with different id are not equal")
    func differentIdNotEqual() {
        let a = AudioTrack(id: "en", name: "English", languageCode: "en", isOriginal: true)
        let b = AudioTrack(id: "es", name: "Spanish", languageCode: "es", isOriginal: false)
        #expect(a != b)
    }

    @Test("AudioTrack can be inserted into a Set")
    func canBeStoredInSet() {
        let a = AudioTrack(id: "en", name: "English", languageCode: "en", isOriginal: true)
        let b = AudioTrack(id: "es", name: "Spanish", languageCode: "es", isOriginal: false)
        let set: Set<AudioTrack> = [a, b, a]
        #expect(set.count == 2)
    }

    @Test("Non-original track stores isOriginal false")
    func nonOriginalTrack() {
        let track = AudioTrack(id: "fr", name: "French", languageCode: "fr", isOriginal: false)
        #expect(!track.isOriginal)
    }
}

// MARK: - Private helpers

func makeTileResponse(
    videoId: String,
    useInnertubeWrapper: Bool,
    useNavigation: Bool
) -> [String: Any] {
    let onSelectCommand: [String: Any]
    if useInnertubeWrapper {
        onSelectCommand = ["innertubeCommand": ["watchEndpoint": ["videoId": videoId]]]
    } else if !useNavigation {
        onSelectCommand = ["watchEndpoint": ["videoId": videoId]]
    } else {
        onSelectCommand = [:]
    }

    var tileRenderer: [String: Any] = [
        "contentType": "TILE_CONTENT_TYPE_VIDEO",
        "onSelectCommand": onSelectCommand,
        "metadata": ["tileMetadataRenderer": ["title": ["simpleText": "Test Video"]]]
    ]
    if useNavigation {
        tileRenderer["navigationEndpoint"] = ["watchEndpoint": ["videoId": videoId]]
    }

    return [
        "contents": [
            "sectionListRenderer": [
                "contents": [
                    [
                        "itemSectionRenderer": [
                            "contents": [
                                ["tileRenderer": tileRenderer]
                            ]
                        ]
                    ]
                ]
            ]
        ]
    ]
}
