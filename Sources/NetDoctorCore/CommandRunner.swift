import Foundation

public struct CommandOutput: Sendable, Equatable {
    public var stdout: String
    public var stderr: String
    public var exitCode: Int32
    public var timedOut: Bool
    public var durationMilliseconds: Int

    public init(
        stdout: String,
        stderr: String,
        exitCode: Int32,
        timedOut: Bool = false,
        durationMilliseconds: Int = 0
    ) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.durationMilliseconds = durationMilliseconds
    }

    public var combined: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public var succeeded: Bool {
        exitCode == 0 && !timedOut
    }
}

public protocol CommandRunning: Sendable {
    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async -> CommandOutput
}

private final class CommandContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var hasResumed = false
    private let continuation: CheckedContinuation<CommandOutput, Never>

    init(_ continuation: CheckedContinuation<CommandOutput, Never>) {
        self.continuation = continuation
    }

    func resume(_ output: CommandOutput) {
        lock.lock()
        defer { lock.unlock() }
        guard !hasResumed else { return }
        hasResumed = true
        continuation.resume(returning: output)
    }
}

public final class ProcessCommandRunner: CommandRunning, @unchecked Sendable {
    public init() {}

    public func run(
        _ executable: String,
        arguments: [String],
        timeout: TimeInterval = 10
    ) async -> CommandOutput {
        await withCheckedContinuation { continuation in
            let process = Process()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            let started = Date()

            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let gate = CommandContinuationGate(continuation)
            let timedOutFlag = TimeoutFlag()

            process.terminationHandler = { finished in
                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let elapsed = Int(Date().timeIntervalSince(started) * 1_000)
                if timedOutFlag.isTimedOut {
                    gate.resume(
                        CommandOutput(
                            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                            stderr: "命令超时：\(executable) \(arguments.joined(separator: " "))",
                            exitCode: 124,
                            timedOut: true,
                            durationMilliseconds: elapsed
                        )
                    )
                    return
                }
                gate.resume(
                    CommandOutput(
                        stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                        stderr: String(data: stderrData, encoding: .utf8) ?? "",
                        exitCode: finished.terminationStatus,
                        durationMilliseconds: elapsed
                    )
                )
            }

            do {
                try process.run()
            } catch {
                gate.resume(
                    CommandOutput(
                        stdout: "",
                        stderr: error.localizedDescription,
                        exitCode: 127,
                        durationMilliseconds: Int(Date().timeIntervalSince(started) * 1_000)
                    )
                )
                return
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                guard process.isRunning else { return }
                timedOutFlag.markTimedOut()
                process.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                    gate.resume(
                        CommandOutput(
                            stdout: "",
                            stderr: "命令超时：\(executable) \(arguments.joined(separator: " "))",
                            exitCode: 124,
                            timedOut: true,
                            durationMilliseconds: Int(Date().timeIntervalSince(started) * 1_000)
                        )
                    )
                }
            }

            DispatchQueue.global(qos: .utility).async {
                while process.isRunning {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let elapsed = Int(Date().timeIntervalSince(started) * 1_000)
                if timedOutFlag.isTimedOut {
                    gate.resume(
                        CommandOutput(
                            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                            stderr: "命令超时：\(executable) \(arguments.joined(separator: " "))",
                            exitCode: 124,
                            timedOut: true,
                            durationMilliseconds: elapsed
                        )
                    )
                    return
                }
                gate.resume(
                    CommandOutput(
                        stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                        stderr: String(data: stderrData, encoding: .utf8) ?? "",
                        exitCode: process.terminationStatus,
                        durationMilliseconds: elapsed
                    )
                )
            }
        }
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isTimedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func markTimedOut() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
