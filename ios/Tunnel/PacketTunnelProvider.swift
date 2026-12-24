import Foundation
import NetworkExtension
import VpnClientFramework
import NetlaneCore

/// The VPN itself. iOS runs this in a process of its own with about 50 MB of memory, also without the app:
/// after a reboot or by On-Demand. So the order comes from the keychain and «Авто» is decided here.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    /// The engine's session states (VpnSessionState in vpn.h).
    private enum Phase: Int { case disconnected, connecting, connected, waitingRecovery, recovering, waitingForNetwork }

    /// Everything below lives on this queue; the engine calls back from its own threads.
    private let queue = DispatchQueue(label: "netlane.tunnel", qos: .userInitiated)
    private var order: TunnelOrder?
    private var client: VpnClient?
    /// Grows with every dial: late events of an engine that is already stopped are told apart by it.
    private var dial = 0
    private var attempt = 0
    private var deadline: DispatchWorkItem?
    /// Set until iOS has been told how the start ended.
    private var starting: ((Error?) -> Void)?
    private var report = TunnelReport()
    /// Bytes of the engines this session has already replaced.
    private var before: (received: Int64, sent: Int64) = (0, 0)
    /// The address of the session's server, so that a change of rules needs no lookup.
    private var resolved: [String: String] = [:]

    // MARK: iOS asks

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            TunnelLog.start()
            let info = Bundle.main.infoDictionary, system = ProcessInfo.processInfo.operatingSystemVersion
            TunnelLog.write("Netlane " + (info?["CFBundleShortVersionString"] as? String ?? "?") + ", iOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion), engine " + EngineSpec.version)
            self.starting = completionHandler
            self.report = TunnelReport()
            self.before = (0, 0)
            self.resolved = [:]
            self.begin()
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            TunnelLog.write("stop, reason \(reason.rawValue)")
            self.starting = nil
            self.stopEngine()
            self.report.endedAt = Date()
            Shared.saveReport(self.report)
            TunnelLog.flush()
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        queue.async {
            switch TunnelMessage(rawValue: String(decoding: messageData, as: UTF8.self)) {
            case .report:
                self.count()
                completionHandler?(self.report.encoded())
            case .reload:
                completionHandler?(nil)
                TunnelLog.write("reload")
                self.begin()
            case nil: completionHandler?(nil)
            }
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        queue.async { self.client?.notify_sleep(); completionHandler() }
    }
    override func wake() {
        queue.async { self.client?.notify_wake() }
    }

    // MARK: Session

    /// Starts the session of the order in the keychain; a running one is replaced under the same tunnel.
    private func begin() {
        do {
            let order = try OrderStore.load()
            let host = order.profile.endpoint.host
            // Looked up before the tunnel's DNS settings are on, or while the previous engine still answers it.
            if let ip = resolved[host] ?? endpointAddresses(host).first { launch(order, ip); return }
            guard client != nil else { throw FormatError("Адрес сервера не найден: нет сети или DNS не отвечает.") }
            // The previous engine has lost its connection and cannot answer: ask past the tunnel.
            stopEngine()
            let current = dial
            setTunnelNetworkSettings(nil) { _ in
                self.queue.async {
                    guard self.dial == current else { return }
                    if let ip = endpointAddresses(host).first { self.launch(order, ip) }
                    else { self.finish("Адрес сервера не найден: нет сети или DNS не отвечает.") }
                }
            }
        } catch { finish((error as? FormatError)?.message ?? error.localizedDescription) }
    }

    private func launch(_ next: TunnelOrder, _ ip: String) {
        stopEngine()
        reasserting = starting == nil
        resolved = [next.profile.endpoint.host: ip]
        var order = next
        order.profile.pin(to: ip)
        self.order = order
        report.serverId = order.serverId; report.error = nil; report.accessDenied = false
        TunnelLog.write("server " + order.profile.hostname + " (" + ip + "), transports " + order.transports.joined(separator: ", ") + ", mode " + order.profile.routing.mode)
        let current = dial
        setTunnelNetworkSettings(settings(order.profile, server: ip)) { error in
            self.queue.async {
                guard self.dial == current else { return }
                if let error = error { self.finish("iOS не приняла настройки туннеля: " + error.localizedDescription) }
                else { self.connect(0) }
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

    private func connect(_ index: Int) {
        guard let order = order else { return }
        attempt = index; dial += 1
        let current = dial, transport = order.transports[index]
        report.transport = transport; report.fellBack = index > 0
        TunnelLog.write("connect " + transport)
        do {
            guard let client = VpnClient(config: try order.profile.tunnelConfig(transport: transport), connectionInfoHandler: { _ in }, stateChangeHandler: { [weak self] state in
                self?.queue.async { self?.changed(Phase(rawValue: Int(state)), of: current) }
            }) else { throw FormatError("Движок не принял настройки сервера.") }
            self.client = client
            // A network that silently drops UDP must not hold «Авто» on HTTP/3; the last transport gets more time.
            let last = index + 1 == order.transports.count
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.dial == current else { return }
                TunnelLog.write(transport + ": no connection in time", "WARN")
                self.next()
            }
            deadline = work
            queue.asyncAfter(deadline: .now() + (last ? 40 : 15), execute: work)
            if !client.start(packetFlow, fallIntoRecovery: false) { next() }
        } catch { finish((error as? FormatError)?.message ?? error.localizedDescription) }
    }

    private func changed(_ phase: Phase?, of number: Int) {
        guard number == dial, let phase = phase, let client = client else { return }
        TunnelLog.write("state \(phase)" + (client.lastError.isEmpty ? "" : ": " + client.lastError))
        switch phase {
        case .connected:
            deadline?.cancel()
            if report.connectedAt == nil { report.connectedAt = Date() }
            report.error = nil
            reasserting = false
            Shared.clearReport()
            starting?(nil); starting = nil
        case .disconnected:
            if client.accessDenied { report.accessDenied = true; finish(EngineEvent.accessDeniedText) }
            else if deadline?.isCancelled == false { next() }
            else { finish("Соединение прервано: " + (client.lastError.isEmpty ? "движок остановился." : client.lastError)) }
        case .waitingRecovery, .recovering, .waitingForNetwork:
            // The engine reconnects by itself; iOS shows «Reconnecting» meanwhile.
            if deadline?.isCancelled != false { reasserting = true }
        case .connecting: break
        }
    }

    /// This transport did not connect: the next one of «Авто», or the end.
    private func next() {
        stopEngine()
        guard let order = order else { return }
        if attempt + 1 < order.transports.count { connect(attempt + 1); return }
        let tried = order.transports.map(Server.transportTitle).joined(separator: " и ")
        finish(tried + " — соединение не установлено.")
    }

    private func finish(_ error: String) {
        TunnelLog.write(error, "ERROR")
        stopEngine()
        report.error = error; report.endedAt = Date()
        Shared.saveReport(report)
        TunnelLog.flush()
        let failure = NSError(domain: "Netlane", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
        if let starting = starting { self.starting = nil; starting(failure) }
        else { cancelTunnelWithError(failure) }
    }

    private func stopEngine() {
        dial += 1
        deadline?.cancel(); deadline = nil
        guard let client = client else { return }
        self.client = nil
        client.stop()
        before.received += Int64(clamping: client.receivedBytes); before.sent += Int64(clamping: client.sentBytes)
        count()
    }

    private func count() {
        report.received = before.received + Int64(clamping: client?.receivedBytes ?? 0)
        report.sent = before.sent + Int64(clamping: client?.sentBytes ?? 0)
    }
}
