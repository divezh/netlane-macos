import Foundation
import NetworkExtension
import VpnClientFramework
import NetlaneCore

/// The VPN itself. iOS runs this in a process of its own with about 50 MB of memory, also without the app:
/// after a reboot or by On-Demand. So the order comes from the keychain and «Авто» is decided here (EngineSession).
final class PacketTunnelProvider: NEPacketTunnelProvider {
    /// Everything below lives on this queue.
    private let queue = DispatchQueue(label: "netlane.tunnel", qos: .userInitiated)
    private lazy var engine = EngineSession(queue: queue, events: EngineSession.Events(
        connected: { [unowned self] in
            self.reasserting = false
            self.starting?(nil); self.starting = nil
        },
        recovering: { [unowned self] in self.reasserting = true },
        ended: { [unowned self] error in
            let failure = NSError(domain: "Netlane", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
            if let starting = self.starting { self.starting = nil; starting(failure) }
            else { self.cancelTunnelWithError(failure) }
        }))
    /// Set until iOS has been told how the start ended.
    private var starting: ((Error?) -> Void)?
    /// The address of the session's server, so that a change of rules needs no lookup.
    private var resolved: [String: String] = [:]

    // MARK: iOS asks

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            TunnelLog.start()
            self.starting = completionHandler
            self.resolved = [:]
            self.engine.reset()
            self.begin()
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            TunnelLog.write("stop, reason \(reason.rawValue)")
            self.starting = nil
            self.engine.close()
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        queue.async {
            switch TunnelMessage(rawValue: String(decoding: messageData, as: UTF8.self)) {
            case .report:
                completionHandler?(self.engine.currentReport().encoded())
            case .reload:
                completionHandler?(nil)
                TunnelLog.write("reload")
                self.begin()
            case nil: completionHandler?(nil)
            }
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        queue.async { self.engine.sleep(); completionHandler() }
    }
    override func wake() {
        queue.async { self.engine.wake() }
    }

    // MARK: Session

    /// Starts the session of the order in the keychain; a running one is replaced under the same tunnel.
    private func begin() {
        do {
            let order = try OrderStore.load()
            let host = order.profile.endpoint.host
            // Looked up before the tunnel's DNS settings are on, or while the previous engine still answers it.
            if let ip = resolved[host] ?? endpointAddresses(host).first { launch(order, ip); return }
            guard engine.isRunning else { throw FormatError("Адрес сервера не найден: нет сети или DNS не отвечает.") }
            // The previous engine has lost its connection and cannot answer: ask past the tunnel.
            engine.stop()
            let current = engine.dial
            setTunnelNetworkSettings(nil) { _ in
                self.queue.async {
                    guard self.engine.dial == current else { return }
                    if let ip = endpointAddresses(host).first { self.launch(order, ip) }
                    else { self.engine.finish("Адрес сервера не найден: нет сети или DNS не отвечает.") }
                }
            }
        } catch { engine.finish((error as? FormatError)?.message ?? error.localizedDescription) }
    }

    private func launch(_ next: TunnelOrder, _ ip: String) {
        engine.stop()
        reasserting = starting == nil
        resolved = [next.profile.endpoint.host: ip]
        var order = next
        order.profile.pin(to: ip)
        let current = engine.dial
        setTunnelNetworkSettings(settings(order.profile, server: ip)) { error in
            self.queue.async {
                guard self.engine.dial == current else { return }
                if let error = error { self.engine.finish("iOS не приняла настройки туннеля: " + error.localizedDescription) }
                else { self.engine.run(order, .tunnel(self.packetFlow)) }
            }
        }
    }

    private func settings(_ profile: Profile, server: String) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: server)
        let ipv4 = NEIPv4Settings(addresses: [TunnelSettings.address], subnetMasks: [TunnelSettings.mask(32)])
        // IPv6 is taken into the tunnel to be refused there: the endpoint has none, and past the VPN it would leak.
        let ipv6 = NEIPv6Settings(addresses: [TunnelSettings.address6], networkPrefixLengths: [128])
        var routes4: [NEIPv4Route] = [], routes6: [NEIPv6Route] = []
        for route in VpnClient.excludeCidr(TunnelSettings.includedRoutes, excludeRoutes: profile.tunnelExcludedRoutes) {
            guard let (address, prefix) = TunnelSettings.split(route) else { continue }
            if address.contains(":") { routes6.append(NEIPv6Route(destinationAddress: address, networkPrefixLength: NSNumber(value: prefix))) }
            else { routes4.append(NEIPv4Route(destinationAddress: address, subnetMask: TunnelSettings.mask(prefix))) }
        }
        ipv4.includedRoutes = routes4; ipv6.includedRoutes = routes6
        settings.ipv4Settings = ipv4; settings.ipv6Settings = ipv6
        let dns = NEDNSSettings(servers: TunnelSettings.dns(for: profile))
        // An empty match domain: every lookup of the phone goes to these servers.
        dns.matchDomains = [""]
        settings.dnsSettings = dns
        settings.mtu = NSNumber(value: TunnelSettings.mtu)
        return settings
    }
}
