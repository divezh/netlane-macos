import Foundation
import Network
import Security

// Shared with the iPhone app (ios/project.yml): Foundation and Network only.

/// The time of a TCP + TLS handshake with the certificate checked.
enum TlsPing {
    static func measure(host: String, port: Int, name: String) async -> Int? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return nil }
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, name)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: options))
        let started = Date()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
            let once = Once()
            @Sendable func finish(_ value: Int?) {
                guard once.first() else { return }
                connection.cancel()
                continuation.resume(returning: value)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(max(1, Int(Date().timeIntervalSince(started) * 1000)))
                case .failed, .cancelled: finish(nil)
                case .waiting: finish(nil)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(nil) }
        }
    }
}

/// «Only the first caller wins», for callbacks that may fire more than once.
final class Once {
    private let lock = NSLock()
    private var used = false
    func first() -> Bool { lock.lock(); defer { lock.unlock() }; if used { return false }; used = true; return true }
}
