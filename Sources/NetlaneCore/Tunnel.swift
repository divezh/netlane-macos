import Foundation

/// The iPhone side of a session. There is no helper and no command-line engine: iOS starts a packet tunnel
/// extension, by itself too (On-Demand, after a reboot), so everything it needs is handed over in advance.

/// What the app leaves for the extension in the keychain: the session and the transports to try, in order.
public struct TunnelOrder: Codable, Equatable, Sendable {
    public var serverId: String
    public var serverName: String
    public var profile: Profile
    public var transports: [String]
    public init(serverId: String, serverName: String, profile: Profile, transports: [String]) {
        self.serverId = serverId; self.serverName = serverName; self.profile = profile; self.transports = transports
    }
    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    public static func decoded(_ data: Data) throws -> TunnelOrder {
        guard var order = try? JSONDecoder().decode(TunnelOrder.self, from: data), !order.transports.isEmpty,
              order.transports.allSatisfy({ $0 == "http2" || $0 == "http3" }) else { throw FormatError("Настройки туннеля повреждены. Откройте Netlane и подключитесь ещё раз.") }
        try order.profile.validate()
        return order
    }
}

/// What the extension answers to the app, and leaves in the shared folder when the session ends.
public struct TunnelReport: Codable, Equatable, Sendable {
    public var serverId = ""
    public var transport = ""
    /// The first transport of «Авто» did not connect and this one did.
    public var fellBack = false
    public var connectedAt: Date?
    public var endedAt: Date?
    public var received: Int64 = 0
    public var sent: Int64 = 0
    public var error: String?
    public var accessDenied = false
    public init() {}
    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
    public static func decoded(_ data: Data) -> TunnelReport? { try? JSONDecoder().decode(TunnelReport.self, from: data) }
}

/// The app's requests to a running extension.
public enum TunnelMessage: String, Sendable {
    /// Answer with a TunnelReport.
    case report
    /// Read the order again and reconnect with it. The tunnel stays up, so nothing leaves past the VPN meanwhile.
    case reload
}

public enum TunnelSettings {
    /// The tunnel's own address, a single host: a wider mask would take a home network with the same range.
    public static let address = "172.16.219.2"
    public static let address6 = "fd00:6e65:746c::2"
    public static let mtu = 1350
    public static let includedRoutes = ["0.0.0.0/0", "2000::/3"]
    /// With DNS servers set, the engine answers every query itself, whatever its address; this one leads into the tunnel.
    static let engineDns = ["198.18.53.53"]
    /// Without them the queries go through the VPN to the engine's own default resolvers (AdGuard, unfiltered).
    static let defaultDns = ["46.243.231.30", "46.243.231.31"]

    public static func dns(for profile: Profile) -> [String] { profile.dnsServers.isEmpty ? defaultDns : engineDns }

    /// «10.0.0.0/8» → («10.0.0.0», 8); nil for anything else.
    public static func split(_ route: String) -> (address: String, prefix: Int)? {
        let parts = route.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let literal = IpLiteral(String(parts[0])), let prefix = Int(parts[1]), prefix >= 0, prefix <= (literal.isV4 ? 32 : 128) else { return nil }
        return (String(parts[0]), prefix)
    }
    /// 20 → «255.255.240.0».
    public static func mask(_ prefix: Int) -> String {
        let bits: UInt32 = prefix <= 0 ? 0 : prefix >= 32 ? .max : ~(UInt32.max >> UInt32(prefix))
        return [24, 16, 8, 0].map { String((bits >> UInt32($0)) & 255) }.joined(separator: ".")
    }
}

