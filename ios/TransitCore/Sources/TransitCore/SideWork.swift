import Foundation

/// One piece of work for another core while the caller goes on with its own.
///
/// The caller never waits for work that has not begun: it does it itself. Waiting for a thread to pick it up froze
/// the app for good when several cities were read at once, each holding one of the few threads and waiting for another.
final class SideWork<Value>: @unchecked Sendable {
    private let lock = NSLock(), done = DispatchSemaphore(value: 0)
    private let work: () -> Value
    private var claimed = false
    private var result: Value?

    init(on queue: DispatchQueue = .global(qos: .userInitiated), _ work: @escaping () -> Value) {
        self.work = work
        queue.async { [self] in
            guard claim() else { return }
            result = work(); done.signal()
        }
    }
    private func claim() -> Bool { lock.lock(); defer { lock.unlock() }; guard !claimed else { return false }; claimed = true; return true }
    /// Asked for once.
    func value() -> Value {
        if claim() { return work() }
        done.wait()
        return result!
    }
}
