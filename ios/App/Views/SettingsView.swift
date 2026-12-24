import SwiftUI
import NetlaneCore

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var dns = ""
    @State private var dnsProblem: String?

    var body: some View {
        Page(title: "Настройки") {
            Card(title: "Защита") {
                #if !NETLANE_TEST_APP
                SwitchRow(title: "Всегда включён", detail: "iPhone сам держит VPN включённым, в том числе после перезагрузки. Начинает действовать после первого удачного подключения.",
                          isOn: model.state.autoConnect, set: { model.setAlwaysOn($0) })
                Hairline()
                SwitchRow(title: "Kill Switch", detail: "Не выпускает трафик мимо VPN, пока туннель переподключается. Только в режиме «весь трафик через VPN».",
                          isOn: model.state.killSwitch, set: { model.setKillSwitch($0) })
                Hairline()
                #endif
                SwitchRow(title: "Anti-DPI", detail: "Дополнительные меры против распознавания VPN. Включайте при обрывах и блокировках.",
                          isOn: model.state.antiDpi, set: { model.setAntiDpi($0) })
            }
            dnsCard
            Card(title: "Конфиденциальность") {
                SwitchRow(title: "Показывать внешний IP", detail: "Узнавать адрес и страну через cloudflare.com, чтобы показать на главной, как вас видят сайты.",
                          isOn: !model.state.hidePublicIp, set: { model.setShowIp($0) })
            }
            Card(title: "О программе") {
                NavigationLink { LogView() } label: {
                    Row(title: "Журнал") { Image(systemName: "chevron.right").font(.caption).foregroundColor(Theme.faint) }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Hairline()
                Row(title: "Версия") { Text(AppModel.version).font(.subheadline).foregroundColor(Theme.ink) }
                Hairline()
                Row(title: "Движок") { Text("TrustTunnel " + EngineSpec.version).font(.subheadline).foregroundColor(Theme.ink) }
                Hairline()
                NavigationLink { LicensesView() } label: {
                    Row(title: "Лицензии") { Image(systemName: "chevron.right").font(.caption).foregroundColor(Theme.faint) }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .onAppear { dns = model.state.dnsServers.joined(separator: "\n") }
    }

    private var dnsCard: some View {
        let effective = model.state.effectiveDns(for: model.selectedServer)
        return Card(title: "DNS для VPN") {
            VStack(alignment: .leading, spacing: 10) {
                if effective.managed {
                    Text("Для выбранного сервера DNS задаёт администратор: " + effective.servers.joined(separator: ", ") + ". Список ниже действует для серверов, добавленных вручную.")
                        .font(.footnote).foregroundColor(Theme.muted)
                }
                TextEditor(text: $dns)
                    .font(.system(.footnote, design: .monospaced)).scrollContentBackground(.hidden)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).frame(height: 84)
                    .padding(6).background(RoundedRectangle(cornerRadius: 10).fill(Theme.ground))
                Text(dnsProblem ?? "По одному в строке: 1.1.1.1, tls://dns.example или https://dns.example/dns-query. Пусто — стандартный DNS.")
                    .font(.footnote).foregroundColor(dnsProblem == nil ? Theme.faint : Theme.danger)
                Button("Сохранить DNS") {
                    do { let servers = try DnsSettings.parse(dns); dnsProblem = nil; model.setDns(servers) }
                    catch { dnsProblem = (error as? FormatError)?.message ?? error.localizedDescription }
                }
                .font(.subheadline)
            }
            .padding(14)
        }
    }
}

/// The journal of the extension: the last part on the screen, the whole file to send.
struct LogView: View {
    @State private var text = ""

    var body: some View {
        ScrollView {
            Text(text.isEmpty ? "Журнал пуст: VPN ещё не включали." : text)
                .font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.muted)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
        .background(Theme.ground.ignoresSafeArea())
        .navigationTitle("Журнал").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { load() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Обновить")
                if let file = Shared.log, !text.isEmpty { ShareLink(item: file) }
            }
        }
        .task { load() }
        .preferredColorScheme(.dark)
    }

    private func load() {
        guard let file = Shared.log, let data = try? Data(contentsOf: file) else { return }
        text = String(decoding: data.suffix(60_000), as: UTF8.self)
    }
}

struct LicensesView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Netlane — лицензия MIT.").font(.subheadline).foregroundColor(Theme.ink)
                Text("Движок — TrustTunnel Client, © AdGuard Software Limited, Apache License 2.0. Собран из исходников с изменениями Netlane.").font(.subheadline).foregroundColor(Theme.ink)
                Link("github.com/TrustTunnel/TrustTunnelClient", destination: URL(string: "https://github.com/TrustTunnel/TrustTunnelClient")!).font(.footnote)
                Link("github.com/divezh/netlane-macos", destination: URL(string: "https://github.com/divezh/netlane-macos")!).font(.footnote)
                if let file = Bundle.main.url(forResource: "ENGINE-LICENSE", withExtension: "txt"), let text = try? String(contentsOf: file, encoding: .utf8) {
                    Text(text).font(.system(size: 10, design: .monospaced)).foregroundColor(Theme.faint)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        .background(Theme.ground.ignoresSafeArea())
        .navigationTitle("Лицензии").navigationBarTitleDisplayMode(.inline)
    }
}
