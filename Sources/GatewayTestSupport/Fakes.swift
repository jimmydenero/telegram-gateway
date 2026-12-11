import Foundation
import GatewayCore
import Synchronization
import TDLibClient

/// Records webhook POSTs and answers with scripted statuses (or errors).
public actor FakeWebhookClient: WebhookHTTPClient {
    public struct Request: Sendable {
        public var url: URL
        public var headers: [(String, String)]
        public var body: Data
        public var timeout: Duration

        public func header(_ name: String) -> String? {
            headers.first { $0.0.lowercased() == name.lowercased() }?.1
        }
    }

    public enum Reply: Sendable {
        case status(Int)
        case failure(String)
    }

    public private(set) var requests: [Request] = []
    private var replies: [Reply] = []
    private var defaultReply: Reply = .status(200)
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Queues replies in order; when exhausted, `defaultReply` answers.
    public func enqueue(_ reply: Reply) {
        replies.append(reply)
    }

    public func setDefault(_ reply: Reply) {
        defaultReply = reply
    }

    public func post(url: URL, headers: [(String, String)], body: Data, timeout: Duration) async throws -> Int {
        requests.append(Request(url: url, headers: headers, body: body, timeout: timeout))
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
        let reply = replies.isEmpty ? defaultReply : replies.removeFirst()
        switch reply {
        case .status(let code): return code
        case .failure(let message): throw GatewayError.unavailable(message)
        }
    }

    /// Waits (real time, bounded) until at least `count` requests were made.
    public func waitForRequests(_ count: Int, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while requests.count < count {
            if ContinuousClock.now > deadline {
                throw GatewayError.invalid("timed out waiting for \(count) webhook request(s); have \(requests.count)")
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters.append(continuation)
                Task {
                    try? await Task.sleep(for: .milliseconds(50))
                    self.kick()
                }
            }
        }
    }

    private func kick() {
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }
}

/// Counts fake sessions that are started and not yet shut down, so a test can assert that
/// two never exist at once per account while multiple accounts run concurrently.
public final class FakeSessionLedger: Sendable {
    private struct State {
        var live = 0
        var maxLive = 0
        var liveByAccount: [String: Int] = [:]
        var maxLiveByAccount: [String: Int] = [:]
        var created: [TelegramCredentials] = []
        var sessions: [FakeTelegram] = []
        var sessionsByAccount: [String: [FakeTelegram]] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var live: Int { state.withLock { $0.live } }
    public var maxLive: Int { state.withLock { $0.maxLive } }
    public var created: [TelegramCredentials] { state.withLock { $0.created } }
    public var sessions: [FakeTelegram] { state.withLock { $0.sessions } }
    public func liveCount(for accountId: String) -> Int { state.withLock { $0.liveByAccount[accountId] ?? 0 } }
    public func maxLiveCount(for accountId: String) -> Int { state.withLock { $0.maxLiveByAccount[accountId] ?? 0 } }
    public func sessions(for accountId: String) -> [FakeTelegram] { state.withLock { $0.sessionsByAccount[accountId] ?? [] } }

    /// A factory for `TelegramHost` that makes `FakeTelegram` sessions waiting for a login.
    public func factory(tdlib: (any TDLibRequesting)? = nil) -> TelegramHost.Factory {
        { credentials in
            let session = FakeTelegram(state: nil, tdlib: tdlib, ledger: self)
            self.state.withLock {
                $0.created.append(credentials)
                $0.sessions.append(session)
            }
            return session
        }
    }

    /// A factory for `AccountManager` that binds each account id to its own `FakeTDLib` and
    /// tracks live counts both per-account and process-wide.
    public func multiAccountFactory(
        initialState: AuthState? = .ready,
        tdlibs: @escaping @Sendable (String) -> FakeTDLib = { _ in FakeTDLib() },
        accounts: [String: AccountInfo] = [:]
    ) -> AccountManager.SessionFactory {
        { accountId, _, credentials, otherUserIds in
            let tdlib = tdlibs(accountId)
            let session = FakeTelegram(
                state: initialState, tdlib: tdlib, ledger: self, accountId: accountId,
                otherUserIdsProvider: otherUserIds
            )
            if let info = accounts[accountId] {
                Task { await session.set(account: info) }
            }
            self.state.withLock {
                $0.created.append(credentials)
                $0.sessions.append(session)
                $0.sessionsByAccount[accountId, default: []].append(session)
            }
            return session
        }
    }

    func started(accountId: String? = nil) {
        state.withLock {
            $0.live += 1
            $0.maxLive = max($0.maxLive, $0.live)
            if let accountId {
                let count = ($0.liveByAccount[accountId] ?? 0) + 1
                $0.liveByAccount[accountId] = count
                $0.maxLiveByAccount[accountId] = max($0.maxLiveByAccount[accountId] ?? 0, count)
            }
        }
    }

