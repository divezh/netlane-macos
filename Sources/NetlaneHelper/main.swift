// Netlane helper: a small root daemon that starts and stops the VPN engine for the app.
//
// macOS lets only root create a tunnel interface and change routes. Instead of asking for the
// administrator password at every connection, the app installs this helper once (launchd starts it
// as root) and then talks to it over a Unix socket.
//
// What keeps it narrow:
//   * only the user it was installed for (and root) may connect — the peer's uid is checked;
//   * it accepts a profile, never a command line or a config: the profile passes the same checks as
//     in the app and the engine config is written here;
//   * it runs one fixed program: the engine copied into a root-owned folder at installation.
import Foundation
import NetlaneCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: Options (from the launchd plist, which only root can edit)

struct Options {
    var socketPath = HelperProtocol.socketPath
    var enginePath = HelperProtocol.supportDirectory + "/engine/" + EngineSpec.executableName
    var runDirectory = HelperProtocol.supportDirectory + "/run"
    var allowedUid: uid_t?
}

func parseOptions() -> Options {
    var options = Options()
    var arguments = Array(CommandLine.arguments.dropFirst())
    while arguments.count >= 2 {
        let key = arguments.removeFirst(), value = arguments.removeFirst()
        switch key {
        case "--uid": options.allowedUid = uid_t(value)
        case "--socket": options.socketPath = value
        case "--engine": options.enginePath = value
        case "--run-dir": options.runDirectory = value
        default: break
        }
    }
    return options
}

func note(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

// MARK: Socket plumbing

/// One client connection: line-based reads and locked writes.
final class Peer {
    let fd: Int32
    private let writeLock = NSLock()
    private var buffer = [UInt8]()
    init(fd: Int32) { self.fd = fd }

    func send(_ message: HelperProtocol.Message) {
        let bytes = Array((HelperProtocol.encode(message) + "\n").utf8)
        writeLock.lock(); defer { writeLock.unlock() }
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written <= 0 { if written < 0 && errno == EINTR { continue }; return }
            offset += written
        }
    }

    /// The next line, or nil when the client closed the socket or sent an oversized line.
    func readLine() -> String? {
        while true {
            if let newline = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[..<newline], as: UTF8.self)
                buffer.removeSubrange(...newline)
                return line
            }
            if buffer.count > HelperProtocol.maxLine { return nil }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { return nil }
            buffer += chunk[..<count]
        }
    }

    var uid: uid_t? {
        #if canImport(Darwin)
        var user: uid_t = 0, group: gid_t = 0
        return getpeereid(fd, &user, &group) == 0 ? user : nil
        #else
        return getuid()   // Linux is only used to test the protocol; the daemon itself is for macOS.
        #endif
    }
}

func listen(at path: String) -> Int32 {
    #if canImport(Darwin)
    let stream = SOCK_STREAM
    #else
    let stream = Int32(SOCK_STREAM.rawValue)
    #endif
    let fd = socket(AF_UNIX, stream, 0)
    guard fd >= 0 else { note("socket: \(String(cString: strerror(errno)))"); exit(1) }
    unlink(path)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < capacity else { note("socket path is too long"); exit(1) }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (i, byte) in path.utf8.enumerated() { raw[i] = byte }
    }
    let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0 else { note("bind \(path): \(String(cString: strerror(errno)))"); exit(1) }
    // Anyone may reach the socket; who is served is decided by the peer's uid.
    chmod(path, 0o666)
    guard listen(fd, 4) == 0 else { note("listen: \(String(cString: strerror(errno)))"); exit(1) }
    return fd
}

/// Every interface name that exists right now.
func interfaceNames() -> Set<String> {
    var names = Set<String>()
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return names }
    defer { freeifaddrs(list) }
    var item = list
    while let current = item {
        names.insert(String(cString: current.pointee.ifa_name))
        item = current.pointee.ifa_next
    }
    return names
}

/// `netstat -rn -f inet`, or nothing when it does not answer within a few seconds.
func routeTable() -> String? {
    let netstat = Process()
    netstat.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
    netstat.arguments = ["-rn", "-f", "inet"]
    let output = Pipe()
    netstat.standardOutput = output; netstat.standardError = FileHandle.nullDevice; netstat.standardInput = FileHandle.nullDevice
    do { try netstat.run() } catch { return nil }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    netstat.waitUntilExit()
    return netstat.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
}

