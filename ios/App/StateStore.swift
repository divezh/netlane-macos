import Foundation
import NetlaneCore

/// state.json in the app's own folder. It holds subscription links and VPN passwords: encrypted until the first
/// unlock and left out of backups, so a new iPhone gets the subscription by its link again.
enum StateStore {
    private static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Netlane", isDirectory: true)
    private static var file: URL { folder.appendingPathComponent("state.json") }

    static func load() -> (state: ClientState, notice: String?) {
        guard let data = try? Data(contentsOf: file) else { return (ClientState(), nil) }
        do {
            let state = try ClientState.decoded(data)
            return (state, state.droppedDns.isEmpty ? nil : "DNS-серверы отключены, они не прошли проверку: " + state.droppedDns.joined(separator: ", ") + ".")
        } catch {
            let aside = folder.appendingPathComponent("state.json.bad")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: file, to: aside)
            return (ClientState(), "Не удалось прочитать настройки. Добавьте подписку заново.")
        }
    }

    static func save(_ state: ClientState) throws {
        let data = try state.encoded()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var excluded = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
