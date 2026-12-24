import SwiftUI
import NetlaneCore

// Shared with the iPhone app (ios/project.yml): SwiftUI only, no AppKit.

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
