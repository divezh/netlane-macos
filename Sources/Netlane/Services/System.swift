import Foundation
import CryptoKit
import NetlaneCore

/// state.json in ~/Library/Application Support/Netlane, readable by this user only (0600 in a 0700 folder).
enum StateStore {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("Netlane", isDirectory: true)
    }()
    static var file: URL { directory.appendingPathComponent("state.json") }

    /// The stored state, or an empty one with a notice when the file cannot be read (it is kept aside).
    static func load() -> (state: ClientState, notice: String?) {
        guard let data = try? Data(contentsOf: file) else { return (ClientState(), nil) }
        do {
            let state = try ClientState.decoded(data)
            let notice = state.droppedDns.isEmpty ? nil : "DNS-серверы отключены, они не прошли проверку: " + state.droppedDns.joined(separator: ", ") + ". Проверьте «Настройки»."
            return (state, notice)
        } catch {
            let formatter = DateFormatter(); formatter.dateFormat = "yyyyMMdd-HHmmss"
            let aside = "state.json.bad-" + formatter.string(from: Date())
            try? FileManager.default.moveItem(at: file, to: directory.appendingPathComponent(aside))
            return (ClientState(), "Не удалось прочитать настройки. Добавьте сервер заново; прежний файл сохранён как " + aside + ".")
        }
    }

    static func save(_ state: ClientState) throws {
        let data = try state.encoded()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent("state.json." + UUID().uuidString + ".tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw FormatError("Не удалось сохранить настройки.") }
        if FileManager.default.fileExists(atPath: file.path) { _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary) }
        else { try FileManager.default.moveItem(at: temporary, to: file) }
    }
}

/// The engine log the app keeps for the user: ~/Library/Logs/Netlane/engine.log.
enum EngineLog {
    static let file = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Netlane/engine.log")
    private static let queue = DispatchQueue(label: "netlane.log")
    private static let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

    static func start(_ header: String) {
        queue.async {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            LogFile.rotate(file.path, limit: 262_144)
            let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd HH:mm:ss"
            append("=== " + day.string(from: Date()) + " " + header + "\n")
        }
    }
    static func write(_ line: String) {
        queue.async { append(stamp.string(from: Date()) + " " + line + "\n") }
    }
    private static func append(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: file) { handle.seekToEndOfFile(); handle.write(data); try? handle.close() }
        else { try? data.write(to: file) }
    }
}

/// Byte counters of a network interface (64-bit, from the routing sysctl).
enum Traffic {
    static func counters(of name: String) -> (received: Int64, sent: Int64)? {
        let index = if_nametoindex(name)
        guard index != 0 else { return nil }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, Int32(index)]
        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> (Int64, Int64)? in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= length {
                    let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    if UInt32(info.ifm_index) == index { return (Int64(clamping: info.ifm_data.ifi_ibytes), Int64(clamping: info.ifm_data.ifi_obytes)) }
                }
                if header.ifm_msglen == 0 { break }
                offset += Int(header.ifm_msglen)
            }
            return nil
        }
    }
}

/// Ping of a server: ICMP through /sbin/ping, and the time of a TLS handshake when ICMP gets no answer.
enum Latency {
    struct Result: Equatable { var milliseconds: Int?; var method: String; var detail: String }

    static func measure(_ profile: Profile) async -> Result {
        // Another VPN in fake-IP mode: its made-up address answers at once and says nothing about the server.
        let (outcome, endpoint) = await withCheckedContinuation { (continuation: CheckedContinuation<(FakeDns.Outcome, (host: String, port: Int)), Never>) in
            DispatchQueue.global(qos: .utility).async {
                var real = profile
                let outcome = FakeDns.pin(&real, system: endpointAddresses, doh: { FakeDns.overHttps($0) })
                continuation.resume(returning: (outcome, real.endpoint))
            }
        }
        if outcome == .failed { return Result(milliseconds: nil, method: "", detail: FakeDns.failedText) }
        if let ms = await icmp(endpoint.host) {
            return Result(milliseconds: ms, method: "Ping", detail: "ICMP: среднее из трёх запросов. Замер с этого Mac по текущему маршруту сети.")
        }
        if let ms = await TlsPing.measure(host: endpoint.host, port: endpoint.port, name: profile.hostname) {
            return Result(milliseconds: ms, method: "TLS", detail: "ICMP недоступен. Показано время TCP + TLS с проверкой сертификата, а не обычный ping.")
        }
        return Result(milliseconds: nil, method: "", detail: "ICMP и TCP/TLS не ответили. Это не доказывает, что VPN недоступен: проверьте сеть и транспорт.")
    }

    static func icmp(_ host: String) async -> Int? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/sbin/ping")
                process.arguments = ["-n", "-q", "-c", "3", "-i", "0.3", "-W", "1000", "-t", "4", host]
                let output = Pipe()
                process.standardOutput = output; process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { continuation.resume(returning: nil); return }
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                continuation.resume(returning: parsePing(text))
            }
        }
    }
    /// «round-trip min/avg/max/stddev = 41.2/43.9/47.0/2.1 ms» → 44.
    static func parsePing(_ text: String) -> Int? {
        guard let line = text.split(separator: "\n").first(where: { $0.contains("min/avg/max") }), let equals = line.firstIndex(of: "=") else { return nil }
        let numbers = line[line.index(after: equals)...].split(separator: "/")
        guard numbers.count >= 2, let average = Double(numbers[1].trimmingCharacters(in: .whitespaces)) else { return nil }
        return max(1, Int(average.rounded()))
    }
}

extension Net {
    /// Downloads a file to a temporary place and returns it with its SHA-256.
    static func download(_ address: String) async throws -> (file: URL, sha256: String) {
        guard let url = URL(string: address) else { throw FormatError("Неверный адрес архива.") }
        let session = makeSession(redirects: true, timeout: 60)
        defer { session.finishTasksAndInvalidate() }
        let (temporary, response) = try await session.download(from: url)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 { throw FormatError("Сервер ответил \(code).") }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("Netlane-update-" + UUID().uuidString + ".zip")
        try FileManager.default.moveItem(at: temporary, to: kept)
        let handle = try FileHandle(forReadingFrom: kept)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hash.update(data: chunk)
        }
        return (kept, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

/// «Открывать при входе»: a LaunchAgent of this user that opens the app hidden in the menu bar.
enum LoginItem {
    static let plist = URL(fileURLWithPath: NSHomeDirectory() + "/Library/LaunchAgents/" + AppInfo.bundleId + ".plist")
    static var enabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func set(_ on: Bool) throws {
        if !on { try? FileManager.default.removeItem(at: plist); return }
        guard let executable = Bundle.main.executablePath else { return }
        let content: [String: Any] = ["Label": AppInfo.bundleId, "ProgramArguments": [executable, "--hidden"], "RunAtLoad": true, "ProcessType": "Interactive"]
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0).write(to: plist)
    }
}
