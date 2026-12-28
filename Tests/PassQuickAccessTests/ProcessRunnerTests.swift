// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import PassQuickAccess

final class ProcessRunnerTests: XCTestCase {
    private func run(_ script: String, timeout: Duration = .seconds(10)) async throws -> ProcessResult {
        try await SystemProcessRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            timeout: timeout
        )
    }

    func testReturnsBothStreamsAndTheStatus() async throws {
        let result = try await run("printf out; printf err >&2; exit 3")
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "out")
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "err")
        XCTAssertEqual(result.status, 3)
    }

    /// Well past the 64 KB a pipe holds, on both streams at once.
    func testLargeOutputOnBothStreamsDoesNotDeadlock() async throws {
        let result = try await run("head -c 5000000 /dev/zero; head -c 1000000 /dev/zero >&2")
        XCTAssertEqual(result.stdout.count, 5_000_000)
        XCTAssertEqual(result.stderr.count, 1_000_000)
    }

    /// The child reports what its own output is connected to: a vault listing
    /// holds every password, so it must never be a file.
    func testOutputNeverGoesThroughAFile() async throws {
        let result = try await run("""
        if [ -p /dev/fd/1 ]; then printf pipe; else printf file; fi
        if [ -p /dev/fd/2 ]; then printf pipe >&2; else printf file >&2; fi
        """)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "pipe")
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "pipe")
    }

    /// `ssh-agent daemon start` leaves a process behind that can keep the output
    /// open, and waiting for end of file would wait for the daemon.
    func testDoesNotWaitForABackgroundProcessHoldingTheOutput() async throws {
        let start = Date()
        let result = try await run("sleep 5 & printf started")
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "started")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testTimesOut() async throws {
        do {
            _ = try await run("exec sleep 5", timeout: .milliseconds(200))
            XCTFail("expected a timeout")
        } catch PassCLIError.timedOut {}
    }

    func testTimesOutWhileTheChildKeepsWriting() async throws {
        do {
            _ = try await run("exec yes", timeout: .milliseconds(200))
            XCTFail("expected a timeout")
        } catch PassCLIError.timedOut {}
    }
}
