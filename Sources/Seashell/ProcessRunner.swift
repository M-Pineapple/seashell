import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Result of running a subprocess via `ProcessRunner`.
public struct ProcessResult: Sendable, Equatable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    public let timedOut: Bool

    public init(stdout: String, stderr: String, exitCode: Int32, timedOut: Bool = false) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.timedOut = timedOut
    }
}

private final class LockedState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class SendableProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) {
        self.process = process
    }
}

private final class SendableFileHandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) {
        self.handle = handle
    }
}

/// Shared subprocess runner that drains stdout and stderr concurrently before
/// waiting for process exit (preventing pipe-buffer deadlocks) and enforces
/// bounded execution timeouts.
public enum ProcessRunner {

    /// Default output capture cap per stream (10 MB). Excess bytes are still
    /// drained so the child never blocks on write(2).
    public static let defaultMaxOutputBytes = 10 * 1024 * 1024

    /// Run a subprocess asynchronously, draining stdout and stderr concurrently.
    public static func run(
        executablePath: String,
        arguments: [String] = [],
        currentDirectory: String? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval? = 60,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) async throws -> ProcessResult {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let currentDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
        }
        if let environment {
            process.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        try process.run()

        let processBox = SendableProcessBox(process)
        let outHandleBox = SendableFileHandleBox(outPipe.fileHandleForReading)
        let errHandleBox = SendableFileHandleBox(errPipe.fileHandleForReading)

        let stdoutBox = LockedState(Data())
        let stderrBox = LockedState(Data())
        let readGroup = DispatchGroup()

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = drainPipe(outHandleBox.handle, maxBytes: maxOutputBytes)
            stdoutBox.withLock { $0 = data }
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = drainPipe(errHandleBox.handle, maxBytes: maxOutputBytes)
            stderrBox.withLock { $0 = data }
            readGroup.leave()
        }

        struct RunState {
            var finished = false
            var timedOut = false
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let runState = LockedState(RunState())
                let timerBox = LockedState<DispatchSourceTimer?>(nil)

                let finish: @Sendable (Int32, Bool) -> Void = { exitCode, forceTimedOut in
                    let outcome: (shouldResume: Bool, timedOut: Bool) = runState.withLock { state in
                        if state.finished { return (false, state.timedOut) }
                        state.finished = true
                        if forceTimedOut { state.timedOut = true }
                        return (true, state.timedOut)
                    }
                    guard outcome.shouldResume else { return }

                    timerBox.withLock { timer in
                        timer?.cancel()
                        timer = nil
                    }

                    let outData = stdoutBox.withLock { $0 }
                    let errData = stderrBox.withLock { $0 }
                    let stdout = String(data: outData, encoding: .utf8) ?? ""
                    let stderr = String(data: errData, encoding: .utf8) ?? ""
                    continuation.resume(
                        returning: ProcessResult(
                            stdout: stdout,
                            stderr: stderr,
                            exitCode: outcome.timedOut ? -1 : exitCode,
                            timedOut: outcome.timedOut
                        )
                    )
                }

                if let timeout, timeout > 0 {
                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                    let deadlineNanos = UInt64(timeout * 1_000_000_000)
                    timer.schedule(deadline: .now() + .nanoseconds(Int(min(deadlineNanos, UInt64(Int.max)))))
                    timer.setEventHandler {
                        let shouldTerminate = runState.withLock { state -> Bool in
                            if state.finished { return false }
                            state.timedOut = true
                            return true
                        }
                        guard shouldTerminate else { return }
                        terminateProcess(processBox.process)
                        _ = readGroup.wait(timeout: .now() + .milliseconds(250))
                        finish(-1, true)
                    }
                    timerBox.withLock { $0 = timer }
                    timer.resume()
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    processBox.process.waitUntilExit()
                    _ = readGroup.wait(timeout: .now() + .seconds(5))
                    finish(processBox.process.terminationStatus, false)
                }
            }
        } onCancel: {
            terminateProcess(processBox.process)
        }
    }

    /// Synchronous variant for non-async callers. Drains stdout and stderr
    /// concurrently on background queues before waiting for process exit.
    public static func runSync(
        executablePath: String,
        arguments: [String] = [],
        currentDirectory: String? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval? = 60,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let currentDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
        }
        if let environment {
            process.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        try process.run()

        let processBox = SendableProcessBox(process)
        let outHandleBox = SendableFileHandleBox(outPipe.fileHandleForReading)
        let errHandleBox = SendableFileHandleBox(errPipe.fileHandleForReading)

        let stdoutBox = LockedState(Data())
        let stderrBox = LockedState(Data())
        let readGroup = DispatchGroup()

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = drainPipe(outHandleBox.handle, maxBytes: maxOutputBytes)
            stdoutBox.withLock { $0 = data }
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = drainPipe(errHandleBox.handle, maxBytes: maxOutputBytes)
            stderrBox.withLock { $0 = data }
            readGroup.leave()
        }

        let exitSemaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            processBox.process.waitUntilExit()
            _ = readGroup.wait(timeout: .now() + .seconds(5))
            exitSemaphore.signal()
        }

        let timedOut: Bool
        if let timeout, timeout > 0 {
            let waitResult = exitSemaphore.wait(timeout: .now() + timeout)
            timedOut = (waitResult == .timedOut)
        } else {
            exitSemaphore.wait()
            timedOut = false
        }

        if timedOut {
            terminateProcess(processBox.process)
            _ = readGroup.wait(timeout: .now() + .milliseconds(250))
        }

        let stdout = String(data: stdoutBox.withLock { $0 }, encoding: .utf8) ?? ""
        let stderr = String(data: stderrBox.withLock { $0 }, encoding: .utf8) ?? ""
        let exitCode: Int32 = timedOut ? -1 : process.terminationStatus
        return ProcessResult(stdout: stdout, stderr: stderr, exitCode: exitCode, timedOut: timedOut)
    }

    // MARK: - Private Helpers

    private static func drainPipe(_ handle: FileHandle, maxBytes: Int) -> Data {
        var collected = Data()
        let chunkSize = 65_536
        while true {
            let chunk: Data
            do {
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else {
                    break
                }
                chunk = data
            } catch {
                break
            }
            if collected.count < maxBytes {
                let remaining = maxBytes - collected.count
                if chunk.count <= remaining {
                    collected.append(chunk)
                } else {
                    collected.append(chunk.prefix(remaining))
                }
            }
        }
        return collected
    }

    private static func terminateProcess(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        let deadline = Date().addingTimeInterval(0.25)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning && pid > 0 {
            _ = kill(pid, SIGKILL)
        }
    }
}
