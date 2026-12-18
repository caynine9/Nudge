import Foundation

final class CodexEventIngress: @unchecked Sendable {
    typealias SnapshotHandler = @Sendable (ActivityMonitorSnapshot, CodexHookEvent, String) async -> Void
    typealias EventPreprocessor = @Sendable (WireEnvelope) async -> Void

    private enum Message: Sendable {
        case event(WireEnvelope)
        case snapshot(CheckedContinuation<ActivityMonitorSnapshot, Never>)
    }

    private let continuation: AsyncStream<Message>.Continuation
    private let consumer: Task<Void, Never>

    typealias UsageHandler = @Sendable (WireEnvelope) async -> Void

    init(monitor: CodexEventMonitor, preprocess: @escaping EventPreprocessor = { _ in },
         onUsage: @escaping UsageHandler = { _ in },
         onSnapshot: @escaping SnapshotHandler) {
        let (stream, continuation) = AsyncStream<Message>.makeStream()
        self.continuation = continuation
        consumer = Task.detached(priority: .userInitiated) {
            for await message in stream {
                switch message {
                case let .event(envelope):
                    if envelope.event == .statusSample {
                        await onUsage(envelope)
                        continue
                    }
                    await preprocess(envelope)
                    let snapshot = await monitor.consume(envelope)
                    await onSnapshot(snapshot, envelope.event, envelope.namespacedSessionID)
                case let .snapshot(reply):
                    reply.resume(returning: await monitor.currentSnapshot())
                }
            }
        }
    }

    func submit(_ envelope: WireEnvelope) {
        continuation.yield(.event(envelope))
    }

    func snapshotAfterPendingEvents() async -> ActivityMonitorSnapshot {
        await withCheckedContinuation { reply in
            continuation.yield(.snapshot(reply))
        }
    }

    func finish() {
        continuation.finish()
    }

    deinit {
        continuation.finish()
        consumer.cancel()
    }
}
