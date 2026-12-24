import SwiftUI
import AVFoundation
import NetlaneCore

/// The first thing a new user does: the camera on the panel's QR code, or the link from a message.
struct AddView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var camera = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Наведите камеру на QR-код из панели или вставьте ссылку, которую прислал администратор.")
                        .font(.subheadline).foregroundColor(Theme.muted)
                    scanner.frame(height: 280).frame(maxWidth: .infinity).clipShape(RoundedRectangle(cornerRadius: 14))
                    HStack(spacing: 10) {
                        TextField("https://…/sub/… или tt://…", text: $link)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .padding(12).background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line))
                        // The system's paste button reads the clipboard without asking for permission.
                        PasteButton(payloadType: String.self) { items in if let first = items.first { DispatchQueue.main.async { link = first } } }
                            .labelStyle(.iconOnly)
                    }
                    Button("Добавить") { add(link) }.buttonStyle(MainButtonStyle(stops: false)).disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(16)
            }
            .background(Theme.ground.ignoresSafeArea())
            .navigationTitle("Новая подписка").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
        .task {
            if camera == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                camera = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }

    @ViewBuilder private var scanner: some View {
        if camera == .authorized { QrScanner { add($0) } }
        else {
            ZStack {
                Theme.card
                Text(camera == .notDetermined ? "Разрешите доступ к камере, чтобы считать QR-код." : "Нет доступа к камере. Его можно включить в настройках iPhone, раздел Netlane.")
                    .font(.footnote).foregroundColor(Theme.faint).multilineTextAlignment(.center).padding(24)
            }
        }
    }

    private func add(_ text: String) {
        if model.add(text: text) { dismiss() }
    }
}

/// The back camera reading QR codes. A code is reported once until another one comes into view.
struct QrScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> Scanner { Scanner(found: found) }
    func updateUIViewController(_ controller: Scanner, context: Context) {}

    final class Scanner: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "netlane.camera")
        private let found: (String) -> Void
        private var preview: AVCaptureVideoPreviewLayer?
        private var last = ""

        init(found: @escaping (String) -> Void) { self.found = found; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { return nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            let output = AVCaptureMetadataOutput()
            guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input), session.canAddOutput(output) else { return }
            session.addInput(input); session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            view.layer.addSublayer(layer)
            preview = layer
        }
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); preview?.frame = view.bounds }
        // startRunning blocks until the camera is up.
        override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); queue.async { [session] in session.startRunning() } }
        override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); queue.async { [session] in session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, text != last else { return }
            last = text
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            found(text)
        }
    }
}
