import Foundation

/// Просмотры и дата из строк ТВ-карточки. YouTube переставляет их между строками
/// и сокращает («39K», «5h ago»), а полную форму кладёт в подпись доступности,
/// поэтому разбор опирается на смысл текста, а не на номер строки.
struct TileDetails: Equatable, Sendable {
    package var views: Int?
    package var published: String?
    package var isUpcoming = false
}

extension InnerTubeAPI {
    func tileDetails(_ metadata: [String: Any]?) -> TileDetails {
        var details = TileDetails()
        for (row, line) in (metadata?["lines"] as? [[String: Any]] ?? []).enumerated() {
            let items = (line["lineRenderer"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
            for (column, item) in items.enumerated() {
                // Первым стоит название канала: в нём могут быть и цифры, и «ago».
                if row == 0, column == 0 { continue }
                guard let text = (item["lineItemRenderer"] as? [String: Any])?["text"] as? [String: Any],
                      let shown = extractText(text) else { continue }
                let access = (text["accessibility"] as? [String: Any])?["accessibilityData"] as? [String: Any]
                let full = access?["label"] as? String ?? shown
                if isPublicationDateLabel(full) {
                    details.published = details.published ?? full
                } else if parseScheduledDate(shown) != nil {
                    details.published = details.published ?? shown
                    details.isUpcoming = true
                } else if details.views == nil, row > 0 || Self.isViewCount(full) {
                    details.views = extractNumber(shown)
                }
            }
        }
        return details
    }

    private static func isViewCount(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["view", "watching", "просмотр", "зрител"].contains { lower.contains($0) }
    }
}
