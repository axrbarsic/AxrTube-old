import Foundation
import os

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

// MARK: - Video renderer parsers

extension InnerTubeAPI {

    // MARK: - Testing hooks

    /// Internal accessor so unit tests can exercise the JSON parser without a live network.
    func parseVideoGroupForTesting(_ json: [String: Any], title: String?) throws -> VideoGroup {
        try parseVideoGroup(from: json, title: title)
    }

    /// Internal accessor so unit tests can exercise the multi-shelf home row parser without a live network.
    func parseVideoGroupRowsForTesting(_ json: [String: Any]) -> [VideoGroup] {
        parseVideoGroupRows(from: json)
    }

    // MARK: - Multi-shelf home row parser

    /// Walks the JSON looking for `richShelfRenderer` sections (YouTube home feed).
    /// Each shelf becomes a VideoGroup with layout == .row.
    /// If no shelves are found, falls back to the flat parser.
    func parseVideoGroupRows(from json: [String: Any]) -> [VideoGroup] {
        var rows: [VideoGroup] = []
        var continuationToken: String? = nil

        // Renderer keys that are known ad/promoted slots — skip silently.
        let adRendererKeys: Set<String> = [
            "adSlotRenderer", "adRenderer", "promotedSparklesVideoRenderer",
            "promotedVideoRenderer", "adBreakServiceRenderer",
            "movingThumbnailRenderer",
        ]

        func dumpJSON(_ obj: Any) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                  let str = String(data: data, encoding: .utf8) else { return "<unserializable>" }
            // Truncate to avoid flooding the log
            return str.count > 2000 ? String(str.prefix(2000)) + "\n...(truncated)" : str
        }

        func walkShelfContents(_ obj: Any, depth: Int = 0) -> [Video] {
            guard depth < 50 else {
                tubeLog.warning("walkShelfContents: depth limit (50) reached — skipping subtree")
                return []
            }
            var videos: [Video] = []
            if let dict = obj as? [String: Any] {
                if let vr = dict["videoRenderer"] as? [String: Any], let v = parseVideoRenderer(vr) {
                    videos.append(v)
                } else if let ri = dict["richItemRenderer"] as? [String: Any],
                          let content = ri["content"] as? [String: Any] {
                    if let vr = content["videoRenderer"] as? [String: Any],
                       let v = parseVideoRenderer(vr) {
                        videos.append(v)
                    } else if let reel = content["reelItemRenderer"] as? [String: Any],
                              let v = parseReelItemRenderer(reel) {
                        videos.append(v)
                    } else {
                        let contentKeys = content.keys.sorted()
                        let isAd = contentKeys.contains(where: { adRendererKeys.contains($0) })
                        if isAd {
                            tubeLog.debug("walkShelfContents: skipping ad richItemRenderer keys=\(contentKeys, privacy: .public)")
                        } else {
                            tubeLog.notice("walkShelfContents: unrecognised richItemRenderer — add key to adRendererKeys if it is an ad\nkeys=\(contentKeys, privacy: .public)\nJSON=\(dumpJSON(content), privacy: .public)")
                            for value in content.values { videos += walkShelfContents(value, depth: depth + 1) }
                        }
                    }
                } else {
                    let dictKeys = dict.keys.sorted()
                    let isAd = dictKeys.contains(where: { adRendererKeys.contains($0) })
                    if isAd {
                        tubeLog.debug("walkShelfContents: skipping ad renderer keys=\(dictKeys, privacy: .public)")
                    } else {
                        for value in dict.values { videos += walkShelfContents(value, depth: depth + 1) }
                    }
                }
            } else if let arr = obj as? [Any] {
                for item in arr { videos += walkShelfContents(item, depth: depth + 1) }
            }
            return videos
        }

