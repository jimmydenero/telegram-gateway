import ArgumentParser
import Foundation
import GatewayCore
import GatewayLink
import GatewayServer
import Logging
import ServiceLifecycle
import TDLibClient

/// The gateway daemon (docs/architecture.md "The gateway service"): the one process that owns TDLib, the event log,
/// the HTTP + WebSocket API and webhook delivery. Started by launchd; `GatewayDaemon --verbose`
/// in a terminal for development.
@main
struct GatewayDaemonCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "GatewayDaemon",
        abstract: "Telegram Gateway daemon: owns TDLib, records events, serves the local API."
    )

    static let version = "0.1.0"

    @Flag(help: "Log at debug level.")
    var verbose = false

    @Option(help: "Data directory (default: TGW_HOME or ~/Library/Application Support/TelegramGateway).")
    var home: String?

    @Option(help: "Port to bind on 127.0.0.1 (default: TGW_PORT, then config.json, then 41414).")
    var port: Int?

    func run() async throws {
        let paths = home.map { Paths(home: URL(filePath: $0, directoryHint: .isDirectory)) } ?? Paths.resolve()
        try paths.prepare()
        var loaded = try Config.load(paths: paths)
        if let port { loaded.port = port }
        let config = loaded

        let level: Logger.Level = verbose ? .debug : .info
        LoggingSystem.bootstrap { label in
            var handler = StreamLogHandler.standardError(label: label)
            handler.logLevel = level
            return handler
        }
        let logger = Logger(label: "daemon")

        let lock: InstanceLock
        do {
            lock = try InstanceLock.acquire(paths: paths, role: "daemon")
        } catch let error as GatewayError {
            logger.error("cannot start: \(error.description)")
            throw ExitCode(1)
        }
        defer { withExtendedLifetime(lock) {} }

        let secrets = Secrets.resolve(config: config, paths: paths)
        let adminToken = try Secrets.adminToken(secrets)
        let clock = SystemClock()
        let startedAt = clock.now

        // Run zero-loss legacy single-account migration immediately after acquiring daemon.lock,
        // before any Store or TDLib client opens.
        let registry = try await AccountMigrator.migrateIfNeeded(
            paths: paths, secrets: secrets, clock: clock, logger: Logger(label: "migration")
        )

        let rateLimiter = RateLimiter(clock: clock)
        // Clean stale files in the legacy shared outbox (per-account uploads/outbox are cleaned when opened).
        MessageSender.removeStaleUploads(in: paths.outbox, olderThan: clock.now.addingTimeInterval(-24 * 3600))

        let accounts = AccountManager(
            paths: paths,
            secrets: secrets,
            config: config,
            adminToken: adminToken,
            rateLimiter: rateLimiter,
            clock: clock,
            webhookHTTP: URLSessionWebhookClient(),
            registry: registry,
            sessionFactory: AccountManager.defaultSessionFactory(secrets: secrets, version: GatewayDaemonCommand.version),
            logger: Logger(label: "accounts")
        )
        try await accounts.start()
        if TelegramCredentials(config: config) == nil {
            logger.warning("no api_id / api_hash in \(paths.config.path); Telegram is disabled until they are added and the gateway is reloaded (`tgw daemon reload`)")
        }

        let shutdown = ShutdownSignal()
        // Links to Volgenic (docs/link.md): URLs from config.json, tokens from the secret store.
        let links = LinkManager(secrets: secrets, accounts: accounts, version: GatewayDaemonCommand.version, logger: Logger(label: "link"))
        let reloader = ConfigReloader(paths: paths, running: config, telegram: accounts, links: links)
        let housekeeping = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                await accounts.sweepAndApplyRetention(days: config.eventsRetentionDays)
            }
        }

        let deps = Dependencies(
            accounts: accounts,
            reloader: reloader,
            links: links,
            rateLimiter: rateLimiter,
            clock: clock,
            config: config,
            shutdown: shutdown,
            startedAt: startedAt,
            version: GatewayDaemonCommand.version,
            logger: Logger(label: "server")
        )
        let app = GatewayServer.buildApplication(deps: deps, port: config.port, logger: Logger(label: "http"))
        // Requests from Volgenic run through the same router, in process, as the admin.
        await links.setHandler(InProcessAPI(deps: deps, adminToken: adminToken))
        _ = await links.apply(config.links)
        let group = ServiceGroup(configuration: .init(services: [app], logger: logger))

        // SIGTERM / SIGINT: tell WebSocket clients we are going away (1001), then stop the
        // server, then close all TDLib sessions concurrently so their binlogs flush.
        let signals = SignalWatcher(signals: [SIGTERM, SIGINT]) {
            logger.info("shutting down")
            Task {
                await links.shutdown()
                await shutdown.trigger()
                try? await Task.sleep(for: .milliseconds(300))
                await group.triggerGracefulShutdown()
            }
        }
        logger.info("Telegram Gateway \(GatewayDaemonCommand.version) listening on http://127.0.0.1:\(config.port), data in \(paths.home.path), secrets in \(secrets.description)")
        try await group.run()

        housekeeping.cancel()
        await accounts.shutdown()
        withExtendedLifetime(signals) {}
        logger.info("stopped")
    }
}

/// Keeps `DispatchSourceSignal`s alive for the life of the process.
final class SignalWatcher: Sendable {
    private let sources: [DispatchSourceSignal]

    init(signals: [Int32], handler: @escaping @Sendable () -> Void) {
        sources = signals.map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler(handler: handler)
            source.resume()
            return source
        }
    }
}