extension Profile {
    /// The engine's TOML for the packet tunnel. iOS gives no way to tell which app a connection belongs to and
    /// runs one engine per tunnel, so there are no application rules and no routes through other servers here.
    public func tunnelConfig(transport: String) throws -> String {
        // Kill Switch by the same rule as on the desktop: in a selective session most traffic is direct by design.
        try phoneConfig(transport: transport, killSwitch: killSwitch && routing.mode != "selective")
            + "[listener.tun]\nmtu_size = \(TunnelSettings.mtu)\nincluded_routes = [" + TunnelSettings.includedRoutes.map(Text.tomlQuote).joined(separator: ", ")
            + "]\nexcluded_routes = [" + tunnelExcludedRoutes.map(Text.tomlQuote).joined(separator: ", ") + "]\n"
    }
    /// The same session behind a SOCKS proxy on this phone, for the test app: Apple gives a free account no tunnels.
    /// Any app may knock on a loopback port, so the proxy asks for the session's one-time password.
    public func localConfig(transport: String, proxy: ViaProxy) throws -> String {
        try proxy.validate()
        return try phoneConfig(transport: transport, killSwitch: false)
            + "[listener.socks]\naddress = \"127.0.0.1:\(proxy.port)\"\nusername = " + Text.tomlQuote(proxy.username) + "\npassword = " + Text.tomlQuote(proxy.password) + "\n"
    }
    private func phoneConfig(transport: String, killSwitch: Bool) throws -> String {
        var copy = self
        copy.transport = transport
        try copy.validate()
        return "loglevel = \"info\"\nkillswitch_enabled = " + (killSwitch ? "true" : "false") + "\n"
            + (copy.dnsServers.isEmpty ? "" : "dns_all_through_vpn = true\n") + (try copy.routing.engineConfig(own: copy.routes)).keys + copy.endpointConfig()
    }
    public var tunnelExcludedRoutes: [String] { excluded(foreignExcluded: []) }

    /// Dials the resolved address; the host name stays for TLS. The extension resolves before it takes DNS over.
    public mutating func pin(to ip: String) { address = ip + ":\(endpoint.port)" }
}

extension ClientState {
    /// The order for a session with the current choices.
    public func tunnelOrder(now: Date = Date()) throws -> TunnelOrder {
        var profile = try sessionProfile()
        guard let server = selectedServer else { throw FormatError("Сервер не выбран.") }
        // The connected server's own route stays: its sites go through the tunnel in either mode.
        profile.routes?.via = []
        let first = server.effectiveTransport(at: now)
        profile.transport = first
        return TunnelOrder(serverId: server.id, serverName: server.name, profile: profile,
                           transports: server.isAuto ? [first, first == "http3" ? "http2" : "http3"] : [first])
    }

    /// Remembers what «Авто» connected with. A fallback to HTTP/2 holds for `Server.autoLifetime`.
    public mutating func remember(_ report: TunnelReport, now: Date = Date()) throws {
        guard let server = servers.first(where: { $0.id == report.serverId }), server.isAuto, report.transport == "http2" || report.transport == "http3" else { return }
        if report.transport == "http3" {
            if server.autoTransport != "http3" || server.autoFallbackAt != nil { try updateServer(server.id) { $0.autoTransport = "http3"; $0.autoFallbackAt = nil } }
        } else if server.effectiveTransport(at: now) != "http2" {
            try updateServer(server.id) { $0.autoTransport = "http2"; $0.autoFallbackAt = now }
        }
    }

    /// «Последняя сессия» from the report the extension left; the app may not have been running at that time.
    public mutating func close(_ report: TunnelReport) {
        guard let start = report.connectedAt, let end = report.endedAt, end >= start else { return }
        lastSessionEnd = Account.formatDate(end); lastSessionSeconds = Int64(end.timeIntervalSince(start))
        lastSessionDown = report.received; lastSessionUp = report.sent
        lastSessionServer = servers.first { $0.id == report.serverId }?.name
    }

    /// What of the chosen rules an iPhone cannot do; nil when everything applies.
    public var tunnelLimits: String? {
        let set = selectedRuleSet.routing
        if set.mode == "selective" && set.destinations.isEmpty && (sessionRoutesHere?.vpnDestinations.isEmpty ?? true) {
            return set.applications.isEmpty ? "В наборе нет адресов: через VPN ничего не пойдёт."
                : "В наборе только программы, а iPhone не умеет направлять трафик по программам: через VPN ничего не пойдёт."
        }
        var ignored: [String] = []
        if !set.applications.isEmpty { ignored.append("правила программ") }
        if let via = sessionRoutesHere?.via, !via.isEmpty { ignored.append("маршруты через другие серверы") }
        return ignored.isEmpty ? nil : "На iPhone не действуют " + ignored.joined(separator: " и ") + "."
    }
    private var sessionRoutesHere: SessionRoutes? { selectedServer.map(sessionRoutes) }
}
