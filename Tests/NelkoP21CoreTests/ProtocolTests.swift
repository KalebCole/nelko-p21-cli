import Foundation
@testable import NelkoP21Core
import XCTest

final class ProtocolTests: XCTestCase {
    let printArgs = ["print", "--text", "Hello", "--yes", "--json"]

    func testReadinessFramingAndExactMTUChunksThenAcknowledgement() throws {
        let fake = FakeTransport()
        fake.session.replies = [Response(Data([0])), Response(knownAck)]
        let result = try XCTUnwrap(try jsonObject(fake.cli.run(printArgs))["result"] as? [String: Any])
        XCTAssertEqual(result["printer_acknowledged"] as? Bool, true)
        XCTAssertEqual(result["state"] as? String, "acknowledged")
        XCTAssertEqual(result["ack_bytes"] as? Int, 16)
        XCTAssertEqual(result["ack_hex"] as? String, knownAck.hex)
        XCTAssertEqual(result["job_bytes"] as? Int, 3515)
        XCTAssertEqual(fake.session.writes.first, Data([27, 33, 63, 13, 10]))
        XCTAssertEqual(fake.session.writes.dropFirst().map(\.count), [666, 666, 666, 666, 666, 185])
        let combined = fake.session.writes.dropFirst().reduce(into: Data()) { $0.append($1) }
        XCTAssertEqual(combined, try PreparedJob(.text(["Hello"])).data)
        XCTAssertEqual(result["sha256"] as? String, combined.sha256)
        XCTAssertEqual(fake.opened, [defaultDevice.id])
        XCTAssertEqual(fake.session.closeCount, 1)
    }

    func testUnexpectedReadinessBytesNeverWriteJob() throws {
        for response in [Response(Data([1])), Response(Data([0, 0])), Response(Data([0]), truncated: true)] {
            let fake = FakeTransport()
            fake.session.replies = [response]
            _ = try assertFailure(fake.cli.run(printArgs), .notReady, exit: 7, mayHavePrinted: false)
            XCTAssertEqual(fake.session.writes, [P21Protocol.readiness])
            XCTAssertEqual(fake.session.closeCount, 1)
        }
    }

    func testSilentReadinessNeverWritesJob() throws {
        let fake = FakeTransport()
        _ = try assertFailure(fake.cli.run(printArgs), .readinessTimeout, exit: 7, mayHavePrinted: false)
        XCTAssertEqual(fake.session.writes, [P21Protocol.readiness])
        XCTAssertEqual(fake.session.closeCount, 1)
    }

    func testMissingAckNeverReopensOrResends() throws {
        let fake = FakeTransport()
        fake.session.replies = [Response(Data([0]))]
        _ = try assertFailure(fake.cli.run(printArgs + ["--ack-timeout", "0.5"]), .ackTimeout, exit: 8, mayHavePrinted: true)
        XCTAssertEqual(fake.session.deadlines.map(\.deadline), [10.75, 10.8])
        XCTAssertEqual(fake.session.deadlines.map(\.trailingGrace), [0.3, 0.3])
        XCTAssertEqual(fake.session.writes.count, 7)
        XCTAssertEqual(fake.opened.count, 1)
        XCTAssertEqual(fake.session.closeCount, 1)
    }

    func testAckLengthAndOverflowAreInvalid() throws {
        for reply in [Response(Data([0])), Response(Data(repeating: 0, count: 17)), Response(knownAck, truncated: true)] {
            let fake = FakeTransport()
            fake.session.replies = [Response(Data([0])), reply]
            _ = try assertFailure(fake.cli.run(printArgs), .ackInvalid, exit: 8, mayHavePrinted: true)
            XCTAssertEqual(fake.session.writes.count, 7)
            XCTAssertEqual(fake.opened.count, 1)
            XCTAssertEqual(fake.session.closeCount, 1)
        }
    }

    func testAnyFailedJobWriteIsAmbiguousWithoutRetryOrAckRead() throws {
        for chunk in [2, 4] {
            let fake = FakeTransport()
            fake.session.replies = [Response(Data([0])), Response(knownAck)]
            fake.session.failWriteNumber = chunk
            _ = try assertFailure(fake.cli.run(printArgs), .transportWriteFailed, exit: 8, mayHavePrinted: true)
            XCTAssertEqual(fake.session.writes.count, chunk)
            XCTAssertEqual(fake.session.deadlines.count, 1)
            XCTAssertEqual(fake.opened.count, 1)
            XCTAssertEqual(fake.session.closeCount, 1)
        }
    }

