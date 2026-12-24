import SwiftUI
import NetlaneCore

// Shared with the iPhone app (ios/project.yml): SwiftUI only, no AppKit.

/// Receive and send of the last minute on one shared square-root scale: the lines still compare, and an
/// upload ten times smaller than the download stays visible instead of lying on the floor. The current
/// rates on top, the top of the scale in the corner, a baseline under the plot; totals in the tooltip.
/// The same drawing as the Windows client.
struct SpeedGraph: View {
    let down: [Double]
    let up: [Double]
    let downRate: Double
    let upRate: Double
    /// The counters answered on the last tick; a missed reading keeps the plot and shows «—» for the rates.
    let live: Bool
    var plotHeight: CGFloat = 72

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if down.isEmpty {
                // Only a session that never had data says so (for example, the counters are unreadable).
                Text("Нет данных о трафике").font(.system(size: 12)).foregroundColor(Theme.faint)
                    .frame(maxWidth: .infinity, minHeight: 30 + plotHeight)
            } else {
                HStack {
                    Text(live ? "↓ " + SessionStats.bitRate(downRate) : "↓ —").foregroundColor(live ? Theme.accent : Theme.faint)
                    Spacer(minLength: 8)
                    Text(live ? "↑ " + SessionStats.bitRate(upRate) : "↑ —").foregroundColor(live ? Theme.upload : Theme.faint)
                }
                .font(.system(size: 13)).monospacedDigit().lineLimit(1)
                .padding(.horizontal, 4).frame(height: 30)
                GeometryReader { geometry in
                    let top = SpeedGraph.scaleTop(down: down, up: up)
                    let size = geometry.size
                    ZStack(alignment: .topLeading) {
                        SpeedGraph.area(down, top: top, size: size).fill(SpeedGraph.fade(Theme.accent))
                        SpeedGraph.line(down, top: top, size: size).stroke(Theme.accent, style: StrokeStyle(lineWidth: 1.3, lineJoin: .round))
                        SpeedGraph.area(up, top: top, size: size).fill(SpeedGraph.fade(Theme.upload))
                        SpeedGraph.line(up, top: top, size: size).stroke(Theme.upload, style: StrokeStyle(lineWidth: 1.3, lineJoin: .round))
                        // The top of the scale, so a few kilobits of pings do not read as real traffic. It sits over
                        // the lines on a patch of the background, as an axis label does.
                        Text(SessionStats.bitRate(top))
                            .font(.system(size: 10)).foregroundColor(Theme.faint).monospacedDigit().fixedSize()
                            .padding(.horizontal, 3)
                            .background(Theme.ground.opacity(0.85))
                            .padding(.leading, 2).padding(.top, 2)
                    }
                }
                .frame(height: plotHeight)
            }
            // The baseline grounds the plot: without it a faded fill seems to hang in the air.
            Rectangle().fill(Theme.line).frame(height: 1)
        }
    }

    /// A shared scale with some headroom; a floor of 16 КБ/с keeps an idle line from filling the plot.
    static func scaleTop(down: [Double], up: [Double]) -> Double {
        max(16 * 1024, max(down.max() ?? 0, up.max() ?? 0) * 1.15)
    }
    private static func fade(_ color: Color) -> LinearGradient {
        LinearGradient(gradient: Gradient(colors: [color.opacity(0.27), color.opacity(0.02)]), startPoint: .top, endPoint: .bottom)
    }
    /// The last minute, right-aligned: a fresh session fills the plot from the right.
    private static func points(_ values: [Double], top: Double, size: CGSize) -> [CGPoint] {
        let step = size.width / 59
        let offset = CGFloat(60 - values.count) * step
        return values.enumerated().map { item in
            let share = (min(1, max(0, item.element) / top)).squareRoot()
            return CGPoint(x: offset + CGFloat(item.offset) * step, y: size.height - 1 - CGFloat(share) * (size.height - 3))
        }
    }
    static func line(_ values: [Double], top: Double, size: CGSize) -> Path {
        Path { path in
            let points = SpeedGraph.points(values, top: top, size: size)
            guard let first = points.first, points.count > 1 else { return }
            path.move(to: first)
            for point in points.dropFirst() { path.addLine(to: point) }
        }
    }
    static func area(_ values: [Double], top: Double, size: CGSize) -> Path {
        Path { path in
            let points = SpeedGraph.points(values, top: top, size: size)
            guard let first = points.first, let last = points.last, points.count > 1 else { return }
            // addLines would start a new subpath and close the fill along a chord; one contour along the base.
            path.move(to: CGPoint(x: first.x, y: size.height - 1))
            for point in points { path.addLine(to: point) }
            path.addLine(to: CGPoint(x: last.x, y: size.height - 1))
            path.closeSubpath()
        }
    }
}
