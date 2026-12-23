import Foundation

/// «Что попробовать» under an error: advice that fits what went wrong, not the same list for every
/// error (a subscription that does not load has nothing to do with the transport).
public enum FailureKind: CaseIterable, Sendable { case other, subscription, accessDenied, connection, unreachable, fakeDns }

public enum Hints {
    public static func classify(_ message: String?, accessDenied: Bool) -> FailureKind {
        if accessDenied { return .accessDenied }
        let text = message ?? ""
        if text == FakeDns.failedText { return .fakeDns }
        if text.range(of: "подписк", options: .caseInsensitive) != nil, text.contains("не ответил") || text.contains("недоступ") || text.contains("не загрузил") { return .subscription }
        if message == nil || text.range(of: "соединение не установлено", options: .caseInsensitive) != nil || text.hasPrefix("Соединение прервано") { return .connection }
        return .other
    }

    /// The tunnel did not come up and the subscription, a plain HTTPS request without the VPN, gets no answer
    /// either: this network does not reach our servers, another location or transport will not help.
    public static func with(subscriptionError: String?, _ kind: FailureKind) -> FailureKind {
        kind == .connection && subscriptionError != nil && classify(subscriptionError, accessDenied: false) == .subscription ? .unreachable : kind
    }

    public static func tips(_ kind: FailureKind) -> [String] {
        switch kind {
        case .subscription: return ["Подключитесь через другую сеть, например раздачу с телефона: из этой сети сервер подписки недоступен.",
                                    "Перезагрузите роутер — у провайдера сменится IP.",
                                    "Выключите другой VPN или прокси, если он запущен."]
        case .accessDenied: return ["Проверьте срок доступа и остаток трафика на странице «Серверы».",
                                    "Обновите подписку: доступ мог измениться.",
                                    "Если не помогло — обратитесь к администратору."]
        case .connection: return ["Выберите другую локацию.",
                                  "Смените транспорт: HTTP/2, если сеть режет UDP.",
                                  "Перезагрузите роутер или подключитесь через другую сеть.",
                                  "Обновите подписку: адрес сервера мог измениться."]
        case .unreachable: return ["Не отвечает и сервер подписки: из этой сети наши серверы недоступны.",
                                   "Проверьте, открываются ли другие сайты.",
                                   "Выключите роутер на 7 минут и включите: обычно провайдер выдаёт новый IP.",
                                   "Или подключитесь через раздачу с телефона."]
        case .fakeDns: return ["Выключите другой VPN или прокси.",
                               "Или переключите в нём DNS с fake-ip на обычный режим.",
                               "Затем подключитесь ещё раз."]
        case .other: return ["Повторите через несколько секунд.",
                             "Перезапустите Netlane.",
                             "Если повторяется — откройте «Журнал» и передайте его в поддержку."]
        }
    }

    /// The transport menu helps only when the tunnel itself did not come up.
    public static func offersTransport(_ kind: FailureKind) -> Bool { kind == .connection }
}
