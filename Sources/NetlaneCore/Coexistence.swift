import Foundation

/// Working beside another VPN (L2TP to an office, WireGuard, Tailscale, a sing-box TUN): their
/// networks stay out of the Netlane tunnel, and the engine sends direct traffic by the system routes
/// (engine/upstream/0004, 0005), so it reaches those VPNs instead of always leaving through Wi-Fi.
public enum Coexistence {
    public static let maxExcluded = 64
    public static let maxBypassNetworks = 64

    /// Interfaces other VPNs bring up. Netlane's own utun does not exist yet when this is asked.
    public static func isForeignTunnel(_ name: String) -> Bool {
        ["utun", "ppp", "ipsec", "tun", "tap", "wg"].contains { prefix in
            name.hasPrefix(prefix) && name.dropFirst(prefix.count).allSatisfy(\.isNumber) && name.count > prefix.count
        }
    }

    /// Networks from `netstat -rn -f inet` that one of `interfaces` routes: unscoped, not reject or
    /// blackhole. netstat shortens destinations: "10.20/15", "192.168.1" (a /24), "default".
    public static func foreignRoutes(netstat: String, interfaces: Set<String>) -> [String] {
        var routes: [String] = []
        for line in netstat.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard fields.count >= 4, interfaces.contains(fields[3]) else { continue }
            let flags = fields[2]
            if flags.contains("I") || flags.contains("R") || flags.contains("B") || !flags.contains("U") { continue }
            if let network = netstatNetwork(fields[0], host: flags.contains("H")) { routes.append(network.description) }
        }
        return routes
    }

    static func netstatNetwork(_ text: String, host: Bool) -> Cidr4? {
        if text == "default" { return Cidr4.parse("0.0.0.0/0") }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let first = parts.first else { return nil }
        let octets = first.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(octets.count), octets.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        let padded = (octets.map(String.init) + Array(repeating: "0", count: 4 - octets.count)).joined(separator: ".")
        if parts.count == 2 { return Cidr4.parse(padded + "/" + parts[1]) }
        return Cidr4.parse(padded + "/" + String(host ? 32 : octets.count * 8))
    }

    /// The other VPNs' networks worth excluding: /8 and longer (a shorter one is a full tunnel, and
    /// excluding it would leave Netlane nothing), outside what Netlane never takes, without overlaps.
    public static func excludedRoutes(_ routes: [String]) -> [String] {
        let base = Profile.excludedRoutes.compactMap(Cidr4.parse)
        var chosen: [Cidr4] = []
        for route in routes.compactMap(Cidr4.parse).sorted(by: { ($0.prefix, $0.first) < ($1.prefix, $1.first) }) {
            if route.prefix < 8 || route.first == 0xFFFF_FFFF || route.first >> 24 == 127 { continue }
            if base.contains(where: { $0.contains(route) }) || chosen.contains(where: { $0.contains(route) }) { continue }
            chosen.append(route)
        }
        return chosen.prefix(maxExcluded).sorted { $0.first < $1.first }.map(\.description)
    }

    /// The panel's «Сети мимо Netlane»: IPv4 of /8 and longer, in network form.
    public static func normalizeBypass(_ networks: [String]) throws -> [String] {
        var result: [String] = []
        for text in networks {
            guard let network = Cidr4.parse(text.trimmingCharacters(in: .whitespaces)), network.prefix >= 8 else {
                throw FormatError("Сеть мимо Netlane: IPv4-адрес или подсеть от /8 — " + text)
            }
            if !result.contains(network.description) { result.append(network.description) }
        }
        if result.count > maxBypassNetworks { throw FormatError("Не больше 64 сетей мимо Netlane.") }
        return result
    }

    /// Other VPNs up right now and the networks they route (the root helper asks before each session).
    public static func detect(interfaceNames: Set<String>, netstat: () -> String?) -> (names: [String], excluded: [String]) {
        let foreign = Set(interfaceNames.filter(isForeignTunnel))
        guard !foreign.isEmpty, let table = netstat() else { return (foreign.sorted(), []) }
        // macOS keeps utun interfaces of its own (iCloud Private Relay, Continuity and the like) with only IPv6
        // link-local addresses. A VPN beside Netlane is one that carries IPv4 routes; the others are not named.
        let active = foreign.filter { !foreignRoutes(netstat: table, interfaces: [$0]).isEmpty }
        return (active.sorted(), excludedRoutes(foreignRoutes(netstat: table, interfaces: active)))
    }
}

/// An IPv4 network: enough arithmetic to compare routes.
struct Cidr4: Equatable, CustomStringConvertible {
    var first: UInt32
    var prefix: Int
    var mask: UInt32 { prefix == 0 ? 0 : UInt32.max << UInt32(32 - prefix) }
    func contains(_ other: Cidr4) -> Bool { other.prefix >= prefix && other.first & mask == first }
    var description: String {
        "\(first >> 24).\(first >> 16 & 255).\(first >> 8 & 255).\(first & 255)/\(prefix)"
    }

    static func parse(_ text: String) -> Cidr4? {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var address: UInt32 = 0
        for octet in octets {
            guard !octet.isEmpty, octet.count <= 3, octet.allSatisfy(\.isNumber), let value = UInt32(octet), value <= 255,
                  octet.count == 1 || octet.first != "0" else { return nil }
            address = address << 8 | value
        }
        var prefix = 32
        if parts.count == 2 {
            guard let bits = Int(parts[1]), (0...32).contains(bits), parts[1].allSatisfy(\.isNumber) else { return nil }
            prefix = bits
        }
        var network = Cidr4(first: 0, prefix: prefix)
        network.first = address & network.mask
        return network
    }
}
