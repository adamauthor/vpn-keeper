import Foundation

public enum OTPMode: String, CaseIterable, Identifiable {
    case manual, automatic
    public var id: String { rawValue }
    public var title: String { self == .manual ? "Вручную из Authenticator" : "QR / TOTP · автоподключение" }
}

public struct TelegramUpdate: Decodable {
    public struct User: Decodable { public let id: Int64 }
    public struct Chat: Decodable {
        public let id: Int64
        public let type: String
    }
    public struct Message: Decodable {
        enum CodingKeys: String, CodingKey {
            case messageID = "message_id"
            case replyToMessage = "reply_to_message"
            case from, chat, text
        }
        public let messageID: Int64
        public let from: User?
        public let chat: Chat
        public let text: String?
        public let replyToMessage: Reply?
    }
    public struct Reply: Decodable {
        enum CodingKeys: String, CodingKey { case messageID = "message_id" }
        public let messageID: Int64
    }
    public struct Callback: Decodable {
        public let id: String
        public let from: User
        public let message: Message?
        public let data: String?
    }
    enum CodingKeys: String, CodingKey {
        case updateID = "update_id"
        case callbackQuery = "callback_query"
        case message
    }
    public let updateID: Int64
    public let message: Message?
    public let callbackQuery: Callback?
}

@MainActor
public protocol TelegramTransport {
    func call(_ method: String, _ parameters: [String: Any]) async throws -> Data
}

enum TelegramAPIError: Error {
    case rejected
}

