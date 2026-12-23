import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@Suite("Subscription Parsing")
struct SubscriptionParsingTests {

    /// Minimal mock of the `onResponseReceivedActions` structure returned
    /// by a successfully authenticated `POST /browse?browseId=FEsubscriptions` call.
    @Test func gridVideoRendererParsed() async throws {
        let mockSubscriptionsResponse: [String: Any] = [
            "responseContext": ["visitorData": "abc"],
            "trackingParams": "xyz",
            "onResponseReceivedActions": [
                [
                    "appendContinuationItemsAction": [
                        "continuationItems": [
                            [
                                "gridVideoRenderer": [
                                    "videoId": "dQw4w9WgXcQ",
                                    "title": ["runs": [["text": "Rick Astley - Never Gonna Give You Up"]]],
                                    "shortBylineText": [
                                        "runs": [
                                            [
                                                "text": "Rick Astley",
                                                "navigationEndpoint": [
                                                    "browseEndpoint": [
                                                        "browseId": "UCuAXFkgsw1L7xaCfnd5JJOw"
                                                    ]
                                                ]
                                            ]
                                        ]
                                    ],
                                    "thumbnail": [
                                        "thumbnails": [
                                            ["url": "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg", "width": 480, "height": 360]
                                        ]
                                    ],
                                    "thumbnailOverlays": [
                                        [
                                            "thumbnailOverlayTimeStatusRenderer": [
                                                "text": ["simpleText": "3:33"],
                                                "style": "DEFAULT"
                                            ]
                                        ]
                                    ],
                                    "viewCountText": ["simpleText": "1,604,532,756 views"],
                                    "navigationEndpoint": ["watchEndpoint": ["videoId": "dQw4w9WgXcQ"]]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]

        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockSubscriptionsResponse, title: "Subscriptions")

        #expect(group.videos.count == 1, "Should parse one gridVideoRenderer item")
        let video = try #require(group.videos.first)
        #expect(video.id == "dQw4w9WgXcQ")
        #expect(video.title == "Rick Astley - Never Gonna Give You Up")
        #expect(video.channelTitle == "Rick Astley")
        #expect(video.channelId == "UCuAXFkgsw1L7xaCfnd5JJOw")
        #expect(video.duration == 213)   // 3m 33s
    }

    @Test func videoRendererStillParsed() async throws {
        let mockHomeResponse: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [
                        [
                            "tabRenderer": [
                                "content": [
                                    "richGridRenderer": [
                                        "contents": [
                                            [
                                                "richItemRenderer": [
                                                    "content": [
                                                        "videoRenderer": [
                                                            "videoId": "abc123",
                                                            "title": ["runs": [["text": "Test Video"]]],
                                                            "ownerText": ["runs": [["text": "Test Channel"]]],
                                                            "thumbnail": ["thumbnails": [
                                                                ["url": "https://i.ytimg.com/vi/abc123/hqdefault.jpg"]
                                                            ]],
                                                            "lengthText": ["simpleText": "10:00"]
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
            ]
        ]

        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockHomeResponse, title: "Home")
        #expect(group.videos.count == 1, "richItemRenderer->videoRenderer should still parse")
        let video = try #require(group.videos.first)
        #expect(video.id == "abc123")
        #expect(video.duration == 600)  // 10:00 = 600s
    }

    /// Reproduces the real authenticated TVHTML5 `FEsubscriptions` response structure
    /// (captured from a live account with 636 subscriptions): the tileRenderers live
    /// inside an extra tvSecondaryNavRenderer/tvSecondaryNavSectionRenderer "tabs" layer
    /// (one tab per subscribed channel) not present in simpler home/history responses:
    ///   contents.tvBrowseRenderer.content.tvSecondaryNavRenderer.sections[].tvSecondaryNavSectionRenderer.tabs[]
    ///     .tabRenderer.content.tvSurfaceContentRenderer.content.sectionListRenderer.contents[]
    ///       .shelfRenderer.content.horizontalListRenderer.items[].tileRenderer
    /// Reaching the tileRenderer requires more recursion depth than the simpler structures.
    @Test func tvHTML5SubscriptionsTabWrapperParsed() async throws {
        let mockSubscriptionsResponse: [String: Any] = [
            "contents": [
                "tvBrowseRenderer": [
                    "content": [
                        "tvSecondaryNavRenderer": [
                            "sections": [
                                [
                                    "tvSecondaryNavSectionRenderer": [
                                        "tabs": [
                                            [
                                                "tabRenderer": [
                                                    "content": [
                                                        "tvSurfaceContentRenderer": [
                                                            "content": [
                                                                "sectionListRenderer": [
                                                                    "contents": [
                                                                        [
                                                                            "shelfRenderer": [
                                                                                "content": [
                                                                                    "horizontalListRenderer": [
                                                                                        "items": [
                                                                                            [
                                                                                                "tileRenderer": [
                                                                                                    "contentType": "TILE_CONTENT_TYPE_VIDEO",
                                                                                                    "contentId": "A8ig2UPjOXQ",
                                                                                                    "onSelectCommand": [
                                                                                                        "watchEndpoint": ["videoId": "A8ig2UPjOXQ"]
                                                                                                    ],
                                                                                                    "metadata": [
                                                                                                        "tileMetadataRenderer": [
                                                                                                            "title": ["simpleText": "Oh no, it's an eBrain"],
                                                                                                            "lines": [
                                                                                                                [
                                                                                                                    "lineRenderer": [
                                                                                                                        "items": [
                                                                                                                            [
                                                                                                                                "lineItemRenderer": [
                                                                                                                                    "text": ["runs": [["text": "Action Retro"]]]
                                                                                                                                ]
                                                                                                                            ]
                                                                                                                        ]
                                                                                                                    ]
                                                                                                                ]
                                                                                                            ]
                                                                                                        ]
                                                                                                    ],
                                                                                                    "header": [
                                                                                                        "tileHeaderRenderer": [
                                                                                                            "thumbnail": [
                                                                                                                "thumbnails": [
                                                                                                                    ["url": "https://i.ytimg.com/vi/A8ig2UPjOXQ/hqdefault.jpg", "width": 480, "height": 360]
                                                                                                                ]
                                                                                                            ],
                                                                                                            "thumbnailOverlays": [
                                                                                                                [
                                                                                                                    "thumbnailOverlayTimeStatusRenderer": [
                                                                                                                        "text": ["simpleText": "24:31"],
                                                                                                                        "style": "DEFAULT"
                                                                                                                    ]
                                                                                                                ]
                                                                                                            ]
                                                                                                        ]
                                                                                                    ],
                                                                                                    "onLongPressCommand": [
                                                                                                        "showMenuCommand": [
                                                                                                            "subtitle": ["simpleText": "Action Retro • @ActionRetro"]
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
                ]
            ]
        ]

        let api = InnerTubeAPI()
        let group = try await api.parseVideoGroupForTesting(mockSubscriptionsResponse, title: "Subscriptions")

        #expect(group.videos.count == 1, "Should reach tileRenderer through the real FEsubscriptions tab wrapper chain")
        let video = try #require(group.videos.first)
        #expect(video.id == "A8ig2UPjOXQ")
        #expect(video.title == "Oh no, it's an eBrain")
        #expect(video.channelTitle == "Action Retro")
        #expect(video.channelId == "@ActionRetro")
        #expect(video.duration == 1471)  // 24:31
    }
}