    func testFailedReadinessWriteIsPreJobSessionFailure() throws {
        let fake = FakeTransport()
        fake.session.failWriteNumber = 1
        _ = try assertFailure(fake.cli.run(printArgs), .transportWriteFailed, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(fake.session.writes, [P21Protocol.readiness])
        XCTAssertEqual(fake.session.deadlines.count, 0)
    }

    func testMtuIsRecheckedForEachWrite() throws {
        let fake = FakeTransport()
        fake.session.replies = [Response(Data([0])), Response(knownAck)]
        fake.session.afterWrite = { [weak session = fake.session] count in if count == 2 { session?.mtu = 500 } }
        XCTAssertEqual(fake.cli.run(printArgs).exitCode, 0)
        XCTAssertEqual(fake.session.writes.dropFirst().map(\.count), [666, 500, 500, 500, 500, 500, 349])
    }

    func testBusyOpenRetriesOnlyAfterTransportClears() {
        let fake = FakeTransport()
        fake.openBlockStates = [true, false, true, true, false]
        fake.openFailures = [.busy]
        fake.session.replies = [Response(Data([0])), Response(knownAck)]
        XCTAssertEqual(fake.cli.run(printArgs).exitCode, 0)
        XCTAssertEqual(fake.openBlockChecks, 5)
        XCTAssertEqual(fake.clock.pauses, [0.25, 0.25, 0.25, 0.25])
        XCTAssertEqual(fake.opened.count, 2)
        XCTAssertEqual(fake.session.writes.count, 7)
    }

    func testPersistentOpenBlockAndRepeatedOpenBusyAreBounded() throws {
        let blocked = FakeTransport()
        blocked.staysBlocked = true
        _ = try assertFailure(blocked.cli.run(printArgs + ["--acl-timeout", "0.5"]),
                              .transportBusy, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(blocked.clock.pauses, [0.25, 0.25])
        XCTAssertTrue(blocked.opened.isEmpty)
        let busy = FakeTransport()
        busy.openFailures = [.busy, .busy, .busy]
        _ = try assertFailure(busy.cli.run(printArgs), .transportBusy, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(busy.opened.count, 3)
        XCTAssertTrue(busy.session.writes.isEmpty)
    }

    func testOpenFailuresAndZeroMtuDoNotSend() throws {
        let rejected = FakeTransport()
        rejected.openFailures = [.open]
        _ = try assertFailure(rejected.cli.run(printArgs), .transportOpenFailed, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(rejected.opened.count, 1)
        XCTAssertTrue(rejected.session.writes.isEmpty)
        let noMtu = FakeTransport()
        noMtu.session.mtu = 0
        _ = try assertFailure(noMtu.cli.run(printArgs), .transportOpenFailed, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(noMtu.session.closeCount, 1)
        XCTAssertTrue(noMtu.session.writes.isEmpty)
    }

    func testBatchPollsSubsequentReadinessInTheSameSession() throws {
        try withBatch { path in
            let fake = FakeTransport()
            fake.session.replies = [Response(Data([0])), Response(knownAck), Response(Data([1])), Response(Data()),
                                    Response(Data([0])), Response(knownAck), Response(Data([0])), Response(knownAck)]
            let reply = fake.cli.run(["print-batch", "--file", path, "--yes"])
            XCTAssertEqual(reply.exitCode, 0)
            let result = try XCTUnwrap(try jsonObject(reply)["result"] as? [String: Any])
            XCTAssertEqual(result["completed_count"] as? Int, 3)
            XCTAssertEqual((result["jobs"] as? [[String: Any]])?.compactMap { $0["index"] as? Int }, [1, 2, 3])
            XCTAssertEqual(fake.opened.count, 1)
            XCTAssertEqual(fake.session.closeCount, 1)
            XCTAssertEqual(fake.session.writes.filter { $0 == P21Protocol.readiness }.count, 5)
            XCTAssertEqual(fake.session.writes.filter { $0.starts(with: JobEncoder.header) }.count, 3)
            XCTAssertEqual(fake.clock.pauses, [0.25, 0.25])
        }
    }

    func testBatchStopsAtFirstAckFailureAndNeverResends() throws {
        try withBatch { path in
            let fake = FakeTransport()
            fake.session.replies = [Response(Data([0])), Response(knownAck), Response(Data([0])), Response(Data([1])),
                                    Response(Data([0])), Response(knownAck)]
            let error = try assertFailure(fake.cli.run(["print-batch", "--file", path, "--yes"]),
                                          .ackInvalid, exit: 8, mayHavePrinted: true)
            let details = try XCTUnwrap(error["details"] as? [String: Any])
            XCTAssertEqual(details["stopped_at"] as? Int, 2)
            XCTAssertEqual(details["completed_count"] as? Int, 1)
            XCTAssertEqual(details["failed_job_may_have_printed"] as? Bool, true)
            XCTAssertEqual(fake.opened.count, 1)
            XCTAssertEqual(fake.session.closeCount, 1)
            XCTAssertEqual(fake.session.writes.filter { $0 == P21Protocol.readiness }.count, 2)
            XCTAssertEqual(fake.session.writes.filter { $0.starts(with: JobEncoder.header) }.count, 2)
        }
    }

    func testBatchReadinessTimeoutDistinguishesFailedJobFromEarlierJob() throws {
        try withBatch { path in
            let fake = FakeTransport()
            fake.session.replies = [Response(Data([0])), Response(knownAck)]
            let error = try assertFailure(fake.cli.run(["print-batch", "--file", path, "--yes", "--ready-timeout", "1.1"]),
                                          .readinessTimeout, exit: 7, mayHavePrinted: true)
            let details = try XCTUnwrap(error["details"] as? [String: Any])
            XCTAssertEqual(details["stopped_at"] as? Int, 2)
            XCTAssertEqual(details["completed_count"] as? Int, 1)
            XCTAssertEqual(details["failed_job_may_have_printed"] as? Bool, false)
            XCTAssertEqual(fake.session.writes.filter { $0 == P21Protocol.readiness }.count, 3)
            XCTAssertEqual(fake.session.writes.filter { $0.starts(with: JobEncoder.header) }.count, 1)
            XCTAssertEqual(fake.session.closeCount, 1)
        }
    }

    private func withBatch(_ action: (String) throws -> Void) throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("jobs.ndjson")
        try Data("""
        {"text":["One"]}
        {"text":["Two"]}
        {"text":["Three"]}
        """.utf8).write(to: url)
        try action(url.path)
    }
}
