import Foundation
import Testing
@testable import sand

struct FakeTartRunner: ProcessRunning {
    let base = SystemProcessRunner()
    let tartPath: String

    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        try await base.run(executable: resolve(executable), arguments: arguments, environment: environment, wait: wait)
    }

    func start(
        executable: String,
        arguments: [String],
        environment: [String: String],
        outputHandler: ProcessOutputHandler?
    ) throws -> ProcessHandle {
        try base.start(executable: resolve(executable), arguments: arguments, environment: environment, outputHandler: outputHandler)
    }

    private func resolve(_ executable: String) -> String {
        executable == "tart" ? tartPath : executable
    }
}

final class FakeTartEnvironment {
    let directory: URL
    let logPath: String
    let sink: LogFileSink
    let tart: Tart

    init(script: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sand-fake-tart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tartPath = directory.appendingPathComponent("tart").path
        try ("#!/bin/sh\n" + script).write(toFile: tartPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tartPath)
        logPath = directory.appendingPathComponent("sand.log").path
        sink = try LogFileSink(path: logPath)
        tart = Tart(
            processRunner: FakeTartRunner(tartPath: tartPath),
            logger: Logger(label: "tart.test", minimumLevel: .debug, sink: sink)
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func log() throws -> String {
        try String(contentsOfFile: logPath, encoding: .utf8)
    }
}

private let invalidMemoryError = #"Error: Invalid virtual machine configuration. "memorySize" is greater than "maximumAllowedMemorySize"."#

struct ProcessRunnerOutputTests {
    @Test func outputLargerThanPipeBufferDoesNotDeadlock() async throws {
        let result = try await SystemProcessRunner().run(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' a; head -c 300000 /dev/zero | tr '\\0' b >&2"],
            wait: true
        )
        #expect(result?.stdout.count == 300_000)
        #expect(result?.stderr.count == 300_000)
    }

    @Test func signalTerminationReportsShellStyleExitCode() async throws {
        do {
            _ = try await SystemProcessRunner().run(executable: "/bin/sh", arguments: ["-c", "kill -TERM $$"], wait: true)
            Issue.record("expected failure")
        } catch let ProcessRunnerError.failed(exitCode, _, _, _) {
            #expect(exitCode == 128 + SIGTERM)
        }
    }

    @Test func outputHandlerReceivesLinesFromBothStreams() async throws {
        let lines = LineRecorder()
        let handle = try SystemProcessRunner().start(
            executable: "/bin/sh",
            arguments: ["-c", "echo one; echo two >&2; printf 'three\\r\\nfour'"],
            environment: [:],
            outputHandler: { stream, line in lines.append("\(stream.rawValue):\(line)") }
        )
        let result = try await handle.waitAsync()
        #expect(result.stdout == "one\nthree\r\nfour")
        #expect(lines.values.filter { $0.hasPrefix("stdout:") } == ["stdout:one", "stdout:three", "stdout:four"])
        #expect(lines.values.filter { $0.hasPrefix("stderr:") } == ["stderr:two"])
    }
}

final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] {
        lock.withLock { storage }
    }

    func append(_ line: String) {
        lock.withLock { storage.append(line) }
    }
}

struct TartRunLoggingTests {
    @Test func failedRunLogsStderrAndExitCode() async throws {
        let env = try FakeTartEnvironment(script: """
        echo '\(invalidMemoryError)' >&2
        exit 1
        """)
        let session = try await env.tart.run(name: "vm-1")
        let exit = try #require(await session.waitForExit())
        #expect(exit.exitCode == 1)
        #expect(exit.lastStderrLine == invalidMemoryError)
        let log = try env.log()
        #expect(log.contains("[warning] tart.test tart run vm-1 stderr: \(invalidMemoryError)"))
        #expect(log.contains("[error] tart.test VM vm-1: tart run exited with exit code 1 after"))
        #expect(log.contains(invalidMemoryError))
    }

    @Test func signalledRunIsLoggedWithSignal() async throws {
        let env = try FakeTartEnvironment(script: "kill -KILL $$\n")
        let session = try await env.tart.run(name: "vm-1")
        let exit = try #require(await session.waitForExit())
        #expect(exit.exitCode == 128 + SIGKILL)
        #expect(try env.log().contains("exit code 137 (signal 9)"))
    }

    @Test func runOutputIsStreamedWhileVMIsRunning() async throws {
        let env = try FakeTartEnvironment(script: """
        echo 'booting'
        sleep 1
        """)
        let session = try await env.tart.run(name: "vm-1")
        var streamed = false
        for _ in 0..<50 where !streamed {
            streamed = try env.log().contains("[info] tart.test tart run vm-1 stdout: booting")
            if !streamed {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(streamed)
        #expect(await session.currentExit == nil)
        let exit = try #require(await session.waitForExit())
        #expect(exit.exitCode == 0)
        #expect(try env.log().contains("[info] tart.test VM vm-1: tart run exited with exit code 0"))
    }

    @Test func ipFailsFastWhenRunExits() async throws {
        let env = try FakeTartEnvironment(script: """
        case "$1" in
          run) echo '\(invalidMemoryError)' >&2; exit 1 ;;
          ip) exec sleep 30 ;;
        esac
        """)
        let session = try await env.tart.run(name: "vm-1")
        let started = Date()
        do {
            _ = try await env.tart.ip(name: "vm-1", wait: 180, unlessExited: session)
            Issue.record("expected runExited")
        } catch let TartError.runExited(name, exit) {
            #expect(name == "vm-1")
            #expect(exit.exitCode == 1)
            #expect(String(describing: TartError.runExited(name: name, exit: exit)).contains(invalidMemoryError))
        }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func ipReturnsAddressWhileRunKeepsGoing() async throws {
        let env = try FakeTartEnvironment(script: """
        case "$1" in
          run) exec sleep 2 ;;
          ip) echo 192.168.64.3 ;;
        esac
        """)
        let session = try await env.tart.run(name: "vm-1")
        let ip = try await env.tart.ip(name: "vm-1", wait: 180, unlessExited: session)
        #expect(ip == "192.168.64.3")
        #expect(await session.currentExit == nil)
        _ = await session.waitForExit()
    }

    @Test func waitForExitReturnsNilWhenCancelled() async throws {
        let session = TartRunSession(name: "vm-1")
        let waiter = Task { await session.waitForExit() }
        try await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        #expect(await waiter.value == nil)
    }
}
