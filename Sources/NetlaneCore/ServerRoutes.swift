import Foundation

/// A panel route (client_settings.server_routes): these sites, IPs and programs go through the named
/// server of the subscription, whichever server the user connects to. On a Mac the programs are the
/// route's `macos_applications` (process names as Activity Monitor shows them); its Windows list is
/// for the Windows client.
public struct ServerRoute: Codable, Equatable, Sendable {
    public static let maxRoutes = 10, maxDestinations = 256, maxApplications = 100
    public var server = ""
    public var destinations: [String] = []
    public var macApplications: [String] = []
    public init(server: String = "", destinations: [String] = [], macApplications: [String] = []) {
        self.server = server; self.destinations = destinations; self.macApplications = macApplications
    }

    /// Nothing for this Mac: only Windows programs, say.
    public var isEmpty: Bool { destinations.isEmpty && macApplications.isEmpty }

    public mutating func validate() throws {
        if !Text.matches(server, "^[A-Za-z0-9_-]{1,64}$") { throw FormatError("Неверный сервер маршрута.") }
        if destinations.count > ServerRoute.maxDestinations || macApplications.count > ServerRoute.maxApplications {
            throw FormatError("Слишком много правил в маршруте через сервер.")
        }
        var seen = Set<String>()
        destinations = try destinations.map(Routing.normalizeDestination).filter { seen.insert($0).inserted }
        var names = Set<String>()
        macApplications = try macApplications.map { raw in
            let name = raw.trimmingCharacters(in: .whitespaces)
            guard ServerRoute.validProcessName(name), names.insert(name.lowercased()).inserted else {
                throw FormatError("Неверная программа macOS в маршруте через сервер: " + raw)
            }
            return name
        }
    }

    /// A macOS process name: no path, no control characters (the engine's own rule, patch 0002).
    public static func validProcessName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." && !name.contains("/") && !Text.hasControl(name)
    }

    /// The routes of a feed; a route with nothing for macOS is dropped, a broken one fails the feed.
    static func parse(_ raw: Any?) throws -> [ServerRoute] {
        guard let raw = raw, !(raw is NSNull) else { return [] }
        guard let list = raw as? [Any] else { throw FormatError("неверные маршруты через серверы") }
        var routes: [ServerRoute] = [], servers = Set<String>()
        for item in list {
            guard let entry = item as? [String: Any], let server = Loose.string(entry, "server") else { throw FormatError("неверные маршруты через серверы") }
            func strings(_ key: String) throws -> [String] {
                guard let value = entry[key], !(value is NSNull) else { return [] }
                guard let list = value as? [String] else { throw FormatError("неверные маршруты через серверы") }
                return list
            }
            var route = ServerRoute(server: server, destinations: try strings("destinations"), macApplications: try strings("macos_applications"))
            do { try route.validate() } catch let error as FormatError { throw FormatError("маршрут через сервер: " + error.message) }
            guard servers.insert(route.server).inserted else { throw FormatError("два маршрута через один сервер") }
            if !route.isEmpty { routes.append(route) }
        }
        if list.count > ServerRoute.maxRoutes { throw FormatError("больше 10 маршрутов через серверы") }
        return routes
    }
}

/// A second tunnel of the session: another server of the subscription, run by the helper as an engine
/// with a SOCKS5 listener on the loopback; the main engine hands it these destinations and programs
/// ([[via]], engine/upstream/0006).
public struct ViaRoute: Codable, Equatable, Sendable {
    public var name: String?
    public var server = Profile()
    public var destinations: [String] = []
    public var applications: [String] = []
    public init(name: String? = nil, server: Profile = Profile(), destinations: [String] = [], applications: [String] = []) {
        self.name = name; self.server = server; self.destinations = destinations; self.applications = applications
    }
    public var title: String { name ?? server.hostname }

    /// The route engine: SOCKS5 on 127.0.0.1 with one-time credentials, no tunnel, no rules.
    public func engineConfig(_ proxy: ViaProxy) throws -> String {
        var endpoint = server
        endpoint.routing = Routing(); endpoint.dnsServers = []; endpoint.bypassNetworks = nil; endpoint.routes = nil
        try endpoint.validate()
        try proxy.validate()
        return "loglevel = \"info\"\nvpn_mode = \"general\"\nkillswitch_enabled = false\nexclusions = []\n"
            + "[endpoint]\nhostname = " + Text.tomlQuote(endpoint.hostname) + "\naddresses = [" + Text.tomlQuote(endpoint.address) + "]\nhas_ipv6 = false\nusername = "
            + Text.tomlQuote(endpoint.username) + "\npassword = " + Text.tomlQuote(endpoint.password) + "\nskip_verification = false\nupstream_protocol = "
            + Text.tomlQuote(endpoint.transport) + "\nanti_dpi = " + (endpoint.antiDpi ? "true" : "false") + "\n"
            + "[listener.socks]\naddress = \"127.0.0.1:\(proxy.port)\"\nusername = " + Text.tomlQuote(proxy.username) + "\npassword = " + Text.tomlQuote(proxy.password) + "\n"
    }

    /// The main engine's [[via]] table for this route.
    func viaTable(_ proxy: ViaProxy) -> String {
        "[[via]]\nsocks = \"127.0.0.1:\(proxy.port)\"\nusername = " + Text.tomlQuote(proxy.username) + "\npassword = " + Text.tomlQuote(proxy.password) + "\n"
            + (destinations.isEmpty ? "" : "destinations = [" + destinations.map(Text.tomlQuote).joined(separator: ", ") + "]\n")
            + (applications.isEmpty ? "" : "applications = [" + applications.map(Text.tomlQuote).joined(separator: ", ") + "]\n")
    }
}

