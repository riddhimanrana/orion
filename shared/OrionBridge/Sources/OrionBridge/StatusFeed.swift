import Foundation
import Synchronization

/// Gives each observer its own stream, starting with the latest status. Cancelling a task that reads an
/// `AsyncStream` ends that stream for good, so one shared stream would go silent when a screen closes.
final class StatusFeed<Status: Sendable>: Sendable {
    private struct State {
        var latest: Status?
        var observers: [UUID: AsyncStream<Status>.Continuation] = [:]
        var finished = false
    }
    private let state = Mutex(State())

    func stream() -> AsyncStream<Status> {
        let (stream, observer) = AsyncStream.makeStream(of: Status.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        observer.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.observers.removeValue(forKey: id) } }
        let finished = state.withLock { state in
            if let latest = state.latest { observer.yield(latest) }
            if !state.finished { state.observers[id] = observer }
            return state.finished
        }
        if finished { observer.finish() }
        return stream
    }

    func send(_ status: Status) {
        state.withLock { state in
            state.latest = status
            for observer in state.observers.values { observer.yield(status) }
        }
    }

    func finish() {
        let observers = state.withLock { state in
            defer { state.observers = [:] }
            state.finished = true
            return state.observers.values
        }
        for observer in observers { observer.finish() }  // Outside the lock, because this calls onTermination.
    }
}
