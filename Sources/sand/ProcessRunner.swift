import Foundation

struct ProcessResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

enum ProcessOutputStream: String, Sendable {
    case stdout
    case stderr
}

typealias ProcessOutputHandler = @Sendable (ProcessOutputStream, String) -> Void

final class ProcessOutputCollector: @unchecked Sendable {
    static let maxRetainedBytes = 4 * 1024 * 1024

    private let stream: ProcessOutputStream
    private let handler: ProcessOutputHandler?
    private let lock = NSLock()
    private let eof = DispatchSemaphore(value: 0)
    private var data = Data()
    private var partialLine = Data()
    private var finished = false

    init(pipe: Pipe, stream: ProcessOutputStream, handler: ProcessOutputHandler?) {
        self.stream = stream
        self.handler = handler
        pipe.fileHandleForReading.readabilityHandler = { [self] fileHandle in
            let chunk = fileHandle.availableData
            if chunk.isEmpty {
                fileHandle.readabilityHandler = nil
                finish()
            } else {
                append(chunk)
            }
        }
    }

    func collected(timeout: TimeInterval) -> String {
        if eof.wait(timeout: .now() + timeout) == .success {
            eof.signal()
        }
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }

    private func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        if data.count > Self.maxRetainedBytes {
            data.removeFirst(data.count - Self.maxRetainedBytes)
        }
        var lines: [String] = []
        if handler != nil {
            partialLine.append(chunk)
            while let newline = partialLine.firstIndex(of: UInt8(ascii: "\n")) {
                lines.append(Self.decodeLine(partialLine[partialLine.startIndex..<newline]))
                partialLine.removeSubrange(partialLine.startIndex...newline)
            }
        }
        lock.unlock()
        emit(lines)
    }

    private func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        var lines: [String] = []
        if handler != nil, !partialLine.isEmpty {
            lines.append(Self.decodeLine(partialLine))
            partialLine.removeAll()
        }
        lock.unlock()
        emit(lines)
        eof.signal()
    }

    private func emit(_ lines: [String]) {
        guard let handler else {
            return
        }
        for line in lines {
            handler(stream, line)
        }
    }

    private static func decodeLine(_ bytes: Data) -> String {
        var line = String(decoding: bytes, as: UTF8.self)
        if line.hasSuffix("\r") {
            line.removeLast()
        }
        return line
    }
}

