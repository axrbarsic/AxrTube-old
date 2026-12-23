import Foundation
import os

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

extension InnerTubeAPI {
    // Mirrors: LockupItem.getVideoId(), getTitle(), getThumbnails() in CommonHelper.kt
    func parseLockupViewModel(_ lockup: [String: Any]) -> Video? {
        // videoId: rendererContext.commandContext.onTap.innertubeCommand.{watchEndpoint|reelWatchEndpoint}.videoId
        // Shorts use reelWatchEndpoint; regular videos use watchEndpoint.
        guard let rendererContext = lockup["rendererContext"] as? [String: Any],
              let commandContext = rendererContext["commandContext"] as? [String: Any],
              let onTap = commandContext["onTap"] as? [String: Any],
              let innertubeCommand = onTap["innertubeCommand"] as? [String: Any] else { return nil }

        let reelEndpoint = innertubeCommand["reelWatchEndpoint"] as? [String: Any]
        let watchEndpoint = innertubeCommand["watchEndpoint"] as? [String: Any]
        guard let videoId = reelEndpoint?["videoId"] as? String
                          ?? watchEndpoint?["videoId"] as? String else { return nil }

        // title: metadata.lockupMetadataViewModel.title
        // The field may be a TextViewModel ({"content": "…"}) in newer API responses,
        // or a legacy runs/simpleText dict handled by extractText.
        let lockupMeta = (lockup["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
        let title: String = {
            guard let titleDict = lockupMeta?["title"] as? [String: Any] else { return "" }
            return titleDict["content"] as? String ?? extractText(titleDict) ?? ""
        }()

        // channelTitle + channelId: metadata.lockupMetadataViewModel.metadata.contentMetadataViewModel.metadataRows
        // The first row typically contains the channel name with a browseEndpoint for the channel.
        let metaContentVM = (lockupMeta?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any]
        let metaRows = metaContentVM?["metadataRows"] as? [[String: Any]] ?? []

        let channelTitle: String = {
            guard let firstRow = metaRows.first,
                  let parts = firstRow["metadataParts"] as? [[String: Any]],
                  let firstPart = parts.first,
                  let text = firstPart["text"] as? [String: Any]
            else { return "" }
            return text["content"] as? String ?? extractText(text) ?? ""
        }()

        // channelId: watchEndpoint.channelId (primary) or reelWatchEndpoint.channelId or
        // lockupMetadataViewModel.metadata.contentMetadataViewModel.metadataRows[].metadataParts[]
        //   .text.commandRuns[].onTap.innertubeCommand.browseEndpoint.browseId (fallback)
        let channelId: String? = (watchEndpoint?["channelId"] as? String)
                               ?? (reelEndpoint?["channelId"] as? String) ?? {
            for row in metaRows {
                guard let parts = row["metadataParts"] as? [[String: Any]] else { continue }
                for part in parts {
                    guard let text = part["text"] as? [String: Any],
                          let commandRuns = text["commandRuns"] as? [[String: Any]]
                    else { continue }
                    for run in commandRuns {
                        guard let cmd = (run["onTap"] as? [String: Any])?["innertubeCommand"] as? [String: Any],
                              let browseId = (cmd["browseEndpoint"] as? [String: Any])?["browseId"] as? String,
                              browseId.hasPrefix("UC")
                        else { continue }
                        return browseId
                    }
                }
            }
            return nil
        }()

        // thumbnail: contentImage.thumbnailViewModel.image.thumbnails
        let thumbVM = (lockup["contentImage"] as? [String: Any])?["thumbnailViewModel"] as? [String: Any]
        let thumbnails = (thumbVM?["image"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
        let thumbURL = thumbnails?.last.flatMap { $0["url"] as? String }.flatMap { URL(string: $0) }

        // isShort: only one signal currently (reelWatchEndpoint) — unlike parseVideoRenderer's
        // four signals. GitHub #41 ("Hide Shorts" still leaking through in Home/Subscriptions,
        // confirmed on 4.7) is suspected to be Shorts arriving here via a regular watchEndpoint
        // instead of reelWatchEndpoint, the same gap task #201/BUG-014 fixed for
        // parseVideoRenderer — but parseVideoRenderer's extra signals (overlay style,
        // ustreamerConfig, vertical thumbnail) all need a duration guard to avoid
        // misclassifying landscape videos with portrait thumbnails (task #201), and
        // lockupViewModel never exposes a parsed duration. Rather than ship an unguarded
        // (and therefore riskier) heuristic without a live sample to verify against, log
        // the cases that fall through so the next real occurrence gives a concrete renderer
        // shape to fix precisely.
        let isShort = reelEndpoint != nil
        if isShort {
            tubeLog.debug("lockupViewModel isShort=true id=\(videoId, privacy: .public) signal=reelWatchEndpoint")
        } else {
            // Only log the suspicious case (portrait thumbnail but not flagged as a
            // Short) rather than every regular video — keeps this from flooding the
            // log while still catching #41's likely failure mode.
            let isVerticalThumbnail = thumbnails?.contains {
                let w = ($0["width"] as? Int) ?? 0
                let h = ($0["height"] as? Int) ?? 0
                return h > w && w > 0
            } ?? false
            if isVerticalThumbnail {
                tubeLog.notice("lockupViewModel isShort=false but has portrait thumbnail (#41 diagnostic) id=\(videoId, privacy: .public) thumbDims=\(thumbnails?.map { "\($0["width"] ?? 0)x\($0["height"] ?? 0)" }.joined(separator: ",") ?? "nil", privacy: .public)")
            }
        }

        var publishedTimeText: String?
        let publishedAt: Date? = {
            for row in metaRows.dropFirst() {
                guard let parts = row["metadataParts"] as? [[String: Any]] else { continue }
                for part in parts {
                    guard let text = part["text"] as? [String: Any],
                          let str = text["content"] as? String ?? extractText(text)
                    else { continue }
                    if isPublicationDateLabel(str) {
                        publishedTimeText = str
                        return nil
                    }
                }
            }
            publishedTimeText = extractPublicationLabel(from: lockup)
            return nil
        }()

        return Video(
            id: videoId, title: title, channelTitle: channelTitle, channelId: channelId,
            thumbnailURL: thumbURL, duration: nil,
            viewCount: {
                // BUG-011 fix: extract viewCount from contentMetadataViewModel metadataRows.
                // Row index 1 (second row) often contains "N views" or compact count.
                for row in metaRows.dropFirst() {
                    guard let parts = row["metadataParts"] as? [[String: Any]] else { continue }
                    for part in parts {
                        guard let text = part["text"] as? [String: Any],
                              let str = text["content"] as? String ?? extractText(text)
                        else { continue }
                        if let count = extractNumber(str) { return count }
                    }
                }
                return nil
            }(),
            publishedAt: publishedAt, publishedTimeText: publishedTimeText,
            isLive: false, isShort: isShort, badges: []
        )
    }

    func parseReelItemRenderer(_ r: [String: Any]) -> Video? {
        guard let videoId = r["videoId"] as? String else { return nil }
        let title = (r["headline"] as? [String: Any]).flatMap { extractText($0) } ?? ""
        let thumbnails = (r["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
        let thumbURL = thumbnails?.last.flatMap { $0["url"] as? String }.flatMap { URL(string: $0) }

        // channelTitle: ownerText or shortBylineText — for collab videos YouTube
        // renders multiple runs ("Inequality Media and Robert Reich"). Take only the
        // first run that has a navigationEndpoint (the primary/uploading channel) so
        // video cards show the uploader name rather than the full collab string (#118).
        let channelTitle: String = {
            let ownerDict = (r["ownerText"] as? [String: Any]) ?? (r["shortBylineText"] as? [String: Any])
            if let runs = ownerDict?["runs"] as? [[String: Any]],
               let first = runs.first(where: { $0["navigationEndpoint"] != nil }),
               let text = first["text"] as? String { return text }
            return ownerDict.flatMap { extractText($0) } ?? ""
        }()

        // channelId: navigationEndpoint.reelWatchEndpoint.channelId (primary)
        // or ownerText/shortBylineText runs[0].navigationEndpoint.browseEndpoint.browseId (fallback)
        let channelId: String? = {
            if let channelId = (r["navigationEndpoint"] as? [String: Any])
                .flatMap({ ($0["reelWatchEndpoint"] as? [String: Any])?["channelId"] as? String }) {
                return channelId
            }
            let sourceKey = r["ownerText"] != nil ? "ownerText" : "shortBylineText"
            guard let runs = (r[sourceKey] as? [String: Any])?["runs"] as? [[String: Any]],
                  let first = runs.first,
                  let nav = first["navigationEndpoint"] as? [String: Any],
                  let browse = nav["browseEndpoint"] as? [String: Any]
            else { return nil }
            return browse["browseId"] as? String
        }()

        return Video(
            id: videoId, title: title, channelTitle: channelTitle, channelId: channelId,
            thumbnailURL: thumbURL, duration: nil,
            viewCount: {
                // BUG-011 fix: extract viewCount from viewCountText (runs or simpleText).
                let vcText = (r["viewCountText"] as? [String: Any]).flatMap { extractText($0) }
                return vcText.flatMap { extractNumber($0) }
            }(),
            isLive: false, isShort: true, hasPortraitThumbnail: true, badges: []
        )
    }

    // Used by WEB search responses for #shorts queries (and shelf results in general).
    // YouTube returns Shorts in a reelShelfRenderer → items[] → shortsLockupViewModel
    // structure instead of videoRenderer. The videoId, title, thumbnail, and view
    // count are all available without a secondary network request.
    //
    // Field mapping verified against live API response (2026-05-28):
    //   videoId:   onTap.innertubeCommand.reelWatchEndpoint.videoId
    //   title:     overlayMetadata.primaryText.content
    //   viewCount: overlayMetadata.secondaryText.content  (e.g. "3.3K views")
    //   thumbnail: onTap.innertubeCommand.reelWatchEndpoint.thumbnail.thumbnails[-1].url
    //              or thumbnailViewModel.image.sources[-1].url as fallback
    func parseShortsLockupViewModel(_ r: [String: Any]) -> Video? {
        // videoId — from reelWatchEndpoint inside onTap.innertubeCommand
        guard let onTap = r["onTap"] as? [String: Any],
              let command = onTap["innertubeCommand"] as? [String: Any],
              let reelEp = command["reelWatchEndpoint"] as? [String: Any],
              let videoId = reelEp["videoId"] as? String,
              !videoId.isEmpty
        else { return nil }

        // title — overlayMetadata.primaryText.content
        let title: String = {
            guard let overlay = r["overlayMetadata"] as? [String: Any],
                  let primary = overlay["primaryText"] as? [String: Any],
                  let content = primary["content"] as? String
            else { return "" }
            return content
        }()

        // viewCount — overlayMetadata.secondaryText.content ("3.3K views", "829K views", etc.)
        let viewCount: Int? = {
            guard let overlay = r["overlayMetadata"] as? [String: Any],
                  let secondary = overlay["secondaryText"] as? [String: Any],
                  let content = secondary["content"] as? String
            else { return nil }
            return extractNumber(content)
        }()

        // thumbnail — reelWatchEndpoint.thumbnail.thumbnails[-1] preferred; thumbnailViewModel fallback
        let thumbURL: URL? = {
            if let thumbDict = reelEp["thumbnail"] as? [String: Any],
               let thumbs = thumbDict["thumbnails"] as? [[String: Any]],
               let urlStr = thumbs.last?["url"] as? String {
                return URL(string: urlStr)
            }
            // Fallback: thumbnailViewModel.image.sources[-1].url
            if let tvm = r["thumbnailViewModel"] as? [String: Any],
               let image = tvm["image"] as? [String: Any],
               let sources = image["sources"] as? [[String: Any]],
               let urlStr = sources.last?["url"] as? String {
                return URL(string: urlStr)
            }
            return nil
        }()

        tubeLog.debug("shortsLockupViewModel id=\(videoId, privacy: .public) title=\(title.prefix(40), privacy: .public)")

        return Video(
            id: videoId,
            title: title,
            channelTitle: "",
            channelId: nil,
            thumbnailURL: thumbURL,
            duration: nil,         // not provided; isShort=true is the signal
            viewCount: viewCount,
            publishedAt: nil,
            publishedTimeText: nil,
            isLive: false,
            isShort: true,
            watchProgress: nil,
            badges: []
        )
    }
}
