import Foundation
import NetworkExtension
import NetlaneCore

/// The «Netlane» entry of the iPhone's VPN settings and the session behind it.
@MainActor
final class VpnController {
    private static let tunnelId = Bundle.main.object(forInfoDictionaryKey: "NetlaneTunnelId") as? String ?? ""
    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    private let onStatus: (NEVPNStatus) -> Void

    init(onStatus: @escaping (NEVPNStatus) -> Void) {
        self.onStatus = onStatus
        observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tell() }
        }
    }

    private func tell() { onStatus(manager?.connection.status ?? .invalid) }

    /// Finds the entry made earlier; the VPN may be running already.
    func load() async {
        let all = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        manager = all.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == VpnController.tunnelId }
        tell()
    }

    /// The first start asks the user to allow the VPN configuration.
    func start(server: String) async throws {
        let manager = self.manager ?? NETunnelProviderManager()
        let provider = NETunnelProviderProtocol()
        provider.providerBundleIdentifier = VpnController.tunnelId
        // Only shown in the iPhone's settings; the access data is in the keychain (OrderStore).
        provider.serverAddress = server
        provider.disconnectOnSleep = false
        manager.protocolConfiguration = provider
        manager.localizedDescription = "Netlane"
        manager.isEnabled = true
        do {
            try await manager.saveToPreferences()
            // Without a reload the first start after a save fails with «configuration is stale».
            try await manager.loadFromPreferences()
        } catch let error as NEVPNError where error.code == .configurationReadWriteFailed {
            throw FormatError("iPhone не добавил конфигурацию VPN. Нажмите «Подключиться» и разрешите её.")
        }
        self.manager = manager
        try manager.connection.startVPNTunnel()
    }

    /// Turns On-Demand off first, or iOS would bring the tunnel straight back.
    func stop() async {
        await setOnDemand(false)
        manager?.connection.stopVPNTunnel()
    }

    /// On-Demand: iOS keeps the VPN on by itself, also after a reboot. It goes on only after a successful
    /// connection: with a wrong server it would hold the phone without internet.
    func setOnDemand(_ on: Bool) async {
        guard let manager = manager, manager.isOnDemandEnabled != on else { return }
        manager.onDemandRules = on ? [NEOnDemandRuleConnect()] : []
        manager.isOnDemandEnabled = on
        try? await manager.saveToPreferences()
        try? await manager.loadFromPreferences()
    }

    /// Asks the running extension. Nil when it does not answer within three seconds.
    @discardableResult
    func ask(_ message: TunnelMessage) async -> Data? {
        guard let session = manager?.connection as? NETunnelProviderSession else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let once = Once()
            @Sendable func finish(_ data: Data?) { if once.first() { continuation.resume(returning: data) } }
            do { try session.sendProviderMessage(Data(message.rawValue.utf8)) { finish($0) } } catch { finish(nil) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(nil) }
        }
    }
}
