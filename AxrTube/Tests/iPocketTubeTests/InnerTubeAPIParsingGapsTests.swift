import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@Suite("InnerTube API Parsing Gaps")
struct InnerTubeAPIParsingGapsTests {

    // MARK: - Shorts tagging

    @Test("tileRenderer with TILE_STYLE_YTLR_SHORTS style is tagged isShort = true")
    func tileRendererShortsTagged() async throws {
        let mockResponse: [String: Any] = [
            "contents": [
                "sectionListRenderer": [
                    "contents": [
                        [
                            "itemSectionRenderer": [
                                "contents": [
                                    [
                                        "tileRenderer": [
                                            "contentType": "TILE_CONTENT_TYPE_VIDEO",
                                            "style": "TILE_STYLE_YTLR_SHORTS",
                                            "contentId": "short1234567",
                                            "metadata": [
                                                "tileMetadataRenderer": [
                                                    "title": ["simpleText": "A Short"]
                                                ]
                                            ],
                                            "onSelectCommand": [
                                                "watchEndpoint": ["videoId": "short1234567"]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "History")
        let video = try #require(group.videos.first)
        #expect(video.isShort, "TILE_STYLE_YTLR_SHORTS tile must be tagged isShort = true")
    }

    @Test("tileRenderer with reelWatchEndpoint on onSelectCommand is tagged isShort = true")
    func tileRendererReelWatchEndpointTaggedShort() async throws {
        // TVHTML5 subscriptions feed: Shorts tiles carry reelWatchEndpoint instead of
        // TILE_STYLE_YTLR_SHORTS style or overlay SHORTS style.
        let mockResponse: [String: Any] = [
            "contents": [
                "sectionListRenderer": [
                    "contents": [
                        [
                            "itemSectionRenderer": [
                                "contents": [
                                    [
                                        "tileRenderer": [
                                            "contentType": "TILE_CONTENT_TYPE_VIDEO",
                                            "contentId": "reelShort1234",
                                            "metadata": [
                                                "tileMetadataRenderer": [
                                                    "title": ["simpleText": "A Reel Short"]
                                                ]
                                            ],
                                            "onSelectCommand": [
                                                "reelWatchEndpoint": ["videoId": "reelShort1234"]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "Subscriptions")
        let video = try #require(group.videos.first)
        #expect(video.id == "reelShort1234")
        #expect(video.isShort, "tileRenderer with reelWatchEndpoint must be tagged isShort = true")
    }

    @Test("tileRenderer with reelWatchEndpoint nested under navigationEndpoint.innertubeCommand is tagged isShort = true")
    func tileRendererNavEndpointInnertubeCommandReelEndpointTaggedShort() async throws {
        // Some TV-client subs tiles carry the reelWatchEndpoint inside
        // navigationEndpoint.innertubeCommand rather than directly on navigationEndpoint.
        let mockResponse: [String: Any] = [
            "contents": [
                "sectionListRenderer": [
                    "contents": [
                        [
                            "itemSectionRenderer": [
                                "contents": [
                                    [
                                        "tileRenderer": [
                                            "contentType": "TILE_CONTENT_TYPE_VIDEO",
                                            "contentId": "navInnerShort1",
                                            "metadata": [
                                                "tileMetadataRenderer": [
                                                    "title": ["simpleText": "Nav Inner Short"]
                                                ]
                                            ],
                                            "navigationEndpoint": [
                                                "innertubeCommand": [
                                                    "reelWatchEndpoint": ["videoId": "navInnerShort1"]
                                                ]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "Subscriptions")
        let video = try #require(group.videos.first)
        #expect(video.id == "navInnerShort1")
        #expect(video.isShort, "tileRenderer with navigationEndpoint.innertubeCommand.reelWatchEndpoint must be tagged isShort = true")
    }

    @Test("videoRenderer with reelWatchEndpoint is tagged isShort = true")
    func videoRendererReelEndpointTaggedShort() async throws {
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
                                                        "videoId": "short1234567",
                                                        "title": ["runs": [["text": "A Short Video"]]],
                                                        "ownerText": ["runs": [["text": "Channel"]]],
                                                        "thumbnail": ["thumbnails": [
                                                            ["url": "https://i.ytimg.com/vi/short1234567/hqdefault.jpg"]
                                                        ]],
                                                        "navigationEndpoint": [
                                                            "reelWatchEndpoint": ["videoId": "short1234567"]
                                                        ]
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
        #expect(video.isShort, "videoRenderer with reelWatchEndpoint must be tagged isShort = true")
    }
}
