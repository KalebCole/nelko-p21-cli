import Foundation
@testable import NelkoP21Core
import XCTest

final class ReplyTests: XCTestCase {
    func testConfigDecodesShortAndExtendedPayloads() throws {
        for extra in [[], [UInt8](repeating: 8, count: 10), [3]] {
            let reply = textReply("cOnFiG ", configBytes() + extra)
            let config = try P21Reply.config(reply)
            XCTAssertEqual(config.dpi, 203)
            XCTAssertEqual(config.hardwareVersion, "0.0.3")
            XCTAssertEqual(config.firmwareVersion, "4.2.4")
            XCTAssertEqual(config.autoOffCode, 2)
            XCTAssertEqual(config.autoOffMinutes, 30)
            XCTAssertTrue(config.beep)
        }
    }

    func testConfigIgnoresCRLFInsideBinaryPayload() throws {
        let bytes = [UInt8]([0, 203, 0, 13, 10, 4, 2, 4, 0, 0])
        let config = try P21Reply.config(textReply("CONFIG ", bytes))
        XCTAssertEqual(config.hardwareVersion, "0.13.10")
        XCTAssertEqual(config.autoOffMinutes, 0)
        XCTAssertFalse(config.beep)
        let extra = [UInt8](repeating: 0, count: 8) + [13, 10]
        let extended = try P21Reply.config(textReply("CONFIG ", bytes + extra))
        XCTAssertEqual(extended.hardwareVersion, config.hardwareVersion)
    }

    func testConfigRejectsWrongPrefixLengthAndMissingCRLF() throws {
        assertError(.replyWrongPrefix) { try P21Reply.config(textReply("XCONFIG ", configBytes())) }
        assertError(.replyWrongLength) { try P21Reply.config(textReply("CONFIG ", [0, 203, 0])) }
        assertError(.replyMalformed) { try P21Reply.config(textReply("CONFIG ", configBytes(), terminator: [10])) }
        assertError(.replyMalformed) { try P21Reply.config(textReply("CONFIG ", configBytes(), terminator: [])) }
        assertError(.replyMalformed) { try P21Reply.config(textReply("CONFIG ", configBytes(beep: 2))) }
        let unknownTimer = try P21Reply.config(textReply("CONFIG ", configBytes(timer: 8)))
        XCTAssertEqual(unknownTimer.autoOffCode, 8)
        XCTAssertNil(unknownTimer.autoOffMinutes)
    }

    func testBatteryDecodesBCDAndRejectsMalformedReplies() throws {
        let charging = try P21Reply.battery(textReply("bAtTeRy ", [0x99, 1]))
        XCTAssertEqual(charging.percent, 99)
        let idle = try P21Reply.battery(textReply("BATTERY ", [0x57, 0]))
        XCTAssertEqual(idle.percent, 57)
        for invalid in [UInt8(0xab), 0xa9, 0x9b] {
            assertError(.replyInvalidBCD) { try P21Reply.battery(textReply("BATTERY ", [invalid, 0])) }
        }
        assertError(.replyWrongPrefix) { try P21Reply.battery(textReply("CONFIG  ", [0x57, 0])) }
        assertError(.replyWrongLength) { try P21Reply.battery(textReply("BATTERY ", [0x57])) }
        assertError(.replyWrongLength) { try P21Reply.battery(textReply("BATTERY ", [0x57, 0, 0])) }
        assertError(.replyMalformed) { try P21Reply.battery(textReply("BATTERY ", [0x57, 0], terminator: [13])) }
    }

    func testBatteryChargingFlagAcceptsZeroAndOneOnly() throws {
        XCTAssertFalse(try P21Reply.battery(textReply("BATTERY ", [0x99, 0])).charging)
        XCTAssertTrue(try P21Reply.battery(textReply("BATTERY ", [0x99, 1])).charging)
        for invalid in [UInt8(2), 0xff] {
            assertError(.replyMalformed) { try P21Reply.battery(textReply("BATTERY ", [0x99, invalid])) }
        }
    }

    func testStatusDecodesEveryKnownValueAndPreservesUnknown() throws {
        let values: [(UInt8, P21Status, String)] = [
            (0x00, .ready, "READY"), (0x01, .lidOpen, "LID_OPEN"), (0x02, .feeding, "FEEDING"),
            (0x03, .paperError, "PAPER_ERROR"), (0x04, .noPaper, "NO_PAPER"), (0x10, .paused, "PAUSED"),
            (0x20, .busy, "BUSY"), (0x24, .outOfPaper, "OUT_OF_PAPER"), (0x30, .lowBattery, "LOW_BATTERY"),
            (0x80, .overheated, "OVERHEATED"), (0x90, .noPower, "NO_POWER"), (0xfe, .unknown(0xfe), "unknown")
        ]
        for (raw, status, name) in values {
            let result = try P21Reply.status(Response(Data([raw])))
            XCTAssertEqual(result.status, status)
            XCTAssertEqual(result.status.name, name)
            XCTAssertEqual(result.raw, raw)
        }
        assertError(.replyWrongLength) { try P21Reply.status(Response(Data())) }
        assertError(.replyWrongLength) { try P21Reply.status(Response(Data([0, 13, 10]))) }
        assertError(.replyWrongLength) { try P21Reply.status(Response(Data([0]), truncated: true)) }
    }

