#if os(iOS)
import SwiftUI
import AVFoundation
import AVKit
import iPocketTubeCore
import UIKit

extension PlayerControlsOverlay {
    @ViewBuilder var quickAccessButtonRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                quickAccessButton(
                    systemImage: "book.closed",
                    label: "Показать стенограмму",
                    accessibilityId: "player.quickAccess.transcript"
                ) { showTranscript = true }

                quickAccessButton(
                    systemImage: "speedometer",
                    label: speedLabel,
                    accessibilityId: "player.quickAccess.speed"
                ) { showSpeedPicker = true }

                if !vm.isAudioOnlyMode {
                    quickAccessButton(
                        systemImage: "film.stack",
                        label: qualityLabel,
                        accessibilityId: "player.quickAccess.quality"
                    ) { showQualityPicker = true }
                    .disabled(vm.availableFormats.isEmpty)
                    .opacity(vm.availableFormats.isEmpty ? 0.4 : 1)
                }

                if vm.availableAudioTracks.count > 1 {
                    quickAccessButton(
                        systemImage: "waveform",
                        label: audioTrackLabel,
                        accessibilityId: "player.quickAccess.audioTrack"
                    ) { showAudioTrackPicker = true }
                }

                quickAccessButton(
                    systemImage: "moon.zzz",
                    label: sleepTimerLabel,
                    accessibilityId: "player.quickAccess.sleepTimer"
                ) { showSleepTimerPicker = true }
            }
        }
        .scrollIndicators(.hidden)
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.quickAccessRow")
    }

    private var speedLabel: String {
        store.settings.playbackSpeed == 1.0 ? "Normal"
            : String(format: "%.2g", store.settings.playbackSpeed) + "×"
    }

    var qualityLabel: String {
        vm.selectedFormat?.qualityLabel
            ?? (vm.pendingQualityLabel.isEmpty ? "Auto" : vm.pendingQualityLabel)
    }

    private var audioTrackLabel: String {
        vm.selectedAudioTrack.map { $0.languageCode } ?? "Auto"
    }

    private var sleepTimerLabel: String {
        vm.sleepTimerMinutes.map { "\($0) min" } ?? "Off"
    }

    @ViewBuilder
    private func quickAccessButton(
        systemImage: String,
        label: String,
        accessibilityId: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            iPocketTubeHaptics.shared.perform(.primaryAction)
            action()
        } label: {
            Label(label, systemImage: systemImage)
                .lineLimit(1)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.white.opacity(0.18))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityId)
    }
}
#endif