actor ProcessHandle {
    static let outputDrainTimeout: TimeInterval = 2

    private let process: Process?
    private let stdoutCollector: ProcessOutputCollector?
    private let stderrCollector: ProcessOutputCollector?
    private let command: [String]?
    private let waitAsyncBlock: (() async throws -> ProcessResult)?
    private let terminateBlock: (() -> Void)?
    private var cachedResult: Result<ProcessResult, Error>?
    private var waiters: [UUID: CheckedContinuation<ProcessResult, Error>] = [:]
    private var terminationHandlerInstalled = false

    init(
        process: Process,
        stdoutCollector: ProcessOutputCollector,
        stderrCollector: ProcessOutputCollector,
        command: [String]
    ) {
        self.process = process
        self.stdoutCollector = stdoutCollector
        self.stderrCollector = stderrCollector
        self.command = command
        self.waitAsyncBlock = nil
        self.terminateBlock = nil
    }

    init(
        waitAsync: @escaping () async throws -> ProcessResult,
        terminate: @escaping () -> Void
    ) {
        self.process = nil
        self.stdoutCollector = nil
        self.stderrCollector = nil
        self.command = nil
        self.waitAsyncBlock = waitAsync
        self.terminateBlock = terminate
    }

    func waitAsync() async throws -> ProcessResult {
        if let waitAsyncBlock {
            return try await waitAsyncBlock()
        }
        if let cachedResult {
            return try cachedResult.get()
        }
        guard let process else {
            throw ProcessRunnerError.invalidCommand
        }
        if !process.isRunning {
            return try resolveResult().get()
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if let cachedResult {
                    continuation.resume(with: cachedResult)
                    return
                }
                waiters[waiterID] = continuation
                installTerminationHandlerIfNeeded()
                if !process.isRunning {
                    waiters.removeValue(forKey: waiterID)
                    continuation.resume(with: resolveResult())
                }
            }
        }, onCancel: {
            Task { await cancelWaiter(id: waiterID) }
        })
    }

    func terminate() {
        if let terminateBlock {
            terminateBlock()
            return
        }
        guard let process, process.isRunning else {
            return
        }
        process.terminate()
    }

    static func exitCode(status: Int32, reason: Process.TerminationReason) -> Int32 {
        reason == .uncaughtSignal ? 128 + status : status
    }

    private func resolveResult() -> Result<ProcessResult, Error> {
        if let cachedResult {
            return cachedResult
        }
        guard let process, let stdoutCollector, let stderrCollector, let command else {
            let failure = Result<ProcessResult, Error>.failure(ProcessRunnerError.invalidCommand)
            cachedResult = failure
            return failure
        }
        let stdout = stdoutCollector.collected(timeout: Self.outputDrainTimeout)
        let stderr = stderrCollector.collected(timeout: Self.outputDrainTimeout)
        let exitCode = Self.exitCode(status: process.terminationStatus, reason: process.terminationReason)
        let result: Result<ProcessResult, Error>
        if exitCode != 0 {
            result = .failure(ProcessRunnerError.failed(exitCode: exitCode, stdout: stdout, stderr: stderr, command: command))
        } else {
            result = .success(ProcessResult(stdout: stdout, stderr: stderr, exitCode: exitCode))
        }
        cachedResult = result
        return result
    }

    private func installTerminationHandlerIfNeeded() {
        guard !terminationHandlerInstalled, let process else {
            return
        }
        terminationHandlerInstalled = true
        process.terminationHandler = { [weak self] _ in
            guard let self else {
                return
            }
            Task { await self.processDidExit() }
        }
    }

    private func processDidExit() {
        let result = resolveResult()
        resumeWaiters(with: result)
    }

    private func resumeWaiters(with result: Result<ProcessResult, Error>) {
        let pending = waiters
        waiters = [:]
        for continuation in pending.values {
            continuation.resume(with: result)
        }
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
        if cachedResult == nil, let process, process.isRunning {
            process.terminate()
        }
    }
}

enum ProcessRunnerError: Error {
    case failed(exitCode: Int32, stdout: String, stderr: String, command: [String])
    case invalidCommand
}

extension ProcessRunnerError: CustomStringConvertible {
    var description: String {
        switch self {
        case let .failed(exitCode, stdout, stderr, command):
            return "\(command.first ?? "process") failed with exit code \(exitCode); stdout: \(stdout); stderr: \(stderr)"
        case .invalidCommand:
            return "invalid command"
        }
    }
}

protocol ProcessRunning: Sendable {
    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult?
    func start(
        executable: String,
        arguments: [String],
        environment: [String: String],
        outputHandler: ProcessOutputHandler?
    ) throws -> ProcessHandle
}

extension ProcessRunning {
    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: [:], wait: wait)
    }

    func start(executable: String, arguments: [String], environment: [String: String] = [:]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputHandler: nil)
    }
}

struct SystemProcessRunner: ProcessRunning, Sendable {
    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        let handle = try start(executable: executable, arguments: arguments, environment: environment)
        guard wait else {
            return nil
        }
        return try await handle.waitAsync()
    }

    func start(
        executable: String,
        arguments: [String],
        environment: [String: String],
        outputHandler: ProcessOutputHandler?
    ) throws -> ProcessHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let command = [executable] + arguments
        process.arguments = command
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        }
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdoutCollector = ProcessOutputCollector(pipe: stdoutPipe, stream: .stdout, handler: outputHandler)
        let stderrCollector = ProcessOutputCollector(pipe: stderrPipe, stream: .stderr, handler: outputHandler)
        try process.run()
        return ProcessHandle(
            process: process,
            stdoutCollector: stdoutCollector,
            stderrCollector: stderrCollector,
            command: command
        )
    }
}