        func walk(_ obj: Any, depth: Int = 0) {
            guard depth < 50 else {
                tubeLog.warning("parseHomeSections: walk depth limit (50) reached — skipping subtree")
                return
            }
            if let dict = obj as? [String: Any] {
                if let shelf = dict["richShelfRenderer"] as? [String: Any] {
                    let title = (shelf["title"] as? [String: Any]).flatMap { extractText($0) }
                    let videos = walkShelfContents(shelf["contents"] as Any)
                    if !videos.isEmpty {
                        rows.append(VideoGroup(title: title, videos: videos, layout: .row))
                    }
                    return
                }
                if let shelf = dict["reelShelfRenderer"] as? [String: Any] {
                    let title = (shelf["title"] as? [String: Any]).flatMap { extractText($0) }
                    let videos = walkShelfContents(shelf["items"] as Any)
                    if !videos.isEmpty {
                        rows.append(VideoGroup(title: title, videos: videos, layout: .row))
                    }
                    return
                }
                if let contItem = dict["continuationItemRenderer"] as? [String: Any],
                   let contEndpoint = contItem["continuationEndpoint"] as? [String: Any],
                   let contCmd = contEndpoint["continuationCommand"] as? [String: Any],
                   let ct = contCmd["token"] as? String {
                    continuationToken = ct
                    return
                }
                // Log any richSectionRenderer whose inner content is not a richShelfRenderer
                // (ads and promos often appear as richSectionRenderer wrapping a non-shelf renderer)
                if let section = dict["richSectionRenderer"] as? [String: Any],
                   let content = section["content"] as? [String: Any] {
                    let contentKeys = content.keys.sorted()
                    let isAd = contentKeys.contains(where: { adRendererKeys.contains($0) })
                    if isAd {
                        tubeLog.debug("walk: skipping ad richSectionRenderer content keys=\(contentKeys, privacy: .public)")
                    } else if !contentKeys.contains("richShelfRenderer") {
                        tubeLog.notice("walk: unrecognised richSectionRenderer — add key to adRendererKeys if it is an ad\nkeys=\(contentKeys, privacy: .public)\nJSON=\(dumpJSON(content), privacy: .public)")
                        for value in dict.values { walk(value, depth: depth + 1) }
                    } else {
                        for value in dict.values { walk(value, depth: depth + 1) }
                    }
                    return
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }

        walk(json)

        if rows.isEmpty {
            // No shelves found — fall back to flat parse
            if let flat = try? parseVideoGroup(from: json, title: BrowseSection.SectionType.home.defaultTitle) {
                return [flat]
            }
        } else if let token = continuationToken {
            // Attach continuation to the last row so BrowseViewModel can paginate
            rows[rows.count - 1].nextPageToken = token
        }

        return rows
    }

    // MARK: - Flat video group parser

    func parseVideoGroup(from json: [String: Any], title: String?) throws -> VideoGroup {
        var videos: [Video] = []
        var nextPageToken: String? = nil
        // Tracks the approximate watched/published date from section group headers.
        // History (and similar sections) use itemSectionRenderer with a header title
        // like "Today", "Yesterday", "This week" that is the closest available date
        // when the tile metadata lines contain no relative date string.
        // Diagnostic counters for unknown/skipped renderers — logged at the end.
        var rendererHits: [String: Int] = [:]
        var rendererMisses: [String: Int] = [:]
        let adRendererKeys: Set<String> = [
            "adSlotRenderer", "adRenderer", "promotedSparklesVideoRenderer",
            "promotedVideoRenderer", "adBreakServiceRenderer", "displayAdRenderer",
            "carouselAdRenderer", "inFeedAdLayoutRenderer",
        ]

        // Walk the renderer tree to find videoRenderers and continuationItemRenderers.
        // Handles WEB (videoRenderer, richItemRenderer, compactVideoRenderer),
        // WEB grid (gridVideoRenderer), and TVHTML5 tileRenderer (subs/history/home on TV client).
        // Matches Android MediaServiceCore ItemWrapper renderer dispatch order.
        func walk(_ obj: Any, depth: Int = 0) {
            // Limit recursion depth to guard against unbounded/cyclic structures, while still
            // covering all known YouTube structures: WEB client reaches depth ~6, TVHTML5
            // home/history reach depth ~8, and the real FEsubscriptions response — which wraps
            // every tileRenderer inside an extra tvSecondaryNavRenderer/tvSecondaryNavSectionRenderer
            // "tabs" layer (one tab per subscribed channel) — needs depth 13 to reach tileRenderer.
            // 16 leaves a little headroom above that.
            guard depth < 16 else {
                tubeLog.warning("parseVideoGroup: walk depth limit (16) reached — skipping subtree")
                return
            }
            if let dict = obj as? [String: Any] {
                let keys = Set(dict.keys)
                if !keys.isDisjoint(with: adRendererKeys) {
                    rendererMisses["ad", default: 0] += 1
                    return
                }
                // TVHTML5 gridRenderer stores its continuation in
                // gridRenderer.continuations[0].nextContinuationData.continuation.
                // Check this independently of the renderer dispatch below so we still
                // recurse into gridRenderer.items to collect the video tiles.
                if let continuations = dict["continuations"] as? [[String: Any]],
                   let token = continuations.first
                       .flatMap({ $0["nextContinuationData"] as? [String: Any] })
                       .flatMap({ $0["continuation"] as? String }) {
                    nextPageToken = token
                }

                // TVHTML5 top-level browse response wrapper — jump straight to content.
                // tvBrowseRenderer wraps everything inside a deep nav/surface stack
                // (tvSecondaryNavRenderer → tvSecondaryNavSectionRenderer → tabRenderer →
                //  tvSurfaceContentRenderer → sectionListRenderer) that adds ~15 levels of
                // depth before reaching the first tileRenderer. Pass-through each wrapper
                // so we don't burn depth budget on structural-only nodes.
                if let r = dict["tvBrowseRenderer"] as? [String: Any] {
                    walk(r["content"] as Any, depth: depth + 1); return
                }
                if let r = dict["tvSecondaryNavRenderer"] as? [String: Any] {
                    walk(r["sections"] as Any, depth: depth + 1); return
                }
                if let r = dict["tvSecondaryNavSectionRenderer"] as? [String: Any] {
                    walk(r["tabs"] as Any, depth: depth + 1); return
                }
                if let r = dict["tabRenderer"] as? [String: Any] {
                    walk(r["content"] as Any, depth: depth + 1); return
                }
                if let r = dict["tvSurfaceContentRenderer"] as? [String: Any] {
                    walk(r["content"] as Any, depth: depth + 1); return
                }
                if let r = dict["sectionListRenderer"] as? [String: Any] {
                    // Check for TV-style continuation token here too.
                    if let continuations = r["continuations"] as? [[String: Any]],
                       let token = continuations.first
                           .flatMap({ $0["nextContinuationData"] as? [String: Any] })
                           .flatMap({ $0["continuation"] as? String }) {
                        nextPageToken = token
                    }
                    walk(r["contents"] as Any, depth: depth + 1); return
                }
                if let r = dict["shelfRenderer"] as? [String: Any] {
                    // Extract shelf-level continuation if present.
                    if let contToken = (r["continuations"] as? [[String: Any]])?.first
                           .flatMap({ $0["nextContinuationData"] as? [String: Any] })
                           .flatMap({ $0["continuation"] as? String }) {
                        nextPageToken = contToken
                    }
                    walk(r["content"] as Any, depth: depth + 1); return
                }
                if let r = dict["horizontalListRenderer"] as? [String: Any] {
                    // Extract continuation from horizontalListRenderer.continuations if present.
                    if let contToken = (r["continuations"] as? [[String: Any]])?.first
                           .flatMap({ $0["nextContinuationData"] as? [String: Any] })
                           .flatMap({ $0["continuation"] as? String }) {
                        nextPageToken = contToken
                    }
                    walk(r["items"] as Any, depth: depth + 1); return
                }

                // History section headers describe when the user watched an item,
                // not when YouTube published it. Never write them into publishedAt.
                if let sectionRenderer = dict["itemSectionRenderer"] as? [String: Any] {
                    if let header = sectionRenderer["header"] as? [String: Any] {
                        let headerTitle = extractSectionTitle(from: header)
                        tubeLog.debug("parseVideoGroup: history section '\(headerTitle ?? "nil", privacy: .public)' kept separate from publication date")
                    }
                    walk(sectionRenderer["contents"] as Any, depth: depth + 1)
                    return
                }

                if let renderer = dict["tileRenderer"] as? [String: Any] {
                    // TVHTML5 client (subs, history, home) — Android ItemWrapper.tileRenderer
                    if let v = parseTileRenderer(renderer) {
                        videos.append(v)
                        rendererHits["tileRenderer", default: 0] += 1
                    } else {
                        rendererMisses["tileRenderer", default: 0] += 1
                    }
                } else if let renderer = dict["videoRenderer"] as? [String: Any] {
                    if let v = parseVideoRenderer(renderer) {
                        videos.append(v)
                        rendererHits["videoRenderer", default: 0] += 1
                    } else {
                        rendererMisses["videoRenderer", default: 0] += 1
                    }
                } else if let renderer = dict["gridVideoRenderer"] as? [String: Any] {
                    if let v = parseVideoRenderer(renderer) {
                        videos.append(v)
                        rendererHits["gridVideoRenderer", default: 0] += 1
                    } else {
                        rendererMisses["gridVideoRenderer", default: 0] += 1
                    }
                } else if let renderer = dict["reelItemRenderer"] as? [String: Any] {
                    if let v = parseReelItemRenderer(renderer) {
                        videos.append(v)
                        rendererHits["reelItemRenderer", default: 0] += 1
                    } else {
                        rendererMisses["reelItemRenderer", default: 0] += 1
                    }
                } else if let renderer = dict["richItemRenderer"] as? [String: Any],
                          let content = renderer["content"] as? [String: Any] {
                    if let videoRenderer = content["videoRenderer"] as? [String: Any] {
                        if let v = parseVideoRenderer(videoRenderer) {
                            videos.append(v)
                            rendererHits["richItem/videoRenderer", default: 0] += 1
                        } else {
                            rendererMisses["richItem/videoRenderer", default: 0] += 1
                        }
                    } else if let reelRenderer = content["reelItemRenderer"] as? [String: Any] {
                        if let v = parseReelItemRenderer(reelRenderer) {
                            videos.append(v)
                            rendererHits["richItem/reelItemRenderer", default: 0] += 1
                        } else {
                            rendererMisses["richItem/reelItemRenderer", default: 0] += 1
                        }
                    } else if let lockup = content["lockupViewModel"] as? [String: Any] {
                        // WEB home v2: richItemRenderer wraps lockupViewModel
                        if let v = parseLockupViewModel(lockup) {
                            videos.append(v)
                            rendererHits["richItem/lockupViewModel", default: 0] += 1
                        } else {
                            rendererMisses["richItem/lockupViewModel", default: 0] += 1
                        }
                    } else if let contItem = content["continuationItemRenderer"] as? [String: Any],
                              let endpoint = contItem["continuationEndpoint"] as? [String: Any],
                              let command = endpoint["continuationCommand"] as? [String: Any],
                              let token = command["token"] as? String {
                        // Continuation token nested inside richItemRenderer
                        nextPageToken = token
                    } else {
                        // Unknown richItemRenderer content type — log keys once, then recurse
                        let unknownKeys = content.keys.sorted().joined(separator: ",")
                        tubeLog.notice("parseVideoGroup: unknown richItem content keys: [\(unknownKeys, privacy: .public)]")
                        rendererMisses["richItem/unknown", default: 0] += 1
                        for value in content.values { walk(value, depth: depth + 1) }
                    }
                } else if let renderer = dict["compactVideoRenderer"] as? [String: Any] {
                    if let v = parseVideoRenderer(renderer) {
                        videos.append(v)
                        rendererHits["compactVideoRenderer", default: 0] += 1
                    } else {
                        rendererMisses["compactVideoRenderer", default: 0] += 1
                    }
                } else if let renderer = dict["playlistVideoRenderer"] as? [String: Any] {
                    // WEB browse response for VL<playlistId> — playlist video items
                    // BUG-012 fix: use parsePlaylistVideoRenderer instead of parseVideoRenderer
                    // so shortBylineText/shortViewCountText fields are read correctly.
                    if let v = parsePlaylistVideoRenderer(renderer) {
                        videos.append(v)
                        rendererHits["playlistVideoRenderer", default: 0] += 1
                    } else {
                        rendererMisses["playlistVideoRenderer", default: 0] += 1
                    }
                } else if let renderer = dict["lockupViewModel"] as? [String: Any] {
                    // WEB home v2 (LockupItem in Android) — lockupViewModel
                    if let v = parseLockupViewModel(renderer) {
                        videos.append(v)
                        rendererHits["lockupViewModel", default: 0] += 1
                    } else {
                        rendererMisses["lockupViewModel", default: 0] += 1
                    }
                } else if let renderer = dict["shortsLockupViewModel"] as? [String: Any] {
                    // WEB search results — YouTube returns Shorts in shortsLockupViewModel
                    // inside reelShelfRenderer items instead of videoRenderer (2026-05-28).
                    if let v = parseShortsLockupViewModel(renderer) {
                        videos.append(v)
                        rendererHits["shortsLockupViewModel", default: 0] += 1
                    } else {
                        rendererMisses["shortsLockupViewModel", default: 0] += 1
                    }
                } else if let contItem = dict["continuationItemRenderer"] as? [String: Any],
                          let endpoint = contItem["continuationEndpoint"] as? [String: Any],
                          let command = endpoint["continuationCommand"] as? [String: Any],
                          let token = command["token"] as? String {
                    nextPageToken = token
                } else {
                    for value in dict.values { walk(value, depth: depth + 1) }
                }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }

        walk(json)
        let shortsCount = videos.filter { $0.isShort }.count
        let hitsDesc = rendererHits.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        let missDesc = rendererMisses.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        tubeLog.notice("parseVideoGroup '\(title ?? "nil", privacy: .public)' → \(videos.count, privacy: .public) videos (\(videos.count - shortsCount, privacy: .public) regular, \(shortsCount, privacy: .public) shorts), nextPage=\(nextPageToken != nil ? "yes" : "no", privacy: .public) | hits: \(hitsDesc.isEmpty ? "none" : hitsDesc, privacy: .public) | misses: \(missDesc.isEmpty ? "none" : missDesc, privacy: .public)")
        return VideoGroup(title: title, videos: videos, nextPageToken: nextPageToken)
    }
}
