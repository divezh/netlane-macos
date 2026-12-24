import SwiftUI
import Network
import WebKit

/// Says what this build is, and opens sites through the engine: the only traffic the test app can carry.
struct TestCard: View {
    @EnvironmentObject var model: AppModel
    @State private var browsing = false

    var body: some View {
        Card(title: "Тестовая сборка") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Это не системный VPN. Через сервер идут только запросы самого Netlane и встроенный браузер, пока приложение открыто.")
                    .font(.footnote).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true)
                Button("Открыть браузер через VPN") { browsing = true }.font(.subheadline).disabled(model.view != .connected)
            }
            .padding(14)
        }
        .sheet(isPresented: $browsing) { BrowserView() }
    }
}

struct BrowserView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var typed = "https://www.cloudflare.com/cdn-cgi/trace"
    @State private var page = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextField("Адрес сайта", text: $typed)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).submitLabel(.go)
                    .onSubmit { page = URL(string: typed.contains("://") ? typed : "https://" + typed) }
                    .padding(12).background(Theme.card)
                if let proxy = VpnController.proxy, let page = page { WebPage(proxy: proxy, address: page) }
                else { Spacer(); Text("VPN отключён.").foregroundColor(Theme.muted); Spacer() }
            }
            .background(Theme.ground.ignoresSafeArea())
            .navigationTitle("Через VPN").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }
}

private struct WebPage: UIViewRepresentable {
    let proxy: ProxyConfiguration
    let address: URL

    func makeUIView(context: Context) -> WKWebView {
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [proxy]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        return WKWebView(frame: .zero, configuration: configuration)
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.shown != address else { return }
        context.coordinator.shown = address
        view.load(URLRequest(url: address))
    }
    func makeCoordinator() -> Shown { Shown() }
    final class Shown { var shown: URL? }
}
