import Foundation

enum AutoOffTimer: UInt8, CaseIterable {
    case never = 0, fifteen, thirty, sixty

    var minutes: Int {
        switch self {
        case .never: return 0
        case .fifteen: return 15
        case .thirty: return 30
        case .sixty: return 60
        }
    }
}

struct P21Settings {
    var timer: AutoOffTimer?
    var beep: Bool?

    var writes: [Data] {
        var commands: [Data] = []
        if let timer { commands.append(Data("TIMER ".utf8) + Data([timer.rawValue, 13, 10])) }
        if let beep { commands.append(Data("BEEP ".utf8) + Data([beep ? 1 : 0, 13, 10])) }
        return commands
    }
}

enum P21Status: Equatable {
    case ready, lidOpen, feeding, paperError, noPaper, paused, busy, outOfPaper, lowBattery, overheated, noPower
    case unknown(UInt8)

    init(raw: UInt8) {
        switch raw {
        case 0x00: self = .ready
        case 0x01: self = .lidOpen
        case 0x02: self = .feeding
        case 0x03: self = .paperError
        case 0x04: self = .noPaper
        case 0x10: self = .paused
        case 0x20: self = .busy
        case 0x24: self = .outOfPaper
        case 0x30: self = .lowBattery
        case 0x80: self = .overheated
        case 0x90: self = .noPower
        default: self = .unknown(raw)
        }
    }

    var name: String {
        switch self {
        case .ready: return "READY"
        case .lidOpen: return "LID_OPEN"
        case .feeding: return "FEEDING"
        case .paperError: return "PAPER_ERROR"
        case .noPaper: return "NO_PAPER"
        case .paused: return "PAUSED"
        case .busy: return "BUSY"
        case .outOfPaper: return "OUT_OF_PAPER"
        case .lowBattery: return "LOW_BATTERY"
        case .overheated: return "OVERHEATED"
        case .noPower: return "NO_POWER"
        case .unknown: return "unknown"
        }
    }
}

struct P21Config {
    let dpi: Int
    let hardwareVersion: String
    let firmwareVersion: String
    let autoOffCode: UInt8
    let beep: Bool

    var autoOffMinutes: Int? { AutoOffTimer(rawValue: autoOffCode)?.minutes }

    var fields: [String: JSONValue] {
        [
            "dpi": .integer(dpi), "hardware_version": .string(hardwareVersion), "firmware_version": .string(firmwareVersion),
            "auto_off_minutes": autoOffMinutes.map(JSONValue.integer) ?? .null,
            "auto_off_code": .integer(Int(autoOffCode)), "beep": .bool(beep)
        ]
    }
}

struct P21Battery {
    let percent: Int
    let charging: Bool

    var fields: [String: JSONValue] {
        ["percent": .integer(percent), "charging": .bool(charging), "percent_reliable": .bool(!charging)]
    }
}

struct P21Roll {
    enum Color: UInt8 {
        case transparent = 2, white, pink, blue, yellow
    }

    enum Style: UInt8 {
        case continuous = 0, gapped, blackMark
    }

    let status: P21Status
    let paperCode: String?
    let tagFormat: Int
    let tradeFlag: Int
    let color: Color?
    let batch: Int
    let style: Style?
    let gapMM: Int?
    let rollOuterSize: Int
    let rollTotalLength: Int
    let labelLengthMM: Int
    let usableLabelWidth: Int
    let labelWidthMM: Int

    var colorName: String { color.map { String(describing: $0) } ?? "unknown" }
    var styleName: String {
        switch style {
        case .continuous: return "continuous"
        case .gapped: return "gapped"
        case .blackMark: return "black-mark"
        case nil: return "unknown"
        }
    }

    var fields: [String: JSONValue] {
        [
            "paper_code": paperCode.map(JSONValue.string) ?? .null, "tag_readable": .bool(paperCode != nil),
            "tag_format": .integer(tagFormat), "trade_flag": .integer(tradeFlag), "color": .string(colorName),
            "batch": .integer(batch), "style": .string(styleName), "gap_mm": gapMM.map(JSONValue.integer) ?? .null,
            "roll_outer_size": .integer(rollOuterSize), "roll_total_length": .integer(rollTotalLength),
            "label_length_mm": .integer(labelLengthMM), "usable_label_width": .integer(usableLabelWidth),
            "label_width_mm": .integer(labelWidthMM), "crc_ok": .bool(true)
        ]
    }
}

enum P21Reply {
    static func status(_ reply: Response) throws -> (status: P21Status, raw: UInt8) {
        try requireLength(reply, count: 1, command: "status")
        let raw = reply.bytes[reply.bytes.startIndex]
        return (P21Status(raw: raw), raw)
    }

    static func config(_ reply: Response) throws -> P21Config {
        let bytes = try payload(reply, prefix: "CONFIG ", minimum: 10, allowsExtra: true)
        func version(_ range: Range<Int>) -> String { bytes[range].map(String.init).joined(separator: ".") }
        guard bytes[9] <= 1 else {
            throw OperationFailure(.replyMalformed, "CONFIG returned an invalid beep flag.")
        }
        return P21Config(dpi: bigEndian(bytes[0], bytes[1]), hardwareVersion: version(2..<5),
                         firmwareVersion: version(5..<8), autoOffCode: bytes[8], beep: bytes[9] == 1)
    }

