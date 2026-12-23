import Foundation
import os

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

// MARK: - Player endpoints and playback tracking

extension InnerTubeAPI {

    /// Fetches only the exact publication calendar day from the existing
    /// InnerTube player metadata path. Stream URLs are never logged or retained.
    public func fetchExactPublicationDate(videoId: String) async throws -> Date? {
        func body(client: [String: Any]) -> [String: Any] {
            var value = makeBody(client: client)
            value["videoId"] = videoId
            value["racyCheckOk"] = true
            value["contentCheckOk"] = true
            return value
        }

        var lastError: Error?
        var receivedMetadataResponse = false
        do {
            let json = try await postPlayer(body: body(client: iosClientContext), for: .enrichment)
            receivedMetadataResponse = true
            if let date = exactPublicationDate(from: json) { return date }
        } catch {
            lastError = error
        }

        // The existing WEB player path is a bounded fallback for renderer/client
        // variants that omit microformat on iOS. It uses the same legitimate
        // InnerTube client contract already used by downloads.
        do {
            let json = try await post(endpoint: "player", body: body(client: webClientContext), for: .enrichment)
            receivedMetadataResponse = true
            if let date = exactPublicationDate(from: json) { return date }
        } catch {
            lastError = error
        }

        // Some channel/playlist/lockup variants omit microformat from both
        // player clients while the public watch document still exposes the
        // locale-independent schema.org/player date. Fetch only this page and
        // retain neither its URL nor body after parsing.
        do {
            var components = URLComponents(string: "https://www.youtube.com/watch")!
            components.queryItems = [URLQueryItem(name: "v", value: videoId)]
            guard let url = components.url else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = Self.requestTimeoutInterval
            request.setValue(InnerTubeClients.Web.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/html", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request, .enrichment)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let html = String(data: data, encoding: .utf8)
            else { return nil }
            receivedMetadataResponse = true
            if let date = YouTubePublicationDateParser.parseWatchHTML(html) { return date }
        } catch {
            lastError = error
        }

        if !receivedMetadataResponse, let lastError { throw lastError }
        return nil
    }

    // MARK: - Player stream URLs

    public func fetchPlayerInfo(videoId: String) async throws -> PlayerInfo {
        var body = makeBody(client: iosClientContext)
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        let data = try await postPlayer(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the Android client.
    /// Used as the primary download fallback: Android CDN URLs are signed with
    /// `c=ANDROID` and are reliably downloadable with a standard Android UA.
    /// Unlike TVHTML5-signed URLs, these do not require session cookies.
    public func fetchPlayerInfoAndroid(videoId: String) async throws -> PlayerInfo {
        var body = makeBody(client: androidClientContext)
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        let data = try await postAndroid(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the current JS-less visionOS client.
    public func fetchPlayerInfoVisionOS(videoId: String) async throws -> PlayerInfo {
        let startedWithoutVisitorData = visitorData == nil
        var clientFields = (visionOSClientContext["client"] as? [String: Any]) ?? [:]
        if let visitorData { clientFields["visitorData"] = visitorData }
        var body = makeBody(client: ["client": clientFields])
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        body["playbackContext"] = [
            "contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]
        ]
        var data = try await postVisionOS(body: body)

        // A cold request may be rejected as a bot check while still issuing the
        // visitor identity needed by the next request. Accept that identity and
        // retry exactly once with matching body and header state.
        if startedWithoutVisitorData,
           let responseContext = data["responseContext"] as? [String: Any],
           let seededVisitorData = responseContext["visitorData"] as? String,
           !seededVisitorData.isEmpty {
            visitorData = seededVisitorData
            clientFields["visitorData"] = seededVisitorData
            body = makeBody(client: ["client": clientFields])
            body["videoId"] = videoId
            body["racyCheckOk"] = true
            body["contentCheckOk"] = true
            body["playbackContext"] = [
                "contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]
            ]
            data = try await postVisionOS(body: body)
        }
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the Android VR (Oculus) client.
    /// Uses the correct Android VR transport (nameID=28, Oculus UA on googleapis.com)
    /// so YouTube identifies the request as an Oculus Quest client — not a Web client.
    /// Per yt-dlp (May 2026): android_vr returns `hlsManifestUrl` (no rqh=1 required)
    /// when the request includes `html5Preference: HTML5_PREF_WANTS` — yt-dlp injects
    /// this via `_generate_player_context` for ALL clients. Without it, YouTube returns
    /// `serverAbrStreamingUrl` (SABR only, not AVPlayer-compatible).
    public func fetchPlayerInfoAndroidVR(videoId: String) async throws -> PlayerInfo {
        // Mirror yt-dlp's _generate_player_context: send html5Preference for all clients.
        // Also inject visitorData so YouTube session resolution works (matches yt-dlp's
        // X-Goog-Visitor-Id header → client visitorData field).
        var clientFields = (androidVRClientContext["client"] as? [String: Any]) ?? [:]
        if let vd = visitorData { clientFields["visitorData"] = vd }

        // android_vr has REQUIRE_JS_PLAYER=False → sts may be nil; that is fine.
        // yt-dlp still passes sts when available, so we do the same.
        let sts = await fetchSignatureTimestampIfNeeded()
        var cpbc: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts { cpbc["signatureTimestamp"] = sts }

        var body = makeBody(client: ["client": clientFields])
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        body["playbackContext"] = ["contentPlaybackContext": cpbc]
        let data = try await postAndroidVR(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the WEB_EMBEDDED_PLAYER client (nameID=56).
    /// Replaced the deprecated TVHTML5_SIMPLY_EMBEDDED_PLAYER (nameID=85) which YouTube
    /// blocked in 2026 with "no longer supported in this application or device".
    /// Returns an HLS manifest for most embeddable videos without requiring a PO token.
    /// `thirdParty.embedUrl` is required — without it YouTube returns the same rejection.
    public func fetchPlayerInfoTVEmbedded(videoId: String) async throws -> PlayerInfo {
        var body = makeBody(client: tvEmbeddedClientContext)
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        // thirdParty.embedUrl: required by WEB_EMBEDDED_PLAYER to prove legitimate embed.
        // yt-dlp's _fix_embedded_ytcfg() injects this for any *_embedded client variant.
        // Without it, YouTube returns "no longer supported in this application or device".
        // Use the standard YouTube embed URL for this video as the embedUrl.
        body["thirdParty"] = [
            "embedUrl": "https://www.youtube.com/embed/\(videoId)"
        ]
        var comps = URLComponents(string: "https://www.youtube.com/watch")!
        comps.queryItems = [URLQueryItem(name: "v", value: videoId)]
        let referer = comps.url?.absoluteString ?? "https://www.youtube.com"
        body["playbackContext"] = [
            "contentPlaybackContext": [
                "referer": referer,
                "html5Preference": "HTML5_PREF_WANTS",
            ]
        ]
        let data = try await postTVEmbedded(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the WEB client with macOS Safari UA (yt-dlp `web_safari`).
    /// Per yt-dlp empirical testing (May 2026), this client returns `hlsManifestUrl` for
    /// non-embeddable videos where all other clients return only `serverAbrStreamingUrl`.
    /// The Safari UA is the key differentiator — nameID=1 with Chrome UA does not return
    /// HLS manifest. HLS segments from manifest.googlevideo.com do not require pot= tokens.
    public func fetchPlayerInfoWebSafari(videoId: String) async throws -> PlayerInfo {
        let sts = await fetchSignatureTimestampIfNeeded()
        var cpbc: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts { cpbc["signatureTimestamp"] = sts }

        var body = makeBody(client: webSafariClientContext)
        body["videoId"] = videoId
        body["playbackContext"] = ["contentPlaybackContext": cpbc]
        let data = try await postWebSafari(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the MWEB (m.youtube.com, iPad Safari) client.    /// Per yt-dlp, MWEB does not require a PO Token for HLS (`required=False`) and has
    /// no embedding restriction — it may return `hlsManifestUrl` for videos that
    /// WEB_EMBEDDED_PLAYER cannot serve (e.g. embedding-disabled content).
    /// Mirrors the TVAuth request pattern: injects html5Preference + signatureTimestamp +
    /// visitorData + Bearer auth so YouTube returns `streamingData` rather than
    /// "The page needs to be reloaded" (the same fix that unlocked the TV auth client).
    public func fetchPlayerInfoMWEB(videoId: String) async throws -> PlayerInfo {
        var clientFields = (mwebClientContext["client"] as? [String: Any]) ?? [:]
        if let vd = visitorData { clientFields["visitorData"] = vd }

        let sts = await fetchSignatureTimestampIfNeeded()
        var cpbc: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts { cpbc["signatureTimestamp"] = sts }

        var body = makeBody(client: ["client": clientFields])
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        body["playbackContext"] = ["contentPlaybackContext": cpbc]

        let data = try await postMWEB(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the WEB_CREATOR (YouTube Studio) client.
    /// Per yt-dlp documentation, this client is exempt from rqh=1 CDN enforcement on
    /// adaptive streams — the returned video/audio URLs do NOT require a pot= token.
    /// Requires a signed-in session (Bearer auth injected by postWebCreator). Without
    /// auth, YouTube returns signInRequired and omits streamingData entirely.
    /// Not part of the default ladder; available to `SourceResolver` as a forced client.
    public func fetchPlayerInfoWebCreator(videoId: String) async throws -> PlayerInfo {
        // Inject visitorData so YouTube's session resolution works correctly.
        var clientFields = (webCreatorClientContext["client"] as? [String: Any]) ?? [:]
        if let vd = visitorData { clientFields["visitorData"] = vd }

        // html5Preference + signatureTimestamp: same as fetchPlayerInfoAuthenticated.
        // Without STS, YouTube may return "The page needs to be reloaded".
        let sts = await fetchSignatureTimestampIfNeeded()
        var cpbc: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts { cpbc["signatureTimestamp"] = sts }

        var body = makeBody(client: ["client": clientFields])
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        body["playbackContext"] = ["contentPlaybackContext": cpbc]
        let data = try await postWebCreator(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the authenticated WEB client (nameID=1, www.youtube.com).
    /// Mirrors yt-dlp's `web` OAuth client: `Bearer {token}` + `X-Goog-AuthUser: 0`.
    /// For authenticated users, adaptive stream URLs from the WEB client do not carry
    /// `rqh=1` CDN enforcement, making this the primary authenticated adaptive path.
    /// Throws `APIError.notAuthenticated` when no auth token is present.
    public func fetchPlayerInfoWebAuthenticated(videoId: String) async throws -> PlayerInfo {
        let sts = await fetchSignatureTimestampIfNeeded()
        var cpbc: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts { cpbc["signatureTimestamp"] = sts }
        var clientFields = (webClientContext["client"] as? [String: Any]) ?? [:]
        if let vd = visitorData { clientFields["visitorData"] = vd }
        var body = makeBody(client: ["client": clientFields])
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        body["playbackContext"] = ["contentPlaybackContext": cpbc]
        let data = try await postWebAuthenticated(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    /// Fetches player info using the authenticated iOS client.
    /// The unauthenticated iOS player request omits `streamingData` for some videos
    /// (e.g. embed-disabled or account-restricted content). Adding a Bearer auth token
    /// may cause YouTube to return an HLS manifest and adaptive streams without `rqh=1`.
    /// Falls back to `fetchPlayerInfo` (unauthenticated) when no auth token is stored.
    public func fetchPlayerInfoiOSAuthenticated(videoId: String) async throws -> PlayerInfo {
        var body = makeBody(client: iosClientContext)
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        let data = try await postPlayerAuthenticated(body: body)
        return try parsePlayerInfo(from: data, videoId: videoId)
    }

    public func fetchPlayerInfoAuthenticated(videoId: String) async throws -> PlayerInfo {
        // Build a TV client context that includes visitorData when available.
        // YouTube's TV auth endpoint needs visitorData inside context.client to correctly
        // identify the session; without it, sign-in-required or region-gated videos return
        // UNPLAYABLE even when the Bearer token is valid.
        var clientFields = (tvClientContext["client"] as? [String: Any]) ?? [:]
        let hadVisitorData = visitorData != nil
        if let vd = visitorData { clientFields["visitorData"] = vd }

        // signatureTimestamp (STS) validates the player JS version on YouTube's backend.
        // Without it, TV auth player requests return "The page needs to be reloaded" for
        // sign-in-required or age-restricted content even with a valid Bearer token.
        let sts = await fetchSignatureTimestampIfNeeded()
        var cpbc: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts { cpbc["signatureTimestamp"] = sts }

        let attToken = await fetchAttestationToken(videoId: videoId)

        func buildBody(fields: [String: Any]) -> [String: Any] {
            var body = makeBody(client: ["client": fields])
            body["videoId"] = videoId
            body["racyCheckOk"] = true
            body["contentCheckOk"] = true
            body["playbackContext"] = ["contentPlaybackContext": cpbc]
            if let token = attToken {
                body["serviceIntegrityDimensions"] = ["poToken": token]
            }
            return body
        }

        let firstData = try await postTV(endpoint: "player", body: buildBody(fields: clientFields), for: .streamAddress)

        // TV auth responses always contain responseContext.visitorData, even when unplayable.
        // On the very first call visitorData is nil, which causes YouTube to return no
        // streamingData. Extract and cache it here, then immediately retry so the quality
        // switch succeeds without waiting 60+ s for background browse calls to populate it.
        if !hadVisitorData,
           let rc = firstData["responseContext"] as? [String: Any],
           let newVD = rc["visitorData"] as? String, !newVD.isEmpty {
            tubeLog.notice("TVAuth: seeded visitorData from player response — retrying")
            visitorData = newVD
            var retryFields = (tvClientContext["client"] as? [String: Any]) ?? [:]
            retryFields["visitorData"] = newVD
            let retryData = try await postTV(endpoint: "player", body: buildBody(fields: retryFields), for: .streamAddress)
            return try parsePlayerInfo(from: retryData, videoId: videoId)
        }

        return try parsePlayerInfo(from: firstData, videoId: videoId)
    }

    /// Fetches end-screen cards for a video using the Web client.
    /// The iOS player client typically omits `endscreen` data; the Web client reliably includes it.
    /// Returns an empty array if no end cards are available or the request fails.
    public func fetchEndCards(videoId: String) async throws -> [EndCard] {
        var body = makeBody(client: webClientContext)
        body["videoId"] = videoId
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        let data = try await post(endpoint: "player", body: body, for: .recommendations)
        let cards = parseEndCards(from: data)
        tubeLog.notice("fetchEndCards id=\(videoId, privacy: .public) → \(cards.count, privacy: .public) cards")
        return cards
    }
}
