import Foundation
import SwiftUI

extension AppSettings {
    /// Whether the video should fill the screen (cropping sides) or fit within bounds.
    public enum VideoGravityMode: String, Codable, CaseIterable, Sendable {
        case fit  = "fit"   // resizeAspect — letterbox/pillarbox
        case fill = "fill"  // resizeAspectFill — crops to fill
    }

    public enum DataSaverMode: String, Codable, CaseIterable, Sendable {
        case off, cellular, always

        public var displayName: String {
            switch self {
            case .off: "Выкл"
            case .cellular: "На мобильной сети"
            case .always: "Всегда"
            }
        }
    }

    public enum Appearance: String, Codable, CaseIterable, Sendable {
        // Keep "system" decodable for older installs and share extensions.
        case system, dark, light, matrix

        public static let phoneChoices: [Self] = [.light, .dark, .matrix]

        /// An explicit choice is never replaced by a subsequent system change.
        public func resolvedPhoneAppearance(systemScheme: ColorScheme) -> Self {
            guard self == .system else { return self }
            return systemScheme == .dark ? .dark : .light
        }

        public var colorScheme: ColorScheme? {
            switch self {
            case .system: nil
            case .dark, .matrix: .dark
            case .light: .light
            }
        }

        public var displayName: String {
            switch self {
            case .system: "Как на устройстве"
            case .dark: "Тёмная тема"
            case .light: "Светлая тема"
            case .matrix: "Матрица"
            }
        }
    }

    /// Controls whether watch history is recorded locally and fetched from YouTube.
    /// Mirrors Android's `GeneralData.historyEnabled`.
    public enum HistoryState: String, Codable, CaseIterable, Sendable {
        /// Default — history is fetched from YouTube and local positions are saved.
        case enabled  = "enabled"
        /// History section shows nothing and local watch positions are not saved.
        case disabled = "disabled"
    }

    /// Per-segment action that controls how each SponsorBlock category is handled.
    /// Mirrors Android's per-category action setting in `SponsorBlockData`.
    public enum SponsorBlockAction: String, Codable, CaseIterable, Sendable {
        /// Automatically skip the segment without user interaction.
        case skip      = "skip"
        /// Show a dismissible toast and let the user manually skip.
        case showToast = "showToast"
        /// Take no action — segment plays through normally.
        case nothing   = "nothing"
    }

    public enum OfflineAutoSaveMode: String, Codable, CaseIterable, Sendable {
        case off
        case audio
        case video
    }

    public enum VideoQuality: String, Codable, CaseIterable, Sendable {
        case auto  = "auto"
        case q2160 = "2160p"
        case q1440 = "1440p"
        case q1080 = "1080p"
        case q720  = "720p"
        case q480  = "480p"
        case q360  = "360p"
        case q240  = "240p"
        case q144  = "144p"

        /// The maximum pixel height corresponding to this quality level.
        /// Returns `nil` for `.auto` (no cap).
        public var maxHeight: Int? {
            switch self {
            case .auto:  return nil
            case .q144:  return 144
            case .q240:  return 240
            case .q360:  return 360
            case .q480:  return 480
            case .q720:  return 720
            case .q1080: return 1080
            case .q1440: return 1440
            case .q2160: return 2160
            }
        }

        /// Returns the `VideoQuality` matching an exact pixel height, or `nil` if none matches.
        public static func from(height: Int) -> VideoQuality? {
            allCases.first { $0.maxHeight == height }
        }
    }

    /// Complete user-facing visual themes. Light/dark is an implementation
    /// detail of each design rather than a second, conflicting preference.
    public enum ThemeName: String, Codable, CaseIterable, Sendable {
        case matrix            = "Matrix"
        case monochrome        = "Monochrome"
        case timeline          = "Timeline"
        case colorWashDark     = "ColorWashDark"
        case colorWashLight    = "ColorWashLight"
        case spatialDeck       = "SpatialDeck"
        case livingPoster      = "LivingPoster"
        case signalMap         = "SignalMap"
        case prismRooms        = "PrismRooms"

        public var colorScheme: ColorScheme? {
            switch self {
            case .matrix, .colorWashDark, .spatialDeck, .livingPoster, .prismRooms:
                return .dark
            case .monochrome, .timeline, .colorWashLight, .signalMap:
                return .light
            }
        }

        public var displayName: String {
            switch self {
            case .matrix:         return "Матрица"
            case .monochrome:     return "Монохром"
            case .timeline:       return "Хронология"
            case .colorWashDark:  return "Сияние, ночь"
            case .colorWashLight: return "Сияние, день"
            case .spatialDeck:    return "Орбита"
            case .livingPoster:   return "Живой постер"
            case .signalMap:      return "Сигнал"
            case .prismRooms:     return "Призма"
            }
        }

        public var displaySummary: String {
            switch self {
            case .matrix:         return "Чёрный фон и мягко-зелёные монохромные превью"
            case .monochrome:     return "Светлая типографическая лента с зелёным оттенком"
            case .timeline:       return "Публикации выстроены по времени"
            case .colorWashDark:  return "Тёмный фон подхватывает цвета каждого ролика"
            case .colorWashLight: return "Светлый фон подхватывает цвета каждого ролика"
            case .spatialDeck:    return "Объёмная лента с холодным неоновым светом"
            case .livingPoster:   return "Видео превращаются в крупные кинопостеры"
            case .signalMap:      return "Смелая информационная карта с цветовыми метками"
            case .prismRooms:     return "Насыщенные стеклянные блоки и спектральный свет"
            }
        }

        public var usesMonochromeThumbnails: Bool {
            self == .matrix || self == .monochrome
        }

        public var usesTimelineLayout: Bool { self == .timeline }

        public var usesColorWash: Bool {
            self == .colorWashDark || self == .colorWashLight
        }

        public var usesSpatialDeckLayout: Bool { self == .spatialDeck }
        public var usesPosterLayout: Bool { self == .livingPoster }
        public var usesSignalMapLayout: Bool { self == .signalMap }
        public var usesPrismLayout: Bool { self == .prismRooms }

        /// Reads both the new themes and the retired System/Light/Dark values.
        /// This keeps every other persisted setting intact during the replacement.
        public static func migrated(rawValue: String) -> Self? {
            if let current = Self(rawValue: rawValue) { return current }
            switch rawValue {
            case "Dark":   return .matrix
            case "Light":  return .colorWashLight
            case "System": return .matrix
            default:       return nil
            }
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let rawValue = try container.decode(String.self)
            self = Self.migrated(rawValue: rawValue) ?? .matrix
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }
}
