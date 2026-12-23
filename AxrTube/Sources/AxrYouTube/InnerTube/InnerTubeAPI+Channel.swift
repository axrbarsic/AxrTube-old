import Foundation
import os

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

// MARK: - Channel endpoints

extension InnerTubeAPI {

    public func fetchChannel(channelId: String) async throws -> (channel: Channel, videos: VideoGroup) {
        // @handle strings are not valid browseIds — resolve to the real UC… channel ID first.
        let resolvedId: String
        if channelId.hasPrefix("@") {
            tubeLog.notice("fetchChannel resolving handle \(channelId, privacy: .public)")
            resolvedId = try await resolveChannelHandle(channelId)
            tubeLog.notice("fetchChannel resolved \(channelId, privacy: .public) → \(resolvedId, privacy: .public)")
        } else {
            resolvedId = channelId
        }
        var body = makeBody(client: webClientContext)
        body["browseId"] = resolvedId
        tubeLog.notice("fetchChannel browseId=\(resolvedId, privacy: .public)")
        let data = try await post(endpoint: "browse", body: body, for: .catalog)
        return try parseChannel(from: data, channelId: resolvedId)
    }

    /// Lightweight channel thumbnail fetch.
    /// Requests the About tab (params `EgVhYm91dA==`) which returns only channel
    /// metadata (no video grid), making the response much smaller than a full channel page.
    /// Used by BrowseViewModel.enrichChannelAvatars() to patch avatar URLs into the
    /// channel list after the initial fast tile-based load.
    public func fetchChannelThumbnailURL(channelId: String) async throws -> URL? {
        let resolvedId: String
        if channelId.hasPrefix("@") {
            resolvedId = try await resolveChannelHandle(channelId)
        } else {
            resolvedId = channelId
        }
        var body = makeBody(client: webClientContext)
        body["browseId"] = resolvedId
        body["params"] = "EgVhYm91dA=="  // About tab — header only, no video grid
        let data = try await post(endpoint: "browse", body: body, for: .artwork)
        let (channel, _) = try parseChannel(from: data, channelId: resolvedId)
        return channel.thumbnailURL
    }

    public func fetchChannelVideos(channelId: String, continuationToken: String? = nil) async throws -> VideoGroup {
        var body = makeBody(client: webClientContext, continuationToken: continuationToken)
        if continuationToken == nil {
            body["browseId"] = channelId
            body["params"] = "EgZ2aWRlb3PyBgQKAjoA"  // "Videos" tab parameter
        }
        let videosParams = (body["params"] as? String) ?? "nil"
        tubeLog.notice("fetchChannelVideos browseId=\(channelId, privacy: .public) hasContinuation=\(continuationToken != nil, privacy: .public) params=\(videosParams, privacy: .public)")
        let data = try await post(endpoint: "browse", body: body, for: .catalog)
        return try parseVideoGroup(from: data, title: nil)
    }

    // MARK: - Private channel helpers

    /// Resolves a YouTube `@handle` to the canonical `UC…` channel ID using the
    /// InnerTube `navigation/resolve_url` endpoint.
    ///
    /// Some channels (e.g. ones still on a legacy custom-URL slug rather than a
    /// true `@handle` — confirmed live for `@nieuwsuur`, which redirects to
    /// `/Nieuwsuur`) make `resolve_url` return a `urlEndpoint` instead of a
    /// `browseEndpoint`, with no `browseId` anywhere in the response. The old
    /// fallback ("pass the handle through unchanged, /browse accepts @handle as
    /// browseId") does NOT hold for these — confirmed live: `/browse` with
    /// `browseId: "@nieuwsuur"` returns HTTP 400 — which is GitHub issue #79.
    ///
    /// So when `resolve_url` doesn't yield a `browseId`, fall back to searching
    /// for the handle and matching a `channelRenderer` result's
    /// `canonicalBaseUrl` against it — this is how the real channel ID
    /// (`UCExcZNwh_3Mwm4fF4VSiu2w` for `@nieuwsuur`) was found and verified live.
    private func resolveChannelHandle(_ handle: String) async throws -> String {
        let handleURL = "https://www.youtube.com/\(handle)"
        var body = makeBody(client: webClientContext)
        body["url"] = handleURL
        tubeLog.notice("resolveChannelHandle url=\(handleURL, privacy: .public)")
        do {
            let data = try await post(endpoint: "navigation/resolve_url", body: body, for: .catalog)
            // Standard shape: { "endpoint": { "browseEndpoint": { "browseId": "UCxxx" } } }
            let endpoint = data["endpoint"] as? [String: Any]
            if let browseId = (endpoint?["browseEndpoint"] as? [String: Any])?["browseId"] as? String,
               !browseId.isEmpty {
                tubeLog.notice("resolveChannelHandle resolved \(handle, privacy: .public) → \(browseId, privacy: .public)")
                return browseId
            }
            // Some channels return a urlEndpoint instead of browseEndpoint — fall through.
            let topKeys = data.keys.joined(separator: ", ")
            tubeLog.warning("resolveChannelHandle: unexpected response keys=[\(topKeys, privacy: .public)] — trying search fallback")
        } catch {
            // resolve_url threw (e.g. HTTP error, consent wall in EU) — fall through.
            tubeLog.warning("resolveChannelHandle: resolve_url threw \(error, privacy: .public) — trying search fallback")
        }
        if let found = try await searchForChannelHandle(handle) {
            tubeLog.notice("resolveChannelHandle: search fallback resolved \(handle, privacy: .public) → \(found, privacy: .public)")
            return found
        }
        // Last resort: pass the handle through unchanged. YouTube's /browse
        // endpoint accepts @handle as a browseId for most (but not all) channels.
        tubeLog.warning("resolveChannelHandle: search fallback found no match — falling back to handle-as-browseId")
        return handle
    }

