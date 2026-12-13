import CryptoKit
import Foundation

public indirect enum JSONValue: Encodable, Equatable {
    case object([String: JSONValue]), array([JSONValue]), string(String)
    case integer(Int), number(Double), bool(Bool), null

    public func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .object(let value): try box.encode(value)
        case .array(let value): try box.encode(value)
        case .string(let value): try box.encode(Privacy.redact(value))
        case .integer(let value): try box.encode(value)
        case .number(let value): try box.encode(value)
        case .bool(let value): try box.encode(value)
        case .null: try box.encodeNil()
        }
    }
}

public enum Privacy {
    private static let address = try! NSRegularExpression(
        pattern: "(?i)[0-9a-f]{2}(?:[:-][0-9a-f]{2}){5}|(?<![0-9a-f])[0-9a-f]{12}(?![0-9a-f])"
    )

    public static func redact(_ value: String) -> String {
        address.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value),
                                         withTemplate: "[redacted]")
    }

    static func terminalSafe(_ value: String) -> String {
        String(redact(value).unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : Character(String(scalar))
        })
    }

    static func normalizedAddress(_ value: String) -> String? {
        let compact = value.lowercased().filter { $0 != ":" && $0 != "-" }
        guard compact.utf8.count == 12, compact.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return compact
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    var sha256: String { Data(SHA256.hash(data: self)).hex }
}

public enum ExitClass: Int, CaseIterable {
    case ok = 0, input = 2, unsupported, policy, output, transport, readiness, ambiguous, internalError

    public var status: Int32 { Int32(rawValue) }

    var description: String {
        switch self {
        case .ok: return "Success"
        case .input: return "Invalid invocation or input"
        case .unsupported: return "Unsupported platform or device"
        case .policy: return "Confirmation or policy refusal"
        case .output: return "Local rendering, encoding, or output failure"
        case .transport: return "Transport, session, or query protocol failure before any current job write"
        case .readiness: return "Readiness gate failed before the current job write"
        case .ambiguous: return "Acknowledgement failure or an uncertain job write"
        case .internalError: return "Internal error"
        }
    }
}

public enum ErrorCode: String, CaseIterable {
    case invalidRequest = "invalid_request", unsupportedTarget = "unsupported_target"
    case deviceNotFound = "device_not_found", deviceAmbiguous = "device_ambiguous"
    case confirmationRequired = "confirmation_required", outputConflict = "output_conflict"
    case renderFailed = "render_failed", encodeFailed = "encode_failed", pngInvalid = "png_invalid"
    case transportBusy = "transport_busy", transportOpenFailed = "transport_open_failed"
    case transportWriteFailed = "transport_write_failed", notReady = "not_ready"
    case readinessTimeout = "readiness_timeout", ackTimeout = "ack_timeout", ackInvalid = "ack_invalid"
    case replyTimeout = "reply_timeout"
    case replyMalformed = "reply_malformed", replyWrongPrefix = "reply_wrong_prefix", replyWrongLength = "reply_wrong_length"
    case replyCRCMismatch = "reply_crc_mismatch", replyInvalidBCD = "reply_invalid_bcd"
    case configVerificationFailed = "config_verification_failed"
    case internalError = "internal"

    public var exitClass: ExitClass {
        switch self {
        case .invalidRequest, .pngInvalid: return .input
        case .unsupportedTarget: return .unsupported
        case .confirmationRequired: return .policy
        case .outputConflict, .renderFailed, .encodeFailed: return .output
        case .deviceNotFound, .deviceAmbiguous, .transportBusy, .transportOpenFailed, .transportWriteFailed,
             .replyTimeout, .replyMalformed, .replyWrongPrefix, .replyWrongLength, .replyCRCMismatch, .replyInvalidBCD,
             .configVerificationFailed:
            return .transport
        case .notReady, .readinessTimeout: return .readiness
        case .ackTimeout, .ackInvalid: return .ambiguous
        case .internalError: return .internalError
        }
    }

    public var hint: String {
        switch self {
        case .invalidRequest: return "Run the command with --help and check the input."
        case .unsupportedTarget: return "Use a supported platform and select a device named P21 or Nelko."
        case .deviceNotFound: return "Check that the printer appears in your system Bluetooth settings, then run devices and check --device."
        case .deviceAmbiguous: return "Run devices and use --device with one opaque id."
        case .confirmationRequired: return "Review the request with --dry-run, then pass --yes to run it."
        case .outputConflict: return "Choose a new output file in a writable directory."
        case .renderFailed: return "Use fewer or shorter lines, or supply a PNG that fits."
        case .encodeFailed: return "Check the output directory and available disk space, then try encode offline."
        case .pngInvalid: return "Use a readable, static PNG up to 284 by 96 pixels and 1 MiB."
        case .transportBusy: return "Wait for the Bluetooth transport to become available, then check the printer before trying again."
        case .transportOpenFailed: return "Check power, pairing, Bluetooth permission, and range."
        case .transportWriteFailed: return "Check the printer and link. Inspect for possible output before resubmitting."
        case .notReady: return "Check the printer and supplies, then run status --yes."
        case .readinessTimeout: return "Check power and range, let the printer finish, then run status --yes."
        case .ackTimeout, .ackInvalid: return "Inspect the printer for possible output before resubmitting."
        case .replyTimeout: return "Check power and range, or increase --ack-timeout. If settings may have changed, read config before writing again."
        case .replyMalformed, .replyWrongPrefix, .replyWrongLength, .replyCRCMismatch, .replyInvalidBCD:
            return "Check the printer model and link. For a settings update, read config before attempting another write."
        case .configVerificationFailed: return "Read config --yes to check the current settings before attempting another write."
        case .internalError: return "Report the command and sanitized error to the project."
        }
    }
}

public struct OperationFailure: Error {
    public let code: ErrorCode
    public let message: String
    public var details: [String: JSONValue]
    public var retryable: Bool
    public var jobMayHavePrinted: Bool
    public let exitClass: ExitClass

    public init(_ code: ErrorCode, _ message: String, retryable: Bool = false,
                jobMayHavePrinted: Bool = false, details: [String: JSONValue] = [:]) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.jobMayHavePrinted = jobMayHavePrinted
        self.exitClass = code == .transportWriteFailed && jobMayHavePrinted ? .ambiguous : code.exitClass
        self.details = details
    }

    var json: JSONValue {
        var fields: [String: JSONValue] = [
            "code": .string(code.rawValue), "message": .string(message), "hint": .string(code.hint),
            "retryable": .bool(retryable && !jobMayHavePrinted),
            "job_may_have_printed": .bool(jobMayHavePrinted)
        ]
        if !details.isEmpty { fields["details"] = .object(details) }
        return .object(fields)
    }
}
