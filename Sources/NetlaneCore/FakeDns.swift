import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Clash/mihomo, sing-box, v2rayN, Hiddify and similar clients in fake-IP mode answer every DNS
/// query with an address from 198.18.0.0/15 and map it back to the name inside their own tunnel.
/// When the engine reaches its server past that tunnel, a fake address leads nowhere. The real
/// address is asked over DNS-over-HTTPS instead and the session dials it; the hostname stays in
/// the profile for the TLS name.
public enum FakeDns {
    public enum Outcome: Equatable, Sendable { case none, pinned(String), failed }

    /// By IP first: their names would be answered by the same fake DNS. The named ones still work
    /// through the other VPN's own tunnel, which maps its fake IPs back to the names.
    static let resolvers = [
        "https://1.1.1.1/dns-query?type=A&name=",
        "https://8.8.8.8/resolve?type=A&name=",
        "https://cloudflare-dns.com/dns-query?type=A&name=",
        "https://dns.google/resolve?type=A&name=",
    ]

    /// 198.18.0.0/15 (RFC 2544): no real host lives there.
    public static func isFake(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        return parts.count == 4 && parts[0] == 198 && parts[1] & 0xFE == 18
    }

    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) && UInt8($0) != nil }
    }

    /// When the system resolves the endpoint into fake IPs only, the profile's address becomes the
    /// real IP from DNS-over-HTTPS. `.none`: nothing to do (an IP, a real answer, no answer at all).
    public static func pin(_ profile: inout Profile, system: (String) -> [String], doh: (String) -> [String]) -> Outcome {
        let (host, port) = profile.endpoint
        if host.isEmpty || isIPv4(host) || host.contains(":") { return .none }
        let answered = system(host)
        if answered.isEmpty || !answered.allSatisfy(isFake) { return .none }
        guard let real = doh(host).first(where: { isIPv4($0) && !isFake($0) && !$0.hasPrefix("127.") && $0 != "0.0.0.0" }) else { return .failed }
        let hadPort = profile.address.hasSuffix(":\(port)")
        profile.address = hadPort ? "\(real):\(port)" : real
        return .pinned(real)
    }

    /// The A records of a JSON DNS answer (Cloudflare and Google share the format).
    public static func parseAnswer(_ data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answer = root["Answer"] as? [[String: Any]] else { return [] }
        var result: [String] = []
        for record in answer {
            guard (record["type"] as? NSNumber)?.intValue == 1, let value = record["data"] as? String, isIPv4(value), !result.contains(value) else { continue }
            result.append(value)
        }
        return result
    }

    /// The helper's log line when the real address stays unknown; the app shows `failedText` for it.
    public static let failedMark = "настоящий узнать не удалось"
    public static let failedText = "Другой VPN или прокси подменяет адреса (fake-IP 198.18.x.x), и настоящий адрес сервера узнать не удалось."

    public static let lookupLimit: TimeInterval = 5

    /// All resolvers are asked at once and the first address wins. The whole lookup ends within
    /// `lookupLimit`, whatever they do, or as soon as `cancelled` says so (the user disconnected).
    public static func overHttps(_ host: String, cancelled: () -> Bool = { false }, log: @escaping @Sendable (String) -> Void = { _ in }) -> [String] {
        guard let name = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ".-"))) else { return [] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = lookupLimit; configuration.timeoutIntervalForResource = lookupLimit
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return first(resolvers, limit: lookupLimit, cancelled: cancelled) { resolver, done in
            guard let url = URL(string: resolver + name) else { done([]); return }
            var request = URLRequest(url: url)
            request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            session.dataTask(with: request) { data, _, error in
                // The losers are cancelled once there is an answer: that is not a failure.
                if let error, (error as? URLError)?.code != .cancelled { log("dns: \(url.host ?? resolver): \(error.localizedDescription)") }
                done(data.map(parseAnswer) ?? [])
            }.resume()
        }
    }

    static func first(_ resolvers: [String], limit: TimeInterval, cancelled: () -> Bool, ask: (String, @escaping @Sendable ([String]) -> Void) -> Void) -> [String] {
        let race = Race(resolvers.count)
        for resolver in resolvers { ask(resolver) { race.finish($0) } }
        let deadline = Date().addingTimeInterval(limit)
        while !race.over, Date() < deadline, !cancelled() { race.wait(0.1) }
        return race.winner
    }

    /// The lookups of one session: when DNS-over-HTTPS gives nothing for one server it is blocked, and
    /// the session's other servers do not wait for it again.
    public static func forSession(_ lookup: @escaping (String) -> [String]) -> (String) -> [String] {
        var blocked = false
        return { host in
            if blocked { return [] }
            let found = lookup(host)
            blocked = found.isEmpty
            return found
        }
    }

    private final class Race: @unchecked Sendable {
        private let condition = NSCondition()
        private var left: Int
        private var found: [String] = []
        init(_ count: Int) { left = count }
        func finish(_ addresses: [String]) {
            condition.lock(); defer { condition.unlock() }
            left -= 1
            if found.isEmpty { found = addresses }
            condition.broadcast()
        }
        func wait(_ seconds: TimeInterval) {
            condition.lock(); defer { condition.unlock() }
            if found.isEmpty && left > 0 { _ = condition.wait(until: Date().addingTimeInterval(seconds)) }
        }
        var over: Bool { condition.lock(); defer { condition.unlock() }; return !found.isEmpty || left <= 0 }
        var winner: [String] { condition.lock(); defer { condition.unlock() }; return found }
    }
}