    /// Searches for `handle` (e.g. "@nieuwsuur") and returns the `UC…` channel ID
    /// of the first `channelRenderer` result whose `canonicalBaseUrl` matches it.
    private func searchForChannelHandle(_ handle: String) async throws -> String? {
        let query = handle.hasPrefix("@") ? String(handle.dropFirst()) : handle
        var body = makeBody(client: webClientContext)
        body["query"] = query
        body["params"] = "EgIQAg%3D%3D" // search filter: channels only
        let data = try await post(endpoint: "search", body: body, for: .catalog)
        let targetPath = "/" + handle.lowercased()

        var found: String? = nil
        func walk(_ obj: Any, depth: Int = 0) {
            guard found == nil, depth < 50 else { return }
            if let dict = obj as? [String: Any] {
                if let renderer = dict["channelRenderer"] as? [String: Any],
                   let channelId = renderer["channelId"] as? String, !channelId.isEmpty {
                    let runs = ((renderer["longBylineText"] as? [String: Any])?["runs"] as? [[String: Any]]) ?? []
                    let canonicalBaseUrl = runs.first
                        .flatMap { ($0["navigationEndpoint"] as? [String: Any]) }
                        .flatMap { ($0["browseEndpoint"] as? [String: Any]) }
                        .flatMap { $0["canonicalBaseUrl"] as? String }
                    if canonicalBaseUrl?.lowercased() == targetPath {
                        found = channelId
                        return
                    }
                }
                for value in dict.values { walk(value, depth: depth + 1) }
            } else if let arr = obj as? [Any] {
                for item in arr { walk(item, depth: depth + 1) }
            }
        }
        walk(data)
        return found
    }

    private func parseChannel(from json: [String: Any], channelId: String) throws -> (Channel, VideoGroup) {
        let headerDict = json["header"] as? [String: Any]
        tubeLog.notice("parseChannel header keys=[\((headerDict?.keys.joined(separator: ",")) ?? "nil", privacy: .public)]")
        let header = headerDict?["c4TabbedHeaderRenderer"] as? [String: Any]
            ?? headerDict?["pageHeaderRenderer"] as? [String: Any]
        let title = header.flatMap { $0["title"] as? String }
            ?? (header?["pageTitle"] as? String)
            ?? {
                // pageHeaderRenderer uses content.pageHeaderViewModel.title.content
                if let content = (header?["content"] as? [String: Any])?["pageHeaderViewModel"] as? [String: Any] {
                    return (content["title"] as? [String: Any]).flatMap { extractText($0) }
                        ?? content["title"] as? String
                }
                return nil
            }()
            ?? ""
        tubeLog.notice("parseChannel header=\(header != nil ? "found" : "nil", privacy: .public) title='\(title, privacy: .public)'")
        let description = header
            .flatMap { $0["description"] as? [String: Any] }
            .flatMap { extractText($0) }
        // avatar: c4TabbedHeaderRenderer uses avatar.thumbnails, pageHeaderRenderer uses banner or content avatar
        let thumbURL: URL? = {
            // c4TabbedHeaderRenderer path
            if let url = ((header?["avatar"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?
                .last.flatMap({ $0["url"] as? String }).flatMap({ URL(string: $0) }) {
                return url
            }
            // pageHeaderViewModel path: content.pageHeaderViewModel.image.decoratedAvatarViewModel.avatar.avatarViewModel.image.sources
            if let hvm = (header?["content"] as? [String: Any])?["pageHeaderViewModel"] as? [String: Any],
               let sources = ((((hvm["image"] as? [String: Any])?["decoratedAvatarViewModel"] as? [String: Any])?["avatar"] as? [String: Any])?["avatarViewModel"] as? [String: Any])?["image"] as? [String: Any],
               let urlStr = (sources["sources"] as? [[String: Any]])?.last?["url"] as? String {
                return URL(string: urlStr)
            }
            // metadata fallback: json.metadata.channelMetadataRenderer.avatar.thumbnails
            if let urlStr = (((json["metadata"] as? [String: Any])?["channelMetadataRenderer"] as? [String: Any])?["avatar"] as? [String: Any]).flatMap({ ($0["thumbnails"] as? [[String: Any]])?.last?["url"] as? String }) {
                return URL(string: urlStr)
            }
            return nil
        }()
        let subscribers = header.flatMap { $0["subscriberCountText"] as? [String: Any] }.flatMap { extractText($0) }

        // Prefer the canonical UC… channelId from channelMetadataRenderer.externalId over
        // the browseId parameter — when a @handle is passed as browseId the parameter is
        // the handle string, not the UC… ID. Using externalId ensures the stored Channel.id
        // is always the stable UC-format identifier regardless of the browse path used (#185).
        let resolvedChannelId: String = {
            if let meta = (json["metadata"] as? [String: Any])?["channelMetadataRenderer"] as? [String: Any],
               let extId = meta["externalId"] as? String, extId.hasPrefix("UC") {
                if extId != channelId {
                    tubeLog.notice("parseChannel: externalId=\(extId, privacy: .public) replaces browseId=\(channelId, privacy: .public)")
                }
                return extId
            }
            return channelId
        }()

        let channel = Channel(
            id: resolvedChannelId,
            title: title,
            description: description,
            thumbnailURL: thumbURL,
            subscriberCount: subscribers
        )
        let videoGroup = try parseVideoGroup(from: json, title: title)
        return (channel, videoGroup)
    }
}
