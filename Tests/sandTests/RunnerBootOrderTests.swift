import Foundation
import Testing
@testable import sand

func makeTestRunner(
    tart: Tart,
    stopAfter: Int?,
    sshPort: Int = 1,
    logSink: LogFileSink? = nil,
    shutdownCoordinator: VMShutdownCoordinator? = nil
) -> Runner {
    let logger = Logger(label: "runner.test", minimumLevel: .debug, sink: logSink)
    let vm = Config.VM(
        source: .init(type: .local, image: nil, path: "golden"),
        hardware: nil,
        mounts: [],
        cache: nil,
        run: .default,
        diskSizeGb: nil,
        ssh: .init(user: "admin", password: "admin", port: sshPort, connectMaxRetries: 1)
    )
    let config = Config.RunnerConfig(
        name: "slot",
        vm: vm,
        provisioner: .init(type: .script, script: .init(run: "true"), github: nil),
        preRun: nil,
        postRun: nil,
        stopAfter: stopAfter,
        healthCheck: nil
    )
    return Runner(
        tart: tart,
        github: nil,
        provisioner: GitHubProvisioner(),
        runnerVersionResolver: GitHubRunnerVersionResolver(),
        config: config,
        shutdownCoordinator: shutdownCoordinator
            ?? VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
        control: RunnerControl(),
        vmName: "slot",
        logLabel: "slot",
        logLevel: .debug,
        logSink: logSink
    )
}

struct RunnerBootOrderTests {
    @Test func vmStatusIsNotReadBeforeVMHasIP() async throws {
        let env = try FakeTartEnvironment(script: """
        case "$1" in
          list) echo '[{"Name":"slot","Running":true}]' ;;
          run) exec sleep 3 ;;
          ip) echo 127.0.0.1 ;;
        esac
        """)
        try await makeTestRunner(tart: env.tart, stopAfter: 1, logSink: env.sink).run()
        let log = try env.log()
        let ipLine = try #require(log.range(of: "VM IP 127.0.0.1"))
        let statusLine = try #require(log.range(of: "VM slot status after tart run:"))
        #expect(ipLine.lowerBound < statusLine.lowerBound)
    }
}