    func testRollDecodesStockVectorAndAllZeroTag() throws {
        let roll = try P21Reply.roll(Response(knownAck))
        XCTAssertEqual(roll.status, .ready)
        XCTAssertEqual(roll.paperCode, "011203000301121215280F0E")
        XCTAssertEqual(roll.tagFormat, 1)
        XCTAssertEqual(roll.tradeFlag, 2)
        XCTAssertEqual(roll.color, .white)
        XCTAssertEqual(roll.batch, 3)
        XCTAssertEqual(roll.style, .gapped)
        XCTAssertNil(roll.gapMM)
        XCTAssertEqual(roll.rollOuterSize, 18)
        XCTAssertEqual(roll.rollTotalLength, 21)
        XCTAssertEqual(roll.labelWidthMM, 14)
        XCTAssertEqual(roll.labelLengthMM, 40)
        XCTAssertEqual(roll.usableLabelWidth, 15)

        let zeroBytes = [UInt8]([4, 12]) + Array(repeating: 0, count: 12) + [0x09, 0xbf]
        let unreadable = try P21Reply.roll(Response(Data(zeroBytes)))
        XCTAssertEqual(unreadable.status, .noPaper)
        XCTAssertNil(unreadable.paperCode)
        XCTAssertEqual(unreadable.fields["tag_readable"], .bool(false))
    }

    func testRollRejectsCorruptionLengthAndBadTagLength() throws {
        var damaged = knownAck
        damaged[13] ^= 1
        assertError(.replyCRCMismatch) { try P21Reply.roll(Response(damaged)) }
        assertError(.replyWrongLength) { try P21Reply.roll(Response(Data(knownAck.dropLast()))) }
        assertError(.replyWrongLength) { try P21Reply.roll(Response(knownAck + Data([0]))) }
        assertError(.replyWrongLength) { try P21Reply.roll(Response(knownAck, truncated: true)) }
        assertError(.replyMalformed) { try P21Reply.roll(rollReply([1: 11], crc: 0xaa08)) }
    }

    func testRollDecodesEveryColorAndStyleCodeAndFormatTwoNibble() throws {
        let colors: [(UInt8, UInt16, String)] = [
            (2, 0x2852, "transparent"), (3, 0xed03, "white"), (4, 0x37b2, "pink"),
            (5, 0xf2e3, "blue"), (6, 0xfd13, "yellow"), (0, 0xe2f3, "unknown"), (7, 0x3842, "unknown")
        ]
        for (raw, crc, name) in colors {
            XCTAssertEqual(try P21Reply.roll(rollReply([4: raw], crc: crc)).colorName, name)
        }
        let styles: [(UInt8, UInt16, String)] = [
            (0, 0x2d13, "continuous"), (1, 0xed03, "gapped"), (2, 0xed30, "black-mark"),
            (3, 0x2d20, "unknown"), (0x21, 0x2f22, "unknown")
        ]
        for (raw, crc, name) in styles {
            XCTAssertEqual(try P21Reply.roll(rollReply([7: raw], crc: crc)).styleName, name)
        }
        let format2 = try P21Reply.roll(rollReply([3: 0x23, 7: 0xa2, 8: 5], crc: 0x3c68))
        XCTAssertEqual(format2.tagFormat, 2)
        XCTAssertEqual(format2.tradeFlag, 3)
        XCTAssertEqual(format2.style, .blackMark)
        XCTAssertEqual(format2.gapMM, 5)
        XCTAssertNil(try P21Reply.roll(rollReply([3: 0x20, 8: 0], crc: 0x27f4)).gapMM)
    }

    func testEncodesQueriesAndBinarySettingsExactly() {
        XCTAssertEqual(P21Protocol.statusQuery, Data([0x1b, 0x21, 0x3f]))
        XCTAssertEqual(P21Protocol.rollQuery, Data([0x1b, 0x21, 0x6f]))
        XCTAssertEqual(P21Protocol.configQuery, Data("CONFIG?\r\n".utf8))
        XCTAssertEqual(P21Protocol.battery, Data("BATTERY?\r\n".utf8))
        let timers: [(AutoOffTimer, UInt8)] = [(.never, 0), (.fifteen, 1), (.thirty, 2), (.sixty, 3)]
        for (timer, value) in timers {
            XCTAssertEqual(P21Settings(timer: timer).writes, [Data([84, 73, 77, 69, 82, 32, value, 13, 10])])
        }
        XCTAssertEqual(P21Settings(beep: true).writes, [Data([66, 69, 69, 80, 32, 1, 13, 10])])
        XCTAssertEqual(P21Settings(beep: false).writes, [Data([66, 69, 69, 80, 32, 0, 13, 10])])
    }

    private func assertError<T>(_ code: ErrorCode, file: StaticString = #filePath, line: UInt = #line,
                                _ parse: () throws -> T) {
        XCTAssertThrowsError(try parse(), file: file, line: line) { error in
            XCTAssertEqual((error as? OperationFailure)?.code, code, file: file, line: line)
        }
    }

    private func rollReply(_ updates: [Int: UInt8], crc: UInt16) -> Response {
        var reply = knownAck
        for (offset, byte) in updates { reply[offset] = byte }
        reply[14] = UInt8(crc >> 8)
        reply[15] = UInt8(truncatingIfNeeded: crc)
        return Response(reply)
    }
}
