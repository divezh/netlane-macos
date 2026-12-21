import Foundation
#if canImport(Darwin)
import Darwin
private let streamSocket = SOCK_STREAM
#elseif canImport(Glibc)
import Glibc
private let streamSocket = Int32(SOCK_STREAM.rawValue)
#endif

/// IPv4 addresses of a server without loopback: the literal, or what the system resolves now.
public func endpointAddresses(_ host: String) -> [String] {
    var literal = in_addr()
    if inet_pton(AF_INET, host, &literal) == 1 { return host.hasPrefix("127.") ? [] : [host] }
    if host.contains(":") { return [] }   // IPv6 literal: the tunnel takes no IPv6 endpoints
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = streamSocket
    var list: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &list) == 0 else { return [] }
    defer { freeaddrinfo(list) }
    var result: [String] = []
    var item = list
    while let current = item {
        if let raw = current.pointee.ai_addr, current.pointee.ai_family == AF_INET {
            var address = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &address, &text, socklen_t(INET_ADDRSTRLEN)) != nil {
                let value = String(cString: text)
                if !value.hasPrefix("127."), !result.contains(value) { result.append(value) }
            }
        }
        item = current.pointee.ai_next
    }
    return result
}
