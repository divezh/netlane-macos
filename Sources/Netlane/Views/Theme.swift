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

extension Theme {
    static func dot(_ view: ConnectionView) -> Color {
        switch view {
        case .connected: return protected
        case .connecting: return accent
        case .reconnecting: return warning
        case .killSwitch, .error, .disconnecting: return danger
        case .noProfile, .idle: return faint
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
