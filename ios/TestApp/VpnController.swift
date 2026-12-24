import Foundation
import Network
import NetworkExtension
import UIKit
import NetlaneCore

/// The test app's stand-in for the real VpnController, for a free Apple account, which gets no packet tunnels.
/// The same EngineSession runs in the app itself behind a SOCKS proxy on the loopback, and only this app's own
/// requests go through it. It works while the app is on the screen.
@MainActor
final class VpnController {
    /// The proxy of the running session, for the browser of the test card.
    private(set) static var proxy: ProxyConfiguration?
    private let queue = DispatchQueue(label: "netlane.engine", qos: .userInitiated)
    private let onStatus: (NEVPNStatus) -> Void
    private var engine: EngineSession?
    private var status = NEVPNStatus.disconnected
    private var slept = false
    private var observer: NSObjectProtocol?

    init(onStatus: @escaping (NEVPNStatus) -> Void) {
        self.onStatus = onStatus
        engine = EngineSession(queue: queue, events: EngineSession.Events(
            connected: { [weak self] in DispatchQueue.main.async { self?.tell(.connected) } },
            recovering: { [weak self] in DispatchQueue.main.async { self?.tell(.reasserting) } },
            ended: { [weak self] _ in DispatchQueue.main.async { self?.use(nil); self?.tell(.disconnected) } }))
        observer = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.slept = true }
        }
    }

    private func tell(_ status: NEVPNStatus) { self.status = status; onStatus(status) }

    private func use(_ local: ViaProxy?) {
        guard let local = local, let port = NWEndpoint.Port(rawValue: UInt16(clamping: local.port)) else {
            VpnController.proxy = nil
            Net.configure = { _ in }
            return
        }
        // Without failover a dead engine means failed requests, never a quiet way around the VPN.
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.applyCredential(username: local.username, password: local.password)
        proxy.allowFailover = false
        VpnController.proxy = proxy
        Net.configure = { $0.proxyConfigurations = [proxy] }
    }

    /// Back on the screen: iOS has closed the sockets of a sleeping app, so the session starts anew.
    func load() async {
        if slept && (status == .connected || status == .reasserting) { await ask(.reload) }
        slept = false
        tell(status)
    }

    func start(server: String) async throws {
        guard let engine = engine else { return }
        tell(.connecting)
        queue.async { TunnelLog.start(); engine.reset() }
        begin()
    }

    func stop() async {
        guard let engine = engine else { return }
        tell(.disconnecting)
        queue.async {
            engine.close()
            DispatchQueue.main.async { [weak self] in self?.use(nil); self?.tell(.disconnected) }
        }
    }

    /// iOS starts nothing here by itself.
    func setOnDemand(_ on: Bool) async {}

    @discardableResult
    func ask(_ message: TunnelMessage) async -> Data? {
        guard let engine = engine else { return nil }
        switch message {
        case .reload:
            tell(.reasserting)
            begin()
            return nil
        case .report:
            return await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: engine.currentReport().encoded()) } }
        }
    }

    private func begin() {
        guard let engine = engine else { return }
        queue.async {
            do {
                var order = try OrderStore.load()
                guard let ip = endpointAddresses(order.profile.endpoint.host).first else { throw FormatError("Адрес сервера не найден: нет сети или DNS не отвечает.") }
                order.profile.pin(to: ip)
                let local = ViaProxy(port: try VpnController.freePort())
                // Set before the engine can say «connected»: both go through the main queue in this order.
                DispatchQueue.main.async { [weak self] in self?.use(local) }
                engine.run(order, .local(local))
            } catch { engine.finish((error as? FormatError)?.message ?? error.localizedDescription) }
        }
    }

    nonisolated private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FormatError("Не удалось открыть локальный порт.") }
        defer { close(fd) }
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard bound else { throw FormatError("Не удалось открыть локальный порт.") }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
