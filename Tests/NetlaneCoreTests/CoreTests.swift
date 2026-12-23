import XCTest
@testable import NetlaneCore

let fixture = "hostname = \"vpn.example.com\"\naddresses = [\"vpn.example.com:443\"]\nhas_ipv6 = false\nusername = \"alice\"\npassword = \"unique-test-secret-123\"\nskip_verification = false\nupstream_protocol = \"http3\"\nanti_dpi = true\n"

/// Builds a tt:// link the way the panel does: tag, length (QUIC varint), value.
func link(version: UInt8 = 1, skip: Bool = false, host: String = "vpn.example.com", password: String = String(repeating: "x", count: 128), transport: UInt8 = 2, name: String? = nil, extraTag: UInt8? = nil) -> String {
    var bytes: [UInt8] = []
    func field(_ tag: UInt8, _ value: [UInt8]) {
        bytes.append(tag)
        if value.count < 64 { bytes.append(UInt8(value.count)) } else { bytes.append(UInt8((value.count >> 8) | 64)); bytes.append(UInt8(value.count & 255)) }
        bytes += value
    }
    field(0, [version]); field(1, Array(host.utf8)); field(2, Array((host + ":443").utf8)); field(4, [skip ? 1 : 0])
    field(5, Array("alice".utf8)); field(6, Array(password.utf8)); field(9, [transport]); field(10, [1])
    if let name = name { field(12, Array(name.utf8)) }
    if let extra = extraTag { field(extra, [1]) }
    return "tt://?" + Data(bytes).base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
}

func feed(hours: Int = 6, _ servers: [[String]]) -> String {
    "{\"version\":1,\"name\":\"🇳🇱 Амстердам\",\"update_hours\":\(hours),\"servers\":[" + servers.map { "{\"id\":\"\($0[0])\",\"name\":\"\($0[1])\",\"country\":\"\($0[2])\",\"link\":\"\($0[3])\"}" }.joined(separator: ",") + "]}"
}
func with(_ json: String, _ key: String, _ block: String) -> String { String(json.dropLast()) + ",\"\(key)\":" + block + "}" }

final class ProfileTests: XCTestCase {
    func testTomlImport() throws {
        let p = try Profile.import(fixture)
        XCTAssertEqual(p.hostname, "vpn.example.com"); XCTAssertEqual(p.address, "vpn.example.com:443")
        XCTAssertEqual(p.username, "alice"); XCTAssertEqual(p.transport, "http3"); XCTAssertTrue(p.antiDpi); XCTAssertNil(p.name)
        XCTAssertEqual(p.endpoint.host, "vpn.example.com"); XCTAssertEqual(p.endpoint.port, 443)
    }
    func testLinkImport() throws {
        let p = try Profile.import(link(name: "🇳🇱 Амстердам"))
        XCTAssertEqual(p.hostname, "vpn.example.com"); XCTAssertEqual(p.password.count, 128); XCTAssertEqual(p.transport, "http3"); XCTAssertTrue(p.antiDpi)
        let server = Server.from(p)
        XCTAssertEqual(server.name, "Амстердам"); XCTAssertEqual(server.country, "NL")
        XCTAssertEqual(Server.from(try Profile.import(link())).name, "vpn.example.com")
        XCTAssertEqual(try Profile.import(link(transport: 1)).transport, "http2")
    }
    func testUnsafeProfilesRejected() {
        for bad in [link(version: 2), link(skip: true), link(extraTag: 7), link(transport: 3), link(password: "short"), "tt://?", "tt://?!!!", "tt://?AAAAA",
                    fixture.replacingOccurrences(of: "skip_verification = false", with: "skip_verification = true"),
                    fixture + "certificate = \"x\"\n", fixture.replacingOccurrences(of: "vpn.example.com:443", with: "vpn.example.com:443/path"),
                    fixture.replacingOccurrences(of: "\"alice\"", with: "\"al ice\""), fixture.replacingOccurrences(of: "http3", with: "quic"), "", "hello"] {
            XCTAssertThrowsError(try Profile.import(bad), bad)
        }
    }
    func testAddresses() {
        for good in ["vpn.example.com", "vpn.example.com:443", "203.0.113.5:8443", "[2001:db8::1]:443"] { XCTAssertTrue(Profile.validAddress(good), good) }
        for bad in ["", "a b:443", "user@host:443", "host:0", "host:70000", "host:", "https://host", "host/path", "2001:db8::1", "[host]:443", "host:44a"] { XCTAssertFalse(Profile.validAddress(bad), bad) }
    }
    func testEngineConfig() throws {
        var p = try Profile.import(fixture)
        p.dnsServers = ["1.1.1.1", "tls://dns.example"]
        p.routing = Routing(mode: "selective", destinations: ["Example.com", "10.1.0.0/16"], applications: [AppRule(name: "telegram.exe", action: "vpn")])
        let config = try p.engineConfig()
        XCTAssertTrue(config.hasPrefix("loglevel = \"info\"\nkillswitch_enabled = false\ndns_all_through_vpn = true\nvpn_mode = \"selective\"\nexclusions = ["))
        // Kill Switch applies only when everything goes through the VPN.
        var general = p; general.routing = Routing(mode: "general", destinations: [])
        XCTAssertTrue(try general.engineConfig().hasPrefix("loglevel = \"info\"\nkillswitch_enabled = true\n"))
        general.killSwitch = false
        XCTAssertTrue(try general.engineConfig().hasPrefix("loglevel = \"info\"\nkillswitch_enabled = false\n"))
        p.dnsServers = []
        XCTAssertFalse(try p.engineConfig().contains("dns_all_through_vpn"))
        p.dnsServers = ["1.1.1.1", "tls://dns.example"]
        XCTAssertTrue(config.contains("upstream_protocol = \"http3\"\nanti_dpi = true\ndns_upstreams = [\"1.1.1.1\", \"tls://dns.example\"]\n[listener.tun]\nchange_system_dns = true\nincluded_routes = [\"0.0.0.0/0\", \"2000::/3\"]\n"))
        XCTAssertTrue(config.contains("exclusions = [\"example.com\", \"10.1.0.0/16\"]\n[[application_rules]]\nprocess_name = \"telegram\"\naction = \"vpn\"\n[endpoint]\n"))
        XCTAssertFalse(config.contains("device_name"))
        XCTAssertTrue(config.contains("skip_verification = false"))
        let socks = try p.engineConfig(socksPort: 18080)
        XCTAssertFalse(socks.contains("application_rules"))
        XCTAssertTrue(socks.contains("killswitch_enabled = false") && socks.hasSuffix("[listener.socks]\naddress = \"127.0.0.1:18080\"\n"))
        XCTAssertThrowsError(try p.engineConfig(socksPort: 80))
        let masked = Profile.mask(config)
        XCTAssertFalse(masked.contains("unique-test-secret-123")); XCTAssertTrue(masked.contains("password = \"***\""))
    }
    func testMacApplicationRules() throws {
        // The rule set from the panel: Windows names; on a Mac they become process names.
        var routing = Routing(mode: "selective", destinations: [], applications: [
            AppRule(name: "UIS Operator Workplace.exe", action: "vpn"), AppRule(name: "Jivo.EXE", action: "vpn"),
            AppRule(executable: "C:\\Apps\\direct.exe", action: "direct"), AppRule(name: "exolve-messenger.exe", action: "direct")])
        try routing.validate()
        XCTAssertEqual(routing.macApplications.map(\.name), ["UIS Operator Workplace", "Jivo", "exolve-messenger"])
        XCTAssertEqual(routing.windowsOnlyApplications, 1)
        XCTAssertEqual(routing.summary, "Через VPN: 3 программы")
        let rules = try routing.engineConfig().applicationRules
        XCTAssertEqual(rules, "[[application_rules]]\nprocess_name = \"UIS Operator Workplace\"\naction = \"vpn\"\n[[application_rules]]\nprocess_name = \"Jivo\"\naction = \"vpn\"\n[[application_rules]]\nprocess_name = \"exolve-messenger\"\naction = \"direct\"\n")
        XCTAssertEqual(try Routing.applicationName(" Jivo "), "Jivo.exe")
        XCTAssertEqual(try Routing.applicationName("UIS Operator Workplace Helper (GPU)"), "UIS Operator Workplace Helper (GPU).exe")
        XCTAssertEqual(try Routing.applicationName("Jivo.exe"), "Jivo.exe")
        for bad in ["", "  ", "/Applications/Jivo.app", "a:b", "a\u{1}"] { XCTAssertThrowsError(try Routing.applicationName(bad), bad) }
    }
    func testTomlQuoteIsNotJson() {
        XCTAssertEqual(Text.tomlQuote("a/b\"c\\d\n\u{1}é"), "\"a/b\\\"c\\\\d\\n\\u0001é\"")
    }
}

