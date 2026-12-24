import XCTest
@testable import NetlaneCore

final class TunnelTests: XCTestCase {
    private func state(transport: String? = "auto") throws -> ClientState {
        var state = ClientState()
        var server = Server.from(try Profile.import(link(name: "🇳🇱 Амстердам")))
        server.chosenTransport = transport
        try state.addServer(server, .addCopy)
        return state
    }

    func testConfigHasNothingTheIphoneEngineLacks() throws {
        var profile = try Profile.import(fixture)
        profile.dnsServers = ["1.1.1.1"]
        profile.bypassNetworks = ["198.51.100.0/24"]
        profile.routing = Routing(mode: "general", destinations: ["bank.example"], applications: [AppRule(name: "telegram.exe", action: "vpn")])
        let config = try profile.tunnelConfig(transport: "http2")
        XCTAssertTrue(config.hasPrefix("loglevel = \"info\"\nkillswitch_enabled = true\ndns_all_through_vpn = true\nvpn_mode = \"general\"\nexclusions = [\"bank.example\"]\n[endpoint]\n"))
        XCTAssertTrue(config.contains("upstream_protocol = \"http2\"\n"))
        XCTAssertTrue(config.contains("[listener.tun]\nmtu_size = 1350\nincluded_routes = [\"0.0.0.0/0\", \"2000::/3\"]\n"))
        XCTAssertTrue(config.contains("\"198.51.100.0/24\"]"))
        for key in ["application_rules", "bypass_routing", "change_system_dns", "[[via]]"] { XCTAssertFalse(config.contains(key), key) }
        profile.routing.mode = "selective"
        XCTAssertTrue(try profile.tunnelConfig(transport: "http3").contains("killswitch_enabled = false\n"))
        profile.dnsServers = []
        XCTAssertFalse(try profile.tunnelConfig(transport: "http3").contains("dns_"))
        XCTAssertThrowsError(try profile.tunnelConfig(transport: "quic"))
    }

    func testLocalProxyForTheTestApp() throws {
        var profile = try Profile.import(fixture)
        profile.dnsServers = ["1.1.1.1"]
        let config = try profile.localConfig(transport: "http3", proxy: ViaProxy(port: 20808, password: "one-time-password-1"))
        XCTAssertTrue(config.hasPrefix("loglevel = \"info\"\nkillswitch_enabled = false\ndns_all_through_vpn = true\n"))
        XCTAssertTrue(config.hasSuffix("[listener.socks]\naddress = \"127.0.0.1:20808\"\nusername = \"netlane\"\npassword = \"one-time-password-1\"\n"))
        XCTAssertFalse(config.contains("listener.tun"))
        XCTAssertThrowsError(try profile.localConfig(transport: "http3", proxy: ViaProxy(port: 80)))
        XCTAssertThrowsError(try profile.localConfig(transport: "http3", proxy: ViaProxy(port: 20808, password: "short")))
    }

    func testDnsAddressesLeadIntoTheTunnel() throws {
        var profile = try Profile.import(fixture)
        XCTAssertEqual(TunnelSettings.dns(for: profile), ["46.243.231.30", "46.243.231.31"])
        profile.dnsServers = ["tls://dns.example"]
        XCTAssertEqual(TunnelSettings.dns(for: profile), ["198.18.53.53"])
    }

    func testRoutes() {
        XCTAssertEqual(TunnelSettings.mask(0), "0.0.0.0"); XCTAssertEqual(TunnelSettings.mask(20), "255.255.240.0")
        XCTAssertEqual(TunnelSettings.mask(1), "128.0.0.0"); XCTAssertEqual(TunnelSettings.mask(32), "255.255.255.255")
        XCTAssertEqual(TunnelSettings.split("10.0.0.0/8")?.prefix, 8); XCTAssertEqual(TunnelSettings.split("2000::/3")?.address, "2000::")
        for bad in ["10.0.0.0", "10.0.0.0/33", "host/8", "2000::/129", "10.0.0.0/8/1"] { XCTAssertNil(TunnelSettings.split(bad), bad) }
    }

    func testPin() throws {
        var profile = try Profile.import(fixture.replacingOccurrences(of: "vpn.example.com:443", with: "vpn.example.com:8443"))
        profile.pin(to: "203.0.113.5")
        XCTAssertEqual(profile.address, "203.0.113.5:8443"); XCTAssertEqual(profile.hostname, "vpn.example.com")
        profile.address = "vpn.example.com"
        profile.pin(to: "203.0.113.5")
        XCTAssertEqual(profile.address, "203.0.113.5:443")
    }

