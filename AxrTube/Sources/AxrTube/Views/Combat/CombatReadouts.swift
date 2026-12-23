#if os(iOS)
import SwiftUI
import AxrTubeCore

/// Крупные цифры расхода и лента скорости за минуту.
struct CombatReadouts: View {
    let vm: PlaybackViewModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { moment in
            let traffic = TrafficMeter.shared.snapshot
            let speed = traffic.speed(at: moment.date)
            let supply = CombatSupply(ranges: vm.cachedTimeRanges, time: vm.currentTime, duration: vm.duration,
                                      isComplete: vm.isFullyCached)
            VStack(spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    main(TrafficFormatter.speed(speed), speed > 0 ? "Качается сейчас" : "Скорость сейчас")
                    main(TrafficFormatter.kilobytes(traffic.video), "Потрачено на ролик")
                }
                TrafficRibbon(bins: traffic.bins, isQuiet: traffic.isQuiet(at: moment.date))
                    .frame(height: 26)
                HStack(alignment: .top, spacing: 12) {
                    detail(vm.currentItemIsProxied || vm.isFullyCached ? formatDuration(supply.ahead) : "—", "Запас без сети")
                    detail("\(Int(supply.fraction * 100)) %", "Скачано ролика")
                    detail(TrafficFormatter.bytes(Double(traffic.launch)), "С запуска")
                }
            }
        }
        .monospacedDigit()
        .allowsHitTesting(false)
    }

    private func main(_ value: String, _ title: String) -> some View {
        let cut = value.lastIndex(of: " ") ?? value.endIndex
        return VStack(alignment: .leading, spacing: 0) {
            (Text(value[..<cut]).font(.system(size: 36, weight: .bold, design: .rounded))
                + Text(value[cut...]).font(.system(size: 18, weight: .semibold, design: .rounded)))
                .foregroundStyle(YTColor.accent)
                .minimumScaleFactor(0.6)
            caption(title)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func detail(_ value: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.system(size: 18, weight: .semibold, design: .rounded)).minimumScaleFactor(0.7)
            caption(title)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(YTColor.secondaryText).minimumScaleFactor(0.8)
    }
}

/// Столбик на секунду, минута целиком. Лента едет, только пока на ней что-то есть.
private struct TrafficRibbon: View {
    let bins: [Int: Double]
    let isQuiet: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ink = YTColor.accent, faint = YTColor.divider
        TimelineView(.animation(minimumInterval: 1 / 15, paused: isQuiet || reduceMotion)) { moment in
            // Секунда рисуется, когда она уже закончилась.
            let clock = (isQuiet || reduceMotion ? Date.now : moment.date).timeIntervalSinceReferenceDate - 1
            let time = reduceMotion ? clock.rounded(.down) : clock
            let oldest = Int(time) - TrafficMeter.window
            let top = TrafficFormatter.scaleTop(bins.filter { $0.key >= oldest }.values.max() ?? 0)
            Canvas { context, size in
                let step = size.width / CGFloat(TrafficMeter.window)
                for second in oldest...Int(time) + 1 {
                    let height = max(2, size.height * (bins[second] ?? 0) / top)
                    let bar = CGRect(x: size.width - CGFloat(time - Double(second)) * step, y: size.height - height,
                                     width: max(step - 2, 1), height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: min(2, height / 2)), with: .color(height > 2 ? ink : faint))
                }
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}
#endif
