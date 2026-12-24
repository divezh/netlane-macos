import Foundation
import Security
import NetlaneCore

/// What the app and the tunnel extension have in common: the app group's folder and the keychain item. The test
/// app has no extension and no group (a free Apple account), so it keeps both to itself.
enum Shared {
    static let group = Bundle.main.object(forInfoDictionaryKey: "NetlaneAppGroup") as? String ?? ""
    /// Nil only when the app group is missing from the provisioning profile.
    static let folder = group.isEmpty ? ownFolder : FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    private static var ownFolder: URL? {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Netlane", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    static var log: URL? { folder?.appendingPathComponent("tunnel.log") }
    private static var report: URL? { folder?.appendingPathComponent("last-session.json") }

    /// The end of the last session, written by the extension: iOS itself tells the app only «disconnected».
    static func saveReport(_ value: TunnelReport) {
        guard let report = report else { return }
        try? value.encoded().write(to: report, options: .atomic)
    }
    static func loadReport() -> TunnelReport? { report.flatMap { try? Data(contentsOf: $0) }.flatMap(TunnelReport.decoded) }
    static func clearReport() { if let report = report { try? FileManager.default.removeItem(at: report) } }
}

/// The session's order holds the VPN password, so it lives in the keychain and not in the VPN profile, which iOS
/// keeps in the open. An app group works as a keychain access group too.
enum OrderStore {
    private static var item: [String: Any] {
        var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Netlane", kSecAttrAccount as String: "tunnel-order"]
        if !Shared.group.isEmpty { item[kSecAttrAccessGroup as String] = Shared.group }
        return item
    }

    static func save(_ order: TunnelOrder) throws {
        // «After first unlock»: iOS also starts the tunnel while the phone is locked.
        let value: [String: Any] = [kSecValueData as String: try order.encoded(),
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil) }
        if status != errSecSuccess { throw FormatError("Не удалось сохранить профиль в связке ключей (код \(status)).") }
    }

    static func load() throws -> TunnelOrder {
        var query = item
        query[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { throw FormatError("Откройте Netlane и подключитесь из приложения.") }
        guard status == errSecSuccess, let data = found as? Data else { throw FormatError("Профиль недоступен: разблокируйте iPhone (код \(status)).") }
        return try TunnelOrder.decoded(data)
    }

    static func remove() { SecItemDelete(item as CFDictionary) }
}