@MainActor
public final class TelegramAPI: TelegramTransport {
    private let token: String
    private let session: URLSession
    public init(token: String) {
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 35
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    public func call(_ method: String, _ parameters: [String: Any]) async throws -> Data {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/\(method)") else {
            throw KeeperError("Неверная настройка Telegram.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: parameters)
        do {
            let (data, response) = try await session.data(for: request)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let status = (response as? HTTPURLResponse)?.statusCode,
                (400...499).contains(status), status != 408, object?["ok"] as? Bool == false
            {
                throw TelegramAPIError.rejected
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200, object?["ok"] as? Bool == true else {
                throw KeeperError("Telegram недоступен.")
            }
            return data
        } catch let error as TelegramAPIError {
            throw error
        } catch {
            // URLSession errors can include the URL containing the bot token.
            throw KeeperError("Не удалось выполнить запрос Telegram.")
        }
    }
}

@MainActor
public final class TelegramKeeper {
    private let api: TelegramTransport
    private let userID: Int64
    private let clock: () -> Date
    public private(set) var messageID: Int64?
    public private(set) var statusCreationID: String?
    public var statusRecoveryNeeded: Bool { active && messageID == nil && statusCreationID != nil && !publishing }
    /// Must persist the attempt or throw before any creation request is sent.
    public var willCreateStatus: (String) throws -> Void = { _ in }
    /// Clears the persisted attempt after an explicit rejection that created no message.
    public var didRejectStatus: () -> Void = {}
    private var pending: (id: Int64, expires: Date)?
    private var promptExpiryTask: Task<Void, Never>?
    private var lastAcceptedCodeMessageID: Int64?
    private var requesting = false
    private var revision = 0
    private var publishing = false
    private var active = true
    private var updateOffset: Int64 = 0
    private var drainingUpdates = true
    public var mode: OTPMode = .manual {
        didSet { cancelOTP() }
    }
    public var connect: (String?) -> Void = { _ in }
    public var disconnect: () -> Void = {}
    public var canConnect: () -> Bool = { true }
    public var didSaveMessage: (Int64) -> Void = { _ in }
    public var notice = ""

    public init(
        api: TelegramTransport, userID: Int64, messageID: Int64? = nil, statusCreationID: String? = nil,
        clock: @escaping () -> Date = Date.init
    ) {
        self.clock = clock
        self.api = api
        self.userID = userID
        self.messageID = messageID
        self.statusCreationID = statusCreationID
    }

    /// Invalidates pending work and prevents commands after shutdown or reconfiguration.
    public func stop() {
        active = false
        cancelOTP()
    }

    public func cancelOTP() {
        revision += 1
        promptExpiryTask?.cancel()
        promptExpiryTask = nil
        if let pending { deletePrompt(pending.id) }
        pending = nil
        requesting = false
        notice = ""
    }

    public func receive(_ update: TelegramUpdate, now: Date? = nil) async {
        guard active else { return }
        if let callback = update.callbackQuery {
            guard callback.from.id == userID, let message = callback.message,
                message.chat.type == "private", message.chat.id == userID,
                let command = callback.data?.split(separator: ":", maxSplits: 1).first.map(String.init),
                command == "connect" || command == "disconnect"
            else { return }
            recoverStatus(from: callback)
            guard message.messageID == messageID else { return }
            if command == "disconnect" {
                cancelOTP()
                disconnect()
                _ = try? await api.call("answerCallbackQuery", ["callback_query_id": callback.id])
                return
            }
            let current = revision
            _ = try? await api.call("answerCallbackQuery", ["callback_query_id": callback.id])
            guard active, revision == current else { return }
            if command == "connect" {
                await requestConnect(now: now)
            }
            return
        }
        guard let message = authorizedMessage(update) else { return }
        if message.text == "/start" { return }
        let attempt = pending
        let current = revision
        // Delete before validation, including unsolicited, expired and malformed codes.
        do {
            _ = try await api.call("deleteMessage", ["chat_id": userID, "message_id": message.messageID])
        } catch {
            guard active, revision == current else { return }
            cancelOTP()
            notice = "Не удалось удалить сообщение. Удалите код вручную и отправьте новый код."
            return
        }
        guard active, revision == current, mode == .manual else { return }
        if let replyID = message.replyToMessage?.messageID {
            guard let attempt, pending?.id == attempt.id, replyID == attempt.id else { return }
            cancelOTP()
            guard (now ?? clock()) < attempt.expires else {
                notice = "Код не принят. Отправьте новый код Authenticator."
                return
            }
        }
        guard let code = message.text, [6, 8].contains(code.utf8.count),
            code.utf8.allSatisfy({ (48...57).contains($0) })
        else {
            if message.replyToMessage != nil {
                notice = "Код не принят. Отправьте новый код Authenticator."
            }
            return
        }
        guard message.messageID > (lastAcceptedCodeMessageID ?? 0), canConnect() else { return }
        lastAcceptedCodeMessageID = message.messageID
        cancelOTP()
        notice = "Код принят для одной попытки входа."
        connect(code)
    }

    public func requestConnect(now: Date? = nil) async {
        guard active else { return }
        if let pending, (now ?? clock()) >= pending.expires { cancelOTP() }
        guard canConnect(), !requesting, pending == nil else { return }
        if mode == .automatic {
            connect(nil)
            return
        }
        requesting = true
        revision += 1
        let current = revision
        defer { if revision == current { requesting = false } }
        do {
            let data = try await api.call(
                "sendMessage",
                [
                    "chat_id": userID,
                    "text":
                        "Отправьте текущий код Authenticator из 6 или 8 цифр. Можно ответить на это сообщение в течение 2 минут. Код будет удалён.",
                    "reply_markup": ["force_reply": true, "selective": true],
                ])
            let id = try Self.sentID(data)
            guard active, revision == current else {
                deletePrompt(id)
                return
            }
            pending = (id, (now ?? clock()).addingTimeInterval(120))
            promptExpiryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                guard !Task.isCancelled, let self, self.pending?.id == id else { return }
                self.cancelOTP()
            }
            notice = "Ожидание нового кода Authenticator."
        } catch {
            guard active, revision == current else { return }
            notice = "Не удалось запросить код. Нажмите «Подключить» ещё раз."
        }
    }

    public func publish(state: VPNState?, checkedAt: Date?) async {
        guard active, !publishing else { return }
        if messageID == nil, statusCreationID != nil { return }
        publishing = true
        defer { publishing = false }
        if messageID == nil {
            let creationID = UUID().uuidString
            statusCreationID = creationID
            do { try willCreateStatus(creationID) } catch { return }
            guard active else { return }
        }
        let suffix = statusCreationID.map { ":" + $0 } ?? ""
        let stamp = checkedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "ещё не было"
        let status: String
        switch state {
        case .connected: status = "Туннель Cisco активен; сервер не проверен."
        case .disconnected: status = "VPN отключён."
        case .connecting, .reconnecting: status = "Cisco устанавливает соединение."
        default: status = "Состояние неизвестно."
        }
        var parameters: [String: Any] = [
            "chat_id": userID,
            "text":
                "\(status)\nПоследняя успешная проверка: \(stamp)\nЕсли время не обновляется, статус устарел.\n\(notice)",
            "reply_markup": [
                "inline_keyboard": [
                    [
                        ["text": "Подключить", "callback_data": "connect" + suffix],
                        ["text": "Отключить", "callback_data": "disconnect" + suffix],
                    ]
                ]
            ],
        ]
        do {
            if let messageID {
                parameters["message_id"] = messageID
                _ = try await api.call("editMessageText", parameters)
            } else {
                let id = try Self.sentID(await api.call("sendMessage", parameters))
                guard active else { return }
                messageID = id
                didSaveMessage(id)
            }
        } catch {
            // Only an explicit client rejection proves no message was created; timeouts and server errors remain ambiguous.
            if active, messageID == nil, case TelegramAPIError.rejected = error {
                statusCreationID = nil
                didRejectStatus()
            }
        }
    }

    /// Startup drains queued private messages without replaying commands; subsequent calls process live updates.
    public func processNextUpdates() async throws {
        guard active, !Task.isCancelled else { return }
        let updates = try await fetchUpdates(offset: updateOffset, timeout: drainingUpdates ? 0 : 25)
        guard active, !Task.isCancelled else { return }
        if drainingUpdates, updates.isEmpty {
            drainingUpdates = false
            return
        }
        for update in updates {
            guard active, !Task.isCancelled else { return }
            if drainingUpdates {
                if let callback = update.callbackQuery { recoverStatus(from: callback) }
                if let message = authorizedMessage(update), message.text != "/start" {
                    do {
                        _ = try await api.call("deleteMessage", ["chat_id": userID, "message_id": message.messageID])
                    } catch {
                        guard active else { return }
                        notice = "Не удалось удалить старое сообщение. Удалите код вручную."
                    }
                }
            } else {
                await receive(update)
            }
            guard active, !Task.isCancelled else { return }
            updateOffset = update.updateID + 1
        }
    }

    public func poll(offset: Int64) async throws -> [TelegramUpdate] {
        try await fetchUpdates(offset: offset, timeout: offset == -1 ? 0 : 25)
    }

    private func recoverStatus(from callback: TelegramUpdate.Callback) {
        guard active, messageID == nil, let statusCreationID, callback.from.id == userID,
            let message = callback.message, message.chat.type == "private", message.chat.id == userID,
            callback.data == "connect:" + statusCreationID || callback.data == "disconnect:" + statusCreationID
        else { return }
        messageID = message.messageID
        didSaveMessage(message.messageID)
    }

    private func authorizedMessage(_ update: TelegramUpdate) -> TelegramUpdate.Message? {
        guard let message = update.message, message.from?.id == userID,
            message.chat.type == "private", message.chat.id == userID
        else { return nil }
        return message
    }

    private func deletePrompt(_ id: Int64) {
        Task { [api, userID] in
            _ = try? await api.call("deleteMessage", ["chat_id": userID, "message_id": id])
        }
    }

    private func fetchUpdates(offset: Int64, timeout: Int) async throws -> [TelegramUpdate] {
        let data = try await api.call(
            "getUpdates",
            [
                "offset": offset, "timeout": timeout,
                "allowed_updates": ["message", "callback_query"],
            ])
        struct Response: Decodable { let result: [TelegramUpdate] }
        return try JSONDecoder().decode(Response.self, from: data).result
    }

    private static func sentID(_ data: Data) throws -> Int64 {
        struct Response: Decodable {
            struct Message: Decodable {
                enum CodingKeys: String, CodingKey { case messageID = "message_id" }
                let messageID: Int64
            }
            let result: Message
        }
        return try JSONDecoder().decode(Response.self, from: data).result.messageID
    }
}
