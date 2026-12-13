import Foundation
@testable import NelkoP21Core
import XCTest

final class QueryCLITests: XCTestCase {
    func testConfigDryRunReportsExactCommandsAndNeverDiscoversOrOpens() throws {
        let fake = FakeTransport()
        let cases = [
            (["--timeout", "15"], ["54494d455220010d0a"]),
            (["--beep", "off"], ["4245455020000d0a"]),
            (["--beep", "on", "--timeout", "60"], ["54494d455220030d0a", "4245455020010d0a"]),
            ([], [])
        ]
        for (flags, writes) in cases {
            let reply = fake.cli.run(["--json", "config", "--dry-run"] + flags)
            let root = try jsonObject(reply)
            XCTAssertEqual(reply.exitCode, 0)
            XCTAssertEqual(root["dry_run"] as? Bool, true)
            let plan = try XCTUnwrap(root["result"] as? [String: Any])
            XCTAssertEqual(plan["state"] as? String, "planned")
            XCTAssertEqual(plan["commands_hex"] as? [String], writes + ["434f4e4649473f0d0a"])
        }
        XCTAssertEqual(fake.pairingReads, 0)
        XCTAssertTrue(fake.opened.isEmpty)
        XCTAssertTrue(fake.session.writes.isEmpty)
    }

    func testQueryConfirmationAndSettingsValidationStayOffline() throws {
        let fake = FakeTransport()
        for args in [["battery"], ["config"], ["config", "--timeout", "0"], ["config", "--beep", "on"]] {
            _ = try assertFailure(fake.cli.run(args), .confirmationRequired, exit: 4, mayHavePrinted: false)
        }
        for args in [["--timeout", "16"], ["--timeout", "-1"], ["--beep", "true"], ["--beep", "1"], ["--timeout"]] {
            _ = try assertFailure(fake.cli.run(["config", "--dry-run"] + args), .invalidRequest, exit: 2, mayHavePrinted: false)
        }
        XCTAssertEqual(fake.pairingReads, 0)
        XCTAssertTrue(fake.opened.isEmpty)
    }

    func testStatusJSONReportsDecodedRollAndPlainUsesReadableRows() throws {
        let fake = FakeTransport()
        let replies = [Response(Data([0xfe])), Response(knownAck), textReply("BATTERY ", [0x57, 0])]
        fake.session.replies = replies + replies
        let result = try fields(fake.cli.run(["status", "--yes", "--json"]))
        XCTAssertEqual(result["ready"] as? Bool, false)
        XCTAssertEqual(result["readiness_hex"] as? String, "fe")
        XCTAssertEqual(result["readiness_truncated"] as? Bool, false)
        XCTAssertEqual(result["mtu"] as? Int, 666)
        let device = try XCTUnwrap(result["device"] as? [String: String])
        XCTAssertEqual(device["id"], defaultDevice.id)
        let status = try XCTUnwrap(result["status"] as? [String: Any])
        XCTAssertEqual(status["name"] as? String, "unknown")
        XCTAssertEqual(status["raw"] as? Int, 0xfe)
        let roll = try XCTUnwrap(result["roll"] as? NSDictionary)
        XCTAssertEqual(roll, [
            "paper_code": "011203000301121215280F0E", "tag_format": 1, "trade_flag": 2, "color": "white", "batch": 3,
            "style": "gapped", "label_width_mm": 14, "label_length_mm": 40, "usable_label_width": 15,
            "gap_mm": NSNull(), "roll_outer_size": 18, "roll_total_length": 21, "tag_readable": true, "crc_ok": true
        ] as NSDictionary)
        let plain = fake.cli.run(["status", "--yes", "--plain", "--color", "always"])
        XCTAssertEqual(plain.exitCode, 0)
        XCTAssertTrue(plain.stdout.contains("status.name\tunknown\n"))
        XCTAssertTrue(plain.stdout.contains("roll.label_length_mm\t40\n"))
        XCTAssertTrue(plain.stdout.contains("battery\t{"))
        XCTAssertFalse(plain.stdout.contains("\u{1b}"))
    }

    func testBatteryJSONMarksChargingPercentAsUnreliable() throws {
        let fake = FakeTransport()
        fake.session.replies = [textReply("BATTERY ", [0x99, 1]), textReply("BATTERY ", [0x57, 0])]
        for (percent, charging) in [(99, true), (57, false)] {
            let result = try fields(fake.cli.run(["battery", "--yes", "--json"]))
            XCTAssertEqual(Set(result.keys), ["percent", "charging", "percent_reliable"])
            XCTAssertEqual(result["percent"] as? Int, percent)
            XCTAssertEqual(result["charging"] as? Bool, charging)
            XCTAssertEqual(result["percent_reliable"] as? Bool, !charging)
        }
        XCTAssertEqual(fake.session.writes, Array(repeating: Data("BATTERY?\r\n".utf8), count: 2))
        XCTAssertEqual(fake.session.closeCount, 2)
    }

