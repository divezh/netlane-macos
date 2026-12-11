import SwiftUI
import NetlaneCore

/// «Подключение»: status and the big button in the middle, the locations under them, and the
/// «Подключение» block on the right. Both columns stay where they are in every state.
/// As on Windows, the spare height of a tall window goes above and below the content, not only below it.
struct HomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 28) {
                VStack(spacing: 0) {
                    StatusBlock()
                    LocationTable().padding(.top, 22)
                }
                .frame(minWidth: 340, idealWidth: 360, maxWidth: 400)
                // Both states are laid out and the hidden one only made invisible, so the column is as
                // tall as the taller of them and failing or connecting never moves the page.
                ZStack(alignment: .topLeading) {
                    ConnectionBlock().shown(model.view != .error)
                    ErrorBlock().shown(model.view == .error)
                }
                .frame(width: 276)
                .padding(.top, 14)
            }
            .padding(.horizontal, 24).padding(.vertical, 26)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, 24)
            HStack {
                Text("v" + AppInfo.version)
                Spacer()
                if model.settingsPending {
                    Text("Новые правила или DNS")
                    Button("Переподключиться и применить") { model.applyNetworkSettings() }
                }
            }
            .font(.system(size: 11)).foregroundColor(Theme.faint)
            .padding(.horizontal, 26).frame(height: 32)
        }
    }
}

private struct StatusBlock: View {
    @EnvironmentObject var model: AppModel
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    if model.view == .connected { Circle().fill(Theme.protected.opacity(0.2)).frame(width: 20, height: 20) }
                    Circle().fill(Theme.dot(model.view)).frame(width: 10, height: 10)
                }
                .frame(width: 20, height: 20)
                Text(model.statusTitle).font(.system(size: 24, weight: .semibold)).foregroundColor(Theme.ink)
            }
            .help(model.statusHint)
            Text(model.statusSubtitle)
                .font(.system(size: 12)).foregroundColor(model.view == .error ? Theme.danger : Theme.muted)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            if let note = model.routeNote {
                Text(note)
                    .font(.system(size: 12)).foregroundColor(Theme.warning)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            mainButton
                .disabled(model.view == .disconnecting)
                .keyboardShortcut(.defaultAction)
                .frame(width: 240)
                .padding(.top, 18)
            Text(model.sessionLine ?? " ")
                .font(.system(size: 11)).foregroundColor(Theme.muted).monospacedDigit()
                .padding(.top, 14)
        }
        .frame(maxWidth: .infinity)
    }

    /// Connect is the accent button; every way of stopping is the calm outlined one.
    @ViewBuilder private var mainButton: some View {
        if stopping {
            Button(action: { model.toggle() }) { Text(buttonTitle) }
                .buttonStyle(StopButtonStyle(hovering: hovering))
                .onHover { hovering = $0 }
        } else {
            Button(action: { model.toggle() }) { Text(buttonTitle) }
                .buttonStyle(PrimaryButtonStyle())
        }
    }

    private var stopping: Bool {
        let active: [ConnectionView] = [.connecting, .connected, .reconnecting, .killSwitch, .disconnecting]
        return active.contains(model.view)
    }
    private var buttonTitle: String {
        switch model.view {
        case .noProfile: return "Добавить сервер"
        case .idle: return "Подключиться"
        case .error: return "Повторить"
        case .connecting: return "Отменить"
        default: return "Отключиться"
        }
    }
}

