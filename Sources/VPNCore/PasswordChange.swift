import Foundation

/// Запрос Cisco на новый пароль, который нужно показать пользователю.
public struct PasswordChangePrompt: Equatable, Sendable {
    /// Пароль ещё действует, сменить его предлагают заранее — можно отложить.
    public let optional: Bool
    /// Строка сервера: почему нужен новый пароль или почему не подошёл предыдущий вариант.
    public let notice: String?
    public init(optional: Bool, notice: String?) {
        self.optional = optional
        self.notice = notice
    }
}

public enum PasswordChangeReply: Equatable, Sendable {
    case submit(String)
    /// Продолжить со старым паролем (Cisco: «Leave both boxes blank…»).
    case keepCurrent
    case cancel
}

/// Чем закончилась смена пароля. Сохранять новый пароль можно только при `changed`.
public enum PasswordChangeOutcome: Equatable {
    case none
    case changed(String)
    case rejected
    /// Новый пароль отправлен, но сервер не сказал, принял ли его.
    case unconfirmed
}

/// Проверки до отправки. Требования банка к сложности знает только сервер.
public enum PasswordChangeRules {
    public static func problem(_ password: String, confirmation: String, current: String) -> String? {
        if password.isEmpty { return "Введите новый пароль." }
        if password != confirmation { return "Пароли не совпадают. Введите их ещё раз." }
        if password == current { return "Новый пароль должен отличаться от текущего." }
        if password.utf8.count > 4096
            || password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        {
            return "Уберите из пароля переводы строк и управляющие символы."
        }
        return nil
    }
}

/// Сообщения Cisco о смене пароля; тексты взяты из каталога Secure Client 5.1.21.
public enum PasswordText {
    private static let rejectedPhrases = [
        "password change failed", "change password failed", "cannot complete password change",
        "unwilling to perform password change", "password change authentication channel setup failed",
        "password does not match", "passwords do not match", "password do not match", "new password is too short",
        "new password way too big", "new password not entered", "verify password not entered",
    ]
    private static let expiredPhrases = [
        "enter a new password", "new password required", "password change required", "password expired",
        "password has expired",
    ]
    private static let expiringPhrases = ["password expiring", "password expires in", "password expired in"]
    private static let optionalPhrases = ["if you wish to change", "leave both boxes blank"]
    private static let loginPhrases = [
        "login failed", "login denied", "authentication failed", "authentication rejected", "authentication failure",
        "authentication unsuccessful", "invalid credentials", "incorrect password", "login error", "account expired",
        "account is disabled",
    ]

    public static func isRejected(_ text: String) -> Bool { contains(text, rejectedPhrases) }
    public static func isChanged(_ text: String) -> Bool { contains(text, ["password change succeeded"]) }
    public static func isOptional(_ text: String) -> Bool { contains(text, optionalPhrases) }
    /// Пароль истёк и вход без нового невозможен; предупреждение «истекает через N дней» сюда не относится.
    public static func isExpired(_ text: String) -> Bool {
        contains(text, expiredPhrases) && !contains(text, expiringPhrases) && !isOptional(text)
    }

    public static func rejectionLine(_ text: String) -> String? { line(in: text, with: rejectedPhrases) }
    public static func expiryLine(_ text: String) -> String? {
        line(in: text, with: expiredPhrases + expiringPhrases + optionalPhrases)
    }
    /// Причина отказа во входе словами сервера. Берутся только известные сообщения, а не произвольный вывод.
    public static func reason(_ text: String) -> String? {
        rejectionLine(text) ?? expiryLine(text) ?? line(in: text, with: loginPhrases)
    }

    private static func contains(_ text: String, _ phrases: [String]) -> Bool {
        let lower = text.lowercased()
        return phrases.contains(where: lower.contains)
    }

    private static func line(in text: String, with phrases: [String]) -> String? {
        let found = text.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
            .last(where: { contains($0, phrases) })
        guard let found else { return nil }
        let clean = found.replacingOccurrences(
            of: #"^\s*(?:vpn>\s*)?(?:>>\s*)?(?:(?:error|warning|notice|info):\s*)?"#, with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : String(clean.prefix(240))
    }
}
