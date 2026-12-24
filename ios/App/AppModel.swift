import SwiftUI
import NetworkExtension
import NetlaneCore

enum ConnectionView: Equatable { case noProfile, idle, connecting, connected, reconnecting, disconnecting, error }
enum IpState: Equatable { case unknown, loading, known(PublicIp), failed }

/// Everything the screens show and do. The VPN lives in the extension and goes on without the app, so the state
/// of the connection is always what iOS and the extension say, never what the app remembers.
@MainActor
final class AppModel: ObservableObject {
    enum Tab: String, Hashable { case home, servers, rules, settings }
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    @Published private(set) var state: ClientState
    @Published var tab: Tab = .home
    @Published private(set) var view: ConnectionView = .idle
    @Published private(set) var errorText: String?
    @Published private(set) var accessDenied = false
    /// The running session, as the extension told it last.
    @Published private(set) var report: TunnelReport?
    /// The extension answered on the last tick; otherwise the rates are shown as «—».
    @Published private(set) var countersLive = false
    @Published private(set) var downRate = 0.0
    @Published private(set) var upRate = 0.0
    @Published private(set) var downHistory: [Double] = []
    @Published private(set) var upHistory: [Double] = []
    @Published private(set) var now = Date()
    /// Milliseconds by server id; a nil value means the server did not answer.
    @Published private(set) var pings: [String: Int?] = [:]
    @Published private(set) var pinging = false
    @Published private(set) var ip: IpState = .unknown
    @Published private(set) var refreshing: Set<String> = []
    @Published var notice: String?
    @Published var showAdd = false
    @Published var pendingDuplicate: Server?

    private var vpn: VpnController?
    private var active = false
    private var asking = false
    private var userStopped = false
    /// iOS has really begun this start: from here on «disconnected» means that it failed.
    private var launched = false
    private var refreshedOnce = false
    private var meter = TrafficMeter()
    private var metering = false
    private var ticker: Timer?
    private var noticeTask: Task<Void, Never>?

    init() {
        let loaded = StateStore.load()
        state = loaded.state
        view = loaded.state.selectedServer == nil ? .noProfile : .idle
        notice = loaded.notice
        let vpn = VpnController { [weak self] in self?.status($0) }
        self.vpn = vpn
        Task { await vpn.load() }
    }

    /// Without VPN, disk and network; see showDemo.
    private init(state: ClientState) { self.state = state }

    /// The app came to the front or left it. In the background nothing is polled: the VPN does not need the app.
    func scene(active: Bool) {
        guard vpn != nil, active != self.active else { return }
        self.active = active
        ticker?.invalidate(); ticker = nil
        guard active else { return }
        metering = false; downHistory = []; upHistory = []
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        Task {
            await vpn?.load()
            refreshIp()
            for subscription in state.subscriptions where !refreshedOnce || subscription.isDue(now: Date()) { refresh(subscription: subscription.id, announce: false) }
            refreshedOnce = true
            if !isActive && pings.isEmpty { checkPings() }
        }
    }

    // MARK: State

    var selectedServer: Server? { state.selectedServer }
    var isActive: Bool { [.connecting, .connected, .reconnecting].contains(view) }
    var sessionLive: Bool { view == .connected || view == .reconnecting }

