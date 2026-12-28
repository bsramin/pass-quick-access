// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

struct ProcessResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

/// Abstraction over spawning a child process, so `PassCLIClient` can be driven
/// by a fake in tests instead of touching the real `pass-cli` binary.
protocol ProcessRunning: Sendable {
    func run(executable: URL, arguments: [String], environment: [String: String]?, timeout: Duration) async throws -> ProcessResult
}

extension ProcessRunning {
    /// Convenience for the common case of inheriting the parent environment.
    func run(executable: URL, arguments: [String], timeout: Duration) async throws -> ProcessResult {
        try await run(executable: executable, arguments: arguments, environment: nil, timeout: timeout)
    }
}

/// Runs the process for real. Output is read through pipes, never a file,
/// because a vault listing carries every password in it. Both pipes are drained
/// while the process runs, so a large listing can't fill one and deadlock.
struct SystemProcessRunner: ProcessRunning {
    func run(executable: URL, arguments: [String], environment: [String: String]?, timeout: Duration) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try Self.runSynchronously(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
                })
            }
        }
    }

    private static func runSynchronously(
        executable: URL,
        arguments: [String],
        environment: [String: String]?,
        timeout: Duration
    ) throws -> ProcessResult {
        let outputPipe = Pipe()
        let errorPipe = Pipe()

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        if let environment {
            // Merge over the inherited environment so the child keeps PATH and the
            // rest while gaining the added keys (e.g. a one-shot login token).
            var merged = ProcessInfo.processInfo.environment
            merged.merge(environment) { _, added in added }
            process.environment = merged
        }

        do {
            try process.run()
        } catch {
            throw PassCLIError.launchFailed(underlying: error)
        }

        var output = PipeDrain(outputPipe)
        var error = PipeDrain(errorPipe)
        let deadline = Date().addingTimeInterval(timeout.seconds)
        var didTimeOut = false
        while true {
            // Sampled before draining: once the process is gone, everything it
            // wrote is already in the pipes and one more pass collects it. End of
            // file is not awaited, because a daemon it left behind may hold the
            // pipes open for as long as it lives.
            let isRunning = process.isRunning
            output.readAvailable()
            error.readAvailable()
            guard isRunning else { break }
            if Date() >= deadline {
                process.terminate()
                didTimeOut = true
                break
            }
            PipeDrain.wait(for: output, error, milliseconds: 20)
        }
        process.waitUntilExit()

        if didTimeOut {
            throw PassCLIError.timedOut
        }

        return ProcessResult(
            status: process.terminationStatus,
            stdout: output.data,
            stderr: error.data
        )
    }
}

/// Collects what a child writes to a pipe without ever blocking on it.
private struct PipeDrain {
    private(set) var data = Data()
    private let handle: FileHandle
    private var isAtEnd = false

    init(_ pipe: Pipe) {
        handle = pipe.fileHandleForReading
        let descriptor = handle.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
    }

    /// Bounded, so a child that never stops writing can't keep the caller from
    /// checking its deadline. The bound is far above what a pipe can hold.
    mutating func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        for _ in 0..<16 where !isAtEnd {
            let count = read(handle.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer[..<count])
            } else if count == 0 {
                isAtEnd = true
            } else if errno != EINTR {
                return
            }
        }
    }

    /// Returns as soon as either pipe has something to read, or after the
    /// timeout. `poll` skips a negative descriptor, so a finished pipe doesn't
    /// wake it over and over.
    static func wait(for first: PipeDrain, _ second: PipeDrain, milliseconds: Int32) {
        var descriptors = [first, second].map { drain in
            pollfd(fd: drain.isAtEnd ? -1 : drain.handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        _ = poll(&descriptors, nfds_t(descriptors.count), milliseconds)
    }
}

private extension Duration {
    var seconds: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
