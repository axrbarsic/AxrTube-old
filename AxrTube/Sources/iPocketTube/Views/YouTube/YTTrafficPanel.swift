#if os(iOS)
import SwiftUI
import iPocketTubeCore

/// Живая панель боевого режима на месте видео: скорость, расход и запас.
/// Только рисует накопленное счётчиком, сама ничего не запрашивает.
struct YTTrafficPanel: View {
    let vm: PlaybackViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isQuiet = false

    var body: some View {
        // Без трафика график пуст, и частые кадры только тратили бы батарею.
        TimelineView(.animation(minimumInterval: isQuiet || reduceMotion ? 1 : 1 / 20)) { context in
            let traffic = TrafficMeter.shared.snapshot
            VStack(spacing: 6) {
                header(traffic, now: context.date)
                YTTrafficChart(bins: traffic.bins, now: context.date, stepped: reduceMotion)
                footer(traffic)
            }
            .onChange(of: traffic.isQuiet(at: context.date), initial: true) { _, quiet in isQuiet = quiet }
        }
        .monospacedDigit()
        .frame(maxWidth: 620)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        // Ниже стоит кнопка «Боевой режим · Выключить».
        .padding(.bottom, 50)
    }

    private func header(_ traffic: TrafficMeter.Snapshot, now: Date) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "bolt.shield.fill").foregroundStyle(.orange)
            Text(TrafficFormatter.speed(traffic.speed(at: now)))
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 0) {
                Text(TrafficFormatter.bytes(Double(traffic.video)))
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Text("за этот ролик").font(.system(size: 11)).foregroundStyle(.white.opacity(0.65))
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private func footer(_ traffic: TrafficMeter.Snapshot) -> some View {
        HStack {
            Text(supply)
            Spacer(minLength: 8)
            Text("С запуска: \(TrafficFormatter.bytes(Double(traffic.launch)))")
        }
        .font(.system(size: 11))
        .foregroundStyle(.white.opacity(0.75))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private var supply: String {
        if vm.isLoading { return "Подключение…" }
        if vm.isFullyCached { return "Загружено целиком" }
        guard vm.currentItemIsProxied else { return "Поток идёт мимо счётчика" }
        let now = vm.currentTime
        let end = vm.cachedTimeRanges.first { $0.lowerBound <= now + 1 && $0.upperBound > now }?.upperBound ?? now
        let ahead = Int(end - now)
        return String(format: "Запас: %d:%02d", ahead / 60, ahead % 60)
    }
}

/// Столбик на секунду, минута целиком; лента плавно едет влево.
private struct YTTrafficChart: View {
    let bins: [Int: Double]
    let now: Date
    let stepped: Bool

    var body: some View {
        // Секунда рисуется, когда она уже закончилась.
        let clock = now.timeIntervalSinceReferenceDate - 1
        let time = stepped ? clock.rounded(.down) : clock
        let oldest = Int(time) - TrafficMeter.window
        let top = TrafficFormatter.scaleTop(bins.filter { $0.key >= oldest }.values.max() ?? 0)
        Canvas { context, size in
            for level in [0.5, 1.0] {
                let y = size.height * (1 - level) + 0.5
                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 0.5)), with: .color(.white.opacity(0.18)))
            }
            let step = size.width / CGFloat(TrafficMeter.window)
            let fill = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [.yellow, .orange, .orange.opacity(0.45)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
            for second in oldest...Int(time) + 1 {
                let x = size.width - CGFloat(time - Double(second)) * step
                let height = max(2, size.height * (bins[second] ?? 0) / top)
                let bar = CGRect(x: x, y: size.height - height, width: max(step - 2, 1), height: height)
                context.fill(Path(roundedRect: bar, cornerRadius: min(2, height / 2)),
                             with: height > 2 ? fill : .color(.white.opacity(0.22)))
            }
        }
        .clipped()
        .overlay(alignment: .topLeading) {
            Text(TrafficFormatter.speed(top))
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.65))
                .padding(.horizontal, 3)
                .background(.black.opacity(0.7))
                .padding(.top, 2)
        }
    }
}
#endif
