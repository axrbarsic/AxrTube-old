import Foundation
import AxrTubeCore

/// Один раз переносит записи версий 23 и старше под нынешние имена.
/// Нужен только при первом запуске после обновления, потом файл можно удалить.
public struct StorageRename {
    static let settings = [
        "smarttube_app_settings": "axr_settings", "st_current_queue": "axr_queue", "st_search_history": "axr_search_history",
        "st_local_subscriptions": "axr_local_subscriptions", "st_rss_feeds": "axr_rss_feeds", "st_video_states": "axr_video_states",
    ]
    static let secrets = [
        "st_access_token": "access_token", "st_refresh_token": "refresh_token", "st_token_expiry": "token_expiry",
        "st_account_name": "account_name", "st_avatar_url": "avatar_url", "st_sapisid": "sapisid",
    ]
    static let files = [
        "iPocketTube/playback-positions.json": "AxrTube/playback-positions.json",
        "SmartTube/Diagnostics/playback-lifecycle.json": "AxrTube/Diagnostics/playback-lifecycle.json",
    ]
    static let oldService = "com.smarttube.auth"

    let defaults: UserDefaults
    let keychain: SecretStore
    let folder: URL

    /// Вызывать до создания любого хранилища.
    public static func run() {
        StorageRename(defaults: .standard, keychain: .keychain, folder: .applicationSupportDirectory).move()
    }

    /// Прежняя запись стирается, только когда новая уже читается. Сбой повторится при следующем запуске,
    /// а запись, сделанная под новым именем, никогда не перекрывается старой.
    func move() {
        for (old, new) in Self.settings {
            guard let value = defaults.object(forKey: old) else { continue }
            if defaults.object(forKey: new) == nil { defaults.set(value, forKey: new) }
            defaults.removeObject(forKey: old)
        }
        moveSignIn()
        let fm = FileManager.default
        for (old, new) in Self.files {
            let from = folder.appending(path: old), to = folder.appending(path: new)
            guard fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { continue }
            try? fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? fm.moveItem(at: from, to: to)) != nil else { continue }
            // Стираются только опустевшие папки.
            var parent = from.deletingLastPathComponent()
            while parent.path.count > folder.path.count, (try? fm.contentsOfDirectory(atPath: parent.path))?.isEmpty == true {
                try? fm.removeItem(at: parent)
                parent.deleteLastPathComponent()
            }
        }
    }

    /// Вход переносится целиком: половина записей хуже, чем повтор при следующем запуске.
    private func moveSignIn() {
        let service = TokenManager.service
        let saved = Self.secrets.compactMap { old, new in keychain.read(Self.oldService, old).map { (old: old, new: new, value: $0) } }
        guard !saved.isEmpty else { return }
        if !Self.secrets.values.contains(where: { keychain.read(service, $0) != nil }) {
            for entry in saved { try? keychain.write(service, entry.new, entry.value) }
            guard saved.allSatisfy({ keychain.read(service, $0.new) == $0.value }) else {
                for entry in saved { try? keychain.write(service, entry.new, nil) }
                return
            }
        }
        for entry in saved { try? keychain.write(Self.oldService, entry.old, nil) }
    }
}