    @discardableResult
    func change(_ work: (inout ClientState) throws -> Void) -> Bool {
        var copy = state
        do {
            try work(&copy)
            try copy.validate()
            if vpn != nil { try StateStore.save(copy) }
            state = copy
            if view == .noProfile || view == .idle { view = copy.selectedServer == nil ? .noProfile : .idle }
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
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    // MARK: Connection

    func toggle() {
        switch view {
        case .noProfile: showAdd = true
        case .idle, .error: connect()
        case .connecting, .connected, .reconnecting: disconnect()
        case .disconnecting: break
        }
    }

    func connect() {
        guard let vpn = vpn, state.selectedServer != nil else { return }
        view = .connecting; errorText = nil; accessDenied = false; userStopped = false; launched = false
        report = nil; metering = false; downHistory = []; upHistory = []
        Shared.clearReport()
        Task {
            do {
                let order = try state.tunnelOrder()
                try OrderStore.save(order)
                try await vpn.start(server: order.serverName)
            } catch { fail((error as? FormatError)?.message ?? "iPhone не запустил VPN: " + error.localizedDescription) }
        }
    }

    func disconnect() {
        userStopped = true
        view = .disconnecting
        Task { await vpn?.stop() }
    }

    /// A new server, transport, rules or DNS reach a running session at once: the extension replaces the engine
    /// under the same tunnel.
    private func applyIfActive(_ why: String) {
        guard isActive, let vpn = vpn else { return }
        do {
            try OrderStore.save(try state.tunnelOrder())
            say(why)
            Task { await vpn.ask(.reload) }
        } catch { say((error as? FormatError)?.message ?? error.localizedDescription) }
    }

    private func status(_ status: NEVPNStatus) {
        let was = view
        switch status {
        case .connected:
            view = .connected; errorText = nil; accessDenied = false
            if was != .connected { connected() }
        case .connecting: view = .connecting; launched = true
        case .reasserting: view = .reconnecting
        case .disconnecting: view = .disconnecting
        default:
            // «Disconnected» also comes while the configuration is being saved, before the tunnel has started. A
            // report is read once; one left while the app was closed says why the VPN is off now.
            let ended = Shared.loadReport()
            Shared.clearReport()
            if let ended = ended { change { $0.close(ended) } }
            if was == .connected || was == .reconnecting || was == .disconnecting || (was == .connecting && launched) || ended?.error != nil { finished(ended) }
        }
    }

    private func connected() {
        metering = false
        Task {
            await poll()
            if let report = report { change { try $0.remember(report) } }
            await vpn?.setOnDemand(state.autoConnect)
        }
        refreshIp(after: 1.5)
    }

    private func finished(_ ended: TunnelReport?) {
        report = nil; countersLive = false; downRate = 0; upRate = 0
        change { $0.dropOrphans() }
        if let error = ended?.error {
            accessDenied = ended?.accessDenied ?? false
            // iOS would knock on a server that has refused the user for good, holding the internet meanwhile.
            if accessDenied { Task { await vpn?.setOnDemand(false) } }
            fail(error)
        } else if ended == nil && !userStopped { fail("Соединение прервано: iOS остановила туннель.") }
        else { view = state.selectedServer == nil ? .noProfile : .idle }
        userStopped = false
        refreshIp(after: 1.5)
    }

    private func fail(_ text: String) {
        errorText = text
        view = .error
        // Does the subscription answer without the VPN? If not, the advice is about the network.
        if Hints.classify(text, accessDenied: accessDenied) == .connection, let subscription = state.subscription(of: state.selectedServer) { refresh(subscription: subscription.id, announce: false) }
    }

    var failure: FailureKind {
        Hints.with(subscriptionError: state.subscription(of: selectedServer)?.lastError, Hints.classify(errorText, accessDenied: accessDenied))
    }

    private func tick() {
        now = Date()
        if sessionLive { Task { await poll() } }
    }

    private func poll() async {
        guard !asking, let vpn = vpn else { return }
        asking = true
        defer { asking = false }
        guard let answer = (await vpn.ask(.report)).flatMap(TunnelReport.decoded), sessionLive else { countersLive = false; return }
        report = answer; countersLive = true
        if !metering { meter.start(received: answer.received, sent: answer.sent); metering = true }
        meter.update(received: answer.received, sent: answer.sent, time: ProcessInfo.processInfo.systemUptime)
        downRate = meter.downRate; upRate = meter.upRate
        downHistory.append(downRate); upHistory.append(upRate)
        if downHistory.count > 60 { downHistory.removeFirst(); upHistory.removeFirst() }
    }

    // MARK: What the screens say

    var statusTitle: String {
        switch view {
        case .noProfile: return "Добавьте сервер"
        case .idle: return "Не подключено"
        case .connecting: return "Подключение…"
        case .connected: return "Подключено"
        case .reconnecting: return "Переподключение…"
        case .disconnecting: return "Отключение…"
        case .error: return accessDenied ? "Доступ закрыт" : "Не удалось подключиться"
        }
    }
    var statusSubtitle: String {
        guard let server = selectedServer else {
            if let blocked = state.subscriptions.first(where: { Account.blocked($0) }), let reason = Account.reason(blocked) { return "Подписка не даёт серверов: " + reason }
            return "Считайте QR-код подписки или вставьте ссылку"
        }
        var parts = [server.name]
        if let report = report, sessionLive, !report.transport.isEmpty {
            parts.append((report.fellBack ? (report.transport == "http2" ? "HTTP/3 → " : "HTTP/2 → ") : "") + Server.transportTitle(report.transport))
        } else { parts.append(Server.transportTitle(server.isAuto ? "auto" : server.effectiveTransport)) }
        if state.selectedRuleSet.routing.mode == "selective" { parts.append("выборочно") }
        return parts.joined(separator: " · ")
    }
    var buttonTitle: String {
        switch view {
        case .noProfile: return "Добавить сервер"
        case .idle: return "Подключиться"
        case .error: return "Повторить"
        case .connecting: return "Отменить"
        default: return "Отключиться"
        }
    }
    var sessionClock: String { report?.connectedAt.map { SessionStats.duration(Int64(now.timeIntervalSince($0))) } ?? "—" }
    var ipCaption: String { view == .connected && state.selectedRuleSet.routing.mode != "selective" ? "IP VPN" : "Ваш IP" }
    var ipText: String {
        switch ip {
        case .loading, .unknown: return "проверяю…"
        case .failed: return "не удалось проверить"
        case .known(let value): return value.text
        }
    }

    func refreshIp(after delay: Double = 0) {
        guard vpn != nil, !state.hidePublicIp else { return }
        ip = .loading
        Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            do { ip = .known(try await Net.publicIp()) } catch { ip = .failed }
        }
    }

    /// With the VPN on, the app's own requests go through it and would measure the way through the server.
    func checkPings() {
        guard vpn != nil, !pinging, !isActive, !state.servers.isEmpty else { return }
        pinging = true
        let servers = state.servers
        Task {
            await withTaskGroup(of: (String, Int?).self) { group in
                for server in servers {
                    let profile = server.toProfile()
                    group.addTask { (server.id, await TlsPing.measure(host: profile.endpoint.host, port: profile.endpoint.port, name: profile.hostname)) }
                }
                for await (id, milliseconds) in group { pings.updateValue(milliseconds, forKey: id) }
            }
            pinging = false
        }
    }

    // MARK: Choices

    func select(server id: String) {
        guard id != state.selectedServerId, change({ try $0.selectServer(id) }) else { return }
        if view == .error { view = .idle; errorText = nil }
        applyIfActive("Переключаю на «" + (selectedServer?.name ?? "") + "»…")
    }
    func select(ruleSet id: String) {
        guard id != state.selectedRuleSetId, change({ try $0.selectRuleSet(id) }) else { return }
        applyIfActive("Применяю набор правил…")
    }
    func setTransport(_ value: String?, for id: String) {
        guard let server = state.servers.first(where: { $0.id == id }), server.chosenTransport != value else { return }
        if change({ try $0.updateServer(id) { $0.chosenTransport = value; $0.autoTransport = nil; $0.autoFallbackAt = nil } }), id == state.selectedServerId {
            applyIfActive("Меняю транспорт…")
        }
    }
    func save(ruleSet id: String, name: String, routing: Routing) -> Bool {
        let ok = change { state in
            if name != state.ruleSets.first(where: { $0.id == id })?.name { try state.renameRuleSet(id, name) }
            try state.updateRuleSet(id, routing)
        }
        if ok && id == state.selectedRuleSet.id { applyIfActive("Применяю правила…") }
        return ok
    }
    func setDns(_ servers: [String]) { if change({ $0.dnsServers = servers }) { applyIfActive("Применяю DNS…") } }
    func setKillSwitch(_ on: Bool) { if change({ $0.killSwitch = on }) { applyIfActive("Применяю настройки…") } }
    func setAntiDpi(_ on: Bool) { if change({ $0.antiDpi = on }) { applyIfActive("Применяю настройки…") } }
    func setAlwaysOn(_ on: Bool) {
        guard change({ $0.autoConnect = on }) else { return }
        // While disconnected it only waits for the next connection.
        if !on || view == .connected { Task { await vpn?.setOnDemand(on) } }
    }
    func setShowIp(_ on: Bool) { if change({ $0.hidePublicIp = !on }) { refreshIp() } }

    // MARK: Servers and subscriptions

    /// A subscription link, a tt:// link or a TOML profile: pasted, scanned or opened from another app.
    @discardableResult
    func add(text raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { say("Нет ссылки подписки."); return false }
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
        } catch { say((error as? FormatError)?.message ?? "Не удалось импортировать профиль."); return false }
    }
    @discardableResult
    func finishAdd(_ server: Server, _ choice: DuplicateChoice) -> Bool {
        pendingDuplicate = nil
        guard change({ try $0.addServer(server, choice) }) else { return false }
        say("Сервер «" + server.name + "» добавлен.")
        applyIfActive("Переключаю на «" + server.name + "»…")
        checkPings()
        return true
    }
    func remove(server id: String) {
        if isActive && id == state.selectedServerId { say("Сначала отключитесь от этого сервера."); return }
        change { try $0.removeServer(id) }
    }
    func remove(subscription id: String) {
        let connected = isActive ? state.selectedServerId : nil
        change { try $0.removeSubscription(id, connectedServerId: connected) }
    }

