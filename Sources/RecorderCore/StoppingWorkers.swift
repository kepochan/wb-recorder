/// Workers that were told to stop but may not have exited yet. The live
/// assistant loads a ~6 GB model per worker, so a new one must wait until
/// every earlier one is gone. A list, not "the last one": a meeting stopped
/// while still waiting would otherwise replace a live worker with its own
/// never-started one and let the next meeting load a second model.
/// Main-thread use only.
public final class StoppingWorkers<Worker: AnyObject> {
    private var workers: [Worker] = []
    private let isAlive: (Worker) -> Bool

    public init(isAlive: @escaping (Worker) -> Bool) {
        self.isAlive = isAlive
    }

    public func add(_ worker: Worker) {
        workers.append(worker)
        prune()
    }

    /// True while any of them still runs; forgets the ones that are gone.
    public var anyAlive: Bool {
        prune()
        return !workers.isEmpty
    }

    public var count: Int {
        prune()
        return workers.count
    }

    private func prune() {
        workers.removeAll { !isAlive($0) }
    }
}
