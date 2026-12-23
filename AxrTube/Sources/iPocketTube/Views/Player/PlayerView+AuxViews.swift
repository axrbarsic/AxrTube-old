#if os(iOS)
import SwiftUI
import AVFoundation
import iPocketTubeCore

// MARK: - CommentRowView

struct CommentRowView: View {
    let comment: Comment

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            GatedAsyncImage(url: comment.authorAvatarURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Circle().fill(Color.secondary.opacity(0.3))
            }
            .frame(width: 36, height: 36)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(comment.author)
                        .font(.caption)
                        .fontWeight(.semibold)
                    Text(comment.publishedTime)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(timestampLinkedAttributedString(comment.text))
                    .font(.callout)
                if !comment.likeCount.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "hand.thumbsup")
                            .font(.caption2)
                        Text(comment.likeCount)
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func timestampLinkedAttributedString(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        for (range, seconds) in findTimestamps(in: text) {
            guard let attrRange = Range(range, in: attributed) else { continue }
            attributed[attrRange].link = URL(string: "ipockettube://seek/\(Int(seconds))")
        }
        return attributed
    }
}

// MARK: - EndCardOverlay

/// Positions YouTube end-screen cards absolutely within the player bounds.
/// Cards are shown only during their `startMs…endMs` window and dismissed when
/// the controls overlay is visible (consistent with official YouTube behaviour).
struct EndCardOverlay: View {
    let cards: [EndCard]
    let currentTime: TimeInterval
    let onSelect: (EndCard) -> Void

    private var visibleCards: [EndCard] {
        cards.filter { $0.isVisible(at: currentTime) }
    }

    var body: some View {
        // Self-sizing via an internal GeometryReader avoids passing geo.size from the
        // outer player GeometryReader. Passing geo.size directly and then setting an
        // explicit .frame(width: geo.size.width, height: geo.size.height) here created
        // an AnimatableFrameAttribute that fed back into the outer GR during animations,
        // causing SIGSEGV/SIGBUS crashes at AttributeGraph recursion level 10.
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                ForEach(visibleCards) { card in
                    let cardWidth  = card.width / 100 * proxy.size.width
                    let cardHeight = cardWidth / max(card.aspectRatio, 0.1)
                    let x          = card.left / 100 * proxy.size.width
                    let y          = card.top  / 100 * proxy.size.height
                    EndCardButton(card: card, width: cardWidth, height: cardHeight, onSelect: onSelect)
                        .offset(x: x, y: y)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        .animation(.easeOut(duration: 0.2), value: visibleCards.count)
                }
            }
            .allowsHitTesting(!visibleCards.isEmpty)
        }
    }
}

struct EndCardButton: View {
    let card: EndCard
    let width: CGFloat
    let height: CGFloat
    let onSelect: (EndCard) -> Void

    var body: some View {
        Button {
            iPocketTubeHaptics.shared.perform(.contentSelection)
            onSelect(card)
        } label: {
            ZStack(alignment: .bottom) {
                GatedAsyncImage(url: card.thumbnailURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().iPocketTubeVideoPreviewAppearance().scaledToFill()
                    default:
                        Color.gray.opacity(0.4)
                    }
                }
                .frame(width: width, height: height)
                .clipped()

                if !card.title.isEmpty {
                    Text(card.title)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .lineLimit(2)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.black.opacity(0.65))
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(.white.opacity(0.4), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.5), radius: 4, x: 0, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("End card: \(card.title)")
    }
}

// MARK: - AppSettings.VideoGravityMode → AVLayerVideoGravity mapping

extension AppSettings.VideoGravityMode {
    var avGravity: AVLayerVideoGravity {
        self == .fill ? .resizeAspectFill : .resizeAspect
    }
}

// MARK: - AirPlayRoutePickerView

import UIKit
import AVKit

/// Wraps `AVRoutePickerView` (the iOS AirPlay button) in a SwiftUI-compatible view.
struct AirPlayRoutePickerView: UIViewRepresentable {
    var tint: UIColor = .white

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.delegate = context.coordinator
        picker.prioritizesVideoDevices = true
        picker.tintColor = tint
        picker.activeTintColor = UIColor.systemBlue
        // Set the identifier directly on the UIKit view so XCUITest can find it.
        // The SwiftUI `.accessibilityIdentifier()` modifier applies to the hosting
        // wrapper view, not to AVRoutePickerView itself.
        picker.accessibilityIdentifier = "player.airPlayButton"
        picker.isAccessibilityElement = true
        picker.accessibilityTraits = [.button]
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) { uiView.tintColor = tint }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            AudioDiagnostics.shared.record(event: "airplay.picker.open")
        }

        nonisolated func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            // Dismissal also happens on Cancel. Only the system route
            // observation can confirm a selection.
            AudioDiagnostics.shared.record(event: "airplay.picker.closed")
        }
    }
}
#endif
