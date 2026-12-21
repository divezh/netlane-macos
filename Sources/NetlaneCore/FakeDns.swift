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
    public enum Outcome: Equatable { case none, pinned(String), failed }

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

    /// The first resolver that answers wins; each gets 5 seconds.
    public static func overHttps(_ host: String, log: (String) -> Void = { _ in }) -> [String] {
        guard let name = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ".-"))) else { return [] }
        for resolver in resolvers {
            guard let url = URL(string: resolver + name) else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            let done = DispatchSemaphore(value: 0)
            let box = Box()
            URLSession.shared.dataTask(with: request) { data, _, error in
                if let data { box.found = parseAnswer(data) }
                if let error { box.error = error.localizedDescription }
                done.signal()
            }.resume()
            if done.wait(timeout: .now() + 6) == .timedOut { log("dns: \(url.host ?? resolver) не ответил"); continue }
            if !box.found.isEmpty { return box.found }
            if let error = box.error { log("dns: \(url.host ?? resolver): \(error)") }
        }
        return []
    }

    private final class Box: @unchecked Sendable { var found: [String] = []; var error: String? }
}
