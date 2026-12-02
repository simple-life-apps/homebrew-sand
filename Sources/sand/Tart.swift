import Foundation

enum TartError: Error, CustomStringConvertible {
    case emptyIP
    case runExited(name: String, exit: TartRunExit)

    var isRunExited: Bool {
        if case .runExited = self {
            return true
        }
        return false
    }

    var description: String {
        switch self {
        case .emptyIP:
            return "tart ip returned no address"
        case let .runExited(name, exit):
            return "VM \(name) is not running: \(exit)"
        }
    }
}

struct TartRunExit: Sendable, CustomStringConvertible {
    let exitCode: Int32
    let stderr: String
    let duration: TimeInterval

    var lastStderrLine: String? {
        stderr
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { !$0.isEmpty })
    }

    var description: String {
        var text = "tart run exited with \(Self.exitLabel(exitCode)) after \(String(format: "%.1f", duration))s"
        if let lastStderrLine {
            text += ": \(lastStderrLine)"
        }
        return text
    }

    static func exitLabel(_ exitCode: Int32) -> String {
        if exitCode > 128, exitCode < 160 {
            return "exit code \(exitCode) (signal \(exitCode - 128))"
        }
        return "exit code \(exitCode)"
    }
}

actor TartRunSession {
    let name: String
    private var exit: TartRunExit?
    private var waiters: [UUID: CheckedContinuation<TartRunExit?, Never>] = [:]

    init(name: String) {
        self.name = name
    }

    var currentExit: TartRunExit? {
        exit
    }

    func waitForExit() async -> TartRunExit? {
        if let exit {
            return exit
        }
        let id = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if let exit {
                    continuation.resume(returning: exit)
                } else if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiters[id] = continuation
                }
            }
        }, onCancel: {
            Task { await self.cancelWaiter(id: id) }
        })
    }

    func record(_ exit: TartRunExit) {
        guard self.exit == nil else {
            return
        }
        self.exit = exit
        let pending = waiters
        waiters = [:]
        for continuation in pending.values {
            continuation.resume(returning: exit)
        }
    }

    private func cancelWaiter(id: UUID) {
        waiters.removeValue(forKey: id)?.resume(returning: nil)
    }
}

struct Tart: Sendable {
    enum VMStatus {
        case missing
        case stopped
        case running
    }
    struct DirectoryMount: Equatable {
        let hostPath: String
        let name: String
        let readOnly: Bool

        var runArgument: String {
            var options: [String] = []
            if readOnly {
                options.append("ro")
            }
            if options.isEmpty {
                return "\(name):\(hostPath)"
            }
            return "\(name):\(hostPath):" + options.joined(separator: ",")
        }
    }

    struct RunOptions {
        let directoryMounts: [DirectoryMount]
        let noAudio: Bool
        let noGraphics: Bool
        let noClipboard: Bool
        var rootDiskOpts: String? = nil

        static let `default` = RunOptions(directoryMounts: [], noAudio: false, noGraphics: true, noClipboard: false)
    }

    struct Display {
        let width: Int
        let height: Int
        let unit: String?

        var argument: String {
            let suffix = unit.map { $0 } ?? ""
            return "\(width)x\(height)\(suffix)"
        }
    }

    let processRunner: ProcessRunning
    let logger: Logger

    init(processRunner: ProcessRunning, logger: Logger) {
        self.processRunner = processRunner
        self.logger = logger
    }

