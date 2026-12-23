#if os(iOS)
import SwiftUI
import iPocketTubeCore

// MARK: - VideoGridSection

struct VideoGridSection: View {
    let videos: [Video]
    let onSelect: (Video) -> Void
    var loadMore: (() -> Void)? = nil
    var catalogContext: VideoCardCatalogContext = .standard

    @Environment(SettingsStore.self) private var store

    var body: some View {
        let compact = VideoCardLayoutPolicy.variant(
            for: catalogContext,
            compactCards: store.settings.compactSearchCards
        ) == .compact
        // YouTube iOS layout: full-width cards (or thumbnail rows when compact
        // search cards are enabled); tapping opens the watch page directly.
        LazyVStack(spacing: 0) {
            ForEach(videos) { video in
                YTVideoCard(video: video, style: compact ? .row : .large, onSelect: { onSelect(video) })
                    .accessibilityValue(video.isShort ? "short" : "")
                    .onAppear {
                        if video.id == videos.last?.id { loadMore?() }
                    }
            }
        }
    }
}
#endif
