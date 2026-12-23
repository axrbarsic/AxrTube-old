import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@Suite("History Parsing")
struct HistoryParsingTests {

    // Mock that mirrors the classic TVHTML5 tileRenderer path
    // (onSelectCommand → watchEndpoint → videoId).
    @Test func tileRendererClassicPath() async throws {
        let mockResponse = makeTileResponse(videoId: "classic1", useInnertubeWrapper: false, useNavigation: false)
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "History")
        #expect(group.videos.count == 1, "Classic onSelectCommand.watchEndpoint path should parse")
        let video = try #require(group.videos.first)
        #expect(video.id == "classic1")
        #expect(!video.isShort)
    }

    // Mock that mirrors the newer TVHTML5 variant where watchEndpoint is nested
    // under onSelectCommand → innertubeCommand → watchEndpoint → videoId.
    @Test func tileRendererInnertubeCommandPath() async throws {
        let mockResponse = makeTileResponse(videoId: "inner1", useInnertubeWrapper: true, useNavigation: false)
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "History")
        #expect(group.videos.count == 1, "innertubeCommand-wrapped watchEndpoint path should parse")
        let video = try #require(group.videos.first)
        #expect(video.id == "inner1")
        #expect(!video.isShort)
    }

    // Mock that mirrors the TVHTML5 variant using navigationEndpoint instead of onSelectCommand.
    @Test func tileRendererNavigationEndpointPath() async throws {
        let mockResponse = makeTileResponse(videoId: "nav1", useInnertubeWrapper: false, useNavigation: true)
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "History")
        #expect(group.videos.count == 1, "navigationEndpoint.watchEndpoint path should parse")
        let video = try #require(group.videos.first)
        #expect(video.id == "nav1")
        #expect(!video.isShort)
    }

    // Shorts in TVHTML5 history come back as reelItemRenderer — verify they still parse
    // and are correctly tagged isShort = true.
    @Test func reelItemRendererParsedAsShort() async throws {
        let mockResponse: [String: Any] = [
            "contents": [
                "reelShelfRenderer": [
                    "items": [
                        [
                            "reelItemRenderer": [
                                "videoId": "reel1",
                                "headline": ["simpleText": "My Short"]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "History")
        #expect(group.videos.count == 1)
        let video = try #require(group.videos.first)
        #expect(video.id == "reel1")
        #expect(video.isShort)
    }

    // Mixed response: one regular tileRenderer (via innertubeCommand path) + one reelItemRenderer.
    // Before the fix history would only return 1 video (the Short); after the fix it returns 2.
    @Test func mixedHistoryBothRegularAndShort() async throws {
        let reelItem: [String: Any] = [
            "reelItemRenderer": [
                "videoId": "short1",
                "headline": ["simpleText": "A Short"]
            ]
        ]
        let tileItem: [String: Any] = [
            "tileRenderer": [
                "contentType": "TILE_CONTENT_TYPE_VIDEO",
                "onSelectCommand": [
                    "innertubeCommand": [
                        "watchEndpoint": ["videoId": "regular1"]
                    ]
                ],
                "metadata": [
                    "tileMetadataRenderer": [
                        "title": ["simpleText": "A Regular Video"]
                    ]
                ]
            ]
        ]
        let mockResponse: [String: Any] = [
            "contents": [
                "sectionListRenderer": [
                    "contents": [
                        ["itemSectionRenderer": ["contents": [tileItem]]],
                        ["itemSectionRenderer": ["contents": [reelItem]]]
                    ]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "History")
        #expect(group.videos.count == 2, "Both regular tile and Short should appear in history")
        let ids = Set(group.videos.map { $0.id })
        #expect(ids.contains("regular1"))
        #expect(ids.contains("short1"))
        let regular = group.videos.first { $0.id == "regular1" }
        let short   = group.videos.first { $0.id == "short1" }
        #expect(regular?.isShort == false)
        #expect(short?.isShort == true)
    }

    // Reproduces the confirmed live-API path: tileRenderer carries videoId in tile.contentId
    // and onSelectCommand uses commandExecutorCommand (no watchEndpoint anywhere).
    // Shape confirmed by live fetchHistory log on 2026-04-03.
    @Test func tileRendererContentIdPath() async throws {
        let tileRenderer: [String: Any] = [
            "contentType": "TILE_CONTENT_TYPE_VIDEO",
            "contentId": "RoLKhzJG3nc",
            "style": "TILE_STYLE_YTLR_DEFAULT",
            "onSelectCommand": [
                "clickTrackingParams": "abc",
                "commandExecutorCommand": ["commands": []]   // no watchEndpoint
            ],
            "metadata": [
                "tileMetadataRenderer": [
                    "title": ["simpleText": "Test via contentId"]
                ]
            ]
        ]
        let mockResponse: [String: Any] = [
            "contents": [
                "tvBrowseRenderer": [
                    "content": [
                        "tvSurfaceContentRenderer": [
                            "content": [
                                "gridRenderer": [
                                    "items": [["tileRenderer": tileRenderer]]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockResponse, title: "History")
        #expect(group.videos.count == 1, "tileRenderer.contentId path should parse")
        let video = try #require(group.videos.first)
        #expect(video.id == "RoLKhzJG3nc")
        #expect(!video.isShort)
    }
}

@Suite("Home Row Parsing")
struct HomeRowParsingTests {

    // reelShelfRenderer at the top level of the home feed response should produce
    // a VideoGroup containing isShort == true videos.
    @Test func reelShelfRendererProducesShorts() async {
        let mockResponse: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "richGridRenderer": [
                                    "contents": [
                                        [
                                            "richSectionRenderer": [
                                                "content": [
                                                    "reelShelfRenderer": [
                                                        "title": ["simpleText": "Shorts"],
                                                        "items": [
                                                            [
                                                                "reelItemRenderer": [
                                                                    "videoId": "short1",
                                                                    "headline": ["simpleText": "A Short"]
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
                    ]]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let rows = await api.parseVideoGroupRowsForTesting(mockResponse)
        let shortsRow = rows.first { $0.videos.contains { $0.id == "short1" } }
        #expect(shortsRow != nil, "reelShelfRenderer should produce a row with shorts")
        #expect(shortsRow?.videos.first?.isShort == true)
    }

    // richShelfRenderer containing richItemRenderer wrapping a reelItemRenderer
    // (Shorts embedded inside a regular topic shelf) should surface the short.
    @Test func richShelfRendererWithEmbeddedReelItem() async {
        let mockResponse: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "richGridRenderer": [
                                    "contents": [
                                        [
                                            "richShelfRenderer": [
                                                "title": ["simpleText": "Trending"],
                                                "contents": [
                                                    [
                                                        "richItemRenderer": [
                                                            "content": [
                                                                "reelItemRenderer": [
                                                                    "videoId": "embeddedShort1",
                                                                    "headline": ["simpleText": "Embedded Short"]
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
                    ]]
                ]
            ]
        ]
        let api = InnerTubeAPI()
        let rows = await api.parseVideoGroupRowsForTesting(mockResponse)
        let row = rows.first { $0.videos.contains { $0.id == "embeddedShort1" } }
        #expect(row != nil, "richShelfRenderer with embedded reelItemRenderer should produce a row")
        #expect(row?.videos.first?.isShort == true)
    }
}
