import Foundation
import Testing

@testable import VPNCore

@MainActor
private final class FakeTelegram: TelegramTransport {
    var calls: [(String, [String: Any])] = []
    var nextID: Int64 = 100
    var failDelete = false
    var sendStarted: (() -> Void)?
    var sendGate: CheckedContinuation<Void, Never>?
    var blockSend = false
    var blockMethod: String?
    var blocked: (() -> Void)?
    var gate: CheckedContinuation<Void, Never>?
    var pollResponses: [Data] = []
    var failingPolls = 0
    var loseNextSendResponse = false
    var rejectNextSend = false
    var deleted = AsyncStream<Int64>.makeStream()

    func call(_ method: String, _ parameters: [String: Any]) async throws -> Data {
        calls.append((method, parameters))
        if method == blockMethod {
            await withCheckedContinuation { continuation in
                gate = continuation
                blocked?()
            }
        }
        if method == "getUpdates" {
            if failingPolls > 0 {
                failingPolls -= 1
                throw KeeperError("synthetic polling failure")
            }
            return pollResponses.removeFirst()
        }
        if method == "deleteMessage", failDelete { throw KeeperError("synthetic failure") }
        if method == "deleteMessage", let id = parameters["message_id"] as? Int64 {
            deleted.continuation.yield(id)
        }
        if method == "sendMessage" {
            if rejectNextSend {
                rejectNextSend = false
                throw TelegramAPIError.rejected
            }
            if blockSend {
                await withCheckedContinuation { continuation in
                    sendGate = continuation
                    sendStarted?()
                }
            }
            nextID += 1
            if loseNextSendResponse {
                loseNextSendResponse = false
                throw KeeperError("synthetic lost response")
            }
            return Data("{\"ok\":true,\"result\":{\"message_id\":\(nextID)}}".utf8)
        }
        return Data(#"{"ok":true,"result":true}"#.utf8)
    }
}

@MainActor
struct TelegramTests {
    private func message(
        _ text: String, user: Int64 = 42, chatType: String = "private", reply: Int64? = nil,
        messageID: Int64 = 500
    ) throws
        -> TelegramUpdate
    {
        var message: [String: Any] = [
            "message_id": messageID, "from": ["id": user], "chat": ["id": user, "type": chatType], "text": text,
        ]
        if let reply { message["reply_to_message"] = ["message_id": reply] }
        return try JSONDecoder().decode(
            TelegramUpdate.self, from: JSONSerialization.data(withJSONObject: ["update_id": 1, "message": message]))
    }

    private func callback(_ command: String, user: Int64 = 42, messageID: Int64 = 90) throws -> TelegramUpdate {
        let object: [String: Any] = [
            "update_id": 2,
            "callback_query": [
                "id": "synthetic", "from": ["id": user], "data": command,
                "message": ["message_id": messageID, "chat": ["id": user, "type": "private"]],
            ],
        ]
        return try JSONDecoder().decode(TelegramUpdate.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func pollingBatch(_ updates: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "result": updates])
    }

    private func queuedMessage(_ id: Int64, messageID: Int64, user: Int64 = 42, chatType: String = "private")
        -> [String: Any]
    {
        [
            "update_id": id,
            "message": [
                "message_id": messageID, "from": ["id": user], "chat": ["id": user, "type": chatType],
                "text": "123456", "reply_to_message": ["message_id": 80],
            ],
        ]
    }

    private func queuedCallback(_ id: Int64, command: String, messageID: Int64 = 90) -> [String: Any] {
        [
            "update_id": id,
            "callback_query": [
                "id": "synthetic", "from": ["id": 42], "data": command,
                "message": ["message_id": messageID, "chat": ["id": 42, "type": "private"]],
            ],
        ]
    }

