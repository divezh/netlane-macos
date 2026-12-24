import SwiftUI
import NetlaneCore

struct ServersView: View {
    @EnvironmentObject var model: AppModel
    @State private var removing: Subscription?

    var body: some View {
        Page(title: "Серверы") {
            ForEach(model.state.subscriptions) { subscription in
                Card(title: "Подписка «" + subscription.displayName + "»") {
                    details(subscription)
                    ForEach(model.state.servers.filter { $0.subscriptionId == subscription.id }) { server in Hairline(); row(server, own: false) }
                }
            }
            let own = model.state.servers.filter { $0.subscriptionId == nil }
            if !own.isEmpty {
                Card(title: "Добавлены вручную") {
                    ForEach(Array(own.enumerated()), id: \.element.id) { index, server in
                        if index > 0 { Hairline() }
                        row(server, own: true)
                    }
                }
            }
            Button("Добавить подписку или сервер") { model.showAdd = true }.buttonStyle(MainButtonStyle(stops: true))
        }
        .confirmationDialog("Удалить подписку?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { subscription in
            Button("Удалить подписку и её серверы", role: .destructive) { model.remove(subscription: subscription.id) }
        } message: { subscription in Text("«" + subscription.displayName + "»: её серверы и наборы правил исчезнут из списка.") }
    }

    private func details(_ subscription: Subscription) -> some View {
        let busy = model.refreshing.contains(subscription.id), level = Account.level(subscription, now: model.now)
        let updated = subscription.updatedDate.map { "Обновлена " + SessionStats.ago(model.now.timeIntervalSince($0)) } ?? "Ещё не загружена"
        return VStack(alignment: .leading, spacing: 8) {
            if let details = Account.details(subscription) { Text(details).font(.footnote).foregroundColor(level == .normal ? Theme.muted : Theme.level(level)) }
            Text(busy ? "Обновляется…" : updated).font(.footnote).foregroundColor(Theme.faint)
            if let error = subscription.lastError { Text(error).font(.footnote).foregroundColor(Theme.danger) }
            HStack(spacing: 24) {
                Button("Обновить") { model.refresh(subscription: subscription.id, announce: true) }.disabled(busy)
                Button("Удалить", role: .destructive) { removing = subscription }
            }
            .font(.subheadline).padding(.top, 2)
        }
        .padding(14)
    }

    private func row(_ server: Server, own: Bool) -> some View {
        HStack(spacing: 12) {
            Text(ServerName.flag(server.country) ?? "🌐").font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name).font(.subheadline).foregroundColor(server.orphaned ? Theme.faint : Theme.ink).lineLimit(1)
                Text(server.hostname).font(.caption).foregroundColor(Theme.faint).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Menu(server.isAuto ? "Авто" : Server.transportTitle(server.effectiveTransport)) {
                Button("Как в профиле (" + Server.transportTitle(server.transport) + ")") { model.setTransport(nil, for: server.id) }
                Button("Авто") { model.setTransport("auto", for: server.id) }
                Button("HTTP/2") { model.setTransport("http2", for: server.id) }
                Button("HTTP/3") { model.setTransport("http3", for: server.id) }
                if own { Divider(); Button("Удалить сервер", role: .destructive) { model.remove(server: server.id) } }
            }
            .font(.subheadline)
        }
        .padding(.horizontal, 14).frame(minHeight: 54)
    }
}
