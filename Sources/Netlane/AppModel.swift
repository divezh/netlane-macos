import AppKit
import SwiftUI
import UserNotifications
import NetlaneCore

enum ConnectionView: Equatable { case noProfile, idle, connecting, connected, reconnecting, killSwitch, error, disconnecting }
enum Page: String, CaseIterable, Identifiable {
    case home, rules, servers, settings, log, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: return "Подключение"
        case .rules: return "Правила"
        case .servers: return "Серверы"
        case .settings: return "Настройки"
        case .log: return "Журнал"
        case .about: return "О программе"
        }
    }
    var symbol: String {
        switch self {
        case .home: return "power"
        case .rules: return "arrow.triangle.branch"
        case .servers: return "server.rack"
        case .settings: return "gearshape"
        case .log: return "list.bullet"
        case .about: return "info.circle"
        }
    }
}

enum IpState: Equatable { case unknown, loading, known(PublicIp), failed }
enum HelperState: Equatable { case checking, missing, outdated(String), ready }
struct PingValue: Equatable { var milliseconds: Int?; var detail: String }
struct LogLine: Identifiable { let id: Int; let text: String; let isError: Bool }

/// Everything the windows show and do. Lives on the main actor; slow work runs in tasks.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var state: ClientState
    @Published var page: Page = .home
    @Published private(set) var view: ConnectionView = .idle
    @Published private(set) var errorText: String?
    @Published private(set) var reconnectSeconds = 0
    @Published private(set) var sessionStart: Date?
    @Published private(set) var now = Date()
    @Published private(set) var traffic: (down: Int64, up: Int64)?
    @Published private(set) var downRate = 0.0
    @Published private(set) var upRate = 0.0
    @Published private(set) var downHistory: [Double] = []
    @Published private(set) var upHistory: [Double] = []
    /// The tunnel counters answered on the last tick. A missed reading keeps the plot and shows «—» for the rates.
    @Published private(set) var countersLive = false
    @Published private(set) var pings: [String: PingValue] = [:]
    @Published private(set) var pinging = false
    @Published private(set) var pingCheckedAt: Date?
    @Published private(set) var ip: IpState = .unknown
    @Published private(set) var log: [LogLine] = []
    @Published private(set) var helper: HelperState = .checking
    @Published private(set) var refreshing: Set<String> = []
    @Published var notice: String?
    @Published var showAdd = false
    @Published var pendingDuplicate: Server?
    @Published private(set) var update: UpdateManifest?
    @Published var showUpdate = false
    @Published private(set) var updateStatus: String?
    @Published private(set) var installingUpdate = false
    /// The new version is downloaded and checked and may install itself: only the restart is left.
    @Published private(set) var updateReady = false
    private var staging: Task<Void, Never>?
    private var preparingUpdate = false
    private var checkingUpdate = false
    private var updatesReady = false
    private var nextUpdateCheck = Date.distantPast
    private var lastInstallCheck = Date.distantPast
    private var vpnSeenAt = Date()
    /// The rule set opened on «Правила».
    @Published var editedRuleSetId: String?

    private var session: HelperSession?
    private var connectedServerId: String?
    private var attemptRouting: Routing?
    private var attemptDNS: [String] = []
    private var attemptPath = ""
    private var attemptServer: String?
    @Published private(set) var lastAttempt: [String: String] = [:]
    private func recordAttempt(_ outcome: String) {
        if let id = attemptServer { lastAttempt[id] = attemptPath + " · " + outcome }
    }
    /// Second tunnels of the session (panel server routes) and the ones already reported down.
    private var attemptRoutes: SessionRoutes?
    @Published private(set) var routesDown = Set<Int>()
    var settingsPending: Bool {
        guard view == .connected, let profile = try? state.sessionProfile() else { return false }
        return attemptRouting != nil && (attemptRouting != profile.routing || attemptDNS != profile.dnsServers || attemptRoutes != profile.routes)
    }
    /// Shown under the status while connected and a route server is down; clears when the route is back.
    var routeNote: String? {
        guard view == .connected, let routes = attemptRoutes?.via else { return nil }
        return RouteNotice.note(names: routes.map(\.title), down: routesDown)
    }
    private func routeDown(_ index: Int) {
        guard let routes = attemptRoutes?.via, index >= 0, index < routes.count, routesDown.insert(index).inserted else { return }
        notify("route-\(index)", RouteNotice.text(routes[index].title))
    }
    private func notify(_ id: String, _ text: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Netlane"; content.body = text
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
    func applyNetworkSettings() {
        guard settingsPending else { return }
        restartIfActive("Применяем правила и DNS…")
    }
    private var wantStop = false
    private var restartAfterStop = false
    private var sawFailure = false
    /// The server refused the credentials in this session: no transport fallback, and the reason stays on screen.
    @Published private(set) var accessDenied = false
    private var triedFallback = false
    private var fallbackServerId: String?
    private var tunnel: String?
    private var meter = TrafficMeter()
    private var meterStarted = false
    private var ticker: Timer?
    private var noticeTask: Task<Void, Never>?
    private var autoTask: Task<Void, Never>?
    private var logCounter = 0
    private var lastSubscriptionCheck = Date.distantPast
    let startHidden = CommandLine.arguments.contains("--hidden")

    /// For `--render`: the given state, no disk, no timers, no network.
    init(demo: ClientState) {
        state = demo
        view = demo.selectedServer == nil ? .noProfile : .idle
    }

    init() {
        let loaded = StateStore.load()
        state = loaded.state
        view = loaded.state.selectedServer == nil ? .noProfile : .idle
        if let notice = loaded.notice { self.notice = notice }
        if state.openAtLogin { try? LoginItem.set(true) }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        Task { await self.start() }
    }

    private func start() async {
        Updater.markStarted()
        tellAboutUpdate()
        refreshHelper()
        refreshIp()
        checkPings()
        // Every start fetches the subscriptions, as on Windows: fresh locations and rules, and the
        // panel sees the version that is running now (also right after an update).
        refreshDueSubscriptions(all: true)
        if await installAtStartup() { return }
        if state.autoConnect && state.selectedServer != nil && session == nil && view != .connecting { connect() }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        updatesReady = true
    }

    // MARK: State

    var selectedServer: Server? { state.selectedServer }
    var isActive: Bool { session != nil }

    /// Applies a change to the stored state, saves it and reports a problem as a notice.
    @discardableResult
    func change(_ work: (inout ClientState) throws -> Void) -> Bool {
        var copy = state
        do {
            try work(&copy)
            try copy.validate()
            try StateStore.save(copy)
            state = copy
            // A change while connecting (helper prompt) or stopping must not reset the shown state.
            if !isActive && view != .connecting && view != .disconnecting { view = state.selectedServer == nil ? .noProfile : (view == .error ? .error : .idle) }
            return true
        } catch {
            say((error as? FormatError)?.message ?? "Не удалось сохранить настройки.")
            return false
        }
    }

    func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    private func append(_ text: String) {
        for piece in text.split(separator: "\n", omittingEmptySubsequences: true) {
            logCounter += 1
            let line = String(piece)
            log.append(LogLine(id: logCounter, text: line, isError: line.contains(" ERROR ") || EngineEvent.isFailure(line)))
            // The helper sends each line before its event, so this is known before .connectionError arrives.
            if EngineEvent.isAccessDenied(line) { accessDenied = true; sawFailure = true; errorText = EngineEvent.accessDeniedText }
            else if line.hasSuffix(FakeDns.failedMark) && !accessDenied { errorText = FakeDns.failedText }
        }
        if log.count > 1500 { log.removeFirst(log.count - 1200) }
        EngineLog.write(text)
    }
    func clearLog() { log.removeAll() }
    var logText: String { log.map(\.text).joined(separator: "\n") }

    // MARK: Connection

    var statusTitle: String {
        switch view {
        case .noProfile: return "Добавьте сервер"
        case .idle: return "Не подключено"
        case .connecting: return "Подключение…"
        case .connected: return "Подключено"
        case .reconnecting: return "Переподключение…"
        case .killSwitch: return "Интернет заблокирован"
        case .error: return accessDenied ? "Доступ закрыт" : "Не удалось подключиться"
        case .disconnecting: return "Отключение…"
        }
    }

    var statusSubtitle: String {
        guard let server = selectedServer else {
            if let blocked = state.subscriptions.first(where: { Account.blocked($0) }), let reason = Account.reason(blocked) { return "Подписка не даёт серверов: " + reason }
            return "Вставьте ссылку подписки или сервера"
        }
        switch view {
        case .connecting: return attemptPath + " · Подключение…"
        case .disconnecting: return "Движок завершает соединение."
        case .reconnecting: return "Восстанавливаем соединение" + (reconnectSeconds > 0 ? ": следующая попытка через \(reconnectSeconds) с" : "")
        case .killSwitch: return accessDenied ? "Доступ закрыт сервером. Нажмите «Отключиться», чтобы вернуть интернет." : "Нажмите «Отключиться», чтобы снять блокировку интернета."
        case .error: return errorText ?? "Соединение не установлено. Проверьте доступ, срок, квоту и выбранный транспорт."
        default:
            // Short enough for a narrow column; the full wording is in statusHint. No ping: the selected row shows it.
            if view == .idle, let last = lastAttempt[server.id], !SessionStats.attemptIsPlainSuccess(last) {
                return server.name + " · " + SessionStats.shortAttempt(last)
            }
            var parts = [server.name]
            parts.append(view == .connected && attemptPath.contains("→") ? SessionStats.shortAttempt(attemptPath) : Server.transportTitle(server.effectiveTransport))
            if view == .connected && selective { parts.append("выборочно") }
            return parts.joined(separator: " · ")
        }
    }

    /// The session sends only the set's sites and programs through the VPN («Только через VPN»).
    var selective: Bool { (isActive ? attemptRouting : state.selectedRuleSet.routing)?.mode == "selective" }
    /// The tooltip of the status: the full last attempt, and what «Подключено» means in selective mode.
    var statusHint: String {
        var lines: [String] = []
        if let server = selectedServer {
            if view == .idle, let last = lastAttempt[server.id], !SessionStats.attemptIsPlainSuccess(last) { lines.append("Последняя попытка: " + last) }
            if view == .connected && attemptPath.contains("→") { lines.append(attemptPath + " подключён") }
        }
        if view == .connected, selective {
            let routing = attemptRouting ?? state.selectedRuleSet.routing
            var parts: [String] = []
            if !routing.destinations.isEmpty { parts.append(Plural.addresses(routing.destinations.count)) }
            if !routing.applications.isEmpty { parts.append(Plural.form(routing.applications.count, "программа", "программы", "программ")) }
            lines.append("Через VPN идут только сайты и программы набора" + (parts.isEmpty ? "" : " (" + parts.joined(separator: ", ") + ")") + ", остальное — напрямую.")
        }
        return lines.joined(separator: "\n")
    }
    /// The tooltip of the speed plot: the session totals and the peak of the last minute.
    var sessionTip: String {
        guard let traffic = traffic else { return "Нет данных счётчика VPN" }
        var tip = "За сеанс  ↓ " + SessionStats.bytes(traffic.down) + "   ↑ " + SessionStats.bytes(traffic.up) + "\nГрафик за 60 секунд"
        if let down = downHistory.max(), let up = upHistory.max(), down > 0 || up > 0 {
            tip += " · пик ↓ " + SessionStats.bitRate(down) + " · ↑ " + SessionStats.bitRate(up)
        }
        if !countersLive { tip += "\nСчётчик VPN сейчас не отвечает" }
        return tip
    }
    /// The session panel shows the running session while the tunnel is up, the last one otherwise.
    var sessionLive: Bool { view == .connected || view == .reconnecting }
    /// Route servers of the selected server's session, by server id: what goes through them and their state.
    var routeMarks: [String: RouteMark] {
        var marks: [String: RouteMark] = [:]
        let live = view == .connected && attemptRoutes?.via.isEmpty == false
        for (index, target) in state.viaTargets(selectedServer).enumerated() {
            let health: RouteMark.State = !live ? .idle : routesDown.contains(index) ? .down : .up
            marks[target.server.id] = RouteMark(sites: target.route.destinations.count, programs: target.route.macApplications.count, state: health)
        }
        return marks
    }

    /// «00:42:17» in the header of «Текущая сессия».
    var sessionClock: String {
        guard let start = sessionStart else { return "—" }
        return SessionStats.duration(Int64(now.timeIntervalSince(start)))
    }
    /// «Последняя сессия»: duration, received and sent; «—» where nothing is known.
    var lastSessionRows: (duration: String, down: String, up: String, hint: String) {
        guard let end = state.lastSessionEnd else { return ("—", "—", "—", "Завершённых сессий пока нет") }
        let known = state.lastSessionDown > 0 || state.lastSessionUp > 0
        var when = ""
        if let date = Account.parseDate(end) {
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "ru_RU"); formatter.dateFormat = "d MMMM, HH:mm"
            when = formatter.string(from: date)
        }
        let hint = [state.lastSessionServer ?? "", when].filter { !$0.isEmpty }.joined(separator: ", закончилась ")
        return (SessionStats.duration(state.lastSessionSeconds),
                known ? SessionStats.bytes(state.lastSessionDown) : "—",
                known ? SessionStats.bytes(state.lastSessionUp) : "—", hint)
    }

    func toggle() {
        switch view {
        case .noProfile: showAdd = true
        case .idle, .error: connect()
        case .connecting, .connected, .reconnecting, .killSwitch: disconnect()
        case .disconnecting: break
        }
    }

    func connect() {
        guard session == nil else { say("Движок ещё завершает работу. Повторите подключение через несколько секунд."); return }
        guard let server = state.selectedServer else { showAdd = true; return }
        let profile: Profile
        do { profile = try state.sessionProfile() }
        catch { fail((error as? FormatError)?.message ?? "Профиль не прошёл проверку."); return }
        attemptServer = server.id
        attemptRouting = profile.routing
        attemptDNS = profile.dnsServers
        attemptRoutes = profile.routes
        routesDown = []
        attemptPath = (triedFallback && fallbackServerId == server.id ? "HTTP/3 не подключился → " : "") + Server.transportTitle(profile.transport)
        view = .connecting; errorText = nil; sawFailure = false; accessDenied = false; wantStop = false; restartAfterStop = false
        Task {
            // The helper is installed at the first connection and replaced after an update.
            let status = await Task.detached { Helper.status() }.value
            if status != .ready {
                self.helper = status == .missing ? .missing : .outdated("")
                // After an update the old helper upgrades itself from the signed archive, without a password.
                var upgraded = false
                if status != .missing { upgraded = await Task.detached { Helper.upgrade() }.value }
                if !upgraded {
                    do { try await Task.detached { try Helper.install() }.value }
                    catch Helper.InstallError.cancelled { self.fail("Запрос прав администратора отменён. VPN не включён."); return }
                    catch Helper.InstallError.failed(let why) { self.fail("Не удалось установить помощник: " + why); return }
                    catch { self.fail("Не удалось установить помощник."); return }
                }
            }
            self.helper = .ready
            guard self.view == .connecting, self.session == nil else { return }
            self.open(profile, server)
        }
    }

    private func open(_ profile: Profile, _ server: Server) {
        EngineLog.start("connect transport=" + profile.transport + " app=" + AppInfo.version + " engine=" + EngineSpec.version)
        // The employees copy this journal, not the file: it must say which version wrote it.
        let system = ProcessInfo.processInfo.operatingSystemVersion
        append("Netlane " + AppInfo.version + ", macOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion), сервер " + server.hostname + ", " + Server.transportTitle(profile.transport))
        tunnel = nil; meterStarted = false; traffic = nil; downHistory = []; upHistory = []; downRate = 0; upRate = 0; countersLive = false
        connectedServerId = server.id
        session = HelperSession(profile: profile, onMessage: { [weak self] message in self?.handle(message) }, onEnd: { [weak self] in self?.ended() })
        if session == nil { connectedServerId = nil; fail("Помощник не отвечает. Переустановите его в «Настройках»."); return }
        // «Авто»: HTTP/3 first; if it has not connected in 15 seconds, HTTP/2.
        autoTask?.cancel()
        if server.isAuto && profile.transport == "http3" && !triedFallback {
            autoTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self = self, self.view == .connecting else { return }
                self.fallBackToHttp2()
            }
        }
    }

    private func fallBackToHttp2() {
        guard let id = connectedServerId, !triedFallback else { return }
        triedFallback = true; fallbackServerId = id
        append("Netlane: HTTP/3 не подключился, пробуем HTTP/2")
        change { try $0.updateServer(id) { $0.autoTransport = "http2"; $0.autoFallbackAt = Date() } }
        restartAfterStop = true
        wantStop = true
        session?.stop()
    }

    private func handle(_ message: HelperProtocol.Message) {
        switch message {
        case .log(let line): append(line)
        case .tunnel(let name): tunnel = name
        case .event(let event, let detail):
            switch event {
            case .started: break
            case .connected:
                recordAttempt("подключено")
                autoTask?.cancel()
                view = .connected; errorText = nil; sawFailure = false; accessDenied = false
                if sessionStart == nil { sessionStart = Date() }
                if let id = connectedServerId, let server = state.servers.first(where: { $0.id == id }), server.isAuto, server.autoTransport != server.effectiveTransport {
                    let used = server.effectiveTransport
                    change { try $0.updateServer(id) { $0.autoTransport = used; if used == "http3" { $0.autoFallbackAt = nil } } }
                }
                triedFallback = false
                refreshIp(after: 1.5)
            case .reconnecting:
                if view == .connected || view == .reconnecting { view = .reconnecting; reconnectSeconds = Int(detail ?? "") ?? 0 }
            case .killSwitch: view = .killSwitch
            case .connectionError:
                sawFailure = true
                if !accessDenied, view == .connecting, let id = connectedServerId, let server = state.servers.first(where: { $0.id == id }), server.isAuto, server.effectiveTransport == "http3", !triedFallback { fallBackToHttp2() }
            case .stopping: if !restartAfterStop { view = .disconnecting }
            case .stopFailed: say("Движок ещё завершает работу. Дождитесь отключения.")
            case .busy: errorText = "Помощник уже занят другой сессией VPN. Подождите несколько секунд и повторите."; sawFailure = true
            case .helperError: errorText = detail ?? "Помощник сообщил об ошибке."; sawFailure = true
            case .routeError: if let index = Int(detail ?? "") { routeDown(index) }
            case .routeConnected: if let index = Int(detail ?? "") { routesDown.remove(index) }
            case .stopped, .upgraded: break
            }
        default: break
        }
    }

    /// The helper closed the socket: the engine is gone, whatever the reason.
    private func ended() {
        session = nil
        autoTask?.cancel()
        let wasConnected = sessionStart != nil
        if let start = sessionStart {
            let seconds = Int64(Date().timeIntervalSince(start)), totals = traffic, name = state.servers.first { $0.id == connectedServerId }?.name
            change {
                $0.lastSessionEnd = Account.formatDate(Date()); $0.lastSessionSeconds = seconds
                $0.lastSessionDown = totals?.down ?? 0; $0.lastSessionUp = totals?.up ?? 0; $0.lastSessionServer = name
            }
        }
        sessionStart = nil; connectedServerId = nil; tunnel = nil; downRate = 0; upRate = 0
        change { $0.dropOrphans() }
        if restartAfterStop {
            restartAfterStop = false; wantStop = false
            if state.selectedServer != nil { connect(); return }
        }
        if wantStop { view = state.selectedServer == nil ? .noProfile : .idle; triedFallback = false }
        else if sawFailure || !wasConnected { fail(errorText ?? (attemptPath + " — соединение не установлено.")) }
        else { fail("Соединение прервано: движок остановился. Подробности — в «Журнале».") }
        wantStop = false
        refreshIp(after: 1.5)
    }

    private func fail(_ text: String) {
        recordAttempt(text.hasPrefix(attemptPath + " — ") ? "соединение не установлено" : text)
        errorText = text
        view = .error
        // Does the subscription answer without the VPN? If not, the advice is about the network (ErrorBlock).
        if Hints.classify(text, accessDenied: accessDenied) == .connection, let subscription = state.subscription(of: state.selectedServer) { refresh(subscription: subscription.id, announce: false) }
        // «Авто» fell back to HTTP/2 and that failed too: the next attempt starts from HTTP/3 again.
        if triedFallback, let id = fallbackServerId, state.servers.contains(where: { $0.id == id }) { change { try $0.updateServer(id) { $0.autoTransport = nil } } }
        fallbackServerId = nil
        triedFallback = false
    }

    func disconnect() {
        guard let session = session else { view = state.selectedServer == nil ? .noProfile : .idle; return }
        wantStop = true; restartAfterStop = false
        view = .disconnecting
        autoTask?.cancel()
        session.stop()
    }

    /// A change that matters to a running session (server, rules, transport) restarts it.
    private func restartIfActive(_ why: String) {
        guard let session = session, !(wantStop && !restartAfterStop) else { return }
        say(why)
        triedFallback = false
        restartAfterStop = true; wantStop = true
        view = .connecting
        autoTask?.cancel()
        session.stop()
    }

    func select(server id: String) {
        guard id != state.selectedServerId else { return }
        let name = state.servers.first { $0.id == id }?.name ?? ""
        if change({ try $0.selectServer(id) }) {
            if view == .error { view = .idle; errorText = nil }
            restartIfActive("Переключаю на «" + name + "»…")
        }
    }

    func select(ruleSet id: String) {
        guard id != state.selectedRuleSetId else { return }
        if change({ try $0.selectRuleSet(id) }) { restartIfActive("Набор правил изменён: VPN переподключается.") }
    }

    /// nil follows the profile; "auto", "http2" or "http3" is the user's choice.
    func setTransport(_ value: String?, for id: String) {
        guard let server = state.servers.first(where: { $0.id == id }), server.chosenTransport != value else { return }
        if change({ try $0.updateServer(id) { $0.chosenTransport = value; if value == "auto" { $0.autoTransport = nil } } }), id == connectedServerId {
            restartIfActive("Транспорт изменён: VPN переподключается.")
        }
    }

    func setKillSwitch(_ on: Bool) {
        if change({ $0.killSwitch = on }), isActive { say("Kill Switch применится при следующем подключении.") }
    }

    // MARK: Once a second

    private func tick() {
        now = Date()
        if view == .connected || view == .reconnecting {
            if let name = tunnel, let counters = Traffic.counters(of: name) {
                if !meterStarted { meter.start(received: counters.received, sent: counters.sent); meterStarted = true }
                meter.update(received: counters.received, sent: counters.sent, time: ProcessInfo.processInfo.systemUptime)
                traffic = (meter.down, meter.up); downRate = meter.downRate; upRate = meter.upRate
                downHistory.append(meter.downRate); upHistory.append(meter.upRate)
                if downHistory.count > 60 { downHistory.removeFirst(); upHistory.removeFirst() }
                countersLive = true
            } else { countersLive = false }
        }
        if now.timeIntervalSince(lastSubscriptionCheck) > 600 { refreshDueSubscriptions() }
        updateTick()
    }

    // MARK: Ping and public IP

    func checkPings() {
        guard !pinging, !state.servers.isEmpty else { return }
        pinging = true
        let servers = state.servers
        Task {
            await withTaskGroup(of: (String, Latency.Result).self) { group in
                for server in servers { group.addTask { (server.id, await Latency.measure(server.toProfile())) } }
                for await (id, result) in group { self.pings[id] = PingValue(milliseconds: result.milliseconds, detail: result.detail) }
            }
            self.pinging = false
            self.pingCheckedAt = Date()
        }
    }

    func refreshIp(after delay: Double = 0) {
        guard !state.hidePublicIp else { ip = .unknown; return }
        ip = .loading
        Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            do { self.ip = .known(try await Net.publicIp()) } catch { self.ip = .failed }
        }
    }

    /// «IP VPN» when the whole traffic goes through the tunnel and the address was checked through it.
    var ipCaption: String {
        guard view == .connected, !selective, !state.hidePublicIp, case .known = ip else { return "Ваш IP" }
        return "IP VPN"
    }
    /// The «Ваш IP» value and its explanation.
    var ipLine: (text: String, hint: String, canRetry: Bool) {
        if state.hidePublicIp { return ("не проверяется", "Проверка внешнего IP выключена в «Настройках».", false) }
        let set = state.selectedRuleSet
        if view == .connected && selective {
            let hint = "Это ваш прямой адрес: через VPN идут только сайты и программы набора «" + set.name + "», они видят адрес сервера."
            switch ip {
            case .loading, .unknown: return ("проверяю…", "", false)
            case .failed: return ("не удалось проверить", "Щёлкните, чтобы проверить ещё раз.", true)
            case .known(let value): return (value.address + " · напрямую", hint, true)
            }
        }
        switch ip {
        case .loading, .unknown: return ("проверяю…", "", false)
        case .failed: return ("не удалось проверить", "Щёлкните, чтобы проверить ещё раз.", true)
        case .known(let value): return (value.text, view == .connected ? "Так вас видят сайты: адрес VPN-сервера." : "VPN выключен: сайты видят ваш обычный IP.", true)
        }
    }

    // MARK: Servers and subscriptions

    /// «Вставить»: a subscription link, a tt:// link or a TOML profile. Returns true when something was added.
    @discardableResult
    func add(text raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { say("Нет ссылки tt:// или ссылки подписки."); return false }
        if text.lowercased().hasPrefix("http") {
            guard Subscription.looksLikeUrl(text) else { say("Это не ссылка подписки: нужна ссылка https://…/sub/… из панели."); return false }
            var created: Subscription?
            guard change({ created = try $0.addSubscription(text) }), let subscription = created else { return false }
            refresh(subscription: subscription.id, announce: true)
            return true
        }
        do {
            let server = Server.from(try Profile.import(text))
            if state.findDuplicate(server) != nil { pendingDuplicate = server; return true }
            return finishAdd(server, .addCopy)
        } catch {
            say((error as? FormatError)?.message ?? "Не удалось импортировать профиль.")
            return false
        }
    }

    @discardableResult
    func finishAdd(_ server: Server, _ choice: DuplicateChoice) -> Bool {
        pendingDuplicate = nil
        guard change({ try $0.addServer(server, choice) }) else { return false }
        say("Сервер «" + server.name + "» добавлен.")
        checkPings()
        return true
    }

    func remove(server id: String) {
        if id == connectedServerId { say("Сначала отключитесь от этого сервера."); return }
        change { try $0.removeServer(id) }
    }
    func rename(server id: String, to name: String) {
        change { try $0.updateServer(id) { $0.name = name.trimmingCharacters(in: .whitespaces) } }
    }

    func refresh(subscription id: String, announce: Bool) {
        guard let subscription = state.subscriptions.first(where: { $0.id == id }), !refreshing.contains(id) else { return }
        refreshing.insert(id)
        Task {
            defer { self.refreshing.remove(id) }
            do {
                let feed = try SubscriptionFeed.parse(try await Net.subscription(subscription.url))
                var result = FeedResult()
                let connected = self.connectedServerId
                guard self.change({ result = try $0.applyFeed(id, feed, connectedServerId: connected) }) else { return }
                if announce {
                    if feed.servers.isEmpty, let sub = self.state.subscriptions.first(where: { $0.id == id }), let reason = Account.reason(sub) { self.say("Подписка не даёт серверов: " + reason + ".") }
                    else { self.say(result.added > 0 ? "Подписка обновлена: добавлено серверов — \(result.added)." : "Подписка обновлена.") }
                } else if result.settingsChanged && self.isActive { self.say("Правила и DNS подписки обновлены. Применятся при следующем подключении.") }
                if result.currentChanged { self.restartIfActive("Доступ к серверу изменился: VPN переподключается.") }
                if result.added > 0 { self.checkPings() }
                self.warnAboutAccess()
            } catch {
                let why = (error as? FormatError)?.message ?? error.localizedDescription
                self.change { $0.setSubscriptionError(id, why) }
                if announce { self.say("Не удалось загрузить подписку: " + why) }
            }
        }
    }

    private func refreshDueSubscriptions(all: Bool = false) {
        lastSubscriptionCheck = Date()
        for subscription in state.subscriptions where all || subscription.isDue(now: Date()) { refresh(subscription: subscription.id, announce: false) }
    }

    func remove(subscription id: String) {
        let connected = connectedServerId
        change { try $0.removeSubscription(id, connectedServerId: connected) }
    }

    /// Once a day: the access ends within three days or the monthly traffic is almost used up.
    private func warnAboutAccess() {
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        for subscription in state.subscriptions where subscription.warnedOn != today {
            guard let text = Account.warning(subscription, now: Date()) else { continue }
            change { state in if let i = state.subscriptions.firstIndex(where: { $0.id == subscription.id }) { state.subscriptions[i].warnedOn = today } }
            say(text)
            guard Bundle.main.bundleIdentifier != nil else { continue }
            let center = UNUserNotificationCenter.current()
            center.requestAuthorization(options: [.alert]) { granted, _ in
                guard granted else { return }
                let content = UNMutableNotificationContent()
                content.title = "Netlane"; content.body = text
                center.add(UNNotificationRequest(identifier: "access-" + subscription.id, content: content, trigger: nil))
            }
        }
    }

    /// The line under the name at the bottom of the navigation.
    /// The lines under the name at the bottom of the navigation: «2 локации · 6 мин» and the access.
    var accountLine: (title: String, detail: String, access: String?, level: Account.Level) {
        guard let server = selectedServer else { return ("Netlane", state.subscriptions.isEmpty ? "нет серверов" : "нет серверов в подписке", nil, .normal) }
        guard let subscription = state.subscription(of: server) else { return (server.username, "без подписки", nil, .normal) }
        if subscription.lastError != nil { return (server.username, "подписка не обновилась", nil, .warning) }
        var detail = Plural.locations(state.servers.filter { $0.subscriptionId == subscription.id }.count)
        // The age only from a minute on: «только что» does not fit beside the refresh arrow.
        if let updated = subscription.updatedDate, now.timeIntervalSince(updated) >= 60 { detail += " · " + SessionStats.age(now.timeIntervalSince(updated)) }
        return (server.username, detail, Account.summary(subscription, now: now), Account.level(subscription, now: now))
    }

    // MARK: Helper

    func refreshHelper() {
        Task {
            let status = await Task.detached { Helper.status() }.value
            switch status {
            case .missing: self.helper = .missing
            case .outdated(let version): self.helper = .outdated(version)
            case .ready: self.helper = .ready
            }
        }
    }
    func installHelper() {
        guard !isActive else { say("Сначала отключите VPN."); return }
        Task {
            do { try await Task.detached { try Helper.install() }.value; self.say("Помощник установлен.") }
            catch Helper.InstallError.cancelled {}
            catch Helper.InstallError.failed(let why) { self.say("Не удалось установить помощник: " + why) }
            catch { self.say("Не удалось установить помощник.") }
            self.refreshHelper()
        }
    }
    func uninstallHelper() {
        guard !isActive else { say("Сначала отключите VPN."); return }
        Task {
            do { try await Task.detached { try Helper.uninstall() }.value; self.say("Помощник удалён.") }
            catch Helper.InstallError.cancelled {}
            catch Helper.InstallError.failed(let why) { self.say("Не удалось удалить помощник: " + why) }
            catch { self.say("Не удалось удалить помощник.") }
            self.refreshHelper()
        }
    }

    // MARK: Updates

    /// The app lives in the menu bar for weeks, so updates are looked for by the clock, not only at the start.
    private func updateTick() {
        if isActive || view == .connecting || view == .disconnecting { vpnSeenAt = now }
        guard updatesReady else { return }
        if now >= nextUpdateCheck { Task { await checkForUpdates(manual: false) } }
        if now.timeIntervalSince(lastInstallCheck) >= 60 {
            lastInstallCheck = now
            updateReady = readyToInstall
            Task { await installStaged(startup: false) }
        }
    }

    func checkForUpdates(manual: Bool) async {
        nextUpdateCheck = Date().addingTimeInterval(UpdatePolicy.retryAfter)
        checkingUpdate = true
        defer { checkingUpdate = false }
        if manual { updateStatus = "Проверяю…" }
        do {
            let manifest = try await Updater.fetchManifest()
            nextUpdateCheck = Date().addingTimeInterval(UpdatePolicy.checkEvery)
            let offered = manifest.isNewer(than: AppInfo.version)
            update = offered ? manifest : nil
            updateStatus = offered ? "Доступна версия " + manifest.version + "." : "Установлена последняя версия."
            if let staged = Updater.staged(), !offered || !UpdatePolicy.isSame(staged.version, manifest.version) { Updater.dropStaged() }
            updateReady = readyToInstall
            if !offered { return }
            if manual { showUpdate = true }
            await stage(manifest)
        } catch {
            if manual { updateStatus = "Не удалось проверить обновления: " + ((error as? FormatError)?.message ?? error.localizedDescription) }
        }
    }

    /// Downloads the offered version in the background, so that it can install itself later.
    private func stage(_ manifest: UpdateManifest) async {
        guard state.autoUpdate, Updater.canReplaceItself, !installingUpdate, staging == nil,
              let published = manifest.published, !UpdatePolicy.isSame(Updater.attempted, manifest.version) else { return }
        let task = Task {
            do {
                try await Updater.download(manifest) { _ in }
                try Updater.stage(StagedUpdate(version: manifest.version, published: published, confirmed: Date()))
            } catch {
                Updater.log("background download: " + ((error as? FormatError)?.message ?? error.localizedDescription))
                self.nextUpdateCheck = Date().addingTimeInterval(UpdatePolicy.retryAfter)
            }
        }
        staging = task
        await task.value
        staging = nil
        updateReady = readyToInstall
    }

    private var readyToInstall: Bool {
        state.autoUpdate && Updater.canReplaceItself && UpdatePolicy.mayInstall(Updater.staged(), current: AppInfo.version, attempted: Updater.attempted, now: Date())
    }
    private var windowOpen: Bool { NSApp.windows.contains { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) } }
    /// Nobody may notice: at the start before the VPN goes on, or in the menu bar with the VPN off for a while.
    private func quietMoment(startup: Bool) -> Bool {
        guard session == nil, !installingUpdate, !showUpdate, !showAdd, view == .idle || view == .error || view == .noProfile else { return false }
        return startup || (!windowOpen && Date().timeIntervalSince(vpnSeenAt) >= UpdatePolicy.vpnOffFor)
    }
    /// True when the app is quitting to be replaced.
    @discardableResult
    private func installStaged(startup: Bool) async -> Bool {
        guard !preparingUpdate, quietMoment(startup: startup), readyToInstall, let version = Updater.staged()?.version else { return false }
        preparingUpdate = true
        defer { preparingUpdate = false }
        do {
            let executable = try await Updater.unpack(version)
            guard quietMoment(startup: startup) else {
                try? FileManager.default.removeItem(at: executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
                return false
            }
            Updater.markAttempted(version)
            Updater.log("installing \(version) " + (startup ? "at the start" : "in the menu bar"))
            try Updater.handOver(to: executable, version: version, hidden: startup ? startHidden : true)
            return true
        } catch {
            Updater.log("not installed: " + ((error as? FormatError)?.message ?? error.localizedDescription))
            Updater.dropStaged()
            return false
        }
    }
    /// A waiting update goes in before the VPN; GitHub gets five seconds to say that a newer one replaced it.
    private func installAtStartup() async -> Bool {
        guard readyToInstall else { return false }
        say("Устанавливаю обновление…")
        let asked = Date()
        checkingUpdate = true
        Task { await self.checkForUpdates(manual: false) }
        while checkingUpdate, Date().timeIntervalSince(asked) < 5 { try? await Task.sleep(nanoseconds: 100_000_000) }
        if await installStaged(startup: true) { return true }
        notice = nil
        return false
    }
    private func tellAboutUpdate() {
        guard state.lastVersion != AppInfo.version else { return }
        let updated = UpdatePolicy.isNewer(AppInfo.version, than: state.lastVersion)
        change { $0.lastVersion = AppInfo.version }
        guard updated else { return }
        let text = "Netlane обновлён до " + AppInfo.version
        if startHidden { notify("updated", text) } else { say(text + ".") }
    }
    func installUpdate() {
        guard let manifest = update, !installingUpdate else { return }
        installingUpdate = true
        updateStatus = "Скачиваю версию " + manifest.version + "…"
        Task {
            // The background download of the same archive finishes first.
            await self.staging?.value
            do { try await Updater.install(manifest) { [weak self] stage in self?.updateStatus = stage } }
            catch {
                self.installingUpdate = false
                self.updateStatus = (error as? FormatError)?.message ?? error.localizedDescription
            }
        }
    }
}