    @Test func startupDrainsAllQueuedCodesWithoutReplayingCommands() async throws {
        let api = FakeTelegram()
        api.pollResponses = [
            try pollingBatch((1...100).map { queuedMessage(Int64($0), messageID: Int64(999 + $0)) }),
            try pollingBatch([
                queuedMessage(101, messageID: 2000), queuedMessage(102, messageID: 2001, user: 99),
                queuedMessage(103, messageID: 2002, chatType: "group"), queuedCallback(104, command: "connect"),
            ]),
            try pollingBatch([queuedCallback(105, command: "disconnect")]),
            try pollingBatch([]),
            try pollingBatch([queuedCallback(106, command: "connect")]),
        ]
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        bot.mode = .automatic
        var connects = 0
        var disconnects = 0
        bot.connect = { _ in connects += 1 }
        bot.disconnect = { disconnects += 1 }
        for _ in 0..<4 { try await bot.processNextUpdates() }
        checkEqual(connects, 0)
        checkEqual(disconnects, 0)
        let deleted = api.calls.filter { $0.0 == "deleteMessage" }.compactMap { $0.1["message_id"] as? Int64 }
        checkEqual(deleted, (1000...1099).map { Int64($0) } + [2000])
        try await bot.processNextUpdates()
        checkEqual(connects, 1)
        checkEqual(disconnects, 0)
        let polls = api.calls.filter { $0.0 == "getUpdates" }
        checkEqual(polls.compactMap { $0.1["offset"] as? Int64 }, [0, 101, 105, 106, 106])
        checkEqual(polls.compactMap { $0.1["timeout"] as? Int }, [0, 0, 0, 0, 25])
    }

    @Test func startupPollingFailureDoesNotSkipQueuedCode() async throws {
        let api = FakeTelegram()
        api.failingPolls = 1
        api.pollResponses = [try pollingBatch([queuedMessage(10, messageID: 500)]), try pollingBatch([])]
        let bot = TelegramKeeper(api: api, userID: 42)
        do {
            try await bot.processNextUpdates()
            Issue.record("Expected polling failure")
        } catch {}
        try await bot.processNextUpdates()
        try await bot.processNextUpdates()
        checkEqual(api.calls.filter { $0.0 == "getUpdates" }.compactMap { $0.1["offset"] as? Int64 }, [0, 0, 11])
        checkEqual(api.calls.filter { $0.0 == "deleteMessage" }.count, 1)
    }

    @Test func telegramResumePersistsReconnectEligibilityAcrossRestart() async throws {
        let suite = "VPNKeeperTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(OTPMode.automatic.rawValue, forKey: "otpMode")
        defaults.set(true, forKey: "automaticBlocked")
        defaults.set(true, forKey: "keepConnected")
        let reconnect = AutomaticReconnectState(defaults: defaults)
        checkFalse(reconnect.canReconnect(mode: .automatic))
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        bot.mode = .automatic
        var attempts = 0
        bot.connect = { code in
            checkNil(code)
            reconnect.resume()
            attempts += 1
        }
        await bot.receive(try callback("connect"))
        checkEqual(attempts, 1)
        checkFalse(defaults.bool(forKey: "automaticBlocked"))
        let restartedDefaults = try #require(UserDefaults(suiteName: suite))
        let restarted = AutomaticReconnectState(defaults: restartedDefaults)
        let mode = try #require(OTPMode(rawValue: restartedDefaults.string(forKey: "otpMode") ?? ""))
        checkTrue(restarted.canReconnect(mode: mode))
        checkTrue(restarted.keepConnected)
        checkFalse(restarted.blocked)
        checkFalse(restarted.canReconnect(mode: .manual))
        restarted.blocked = true
        checkFalse(AutomaticReconnectState(defaults: restartedDefaults).canReconnect(mode: mode))
    }