    static func batteryBytes(_ reply: Response) throws -> [UInt8] {
        try payload(reply, prefix: "BATTERY ", minimum: 2)
    }

    static func battery(_ reply: Response) throws -> P21Battery {
        let bytes = try batteryBytes(reply)
        let high = Int(bytes[0] >> 4), low = Int(bytes[0] & 0x0f)
        guard high <= 9, low <= 9 else {
            throw OperationFailure(.replyInvalidBCD, "BATTERY returned a charge level outside the BCD range.")
        }
        guard bytes[1] <= 1 else {
            throw OperationFailure(.replyMalformed, "BATTERY returned an invalid charging flag.")
        }
        return P21Battery(percent: high * 10 + low, charging: bytes[1] == 1)
    }

    static func roll(_ reply: Response) throws -> P21Roll {
        try requireLength(reply, count: 16, command: "roll")
        let bytes = Array(reply.bytes)
        guard crc16(bytes.prefix(14)) == bigEndian(bytes[14], bytes[15]) else {
            throw OperationFailure(.replyCRCMismatch, "Roll reply did not pass the CRC check.", retryable: true)
        }
        guard bytes[1] == 12 else {
            throw OperationFailure(.replyMalformed, "Roll reply did not declare a 12-byte tag.")
        }
        let tag = bytes[2..<14]
        let format = Int(bytes[3] >> 4)
        return P21Roll(status: P21Status(raw: bytes[0]),
                       paperCode: tag.allSatisfy { $0 == 0 } ? nil : Data(tag).hex.uppercased(),
                       tagFormat: format, tradeFlag: Int(bytes[3] & 0x0f),
                       color: P21Roll.Color(rawValue: bytes[4]), batch: bigEndian(bytes[5], bytes[6]),
                       style: P21Roll.Style(rawValue: format >= 2 ? bytes[7] & 0x0f : bytes[7]),
                       gapMM: format >= 2 && bytes[8] != 0 ? Int(bytes[8]) : nil,
                       rollOuterSize: Int(bytes[9]), rollTotalLength: Int(bytes[10]),
                       labelLengthMM: Int(bytes[11]), usableLabelWidth: Int(bytes[12]), labelWidthMM: Int(bytes[13]))
    }

    private static func payload(_ reply: Response, prefix: String, minimum: Int, allowsExtra: Bool = false) throws -> [UInt8] {
        let expectedPrefix = Array(prefix.utf8)
        let bytes = Array(reply.bytes)
        let minimumReply = expectedPrefix.count + minimum + 2
        guard !reply.truncated, bytes.count >= expectedPrefix.count else {
            throw lengthFailure(reply, command: prefix.trimmingCharacters(in: .whitespaces),
                                expected: minimumReply, atLeast: allowsExtra)
        }
        let foldedPrefix = bytes.prefix(expectedPrefix.count).map { (97...122).contains($0) ? $0 - 32 : $0 }
        guard foldedPrefix == expectedPrefix else {
            throw OperationFailure(.replyWrongPrefix, "Expected a reply starting with \(prefix.trimmingCharacters(in: .whitespaces)).")
        }
        let command = prefix.trimmingCharacters(in: .whitespaces)
        let terminated = bytes.suffix(2).elementsEqual([13, 10])
        guard bytes.count >= minimumReply - 2, !terminated || bytes.count >= minimumReply,
              allowsExtra || bytes.count <= minimumReply else {
            throw lengthFailure(reply, command: command, expected: minimumReply, atLeast: allowsExtra)
        }
        // Only inspect CRLF at the end; the binary payload can include the same bytes.
        guard terminated else {
            throw OperationFailure(.replyMalformed, "\(command) reply did not end with CRLF.", retryable: true)
        }
        return Array(bytes.dropFirst(expectedPrefix.count).dropLast(2))
    }

    private static func requireLength(_ reply: Response, count: Int, command: String) throws {
        guard !reply.truncated, reply.bytes.count == count else {
            throw lengthFailure(reply, command: command, expected: count)
        }
    }

    private static func lengthFailure(_ reply: Response, command: String, expected: Int,
                                      atLeast: Bool = false) -> OperationFailure {
        OperationFailure(.replyWrongLength, "Expected \(atLeast ? "at least " : "")\(expected) bytes in the \(command) reply.",
                         retryable: true, details: [
                            "expected_bytes": .integer(expected), "expected_is_minimum": .bool(atLeast),
                            "received_bytes": .integer(reply.bytes.count), "truncated": .bool(reply.truncated)
                         ])
    }

    private static func bigEndian(_ high: UInt8, _ low: UInt8) -> Int { Int(high) << 8 | Int(low) }

    private static func crc16(_ bytes: ArraySlice<UInt8>) -> Int {
        var crc = 0xffff
        for byte in bytes {
            crc ^= Int(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xa001 : 0)
            }
        }
        return crc
    }
}
