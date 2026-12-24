import SwiftUI
import NetlaneCore

struct HomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                status
                #if NETLANE_TEST_APP
                TestCard()
                #endif
                if model.view == .error { ErrorCard() }
                if model.sessionLive { session }
                if !model.state.servers.isEmpty { LocationsCard(); connection }
                if !model.sessionLive && model.view != .error { lastSession }
            }
            .padding(16)
        }
        .background(Theme.ground.ignoresSafeArea())
    }

    private var status: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Circle().fill(Theme.dot(model.view)).frame(width: 12, height: 12)
                Text(model.statusTitle).font(.title2.weight(.semibold)).foregroundColor(Theme.ink)
            }
            .accessibilityElement(children: .combine)
            Text(model.statusSubtitle).font(.subheadline).foregroundColor(Theme.muted).multilineTextAlignment(.center)
            if let limits = model.state.tunnelLimits, model.selectedServer != nil {
                Text(limits).font(.footnote).foregroundColor(Theme.warning).multilineTextAlignment(.center)
            }
            Button(model.buttonTitle) { model.toggle() }
                .buttonStyle(MainButtonStyle(stops: model.isActive || model.view == .disconnecting))
                .disabled(model.view == .disconnecting)
                .padding(.top, 10)
        }
        .padding(.top, 24)
    }

    private var session: some View {
        Card(title: "Текущая сессия") {
            Row(title: "Время") { value(model.sessionClock) }
            #if !NETLANE_TEST_APP
            SpeedGraph(down: model.downHistory, up: model.upHistory, downRate: model.downRate, upRate: model.upRate, live: model.countersLive)
                .padding(.horizontal, 10)
            Row(title: "За сеанс") {
                value("↓ " + SessionStats.bytes(model.report?.received ?? 0) + "   ↑ " + SessionStats.bytes(model.report?.sent ?? 0))
            }
            #endif
        }
    }

    private var connection: some View {
        Card(title: "Подключение") {
            if !model.state.hidePublicIp {
                Button { model.refreshIp() } label: { Row(title: model.ipCaption) { value(model.ipText) } }.buttonStyle(.plain)
                Hairline()
            }
            Row(title: "Набор правил") {
                Menu(model.state.selectedRuleSet.name) {
                    ForEach(model.state.availableRuleSets) { set in
                        Button { model.select(ruleSet: set.id) } label: {
                            if set.id == model.state.selectedRuleSet.id { Label(set.name, systemImage: "checkmark") } else { Text(set.name) }
                        }
                    }
                }
                .font(.subheadline).lineLimit(1)
            }
            Hairline()
            if let server = model.selectedServer { Row(title: "Транспорт") { TransportPicker(server: server) } }
        }
    }

    @ViewBuilder private var lastSession: some View {
        if model.state.lastSessionEnd != nil {
            Card(title: "Последняя сессия") {
                Row(title: "Длительность") { value(SessionStats.duration(model.state.lastSessionSeconds)) }
                Hairline()
                Row(title: "Трафик") { value("↓ " + SessionStats.bytes(model.state.lastSessionDown) + "   ↑ " + SessionStats.bytes(model.state.lastSessionUp)) }
            }
        }
    }

    private func value(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundColor(Theme.ink).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
    }
}

/// «Авто»: HTTP/3 first and HTTP/2 if the network does not let it through.
struct TransportPicker: View {
    @EnvironmentObject var model: AppModel
    let server: Server
    var body: some View {
        Picker("Транспорт", selection: Binding(get: { server.isAuto ? "auto" : server.effectiveTransport }, set: { model.setTransport($0, for: server.id) })) {
            Text("Авто").tag("auto")
            Text("HTTP/2").tag("http2")
            Text("HTTP/3").tag("http3")
        }
        .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 220)
    }
}

private struct LocationsCard: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Локация").font(.footnote).foregroundColor(Theme.faint)
                Spacer()
                if model.pinging { ProgressView().controlSize(.small) }
                else if !model.isActive {
                    Button { model.checkPings() } label: { Image(systemName: "arrow.clockwise").font(.footnote).foregroundColor(Theme.faint).padding(6) }
                        .accessibilityLabel("Проверить пинг")
                }
            }
            .padding(.horizontal, 4).frame(height: 22)
            Card {
                ForEach(Array(model.state.servers.enumerated()), id: \.element.id) { index, server in
                    if index > 0 { Hairline() }
                    row(server)
                }
            }
        }
    }

    private func row(_ server: Server) -> some View {
        let selected = server.id == model.state.selectedServerId
        let checked = model.pings.keys.contains(server.id), milliseconds = model.pings[server.id] ?? nil
        return Button { model.select(server: server.id) } label: {
            HStack(spacing: 12) {
                Text(ServerName.flag(server.country) ?? "🌐").font(.title3)
                Text(server.name).font(.body.weight(selected ? .semibold : .regular)).foregroundColor(server.orphaned ? Theme.faint : Theme.ink).lineLimit(1)
                Spacer(minLength: 8)
                if checked {
                    Text(milliseconds.map { "\($0) мс" } ?? "нет ответа").font(.footnote).monospacedDigit()
                        .foregroundColor(Theme.ping(PingLevel.of(checked: true, milliseconds: milliseconds)))
                }
                Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundColor(Theme.accent).opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 14).frame(minHeight: 52)
            .background(selected ? Theme.selection : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ErrorCard: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Card(title: "Что случилось") {
            VStack(alignment: .leading, spacing: 10) {
                Text(model.errorText ?? "Соединение не установлено.").font(.subheadline).foregroundColor(Theme.ink)
                ForEach(PhoneHints.tips(model.failure), id: \.self) { tip in
                    Text("· " + tip).font(.footnote).foregroundColor(Theme.muted)
                }
                LogButton()
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
        }
    }
}

private struct LogButton: View {
    @State private var shown = false
    var body: some View {
        Button("Открыть журнал") { shown = true }.font(.footnote)
            .sheet(isPresented: $shown) { NavigationStack { LogView() } }
    }
}