    func testBatteryJSONRejectsInvalidChargingFlagWithoutReportingPercent() throws {
        let fake = FakeTransport()
        fake.session.replies = [textReply("BATTERY ", [0x57, 2])]
        let reply = fake.cli.run(["battery", "--yes", "--json"])
        let error = try assertFailure(reply, .replyMalformed, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(error["retryable"] as? Bool, false)
        XCTAssertNil(try jsonObject(reply)["result"])
        XCTAssertEqual(fake.session.closeCount, 1)
    }

    func testConfigJSONAndSettingsRoundTripOnOneSession() throws {
        let fake = FakeTransport()
        fake.session.replies = [textReply("CONFIG ", configBytes(timer: 1, beep: 0))]
        let result = try fields(fake.cli.run(["config", "--beep", "off", "--timeout", "15", "--yes"]))
        XCTAssertEqual(result as NSDictionary, [
            "dpi": 203, "hardware_version": "0.0.3", "firmware_version": "4.2.4",
            "auto_off_minutes": 15, "auto_off_code": 1, "beep": false
        ] as NSDictionary)
        XCTAssertEqual(fake.session.writes, [
            Data("TIMER ".utf8) + Data([1, 13, 10]), Data("BEEP ".utf8) + Data([0, 13, 10]), Data("CONFIG?\r\n".utf8)
        ])
        XCTAssertEqual(fake.opened, [defaultDevice.id])
        XCTAssertEqual(fake.session.writesBeforeReads, [3])
        XCTAssertEqual(fake.session.closeCount, 1)

        fake.session.replies = [textReply("CONFIG ", configBytes())]
        let query = try fields(fake.cli.run(["config", "--yes"]))
        XCTAssertEqual(query["auto_off_minutes"] as? Int, 30)
        XCTAssertEqual(query["beep"] as? Bool, true)
        XCTAssertEqual(fake.session.writes.count, 4)
        XCTAssertEqual(fake.session.writes.last, Data("CONFIG?\r\n".utf8))
    }

    func testMalformedQueryRepliesHaveStructuredErrors() throws {
        var damaged = knownAck
        damaged[15] ^= 1
        let cases: [(String, [Response], ErrorCode, Int, Bool)] = [
            ("battery", [textReply("BATTERY ", [0xab, 1])], .replyInvalidBCD, 1, false),
            ("battery", [textReply("BATTERY ", [0x57])], .replyWrongLength, 1, true),
            ("config", [textReply("CONFIG ", configBytes(), terminator: [])], .replyMalformed, 1, true),
            ("config", [textReply("UNKNOWN", configBytes())], .replyWrongPrefix, 1, false),
            ("status", [Response(Data([0, 0]))], .replyWrongLength, 1, true),
            ("status", [Response(Data([0])), Response(damaged)], .replyCRCMismatch, 2, true)
        ]
        for (command, replies, code, writes, retryable) in cases {
            let fake = FakeTransport()
            fake.session.replies = replies
            let error = try assertFailure(fake.cli.run([command, "--yes"]), code, exit: 6, mayHavePrinted: false)
            XCTAssertEqual(error["retryable"] as? Bool, retryable)
            XCTAssertEqual(fake.session.writes.count, writes)
            XCTAssertEqual(fake.session.closeCount, 1)
        }
    }

    func testUnconfirmedOrFailedSettingsAreNotRetried() throws {
        let changed = FakeTransport()
        changed.session.replies = [textReply("CONFIG ", configBytes(timer: 2, beep: 0))]
        let args = ["config", "--timeout", "30", "--beep", "on", "--yes"]
        let mismatch = try assertSettingsFailure(changed.cli.run(args), .configVerificationFailed)
        XCTAssertEqual((mismatch["config"] as? [String: Any])?["beep"] as? Bool, false)
        XCTAssertEqual(changed.session.writes.count, 3)

        let noReply = FakeTransport()
        _ = try assertSettingsFailure(noReply.cli.run(args), .replyWrongLength)
        XCTAssertEqual(noReply.session.writes.count, 3)

        let writeFailed = FakeTransport()
        writeFailed.session.failWriteNumber = 2
        _ = try assertSettingsFailure(writeFailed.cli.run(args), .transportWriteFailed)
        XCTAssertEqual(writeFailed.session.writes.count, 2)
        XCTAssertTrue(writeFailed.session.deadlines.isEmpty)
        XCTAssertEqual(writeFailed.session.closeCount, 1)
    }

    private func fields(_ reply: CLIReply) throws -> [String: Any] {
        XCTAssertEqual(reply.exitCode, 0)
        return try XCTUnwrap(try jsonObject(reply)["result"] as? [String: Any])
    }

    private func assertSettingsFailure(_ reply: CLIReply, _ code: ErrorCode) throws -> [String: Any] {
        let error = try assertFailure(reply, code, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(error["retryable"] as? Bool, false)
        let details = try XCTUnwrap(error["details"] as? [String: Any])
        XCTAssertEqual(details["settings_may_have_changed"] as? Bool, true)
        return details
    }
}