    func testAutoTriesBothTransports() throws {
        let now = Date()
        var state = try state()
        XCTAssertEqual(try state.tunnelOrder(now: now).transports, ["http3", "http2"])
        var report = TunnelReport()
        report.serverId = state.servers[0].id; report.transport = "http2"
        try state.remember(report, now: now)
        XCTAssertEqual(try state.tunnelOrder(now: now.addingTimeInterval(60)).transports, ["http2", "http3"])
        // The time of the fallback is kept, or HTTP/3 would never be tried first again.
        try state.remember(report, now: now.addingTimeInterval(3600))
        XCTAssertEqual(state.servers[0].autoFallbackAt, now)
        XCTAssertEqual(try state.tunnelOrder(now: now.addingTimeInterval(Server.autoLifetime + 1)).transports, ["http3", "http2"])
        report.transport = "http3"
        try state.remember(report, now: now)
        XCTAssertNil(state.servers[0].autoFallbackAt)
        XCTAssertEqual(try self.state(transport: "http2").tunnelOrder().transports, ["http2"])
        XCTAssertEqual(try self.state(transport: nil).tunnelOrder().transports, ["http3"])
    }

    func testOrderSurvivesTheKeychain() throws {
        let order = try state().tunnelOrder()
        XCTAssertEqual(try TunnelOrder.decoded(try order.encoded()), order)
        XCTAssertThrowsError(try TunnelOrder.decoded(Data("{}".utf8)))
        var broken = order; broken.transports = []
        XCTAssertThrowsError(try TunnelOrder.decoded(try broken.encoded()))
        var report = TunnelReport(); report.error = "Нет сети"; report.received = 5_000_000_000
        XCTAssertEqual(TunnelReport.decoded(report.encoded()), report)
    }

    func testLastSessionComesFromTheReport() throws {
        var state = try state()
        var report = TunnelReport()
        report.serverId = state.servers[0].id; report.received = 5_000_000_000; report.sent = 7
        state.close(report)
        XCTAssertNil(state.lastSessionEnd)
        report.connectedAt = Date(timeIntervalSince1970: 1_798_000_000); report.endedAt = Date(timeIntervalSince1970: 1_798_000_090)
        state.close(report)
        XCTAssertEqual(state.lastSessionSeconds, 90); XCTAssertEqual(state.lastSessionDown, 5_000_000_000); XCTAssertEqual(state.lastSessionServer, "Амстердам")
        XCTAssertEqual(state.lastSessionEnd.flatMap(Account.parseDate), report.endedAt)
    }

    func testLimitsAreSaidAloud() throws {
        var state = try state()
        XCTAssertNil(state.tunnelLimits)
        var set = try state.addRuleSet("Работа", Routing(mode: "selective", destinations: ["example.com"]))
        try state.selectRuleSet(set.id)
        XCTAssertNil(state.tunnelLimits)
        set = try state.addRuleSet("Программы", Routing(mode: "selective", destinations: [], applications: [AppRule(name: "Jivo.exe", action: "vpn")]))
        try state.selectRuleSet(set.id)
        XCTAssertTrue(state.tunnelLimits!.contains("через VPN ничего не пойдёт"))
        try state.updateRuleSet(set.id, Routing(mode: "general", destinations: [], applications: [AppRule(name: "Jivo.exe", action: "direct")]))
        XCTAssertEqual(state.tunnelLimits, "На iPhone не действуют правила программ.")
    }

    func testRoutesThroughOtherServersAreLeftOut() throws {
        var state = ClientState()
        let id = try state.addSubscription("https://vpn.example.com/p/sub/token").id
        let routes = "{\"version\":1,\"revision\":1,\"rule_sets\":[],\"server_routes\":[{\"server\":\"a\",\"destinations\":[\"own.example\"]},{\"server\":\"b\",\"destinations\":[\"other.example\"]}]}"
        let json = with(feed([["a", "Амстердам", "NL", link()], ["b", "Берлин", "DE", link(host: "de.example.com")]]), "client_settings", routes)
        try state.applyFeed(id, SubscriptionFeed.parse(json), connectedServerId: nil)
        let set = try state.addRuleSet("Работа", Routing(mode: "selective", destinations: ["example.com"]))
        try state.selectRuleSet(set.id)
        XCTAssertEqual(state.tunnelLimits, "На iPhone не действуют маршруты через другие серверы.")
        let order = try state.tunnelOrder()
        XCTAssertEqual(order.profile.routes?.via, [])
        let config = try order.profile.tunnelConfig(transport: "http3")
        XCTAssertTrue(config.contains("exclusions = [\"example.com\", \"own.example\"]")); XCTAssertFalse(config.contains("other.example"))
    }
}
