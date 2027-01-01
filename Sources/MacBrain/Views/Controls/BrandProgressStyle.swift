import SwiftUI

/// A bar when it is known how far something is, a turning arc when not. In the
/// tint, which is yellow unless a screen sets another.
struct BrandProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        if let fraction = configuration.fractionCompleted {
            BrandProgressBar(fraction: min(max(fraction, 0), 1))
        } else {
            BrandSpinner()
        }
    }
}

private struct BrandProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            Capsule()
                .fill(.tint)
                .frame(width: geometry.size.width * fraction)
        }
        .frame(height: 5)
        .background(.tint.opacity(0.22), in: Capsule())
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

private struct BrandSpinner: View {
    private static let secondsPerTurn = 0.9

    var body: some View {
        TimelineView(.animation) { context in
            let seconds = context.date.timeIntervalSinceReferenceDate
            let turn = seconds.truncatingRemainder(dividingBy: Self.secondsPerTurn) / Self.secondsPerTurn
            Circle()
                .trim(from: 0, to: 0.7)
                .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(turn * 360))
        }
        .frame(width: 13, height: 13)
        .padding(1)
        .accessibilityElement()
        .accessibilityLabel("In progress")
    }
}

extension ProgressViewStyle where Self == BrandProgressStyle {
    static var brand: BrandProgressStyle { BrandProgressStyle() }
}
