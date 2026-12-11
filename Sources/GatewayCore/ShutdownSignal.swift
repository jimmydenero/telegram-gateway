import Foundation

/// Tells open WebSockets (gateway-wide on SIGTERM, or per-account on account deletion) that the
/// stream is closing (close code 1001).
public actor ShutdownSignal {
    private var subscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    public private(set) var triggered = false

    public init() {}

    public func subscribe() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        if triggered { continuation.yield() }
        subscribers[id] = continuation
        continuation.onTermination = { _ in Task { await self.remove(id) } }
        return stream
    }

    public func trigger() {
        triggered = true
        for (_, continuation) in subscribers { continuation.yield() }
    }

    private func remove(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }
}