extension AppModel {
    /// A connected session with made-up numbers, for the README picture.
    func showDemoSession() {
        now = Date()
        view = .connected
        sessionStart = now.addingTimeInterval(-2537)
        traffic = (1_932_735_283, 220_200_960)
        var down: [Double] = [], up: [Double] = []
        for i in 0..<60 {
            let x = Double(i)
            let downWave: Double = 700_000 * sin(x / 5)
            let downNoise = Double((i * 7919) % 400_000)
            down.append(900_000 + downWave + downNoise)
            let upWave: Double = 80_000 * sin(x / 7 + 1)
            let upNoise = Double((i * 104_729) % 60_000)
            up.append(120_000 + upWave + upNoise)
        }
        downHistory = down
        upHistory = up
        downRate = downHistory.last ?? 0
        upRate = upHistory.last ?? 0
        countersLive = true
        for (i, server) in state.servers.enumerated() { pings[server.id] = PingValue(milliseconds: [38, 47, 61, 112][i % 4], detail: "") }
        pingCheckedAt = now.addingTimeInterval(-120)
        ip = .known(PublicIp(address: "203.0.113.24", country: "NL"))
        helper = .ready
    }
}

extension Plural {
    static func locations(_ n: Int) -> String { form(n, "локация", "локации", "локаций") }
}