/// Locations: flag, name, transport, ping. A click selects (and switches a running VPN).
private struct LocationTable: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Локация").frame(maxWidth: .infinity, alignment: .leading)
                Text("Транспорт").frame(width: 84, alignment: .leading)
                Text("Пинг").frame(width: 46, alignment: .trailing)
                Button(action: { model.checkPings() }) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(model.pinging ? 360 : 0))
                        .animation(model.pinging ? .linear(duration: 1).repeatForever(autoreverses: false) : .default, value: model.pinging)
                }
                .buttonStyle(.plain).frame(width: 22).disabled(model.pinging || model.state.servers.isEmpty)
                .help(pingHint)
            }
            .font(.system(size: 11)).foregroundColor(Theme.faint)
            .padding(.horizontal, 12).frame(height: 26)
            Rectangle().fill(Theme.line).frame(height: 1)
            ScrollView(showsIndicators: model.state.servers.count > 6) {
                VStack(spacing: 2) {
                    ForEach(model.state.servers) { server in row(server) }
                    Button(action: { model.showAdd = true }) {
                        HStack(spacing: 6) {
                            Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.accent)
                            Text("Добавить подписку или сервер").font(.system(size: 12)).foregroundColor(Theme.muted)
                        }
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.lineStrong, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
                .padding(.top, 4)
            }
            // A ScrollView takes all the height it is offered; capped at its content, the page can be centred.
            .frame(maxHeight: contentHeight)
        }
    }

    /// Rows (34 + 2 spacing) and the dashed «Добавить» button.
    private var contentHeight: CGFloat { 4 + CGFloat(model.state.servers.count) * 36 + 32 }

    /// When the ping was checked lives in the tooltip of the refresh arrow, not as a line under the table.
    private var pingHint: String {
        if model.pinging { return "Проверяю пинг…" }
        guard let at = model.pingCheckedAt else { return "Проверить пинг всех серверов" }
        return "Пинг проверен " + SessionStats.ago(model.now.timeIntervalSince(at)) + ". Щёлкните, чтобы проверить ещё раз."
    }

    private func row(_ server: Server) -> some View {
        let selected = server.id == model.state.selectedServerId
        let ping = model.pings[server.id]
        let answered = ping?.milliseconds != nil
        let pingText: String = ping == nil ? "—" : answered ? "\(ping?.milliseconds ?? 0) мс" : "нет ответа"
        let level = PingLevel.of(checked: ping != nil, milliseconds: ping?.milliseconds)
        let mark = model.routeMarks[server.id]
        return Button(action: { model.select(server: server.id) }) {
            HStack(spacing: 0) {
                Text(ServerName.flag(server.country) ?? "🌐").font(.system(size: 16)).frame(width: 30, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    Text(server.name).font(.system(size: 13, weight: selected ? .semibold : .regular)).foregroundColor(server.orphaned ? Theme.faint : Theme.ink).lineLimit(1)
                    if let mark = mark {
                        // A route server of this session: what goes through it, and whether its tunnel works.
                        HStack(spacing: 4) {
                            Circle().fill(Theme.route(mark.state)).frame(width: 5, height: 5)
                            Text(mark.text).font(.system(size: 10)).foregroundColor(mark.state == .down ? Theme.danger : Theme.faint).lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(Server.transportTitle(server.isAuto ? "auto" : server.effectiveTransport)).font(.system(size: 12)).foregroundColor(Theme.muted).frame(width: 84, alignment: .leading)
                Text(pingText)
                    .font(.system(size: 12)).foregroundColor(Theme.ping(level)).monospacedDigit()
                    .frame(width: 68, alignment: .trailing)
            }
            .padding(.horizontal, 12).frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Theme.selection : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([model.lastAttempt[server.id], ping?.detail].compactMap { $0 }.joined(separator: "\n"))
        .contextMenu {
            Button("Проверить пинг") { model.checkPings() }
            Button("Открыть «Серверы»") { model.page = .servers }
        }
    }
}

/// The right column: how the session is set up, and its speed while it runs.
private struct ConnectionBlock: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionTitle(text: "Подключение")
            row("Ваш IP") {
                let line = model.ipLine
                Button(action: { if line.canRetry { model.refreshIp() } }) {
                    Text(line.text).font(.system(size: 12)).foregroundColor(Theme.muted).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain).help(line.hint)
            }
            row("Набор правил") {
                DropdownButton(title: model.state.selectedRuleSet.name) {
                    let selected = model.state.selectedRuleSet.id
                    var items: [DropdownItem] = model.state.availableRuleSets.map { set in
                        .item(set.name, checked: set.id == selected) { model.select(ruleSet: set.id) }
                    }
                    items.append(.separator)
                    items.append(.item("Настроить наборы…") { model.page = .rules })
                    return items
                }
                .frame(maxWidth: 170, alignment: .trailing)
                .help("Набор правил маршрутизации. Переключение во время работы VPN переподключает его.")
            }
            if let server = model.selectedServer {
                row("Транспорт") {
                    SegmentedChoice(options: [Choice("auto", "Авто"), Choice("http2", "HTTP/2"), Choice("http3", "HTTP/3")],
                                    selected: server.isAuto ? "auto" : server.effectiveTransport) { model.setTransport($0, for: server.id) }
                        .frame(width: 192)
                        .help("Авто: сначала HTTP/3, а если сеть его не пропускает — HTTP/2; запасной HTTP/2 держится 6 часов, потом снова пробуется HTTP/3. HTTP/3 (QUIC, UDP) ровнее для звонков и видео, HTTP/2 (TCP) — если сеть режет UDP. Во время работы VPN переключение переподключает его.")
                }
            }
            // Kill Switch and DNS are set once and live in «Настройки».
            Rectangle().fill(Theme.line).frame(height: 1)
            // Laid out in every state (only hidden when idle), so the page keeps its place on connect.
            SpeedGraph(down: model.downHistory, up: model.upHistory, downRate: model.downRate, upRate: model.upRate, totals: model.sessionTotals)
                .padding(.top, 12)
                .shown(model.view == .connected || model.view == .reconnecting)
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title).font(.system(size: 13)).foregroundColor(Theme.ink)
            Spacer(minLength: 8)
            content()
        }
        .frame(height: 36)
    }
}

/// Instead of the right column when the connection failed: what happened and what to try.
private struct ErrorBlock: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(text: "Что случилось")
            Text(model.errorText ?? "Соединение не установлено.").font(.system(size: 12)).foregroundColor(Theme.ink).fixedSize(horizontal: false, vertical: true)
            Text("Что попробовать").font(.system(size: 11)).foregroundColor(Theme.faint).padding(.top, 4)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(["Обновите подписку: доступ или адрес сервера могли измениться.", "Смените транспорт: HTTP/2, если сеть режет UDP.", "Выберите другую локацию.", "Проверьте срок доступа и остаток трафика на странице «Серверы»."], id: \.self) { tip in
                    Text("· " + tip).font(.system(size: 12)).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let last = model.log.last(where: { $0.isError }) {
                Text(last.text).font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.danger).lineLimit(4).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card))
            }
            HStack(spacing: 8) {
                if let server = model.selectedServer {
                    DropdownButton(title: "Сменить транспорт") {
                        [.item("Авто", checked: server.isAuto) { model.setTransport("auto", for: server.id) },
                         .item("HTTP/2", checked: !server.isAuto && server.effectiveTransport == "http2") { model.setTransport("http2", for: server.id) },
                         .item("HTTP/3", checked: !server.isAuto && server.effectiveTransport == "http3") { model.setTransport("http3", for: server.id) }]
                    }
                }
                Spacer()
                Button("Журнал") { model.page = .log }.buttonStyle(LinkButtonStyle())
            }
            .padding(.top, 2)
        }
    }
}

private extension View {
    /// Keeps the view in the layout but invisible and out of reach of the mouse, keyboard and VoiceOver.
    func shown(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible).disabled(!visible)
    }
}