    func stopped(accountId: String? = nil) {
        state.withLock {
            $0.live -= 1
            if let accountId {
                $0.liveByAccount[accountId] = ($0.liveByAccount[accountId] ?? 1) - 1
            }
        }
    }
}

/// A Telegram control whose state a test sets directly. Also a `ManagedTelegramSession`, so
/// `TelegramHost` can start and stop it.
public actor FakeTelegram: ManagedTelegramSession {
    public nonisolated let updates: AsyncStream<JSONBox>
    private let emit: AsyncStream<JSONBox>.Continuation
    private let ledger: FakeSessionLedger?
    private let accountId: String?
    private let otherUserIdsProvider: (@Sendable () async -> [Int64])?
    /// What `shutdown()` reports; false simulates a TDLib that does not close.
    public var closesCleanly = true
    public var state: AuthState?
    public var connection: ConnectionState = .ready
    public var link: String?
    public var accountInfo: AccountInfo?
    public var tdlib: (any TDLibRequesting)?
    public private(set) var calls: [String] = []
    public private(set) var lastQrOtherUserIds: [Int64] = []

    public init(
        state: AuthState? = .ready, tdlib: (any TDLibRequesting)? = nil, ledger: FakeSessionLedger? = nil,
        accountId: String? = nil, otherUserIdsProvider: (@Sendable () async -> [Int64])? = nil
    ) {
        self.state = state
        self.tdlib = tdlib
        self.ledger = ledger
        self.accountId = accountId
        self.otherUserIdsProvider = otherUserIdsProvider
        (updates, emit) = AsyncStream.makeStream(of: JSONBox.self, bufferingPolicy: .unbounded)
    }

    public func start() {
        calls.append("start")
        ledger?.started(accountId: accountId)
        if state == nil { state = .waitPhoneNumber }
    }

    public func shutdown() -> Bool {
        calls.append("shutdown")
        guard closesCleanly else { return false }
        ledger?.stopped(accountId: accountId)
        state = .closed
        emit.finish()
        return true
    }

    public func logOutAndShutdown() -> Bool {
        calls.append("logOutAndShutdown")
        guard closesCleanly else { return false }
        ledger?.stopped(accountId: accountId)
        accountInfo = nil
        state = .closed
        emit.finish()
        return true
    }

    public func set(closesCleanly: Bool) { self.closesCleanly = closesCleanly }

    /// Pushes an update as TDLib would.
    public func push(_ update: JSONBox) { emit.yield(update) }

    public func request(_ request: JSONBox) async throws -> JSONBox {
        guard let tdlib else { throw TDLibError(code: 500, message: "FakeTelegram has no TDLib") }
        return try await tdlib.request(request)
    }

    public func set(state: AuthState?) { self.state = state }
    public func set(connection: ConnectionState) { self.connection = connection }
    public func set(link: String?) { self.link = link }
    public func set(account: AccountInfo?) { accountInfo = account }

    public func authState() -> AuthState? { state }
    public func connectionState() -> ConnectionState { connection }
    public func qrLink() -> String? { link }
    public func codeInfo() -> CodeInfo? { state == .waitCode ? CodeInfo(type: "sms", phoneNumber: "+15551234567") : nil }

    public func setEmailAddress(_ email: String) throws {
        calls.append("email:\(email)")
        state = .waitEmailCode
    }

    public func checkEmailCode(_ code: String) throws {
        calls.append("emailcode:\(code)")
        guard code == "777" else { throw APIError.invalidRequest("code", "wrong_code") }
        state = .waitPassword(hint: "pet")
    }
    public func account() -> AccountInfo? { accountInfo }
    public func requesting() -> (any TDLibRequesting)? { tdlib }

    public func requestQr() async throws {
        let others: [Int64]
        if let provider = otherUserIdsProvider {
            others = await provider()
        } else {
            others = []
        }
        try await requestQr(otherUserIds: others)
    }

    public func requestQr(otherUserIds: [Int64]) async throws {
        calls.append("qr")
        lastQrOtherUserIds = otherUserIds
        link = "tg://login?token=FAKE"
        state = .waitOtherDeviceConfirmation(link: link ?? "")
    }

    public func setPhoneNumber(_ phone: String) throws {
        calls.append("phone:\(phone)")
        guard phone.hasPrefix("+") else { throw APIError.invalidRequest("phone_number", "PHONE_NUMBER_INVALID") }
        state = .waitCode
    }

    public func checkCode(_ code: String) throws {
        calls.append("code:\(code)")
        guard code == "12345" else { throw APIError.invalidRequest("code", "wrong_code") }
        state = .waitPassword(hint: "pet")
    }

    public func checkPassword(_ password: String) throws {
        calls.append("password")
        guard password == "hunter2" else {
            var error = APIError.invalidRequest("password", "wrong_password")
            error.details["password_hint"] = "pet"
            throw error
        }
        state = .ready
    }

    public func logOut() throws {
        calls.append("logout")
        state = .waitPhoneNumber
    }
}
