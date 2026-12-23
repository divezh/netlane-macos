import SwiftUI

extension View {
    @ViewBuilder
    func hideEditorBackground() -> some View {
        if #available(macOS 13.0, *) {
            scrollContentBackground(.hidden)
        } else {
            self
        }
    }
}
import NetlaneCore

/// The one palette of the client, the same as on Windows. Accent is for the main action and active
/// elements; `protected` only for «connected».
enum Theme {
    static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
    static let ground = rgb(0x101624)
    static let card = rgb(0x131B2B)
    static let raised = rgb(0x1A2437)
    static let line = rgb(0x273149)
    static let lineStrong = rgb(0x36415A)
    static let ink = rgb(0xF1F3FB)
    static let muted = rgb(0xABB6CC)
    static let faint = rgb(0x8E9AB1)
    static let accent = rgb(0x22D3E6)
    static let accentInk = rgb(0x06222A)
    static let protected = rgb(0x62DBB0)
    static let warning = rgb(0xFFBF87)
    static let upload = rgb(0xBC8AFF)
    static let danger = rgb(0xF2837A)
    static let caution = rgb(0xE9D46B)
    static let stop = rgb(0xC43B49)
    static let selection = accent.opacity(0.12)

    static func dot(_ view: ConnectionView) -> Color {
        switch view {
        case .connected: return protected
        case .connecting: return accent
        case .reconnecting: return warning
        case .killSwitch, .error, .disconnecting: return danger
        case .noProfile, .idle: return faint
        }
    }
    static func ping(_ level: PingLevel) -> Color {
        switch level {
        case .plain: return ink
        case .caution: return caution
        case .warning: return warning
        case .danger: return danger
        }
    }
    static func route(_ state: RouteMark.State) -> Color {
        switch state {
        case .idle: return faint
        case .up: return protected
        case .down: return danger
        }
    }
    static func level(_ level: Account.Level) -> Color {
        switch level {
        case .normal: return faint
        case .warning: return warning
        case .danger: return danger
        }
    }
}

/// The wide button of the main action: accent to connect, red to disconnect.
struct PrimaryButtonStyle: ButtonStyle {
    var fill: Color = Theme.accent
    var ink: Color = Theme.accentInk
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(ink)
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(RoundedRectangle(cornerRadius: 10).fill(fill.opacity(!enabled ? 0.35 : configuration.isPressed ? 0.8 : 1)))
            .contentShape(Rectangle())
    }
}

/// «Отключиться»: a calm outlined button that turns red only under the pointer.
struct StopButtonStyle: ButtonStyle {
    var hovering = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let hot = hovering && enabled
        // A dim accent button with an accent outline, red only on hover: stopping is an ordinary action.
        // The colours are the Windows client's blends: accent over the ground, ink over the accent.
        return configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor((hot ? Theme.danger : Theme.rgb(0x83E2F0)).opacity(enabled ? 1 : 0.4))
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(RoundedRectangle(cornerRadius: 10).fill(hot ? Theme.danger.opacity(configuration.isPressed ? 0.22 : 0.12) : Theme.rgb(configuration.isPressed ? 0x0F2B39 : 0x133241)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(hot ? Theme.danger : (enabled ? Theme.accent : Theme.lineStrong)))
            .contentShape(Rectangle())
    }
}

/// A quiet button with a border: secondary actions.
struct QuietButtonStyle: ButtonStyle {
    var tint: Color = Theme.ink
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .foregroundColor(tint.opacity(enabled ? 1 : 0.4))
            .padding(.horizontal, 12)
            .frame(minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? Theme.lineStrong : Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.line))
            .contentShape(Rectangle())
    }
}

/// Text that acts as a link (accent colour, hand cursor).
struct LinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12)).foregroundColor(Theme.accent.opacity(configuration.isPressed ? 0.6 : 1)).contentShape(Rectangle())
    }
}

/// Small caps heading above a block, with a hairline under it.
struct SectionTitle: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).font(.system(size: 11)).foregroundColor(Theme.faint)
            Rectangle().fill(Theme.line).frame(height: 1)
        }
    }
}

/// Page heading with an optional explanation under it.
struct PageHeader: View {
    let title: String
    var subtitle: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 20, weight: .semibold)).foregroundColor(Theme.ink)
            if let subtitle = subtitle { Text(subtitle).font(.system(size: 12)).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// A switch row of the settings: title, explanation, toggle.
struct ToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13)).foregroundColor(Theme.ink)
                Text(detail).font(.system(size: 11)).foregroundColor(Theme.faint).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().tint(Theme.accent)
        }
        .padding(.vertical, 8)
    }
}

/// HTTP/2 | HTTP/3 style switch: a few short options in one rounded frame.
struct Choice: Identifiable {
    let value: String
    let title: String
    var id: String { value }
    init(_ value: String, _ title: String) { self.value = value; self.title = title }
}

struct SegmentedChoice: View {
    let options: [Choice]
    let selected: String
    let pick: (String) -> Void
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                Button(action: { pick(option.value) }) {
                    Text(option.title)
                        .font(.system(size: 12, weight: option.value == selected ? .semibold : .regular))
                        .foregroundColor(option.value == selected ? Theme.ink : Theme.muted)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .background(RoundedRectangle(cornerRadius: 7).fill(option.value == selected ? Theme.raised : Color.clear))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(option.value == selected ? Theme.lineStrong : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.line))
    }
}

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

/// One line of a drop-down menu.
enum DropdownItem {
    case item(String, checked: Bool = false, action: () -> Void)
    case separator
}

/// A bordered drop-down: the whole frame (text, arrow, padding) is one button, and the menu opens right
/// under it. SwiftUI's Menu only reacts to clicks on its own text and puts any image before the text.
struct DropdownButton: View {
    let title: String
    /// Nil: as wide as the text. Buttons in a column get one width, or their left edges jump with the text.
    var width: CGFloat?
    let items: () -> [DropdownItem]
    @State private var frame: CGRect = .zero

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 12)).foregroundColor(Theme.ink).lineLimit(1)
                if width != nil { Spacer(minLength: 0) }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.faint)
            }
            .padding(.horizontal, 10)
            .frame(width: width)
            .frame(minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { frame = geometry.frame(in: .global) }
                .onChange(of: geometry.frame(in: .global)) { frame = $0 }
        })
    }

    private func open() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = NSAppearance(named: .darkAqua)
        var targets: [MenuTarget] = []
        for entry in items() {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .item(let text, let checked, let action):
                let target = MenuTarget(action)
                targets.append(target)
                let item = NSMenuItem(title: text, action: #selector(MenuTarget.run), keyEquivalent: "")
                item.target = target
                item.state = checked ? .on : .off
                menu.addItem(item)
            }
        }
        guard let view = NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView else { return }
        // SwiftUI's global frame counts from the window's top left; AppKit may count from the bottom.
        let y = view.isFlipped ? frame.maxY + 4 : view.bounds.height - frame.maxY - 4
        menu.minimumWidth = frame.width
        menu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: y), in: view)
        withExtendedLifetime(targets) {}
    }
}

/// Keeps a closure alive as the target of an NSMenuItem.
final class MenuTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run() { action() }
}

extension View {
    /// The hand cursor over clickable rows and links.
    func handCursor() -> some View {
        onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
    }
}