/// Names of the tunnel interfaces that exist right now.
func tunnelInterfaces() -> Set<String> {
    var names = Set<String>()
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return names }
    defer { freeifaddrs(list) }
    var item = list
    while let current = item {
        let name = String(cString: current.pointee.ifa_name)
        if name.hasPrefix("utun") || name.hasPrefix("tun") { names.insert(name) }
        item = current.pointee.ifa_next
    }
    return names
}

// MARK: Route engines (panel server routes)

#if canImport(Darwin)
let streamSocket = SOCK_STREAM
#else
let streamSocket = Int32(SOCK_STREAM.rawValue)
#endif

/// A loopback TCP port that is free right now; the route engine binds it a moment later.
func freeLoopbackPort() throws -> Int {
    let fd = socket(AF_INET, streamSocket, 0)
    guard fd >= 0 else { throw FormatError("Не удалось выбрать порт для маршрута.") }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
    }
    guard bound else { throw FormatError("Не удалось выбрать порт для маршрута.") }
    return Int(UInt16(bigEndian: address.sin_port))
}

/// Another VPN in fake-IP mode (Clash/mihomo, sing-box, v2rayN) answers the server's name with
/// 198.18.x.x: the session dials the real IP from DNS-over-HTTPS instead (NetlaneCore.FakeDns).
func pinFakeDns(_ profile: inout Profile, peer: Peer, doh: (String) -> [String]) {
    let host = profile.endpoint.host
    switch FakeDns.pin(&profile, system: endpointAddresses, doh: doh) {
    case .pinned(let ip): peer.send(.log("dns: \(host) — поддельный адрес другого VPN или прокси (fake-IP 198.18.x.x); подключаюсь к \(ip) по DNS-over-HTTPS"))
    case .failed: peer.send(.log("dns: \(host) — поддельный адрес другого VPN или прокси (fake-IP 198.18.x.x); " + FakeDns.failedMark))
    case .none: break
    }
}

/// One route engine of the session: its process and where its config lies.
final class RouteEngine {
    let index: Int
    let title: String
    let configPath: String
    let process = Process()
    var health: RouteWatch?
    init(index: Int, title: String, configPath: String) { self.index = index; self.title = title; self.configPath = configPath }
}

// MARK: The engine session

final class Session {
    static let gate = NSLock()
    static var current: Session?
    /// Set while an upgrade replaces the helper and the engine: no session may start meanwhile.
    static var upgrading = false

    let options: Options
    let peer: Peer
    let process = Process()
    private let state = NSLock()
    private var stopping = false
    private var finished = false
    private var launched = false
    private var sawError = false
    private var tunnelSent = false
    private var before = Set<String>()
    private var routeEngines: [RouteEngine] = []
    private var configPath: String { options.runDirectory + "/session.toml" }

    init(options: Options, peer: Peer) { self.options = options; self.peer = peer }

    /// Refuses an engine that anyone but root could have replaced.
    func checkEngine() throws {
        var info = stat()
        guard stat(options.enginePath, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw FormatError("Движок не найден. Переустановите помощник в «Настройках».") }
        if getuid() == 0 && (info.st_uid != 0 || (info.st_mode & 0o022) != 0) { throw FormatError("Файл движка доступен для записи не только администратору. Переустановите помощник в «Настройках».") }
    }

