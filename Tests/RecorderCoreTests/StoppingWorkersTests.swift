import Testing
@testable import RecorderCore

private final class FakeWorker {
    var alive: Bool
    init(alive: Bool) { self.alive = alive }
}

@Suite struct StoppingWorkersTests {
    @Test func anUnstartedWorkerDoesNotHideOneStillStopping() {
        let stopping = StoppingWorkers<FakeWorker> { $0.alive }
        let a = FakeWorker(alive: true)       // meeting A, stopped, not reaped yet
        stopping.add(a)
        let b = FakeWorker(alive: false)      // meeting B, stopped while still waiting for A
        stopping.add(b)
        // Meeting C must still wait for A.
        #expect(stopping.anyAlive)
        a.alive = false
        #expect(!stopping.anyAlive)
    }

    @Test func reapedWorkersAreNotKept() {
        let stopping = StoppingWorkers<FakeWorker> { $0.alive }
        stopping.add(FakeWorker(alive: false))
        #expect(stopping.count == 0)
        let a = FakeWorker(alive: true)
        stopping.add(a)
        a.alive = false
        #expect(!stopping.anyAlive)
        #expect(stopping.count == 0)
    }
}
