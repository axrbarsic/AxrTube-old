import Foundation
import CryptoKit
import os
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

// MARK: - Networking

extension InnerTubeAPI {

    // MARK: - signatureTimestamp fetch

    /// Returns the current YouTube player `signatureTimestamp` (STS), fetching and
    /// caching it from YouTube's homepage if not already stored or if the cache has
    /// expired (TTL = 1 hour). The STS is required by the TV authenticated player
    /// request to validate the player JS version — YouTube returns
    /// "The page needs to be reloaded" when it is absent or stale.
    /// Returns `nil` silently on network failure so callers can proceed without it.
    func fetchSignatureTimestampIfNeeded() async -> Int? {
        if let sts = signatureTimestamp,
           let fetchedAt = signatureTimestampFetchedAt,
           Date().timeIntervalSince(fetchedAt) < 3600 {
            return sts
        }
        guard let url = URL(string: "https://www.youtube.com/") else { return nil }
        do {
            let (data, _) = try await session.data(from: url, .streamAddress)
            // "STS" appears at byte ~606 KB in YouTube's homepage — scan the full page.
            guard let html = String(data: data, encoding: .utf8) else { return nil }
            let pattern = #""STS"\s*:\s*(\d+)"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html),
                  let sts = Int(html[range]) else {
                tubeLog.error("⚠️ signatureTimestamp: pattern not found in homepage response")
                return nil
            }
            signatureTimestamp = sts
            signatureTimestampFetchedAt = Date()
            tubeLog.notice("Fetched signatureTimestamp (STS): \(sts, privacy: .public)")
            return sts
        } catch {
            tubeLog.error("⚠️ signatureTimestamp fetch failed: \(error)")
            return nil
        }
    }

    // MARK: - Body builders

    func makeBody(client: [String: Any], continuationToken: String? = nil, includeVisitorData: Bool = false) -> [String: Any] {
        var body: [String: Any] = ["context": client]
        if let token = continuationToken {
            body["continuation"] = token
        }
        if includeVisitorData, let visitor = visitorData {
            body["visitorData"] = visitor
        }
        return body
    }

    // MARK: - Attestation

