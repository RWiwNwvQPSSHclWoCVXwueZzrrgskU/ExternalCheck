import Foundation

/// Saves changes one after another in the background, and knows when they are
/// all done, so that quitting straight after typing loses nothing.
final class Edits: @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var waiting = 0
    private var failures: [String: String] = [:]     // by what was being saved

    init(queue: DispatchQueue) { self.queue = queue }

    /// `key` names what is saved, such as "note 3". A later success for the same key replaces a failure.
    /// Without a key, a failure is only passed to `then`, not brought up again on quitting.
    func save(_ key: String?, _ work: @escaping () throws -> Void, then: @escaping (String?) -> Void = { _ in }) {
        lock.lock()
        waiting += 1
        lock.unlock()
        queue.async {
            var problem: String?
            do { try work() } catch { problem = error.localizedDescription }
            self.lock.lock()
            self.waiting -= 1
            if let key = key { self.failures[key] = problem }
            self.lock.unlock()
            then(problem)
        }
    }

    var needsFinishing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return waiting > 0 || !failures.isEmpty
    }

    /// Calls back on the queue once everything asked for so far has been
    /// tried, with the reasons for any that failed.
    func finish(_ then: @escaping ([String]) -> Void) {
        queue.async {
            self.lock.lock()
            let reasons = Array(Set(self.failures.values)).sorted()
            self.lock.unlock()
            then(reasons)
        }
    }
}