final class RoutingTests: XCTestCase {
    func testDestinations() throws {
        XCTAssertEqual(try Routing.normalizeDestination("Example.COM"), "example.com")
        XCTAssertEqual(try Routing.normalizeDestination("*.example.com"), "*.example.com")
        XCTAssertEqual(try Routing.normalizeDestination("10.0.0.0/8"), "10.0.0.0/8")
        XCTAssertEqual(try Routing.normalizeDestination("8.8.8.8"), "8.8.8.8")
        for bad in ["", "a b", "example", "http://example.com", "example.com/24", "1.2.3", "1.2.3.4.5", "01.2.3.4", "256.1.1.1", "1.2.3.4/33", "1.2.3.4/x", "2001:db8::1", "-a.com", "a..com", "1.2.3.4/8/9", String(repeating: "a", count: 64) + ".com"] {
            XCTAssertThrowsError(try Routing.normalizeDestination(bad), bad)
        }
    }
    func testValidate() {
        var duplicate = Routing(mode: "general", destinations: ["a.com", "A.com"])
        XCTAssertThrowsError(try duplicate.validate())
        var mode = Routing(mode: "other", destinations: [])
        XCTAssertThrowsError(try mode.validate())
        var apps = Routing(mode: "general", destinations: [], applications: [AppRule(executable: "C:\\Apps\\a.exe", action: "vpn"), AppRule(name: "b.exe", action: "direct")])
        XCTAssertNoThrow(try apps.validate())
        var both = Routing(mode: "general", destinations: [], applications: [AppRule(executable: "C:\\a.exe", name: "a.exe", action: "vpn")])
        XCTAssertThrowsError(try both.validate())
        XCTAssertEqual(Routing(mode: "selective", destinations: ["a.com", "b.com"]).summary, "Через VPN: 2 адреса")
        XCTAssertEqual(Routing().summary, "Весь трафик через VPN")
    }
    func testRulesFile() throws {
        let routing = Routing(mode: "selective", destinations: ["example.com"], applications: [AppRule(name: "telegram.exe", action: "vpn")])
        let text = try RulesFile.export(routing)
        XCTAssertEqual(try RulesFile.import(text), routing)
        // A file written by the Windows client (PascalCase keys, nulls) and by the former product name.
        let windows = "{\"Format\":\"netlane-rules\",\"Version\":1,\"Routing\":{\"Mode\":\"general\",\"Destinations\":[\"a.com\"],\"Applications\":[{\"Executable\":\"C:\\\\Apps\\\\a.exe\",\"Name\":null,\"Action\":\"direct\"}]}}"
        XCTAssertEqual(try RulesFile.import(windows).applications.first?.executable, "C:\\Apps\\a.exe")
        XCTAssertEqual(try RulesFile.import("\u{FEFF}{\"format\":\"wintrusttunnel-rules\",\"version\":1,\"routing\":{\"mode\":\"general\",\"destinations\":[]}}").mode, "general")
        for bad in ["{\"format\":\"other\"}", "{\"format\":\"netlane-rules\",\"version\":2,\"routing\":{}}", "{\"format\":\"netlane-rules\",\"version\":1}", "", "["] {
            XCTAssertThrowsError(try RulesFile.import(bad), bad)
        }
    }
}

final class DnsTests: XCTestCase {
    func testNormalize() throws {
        let cases = ["1.1.1.1": "1.1.1.1", " 8.8.8.8 ": "8.8.8.8", "9.9.9.9:53": "9.9.9.9:53", "tls://Dns.Example": "tls://dns.example", "tls://dns.example:853": "tls://dns.example:853",
                     "https://dns.example/dns-query": "https://dns.example/dns-query", "https://DNS.example": "https://dns.example/", "https://dns.example:443/dns-query": "https://dns.example/dns-query",
                     "quic://dns.example": "quic://dns.example", "2606:4700:4700::1111": "2606:4700:4700::1111", "[2606:4700:4700::1111]:53": "[2606:4700:4700::1111]:53", "tcp://1.1.1.1:53": "tcp://1.1.1.1:53"]
        for (input, expected) in cases { XCTAssertEqual(try DnsSettings.normalizeServer(input), expected, input) }
        for bad in ["", "dns.example", "dns.example:53", "1.1.1.1:", "1.1.1.1:0", "1.1.1.1:99999", "ftp://dns.example", "tls://dns.example/path", "https://user@dns.example/", "192.168.1.1", "10.0.0.1:53", "127.0.0.1",
                    "0.0.0.0", "255.255.255.255", "tls://192.168.0.1", "tls://", "a b", "::1", "fe80::1", "fd00::1", "100.64.0.1", "1.1.1.1#x", "tls://1.2.3", "01.1.1.1"] {
            XCTAssertThrowsError(try DnsSettings.normalizeServer(bad), bad)
        }
    }
    func testLists() throws {
        XCTAssertEqual(try DnsSettings.parse("1.1.1.1\n\n  8.8.8.8\r\n"), ["1.1.1.1", "8.8.8.8"])
        XCTAssertThrowsError(try DnsSettings.normalize(["1.1.1.1", "1.1.1.1"]))
        XCTAssertThrowsError(try DnsSettings.normalize((1...9).map { "1.1.1.\($0)" }))
        var dropped: [String] = []
        XCTAssertEqual(DnsSettings.sanitize(["1.1.1.1", "192.168.1.1", "1.1.1.1", "nonsense"], dropped: &dropped), ["1.1.1.1"])
        XCTAssertEqual(dropped, ["192.168.1.1", "1.1.1.1", "nonsense"])
    }
}

final class StateTests: XCTestCase {
    func server(_ host: String = "vpn.example.com") throws -> Server { Server.from(try Profile.import(fixture.replacingOccurrences(of: "vpn.example.com", with: host))) }

    func testFreshState() throws {
        var state = ClientState()
        XCTAssertNoThrow(try state.validate())
        XCTAssertEqual(state.ruleSets.count, 1); XCTAssertTrue(state.ruleSets[0].builtin); XCTAssertEqual(state.selectedRuleSet.name, "Весь трафик")
        XCTAssertNil(state.selectedServer); XCTAssertTrue(state.killSwitch); XCTAssertTrue(state.keepInMenuBar)
        XCTAssertThrowsError(try state.sessionProfile())
    }
    func testServersAndRoundTrip() throws {
        var state = ClientState()
        let x = try state.addServer(try server(), .addCopy), y = try state.addServer(try server("ams.example.com"), .addCopy)
        XCTAssertEqual(state.selectedServerId, y.id)
        state.openAtLogin = true; state.dnsServers = ["1.1.1.1"]
        let again = try ClientState.decoded(try state.encoded())
        XCTAssertEqual(again, state); XCTAssertEqual(again.selectedServer?.hostname, "ams.example.com")
        // The same host and user again: update in place, or a copy when asked.
        var changed = try server("AMS.example.com"); changed.password = "another-password-1"
        XCTAssertEqual(state.findDuplicate(changed)?.id, y.id)
        try state.addServer(changed, .update)
        XCTAssertEqual(state.servers.count, 2); XCTAssertEqual(state.servers[1].password, "another-password-1")
        try state.addServer(changed, .addCopy)
        XCTAssertEqual(state.servers.count, 3)
        try state.removeServer(state.selectedServerId!); try state.removeServer(y.id)
        XCTAssertEqual(state.selectedServerId, x.id)
        try state.removeServer(x.id)
        XCTAssertNil(state.selectedServerId)
        XCTAssertThrowsError(try ClientState.decoded(Data("{}".utf8)))
    }
    func testRuleSets() throws {
        var state = ClientState()
        try state.addServer(try server(), .addCopy)
        let mine = try state.addRuleSet("Мои правила", Routing(mode: "selective", destinations: ["example.com"]))
        XCTAssertThrowsError(try state.addRuleSet("мои правила"))
        XCTAssertEqual(state.freeRuleSetName("Мои правила"), "Мои правила 2")
        XCTAssertThrowsError(try state.updateRuleSet(state.builtinRuleSet.id, Routing()))
        XCTAssertThrowsError(try state.removeRuleSet(state.builtinRuleSet.id))
        try state.selectRuleSet(mine.id)
        state.dnsServers = ["9.9.9.9"]; state.killSwitch = false; state.antiDpi = true
        let profile = try state.sessionProfile()
        XCTAssertEqual(profile.routing.mode, "selective"); XCTAssertEqual(profile.dnsServers, ["9.9.9.9"]); XCTAssertFalse(profile.killSwitch); XCTAssertTrue(profile.antiDpi)
        try state.renameRuleSet(mine.id, "Офис")
        XCTAssertEqual(state.selectedRuleSet.name, "Офис")
        try state.removeRuleSet(mine.id)
        XCTAssertTrue(state.selectedRuleSet.builtin)
    }
    func testTransportChoice() throws {
        var s = try server()
        XCTAssertEqual(s.effectiveTransport, "http3")
        s.chosenTransport = "http2"; XCTAssertEqual(s.effectiveTransport, "http2")
        s.chosenTransport = "auto"; XCTAssertEqual(s.effectiveTransport, "http3"); XCTAssertTrue(s.isAuto)
        s.autoTransport = "http2"; s.autoFallbackAt = Date(); XCTAssertEqual(s.toProfile().transport, "http2")
        // A fallback holds for six hours; an old one, or one without a time, tries HTTP/3 again.
        let now = Date()
        XCTAssertEqual(s.effectiveTransport(at: now.addingTimeInterval(5 * 3600)), "http2")
        XCTAssertEqual(s.effectiveTransport(at: now.addingTimeInterval(7 * 3600)), "http3")
        s.autoFallbackAt = nil; XCTAssertEqual(s.effectiveTransport, "http3")
        s.autoTransport = "http3"; s.autoFallbackAt = now; XCTAssertEqual(s.effectiveTransport, "http3")
        s.autoTransport = "http2"; s.autoFallbackAt = now
        let decoded = try JSONDecoder().decode(Server.self, from: try JSONEncoder().encode(s))
        XCTAssertEqual(decoded.effectiveTransport(at: now), "http2", "the fallback time survives a save")
        s.chosenTransport = "http3"; XCTAssertEqual(s.effectiveTransport(at: now), "http3", "a fixed choice ignores the fallback")
        s.chosenTransport = "weird"; try s.validate(); XCTAssertNil(s.chosenTransport)
    }
}

