#if os(iOS)
import SwiftUI
import AVKit
import iPocketTubeCore
import UIKit

private let pickerLog = AppLog(category: "PlayerMenu")

// MARK: - PlayerView picker overlays + share sheet
//
// Pure-SwiftUI bottom-sheet overlays for all media settings pickers.
// Rendered inside the player's ZStack — no UIKit sheet presentation fires
// onDisappear and tears down playback.
//
// Includes:
//   • qualityPickerOverlay       — video quality selection
//   • speedPickerOverlay         — playback speed selection
//   • sleepTimerPickerOverlay    — sleep timer duration
//   • captionPickerOverlay       — subtitle/caption track (iOS only)
//   • audioTrackPickerOverlay    — audio track selection (iOS only)
//   • presentShareSheet(url:)    — UIActivityViewController (iOS only)

extension PlayerView {

    // MARK: - Quality picker overlay

    var qualityPickerOverlay: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .onTapGesture { showQualityPicker = false }
            VStack(spacing: 0) {
                HStack {
                    Button("Отмена") { showQualityPicker = false }
                        .padding()
                    Spacer()
                    Text("Качество")
                        .fontWeight(.semibold)
                    Spacer()
                    Color.clear.frame(width: 70, height: 44)
                }
                Divider()
                ScrollView {
                    VStack(spacing: 0) {
                        Button {
                            iPocketTubeHaptics.shared.perform(.settingsPicker)
                            pickerLog.notice("[qualityPicker] selected Auto (was: \(vm.selectedFormat?.qualityLabel ?? "Auto"))")
                            vm.selectFormat(nil)
                            store.settings.preferredQuality = .auto
                            vm.updateSettings(store.settings)
                            showQualityPicker = false
                            qualityToastMessage = "Auto quality"
                        } label: {
                            HStack {
                                Text("Автоматически")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if vm.selectedFormat == nil {
                                    Image(systemName: AppSymbol.checkmark)
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                            .padding(.horizontal)
                            .padding(.vertical, 12)
                        }
                        .buttonStyle(.plain)
                        Divider()
                        ForEach(vm.availableFormats) { fmt in
                            Button {
                                iPocketTubeHaptics.shared.perform(.settingsPicker)
                                pickerLog.notice("[qualityPicker] selected \(fmt.qualityLabel) (was: \(vm.selectedFormat?.qualityLabel ?? "Auto"))")
                                vm.selectFormat(fmt)
                                if let q = AppSettings.VideoQuality.from(height: fmt.height) {
                                    store.settings.preferredQuality = q
                                } else {
                                    pickerLog.error("Quality picker: non-standard height \(fmt.height)p — falling back to .auto")
                                    assertionFailure("Quality picker tapped for format with non-standard height \(fmt.height)")
                                    store.settings.preferredQuality = .auto
                                }
                                vm.updateSettings(store.settings)
                                showQualityPicker = false
                                qualityToastMessage = "\(fmt.qualityLabel) · may take up to 30s"
                            } label: {
                                HStack {
                                    Text(fmt.qualityLabel)
                                        .foregroundStyle(.primary)
                                    if !fmt.codecShortLabel.isEmpty {
                                        Text(fmt.codecShortLabel)
                                            .foregroundStyle(.secondary)
                                            .font(.caption)
                                    }
                                    Spacer()
                                    if vm.selectedFormat?.id == fmt.id {
                                        Image(systemName: AppSymbol.checkmark)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .contentShape(Rectangle())
                                .padding(.horizontal)
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                            // Explicit accessibility label keeps XCTest queries like
                            // `label BEGINSWITH "720p"` working even when the button HStack
                            // contains multiple Text views (e.g. the codec short label).
                            .accessibilityLabel(fmt.qualityLabel)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            .frame(maxWidth: moreMenuPortraitWidth)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .accessibilityIdentifier("player.qualityPicker")
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .ignoresSafeArea()
    }

    // MARK: - Speed picker overlay

    var speedPickerOverlay: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .onTapGesture { showSpeedPicker = false }
            VStack(spacing: 0) {
                HStack {
                    Button("Отмена") { showSpeedPicker = false }
                        .padding()
                    Spacer()
                    Text("Скорость воспроизведения")
                        .fontWeight(.semibold)
                    Spacer()
                    Color.clear.frame(width: 70, height: 44)
                }
                Divider()
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(AppSettings.availableSpeeds, id: \.self) { (speed: Double) in
                            Button {
                                iPocketTubeHaptics.shared.perform(.settingsPicker)
                                store.settings.playbackSpeed = speed
                                vm.setPlaybackSpeed(speed)
                                showSpeedPicker = false
                            } label: {
                                HStack {
                                    Text(speed == 1.0 ? "Normal (1\u{d7})" : "\(speed, specifier: "%.2f")\u{d7}")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if abs(store.settings.playbackSpeed - speed) < 0.01 {
                                        Image(systemName: AppSymbol.checkmark)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .contentShape(Rectangle())
                                .padding(.horizontal)
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            .frame(maxWidth: moreMenuPortraitWidth)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .accessibilityIdentifier("player.speedPicker")
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .ignoresSafeArea()
    }

    // MARK: - Sleep timer picker overlay

    var sleepTimerPickerOverlay: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .onTapGesture { showSleepTimerPicker = false }
            VStack(spacing: 0) {
                HStack {
                    Button("Отмена") { showSleepTimerPicker = false }
                        .padding()
                    Spacer()
                    Text("Таймер сна")
                        .fontWeight(.semibold)
                    Spacer()
                    Color.clear.frame(width: 70, height: 44)
                }
                Divider()
                VStack(spacing: 0) {
                    Button {
                        iPocketTubeHaptics.shared.perform(.settingsPicker)
                        vm.setSleepTimer(minutes: nil)
                        showSleepTimerPicker = false
                    } label: {
                        HStack {
                            Text("Выкл.")
                                .foregroundStyle(.primary)
                            Spacer()
                            if vm.sleepTimer.minutes == nil {
                                Image(systemName: AppSymbol.checkmark)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                        .padding(.horizontal)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.plain)
                    Divider()
                    ForEach(SleepTimer.choices, id: \.self) { mins in
                        Button {
                            iPocketTubeHaptics.shared.perform(.settingsPicker)
                            vm.setSleepTimer(minutes: mins)
                            showSleepTimerPicker = false
                        } label: {
                            HStack {
                                Text("\(mins) min")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if vm.sleepTimer.minutes == mins {
                                    Image(systemName: AppSymbol.checkmark)
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                            .padding(.horizontal)
                            .padding(.vertical, 12)
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
                .frame(maxHeight: 320)
            }
            .frame(maxWidth: moreMenuPortraitWidth)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .accessibilityIdentifier("player.sleepTimerPicker")
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .ignoresSafeArea()
    }

    // MARK: - Share sheet

    func presentShareSheet(url: URL) {
        let wasPlaying = vm.isPlaying
        if wasPlaying { vm.route.userPause(reason: "share sheet") }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in
            if wasPlaying { vm.route.userPlay(reason: "share sheet closed") }
        }
        guard
            let scene = UIApplication.shared.connectedScenes
                .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
            let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController
        else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        // On iPad, UIActivityViewController must have a popover source or UIKit crashes.
        if let popover = vc.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(
                x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0
            )
            popover.permittedArrowDirections = []
        }
        top.present(vc, animated: true)
    }
}
#endif
