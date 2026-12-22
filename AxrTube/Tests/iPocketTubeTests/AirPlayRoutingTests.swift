import Foundation
import Testing
@testable import iPocketTube
@testable import iPocketTubeCore

struct AirPlayRoutingTests {
    @Test func privateLoaderBecomesReceiverURL() throws {
        let url = try #require(URL(string: "ytwebhls://media.example/a%20b/master.m3u8?lang=ru&x=a%2Fb"))
        #expect(AirPlayRouting.webOrigin(url)?.absoluteString == "https://media.example/a%20b/master.m3u8?lang=ru&x=a%2Fb")
        #expect(AirPlayRouting.webOrigin(URL(fileURLWithPath: "/tmp/file.mp4")) == nil)
    }

    @Test func receiverFallbackHasPictureAndSoundAndDoesNotLoop() throws {
        let url = try #require(URL(string: "https://media.example/av.mp4"))
        let muxed = VideoFormat(label: "", width: 640, height: 360, fps: 30,
                                mimeType: "video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"", url: url)
        var silent = muxed
        silent.height = 1080
        silent.mimeType = "video/mp4; codecs=\"avc1.4d401e\""
        silent.url = url.appendingPathExtension("silent")
        let formats = [silent, muxed]
        #expect(AirPlayRouting.alternative(formats, current: nil, audioOnly: false) == url)
        #expect(AirPlayRouting.alternative(formats, current: url, audioOnly: false) == nil)
        #expect(AirPlayRouting.alternative(formats, current: nil, audioOnly: true) == nil)
    }

    @Test func selectedRouteDoesNotStartCache() async throws {
        let master = try #require(URL(string: "https://media.example/master.m3u8"))
        let video = Video(id: "fixture", title: "fixture", channelTitle: "fixture")
        let info = PlayerInfo(video: video, formats: [], hlsURL: master, dashURL: nil, captionTracks: [], trackingURLs: nil, endCards: [])
        let source = await StreamCacheRouting.playbackURL(info: info, masterURL: master, headers: [:],
                                                         maxHeight: nil, audioOnly: false, externalPlayback: true)
        #expect(source == master)
    }
}
