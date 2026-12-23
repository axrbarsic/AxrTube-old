import Foundation
import os

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

extension InnerTubeAPI {
    /// Generates a Client Playback Nonce (CPN) — a random 16-character base64url string.
    /// YouTube uses this to attribute a view to an account and record it in watch history.
    /// Must be generated once per playback session and used in every tracking ping.
    public static func generateCPN() -> String {
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        let chars = Array(alphabet)
        return String((0..<16).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    /// Fires `videostatsPlaybackUrl` to record the video start in the user's YouTube watch history.
    /// Must be called once when AVPlayerItem becomes `readyToPlay`.
    /// Mirrors Android's `VideoStateController` stats-ping behaviour in MediaServiceCore.
    /// - Parameters:
    ///   - videoId: The YouTube video ID being watched.
    ///   - cpn: The Client Playback Nonce for this session (see `generateCPN()`).
    ///   - trackingURLs: Tracking URLs from the player response; if nil, falls back to constructed URLs.
    public func reportPlaybackStarted(videoId: String, cpn: String, trackingURLs: PlaybackTrackingURLs?) async {
        let url = trackingURLs?.playbackURL ?? Self.fallbackPlaybackURL(videoId: videoId)
        let extraParams: [String: String] = [
            "ver":   "2",
            "cpn":   cpn,
            "docid": videoId,
            "cmt":   "0",
        ]
        await pingTrackingURL(url, extraParams: extraParams)
        tubeLog.notice("reportPlaybackStarted: videoId=\(videoId, privacy: .public) cpn=\(cpn.prefix(4), privacy: .public)… usedFallback=\(trackingURLs == nil, privacy: .public)")
    }

    /// Fires `videostatsWatchtimeUrl` to record a watched interval in the user's YouTube watch history.
    /// Should be called when playback stops/pauses/ends.
    /// - Parameters:
    ///   - videoId: The YouTube video ID being watched.
    ///   - cpn: The same Client Playback Nonce used in `reportPlaybackStarted`.
    ///   - trackingURLs: Tracking URLs from the player response; if nil, falls back to constructed URLs.
    ///   - segmentStart: Playhead position (seconds) when the current play segment began.
    ///   - segmentEnd: Playhead position (seconds) when the current play segment ended (i.e. now).
    public func reportWatchtime(
        videoId: String,
        cpn: String,
        trackingURLs: PlaybackTrackingURLs?,
        segmentStart: TimeInterval,
        segmentEnd: TimeInterval
    ) async {
        let url = trackingURLs?.watchtimeURL ?? Self.fallbackWatchtimeURL(videoId: videoId)
        let extraParams: [String: String] = [
            "ver":   "2",
            "cpn":   cpn,
            "docid": videoId,
            "cmt":   String(format: "%.3f", segmentEnd),
            "st":    String(format: "%.3f", segmentStart),
            "et":    String(format: "%.3f", segmentEnd),
        ]
        await pingTrackingURL(url, extraParams: extraParams)
        tubeLog.notice("reportWatchtime: videoId=\(videoId, privacy: .public) st=\(Int(segmentStart))s et=\(Int(segmentEnd))s")
    }

    /// Fetches account-bound playback tracking URLs by making an authenticated WEB-client
    /// `/player` request. The iOS-client player request (used for HLS stream URLs) is
    /// unauthenticated, so its `playbackTracking` URLs carry no account context. A WEB-client
    /// request on www.youtube.com (the same endpoint the IFrame player and youtube.com use)
    /// returns URLs that YouTube has pre-bound to the signed-in account server-side — pinging
    /// those URLs records the view in watch history.
    ///
    /// Endpoint: `https://www.youtube.com/youtubei/v1/player` via `postWebSafari`. The web
    /// client uses **SAPISIDHASH** auth when `self.sapisid` is set (obtained from
    /// `AuthService.fetchYouTubeWebCookies()` after every device-code sign-in — see
    /// `AuthService+DeviceFlow.swift:71`), or falls back to Bearer+X-Goog-AuthUser when no
    /// SAPISID is available. Both are legitimate web-session auth schemes from YouTube's
    /// perspective.
    ///
    /// Why not the TV client on googleapis.com (the previous implementation): the
    /// googleapis.com InnerTube surface is a restricted API that exposes
    /// streamingData/playabilityStatus/videoDetails but does NOT include `playbackTracking`
    /// in the response. Confirmed live (user retest after #288's three fixes, 2026-07-08):
    /// the TV endpoint returned videoDetails/playabilityStatus but the `playbackTracking`
    /// key was always absent. The www.youtube.com web endpoint reliably returns it.
    ///
    /// Called in parallel with the primary iOS player fetch; only the tracking URLs are kept.
    public func fetchAuthenticatedTrackingURLs(videoId: String) async -> PlaybackTrackingURLs? {
        guard authToken != nil || sapisid != nil else { return nil }
        do {
            let body = await buildTrackingURLsBody(videoId: videoId)
            let data = try await postWebSafari(body: body, for: .watchHistory)
            guard
                let tracking  = data["playbackTracking"] as? [String: Any],
                let pbStr      = (tracking["videostatsPlaybackUrl"]  as? [String: Any])?["baseUrl"] as? String,
                let wtStr      = (tracking["videostatsWatchtimeUrl"] as? [String: Any])?["baseUrl"] as? String,
                let pbURL      = URL(string: pbStr),
                let wtURL      = URL(string: wtStr)
            else {
                tubeLog.notice("fetchAuthenticatedTrackingURLs: no tracking data in WEB player response for \(videoId, privacy: .public)")
                return nil
            }
            tubeLog.notice("fetchAuthenticatedTrackingURLs: account-bound URLs obtained for \(videoId, privacy: .public)")
            return PlaybackTrackingURLs(playbackURL: pbURL, watchtimeURL: wtURL)
        } catch {
            tubeLog.error("fetchAuthenticatedTrackingURLs failed for \(videoId, privacy: .public): \(error, privacy: .public)")
            return nil
        }
    }

    /// Same as `fetchAuthenticatedTrackingURLs(videoId:)` but uses the supplied token directly
    /// instead of reading `self.authToken`. Use this when the caller holds the token but cannot
    /// guarantee that `setAuthToken` has already propagated to the actor (e.g. prefetch tasks
    /// that start before `PlaybackViewModel.updateAuthToken` has had a chance to run).
    public func fetchAuthenticatedTrackingURLs(videoId: String, usingToken token: String) async -> PlaybackTrackingURLs? {
        do {
            let body = await buildTrackingURLsBody(videoId: videoId)
            // Use the explicit token for this request only. Never seed actor auth
            // state from a caller-held token: that token may belong to a session
            // that was signed out while this task was in flight.
            let data = try await postWebSafari(body: body, explicitBearerToken: token, for: .watchHistory)
            guard
                let tracking  = data["playbackTracking"] as? [String: Any],
                let pbStr      = (tracking["videostatsPlaybackUrl"]  as? [String: Any])?["baseUrl"] as? String,
                let wtStr      = (tracking["videostatsWatchtimeUrl"] as? [String: Any])?["baseUrl"] as? String,
                let pbURL      = URL(string: pbStr),
                let wtURL      = URL(string: wtStr)
            else {
                tubeLog.notice("fetchAuthenticatedTrackingURLs: no tracking data in WEB player response for \(videoId, privacy: .public)")
                return nil
            }
            tubeLog.notice("fetchAuthenticatedTrackingURLs: account-bound URLs obtained for \(videoId, privacy: .public)")
            return PlaybackTrackingURLs(playbackURL: pbURL, watchtimeURL: wtURL)
        } catch {
            tubeLog.error("fetchAuthenticatedTrackingURLs failed for \(videoId, privacy: .public): \(error, privacy: .public)")
            return nil
        }
    }

    /// Builds the WEB-client `/player` body for a tracking-URLs-only request on
    /// www.youtube.com (via postWebSafari). Mirrors `fetchPlayerInfoWebSafari`'s body shape:
    /// the web client + `playbackContext.contentPlaybackContext` (with optional
    /// `signatureTimestamp`). The web endpoint does not use the TV `att/get` attestation
    /// (`fetchAttestationToken` would fail on the web transport), so the previous
    /// `serviceIntegrityDimensions.poToken` line is removed.
    ///
    /// History: an earlier version of this function used the TV client on googleapis.com
    /// (a restricted API that does not return `playbackTracking` at all), then was updated
    /// to use a richer body shape with the TV client — which still didn't return
    /// `playbackTracking`. The actual fix is the endpoint, not the body — confirmed live
    /// (user retest 2026-07-08).
    private func buildTrackingURLsBody(videoId: String) async -> [String: Any] {
        var clientFields = (webSafariClientContext["client"] as? [String: Any]) ?? [:]
        if let vd = visitorData { clientFields["visitorData"] = vd }
        let sts = await fetchSignatureTimestampIfNeeded()
        var cpbc: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
        if let sts { cpbc["signatureTimestamp"] = sts }

        var body = makeBody(client: ["client": clientFields])
        body["videoId"] = videoId
        body["playbackContext"] = ["contentPlaybackContext": cpbc]
        return body
    }

    /// Appends extra query parameters to a YouTube stats URL and fires a fire-and-forget GET.
    /// Only adds parameters that are not already present in the base URL — preserving
    /// the `cpn`, `docid`, and other session params YouTube embedded in the tracking URL.
    private func pingTrackingURL(_ baseURL: URL, extraParams: [String: String]) async {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        var items = comps?.queryItems ?? []
        for (key, value) in extraParams {
            // Preserve params already in the base URL (e.g. cpn, docid, ver that
            // YouTube's stats server embedded and validates). Only append missing ones.
            if !items.contains(where: { $0.name == key }) {
                items.append(URLQueryItem(name: key, value: value))
            }
        }
        comps?.queryItems = items
        guard let url = comps?.url else {
            tubeLog.error("pingTrackingURL: failed to build URL from \(baseURL, privacy: .public)")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(iosUserAgent, forHTTPHeaderField: "User-Agent")
        // Auth header is required — without it YouTube treats the ping as anonymous
        // and does not record the view in the account's watch history.
        if let token = authToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        // BUG-006 fix: log errors and retry once for transient failures instead of silently discarding.
        //
        // The response body is also logged (truncated to 200 chars). The stats server returns
        // 200 for both credited and silently-dropped pings — without the body, the caller
        // cannot tell whether the view was actually attributed. This is the only signal
        // available to diagnose the #51/#78 attribution issue (ping returns 200 but the
        // view does not appear in the user's history). When c= and cver= in the URL
        // don't match what the server expects for the auth context, the server's body
        // is typically an "ok: false" / error code, but the HTTP status is still 200.
        do {
            let (data, response) = try await session.data(for: request, .watchHistory)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                tubeLog.warning("pingTrackingURL: HTTP \(http.statusCode) for \(url.absoluteString.prefix(120), privacy: .public)")
            } else {
                let bodyPreview = String(data: data.prefix(200), encoding: .utf8)?
                    .replacingOccurrences(of: "\n", with: " ")
                    ?? "(non-utf8 \(data.count) bytes)"
                tubeLog.notice("pingTrackingURL: ok — body=\(bodyPreview, privacy: .public) for \(url.absoluteString.prefix(120), privacy: .public)")
            }
        } catch is CancellationError {
            // Task was cancelled (user navigated away) — expected, do not retry.
        } catch {
            tubeLog.warning("pingTrackingURL: transient error (\(error.localizedDescription, privacy: .public)) — retrying once")
            do {
                let (data, response) = try await session.data(for: request, .watchHistory)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    tubeLog.error("pingTrackingURL: retry HTTP \(http.statusCode) for \(url.absoluteString.prefix(120), privacy: .public)")
                } else {
                    let bodyPreview = String(data: data.prefix(200), encoding: .utf8)?
                        .replacingOccurrences(of: "\n", with: " ")
                        ?? "(non-utf8 \(data.count) bytes)"
                    tubeLog.notice("pingTrackingURL: retry ok — body=\(bodyPreview, privacy: .public) for \(url.absoluteString.prefix(120), privacy: .public)")
                }
            } catch {
                tubeLog.error("pingTrackingURL: retry also failed — \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Constructs a fallback playback stats URL for when the player response omits `playbackTracking`.
    /// Matches the pattern used by YouTube.js and Android MediaServiceCore. Includes `c=TVHTML5`
    /// so YouTube's stats server attributes the view to a legitimate client+session — without
    /// `c=`, the ping returns 200 but is not credited to the user's history (this is the second
    /// root cause of the #78 history-not-recorded bug, complementing the endpoint fix in
    /// `fetchAuthenticatedTrackingURLs`).
    private static func fallbackPlaybackURL(videoId: String) -> URL {
        var comps = URLComponents(string: "https://www.youtube.com/api/stats/playback")!
        comps.queryItems = [
            URLQueryItem(name: "ns",    value: "yt"),
            URLQueryItem(name: "el",    value: "detailpage"),
            URLQueryItem(name: "docid", value: videoId),
            URLQueryItem(name: "c",     value: "TVHTML5"),
        ]
        return comps.url!
    }

    /// Constructs a fallback watchtime stats URL for when the player response omits `playbackTracking`.
    /// See `fallbackPlaybackURL` for the rationale on `c=TVHTML5`.
    private static func fallbackWatchtimeURL(videoId: String) -> URL {
        var comps = URLComponents(string: "https://www.youtube.com/api/stats/watchtime")!
        comps.queryItems = [
            URLQueryItem(name: "ns",    value: "yt"),
            URLQueryItem(name: "el",    value: "detailpage"),
            URLQueryItem(name: "docid", value: videoId),
            URLQueryItem(name: "c",     value: "TVHTML5"),
        ]
        return comps.url!
    }

    static func fallbackPlaybackURLForTesting(videoId: String) -> URL {
        fallbackPlaybackURL(videoId: videoId)
    }

    static func fallbackWatchtimeURLForTesting(videoId: String) -> URL {
        fallbackWatchtimeURL(videoId: videoId)
    }
}
