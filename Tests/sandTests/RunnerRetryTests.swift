import Foundation
import Testing
@testable import sand

struct RunnerRetryTests {
    private static let failingCloneScript = """
    echo "$1" >> "$(dirname "$0")/calls"
    case "$1" in
      list) echo '[]' ;;
      delete) echo 'does not exist' >&2; exit 1 ;;
      clone) echo 'boom' >&2; exit 1 ;;
    esac
    """

    private func calls(_ env: FakeTartEnvironment) -> [String] {
        let text = (try? String(contentsOf: env.directory.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    @Test func endlessSlotRetriesFailedRunThenStopsOnCancel() async throws {
        let env = try FakeTartEnvironment(script: Self.failingCloneScript)
        let runner = makeTestRunner(tart: env.tart, stopAfter: nil, logSink: env.sink)
        let task = Task { try await runner.run() }
        for _ in 0..<200 where calls(env).filter({ $0 == "clone" }).count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let clones = calls(env).filter { $0 == "clone" }.count
        #expect(clones >= 2)
        let beforeEachClone = calls(env).enumerated().filter { $0.element == "clone" }.allSatisfy { index, _ in
            index > 0 && calls(env)[index - 1] == "delete"
        }
        #expect(beforeEachClone)
        task.cancel()
        let started = Date()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 1.5)
        #expect(calls(env).filter { $0 == "clone" }.count == clones)
    }

    @Test func stopAfterRunFailsFast() async throws {
        let env = try FakeTartEnvironment(script: Self.failingCloneScript)
        let runner = makeTestRunner(tart: env.tart, stopAfter: 1, logSink: env.sink)
        await #expect(throws: ProcessRunnerError.self) { try await runner.run() }
        #expect(calls(env).filter { $0 == "clone" }.count == 1)
    }

    @Test func badMountPathFailsBeforeClone() async throws {
        let env = try FakeTartEnvironment(script: Self.failingCloneScript)
        let logger = Logger(label: "runner.test", minimumLevel: .debug, sink: env.sink)
        let vm = Config.VM(
            source: .init(type: .local, image: nil, path: "golden"),
            hardware: nil,
            mounts: [.init(hostPath: "  ", name: nil, mode: .ro)],
            cache: nil,
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        )
        let runner = Runner(
            tart: env.tart,
            github: nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            config: .init(name: "slot", vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: 1, healthCheck: nil),
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: env.tart, logger: logger), logger: logger),
            control: RunnerControl(),
            vmName: "slot",
            logLabel: "slot",
            logLevel: .debug,
            logSink: env.sink
        )
        await #expect(throws: Runner.RunnerError.self) { try await runner.run() }
        #expect(!calls(env).contains("clone"))
    }
}
