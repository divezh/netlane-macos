import Foundation
import NetworkExtension
import VpnClientFramework
import NetlaneCore

/// One session of the engine: the transports of «Авто» in turn, recovery, counters and the report. It runs in the
/// packet tunnel; the test app (TestApp/) runs the same code in the app itself, behind a local SOCKS proxy.
final class EngineSession {
    enum Listener { case tunnel(NEPacketTunnelFlow), local(ViaProxy) }
    /// Called on the session's queue.
    struct Events {
        let connected: @Sendable () -> Void
        let recovering: @Sendable () -> Void
        let ended: @Sendable (String) -> Void
    }
    /// The engine's session states (VpnSessionState in vpn.h).
    private enum Phase: Int { case disconnected, connecting, connected, waitingRecovery, recovering, waitingForNetwork }

    /// Everything here lives on this queue; the engine calls back from its own threads.
    private let queue: DispatchQueue
    private let events: Events
    private var order: TunnelOrder?
    private var listener: Listener?
    private var client: VpnClient?
    /// Grows with every dial: late events of an engine that is already stopped are told apart by it.
    private(set) var dial = 0
    private var attempt = 0
    private var deadline: DispatchWorkItem?
    private var report = TunnelReport()
    /// Bytes of the engines this session has already replaced.
    private var before: (received: Int64, sent: Int64) = (0, 0)

    init(queue: DispatchQueue, events: Events) { self.queue = queue; self.events = events }

    var isRunning: Bool { client != nil }
    func sleep() { client?.notify_sleep() }
    func wake() { client?.notify_wake() }

    /// A new session: nothing is left of the previous one.
    func reset() {
        report = TunnelReport(); before = (0, 0)
        let system = ProcessInfo.processInfo.operatingSystemVersion
        TunnelLog.write("Netlane " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") + ", iOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion), engine " + EngineSpec.version)
    }

    /// Dials the server of the order, whose address is already an IP. A running engine is replaced.
    func run(_ order: TunnelOrder, _ listener: Listener) {
        stop()
        self.order = order; self.listener = listener
        report.serverId = order.serverId; report.error = nil; report.accessDenied = false
        TunnelLog.write("server " + order.profile.hostname + " (" + order.profile.address + "), transports " + order.transports.joined(separator: ", ") + ", mode " + order.profile.routing.mode)
        connect(0)
    }

    func currentReport() -> TunnelReport { count(); return report }

    /// The user ends the session: the report stays without an error.
    func close() {
        stop()
        report.endedAt = Date()
        Shared.saveReport(report)
        TunnelLog.flush()
    }

    func finish(_ error: String) {
        TunnelLog.write(error, "ERROR")
        stop()
        report.error = error; report.endedAt = Date()
        Shared.saveReport(report)
        TunnelLog.flush()
        events.ended(error)
    }

    func stop() {
        dial += 1
        deadline?.cancel(); deadline = nil
        guard let client = client else { return }
        self.client = nil
        client.stop()
        before.received += Int64(clamping: client.receivedBytes); before.sent += Int64(clamping: client.sentBytes)
        count()
    }

    private func count() {
        report.received = before.received + Int64(clamping: client?.receivedBytes ?? 0)
        report.sent = before.sent + Int64(clamping: client?.sentBytes ?? 0)
    }

    private func connect(_ index: Int) {
        guard let order = order, let listener = listener else { return }
        attempt = index; dial += 1
        let current = dial, transport = order.transports[index]
        report.transport = transport; report.fellBack = index > 0
        TunnelLog.write("connect " + transport)
        do {
            let config: String
            switch listener {
            case .tunnel: config = try order.profile.tunnelConfig(transport: transport)
            case .local(let proxy): config = try order.profile.localConfig(transport: transport, proxy: proxy)
            }
            guard let client = VpnClient(config: config, connectionInfoHandler: { _ in }, stateChangeHandler: { [weak self] state in
                self?.queue.async { self?.changed(Phase(rawValue: Int(state)), of: current) }
            }) else { throw FormatError("Движок не принял настройки сервера.") }
            self.client = client
            // A network that silently drops UDP must not hold «Авто» on HTTP/3; the last transport gets more time.
            let last = index + 1 == order.transports.count
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.dial == current else { return }
                TunnelLog.write(transport + ": no connection in time", "WARN")
                self.next()
            }
            deadline = work
            queue.asyncAfter(deadline: .now() + (last ? 40 : 15), execute: work)
            let started: Bool
            switch listener {
            case .tunnel(let flow): started = client.start(flow, fallIntoRecovery: false)
            case .local: started = client.startLocalProxy()
            }
            if !started { next() }
        } catch { finish((error as? FormatError)?.message ?? error.localizedDescription) }
    }

    private func changed(_ phase: Phase?, of number: Int) {
        guard number == dial, let phase = phase, let client = client else { return }
        TunnelLog.write("state \(phase)" + (client.lastError.isEmpty ? "" : ": " + client.lastError))
        switch phase {
        case .connected:
            deadline?.cancel()
            if report.connectedAt == nil { report.connectedAt = Date() }
            report.error = nil
            Shared.clearReport()
            events.connected()
        case .disconnected:
            if client.accessDenied { report.accessDenied = true; finish(EngineEvent.accessDeniedText) }
            else if deadline?.isCancelled == false { next() }
            else { finish("Соединение прервано: " + (client.lastError.isEmpty ? "движок остановился." : client.lastError)) }
        case .waitingRecovery, .recovering, .waitingForNetwork:
            // The engine reconnects by itself; during the first attempts it is still «connecting».
            if deadline?.isCancelled != false { events.recovering() }
        case .connecting: break
        }
    }

    /// This transport did not connect: the next one of «Авто», or the end.
    private func next() {
        stop()
        guard let order = order else { return }
        if attempt + 1 < order.transports.count { connect(attempt + 1); return }
        finish(order.transports.map(Server.transportTitle).joined(separator: " и ") + " — соединение не установлено.")
    }
}