    func run(_ input: Profile) {
        var profile = input
        do {
            try checkEngine()
            // Other VPNs up now keep their networks (Coexistence).
            let others = Coexistence.detect(interfaceNames: interfaceNames(), netstat: routeTable)
            if !others.names.isEmpty {
                peer.send(.log("рядом другие VPN: " + others.names.joined(separator: ", ") + "; мимо Netlane: " + (others.excluded.isEmpty ? "ничего" : others.excluded.joined(separator: " "))))
            }
            try FileManager.default.createDirectory(atPath: options.runDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Panel server routes: one more engine per route server, a SOCKS5 proxy on the loopback that the
            // main engine hands those sites and programs to. Their endpoints stay out of the main tunnel, or
            // their tunnels would run inside it.
            // The lookup may take seconds, so «stop» is listened to from here on, not only while the engine runs.
            Thread.detachNewThread { [self] in self.watchClient() }
            let peer = self.peer
            let doh = FakeDns.forSession { FakeDns.overHttps($0, cancelled: { self.isStopping }, log: { peer.send(.log($0)) }) }
            pinFakeDns(&profile, peer: peer, doh: doh)
            let routes = profile.routes ?? SessionRoutes()
            var proxies: [ViaProxy] = [], endpoints: [String] = []
            for (index, original) in routes.via.enumerated() {
                var route = original
                if !isStopping { pinFakeDns(&route.server, peer: peer, doh: doh) }
                let proxy = ViaProxy(port: try freeLoopbackPort())
                proxies.append(proxy)
                let addresses = endpointAddresses(route.server.endpoint.host)
                endpoints += addresses.filter { !endpoints.contains($0) }
                let text = try route.engineConfig(proxy)
                let path = options.runDirectory + "/via-\(index).toml"
                unlink(path)
                guard FileManager.default.createFile(atPath: path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else { throw FormatError("Не удалось записать настройки маршрута.") }
                routeEngines.append(RouteEngine(index: index, title: route.title, configPath: path))
                peer.send(.log("маршрут \(index) «\(route.title)»: \(route.destinations.count) адресов, \(route.applications.count) программ, сервер " + (addresses.isEmpty ? "не разрешён" : addresses.joined(separator: " ")) + "\n" + Profile.mask(text)))
            }
            let config = try profile.engineConfig(foreignExcluded: others.excluded, viaProxies: proxies, viaEndpoints: endpoints)
            unlink(configPath)
            guard FileManager.default.createFile(atPath: configPath, contents: Data(config.utf8), attributes: [.posixPermissions: 0o600]) else { throw FormatError("Не удалось записать настройки сессии.") }
            peer.send(.log("session.toml (пароль скрыт):\n" + Profile.mask(config)))
            if !isStopping { try startRouteEngines() }
            before = tunnelInterfaces()
            process.executableURL = URL(fileURLWithPath: options.enginePath)
            process.arguments = ["--config", configPath]
            process.currentDirectoryURL = URL(fileURLWithPath: options.runDirectory)
            let output = Pipe()
            process.standardOutput = output; process.standardError = output; process.standardInput = FileHandle.nullDevice
            guard try launch() else {
                stopRouteEngines()
                state.lock(); finished = true; state.unlock()
                peer.send(.log("остановлено до запуска движка"))
                peer.send(.event(.stopped, detail: nil))
                removeConfigs()
                return
            }
            peer.send(.event(.started, detail: nil))
            pump(output.fileHandleForReading)
            process.waitUntilExit()
            stopRouteEngines()
            state.lock(); finished = true; let asked = stopping; state.unlock()
            peer.send(.log("движок завершился с кодом \(process.terminationStatus)"))
            peer.send(.event(asked || process.terminationStatus == 0 ? .stopped : .connectionError, detail: nil))
            if !asked && process.terminationStatus != 0 { peer.send(.event(.stopped, detail: nil)) }
        } catch {
            stopRouteEngines()
            peer.send(.event(.helperError, detail: (error as? FormatError)?.message ?? error.localizedDescription))
            state.lock(); finished = true; state.unlock()
        }
        removeConfigs()
    }

    private func removeConfigs() {
        unlink(configPath)
        for engine in routeEngines { unlink(engine.configPath) }
    }

    private var isStopping: Bool { state.lock(); defer { state.unlock() }; return stopping }

    /// Starts the main engine unless the session was already asked to stop. Under the lock: a «stop» either
    /// comes first and nothing starts, or finds a running engine to signal.
    private func launch() throws -> Bool {
        state.lock(); defer { state.unlock() }
        if stopping { return false }
        try process.run()
        launched = true
        return true
    }

    /// The route engines start first, so that their proxies listen by the time the main engine needs them.
    private func startRouteEngines() throws {
        for engine in routeEngines {
            engine.process.executableURL = URL(fileURLWithPath: options.enginePath)
            engine.process.arguments = ["--config", engine.configPath]
            engine.process.currentDirectoryURL = URL(fileURLWithPath: options.runDirectory)
            let output = Pipe()
            engine.process.standardOutput = output; engine.process.standardError = output; engine.process.standardInput = FileHandle.nullDevice
            try engine.process.run()
            // The main session keeps running: only this route's sites wait for their server.
            let peer = self.peer
            let health = RouteWatch(index: engine.index) { event, detail in peer.send(.event(event, detail: detail)) }
            engine.health = health
            Thread.detachNewThread {
                Session.lines(output.fileHandleForReading) { line in
                    peer.send(.log("маршрут \(engine.index): " + line))
                    health.line(line)
                }
            }
        }
    }

    /// SIGINT to every route engine, then harder signals for one that does not exit.
    private func stopRouteEngines() {
        for engine in routeEngines { engine.health?.stop() }
        let running = routeEngines.filter { $0.process.isRunning }
        if running.isEmpty { return }
        for engine in running { engine.process.interrupt() }
        for second in 1...20 {
            if running.allSatisfy({ !$0.process.isRunning }) { return }
            Thread.sleep(forTimeInterval: 0.5)
            if second == 12 { for engine in running where engine.process.isRunning { engine.process.terminate() } }
        }
        for engine in running where engine.process.isRunning { kill(engine.process.processIdentifier, SIGKILL) }
    }

    /// Lines of an engine's output, without the trailing newline.
    static func lines(_ handle: FileHandle, _ body: (String) -> Void) {
        var buffer = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .newlines)
                buffer.removeSubrange(buffer.startIndex...newline)
                if !line.isEmpty { body(line) }
            }
            if buffer.count > 16384 { body(String(decoding: buffer, as: UTF8.self)); buffer.removeAll() }
        }
        if !buffer.isEmpty { body(String(decoding: buffer, as: UTF8.self)) }
    }

    /// Engine output, line by line: every line goes to the app's log, some of them are events.
    private func pump(_ handle: FileHandle) {
        var buffer = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .newlines)
                buffer.removeSubrange(buffer.startIndex...newline)
                report(line: line)
            }
            if buffer.count > 16384 { report(line: String(decoding: buffer, as: UTF8.self)); buffer.removeAll() }
        }
        if !buffer.isEmpty { report(line: String(decoding: buffer, as: UTF8.self)) }
    }

    private func report(line: String) {
        if line.isEmpty { return }
        peer.send(.log(line))
        switch EngineEvent.classify(line) {
        case .connected:
            peer.send(.event(.connected, detail: nil))
            if let name = tunnelInterfaces().subtracting(before).sorted().first { peer.send(.tunnel(name)) }
        case .reconnecting(let seconds): peer.send(.event(.reconnecting, detail: String(seconds)))
        case .killSwitchActive: peer.send(.event(.killSwitch, detail: nil))
        case .failure: peer.send(.event(.connectionError, detail: nil))
        case nil: break
        }
    }

    /// «stop» or a closed socket (the app quit or crashed) ends the session.
    private func watchClient() {
        while let line = peer.readLine() {
            if HelperProtocol.decode(line) == .stop { break }
        }
        stop()
    }

    /// SIGINT lets the engine remove its routes and DNS; harder signals follow only if it does not exit.
    func stop() {
        state.lock()
        if stopping || finished { state.unlock(); return }
        stopping = true
        let running = launched
        state.unlock()
        peer.send(.event(.stopping, detail: nil))
        // Signalling a process that was never started is a crash; run() sees the flag and ends by itself.
        if !running { return }
        process.interrupt()
        for engine in routeEngines where engine.process.isRunning { engine.process.interrupt() }
        for second in 1...30 {
            Thread.sleep(forTimeInterval: 1)
            state.lock(); let done = finished || !process.isRunning; state.unlock()
            if done { return }
            if second == 12 { peer.send(.event(.stopFailed, detail: nil)); process.terminate() }
            if second == 20 { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

// MARK: Serving

func serve(_ peer: Peer, _ options: Options) {
    defer { shutdown(peer.fd, Int32(SHUT_RDWR)); close(peer.fd) }
    guard let uid = peer.uid, uid == 0 || uid == options.allowedUid || (options.allowedUid == nil && uid == getuid()) else {
        peer.send(.event(.helperError, detail: "Помощник установлен для другого пользователя. Переустановите его в «Настройках»."))
        return
    }
    while let line = peer.readLine() {
        switch HelperProtocol.decode(line) {
        case .hello:
            peer.send(.hello(version: AppInfo.version, engine: EngineSpec.version))
        case .start(let profile):
            Session.gate.lock()
            if Session.current != nil || Session.upgrading { Session.gate.unlock(); peer.send(.event(.busy, detail: nil)); return }
            let session = Session(options: options, peer: peer)
            Session.current = session
            Session.gate.unlock()
            session.run(profile)
            Session.gate.lock(); Session.current = nil; Session.gate.unlock()
            return
        case .upgrade(let archive, let signature):
            Session.gate.lock()
            if Session.current != nil || Session.upgrading { Session.gate.unlock(); peer.send(.event(.busy, detail: nil)); return }
            Session.upgrading = true
            Session.gate.unlock()
            do {
                let version = try upgrade(archive: archive, signature: signature, options: options)
                note("upgraded to \(version); restarting")
                peer.send(.event(.upgraded, detail: version))
                // launchd (KeepAlive) starts the new helper binary.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { unlink(options.socketPath); exit(0) }
            } catch {
                Session.gate.lock(); Session.upgrading = false; Session.gate.unlock()
                note("upgrade refused: \((error as? FormatError)?.message ?? error.localizedDescription)")
                peer.send(.event(.helperError, detail: (error as? FormatError)?.message ?? error.localizedDescription))
            }
            return
        default:
            peer.send(.event(.helperError, detail: "Неизвестный запрос."))
            return
        }
    }
}

// MARK: Upgrade

/// Reads a regular file the app pointed to, without following a final link and within a size limit.
func readFile(_ path: String, limit: Int) throws -> Data {
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw FormatError("Не удалось открыть " + (path as NSString).lastPathComponent + ".") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0, Int(info.st_size) <= limit else {
        throw FormatError("Файл " + (path as NSString).lastPathComponent + " не подходит для обновления.")
    }
    let data = handle.readDataToEndOfFile()
    guard data.count <= limit else { throw FormatError("Файл обновления слишком большой.") }
    return data
}

/// Puts `source` at `target` as root:wheel 0755, by rename, so the target is never half-written.
func place(_ source: String, at target: String) throws {
    let temporary = target + ".new"
    unlink(temporary)
    try FileManager.default.copyItem(atPath: source, toPath: temporary)
    guard chown(temporary, 0, 0) == 0 || getuid() != 0, chmod(temporary, 0o755) == 0, rename(temporary, target) == 0 else {
        unlink(temporary)
        throw FormatError("Не удалось заменить " + (target as NSString).lastPathComponent + ".")
    }
}

func tool(_ path: String, _ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return -1 }
    process.waitUntilExit()
    return process.terminationStatus
}

/// Replaces the helper and the engine from a release archive, after checking the owner's signature on
/// the very bytes it unpacks. Refuses a version older than this helper. Returns the new version.
func upgrade(archive: String, signature: String, options: Options) throws -> String {
    let data = try readFile(archive, limit: 400 << 20)
    let signed = try readFile(signature, limit: ReleaseSignature.maxSignatureBytes)
    guard ReleaseSignature.verify(data, signature: signed) else { throw FormatError("Подпись архива не прошла проверку: обновление помощника отменено.") }
    let work = HelperProtocol.supportDirectory + "/upgrade"
    try? FileManager.default.removeItem(atPath: work)
    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(atPath: work) }
    let zip = work + "/release.zip"
    guard FileManager.default.createFile(atPath: zip, contents: data, attributes: [.posixPermissions: 0o600]) else { throw FormatError("Не удалось сохранить архив обновления.") }
    guard tool("/usr/bin/ditto", ["-x", "-k", zip, work + "/x"]) == 0 else { throw FormatError("Не удалось распаковать архив обновления.") }
    _ = tool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", work + "/x"])
    let app = work + "/x/Netlane.app"
    let plist = NSDictionary(contentsOfFile: app + "/Contents/Info.plist")
    guard let version = plist?["CFBundleShortVersionString"] as? String, let offered = AppVersion(version), let mine = AppVersion(AppInfo.version) else {
        throw FormatError("В архиве нет Netlane.app с версией.")
    }
    guard offered >= mine else { throw FormatError("Архив \(version) старше помощника \(AppInfo.version): откат не выполняется.") }
    let helper = app + "/Contents/Resources/NetlaneHelper", engine = app + "/Contents/Resources/engine/" + EngineSpec.executableName
    for path in [helper, engine] where !FileManager.default.isExecutableFile(atPath: path) {
        throw FormatError("В архиве нет " + (path as NSString).lastPathComponent + ".")
    }
    try place(engine, at: options.enginePath)
    try place(helper, at: HelperProtocol.installedHelper)
    return version
}

let options = parseOptions()
signal(SIGPIPE, SIG_IGN)
// launchd stops the helper with SIGTERM (reinstall, removal, shutdown): the engine must not outlive it.
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global())
termination.setEventHandler {
    Session.gate.lock(); let session = Session.current; Session.gate.unlock()
    if let session = session {
        session.stop()
        // stop() returns at once when the app already asked for it: wait for the engine itself.
        for _ in 0..<250 where session.process.isRunning { Thread.sleep(forTimeInterval: 0.1) }
    }
    unlink(options.socketPath)
    exit(0)
}
termination.resume()

let listener = listen(at: options.socketPath)
note("Netlane helper \(AppInfo.version), engine \(EngineSpec.version), socket \(options.socketPath)")
while true {
    let fd = accept(listener, nil, nil)
    if fd < 0 { if errno == EINTR { continue }; note("accept: \(String(cString: strerror(errno)))"); exit(1) }
    #if canImport(Darwin)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    #endif
    let peer = Peer(fd: fd)
    Thread.detachNewThread { serve(peer, options) }
}