    /// Подтверждение TV-сессии из `att/get`; уходит в `serviceIntegrityDimensions`
    /// следующего запроса TV-клиента. Без него запрос просто идёт как раньше.
    func fetchAttestationToken(videoId: String) async -> String? {
        guard let token = authToken else { return nil }
        var clientFields = (tvClientContext["client"] as? [String: Any]) ?? [:]
        if let visitorData { clientFields["visitorData"] = visitorData }
        let json = try? await send(
            "att/get", to: playerBaseURL, client: InnerTubeClients.TV.nameID, InnerTubeClients.TV.version,
            headers: ["Authorization": "Bearer \(token)"], timeout: 8,
            body: ["context": ["client": clientFields], "contentBindingContext": ["videoId": videoId]], for: .streamAddress
        )
        return (json?["attestationToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: - Transport

    /// Единственная отправка JSON в InnerTube. Клиенты ниже отличаются только
    /// адресом, заголовками и способом входа.
    private func send(
        _ endpoint: String, to base: URL, client: String, _ version: String,
        query: [String: String] = [:], headers: [String: String?] = [:], timeout: TimeInterval? = nil,
        body: [String: Any], for purpose: TrafficPurpose
    ) async throws -> [String: Any] {
        guard var comps = URLComponents(url: base.appendingPathComponent(endpoint), resolvingAgainstBaseURL: false) else {
            throw APIError.invalidURL(endpoint)
        }
        if !query.isEmpty {
            comps.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = comps.url else { throw APIError.invalidURL(endpoint) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(client, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(version, forHTTPHeaderField: "X-YouTube-Client-Version")
        for (name, value) in headers { if let value { request.setValue(value, forHTTPHeaderField: name) } }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request, purpose)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let failure = (json?["error"] as? [String: Any])?["message"] as? String
        guard (200..<300).contains(status) else {
            tubeLog.error("❌ /\(endpoint, privacy: .public) client=\(client, privacy: .public) HTTP \(status, privacy: .public) \(failure ?? "", privacy: .public)")
            throw APIError.httpError(status)
        }
        guard let json else { throw APIError.decodingError("Root JSON is not a dictionary") }
        if let failure {
            tubeLog.error("❌ /\(endpoint, privacy: .public) client=\(client, privacy: .public): \(failure, privacy: .public)")
        } else {
            tubeLog.notice("✅ /\(endpoint, privacy: .public) client=\(client, privacy: .public)")
        }
        return json
    }

    private static let origin = "https://www.youtube.com"
    /// Ключ Android/TV-клиентов; опубликован в yt-dlp.
    private static let androidKey = "AIzaSyDCU8mBbAkSfXX4txZFpEpPEBoAOUMCxkU" // gitleaks:allow

    // MARK: Клиенты плеера

    /// iOS: googleapis.com без входа.
    func postPlayer(body: [String: Any], for purpose: TrafficPurpose = .streamAddress) async throws -> [String: Any] {
        try await send("player", to: playerBaseURL, client: InnerTubeClients.iOS.nameID, InnerTubeClients.iOS.version,
                       query: ["key": apiKey], headers: ["User-Agent": iosUserAgent], body: body, for: purpose)
    }

    /// iOS со входом. Для роликов с запретом встраивания YouTube отдаёт потоки только так.
    func postPlayerAuthenticated(body: [String: Any]) async throws -> [String: Any] {
        guard let token = authToken else { return try await postPlayer(body: body) }
        return try await send("player", to: playerBaseURL, client: InnerTubeClients.iOS.nameID, InnerTubeClients.iOS.version,
                              headers: ["User-Agent": iosUserAgent, "Authorization": "Bearer \(token)"],
                              body: body, for: .streamAddress)
    }

    /// Android VR. Без `Origin` и visitorData YouTube принимает запрос за бота.
    func postAndroidVR(body: [String: Any]) async throws -> [String: Any] {
        try await send("player", to: baseURL, client: InnerTubeClients.AndroidVR.nameID, InnerTubeClients.AndroidVR.version,
                       query: ["key": Self.androidKey, "prettyPrint": "false"],
                       headers: ["Origin": Self.origin, "User-Agent": InnerTubeClients.AndroidVR.userAgent,
                                 "X-Goog-Visitor-Id": visitorData],
                       body: body, for: .streamAddress)
    }

    func postVisionOS(body: [String: Any]) async throws -> [String: Any] {
        try await send("player", to: baseURL, client: InnerTubeClients.VisionOS.nameID, InnerTubeClients.VisionOS.version,
                       query: ["key": Self.androidKey, "prettyPrint": "false"],
                       headers: ["Origin": Self.origin, "User-Agent": InnerTubeClients.VisionOS.userAgent,
                                 "X-Goog-Visitor-Id": visitorData],
                       body: body, for: .streamAddress)
    }

    func postAndroid(body: [String: Any]) async throws -> [String: Any] {
        try await send("player", to: playerBaseURL, client: InnerTubeClients.Android.nameID, InnerTubeClients.Android.version,
                       query: ["key": apiKey], headers: ["User-Agent": InnerTubeClients.Android.userAgent],
                       body: body, for: .streamAddress)
    }

    /// WEB_CREATOR (YouTube Studio): вход через SAPISIDHASH, иначе Bearer с X-Goog-AuthUser.
    func postWebCreator(body: [String: Any]) async throws -> [String: Any] {
        var headers: [String: String?] = [
            "Origin": Self.origin,
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36,gzip(gfe)",
        ]
        headers.merge(webAuthHeaders()) { $1 }
        return try await send("player", to: baseURL, client: InnerTubeClients.WebCreator.nameID, InnerTubeClients.WebCreator.version,
                              query: ["key": apiKey], headers: headers, body: body, for: .streamAddress)
    }

    /// WEB_EMBEDDED_PLAYER: с браузерным User-Agent YouTube возвращает `hlsManifestUrl`.
    func postTVEmbedded(body: [String: Any]) async throws -> [String: Any] {
        try await send("player", to: baseURL, client: InnerTubeClients.TVEmbedded.nameID, InnerTubeClients.TVEmbedded.version,
                       query: ["key": apiKey], headers: ["Origin": Self.origin, "User-Agent": InnerTubeClients.Web.userAgent],
                       body: body, for: .streamAddress)
    }

    /// MWEB. Bearer здесь не отправляется: www.youtube.com отвечает на него 400.
    func postMWEB(body: [String: Any]) async throws -> [String: Any] {
        try await send("player", to: baseURL, client: InnerTubeClients.MWEB.nameID, InnerTubeClients.MWEB.version,
                       query: ["key": apiKey], headers: ["Origin": Self.origin, "User-Agent": InnerTubeClients.MWEB.userAgent],
                       body: body, for: .streamAddress)
    }

    /// WEB с User-Agent Safari: отдаёт `hlsManifestUrl` и для роликов без встраивания.
    func postWebSafari(body: [String: Any], explicitBearerToken: String? = nil,
                       for purpose: TrafficPurpose = .streamAddress) async throws -> [String: Any] {
        var headers: [String: String?] = ["Origin": Self.origin, "User-Agent": InnerTubeClients.WebSafari.userAgent,
                                          "X-Goog-Visitor-Id": visitorData]
        let auth: [String: String?] = explicitBearerToken.map { ["Authorization": "Bearer \($0)", "X-Goog-AuthUser": "0"] }
            ?? webAuthHeaders()
        headers.merge(auth) { $1 }
        return try await send("player", to: baseURL, client: InnerTubeClients.WebSafari.nameID, InnerTubeClients.WebSafari.version,
                              query: ["key": apiKey], headers: headers, body: body, for: purpose)
    }

    /// WEB со входом по Bearer: адреса дорожек приходят без `rqh=1`.
    func postWebAuthenticated(body: [String: Any]) async throws -> [String: Any] {
        guard let token = authToken else { throw APIError.notAuthenticated }
        return try await send("player", to: baseURL, client: InnerTubeClients.Web.nameID, InnerTubeClients.Web.version,
                              query: ["key": apiKey],
                              headers: ["Origin": Self.origin, "User-Agent": InnerTubeClients.Web.userAgent,
                                        "Authorization": "Bearer \(token)", "X-Goog-AuthUser": "0",
                                        "X-Goog-Visitor-Id": visitorData],
                              body: body, for: .streamAddress)
    }

    private func webAuthHeaders() -> [String: String?] {
        if let sapisid { return ["Authorization": Self.sapisidhash(sapisid: sapisid), "X-Origin": "1"] }
        if let authToken { return ["Authorization": "Bearer \(authToken)", "X-Goog-AuthUser": "0"] }
        return [:]
    }

    // MARK: Остальные запросы

    func post(endpoint: String, body: [String: Any], useAuth: Bool = false, for purpose: TrafficPurpose) async throws -> [String: Any] {
        let token = useAuth ? authToken : nil
        return try await send(endpoint, to: baseURL, client: InnerTubeClients.Web.nameID, InnerTubeClients.Web.version,
                              query: token == nil ? ["key": apiKey] : [:],
                              headers: ["Origin": Self.origin, "Authorization": token.map { "Bearer \($0)" }],
                              body: body, for: purpose)
    }

    /// TV-клиент на www.youtube.com без входа: разделы FE* на googleapis.com отвечают 400.
    func postTVCategory(endpoint: String, body: [String: Any], for purpose: TrafficPurpose) async throws -> [String: Any] {
        try await send(endpoint, to: baseURL, client: InnerTubeClients.TV.nameID, InnerTubeClients.TV.version,
                       query: ["key": apiKey], headers: ["Origin": Self.origin], body: body, for: purpose)
    }

    /// TV-клиент на googleapis.com: к нему привязан ключ входа с кодом на экране.
    /// С Bearer параметр `key` не отправляется.
    func postTV(endpoint: String, body: [String: Any], useAuth: Bool = true, explicitBearerToken: String? = nil,
                for purpose: TrafficPurpose) async throws -> [String: Any] {
        let token = explicitBearerToken ?? (useAuth ? authToken : nil)
        return try await send(endpoint, to: playerBaseURL, client: InnerTubeClients.TV.nameID, InnerTubeClients.TV.version,
                              query: token == nil ? ["key": apiKey] : [:],
                              headers: ["Authorization": token.map { "Bearer \($0)" }], body: body, for: purpose)
    }
}

// MARK: - SAPISIDHASH helper

extension InnerTubeAPI {

    /// Computes the SAPISIDHASH Authorization header value for www.youtube.com web-client requests.
    ///
    /// Format: `SAPISIDHASH {timestamp}_{sha1("{timestamp} {SAPISID} {origin}")}`
    ///
    /// This is the auth scheme used by YouTube's web frontend and mirrored by yt-dlp.
    /// Pass the result directly as the `Authorization` header value.
    static func sapisidhash(
        sapisid: String,
        origin: String = "https://www.youtube.com"
    ) -> String {
        let ts = Int(Date().timeIntervalSince1970)
        let payload = "\(ts) \(sapisid) \(origin)"
        let digest = Insecure.SHA1.hash(data: Data(payload.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "SAPISIDHASH \(ts)_\(hex)"
    }
}