/// The local proxy of a route engine for one session: loopback port and one-time credentials.
public struct ViaProxy: Equatable, Sendable {
    public var port: Int
    public var username: String
    public var password: String
    public init(port: Int, username: String = "netlane", password: String = ViaProxy.newPassword()) {
        self.port = port; self.username = username; self.password = password
    }
    func validate() throws {
        if port < 1024 || port > 65535 || username.isEmpty || password.utf8.count < 16 || username.utf8.count > 255 || password.utf8.count > 255 {
            throw FormatError("Локальный прокси маршрута не подготовлен.")
        }
    }
    public static func newPassword() -> String {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return String((0..<24).map { _ in alphabet[Int(generator.next(upperBound: UInt64(alphabet.count)))] })
    }
}

/// Everything a session takes from the panel's server routes.
public struct SessionRoutes: Codable, Equatable, Sendable {
    /// The connected server's own route: always through the main tunnel.
    public var vpnDestinations: [String] = []
    public var vpnApplications: [String] = []
    public var via: [ViaRoute] = []
    public init(vpnDestinations: [String] = [], vpnApplications: [String] = [], via: [ViaRoute] = []) {
        self.vpnDestinations = vpnDestinations; self.vpnApplications = vpnApplications; self.via = via
    }
    public var isEmpty: Bool { vpnDestinations.isEmpty && vpnApplications.isEmpty && via.isEmpty }

    public mutating func validate() throws {
        if via.count > ServerRoute.maxRoutes { throw FormatError("Не больше 10 маршрутов через серверы.") }
        var own = ServerRoute(server: "main", destinations: vpnDestinations, macApplications: vpnApplications)
        try own.validate()
        vpnDestinations = own.destinations; vpnApplications = own.macApplications
        for i in via.indices {
            try via[i].server.validate()
            var check = ServerRoute(server: "via", destinations: via[i].destinations, macApplications: via[i].applications)
            try check.validate()
            if check.isEmpty { throw FormatError("Пустой маршрут через сервер.") }
            via[i].destinations = check.destinations; via[i].applications = check.macApplications
            if let name = via[i].name, name.count > 64 || Text.hasControl(name) { via[i].name = nil }
        }
    }
}

/// A route engine's health for the user: errors report at once; a server that dropped away (the engine
/// waits for recovery without an error line, as on a reboot) reports when it is not back within the grace
/// period, so that a short blip raises no notice.
public final class RouteWatch: @unchecked Sendable {
    public static let grace: TimeInterval = 10
    private let index: Int
    private let delay: TimeInterval
    private let send: @Sendable (HelperProtocol.Event, String) -> Void
    private let lock = NSLock()
    private var waiting = 0      // generation of the pending recovery check, 0 if none
    private var generation = 0
    public init(index: Int, grace: TimeInterval = RouteWatch.grace, send: @escaping @Sendable (HelperProtocol.Event, String) -> Void) {
        self.index = index; self.delay = grace; self.send = send
    }

    public func line(_ line: String) {
        switch EngineEvent.classify(line) {
        case .connected:
            lock.lock(); waiting = 0; lock.unlock()
            send(.routeConnected, String(index))
        case .reconnecting:
            lock.lock()
            if waiting != 0 { lock.unlock(); return }
            generation += 1; waiting = generation; let mine = generation
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
                lock.lock(); let still = waiting == mine; if still { waiting = 0 }; lock.unlock()
                if still { send(.routeError, String(index)) }
            }
        case .failure:
            send(.routeError, String(index))
        default: break
        }
    }

    /// The session ends: a pending check reports nothing.
    public func stop() { lock.lock(); waiting = 0; lock.unlock() }
}

/// The mark of a route server's row in the locations: what goes through it and whether its tunnel works.
public struct RouteMark: Equatable, Sendable {
    public enum State: Equatable, Sendable { case idle, up, down }
    public var sites: Int
    public var programs: Int
    public var state: State
    public init(sites: Int, programs: Int, state: State) { self.sites = sites; self.programs = programs; self.state = state }

    /// «маршрут · 2 адреса, 1 программа», or «маршрут не работает».
    public var text: String {
        if state == .down { return "маршрут не работает" }
        var parts: [String] = []
        if sites > 0 { parts.append(Plural.addresses(sites)) }
        if programs > 0 { parts.append(Plural.form(programs, "программа", "программы", "программ")) }
        return parts.isEmpty ? "маршрут" : "маршрут · " + parts.joined(separator: ", ")
    }
}

/// The colour step of a ping: under 80 ms plain, under 150 ms yellow, longer orange, no answer red.
public enum PingLevel: Equatable, Sendable {
    case plain, caution, warning, danger
    /// `checked` false — not checked yet; `milliseconds` nil after a check — no answer.
    public static func of(checked: Bool, milliseconds: Int?) -> PingLevel {
        guard checked else { return .plain }
        guard let ms = milliseconds else { return .danger }
        return ms < 80 ? .plain : ms < 150 ? .caution : .warning
    }
}

/// The line under the status while route servers are down: stays until the route is back, unlike a notice.
public enum RouteNotice {
    public static func text(_ name: String) -> String {
        "Маршрут через «" + name + "» недоступен: его сайты и программы не работают, пока сервер не ответит."
    }

    /// The first route that is down (by order in the session), or nil when all are up.
    public static func note(names: [String], down: Set<Int>) -> String? {
        guard let index = down.filter({ $0 >= 0 && $0 < names.count }).min() else { return nil }
        return text(names[index])
    }
}
