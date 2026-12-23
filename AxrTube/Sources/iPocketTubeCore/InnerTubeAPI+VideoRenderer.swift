import Foundation
import os

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

extension InnerTubeAPI {
    func parseVideoRenderer(_ r: [String: Any]) -> Video? {
        guard let videoId = r["videoId"] as? String else { return nil }
        let title = (r["title"] as? [String: Any]).flatMap { extractText($0) }
            ?? (r["headline"] as? [String: Any]).flatMap { extractText($0) }
            ?? ""
        let channelTitle = (r["ownerText"] as? [String: Any]).flatMap { extractText($0) }
            ?? (r["shortBylineText"] as? [String: Any]).flatMap { extractText($0) }
            ?? ""

        // channelId: ownerText (videoRenderer) or shortBylineText (gridVideoRenderer)
        let channelId: String? = {
            let sourceKey = r["ownerText"] != nil ? "ownerText" : "shortBylineText"
            guard let runs = (r[sourceKey] as? [String: Any])?["runs"] as? [[String: Any]],
                  let first = runs.first,
                  let nav = first["navigationEndpoint"] as? [String: Any],
                  let browse = nav["browseEndpoint"] as? [String: Any]
            else { return nil }
            return browse["browseId"] as? String
        }()

        let thumbnails = (r["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
        let thumbURL = thumbnails?.last.flatMap { $0["url"] as? String }.flatMap { URL(string: $0) }

        // duration: lengthText (videoRenderer) or thumbnailOverlays[N].thumbnailOverlayTimeStatusRenderer.text (gridVideoRenderer)
        let lengthText: String? = (r["lengthText"] as? [String: Any]).flatMap { extractText($0) }
            ?? (r["thumbnailOverlays"] as? [[String: Any]])?
                .compactMap { ($0["thumbnailOverlayTimeStatusRenderer"] as? [String: Any])?["text"] as? [String: Any] }
                .first.flatMap { extractText($0) }
        let duration = lengthText.flatMap { parseDuration($0) }

        let viewCountText = (r["viewCountText"] as? [String: Any]).flatMap { extractText($0) }
            // BUG-014 fix: fall back to shortViewCountText when viewCountText is absent (some locales/auth configs).
            ?? (r["shortViewCountText"] as? [String: Any]).flatMap { extractText($0) }
        let viewCount = viewCountText.flatMap { extractNumber($0) }
            // Further fallback: direct integer field (rare, but present in some compact API responses).
            ?? r["viewCount"] as? Int

        let isLive = (r["badges"] as? [[String: Any]])?.contains {
            (($0["metadataBadgeRenderer"] as? [String: Any])?["style"] as? String) == "BADGE_STYLE_TYPE_LIVE_NOW"
        } ?? false

        let hasReelEndpoint = (r["navigationEndpoint"] as? [String: Any])?["reelWatchEndpoint"] != nil
        let hasShortOverlay = (r["thumbnailOverlays"] as? [[String: Any]])?.contains {
            ($0["thumbnailOverlayTimeStatusRenderer"] as? [String: Any])?["style"] as? String == "SHORTS"
        } ?? false
        // The overlay is a weak signal: YouTube also renders it on long-form grid
        // cards. reelWatchEndpoint is authoritative; the overlay only counts as a
        // Short when the duration (if known) is within the Shorts window.
        let isShort = hasReelEndpoint || (hasShortOverlay && (duration.map { $0 <= 180 } ?? true))
        if isShort {
            let signal: String
            if hasReelEndpoint {
                signal = "reelWatchEndpoint"
            } else {
                signal = "overlayStyle"
            }
            tubeLog.debug("videoRenderer isShort=true id=\(videoId, privacy: .public) signal=\(signal, privacy: .public) duration=\(Int(duration ?? -1))")
        }

        let badges = (r["badges"] as? [[String: Any]])?.compactMap {
            ($0["metadataBadgeRenderer"] as? [String: Any])?["label"] as? String
        } ?? []

        let watchProgress: Double? = (r["thumbnailOverlays"] as? [[String: Any]])?
            .compactMap { ($0["thumbnailOverlayResumePlaybackRenderer"] as? [String: Any])
                .flatMap { $0["percentDurationWatched"] as? Double } }
            .first.map { $0 / 100.0 }

        // Parse feed feedback tokens keyed by icon type from the video's menuRenderer.
        // All three actions share the /feedback endpoint — only the token differs.
        let feedbackTokens: [String: String] = {
            guard let menu = r["menu"] as? [String: Any],
                  let mr = menu["menuRenderer"] as? [String: Any],
                  let items = mr["items"] as? [[String: Any]]
            else { return [:] }
            var result: [String: String] = [:]
            for item in items {
                guard let svc = item["menuServiceItemRenderer"] as? [String: Any],
                      let endpoint = svc["serviceEndpoint"] as? [String: Any],
                      let token = (endpoint["feedbackEndpoint"] as? [String: Any])?["feedbackToken"] as? String,
                      let iconType = (svc["icon"] as? [String: Any])?["iconType"] as? String
                else { continue }
                result[iconType] = token
            }
            return result
        }()

        let publishedTimeText: String? = (r["publishedTimeText"] as? [String: Any]).flatMap { extractText($0) }
            ?? (r["dateText"] as? [String: Any]).flatMap { extractText($0) }
            ?? extractPublicationLabel(from: r)
        // Relative text is presentation metadata only. Exact publication dates
        // are enriched from player microformat and stored in `publishedAt`.
        let publishedAt: Date? = nil
        let _ptv = publishedTimeText ?? "nil"
        tubeLog.notice("videoRenderer id=\(videoId, privacy: .public) publishedTimeText='\(_ptv, privacy: .public)'")

        var video = Video(
            id: videoId,
            title: title,
            channelTitle: channelTitle,
            channelId: channelId,
            thumbnailURL: thumbURL,
            duration: duration,
            viewCount: viewCount,
            publishedAt: publishedAt,
            publishedTimeText: publishedTimeText,
            isLive: isLive,
            isShort: isShort,
            watchProgress: watchProgress,
            badges: badges,
            notInterestedToken: feedbackTokens["NOT_INTERESTED"],
            dontLikeToken: feedbackTokens["DISLIKE"],
            hideChannelToken: feedbackTokens["BLOCK_CHANNEL"]
        )
        video.channelAvatarURL = ChannelAvatarExtractor.avatarURL(in: r)
        return video
    }

    // Playlist video items use shortBylineText/shortViewCountText instead of
    // ownerText/viewCountText which parseVideoRenderer expects.
    func parsePlaylistVideoRenderer(_ r: [String: Any]) -> Video? {
        guard let videoId = r["videoId"] as? String else { return nil }
        let title = (r["title"] as? [String: Any]).flatMap { extractText($0) } ?? ""

        // channelTitle: shortBylineText preferred; ownerText as fallback
        let channelTitle = (r["shortBylineText"] as? [String: Any]).flatMap { extractText($0) }
            ?? (r["ownerText"] as? [String: Any]).flatMap { extractText($0) }
            ?? ""

        // channelId: from shortBylineText or ownerText runs[0].navigationEndpoint.browseEndpoint.browseId
        let channelId: String? = {
            let sourceKey = r["shortBylineText"] != nil ? "shortBylineText" : "ownerText"
            guard let runs = (r[sourceKey] as? [String: Any])?["runs"] as? [[String: Any]],
                  let first = runs.first,
                  let nav = first["navigationEndpoint"] as? [String: Any],
                  let browse = nav["browseEndpoint"] as? [String: Any]
            else { return nil }
            return browse["browseId"] as? String
        }()

        let thumbnails = (r["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
        let thumbURL = thumbnails?.last.flatMap { $0["url"] as? String }.flatMap { URL(string: $0) }

        let lengthText = (r["lengthText"] as? [String: Any]).flatMap { extractText($0) }
        let duration = lengthText.flatMap { parseDuration($0) }

        // viewCount: shortViewCountText preferred; viewCountText as fallback; direct int last
        let viewCountText = (r["shortViewCountText"] as? [String: Any]).flatMap { extractText($0) }
            ?? (r["viewCountText"] as? [String: Any]).flatMap { extractText($0) }
        let viewCount = viewCountText.flatMap { extractNumber($0) } ?? r["viewCount"] as? Int

        let watchProgress: Double? = (r["thumbnailOverlays"] as? [[String: Any]])?
            .compactMap { ($0["thumbnailOverlayResumePlaybackRenderer"] as? [String: Any])
                .flatMap { $0["percentDurationWatched"] as? Double } }
            .first.map { $0 / 100.0 }

        let hasReelEndpoint = (r["navigationEndpoint"] as? [String: Any])?["reelWatchEndpoint"] != nil
        let hasShortOverlay = (r["thumbnailOverlays"] as? [[String: Any]])?.contains {
            ($0["thumbnailOverlayTimeStatusRenderer"] as? [String: Any])?["style"] as? String == "SHORTS"
        } ?? false
        // Mirrors parseVideoRenderer: the overlay alone is a weak signal and only
        // tags a Short when the duration (if known) fits the Shorts window.
        let isShort = hasReelEndpoint || (hasShortOverlay && (duration.map { $0 <= 180 } ?? true))
        if isShort {
            tubeLog.debug("playlistVideoRenderer isShort=true id=\(videoId, privacy: .public) duration=\(Int(duration ?? -1))")
        }

        let publishedTimeText: String? = (r["publishedTimeText"] as? [String: Any]).flatMap { extractText($0) }
            ?? (r["dateText"] as? [String: Any]).flatMap { extractText($0) }
            ?? extractPublicationLabel(from: r)
        // Preserve explicit playlist order; the relative label is never a sort key.
        let publishedAt: Date? = nil
        let _ptp = publishedTimeText ?? "nil"
        tubeLog.notice("playlistVideoRenderer id=\(videoId, privacy: .public) publishedTimeText='\(_ptp, privacy: .public)'")

        return Video(
            id: videoId,
            title: title,
            channelTitle: channelTitle,
            channelId: channelId,
            thumbnailURL: thumbURL,
            duration: duration,
            viewCount: viewCount,
            publishedAt: publishedAt,
            publishedTimeText: publishedTimeText,
            isLive: false,
            isShort: isShort,
            watchProgress: watchProgress,
            badges: []
        )
    }
}
