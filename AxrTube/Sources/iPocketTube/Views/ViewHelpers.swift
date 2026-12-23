#if os(iOS)
import SwiftUI
import iPocketTubeCore

extension BrowseSection.SectionType {
}

// MARK: - ChannelDestination
//
// Identifiable wrapper used to drive navigationDestination(item:) for channel navigation
// triggered by the .openChannel NotificationCenter event.

struct ChannelDestination: Identifiable, Hashable {
    let channelId: String
    var id: String { channelId }
}

// MARK: - AppSymbol

/// Имена значков SF Symbols, общие для экранов.
enum AppSymbol {
    // MARK: - Navigation tabs
    static let home     = "house.fill"
    static let search   = "magnifyingglass"
    static let library  = "square.stack.fill"
    static let settings = "gearshape.fill"

    // MARK: - Navigation / chevrons
    static let chevronLeft  = "chevron.left"

    // MARK: - Playback controls
    static let previousTrack    = "backward.end.fill"
    static let nextTrack        = "forward.end.fill"
    static let previousChapter  = "backward.end.alt.fill"
    static let nextChapter      = "forward.end.alt.fill"

    // MARK: - Actions
    static let checkmark       = "checkmark"
    static let xmark           = "xmark"
    static let xmarkCircle     = "xmark.circle.fill"
    static let share           = "square.and.arrow.up"
    static let copyDoc         = "doc.on.doc"
    static let download        = "arrow.down.to.line"
    static let watchLater      = "clock.badge"
    static let audioOnly       = "waveform.circle"

    // MARK: - Status / info
    static let warning         = "exclamationmark.triangle.fill"
    static let clock           = "clock"
    static let questionCircle  = "questionmark.circle"
    static let qrcode          = "qrcode"

    // MARK: - People / account

    // MARK: - Content
    static let stackLayers    = "square.stack"
    static let tvMediabox     = "tv.and.mediabox"
}
#endif
