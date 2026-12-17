import SwiftUI
import TVCore

/// How far through a title the viewer is, as a ring: used on Watch Now's Up Next beside the status.
struct WatchNowProgressRing: View {
    let progress: Double
    var size: CGFloat = 20
    var line: CGFloat = 3
    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.25), lineWidth: line)
            Circle().trim(from: 0, to: min(1, max(0, progress)))
                .stroke(.primary, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(L10n.text("Progress"))
        .accessibilityValue("\(Int((progress * 100).rounded()))%")
    }
}
