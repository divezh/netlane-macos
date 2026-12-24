import Foundation
import NetlaneCore

// Shared with the iPhone app (ios/project.yml): Foundation and Network only.

/// HTTPS requests of the app: subscriptions, the public IP and the update channel.
enum Net {
    /// «Netlane/X.Y.Z (macOS)»; the iPhone app puts its own.
    static var userAgent = AppInfo.userAgent
    /// The iPhone test app sends the requests through its own proxy; the others add nothing.
    static var configure: (URLSessionConfiguration) -> Void = { _ in }

    /// No cookies, no cache, no redirects for subscriptions (a redirect could send the token elsewhere).
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    static func makeSession(redirects: Bool, timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout; configuration.timeoutIntervalForResource = timeout * 2
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        configure(configuration)
        return URLSession(configuration: configuration, delegate: redirects ? nil : NoRedirect(), delegateQueue: nil)
    }

    static func subscription(_ address: String) async throws -> String {
        guard let url = URL(string: address) else { throw FormatError("Неверный адрес подписки.") }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = makeSession(redirects: false, timeout: 15)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { throw FormatError("Подписка не найдена: ссылку перевыпустили в панели или она неверна.") }
            if code != 200 { throw FormatError("Сервер подписки ответил \(code).") }
            if data.count > 256 * 1024 { throw FormatError("Ответ подписки слишком большой.") }
            return String(decoding: data, as: UTF8.self)
        } catch let error as FormatError { throw error }
        catch let error as URLError where error.code == .timedOut { throw FormatError("Сервер подписки не ответил за 15 секунд.") }
        catch { throw FormatError("Сервер подписки недоступен: " + error.localizedDescription) }
    }

    static func text(_ address: String, accept: String? = nil, timeout: TimeInterval = 15) async throws -> String {
        guard let url = URL(string: address) else { throw FormatError("Неверный адрес.") }
        var request = URLRequest(url: url)
        if let accept = accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let session = makeSession(redirects: true, timeout: timeout)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 { throw FormatError("Сервер ответил \(code).") }
        if data.count > 2 << 20 { throw FormatError("Ответ слишком большой.") }
        return String(decoding: data, as: UTF8.self)
    }

    static func publicIp() async throws -> PublicIp {
        try PublicIp.parse(try await text(PublicIp.traceUrl, timeout: 8))
    }
}