    func refresh(subscription id: String, announce: Bool) {
        guard vpn != nil, let subscription = state.subscriptions.first(where: { $0.id == id }), !refreshing.contains(id) else { return }
        refreshing.insert(id)
        Task {
            defer { refreshing.remove(id) }
            do {
                let feed = try SubscriptionFeed.parse(try await Net.subscription(subscription.url))
                var result = FeedResult()
                let connected = isActive ? state.selectedServerId : nil
                guard change({ result = try $0.applyFeed(id, feed, connectedServerId: connected) }) else { return }
                let current = state.subscriptions.first { $0.id == id }
                if announce {
                    if feed.servers.isEmpty, let reason = current.flatMap({ Account.reason($0) }) { say("Подписка не даёт серверов: " + reason + ".") }
                    else { say(result.added > 0 ? "Добавлено серверов: \(result.added)." : "Подписка обновлена.") }
                }
                if result.currentChanged || (result.settingsChanged && state.subscription(of: selectedServer)?.id == id) { applyIfActive("Администратор изменил настройки, применяю…") }
                if result.added > 0 { checkPings() }
                warnAboutAccess(current)
            } catch {
                let why = (error as? FormatError)?.message ?? error.localizedDescription
                change { $0.setSubscriptionError(id, why) }
                if announce { say("Не удалось загрузить подписку: " + why) }
            }
        }
    }

