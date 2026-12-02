import XCTest
@testable import sand

private actor StopGate {
    private var stopStarted = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private(set) var deleted = false

    func enterStop() async {
        stopStarted = true
        startedWaiters.forEach { $0.resume() }
        startedWaiters = []
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilStopStarted() async {
        if stopStarted {
            return
        }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    func markDeleted() {
        deleted = true
    }
}

private struct GatedStopRunner: ProcessRunning {
    let gate: StopGate

    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        switch arguments.first {
        case "stop":
            await gate.enterStop()
        case "delete":
            await gate.markDeleted()
        default:
            break
        }
        return ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputHandler: ProcessOutputHandler?) throws -> ProcessHandle {
        ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

final class VMShutdownCoordinatorTests: XCTestCase {
    private func makeCoordinator() -> VMShutdownCoordinator {
        let logger = Logger(label: "test.shutdown", minimumLevel: .info)
        let destroyer = VMDestroyer(tart: makeTart(MockProcessRunner()), logger: logger)
        return VMShutdownCoordinator(destroyer: destroyer, logger: logger)
    }

    func testCleanupRunsDeregistrationOnce() async {
        let coordinator = makeCoordinator()
        await coordinator.activate(name: "vm")
        let counter = Counter()
        await coordinator.setDeregistration {
            await counter.increment()
        }
        await coordinator.cleanup(reason: "test")
        await coordinator.cleanup(reason: "test again")
        let count = await counter.value
        XCTAssertEqual(count, 1)
    }

    func testActivateClearsPreviousDeregistration() async {
        let coordinator = makeCoordinator()
        await coordinator.activate(name: "vm1")
        let counter = Counter()
        await coordinator.setDeregistration {
            await counter.increment()
        }
        await coordinator.activate(name: "vm2")
        await coordinator.cleanup(reason: "test")
        let count = await counter.value
        XCTAssertEqual(count, 0)
    }

    func testConcurrentCleanupWaitsForInFlightDestroyAndDeregistration() async throws {
        let gate = StopGate()
        let logger = Logger(label: "test.shutdown", minimumLevel: .critical)
        let coordinator = VMShutdownCoordinator(
            destroyer: VMDestroyer(tart: makeTart(GatedStopRunner(gate: gate)), logger: logger),
            logger: logger
        )
        await coordinator.activate(name: "vm")
        let counter = Counter()
        await coordinator.setDeregistration {
            await counter.increment()
        }
        let first = Task { await coordinator.cleanup(reason: "runner") }
        await gate.waitUntilStopStarted()
        let second = Task {
            await coordinator.cleanup(reason: "signal")
            return (await gate.deleted, await counter.value)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        await gate.release()
        let (deleted, deregistrations) = await second.value
        await first.value
        XCTAssertTrue(deleted)
        XCTAssertEqual(deregistrations, 1)
    }

    func testCleanupWithoutDeregistrationDestroysVM() async {
        let coordinator = makeCoordinator()
        await coordinator.activate(name: "vm")
        await coordinator.cleanup(reason: "test")
    }
}

actor Counter {
    var value = 0

    func increment() {
        value += 1
    }
}