final class SubscriptionTests: XCTestCase {
    let ams = link(host: "ams.example.com", password: "password-12345", transport: 1)
    let fra = link(host: "fra.example.com", password: "password-12345", transport: 1)
    let url = "https://ams.example.com/abcdefghijklmnopqrstuvwxyz/sub/token_1"

    func testUrl() {
        XCTAssertTrue(Subscription.looksLikeUrl(url)); XCTAssertTrue(Subscription.looksLikeUrl("  " + url + "\n"))
        for bad in ["http://a.example/sub/x", "https://a.example/sub/", "https://a.example/other/x", "https://u:p@a.example/sub/x", "tt://?abc", "", "https://a.example/sub/x y"] { XCTAssertFalse(Subscription.looksLikeUrl(bad), bad) }
    }
    func testParse() throws {
        let parsed = try SubscriptionFeed.parse(feed([["main", "🇳🇱 Амстердам", "", ams], ["two", "Франкфурт", "DE", fra]]))
        XCTAssertEqual(parsed.name, "🇳🇱 Амстердам"); XCTAssertEqual(parsed.updateHours, 6)
        XCTAssertEqual(parsed.servers.map(\.name), ["Амстердам", "Франкфурт"]); XCTAssertEqual(parsed.servers.map(\.country), ["NL", "DE"])
        XCTAssertEqual(parsed.servers[0].remoteId, "main"); XCTAssertEqual(parsed.servers[0].transport, "http2")
        let plain = feed([["main", "A", "", ams]])
        for bad in [plain.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"), plain.replacingOccurrences(of: "\"version\":1", with: "\"version\":true"), "not json", "{\"version\":1}",
                    feed([["main", "A", "", ams], ["main", "B", "", fra]]), feed([["bad id", "A", "", ams]]), feed([["main", "A", "", "https://x"]]), feed([["main", "A", "", link(skip: true)]])] {
            XCTAssertThrowsError(try SubscriptionFeed.parse(bad), bad)
        }
    }
    func testMergeAndOrphans() throws {
        var state = ClientState()
        let sub = try state.addSubscription(url)
        XCTAssertEqual(try state.addSubscription(" " + url).id, sub.id)
        var result = try state.applyFeed(sub.id, try SubscriptionFeed.parse(feed([["main", "Амстердам", "NL", ams], ["two", "Франкфурт", "DE", fra]])), connectedServerId: nil)
        XCTAssertEqual(result.added, 2); XCTAssertEqual(state.servers.count, 2); XCTAssertEqual(state.selectedServer?.name, "Амстердам")
        XCTAssertEqual(state.subscriptions[0].displayName, "Амстердам"); XCTAssertNotNil(state.subscriptions[0].updatedDate); XCTAssertFalse(state.subscriptions[0].isDue(now: Date()))
        XCTAssertTrue(state.subscriptions[0].isDue(now: Date().addingTimeInterval(7 * 3600)))
        // The user's transport choice survives a refresh; a changed password restarts the connected server.
        let connected = state.servers[0].id
        try state.updateServer(connected) { $0.chosenTransport = "http3" }
        let newPassword = link(host: "ams.example.com", password: "password-67890", transport: 1)
        result = try state.applyFeed(sub.id, try SubscriptionFeed.parse(feed([["main", "Амстердам", "NL", newPassword], ["two", "Франкфурт", "DE", fra]])), connectedServerId: connected)
        XCTAssertEqual(result, FeedResult(added: 0, updated: 1, removed: 0, currentChanged: true, settingsChanged: false))
        XCTAssertEqual(state.servers[0].chosenTransport, "http3"); XCTAssertEqual(state.servers[0].password, "password-67890")
        // The connected server leaves the feed: kept as an orphan until the session ends.
        result = try state.applyFeed(sub.id, try SubscriptionFeed.parse(feed([["two", "Франкфурт", "DE", fra]])), connectedServerId: connected)
        XCTAssertEqual(result.removed, 1); XCTAssertTrue(state.servers.first { $0.id == connected }!.orphaned)
        state.dropOrphans()
        XCTAssertEqual(state.servers.map(\.name), ["Франкфурт"]); XCTAssertEqual(state.selectedServer?.name, "Франкфурт")
        try state.removeSubscription(sub.id, connectedServerId: nil)
        XCTAssertTrue(state.servers.isEmpty); XCTAssertNil(state.selectedServerId)
    }
    func testSharedSettings() throws {
        let plain = feed([["main", "Main", "NL", ams]])
        let extra = #"{"version":1,"revision":1,"dns_servers":["1.1.1.1"],"rule_sets":[{"id":"work","name":"Рабочие","routing":{"Mode":"selective","Destinations":["example.com"],"Applications":[{"Name":"telegram.exe","Action":"vpn"}]}}]}"#
        let parsed = try SubscriptionFeed.parse(with(plain, "client_settings", extra))
        var state = ClientState()
        state.dnsServers = ["8.8.8.8"]
        try state.addRuleSet("Рабочие")
        let manual = try state.addServer(Server.from(try Profile.import(fixture)), .addCopy)
        let sub = try state.addSubscription(url)
        let result = try state.applyFeed(sub.id, parsed, connectedServerId: nil)
        XCTAssertTrue(result.settingsChanged)
        // A managed set may share its name with a personal one; it is offered only with its own servers.
        XCTAssertEqual(state.ruleSets.filter { $0.name == "Рабочие" }.count, 2)
        XCTAssertEqual(state.availableRuleSets.count, 2)
        let managed = state.ruleSets.first { $0.managed }!
        try state.selectServer(state.servers.first { $0.subscriptionId == sub.id }!.id)
        XCTAssertEqual(state.availableRuleSets.count, 3)
        try state.selectRuleSet(managed.id)
        XCTAssertEqual(try state.sessionProfile().dnsServers, ["1.1.1.1"]); XCTAssertTrue(state.effectiveDns(for: state.selectedServer).managed)
        XCTAssertThrowsError(try state.updateRuleSet(managed.id, Routing()))
        try state.selectServer(manual.id)
        XCTAssertTrue(state.selectedRuleSet.builtin, "a managed set is not kept for a server of another source")
        XCTAssertEqual(try state.sessionProfile().dnsServers, ["8.8.8.8"])
        XCTAssertFalse(try state.applyFeed(sub.id, parsed, connectedServerId: nil).settingsChanged)
        try state.removeSubscription(sub.id, connectedServerId: nil)
        XCTAssertFalse(state.ruleSets.contains { $0.managed })
        for bad in [#"{"version":2,"revision":1,"rule_sets":[]}"#, #"{"version":1,"revision":-1,"rule_sets":[]}"#, #"{"version":1,"revision":1,"rule_sets":[],"dns_servers":["192.168.1.1"]}"#,
                    #"{"version":1,"revision":1,"rule_sets":[{"id":"a","name":"A"}]}"#, #"{"version":1,"revision":1,"rule_sets":[{"id":"a","name":"A","routing":{"Mode":"x"}}]}"#] {
            XCTAssertThrowsError(try SubscriptionFeed.parse(with(plain, "client_settings", bad)), bad)
        }
    }
    func testAccount() throws {
        let plain = feed([["main", "Main", "NL", ams]])
        let utc = TimeZone(identifier: "UTC")!
        let now = Account.parseDate("2026-11-05T10:00:00Z")!
        let parsed = try SubscriptionFeed.parse(with(plain, "account", #"{"status":"active","expires_at":"2026-11-17T00:00:00Z","quota_bytes":53687091200,"quota_used_bytes":13314398617,"quota_month":"2026-11"}"#))
        XCTAssertEqual(parsed.accountStatus, "active"); XCTAssertEqual(parsed.quotaBytes, 50 << 30); XCTAssertEqual(parsed.quotaMonth, "2026-11")
        XCTAssertNil(try SubscriptionFeed.parse(plain).accountStatus)
        let odd = try SubscriptionFeed.parse(with(plain, "account", #"{"status":"vip","quota_bytes":5}"#))
        XCTAssertNil(odd.accountStatus); XCTAssertEqual(odd.quotaBytes, 0)
        let bad = try SubscriptionFeed.parse(with(plain, "account", #"{"status":"active","expires_at":"soon","quota_bytes":-5,"quota_used_bytes":"x","quota_month":"11/2026"}"#))
        XCTAssertEqual(bad.accountStatus, "active"); XCTAssertNil(bad.expiresAt); XCTAssertEqual(bad.quotaBytes, 0); XCTAssertNil(bad.quotaMonth)
        var state = ClientState()
        let id = try state.addSubscription(url).id
        try state.applyFeed(id, parsed, connectedServerId: nil)
        var sub = state.subscriptions[0]
        XCTAssertEqual(Account.summary(sub, now: now, zone: utc), "до 17.11 · 12,4/50 ГБ")
        XCTAssertEqual(Account.level(sub, now: now), .normal)
        XCTAssertEqual(Account.details(sub, zone: utc), "Доступ до 17.11.2026 00:00 · Трафик за ноябрь: 12,4 из 50 ГБ (25%)")
        sub.quotaUsedBytes = 300 << 20; XCTAssertEqual(Account.usage(sub, "/"), "300 МБ/50 ГБ"); sub.quotaUsedBytes = 13314398617
        XCTAssertEqual(Account.level(sub, now: Account.parseDate("2026-11-15T00:00:00Z")!), .warning)
        XCTAssertNotNil(Account.warning(sub, now: Account.parseDate("2026-11-15T00:00:00Z")!, zone: utc))
        sub.quotaUsedBytes = 46 << 30; XCTAssertEqual(Account.level(sub, now: now), .warning)
        XCTAssertEqual(Account.size(512 << 20), "512 МБ"); XCTAssertEqual(Account.size(3 << 30), "3 ГБ"); XCTAssertEqual(Account.size(25 << 30), "25 ГБ")
        // Access ended: no servers, the reason instead.
        try state.applyFeed(id, try SubscriptionFeed.parse(#"{"version":1,"servers":[],"account":{"status":"expired","expires_at":"2026-11-03T10:00:00Z"}}"#), connectedServerId: nil)
        XCTAssertTrue(state.servers.isEmpty); XCTAssertTrue(Account.blocked(state.subscriptions[0]))
        XCTAssertEqual(Account.summary(state.subscriptions[0], now: now, zone: utc), "доступ истёк 03.11.2026")
        XCTAssertEqual(Account.level(state.subscriptions[0], now: now), .danger)
        XCTAssertNotNil(Account.parseDate("2026-11-17T03:00:00.1234567Z")); XCTAssertNotNil(Account.parseDate("2026-11-17T03:00:00+03:00")); XCTAssertNil(Account.parseDate("1999-01-01T00:00:00Z"))
    }
}

final class SessionTests: XCTestCase {
    func testFormats() throws {
        XCTAssertEqual(SessionStats.duration(42 * 60 + 17), "00:42:17"); XCTAssertEqual(SessionStats.duration(100 * 3600 + 5), "100:00:05"); XCTAssertEqual(SessionStats.duration(-5), "00:00:00")
        XCTAssertEqual(SessionStats.bytes(0), "0 Б"); XCTAssertEqual(SessionStats.bytes(1023), "1023 Б"); XCTAssertEqual(SessionStats.bytes(1024), "1,0 КБ")
        XCTAssertEqual(SessionStats.bytes(1024 * 1024 - 1), "1,0 МБ"); XCTAssertEqual(SessionStats.bytes(1932735283), "1,8 ГБ")
        // Station.bin: palette BGRA -> RGBA, 320 gzip frames to raw DEFLATE, optional gzip fields skipped.
        let plain = Data(hex: "1f8b08000000000000ffedc13101000000c2a0f54fed610da0000000000000000000000000000000000000000000000000000000000000006e7128d15b007d0000")
        let named = Data(hex: "1f8b08080000000000ff6672616d652e62696e00edc13101000000c2a0f54fed610da0000000000000000000000000000000000000000000000000000000000000006e7128d15b007d0000")
        var station = Data((0..<256).flatMap { [UInt8($0), 1, 2, 255] })
        for i in 0..<StationAtlas.frameCount {
            let member = i == 7 ? named : plain
            withUnsafeBytes(of: UInt32(member.count).littleEndian) { station.append(contentsOf: $0) }
            station.append(member)
        }
        let atlas = try StationAtlas(station)
        XCTAssertEqual(atlas.frames.count, 320); XCTAssertEqual(Array(atlas.palette[20..<24]), [2, 1, 5, 255])
        XCTAssertEqual(atlas.frames[0].count, plain.count - 18); XCTAssertEqual(atlas.frames[7], atlas.frames[0])
        XCTAssertThrowsError(try StationAtlas(station.prefix(5000)))
        XCTAssertEqual(StationAtlas.frame(at: 0), 0); XCTAssertEqual(StationAtlas.frame(at: 12.84), 1)
        XCTAssertEqual(StationAtlas.placement(width: 670, height: 100), StationAtlas.Placement(scale: 2, columns: 335, rows: 50, sourceX: 32, sourceY: 30))
        XCTAssertEqual(StationAtlas.placement(width: 1005, height: 150)?.scale, 3)
        XCTAssertEqual(SessionStats.bitRate(4_800_000), "38,4 Мбит/с"); XCTAssertEqual(SessionStats.bitRate(512), "4 Кбит/с")
        XCTAssertEqual(SessionStats.bitRate(0), "0 Кбит/с"); XCTAssertEqual(SessionStats.bitRate(124_990), "1,0 Мбит/с")
        XCTAssertTrue(SessionStats.attemptIsPlainSuccess("HTTP/3 · подключено"))
        XCTAssertFalse(SessionStats.attemptIsPlainSuccess("HTTP/3 не подключился → HTTP/2 · подключено"))
        XCTAssertFalse(SessionStats.attemptIsPlainSuccess("HTTP/3 · соединение не установлено"))
        XCTAssertEqual(SessionStats.shortAttempt("HTTP/3 не подключился → HTTP/2 · подключено"), "HTTP/3 → HTTP/2 · подключено")
        XCTAssertEqual(SessionStats.ago(30), "только что"); XCTAssertEqual(SessionStats.ago(125), "2 мин назад")
    }
    func testTrafficMeter() {
        var meter = TrafficMeter()
        meter.start(received: 1000, sent: 100)
        meter.update(received: 3000, sent: 200, time: 10)
        XCTAssertEqual(meter.down, 2000); XCTAssertEqual(meter.up, 100)
        meter.update(received: 5000, sent: 400, time: 11)
        XCTAssertEqual(meter.downRate, 2000); XCTAssertEqual(meter.upRate, 200)
        meter.update(received: 5100, sent: 400, time: 11.1)
        XCTAssertEqual(meter.downRate, 2000, "a reading right after the previous one keeps the rate")
        // The tunnel interface was recreated: counters restart, the session total keeps growing.
        meter.update(received: 500, sent: 50, time: 13)
        XCTAssertEqual(meter.down, 4600); XCTAssertEqual(meter.up, 350)
    }
    func testPublicIp() throws {
        let ip = try PublicIp.parse("fl=1\nh=www.cloudflare.com\nip=185.12.3.4\nts=1\nloc=nl\n")
        XCTAssertEqual(ip.text, "185.12.3.4 · Нидерланды")
        XCTAssertEqual(try PublicIp.parse("ip=2a00:1450::1\nloc=XX").text, "2a00:1450::1")
        XCTAssertThrowsError(try PublicIp.parse("loc=NL")); XCTAssertThrowsError(try PublicIp.parse("ip=<html>"))
    }
    func testEngineLines() {
        XCTAssertEqual(EngineEvent.classify("05.11.2026 10:00:00.123456 INFO  [1] Successfully connected to endpoint"), .connected)
        XCTAssertEqual(EngineEvent.classify("05.11.2026 10:00:00.123456 INFO  [1] Waiting recovery: to next=3000ms error=x"), .reconnecting(seconds: 3))
        XCTAssertEqual(EngineEvent.classify("05.11.2026 10:00:00.123456 ERROR [1] Failed to connect"), .failure)
        XCTAssertNil(EngineEvent.classify("05.11.2026 10:00:00.123456 WARN  [1] Failed to send DNS directly"))
        XCTAssertEqual(EngineEvent.classify("Error: cannot open config"), .failure)
        // Engine 1.3.0 on a refused user (disabled, expired, quota, removed or wrong password), both transports.
        XCTAssertTrue(EngineEvent.isAccessDenied("20.11.2026 19:45:35.285191 ERROR [34512] TRUSTTUNNEL_CLIENT_APP operator (): Error: 5 Authorization Required"))
        XCTAssertFalse(EngineEvent.isAccessDenied("20.11.2026 19:45:35.285151 INFO  [34512] UPSTREAM_MUX child_upstream_handler: [3] Error on upstream id=0 is fatal, closing all upstreams: (5) Authorization Required"))
        XCTAssertFalse(EngineEvent.isAccessDenied("05.11.2026 10:00:00.123456 ERROR [1] Failed to connect"))
        XCTAssertEqual(EngineEvent.classify("20.11.2026 19:45:35.285191 ERROR [34512] TRUSTTUNNEL_CLIENT_APP operator (): Error: 5 Authorization Required"), .failure)
        XCTAssertTrue(EngineEvent.accessDeniedText.contains("администратор"))
        XCTAssertNil(EngineEvent.classify("05.11.2026 10:00:00.123456 INFO  [1] Listening"))
    }
    func testFlagsAndVersions() {
        XCTAssertEqual(ServerName.flag("NL"), "🇳🇱"); XCTAssertNil(ServerName.flag("nl")); XCTAssertNil(ServerName.flag(nil))
        XCTAssertEqual(ServerName.split("  🇩🇪  Франкфурт ").country, "DE"); XCTAssertNil(ServerName.split("🇩🇪").name); XCTAssertNil(ServerName.split("Токио").country)
        XCTAssertTrue(AppVersion("0.10.0")! > AppVersion("0.9.9")!); XCTAssertEqual(AppVersion("1.0"), AppVersion("1.0.0"))
        for bad in ["1", "1.x", "1..2", "v1.2", "1.2.3.4.5", ""] { XCTAssertNil(AppVersion(bad), bad) }
    }
}

final class UpdateTests: XCTestCase {
    let sha = String(repeating: "ab", count: 32)
    func testNotes() {
        XCTAssertEqual(UpdateFeed.releaseNotes("Новое:\n\n- Первое `x`.\r\n- **Второе**.\n\nПроверка происхождения"), "Первое x. Второе.")
        XCTAssertNil(UpdateFeed.releaseNotes("## заголовок\nтекст")); XCTAssertNil(UpdateFeed.releaseNotes(nil))
        XCTAssertEqual(UpdateFeed.releaseUrl, "https://api.github.com/repos/divezh/netlane-macos/releases/latest")
        let m = UpdateManifest(version: "0.7.5", url: "https://github.com/x.zip", sha256: sha, notes: nil, mirror: nil)
        XCTAssertTrue(m.isNewer(than: "0.7.4")); XCTAssertFalse(m.isNewer(than: "0.7.5")); XCTAssertFalse(m.isNewer(than: "0.10.0"))
    }
    func testRelease() throws {
        let unsigned = "{\"tag_name\":\"v0.8.0\",\"draft\":false,\"prerelease\":false,\"body\":\"- Быстрее.\",\"assets\":[{\"name\":\"other.zip\"},{\"name\":\"Netlane-macos.zip\",\"browser_download_url\":\"https://github.com/d/n/releases/download/v0.8.0/Netlane-macos.zip\",\"digest\":\"sha256:\(sha)\"}]}"
        // A release without the owner's signature is not offered.
        XCTAssertThrowsError(try UpdateFeed.parseRelease(unsigned))
        let release = "{\"tag_name\":\"v0.8.0\",\"draft\":false,\"prerelease\":false,\"body\":\"- Быстрее.\",\"assets\":[{\"name\":\"Netlane-macos.zip.sig\",\"browser_download_url\":\"https://github.com/d/n/releases/download/v0.8.0/Netlane-macos.zip.sig\"},{\"name\":\"other.zip\"},{\"name\":\"Netlane-macos.zip\",\"browser_download_url\":\"https://github.com/d/n/releases/download/v0.8.0/Netlane-macos.zip\",\"digest\":\"sha256:\(sha)\"}]}"
        let m = try UpdateFeed.parseRelease(release)
        XCTAssertEqual(m.version, "0.8.0"); XCTAssertEqual(m.sha256, sha); XCTAssertEqual(m.notes, "Быстрее.")
        XCTAssertEqual(m.signatureUrl, "https://github.com/d/n/releases/download/v0.8.0/Netlane-macos.zip.sig")
        XCTAssertThrowsError(try UpdateFeed.parseRelease(release.replacingOccurrences(of: "\"prerelease\":false", with: "\"prerelease\":true")))
        XCTAssertThrowsError(try UpdateFeed.parseRelease(release.replacingOccurrences(of: "Netlane-macos.zip\",\"browser", with: "X.zip\",\"browser")))
        XCTAssertThrowsError(try UpdateFeed.parseRelease(release.replacingOccurrences(of: "sha256:", with: "md5:")))
    }
}

final class UpdatePolicyTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_798_000_000)
    private func may(_ version: String, age: Double, confirmed: Double, attempted: String? = nil) -> Bool {
        UpdatePolicy.mayInstall(StagedUpdate(version: version, published: now.addingTimeInterval(-age * 3600), confirmed: now.addingTimeInterval(-confirmed * 3600)),
                                current: "0.9.29", attempted: attempted, now: now)
    }
    func testWhenAnUpdateInstallsItself() {
        XCTAssertTrue(may("0.9.30", age: 25, confirmed: 1)); XCTAssertTrue(may("0.10.0", age: 24, confirmed: 24, attempted: "0.9.30"))
        XCTAssertFalse(may("0.9.30", age: 23, confirmed: 1), "younger than a day")
        XCTAssertFalse(may("0.9.30", age: 48, confirmed: 25), "GitHub has not confirmed it for a day")
        XCTAssertFalse(may("0.9.30", age: 48, confirmed: 1, attempted: "0.9.30"), "one try per version")
        XCTAssertFalse(may("0.9.29", age: 48, confirmed: 1)); XCTAssertFalse(may("0.9.28", age: 48, confirmed: 1))
        XCTAssertFalse(UpdatePolicy.mayInstall(nil, current: "0.9.29", attempted: nil, now: now))
        XCTAssertTrue(UpdatePolicy.isSame("0.9.30", "0.9.30")); XCTAssertFalse(UpdatePolicy.isSame(nil, "0.9.30")); XCTAssertFalse(UpdatePolicy.isSame("0.9.18", "0.9.30"))
    }
    func testPublished() throws {
        let sha = String(repeating: "ab", count: 32)
        let release = "{\"tag_name\":\"v0.9.30\",\"published_at\":\"2026-12-21T20:22:00Z\",\"assets\":[{\"name\":\"Netlane-macos.zip.sig\",\"browser_download_url\":\"https://github.com/a.sig\"},{\"name\":\"Netlane-macos.zip\",\"browser_download_url\":\"https://github.com/a.zip\",\"digest\":\"sha256:\(sha)\"}]}"
        XCTAssertEqual(try UpdateFeed.parseRelease(release).published, ISO8601DateFormatter().date(from: "2026-12-21T20:22:00Z"))
        XCTAssertNil(try UpdateFeed.parseRelease(release.replacingOccurrences(of: "published_at", with: "x")).published)
    }
    /// Settings written by 0.9.28 know nothing of the new fields and must stay readable.
    func testOldSettingsStayReadable() throws {
        var state = ClientState(); state.autoConnect = true; state.manualUpdates = nil; state.lastVersion = nil
        var stored = try JSONSerialization.jsonObject(with: state.encoded()) as! [String: Any]
        XCTAssertNil(stored["manualUpdates"]); XCTAssertNil(stored["lastVersion"])
        stored["skippedUpdateVersion"] = "0.9.27"
        var loaded = try ClientState.decoded(JSONSerialization.data(withJSONObject: stored))
        XCTAssertTrue(loaded.autoUpdate); XCTAssertTrue(loaded.autoConnect)
        loaded.autoUpdate = false; loaded.lastVersion = "0.9.29"
        let again = try ClientState.decoded(loaded.encoded())
        XCTAssertFalse(again.autoUpdate); XCTAssertEqual(again.lastVersion, "0.9.29")
    }
}

final class SignatureTests: XCTestCase {
    /// A message signed with the real release key by `openssl dgst -sha256 -sign`.
    let probe = Data("netlane signing check\n".utf8)
    let probeSignature = Data(base64Encoded: "MEUCIEJ+pSkbXE6GxT5tJL+qDIzjdrIpgm4T1bV7pHGCHBP6AiEAkj/oowSb6uMMXTUuZM3AgVp8dxPMDN/9Ce8imW6e/cA=")!
    func testOwnerSignature() throws {
        #if canImport(CryptoKit)
        XCTAssertTrue(ReleaseSignature.verify(probe, signature: probeSignature))
        #else
        throw XCTSkip("CryptoKit is macOS only")
        #endif
    }
    func testForgeriesFail() {
        XCTAssertFalse(ReleaseSignature.verify(Data("netlane signing check!\n".utf8), signature: probeSignature))
        var bent = probeSignature; bent[bent.count - 1] ^= 1
        XCTAssertFalse(ReleaseSignature.verify(probe, signature: bent))
        XCTAssertFalse(ReleaseSignature.verify(probe, signature: Data(repeating: 0x30, count: 200)))
        XCTAssertFalse(ReleaseSignature.verify(probe, signature: Data()))
    }
}

final class HelperProtocolTests: XCTestCase {
    func testRoundTrip() throws {
        var profile = try Profile.import(fixture)
        profile.routing = Routing(mode: "selective", destinations: ["example.com"])
        let messages: [HelperProtocol.Message] = [.hello(version: nil, engine: nil), .hello(version: "0.7.0", engine: "1.1.11"), .start(profile), .stop,
                                                 .event(.reconnecting, detail: "3"), .event(.stopped, detail: nil), .log("line \"quoted\" \\ end"), .tunnel("utun7"),
                                                 .upgrade(archive: "/Users/a/Library/Application Support/Netlane/updates/Netlane-macos-0.8.0.zip", signature: "/Users/a/x.sig"),
                                                 .event(.upgraded, detail: "0.8.0")]
        for message in messages {
            let line = HelperProtocol.encode(message)
            XCTAssertFalse(line.contains("\n"))
            XCTAssertEqual(HelperProtocol.decode(line), message, line)
        }
    }
    func testBadMessages() {
        for bad in ["", "STOP", "{}", "{\"type\":\"run\",\"command\":\"rm\"}", "{\"type\":\"start\"}", "{\"type\":\"start\",\"profile\":{\"hostname\":\"x\"}}",
                    "{\"type\":\"event\",\"value\":\"WHATEVER\"}", "{\"type\":\"tunnel\",\"name\":\"../etc\"}",
                    "{\"type\":\"upgrade\",\"archive\":\"relative.zip\",\"signature\":\"/x.sig\"}", "{\"type\":\"upgrade\",\"archive\":\"/x.zip\"}"] {
            XCTAssertNil(HelperProtocol.decode(bad), bad)
        }
        // A profile that fails the checks (TLS name with a path) never reaches the engine.
        var profile = try! Profile.import(fixture)
        profile.address = "vpn.example.com:443/x"
        XCTAssertNil(HelperProtocol.decode(HelperProtocol.encode(.start(profile))))
    }
}

/// Working beside L2TP, WireGuard, Tailscale or a sing-box TUN.
final class CoexistenceTests: XCTestCase {
    // `netstat -rn -f inet` with Wi-Fi, an L2TP office (ppp0), WireGuard as 0/1 + 128/1 (utun4)
    // and a scoped default of the same WireGuard.
    let netstat = """
    Routing tables

    Internet:
    Destination        Gateway            Flags               Netif Expire
    default            192.168.1.1        UGScg                 en0
    default            link#21            UCSIg               utun4
    0/1                link#21            UCS                 utun4
    10.20/15           ppp0               USc                  ppp0
    127                127.0.0.1          UCS                   lo0
    128.0/1            link#21            UCS                 utun4
    192.168.1          link#6             UCS                   en0      !
    198.51.100         ppp0               USc                  ppp0
    198.51.100.77      ppp0               UHR                  ppp0
    203.0.113.9        192.168.1.1        UGHS                  en0
    203.0.113.20       10.8.0.1           UGHS                utun4
    224.0.0/4          link#21            UmCSI               utun4
    """

    func testForeignTunnels() {
        XCTAssertTrue(["utun4", "ppp0", "ipsec0", "tun1", "wg0"].allSatisfy(Coexistence.isForeignTunnel))
        XCTAssertFalse(["en0", "lo0", "utun", "bridge100", "utunX", "awdl0"].contains(where: Coexistence.isForeignTunnel))
    }

    func testNetstatDestinations() {
        XCTAssertEqual(Coexistence.netstatNetwork("default", host: false)?.description, "0.0.0.0/0")
        XCTAssertEqual(Coexistence.netstatNetwork("10.20/15", host: false)?.description, "10.20.0.0/15")
        XCTAssertEqual(Coexistence.netstatNetwork("192.168.1", host: false)?.description, "192.168.1.0/24")
        XCTAssertEqual(Coexistence.netstatNetwork("127", host: false)?.description, "127.0.0.0/8")
        XCTAssertEqual(Coexistence.netstatNetwork("203.0.113.9", host: true)?.description, "203.0.113.9/32")
        for bad in ["fe80::%utun4", "link#21", "10..1", "300.1/8", "10.0.0.0/40", ""] { XCTAssertNil(Coexistence.netstatNetwork(bad, host: false), bad) }
    }

    func testRoutesOfOtherVpns() {
        let routes = Coexistence.foreignRoutes(netstat: netstat, interfaces: ["utun4", "ppp0"])
        XCTAssertEqual(routes, ["0.0.0.0/1", "10.20.0.0/15", "128.0.0.0/1", "198.51.100.0/24", "203.0.113.20/32"])
        XCTAssertEqual(Coexistence.excludedRoutes(routes), ["198.51.100.0/24", "203.0.113.20/32"],
                       "full-tunnel halves, private and reject routes stay with Netlane's rules")
        XCTAssertEqual(Coexistence.excludedRoutes((0..<200).map { "203.0.\($0).0/24" }).count, Coexistence.maxExcluded)
        let detected = Coexistence.detect(interfaceNames: ["en0", "lo0", "utun0", "utun1", "utun4", "ppp0"], netstat: { self.netstat })
        XCTAssertEqual(detected.names, ["ppp0", "utun4"], "system utuns without IPv4 routes are not other VPNs")
        XCTAssertEqual(detected.excluded, ["198.51.100.0/24", "203.0.113.20/32"])
        XCTAssertTrue(Coexistence.detect(interfaceNames: ["en0"], netstat: { XCTFail("no netstat without another VPN"); return nil }).names.isEmpty)
    }

    func testEngineConfigBesideOtherVpns() throws {
        var p = try Profile.import(fixture)
        p.bypassNetworks = ["203.0.113.5", "198.51.100.7/24"]
        try p.validate()
        XCTAssertEqual(p.bypassNetworks, ["203.0.113.5/32", "198.51.100.0/24"])
        let config = try p.engineConfig(foreignExcluded: ["198.51.100.0/24", "192.0.2.0/24"])
        XCTAssertTrue(config.contains("excluded_routes = [\"0.0.0.0/8\", \"10.0.0.0/8\", \"100.64.0.0/10\", \"169.254.0.0/16\", \"172.16.0.0/12\", \"192.168.0.0/16\", \"224.0.0.0/3\", \"198.51.100.0/24\", \"192.0.2.0/24\", \"203.0.113.5/32\"]\nbypass_routing = \"system\"\n"), config)
        XCTAssertFalse(try p.engineConfig(socksPort: 18080).contains("bypass_routing"))
        p.bypassNetworks = ["0.0.0.0/0"]
        XCTAssertThrowsError(try p.validate())
        // A profile from an older app has no bypassNetworks key at all.
        var old = try Profile.import(fixture); old.bypassNetworks = nil
        let json = String(decoding: try JSONEncoder().encode(old), as: UTF8.self)
        XCTAssertFalse(json.contains("bypassNetworks"))
        XCTAssertNoThrow(try JSONDecoder().decode(Profile.self, from: Data(json.utf8)))
    }

    func testBypassNetworksFromThePanel() throws {
        let plain = feed([["main", "Main", "NL", link(host: "ams.example.com", password: "password-12345")]])
        func settings(_ list: String) -> String { with(plain, "client_settings", #"{"version":1,"revision":2,"rule_sets":[],"bypass_networks":"# + list + "}") }
        let parsed = try SubscriptionFeed.parse(settings(#"["198.51.100.7/24","203.0.113.5"]"#))
        XCTAssertEqual(parsed.bypass, ["198.51.100.0/24", "203.0.113.5/32"])
        XCTAssertEqual(try SubscriptionFeed.parse(settings("null")).bypass, [])
        XCTAssertEqual(try SubscriptionFeed.parse(plain).bypass, [])
        for bad in [#"["0.0.0.0/0"]"#, #"["example.com"]"#, "[5]", #""198.51.100.0/24""#] {
            XCTAssertThrowsError(try SubscriptionFeed.parse(settings(bad)), bad)
        }
        var state = ClientState()
        let sub = try state.addSubscription("https://ams.example.com/abcdefghijklmnopqrstuvwxyz/sub/bypass")
        XCTAssertTrue(try state.applyFeed(sub.id, parsed, connectedServerId: nil).settingsChanged)
        XCTAssertFalse(try state.applyFeed(sub.id, parsed, connectedServerId: nil).settingsChanged)
        try state.selectServer(state.servers[0].id)
        XCTAssertEqual(try state.sessionProfile().bypassNetworks, ["198.51.100.0/24", "203.0.113.5/32"])
        XCTAssertTrue(try state.sessionProfile().engineConfig().contains("\"224.0.0.0/3\", \"198.51.100.0/24\", \"203.0.113.5/32\"]"))
    }
}

/// Panel server routes: sites and macOS programs through a chosen server of the subscription (patch 0006).
final class ServerRouteTests: XCTestCase {
    let servers = feed([["main", "Main", "NL", link(host: "203.0.113.10", password: "password-12345")], ["node-b", "Node B", "DE", link(host: "198.51.100.20", password: "password-67890")]])
    func settings(_ routes: String) -> String {
        with(servers, "client_settings", #"{"version":1,"revision":4,"rule_sets":[],"server_routes":"# + routes + "}")
    }
    let routes = #"[{"server":"node-b","destinations":["*.Video.Example","203.0.113.0/24"],"applications":["Telegram.exe"],"macos_applications":[" Telegram ","Google Chrome"]},{"server":"main","destinations":["bank.example"],"macos_applications":["Work"]},{"server":"main-win","applications":["Only.exe"]}]"#

    func connected(to remote: String) throws -> (ClientState, Profile) {
        var state = ClientState()
        let sub = try state.addSubscription("https://ams.example.com/abcdefghijklmnopqrstuvwxyz/sub/routes")
        try state.applyFeed(sub.id, try SubscriptionFeed.parse(settings(routes)), connectedServerId: nil)
        try state.selectServer(state.servers.first { $0.remoteId == remote }!.id)
        return (state, try state.sessionProfile())
    }

    func testFeed() throws {
        let parsed = try SubscriptionFeed.parse(settings(routes))
        XCTAssertEqual(parsed.routes.count, 2, "a route with Windows programs only is nothing for a Mac")
        XCTAssertEqual(parsed.routes[0].destinations, ["*.video.example", "203.0.113.0/24"])
        XCTAssertEqual(parsed.routes[0].macApplications, ["Telegram", "Google Chrome"])
        XCTAssertEqual(try SubscriptionFeed.parse(servers).routes, [])
        XCTAssertEqual(try SubscriptionFeed.parse(settings("null")).routes, [])
        for bad in [#"[{"server":"bad id","destinations":["a.example"]}]"#, #"[{"server":"node-b","destinations":["bad domain"]}]"#,
                    #"[{"server":"node-b","macos_applications":["/Applications/Telegram.app"]}]"#, #"[{"server":"node-b","macos_applications":["A","a"]}]"#,
                    #"[{"server":"node-b","destinations":["a.example"]},{"server":"node-b","destinations":["b.example"]}]"#, #"{"server":"node-b"}"#] {
            XCTAssertThrowsError(try SubscriptionFeed.parse(settings(bad)), bad)
        }
    }

    func testSessionOnMain() throws {
        let (state, profile) = try connected(to: "main")
        let routes = try XCTUnwrap(profile.routes)
        XCTAssertEqual(routes.vpnDestinations, ["bank.example"])
        XCTAssertEqual(routes.vpnApplications, ["Work"])
        XCTAssertEqual(routes.via.count, 1)
        XCTAssertEqual(routes.via[0].title, "Node B")
        XCTAssertEqual(routes.via[0].server.address, "198.51.100.20:443")
        XCTAssertEqual(routes.via[0].applications, ["Telegram", "Google Chrome"])
        let targets = state.viaTargets(state.selectedServer)
        XCTAssertEqual(targets.map(\.server.name), routes.via.map(\.title), "route marks name the servers in the order of the session's tunnels")
        XCTAssertEqual(targets.first?.route.macApplications, ["Telegram", "Google Chrome"])
        XCTAssertTrue(state.subscriptions[0].managedRoutes?.count == 2)

        XCTAssertThrowsError(try profile.engineConfig(), "the helper must prepare the proxies first")
        let proxy = ViaProxy(port: 20001)
        XCTAssertGreaterThanOrEqual(proxy.password.count, 24)
        XCTAssertNotEqual(proxy.password, ViaProxy(port: 20001).password)
        let main = try profile.engineConfig(viaProxies: [proxy], viaEndpoints: ["198.51.100.20"])
        XCTAssertTrue(main.contains("[[via]]\nsocks = \"127.0.0.1:20001\"\nusername = \"netlane\"\npassword = \"\(proxy.password)\"\ndestinations = [\"*.video.example\", \"203.0.113.0/24\"]\napplications = [\"Telegram\", \"Google Chrome\"]\n"), main)
        XCTAssertTrue(main.contains("\"198.51.100.20/32\"]"), "the route server stays out of the tunnel")
        XCTAssertTrue(main.contains("process_name = \"Work\"\naction = \"vpn\""), "own route programs go through the tunnel")
        XCTAssertTrue(main.contains("exclusions = []"), "general mode: own route sites stay in the tunnel")

        let second = try routes.via[0].engineConfig(proxy)
        XCTAssertTrue(second.contains("[listener.socks]\naddress = \"127.0.0.1:20001\"\nusername = \"netlane\"\npassword = "))
        XCTAssertTrue(second.contains("killswitch_enabled = false") && second.contains("addresses = [\"198.51.100.20:443\"]") && !second.contains("[listener.tun]"))
        XCTAssertTrue(Profile.mask(second).split(separator: "\n").filter { $0.hasPrefix("password") }.allSatisfy { $0 == "password = \"***\"" })

        // Through a SOCKS listener the engine cannot see programs: their part of the route is left out.
        let socks = try profile.engineConfig(socksPort: 18090, viaProxies: [proxy])
        XCTAssertTrue(socks.contains("[[via]]") && !socks.contains("applications = [\"Telegram\""))
    }

    func testSelectiveAndGeneralMerge() throws {
        var (_, profile) = try connected(to: "main")
        profile.routing = Routing(mode: "selective", destinations: ["news.example"])
        XCTAssertTrue(try profile.engineConfig(viaProxies: [ViaProxy(port: 20002)]).contains("exclusions = [\"news.example\", \"bank.example\"]"))
        profile.routing = Routing(mode: "general", destinations: ["bank.example", "local.example"], applications: [AppRule(name: "Work.exe", action: "direct")])
        let config = try profile.engineConfig(viaProxies: [ViaProxy(port: 20002)])
        XCTAssertTrue(config.contains("exclusions = [\"local.example\"]"))
        XCTAssertTrue(config.contains("process_name = \"Work\"\naction = \"vpn\"") && !config.contains("action = \"direct\""), "the panel route wins over the set")
    }

    func testOnNodeBAndAbsentServer() throws {
        let (_, profile) = try connected(to: "node-b")
        XCTAssertEqual(profile.routes?.vpnDestinations, ["*.video.example", "203.0.113.0/24"])
        XCTAssertEqual(profile.routes?.via.first?.server.address, "203.0.113.10:443")
        XCTAssertEqual(profile.routes?.via.first?.destinations, ["bank.example"])

        var state = ClientState()
        let sub = try state.addSubscription("https://ams.example.com/abcdefghijklmnopqrstuvwxyz/sub/routes")
        let onlyMain = feed([["main", "Main", "NL", link(host: "203.0.113.10", password: "password-12345")]])
        try state.applyFeed(sub.id, try SubscriptionFeed.parse(with(onlyMain, "client_settings", #"{"version":1,"revision":4,"rule_sets":[],"server_routes":"# + routes + "}")), connectedServerId: nil)
        try state.selectServer(state.servers[0].id)
        XCTAssertEqual(try state.sessionProfile().routes?.via.count, 0, "a route to an absent server is skipped")
    }

    func testRoutesReachTheHelper() throws {
        let (_, profile) = try connected(to: "main")
        let line = HelperProtocol.encode(.start(profile))
        guard case .start(let decoded)? = HelperProtocol.decode(line) else { return XCTFail("start must decode") }
        XCTAssertEqual(decoded.routes, profile.routes)
        // An older app sends no routes at all.
        var plain = profile; plain.routes = nil
        guard case .start(let older)? = HelperProtocol.decode(HelperProtocol.encode(.start(plain))) else { return XCTFail("old start must decode") }
        XCTAssertNil(older.routes)
        XCTAssertEqual(HelperProtocol.decode(HelperProtocol.encode(.event(.routeError, detail: "0"))), .event(.routeError, detail: "0"))
        // Ten routes of 256 sites fit in one request.
        var big = profile
        big.routes?.via = (0..<10).map { i in ViaRoute(name: "N\(i)", server: profile.routes!.via[0].server, destinations: (0..<256).map { "site\($0)-\(i).example-long-domain-name.com" }) }
        XCTAssertNotNil(HelperProtocol.decode(HelperProtocol.encode(.start(big))))
    }
}

final class RouteWatchTests: XCTestCase {
    final class Events: @unchecked Sendable {
        private let lock = NSLock(); private var list: [String] = []
        func add(_ e: String) { lock.lock(); list.append(e); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return list }
    }
    let recovery = "10.12.2026 23:45:00.128462 INFO  [1] TRUSTTUNNEL_CLIENT_APP operator (): Waiting recovery: to next=1000ms error=1 Health check has timed out"
    let connected = "10.12.2026 23:45:02.727863 INFO  [1] TRUSTTUNNEL_CLIENT_APP operator (): Successfully connected to endpoint"

    func testBlipAndOutage() {
        let events = Events()
        let watch = RouteWatch(index: 2, grace: 0.3) { event, detail in events.add(event.rawValue + ":" + detail) }
        watch.line(recovery); Thread.sleep(forTimeInterval: 0.1); watch.line(connected); Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(events.all, ["ROUTE_CONNECTED:2"], "a short blip raises no notice")
        watch.line(recovery); watch.line(recovery); Thread.sleep(forTimeInterval: 0.7)
        XCTAssertEqual(events.all, ["ROUTE_CONNECTED:2", "ROUTE_ERROR:2"], "a longer outage is reported once")
        watch.line("10.12.2026 23:46:05.000000 ERROR [1] TRUSTTUNNEL_CLIENT_APP connect: Error: 5 Authorization Required")
        XCTAssertEqual(events.all.last, "ROUTE_ERROR:2")
        watch.line(recovery); watch.stop(); Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(events.all.count, 3, "a stopped session reports nothing")
    }
}

final class HomeLookTests: XCTestCase {
    func testRouteMarksPingAndAccount() throws {
        XCTAssertEqual(RouteMark(sites: 2, programs: 1, state: .up).text, "маршрут · 2 адреса, 1 программа")
        XCTAssertEqual(RouteMark(sites: 141, programs: 0, state: .idle).text, "маршрут · 141 адрес")
        XCTAssertEqual(RouteMark(sites: 0, programs: 5, state: .idle).text, "маршрут · 5 программ")
        XCTAssertEqual(RouteMark(sites: 3, programs: 0, state: .down).text, "маршрут не работает")
        XCTAssertEqual(PingLevel.of(checked: false, milliseconds: nil), .plain)
        XCTAssertEqual(PingLevel.of(checked: true, milliseconds: 16), .plain)
        XCTAssertEqual(PingLevel.of(checked: true, milliseconds: 84), .caution)
        XCTAssertEqual(PingLevel.of(checked: true, milliseconds: 210), .warning)
        XCTAssertEqual(PingLevel.of(checked: true, milliseconds: nil), .danger)
        var open = Subscription(); open.accountStatus = "active"
        XCTAssertEqual(Account.summary(open, now: Date()), "без срока и лимита")
        XCTAssertNil(Account.summary(Subscription(), now: Date()), "an old panel says nothing")
        XCTAssertEqual(SessionStats.age(30), "только что"); XCTAssertEqual(SessionStats.age(360), "6 мин"); XCTAssertEqual(SessionStats.age(7300), "2 ч")
    }
}

final class FakeDnsTests: XCTestCase {
    func testRange() {
        XCTAssertTrue(FakeDns.isFake("198.18.2.113")); XCTAssertTrue(FakeDns.isFake("198.19.255.254"))
        XCTAssertFalse(FakeDns.isFake("198.17.0.1")); XCTAssertFalse(FakeDns.isFake("198.20.0.1")); XCTAssertFalse(FakeDns.isFake("5.23.53.99")); XCTAssertFalse(FakeDns.isFake("::1"))
    }

    func testPin() {
        let fake: (String) -> [String] = { _ in ["198.18.2.113"] }, real: (String) -> [String] = { _ in ["5.23.53.99"] }
        var p = Profile(); p.hostname = "trust.example.net"; p.address = "trust.example.net:443"
        XCTAssertEqual(FakeDns.pin(&p, system: fake, doh: real), .pinned("5.23.53.99"))
        XCTAssertEqual(p.address, "5.23.53.99:443"); XCTAssertEqual(p.hostname, "trust.example.net")
        p.address = "trust.example.net:443"
        XCTAssertEqual(FakeDns.pin(&p, system: real, doh: { _ in XCTFail("DoH must not be asked"); return [] }), .none)
        XCTAssertEqual(p.address, "trust.example.net:443")
        XCTAssertEqual(FakeDns.pin(&p, system: { _ in [] }, doh: real), .none)
        XCTAssertEqual(FakeDns.pin(&p, system: fake, doh: fake), .failed)
        XCTAssertEqual(p.address, "trust.example.net:443")
        p.address = "203.0.113.7:443"
        XCTAssertEqual(FakeDns.pin(&p, system: fake, doh: real), .none)
        p.address = "trust.example.net"
        XCTAssertEqual(FakeDns.pin(&p, system: fake, doh: real), .pinned("5.23.53.99"))
        XCTAssertEqual(p.address, "5.23.53.99")
    }

    func testParseAnswer() {
        let json = #"{"Status":0,"Answer":[{"name":"trust.example.net","type":5,"TTL":300,"data":"edge.example.net."},{"name":"edge.example.net","type":1,"TTL":300,"data":"5.23.53.99"},{"name":"edge.example.net","type":1,"TTL":300,"data":"5.23.53.99"}]}"#
        XCTAssertEqual(FakeDns.parseAnswer(Data(json.utf8)), ["5.23.53.99"])
        XCTAssertEqual(FakeDns.parseAnswer(Data(#"{"Status":3}"#.utf8)), [])
        XCTAssertEqual(FakeDns.parseAnswer(Data(#"{"Answer":[{"type":1,"data":"not-an-ip"}]}"#.utf8)), [])
        XCTAssertEqual(FakeDns.parseAnswer(Data()), [])
    }
}

final class FakeDnsLookupTests: XCTestCase {
    private func later(_ seconds: Double, _ work: @escaping @Sendable () -> Void) { DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: work) }

    func testRaceAndLimits() {
        var start = Date()
        XCTAssertEqual(FakeDns.first(["slow", "fast"], limit: 5, cancelled: { false }) { r, done in
            if r == "fast" { done(["5.23.53.99"]) } else { self.later(3) { done([]) } }
        }, ["5.23.53.99"])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        start = Date()
        XCTAssertEqual(FakeDns.first(["a", "b"], limit: 0.3, cancelled: { false }) { _, done in self.later(3) { done(["5.23.53.99"]) } }, [])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "one limit for the whole lookup")
        start = Date()
        XCTAssertEqual(FakeDns.first(["a"], limit: 5, cancelled: { Date().timeIntervalSince(start) > 0.2 }) { _, done in self.later(3) { done(["5.23.53.99"]) } }, [])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "a stop request ends the lookup")
        start = Date()
        XCTAssertEqual(FakeDns.first(["a", "b"], limit: 5, cancelled: { false }) { _, done in done([]) }, [])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "nobody waits when every resolver failed")
    }

    func testBlockedLookupIsTriedOnce() {
        var asked = 0
        let lookup = FakeDns.forSession { _ in asked += 1; return [] }
        XCTAssertEqual(lookup("a"), []); XCTAssertEqual(lookup("b"), []); XCTAssertEqual(asked, 1)
    }

    func testLogRotation() throws {
        let path = NSTemporaryDirectory() + "netlane-log-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: path); try? FileManager.default.removeItem(atPath: path + ".1") }
        LogFile.rotate(path, limit: 3)
        try "ab".write(toFile: path, atomically: true, encoding: .utf8); LogFile.rotate(path, limit: 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        for text in ["first", "second"] {
            try text.write(toFile: path, atomically: true, encoding: .utf8); LogFile.rotate(path, limit: 3)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
            XCTAssertEqual(try String(contentsOfFile: path + ".1", encoding: .utf8), text)
        }
    }
}

final class HintTests: XCTestCase {
    func testClassify() {
        XCTAssertEqual(Hints.classify("Сервер подписки не ответил за 15 секунд.", accessDenied: false), .subscription)
        XCTAssertEqual(Hints.classify("Сервер подписки недоступен: The request timed out.", accessDenied: false), .subscription)
        XCTAssertEqual(Hints.classify("HTTP/2 — соединение не установлено.", accessDenied: false), .connection)
        XCTAssertEqual(Hints.classify("Соединение прервано: движок остановился. Подробности — в «Журнале».", accessDenied: false), .connection)
        XCTAssertEqual(Hints.classify(nil, accessDenied: false), .connection)
        XCTAssertEqual(Hints.classify("HTTP/2 — соединение не установлено.", accessDenied: true), .accessDenied)
        XCTAssertEqual(Hints.classify("Помощник уже занят другой сессией VPN.", accessDenied: false), .other)
    }

    func testSilentSubscriptionMeansTheNetwork() {
        let silent = "Сервер подписки не ответил за 15 секунд."
        XCTAssertEqual(Hints.with(subscriptionError: silent, .connection), .unreachable)
        XCTAssertEqual(Hints.with(subscriptionError: nil, .connection), .connection)
        XCTAssertEqual(Hints.with(subscriptionError: "Подписка не найдена: ссылку перевыпустили в панели или она неверна.", .connection), .connection)
        XCTAssertEqual(Hints.with(subscriptionError: silent, .accessDenied), .accessDenied)
        XCTAssertFalse(Hints.offersTransport(.unreachable))
    }

    func testTips() {
        XCTAssertEqual(Hints.classify(FakeDns.failedText, accessDenied: false), .fakeDns)
        XCTAssertTrue(Hints.offersTransport(.connection)); XCTAssertFalse(Hints.offersTransport(.fakeDns))
        XCTAssertFalse(Hints.offersTransport(.subscription)); XCTAssertFalse(Hints.offersTransport(.accessDenied))
        XCTAssertFalse(Hints.tips(.subscription).contains { $0.contains("HTTP/") }, "A subscription error does not suggest a transport")
        for kind in FailureKind.allCases { XCTAssertFalse(Hints.tips(kind).isEmpty) }
    }
}

final class RouteNoticeTests: XCTestCase {
    func testNoteStaysForTheFirstDownRouteAndClears() {
        let names = ["Москва", "Польша"]
        XCTAssertNil(RouteNotice.note(names: names, down: []))
        XCTAssertEqual(RouteNotice.note(names: names, down: [1]), RouteNotice.text("Польша"))
        XCTAssertEqual(RouteNotice.note(names: names, down: [1, 0]), RouteNotice.text("Москва"))
        XCTAssertNil(RouteNotice.note(names: names, down: [5]))
        XCTAssertTrue(RouteNotice.text("Польша").contains("«Польша»"))
    }
}

extension Data {
    /// Test fixtures written as hex.
    init(hex: String) {
        var bytes: [UInt8] = [], digits = Array(hex)
        while digits.count >= 2 { bytes.append(UInt8(String(digits[0...1]), radix: 16)!); digits.removeFirst(2) }
        self.init(bytes)
    }
}