    @Test func freshCodeIsDeletedBeforeConnectAndNeverReused() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        var codes: [String?] = []
        bot.connect = { code in
            checkEqual(api.calls.last?.0, "deleteMessage")
            codes.append(code)
        }
        await bot.receive(try callback("connect"))
        let prompt = api.nextID
        await bot.receive(try message("123456", reply: prompt))
        await bot.receive(try message("123456", reply: prompt))
        checkEqual(codes.count, 1)
        checkEqual(codes.first!, "123456")
        await bot.receive(try callback("connect"))
        await bot.receive(try message("654321", reply: api.nextID, messageID: 501))
        checkEqual(codes.count, 2)
        checkEqual(codes.last!, "654321")
        checkEqual(api.calls.filter { $0.0 == "deleteMessage" && $0.1["message_id"] as? Int64 == 500 }.count, 2)
    }

    @Test func directNumericCodeConnectsWithoutButtonOrPrompt() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        var codes: [String] = []
        bot.connect = { code in
            checkEqual(api.calls.last?.0, "deleteMessage")
            if let code { codes.append(code) }
        }
        await bot.receive(try message("123456"))
        await bot.receive(try message("123456"))
        await bot.receive(try message("87654321", messageID: 501))
        checkEqual(codes, ["123456", "87654321"])
        checkEqual(api.calls.filter { $0.0 == "sendMessage" }.count, 0)
    }

    @Test func directCodeRespectsModeFormatAvailabilityAndDeletion() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42)
        var codes: [String] = []
        bot.connect = { code in if let code { codes.append(code) } }
        await bot.receive(try message("12345"))
        await bot.receive(try message("123456a", messageID: 501))
        bot.mode = .automatic
        await bot.receive(try message("123456", messageID: 502))
        bot.mode = .manual
        bot.canConnect = { false }
        await bot.receive(try message("123456", messageID: 503))
        bot.canConnect = { true }
        api.failDelete = true
        await bot.receive(try message("123456", messageID: 504))
        checkTrue(codes.isEmpty)
        api.failDelete = false
        await bot.receive(try message("123456", messageID: 505))
        checkEqual(codes, ["123456"])
    }

    @Test func promptIsDeletedAfterReplyOrDirectCode() async throws {
        for reply in [true, false] {
            let api = FakeTelegram()
            let bot = TelegramKeeper(api: api, userID: 42)
            await bot.requestConnect()
            let prompt = api.nextID
            await bot.receive(try message("123456", reply: reply ? prompt : nil))
            for await deletedID in api.deleted.stream where deletedID == prompt { break }
            checkEqual(
                api.calls.filter { $0.0 == "deleteMessage" }.compactMap { $0.1["message_id"] as? Int64 },
                [500, prompt])
            api.deleted.continuation.finish()
        }
    }

    @Test func expiredAndCancelledPromptsAreDeleted() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        let now = Date(timeIntervalSince1970: 1000)
        await bot.requestConnect(now: now)
        let expired = api.nextID
        await bot.requestConnect(now: now.addingTimeInterval(121))
        for await deletedID in api.deleted.stream where deletedID == expired { break }
        let cancelled = api.nextID
        await bot.receive(try callback("disconnect"))
        for await deletedID in api.deleted.stream where deletedID == cancelled { break }
        checkEqual(api.calls.filter { $0.0 == "deleteMessage" }.count, 2)
        api.deleted.continuation.finish()
    }

    @Test func expiredPromptCanBeReplacedWithoutReceivingOldCode() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42)
        let now = Date(timeIntervalSince1970: 1000)
        var attempts = 0
        bot.connect = { _ in attempts += 1 }
        await bot.requestConnect(now: now)
        await bot.requestConnect(now: now.addingTimeInterval(121))
        checkEqual(api.calls.filter { $0.0 == "sendMessage" }.count, 2)
        await bot.receive(try message("123456", reply: api.nextID), now: now.addingTimeInterval(122))
        checkEqual(attempts, 1)
    }

    @Test func rejectsForeignUsersGroupsAndForeignStatusButtons() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        var actions = 0
        bot.connect = { _ in actions += 1 }
        bot.disconnect = { actions += 1 }
        await bot.receive(try callback("connect", user: 99))
        await bot.receive(try callback("disconnect", user: 99))
        await bot.receive(try callback("connect", messageID: 91))
        await bot.receive(try message("123456", user: 99))
        await bot.receive(try message("123456", chatType: "group"))
        checkEqual(actions, 0)
        checkTrue(api.calls.isEmpty)
    }

    @Test func malformedExpiredRepliesAndDeletionFailureCannotConnect() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42)
        var attempts = 0
        bot.connect = { _ in attempts += 1 }
        let now = Date(timeIntervalSince1970: 1000)
        for (text, delay) in [("bad", 1.0), ("123456", 121.0), ("12345", 1.0)] {
            await bot.requestConnect(now: now)
            await bot.receive(try message(text, reply: api.nextID), now: now.addingTimeInterval(delay))
        }
        await bot.requestConnect(now: now)
        api.failDelete = true
        await bot.receive(try message("123456", reply: api.nextID), now: now)
        checkEqual(attempts, 0)
        checkEqual(api.calls.filter { $0.0 == "deleteMessage" && $0.1["message_id"] as? Int64 == 500 }.count, 4)
    }

    @Test func lostStatusResponseDoesNotResendAndRecoversThroughItsButtonAfterRestart() async throws {
        let api = FakeTelegram()
        api.loseNextSendResponse = true
        var persistedCreationID: String?
        let bot = TelegramKeeper(api: api, userID: 42)
        bot.willCreateStatus = { id in
            checkTrue(api.calls.isEmpty)
            persistedCreationID = id
        }
        await bot.publish(state: .disconnected, checkedAt: nil)
        checkTrue(bot.statusRecoveryNeeded)
        checkNil(bot.messageID)
        await bot.publish(state: .connected, checkedAt: Date())
        checkEqual(api.calls.filter { $0.0 == "sendMessage" }.count, 1)
        bot.stop()
        checkFalse(bot.statusRecoveryNeeded)
        let creationID = try #require(persistedCreationID)
        let recovered = TelegramKeeper(api: api, userID: 42, statusCreationID: creationID)
        recovered.mode = .automatic
        var savedID: Int64?
        var connects = 0
        recovered.didSaveMessage = { savedID = $0 }
        recovered.connect = { _ in connects += 1 }
        await recovered.publish(state: .disconnected, checkedAt: nil)
        await recovered.receive(try callback("connect:" + creationID, user: 99, messageID: api.nextID))
        await recovered.receive(try callback("connect:another-attempt", messageID: api.nextID))
        checkNil(recovered.messageID)
        await recovered.receive(try callback("connect:" + creationID, messageID: api.nextID))
        checkEqual(savedID, api.nextID)
        checkEqual(connects, 1)
        checkFalse(recovered.statusRecoveryNeeded)
        await recovered.publish(state: .connected, checkedAt: Date())
        checkEqual(api.calls.filter { $0.0 == "sendMessage" }.count, 1)
        checkEqual(api.calls.last?.0, "editMessageText")
        checkEqual(api.calls.last?.1["message_id"] as? Int64, api.nextID)
        let markup = try #require(api.calls.first?.1["reply_markup"] as? [String: Any])
        let buttons = try #require(markup["inline_keyboard"] as? [[[String: String]]])
        checkEqual(buttons.first?.first?["callback_data"], "connect:" + creationID)
    }

    @Test func startupRecoversStatusIDWithoutReplayingItsQueuedCommand() async throws {
        let api = FakeTelegram()
        let creationID = UUID().uuidString
        api.pollResponses = [try pollingBatch([queuedCallback(1, command: "disconnect:" + creationID, messageID: 101)])]
        let bot = TelegramKeeper(api: api, userID: 42, statusCreationID: creationID)
        var disconnected = false
        var savedID: Int64?
        bot.disconnect = { disconnected = true }
        bot.didSaveMessage = { savedID = $0 }
        try await bot.processNextUpdates()
        checkEqual(savedID, 101)
        checkFalse(disconnected)
        await bot.publish(state: .connected, checkedAt: Date())
        checkEqual(api.calls.map { $0.0 }, ["getUpdates", "editMessageText"])
    }

    @Test func explicitRejectionBeforeChatStartAllowsSafeStatusRetry() async {
        let api = FakeTelegram()
        api.rejectNextSend = true
        let bot = TelegramKeeper(api: api, userID: 42)
        var persistedID: String?
        bot.willCreateStatus = { persistedID = $0 }
        bot.didRejectStatus = { persistedID = nil }
        await bot.publish(state: .disconnected, checkedAt: nil)
        checkNil(persistedID)
        checkFalse(bot.statusRecoveryNeeded)
        await bot.publish(state: .disconnected, checkedAt: nil)
        checkEqual(bot.messageID, 101)
        checkTrue(persistedID != nil)
        checkEqual(api.calls.map { $0.0 }, ["sendMessage", "sendMessage"])
    }

    @Test func statusIsNotSentIfItsAttemptCannotBePersisted() async {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42)
        bot.willCreateStatus = { _ in throw KeeperError("synthetic persistence failure") }
        await bot.publish(state: .disconnected, checkedAt: nil)
        await bot.publish(state: .disconnected, checkedAt: nil)
        checkTrue(api.calls.isEmpty)
        checkTrue(bot.statusRecoveryNeeded)
    }

    @Test func statusEditsSameMessageAndPreservesLastSuccessfulCheck() async {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42)
        let checkedAt = Date(timeIntervalSince1970: 1000)
        var savedID: Int64?
        bot.didSaveMessage = { savedID = $0 }
        await bot.publish(state: .connected, checkedAt: checkedAt)
        await bot.publish(state: .disconnected, checkedAt: checkedAt)
        await bot.publish(state: .disconnected, checkedAt: checkedAt)
        checkEqual(savedID, 101)
        checkEqual(api.calls.map { $0.0 }, ["sendMessage", "editMessageText", "editMessageText"])
        checkEqual(api.calls.last?.1["message_id"] as? Int64, 101)
        let text = api.calls.last?.1["text"] as? String ?? ""
        checkTrue(text.contains("1970-01-01T00:16:40Z"))
        let restored = TelegramKeeper(api: api, userID: 42, messageID: savedID)
        await restored.publish(state: .connected, checkedAt: checkedAt)
        checkEqual(api.calls.last?.0, "editMessageText")
        checkTrue((api.calls.last?.1["text"] as? String ?? "").contains("сервер не проверен"))
    }

    @Test func disconnectCancelsPendingOTPAndAutomaticModeNeedsNoCode() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        var disconnected = false
        var attempts = 0
        bot.disconnect = { disconnected = true }
        bot.connect = { code in
            checkNil(code)
            attempts += 1
        }
        await bot.requestConnect()
        let prompt = api.nextID
        await bot.receive(try callback("disconnect"))
        await bot.receive(try message("123456", reply: prompt))
        checkTrue(disconnected)
        checkEqual(attempts, 0)
        bot.mode = .automatic
        await bot.receive(try callback("connect"))
        checkEqual(attempts, 1)
        bot.mode = .manual
        await bot.receive(try callback("connect"))
        checkEqual(attempts, 1)
        checkEqual(api.calls.last?.0, "sendMessage")
    }

    @Test func disconnectDuringPromptDeliveryCannotResurrectAttempt() async throws {
        let api = FakeTelegram()
        api.blockSend = true
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        var connected = false
        bot.connect = { _ in connected = true }
        let started = AsyncStream<Void>.makeStream()
        api.sendStarted = { started.continuation.yield(()) }
        let task = Task { await bot.requestConnect() }
        for await _ in started.stream { break }
        await bot.receive(try callback("disconnect"))
        api.sendGate?.resume()
        await task.value
        for await deletedID in api.deleted.stream where deletedID == api.nextID { break }
        await bot.receive(try message("123456", reply: api.nextID))
        checkFalse(connected)
        started.continuation.finish()
    }

    @Test func stoppedOrChangedBotCannotHandleInFlightCallback() async throws {
        for stop in [true, false] {
            let api = FakeTelegram()
            let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
            bot.mode = .automatic
            var connected = false
            bot.connect = { _ in connected = true }
            api.blockMethod = "answerCallbackQuery"
            let started = AsyncStream<Void>.makeStream()
            api.blocked = { started.continuation.yield(()) }
            let update = try callback("connect")
            let task = Task { await bot.receive(update) }
            for await _ in started.stream { break }
            if stop { bot.stop() } else { bot.mode = .manual }
            api.gate?.resume()
            await task.value
            checkFalse(connected)
            checkEqual(api.calls.map { $0.0 }, ["answerCallbackQuery"])
            started.continuation.finish()
        }
    }

    @Test func disconnectDoesNotWaitForCallbackAcknowledgement() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42, messageID: 90)
        var disconnected = false
        bot.disconnect = { disconnected = true }
        api.blockMethod = "answerCallbackQuery"
        let started = AsyncStream<Void>.makeStream()
        api.blocked = { started.continuation.yield(()) }
        let update = try callback("disconnect")
        let task = Task { await bot.receive(update) }
        for await _ in started.stream { break }
        checkTrue(disconnected)
        api.gate?.resume()
        await task.value
        started.continuation.finish()
    }

    @Test func stoppedBotCannotSaveStatusFromInFlightSend() async {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42)
        var saved = false
        bot.didSaveMessage = { _ in saved = true }
        api.blockMethod = "sendMessage"
        let started = AsyncStream<Void>.makeStream()
        api.blocked = { started.continuation.yield(()) }
        let task = Task { await bot.publish(state: .disconnected, checkedAt: nil) }
        for await _ in started.stream { break }
        bot.stop()
        api.gate?.resume()
        await task.value
        await bot.requestConnect()
        checkFalse(saved)
        checkNil(bot.messageID)
        checkEqual(api.calls.count, 1)
        started.continuation.finish()
    }

    @Test func codeExpiringDuringDeletionCannotConnect() async throws {
        let api = FakeTelegram()
        var time = Date(timeIntervalSince1970: 1000)
        let bot = TelegramKeeper(api: api, userID: 42, clock: { time })
        var attempts = 0
        bot.connect = { _ in attempts += 1 }
        await bot.requestConnect()
        api.blockMethod = "deleteMessage"
        let started = AsyncStream<Void>.makeStream()
        api.blocked = { started.continuation.yield(()) }
        let update = try message("123456", reply: api.nextID)
        let task = Task { await bot.receive(update) }
        for await _ in started.stream { break }
        time = time.addingTimeInterval(121)
        api.gate?.resume()
        await task.value
        checkEqual(attempts, 0)
        checkEqual(api.calls.last?.0, "deleteMessage")
        started.continuation.finish()
    }

    @Test func lateReplyDeletionCannotCancelNewPrompt() async throws {
        let api = FakeTelegram()
        let bot = TelegramKeeper(api: api, userID: 42)
        var attempts = 0
        bot.connect = { _ in attempts += 1 }
        await bot.requestConnect()
        let oldID = api.nextID
        api.blockMethod = "deleteMessage"
        let started = AsyncStream<Void>.makeStream()
        api.blocked = { started.continuation.yield(()) }
        let update = try message("123456", reply: oldID)
        let task = Task { await bot.receive(update) }
        for await _ in started.stream { break }
        bot.cancelOTP()
        await bot.requestConnect()
        let newID = api.nextID
        api.blockMethod = nil
        api.gate?.resume()
        await task.value
        await bot.receive(try message("123456", reply: oldID))
        checkEqual(attempts, 0)
        await bot.receive(try message("654321", reply: newID, messageID: 501))
        checkEqual(attempts, 1)
        checkEqual(api.calls.filter { $0.0 == "deleteMessage" && $0.1["message_id"] as? Int64 == 500 }.count, 2)
        started.continuation.finish()
    }

}
