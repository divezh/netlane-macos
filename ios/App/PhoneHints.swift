import NetlaneCore

/// «Что попробовать» in the words of a phone. The kinds of failure are shared with the desktop clients (Hints).
enum PhoneHints {
    static func tips(_ kind: FailureKind) -> [String] {
        switch kind {
        case .subscription, .unreachable: return ["Переключитесь с Wi-Fi на мобильный интернет или наоборот: из этой сети наши серверы недоступны.",
                                                  "Проверьте, открываются ли другие сайты.",
                                                  "Дома помогает перезагрузка роутера: провайдер обычно выдаёт новый IP."]
        case .connection: return ["Выберите другую локацию.",
                                  "Смените транспорт: HTTP/2, если сеть режет UDP.",
                                  "Переключитесь с Wi-Fi на мобильный интернет или наоборот."]
        case .accessDenied: return Hints.tips(.accessDenied)
        case .fakeDns, .other: return ["Повторите через несколько секунд.",
                                       "Если повторяется — отправьте журнал в поддержку."]
        }
    }
}