    /// Once a day: the access ends within three days or the monthly traffic is almost used up.
    private func warnAboutAccess(_ subscription: Subscription?) {
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        guard let subscription = subscription, subscription.warnedOn != today, let text = Account.warning(subscription, now: Date()) else { return }
        change { state in if let i = state.subscriptions.firstIndex(where: { $0.id == subscription.id }) { state.subscriptions[i].warnedOn = today } }
        say(text)
    }
}

#if DEBUG
extension AppModel {
    /// Made-up data for the simulator screenshots: `--demo home|connected|error|servers|rules|settings|empty`.
    convenience init(demo page: String) {
        var state = ClientState()
        if page != "empty", let subscription = try? state.addSubscription("https://panel.example.com/sub/demo-token") {
            var feed = SubscriptionFeed()
            feed.name = "Netlane"; feed.accountStatus = "active"; feed.expiresAt = Account.formatDate(Date().addingTimeInterval(24 * 86400))
            feed.quotaBytes = 50 << 30; feed.quotaUsedBytes = 13_314_398_617
            for (i, entry) in [("NL", "Амстердам"), ("DE", "Франкфурт"), ("FI", "Хельсинки")].enumerated() {
                var server = Server()
                server.name = entry.1; server.country = entry.0; server.remoteId = "node\(i)"
                server.hostname = "vpn\(i).example.com"; server.address = server.hostname + ":443"; server.username = "demo"; server.password = "demo-password-123"
                feed.servers.append(server)
            }
            var set = RuleSet()
            set.remoteId = "work"; set.name = "Рабочие сервисы"; set.routing = Routing(mode: "selective", destinations: ["example.com", "*.example.org"])
            feed.ruleSets = [set]
            _ = try? state.applyFeed(subscription.id, feed, connectedServerId: nil)
            if let first = state.servers.first { try? state.updateServer(first.id) { $0.chosenTransport = "auto" } }
        }
        self.init(state: state)
        view = state.selectedServer == nil ? .noProfile : .idle
        tab = Tab(rawValue: page) ?? .home
        ip = .known(PublicIp(address: "203.0.113.24", country: "NL"))
        for (i, server) in state.servers.enumerated() { pings.updateValue([38, 47, nil][i % 3], forKey: server.id) }
        if page == "error" { view = .error; errorText = "HTTP/3 и HTTP/2 — соединение не установлено." }
        if page == "connected" {
            view = .connected; countersLive = true
            var report = TunnelReport()
            report.transport = "http3"; report.connectedAt = now.addingTimeInterval(-2537); report.received = 1_932_735_283; report.sent = 220_200_960
            self.report = report
            downHistory = (0..<60).map { 900_000 + 700_000 * sin(Double($0) / 5) }
            upHistory = (0..<60).map { 120_000 + 80_000 * sin(Double($0) / 7 + 1) }
            downRate = downHistory[59]; upRate = upHistory[59]
        }
    }
}
#endif
