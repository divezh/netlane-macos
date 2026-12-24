import SwiftUI
import NetlaneCore

@main
struct NetlaneApp: App {
    @StateObject private var model = NetlaneApp.makeModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { model.add(text: $0.absoluteString) }
                .onAppear { model.scene(active: true) }
                .onChange(of: phase) { model.scene(active: $0 == .active) }
        }
    }

    @MainActor
    private static func makeModel() -> AppModel {
        Net.userAgent = "Netlane/" + AppModel.version + " (iOS)"
        #if DEBUG
        // CI takes the simulator screenshots with it: made-up data, no VPN, no network.
        let arguments = ProcessInfo.processInfo.arguments
        if let i = arguments.firstIndex(of: "--demo"), i + 1 < arguments.count { return AppModel(demo: arguments[i + 1]) }
        #endif
        return AppModel()
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView(selection: $model.tab) {
            HomeView().tabItem { Label("Подключение", systemImage: "power") }.tag(AppModel.Tab.home)
            ServersView().tabItem { Label("Серверы", systemImage: "server.rack") }.tag(AppModel.Tab.servers)
            RulesView().tabItem { Label("Правила", systemImage: "arrow.triangle.branch") }.tag(AppModel.Tab.rules)
            SettingsView().tabItem { Label("Настройки", systemImage: "gearshape") }.tag(AppModel.Tab.settings)
        }
        .sheet(isPresented: $model.showAdd) { AddView() }
        .overlay(alignment: .top) {
            if let notice = model.notice {
                Text(notice)
                    .font(.footnote).foregroundColor(Theme.ink)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.raised))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.lineStrong))
                    .padding(.horizontal, 16).padding(.top, 4)
                    .onTapGesture { model.notice = nil }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.notice)
        .alert("Такой сервер уже есть", isPresented: Binding(get: { model.pendingDuplicate != nil }, set: { if !$0 { model.pendingDuplicate = nil } }), presenting: model.pendingDuplicate) { server in
            Button("Обновить доступ") { model.finishAdd(server, .update) }
            Button("Добавить копию") { model.finishAdd(server, .addCopy) }
            Button("Отмена", role: .cancel) {}
        } message: { server in Text(server.name) }
    }
}
