import Foundation
import os

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

extension InnerTubeAPI {
    //
    // The TV guide sidebar returns guideEntryRenderer items inside
    // guideSubscriptionsSectionRenderer which carry:
    //   navigationEndpoint.browseEndpoint.browseId  → channel ID
    //   formattedTitle / title                       → channel name
    //   thumbnail.thumbnails                         → avatar URL
    func parseGuideChannels(from json: [String: Any]) -> [Channel] {
        var channels: [Channel] = []
        var seen = Set<String>()

        func walk(_ obj: Any, depth: Int = 0) {
            guard depth < 50 else {
                tubeLog.warning("parseGuideChannels: walk depth limit (50) reached — skipping subtree")
                return
            }
            if let dict = obj as? [String: Any] {
                if let entry = dict["guideEntryRenderer"] as? [String: Any] {
                    let browseEndpoint = (entry["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any]
                    let channelId = browseEndpoint?["browseId"] as? String

                    guard let channelId, !channelId.isEmpty else { return }

                    let title = (entry["formattedTitle"] as? [String: Any]).flatMap { extractText($0) }
                        ?? entry["title"] as? String
                        ?? ""

                    // Try several known thumbnail paths in the TV guide
                    let thumbURL: URL? = {
                        // Standard path
                        if let url = ((entry["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?
                            .last.flatMap({ $0["url"] as? String }).flatMap({ URL(string: $0) }) { return url }
                        // thumbnailDetails path
                        if let url = ((entry["thumbnailDetails"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?
                            .last.flatMap({ $0["url"] as? String }).flatMap({ URL(string: $0) }) { return url }
                        // Icon path
                        if let iconDict = entry["icon"] as? [String: Any],
                           let thumbs = iconDict["thumbnails"] as? [[String: Any]],
                           let urlStr = thumbs.last?["url"] as? String,
                           let url = URL(string: urlStr) { return url }
                        return nil
                    }()

                    // Only add channel-looking browseIds (UC... or @handle) — skip Home/Trending/etc.
                    guard channelId.hasPrefix("UC") || channelId.hasPrefix("@") else { return }

                    let channel = Channel(id: channelId, title: title, thumbnailURL: thumbURL)
                    if seen.insert(channelId).inserted {
                        channels.append(channel)
                    }
                    return
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }

        walk(json)
        let withThumbs = channels.filter { $0.thumbnailURL != nil }.count
        // Sort alphabetically so the list is stable and predictable regardless of
        // the order YouTube's guide API returns entries. Matches LocalSubscriptionStore.
        channels = SubscribedChannelCatalogPolicy.sortedDeduplicated(channels)
        tubeLog.notice("parseGuideChannels → \(channels.count, privacy: .public) channels, \(withThumbs, privacy: .public) with thumbnail")
        return channels
    }

    //
    // Handles channelRenderer, gridChannelRenderer, compactChannelRenderer, and
    // TVHTML5 tileRenderer with TILE_CONTENT_TYPE_CHANNEL.
    private func parseChannelRenderers(from json: [String: Any]) -> [Channel] {
        var channels: [Channel] = []
        var seen = Set<String>()
        // Collect all distinct renderer key names encountered for diagnostics
        var encounteredRendererKeys = Set<String>()

        func extractChannel(from renderer: [String: Any]) -> Channel? {
            // channelId: direct "channelId" key, or from navigationEndpoint.browseEndpoint.browseId
            let channelId: String? = renderer["channelId"] as? String
                ?? (renderer["navigationEndpoint"] as? [String: Any])
                    .flatMap { ($0["browseEndpoint"] as? [String: Any])?["browseId"] as? String }
            guard let channelId, !channelId.isEmpty else { return nil }

            let title = (renderer["title"] as? [String: Any]).flatMap { extractText($0) }
                ?? renderer["title"] as? String
                ?? ""

            // Avatars: channelRenderer uses "thumbnail"; gridChannelRenderer may use
            // "thumbnail" or "channelThumbnailSupportedRenderers.channelThumbnailRenderer.thumbnail"
            let primaryThumb = (renderer["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
            let ctsr = (renderer["channelThumbnailSupportedRenderers"] as? [String: Any])?["channelThumbnailRenderer"] as? [String: Any]
            let secondaryThumb = (ctsr?["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
            let thumbSources: [[String: Any]]? = primaryThumb ?? secondaryThumb
            let thumbURL = thumbSources?.last.flatMap { $0["url"] as? String }.flatMap { URL(string: $0) }

            let subscriberCount = (renderer["subscriberCountText"] as? [String: Any])
                .flatMap { extractText($0) }
                ?? (renderer["videoCountText"] as? [String: Any]).flatMap { extractText($0) }

            return Channel(
                id: channelId,
                title: title,
                thumbnailURL: thumbURL,
                subscriberCount: subscriberCount
            )
        }

        func extractChannelFromTile(_ tile: [String: Any]) -> Channel? {
            guard (tile["contentType"] as? String) == "TILE_CONTENT_TYPE_CHANNEL" else { return nil }
            let onSelectCommand = tile["onSelectCommand"] as? [String: Any]
            let channelId: String? = (onSelectCommand?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
                ?? (onSelectCommand?["innertubeCommand"] as? [String: Any])
                    .flatMap { ($0["browseEndpoint"] as? [String: Any])?["browseId"] as? String }
            guard let channelId, !channelId.isEmpty else { return nil }
            let tileMetadata = (tile["metadata"] as? [String: Any])?["tileMetadataRenderer"] as? [String: Any]
            let title = (tileMetadata?["title"] as? [String: Any]).flatMap { extractText($0) } ?? ""
            let tileHeader = (tile["header"] as? [String: Any])?["tileHeaderRenderer"] as? [String: Any]
            let thumbURL = ((tileHeader?["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?
                .last.flatMap { $0["url"] as? String }.flatMap { URL(string: $0) }
            return Channel(id: channelId, title: title, thumbnailURL: thumbURL)
        }

        var avatarLockupDumped = false
        var notificationDumped = false

        func walk(_ obj: Any, depth: Int = 0) {
            guard depth < 50 else {
                tubeLog.warning("parseChannelRenderers: walk depth limit (50) reached — skipping subtree")
                return
            }
            if let dict = obj as? [String: Any] {
                // Track all "xxxRenderer" keys at this level for diagnostics
                for k in dict.keys where k.hasSuffix("Renderer") || k.hasSuffix("ViewModel") {
                    encounteredRendererKeys.insert(k)
                }
                // Dump the first avatarLockupRenderer that actually has a navigationEndpoint (i.e. is a channel, not a sort header)
                if !avatarLockupDumped, let lockup = dict["avatarLockupRenderer"] as? [String: Any],
                   lockup["navigationEndpoint"] != nil {
                    avatarLockupDumped = true
                    if let data = try? JSONSerialization.data(withJSONObject: lockup, options: [.sortedKeys]),
                       let str = String(data: data, encoding: .utf8) {
                        tubeLog.notice("avatarLockupRenderer (with nav) JSON: \(String(str.prefix(2000)), privacy: .public)")
                    }
                }
                // Dump the first notificationMultiActionRenderer (these appear per-channel)
                if !notificationDumped, let notif = dict["notificationMultiActionRenderer"] as? [String: Any] {
                    notificationDumped = true
                    if let data = try? JSONSerialization.data(withJSONObject: notif, options: [.sortedKeys]),
                       let str = String(data: data, encoding: .utf8) {
                        tubeLog.notice("notificationMultiActionRenderer JSON: \(String(str.prefix(2000)), privacy: .public)")
                    }
                }
                // TVHTML5 channel tile
                if let tile = dict["tileRenderer"] as? [String: Any],
                   let channel = extractChannelFromTile(tile) {
                    if seen.insert(channel.id).inserted { channels.append(channel) }
                    return
                }
                // WEB channelRenderer / gridChannelRenderer / compactChannelRenderer
                let rendererKeys = ["channelRenderer", "gridChannelRenderer", "compactChannelRenderer"]
                if let key = rendererKeys.first(where: { dict[$0] is [String: Any] }),
                   let renderer = dict[key] as? [String: Any],
                   let channel = extractChannel(from: renderer) {
                    if seen.insert(channel.id).inserted { channels.append(channel) }
                    return
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }

        walk(json)
        let withThumbs = channels.filter { $0.thumbnailURL != nil }.count
        let rendererSample = Array(encounteredRendererKeys.sorted().prefix(12))
        tubeLog.notice("parseChannelRenderers → \(channels.count, privacy: .public) channels, \(withThumbs, privacy: .public) with thumbnail | renderer keys seen: \(rendererSample, privacy: .public)")
        return channels
    }

    //
    // Extracts unique Channel objects from a TVHTML5 FEsubscriptions response.
    // Each video tileRenderer carries the channelId and channel name in its metadata;
    // thumbnail URLs and subscriber counts are not present and remain nil.
    func parseSubscribedChannels(from json: [String: Any]) -> [Channel] {
        var channels: [Channel] = []
        var seen = Set<String>()

        func channelFromTile(_ tile: [String: Any]) -> Channel? {
            guard (tile["contentType"] as? String) == "TILE_CONTENT_TYPE_VIDEO" else { return nil }
            let onSelectCommand = tile["onSelectCommand"] as? [String: Any]
            let navigationEndpoint = tile["navigationEndpoint"] as? [String: Any]
            let watchEndpoint: [String: Any]? = {
                if let ep = onSelectCommand?["watchEndpoint"] as? [String: Any] { return ep }
                if let inner = onSelectCommand?["innertubeCommand"] as? [String: Any],
                   let ep = inner["watchEndpoint"] as? [String: Any] { return ep }
                if let ep = navigationEndpoint?["watchEndpoint"] as? [String: Any] { return ep }
                return nil
            }()
            let channelId: String? = watchEndpoint?["channelId"] as? String
                ?? (onSelectCommand?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
                ?? {
                    guard let showMenu = (tile["onLongPressCommand"] as? [String: Any])?["showMenuCommand"] as? [String: Any],
                          let subtitleText = (showMenu["subtitle"] as? [String: Any])?["simpleText"] as? String,
                          let atIndex = subtitleText.firstIndex(of: "@")
                    else { return nil }
                    return subtitleText[atIndex...]
                        .components(separatedBy: .whitespacesAndNewlines)
                        .first
                        .map { String($0) }
                }()
            guard let channelId, !channelId.isEmpty else { return nil }

            let tileMetadata = (tile["metadata"] as? [String: Any])?["tileMetadataRenderer"] as? [String: Any]
            let channelTitle: String = {
                guard let lines = tileMetadata?["lines"] as? [[String: Any]],
                      let firstLine = lines.first,
                      let lineRenderer = firstLine["lineRenderer"] as? [String: Any],
                      let items = lineRenderer["items"] as? [[String: Any]],
                      let firstItem = items.first,
                      let lineItemRenderer = firstItem["lineItemRenderer"] as? [String: Any],
                      let text = lineItemRenderer["text"] as? [String: Any]
                else { return "" }
                // For collab videos the author line contains multiple runs (e.g.
                // "Inequality Media and Robert Reich"). Pick only the run whose
                // browseId matches channelId so the subscribed channel name is
                // shown instead of the joined collab string (#118).
                return extractText(text, matchingChannelId: channelId) ?? ""
            }()
            return Channel(id: channelId, title: channelTitle)
        }

        func walk(_ obj: Any, depth: Int = 0) {
            guard depth < 50 else {
                tubeLog.warning("parseSubscribedChannels: walk depth limit (50) reached — skipping subtree")
                return
            }
            if let dict = obj as? [String: Any] {
                if let tile = dict["tileRenderer"] as? [String: Any] {
                    if let channel = channelFromTile(tile) {
                        if seen.insert(channel.id).inserted {
                            channels.append(channel)
                        }
                    }
                    return
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }

        walk(json)
        // Sort alphabetically so the channel list is stable. Matches LocalSubscriptionStore.
        channels = SubscribedChannelCatalogPolicy.sortedDeduplicated(channels)
        tubeLog.notice("parseSubscribedChannels → \(channels.count, privacy: .public) unique channels")
        return channels
    }
}