    func version() async throws -> String {
        let result = try await run(arguments: ["--version"], wait: true)
        return (result?.stdout ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func prepare(source: String) async throws {
        if try await hasOCI(source: source) {
            return
        }
        try await pull(source: source)
    }

    func pull(source: String) async throws {
        _ = try await run(arguments: ["pull", source], wait: true)
    }

    func clone(source: String, name: String) async throws {
        _ = try await run(arguments: ["clone", source, name], wait: true)
    }

    func set(
        name: String,
        cpuCores: Int?,
        memoryMb: Int?,
        display: Display?,
        displayRefit: Bool?,
        diskSizeGb: Int?
    ) async throws {
        var arguments = ["set", name]
        if let cpuCores {
            arguments.append(contentsOf: ["--cpu", String(cpuCores)])
        }
        if let memoryMb {
            arguments.append(contentsOf: ["--memory", String(memoryMb)])
        }
        if let display {
            arguments.append(contentsOf: ["--display", display.argument])
        }
        if let displayRefit {
            arguments.append(displayRefit ? "--display-refit" : "--no-display-refit")
        }
        if let diskSizeGb {
            arguments.append(contentsOf: ["--disk-size", String(diskSizeGb)])
        }
        guard arguments.count > 2 else {
            return
        }
        _ = try await run(arguments: arguments, wait: true)
    }

    @discardableResult
    func run(name: String, options: RunOptions = .default) async throws -> TartRunSession {
        var arguments = ["run", name]
        if options.noGraphics {
            arguments.append("--no-graphics")
        }
        if options.noAudio {
            arguments.append("--no-audio")
        }
        if options.noClipboard {
            arguments.append("--no-clipboard")
        }
        if let rootDiskOpts = options.rootDiskOpts, !rootDiskOpts.isEmpty {
            arguments.append("--root-disk-opts=\(rootDiskOpts)")
        }
        for mount in options.directoryMounts {
            arguments.append("--dir")
            arguments.append(mount.runArgument)
        }
        logger.debug("tart \(arguments.joined(separator: " "))")
        let logger = logger
        let handle = try processRunner.start(
            executable: "tart",
            arguments: arguments,
            environment: [:],
            outputHandler: { stream, line in
                guard !line.trimmingCharacters(in: .whitespaces).isEmpty else {
                    return
                }
                let message = "tart run \(name) \(stream.rawValue): \(line)"
                if stream == .stderr {
                    logger.warning(message)
                } else {
                    logger.info(message)
                }
            }
        )
        let session = TartRunSession(name: name)
        let startedAt = Date()
        Task {
            let exitCode: Int32
            let stderr: String
            do {
                let result = try await handle.waitAsync()
                exitCode = result.exitCode
                stderr = result.stderr
            } catch let ProcessRunnerError.failed(code, _, err, _) {
                exitCode = code
                stderr = err
            } catch {
                exitCode = -1
                stderr = String(describing: error)
            }
            let exit = TartRunExit(exitCode: exitCode, stderr: stderr, duration: Date().timeIntervalSince(startedAt))
            if exitCode == 0 {
                logger.info("VM \(name): \(exit)")
            } else {
                logger.error("VM \(name): \(exit)")
            }
            await session.record(exit)
        }
        return session
    }

    func ip(name: String, wait: Int, unlessExited session: TartRunSession) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await ip(name: name, wait: wait)
            }
            group.addTask {
                guard let exit = await session.waitForExit() else {
                    throw CancellationError()
                }
                throw TartError.runExited(name: name, exit: exit)
            }
            defer { group.cancelAll() }
            guard let address = try await group.next() else {
                throw CancellationError()
            }
            return address
        }
    }

    func ip(name: String, wait: Int) async throws -> String {
        let result = try await run(arguments: ["ip", name, "--wait", String(wait)], wait: true)
        let value = result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.isEmpty {
            throw TartError.emptyIP
        }
        return value
    }

    func stop(name: String, timeout: Int? = nil) async throws {
        var arguments = ["stop", name]
        if let timeout {
            arguments.append(contentsOf: ["--timeout", String(timeout)])
        }
        _ = try await run(arguments: arguments, wait: true)
    }

    func delete(name: String) async throws {
        _ = try await run(arguments: ["delete", name], wait: true)
    }

    func isRunning(name: String) async throws -> Bool {
        return try await status(name: name) == .running
    }

    func status(name: String) async throws -> VMStatus {
        let result = try await run(arguments: ["list", "--format", "json"], wait: true)
        let output = result?.stdout ?? ""
        guard let entry = entryFromJSON(output: output, name: name) else {
            return .missing
        }
        if entry.running == true {
            return .running
        }
        return .stopped
    }

    private func hasOCI(source: String) async throws -> Bool {
        let result = try await run(arguments: ["list", "--source", "oci", "--quiet"], wait: true)
        let output = result?.stdout ?? ""
        let expected = normalizeOCI(source)
        return output
            .split(separator: "\n")
            .map { normalizeOCI(String($0)) }
            .contains(expected)
    }

    private func normalizeOCI(_ source: String) -> String {
        let prefix = "oci://"
        if source.hasPrefix(prefix) {
            return String(source.dropFirst(prefix.count))
        }
        return source
    }

    private struct TartListEntry: Decodable {
        let name: String
        let running: Bool?

        private enum CodingKeys: String, CodingKey {
            case name = "Name"
            case running = "Running"
        }
    }

    private func entryFromJSON(output: String, name: String) -> TartListEntry? {
        guard let data = output.data(using: .utf8) else {
            return nil
        }
        guard let entries = try? JSONDecoder().decode([TartListEntry].self, from: data) else {
            return nil
        }
        return entries.first(where: { $0.name == name })
    }


    private func run(arguments: [String], wait: Bool) async throws -> ProcessResult? {
        logger.debug("tart \(arguments.joined(separator: " "))")
        return try await processRunner.run(executable: "tart", arguments: arguments, wait: wait)
    }
}
