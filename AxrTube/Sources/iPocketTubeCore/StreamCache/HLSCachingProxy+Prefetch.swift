import Foundation

// MARK: - Up-next head prefetch
//
// Downloads the first seconds of another video into the cache the same
// way a session would (same variant choice, same rendition keys).
extension HLSCachingProxy {
    public func prefetchHead(
        videoID: String, masterURL: URL, headers: [String: String],
        preferredMaxHeight: Int?, seconds: Double = 60, audioOnly: Bool = false,
        preferredRendition: String? = nil, expectedPin: UUID? = nil, allowsMobileNetwork: Bool = true,
        mayContinue: @Sendable () async -> Bool = { NetworkPathObserver.shared.isAvailable }
    ) async {
        guard await canPrefetch(videoID, expectedPin: expectedPin, check: mayContinue),
              let (masterData, _) = try? await fetch(masterURL, headers: headers, allowsMobileNetwork: allowsMobileNetwork),
              await canPrefetch(videoID, expectedPin: expectedPin, check: mayContinue),
              let master = String(data: masterData, encoding: .utf8) else { return }
        let budget = estimate.variantBudget(parallelConnections: StreamCachePolicy.prefetchConnections)
        let maxHeight = preferredMaxHeight
            ?? (budget == nil ? StreamCachePolicy.unknownNetworkMaxHeight : StreamCachePolicy.autoMaxHeight)
        let variants = HLSPlaylistText.variants(in: master, base: masterURL)
        let savedVariant = preferredRendition.flatMap { key in
            variants.first { HLSPlaylistText.renditionKey(for: $0.uri) == key }
        }
        let lightest = audioOnly && variants.allSatisfy({ Self.audioRendition(in: master, base: masterURL, group: $0.audioGroup) == nil })
            ? variants.min(by: { $0.bandwidth < $1.bandwidth }) : nil
        guard let chosen = savedVariant ?? lightest ?? HLSPlaylistText.selectVariant(
            variants, maxHeight: maxHeight, bandwidthBudget: budget
        ), let source = try? JSONEncoder().encode(StreamSource(master: masterURL, headers: headers)) else { return }
        let videoKey = HLSPlaylistText.renditionKey(for: chosen.uri)
        guard await cache.storeNamed(source, video: videoID, name: StreamSource.fileName, expectedPin: expectedPin),
              await cache.storeNamed(masterData, video: videoID, name: "master", expectedPin: expectedPin),
              await cache.storeNamed(Data(videoKey.utf8), video: videoID, name: "variant", expectedPin: expectedPin) else { return }

        var renditions: [(url: URL, isAudio: Bool)] = []
        let audio = Self.audioRendition(in: master, base: masterURL, group: chosen.audioGroup)
        if !(audioOnly && audio != nil) { renditions.append((chosen.uri, false)) }
        if let audio { renditions.append((audio, true)) }
        for rendition in renditions {
            guard await canPrefetch(videoID, expectedPin: expectedPin, check: mayContinue) else { return }
            let key = HLSPlaylistText.renditionKey(for: rendition.url)
            guard let (data, _) = try? await fetch(rendition.url, headers: headers, allowsMobileNetwork: allowsMobileNetwork),
                  let text = String(data: data, encoding: .utf8),
                  await canPrefetch(videoID, expectedPin: expectedPin, check: mayContinue) else { continue }
            let info = HLSPlaylistText.mediaPlaylist(text, base: rendition.url)
            guard info.isComplete,
                  await cache.storeNamed(data, video: videoID, name: "pl-" + key, expectedPin: expectedPin),
                  await cache.storeNamed(Data(rendition.url.absoluteString.utf8), video: videoID,
                                         name: "plurl-" + key, expectedPin: expectedPin),
                  await cache.storeNamed(Data(key.utf8), video: videoID,
                                         name: rendition.isAudio ? "rendition-audio" : "rendition-video",
                                         expectedPin: expectedPin) else { continue }
            guard seconds > 0 else { continue }
            for url in info.resources {
                let name = HLSPlaylistText.resourceName(url, rendition: key)
                if await cache.hasNamed(video: videoID, name: name) { continue }
                guard await canPrefetch(videoID, expectedPin: expectedPin, check: mayContinue),
                      let (data, _) = try? await fetch(url, headers: headers, allowsMobileNetwork: allowsMobileNetwork),
                      await canPrefetch(videoID, expectedPin: expectedPin, check: mayContinue),
                      await cache.storeNamed(data, video: videoID, name: name, expectedPin: expectedPin) else { break }
            }
            var start = 0.0
            for (index, url) in info.segments.enumerated() {
                defer { start += info.segmentDurations[index] }
                guard start < seconds, await canPrefetch(videoID, expectedPin: expectedPin, check: mayContinue) else { break }
                if await cache.hasSegment(video: videoID, rendition: key, index: index) { continue }
                guard let (segment, _) = try? await fetch(url, headers: headers, allowsMobileNetwork: allowsMobileNetwork),
                      await canPrefetch(videoID, expectedPin: expectedPin, check: mayContinue),
                      await cache.storeSegment(segment, video: videoID, rendition: key, index: index,
                                               expectedPin: expectedPin) else { break }
            }
        }
        log.notice("[stream-cache] prefetched first \(Int(seconds))s of \(videoID)")
    }

    private func canPrefetch(_ video: String, expectedPin: UUID?, check: @Sendable () async -> Bool) async -> Bool {
        if let expectedPin, await cache.pinGeneration(video) != expectedPin { return false }
        guard !Task.isCancelled, await check() else { return false }
        return session?.video != video
    }

    /// Default audio rendition of the variant's audio group. A default with no
    /// URI denotes audio already muxed into the selected variant.
    static func audioRendition(in master: String, base: URL, group: String?) -> URL? {
        guard let group else { return nil }
        var fallback: URL?
        for raw in master.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#EXT-X-MEDIA:") else { continue }
            let a = HLSPlaylistText.attributes(of: line)
            guard a["TYPE"] == "AUDIO", a["GROUP-ID"] == group else { continue }
            let url = a["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
            if a["DEFAULT"] == "YES" { return url }
            fallback = fallback ?? url
        }
        return fallback
    }
}
