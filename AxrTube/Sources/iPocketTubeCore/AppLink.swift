import Foundation

/// Собственные ссылки приложения вида `ipockettube://video/<id>`.
public enum AppLink {
    public static func video(_ id: String) -> URL? { URL(string: "ipockettube://video/\(id)") }

    /// Старая схема остаётся: ссылки с ней могли сохранить в «Командах».
    public static func videoID(in url: URL) -> String? {
        guard ["ipockettube", "smarttube"].contains(url.scheme?.lowercased()), url.host()?.lowercased() == "video",
              url.user() == nil, url.port == nil, url.pathComponents.count == 2,
              ShareIntentInbox.isValidVideoID(url.lastPathComponent) else { return nil }
        return url.lastPathComponent
    }
}
