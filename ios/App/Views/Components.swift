import SwiftUI
import NetlaneCore

extension Theme {
    static func dot(_ view: ConnectionView) -> Color {
        switch view {
        case .connected: return protected
        case .connecting: return accent
        case .reconnecting: return warning
        case .error, .disconnecting: return danger
        case .noProfile, .idle: return faint
        }
    }
}

/// A group of rows on one plate, with an optional heading above it.
struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = title { Text(title).font(.footnote).foregroundColor(Theme.faint).padding(.horizontal, 4) }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.line))
        }
    }
}

/// A line of a card: at least a finger high.
struct Row<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.subheadline).foregroundColor(Theme.muted)
            Spacer(minLength: 8)
            content
        }
        .padding(.horizontal, 14).frame(minHeight: 46)
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 14) }
}

struct SwitchRow: View {
    let title: String
    let detail: String
    let isOn: Bool
    let set: (Bool) -> Void
    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { set($0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline).foregroundColor(Theme.ink)
                Text(detail).font(.footnote).foregroundColor(Theme.faint).fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(Theme.accent)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

/// The main action: accent to connect, a calm outline to stop.
struct MainButtonStyle: ButtonStyle {
    let stops: Bool
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundColor(stops ? Theme.accent : Theme.accentInk)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(RoundedRectangle(cornerRadius: 14).fill(stops ? Theme.accent.opacity(0.14) : Theme.accent))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.accent, lineWidth: stops ? 1 : 0))
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
    }
}

/// A page: the dark ground, a title and scrolling content.
struct Page<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 20) { content }.padding(16) }
                .background(Theme.ground.ignoresSafeArea())
                .navigationTitle(title)
        }
    }
}
