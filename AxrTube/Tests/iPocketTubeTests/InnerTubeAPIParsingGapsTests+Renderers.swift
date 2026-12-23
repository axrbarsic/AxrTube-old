import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

extension InnerTubeAPIParsingGapsTests {
    @Test("videoRenderer with thumbnailOverlayTimeStatusRenderer SHORTS style is tagged isShort = true")
    func videoRendererShortsOverlayStyleTaggedShort() async throws {
        // Subscriptions feed omits reelWatchEndpoint; uses thumbnailOverlayTimeStatusRenderer.style == "SHORTS"
        let mockResponse: [String: Any] = [
            "contents": [
                "sectionListRenderer": [
                    "contents": [[
                        "itemSectionRenderer": [
                            "contents": [[
                                "shelfRenderer": [
                                    "content": [
                                        "horizontalListRenderer": [
                                            "items": [[
                                                "gridVideoRenderer": [
                                                    "videoId": "subsShort123",
                                                    "title": ["runs": [["text": "A Subs Short"]]],
                                                    "shortBylineText": ["runs": [["text": "Fly-N"]]],
                                                    "thumbnail": ["thumbnails": [["url": "https://i.ytimg.com/vi/subsShort123/hqdefault.jpg"]]],
                                                    "navigationEndpoint": ["watchEndpoint": ["videoId": "subsShort123"]],
                                                    "thumbnailOverlays": [[
                                                        "thumbnailOverlayTimeStatusRenderer": [
                                                            "text": ["simpleText": "0:22"],
                                                            "style": "SHORTS"
                                                        ]
                                                    ]]
                                                ]
                                            ]]
                                        ]
                                    ]
                                ]
                            ]]
                        ]
                    ]]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "Subscriptions")
        let video = try #require(group.videos.first)
        #expect(video.id == "subsShort123")
        #expect(video.isShort, "videoRenderer with thumbnailOverlayTimeStatusRenderer.style == SHORTS must be tagged isShort = true even without reelWatchEndpoint")
    }

    @Test("videoRenderer with SHORTS overlay but duration > 180 s is NOT tagged isShort")
    func videoRendererShortsOverlayLongDurationNotShort() async throws {
        // Regression for vkUokV3Xwp8: a regular video in a Shorts-adjacent shelf carries the
        // SHORTS overlay style but has a duration > 180 s — must NOT be classified as a Short.
        let mockResponse: [String: Any] = [
            "contents": [
                "sectionListRenderer": [
                    "contents": [[
                        "itemSectionRenderer": [
                            "contents": [[
                                "shelfRenderer": [
                                    "content": [
                                        "horizontalListRenderer": [
                                            "items": [[
                                                "gridVideoRenderer": [
                                                    "videoId": "longVideoFalseShort",
                                                    "title": ["runs": [["text": "A 10-minute regular video"]]],
                                                    "shortBylineText": ["runs": [["text": "Channel"]]],
                                                    "thumbnail": ["thumbnails": [["url": "https://i.ytimg.com/vi/longVideoFalseShort/hqdefault.jpg"]]],
                                                    "navigationEndpoint": ["watchEndpoint": ["videoId": "longVideoFalseShort"]],
                                                    "lengthText": ["simpleText": "10:15"],
                                                    "thumbnailOverlays": [[
                                                        "thumbnailOverlayTimeStatusRenderer": [
                                                            "text": ["simpleText": "10:15"],
                                                            "style": "SHORTS"
                                                        ]
                                                    ]]
                                                ]
                                            ]]
                                        ]
                                    ]
                                ]
                            ]]
                        ]
                    ]]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "Feed")
        let video = try #require(group.videos.first)
        #expect(video.id == "longVideoFalseShort")
        #expect(!video.isShort, "videoRenderer with SHORTS overlay but duration 10:15 (615 s) must NOT be tagged isShort = true")
    }

    @Test("videoRenderer with SHORTS overlay at exactly 180 s boundary is tagged isShort")
    func videoRendererShortsOverlayBoundaryDurationIsShort() async throws {
        // Boundary: exactly 180 s with SHORTS overlay → must be classified as a Short.
        let mockResponse: [String: Any] = [
            "contents": [
                "sectionListRenderer": [
                    "contents": [[
                        "itemSectionRenderer": [
                            "contents": [[
                                "shelfRenderer": [
                                    "content": [
                                        "horizontalListRenderer": [
                                            "items": [[
                                                "gridVideoRenderer": [
                                                    "videoId": "boundaryShort180",
                                                    "title": ["runs": [["text": "Exactly 3-minute short"]]],
                                                    "shortBylineText": ["runs": [["text": "Creator"]]],
                                                    "thumbnail": ["thumbnails": [["url": "https://i.ytimg.com/vi/boundaryShort180/hqdefault.jpg"]]],
                                                    "navigationEndpoint": ["watchEndpoint": ["videoId": "boundaryShort180"]],
                                                    "lengthText": ["simpleText": "3:00"],
                                                    "thumbnailOverlays": [[
                                                        "thumbnailOverlayTimeStatusRenderer": [
                                                            "text": ["simpleText": "3:00"],
                                                            "style": "SHORTS"
                                                        ]
                                                    ]]
                                                ]
                                            ]]
                                        ]
                                    ]
                                ]
                            ]]
                        ]
                    ]]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "Feed")
        let video = try #require(group.videos.first)
        #expect(video.id == "boundaryShort180")
        #expect(video.isShort, "videoRenderer with SHORTS overlay and duration exactly 3:00 (180 s) must be tagged isShort = true")
    }

    @Test("Empty JSON response produces an empty VideoGroup")
    func emptyContentsReturnsEmptyGroup() async throws {
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting([:], title: nil)
        #expect(group.videos.isEmpty)
    }

    @Test("Three richItemRenderer entries all produce three Videos")
    func multipleRichItemRenderersAllParsed() async throws {
        func makeItem(_ videoId: String) -> [String: Any] {
            [
                "richItemRenderer": [
                    "content": [
                        "videoRenderer": [
                            "videoId": videoId,
                            "title": ["runs": [["text": "Video \(videoId)"]]],
                            "ownerText": ["runs": [["text": "Channel"]]],
                            "thumbnail": ["thumbnails": [
                                ["url": "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"]
                            ]],
                            "navigationEndpoint": ["watchEndpoint": ["videoId": videoId]]
                        ]
                    ]
                ]
            ]
        }
        let mockResponse: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "richGridRenderer": [
                                    "contents": [
                                        makeItem("video1_AAAAA"),
                                        makeItem("video2_BBBBB"),
                                        makeItem("video3_CCCCC"),
                                    ]
                                ]
                            ]
                        ]
                    ]]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "Home")
        #expect(group.videos.count == 3, "All three richItemRenderer items should be parsed")
        let ids = Set(group.videos.map { $0.id })
        #expect(ids.contains("video1_AAAAA"))
        #expect(ids.contains("video2_BBBBB"))
        #expect(ids.contains("video3_CCCCC"))
    }

    @Test("richItemRenderer wrapping reelItemRenderer is tagged isShort = true")
    func richItemRendererWithReelEndpointIsShort() async throws {
        let mockResponse: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "richGridRenderer": [
                                    "contents": [
                                        [
                                            "richItemRenderer": [
                                                "content": [
                                                    "reelItemRenderer": [
                                                        "videoId": "reel1234567",
                                                        "headline": ["simpleText": "My Short"]
                                                    ]
                                                ]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "Home")
        let video = try #require(group.videos.first)
        #expect(video.id == "reel1234567")
        #expect(video.isShort, "richItemRenderer wrapping reelItemRenderer must be isShort = true")
    }

    @Test("continuationItemRenderer token is extracted as nextPageToken")
    func nextPageTokenExtracted() async throws {
        let mockResponse: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "richGridRenderer": [
                                    "contents": [
                                        [
                                            "richItemRenderer": [
                                                "content": [
                                                    "videoRenderer": [
                                                        "videoId": "video1_AAAAA",
                                                        "title": ["runs": [["text": "Test"]]],
                                                        "ownerText": ["runs": [["text": "Ch"]]],
                                                        "thumbnail": ["thumbnails": [
                                                            ["url": "https://i.ytimg.com/vi/video1_AAAAA/hqdefault.jpg"]
                                                        ]],
                                                        "navigationEndpoint": [
                                                            "watchEndpoint": ["videoId": "video1_AAAAA"]
                                                        ]
                                                    ]
                                                ]
                                            ]
                                        ],
                                        [
                                            "continuationItemRenderer": [
                                                "continuationEndpoint": [
                                                    "continuationCommand": [
                                                        "token": "CONTINUATION_TOKEN_XYZ"
                                                    ]
                                                ]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "Home")
        #expect(group.nextPageToken == "CONTINUATION_TOKEN_XYZ")
    }
}
