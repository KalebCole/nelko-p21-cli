import Foundation

public struct Device {
    public let name: String
    public let id: String
    private let originalName: String
    private let normalizedAddress: String

    public init?(name: String, address: String) {
        guard let normalized = Privacy.normalizedAddress(address) else { return nil }
        originalName = name
        self.name = Privacy.terminalSafe(name.replacingOccurrences(of: normalized, with: "[redacted]",
                                                                 options: .caseInsensitive))
        normalizedAddress = normalized
        id = String(Data(normalized.utf8).sha256.prefix(8))
    }

    var isP21: Bool {
        let name = name.lowercased()
        return name.hasPrefix("p21") || name.contains("nelko")
    }

    func matches(_ selector: String) -> Bool {
        originalName.caseInsensitiveCompare(selector) == .orderedSame ||
            id.caseInsensitiveCompare(selector) == .orderedSame ||
            normalizedAddress == Privacy.normalizedAddress(selector)
    }

    var fields: [String: JSONValue] { ["name": .string(name), "id": .string(id)] }
}

public enum TransportFailure: Error {
    // Adapters translate a transient native open failure to .busy.
    case busy, open, write
}

public struct ResponseWindow {
    /// Monotonic deadline on the ProcessInfo.systemUptime clock.
    public let deadline: TimeInterval
    public let trailingGrace: TimeInterval
    public let byteLimit: Int
}

public struct Response {
    public let bytes: Data
    public let truncated: Bool

    public init(_ bytes: Data, truncated: Bool = false) {
        self.bytes = bytes
        self.truncated = truncated
    }
}

public protocol Session: AnyObject {
    /// Maximum bytes accepted by one write, or zero when the session is unavailable.
    var mtu: Int { get }
    func write(_ data: Data) throws
    func readResponse(deadline: ResponseWindow) -> Response
    func close()
}

public protocol Transport: AnyObject {
    /// Whether this backend is available; does not open a connection.
    var isAvailable: Bool { get }
    func pairedDevices() -> [Device]
    /// Reports a temporary backend condition that must clear before attempting an open.
    /// This check does not connect to the target.
    func isOpenBlocked(_ target: Device) -> Bool
    func open(_ target: Device) throws -> any Session
}

public extension Transport {
    func isOpenBlocked(_ target: Device) -> Bool { false }
}

struct ProtocolTiming {
    var readinessTimeout: TimeInterval = 15
    var ackTimeout: TimeInterval = 3
    var openTimeout: TimeInterval = 5
    static let readinessProbeTimeout: TimeInterval = 0.75
    static let pollInterval: TimeInterval = 0.25
    static let grace: TimeInterval = 0.3
}

struct ProtocolClock {
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
}

enum Discovery {
    static func candidates(_ transport: any Transport) -> [Device] {
        ordered(transport.pairedDevices().filter(\.isP21))
    }

    static func resolve(_ transport: any Transport, selector: String?) throws -> Device {
        let all = transport.pairedDevices()
        let matches: [Device]
        if let selector {
            let named = all.filter { $0.matches(selector) }
            matches = named.filter(\.isP21)
            if matches.isEmpty, !named.isEmpty {
                throw OperationFailure(.unsupportedTarget, "The selected paired device is not named P21 or Nelko.")
            }
        } else {
            matches = all.filter(\.isP21)
        }
        guard !matches.isEmpty else {
            throw OperationFailure(.deviceNotFound, "No matching paired P21 was found.", retryable: true)
        }
        guard matches.count == 1, all.filter({ $0.id == matches[0].id }).count == 1 else {
            throw OperationFailure(.deviceAmbiguous, "More than one paired device matches the selection.",
                                   details: ["candidates": .array(ordered(matches).map { .object($0.fields) })])
        }
        return matches[0]
    }

    private static func ordered(_ devices: [Device]) -> [Device] {
        devices.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }
}

struct P21Protocol {
    // Keep the readiness framing verified for the print path.
    static let readiness = Data([0x1b, 0x21, 0x3f, 0x0d, 0x0a])
    static let statusQuery = Data([0x1b, 0x21, 0x3f])
    static let rollQuery = Data([0x1b, 0x21, 0x6f])
    static let battery = Data("BATTERY?\r\n".utf8)
    static let configQuery = Data("CONFIG?\r\n".utf8)
    static let responseByteLimit = 256

    let transport: any Transport
    let timing: ProtocolTiming
    let clock: ProtocolClock

    func open(_ target: Device) throws -> any Session {
        let deadline = clock.now() + timing.openTimeout
        for attempt in 1...3 {
            while transport.isOpenBlocked(target) {
                let remaining = deadline - clock.now()
                guard remaining > 0 else {
                    throw OperationFailure(.transportBusy, "The Bluetooth transport did not become available in time.", retryable: true)
                }
                clock.pause(min(ProtocolTiming.pollInterval, remaining))
            }
            guard clock.now() < deadline else {
                throw OperationFailure(.transportBusy, "The Bluetooth open retry window expired.", retryable: true)
            }

            do {
                let session = try transport.open(target)
                guard session.mtu > 0 else {
                    session.close()
                    throw TransportFailure.open
                }
                return session
            } catch TransportFailure.busy {
                let remaining = deadline - clock.now()
                guard attempt < 3, remaining > 0 else {
                    throw OperationFailure(.transportBusy, "The Bluetooth transport is busy.", retryable: true)
                }
                clock.pause(min(ProtocolTiming.pollInterval, remaining))
            } catch {
                throw OperationFailure(.transportOpenFailed, "Could not open a Bluetooth session.", retryable: true)
            }
        }
        throw OperationFailure(.internalError, "Open loop exited unexpectedly.")
    }

    func status(_ session: any Session) throws -> (fields: [String: JSONValue], warnings: [String], summary: String) {
        let ready = try query(Self.statusQuery, session: session)
        let status = try P21Reply.status(ready)
        let roll = try P21Reply.roll(query(Self.rollQuery, session: session))
        // Keep this optional diagnostic last so a slow battery reply cannot interfere with the roll reply.
        let battery = try query(Self.battery, session: session, requiresReply: false)
        var warnings: [String] = []
        if status.status != .ready { warnings.append("Printer status is \(status.status.name).") }
        if status.status != roll.status { warnings.append("Printer status changed between the status and roll queries.") }
        if battery.bytes.isEmpty { warnings.append("The battery query returned no bytes.") }
        let payload = battery.bytes
        let legacyBattery = try? P21Reply.batteryBytes(battery)
        let value = legacyBattery.map { Int($0[0]) }
        let second = legacyBattery.map { Int($0[1]) }
        let summary: String
        if let value, let second {
            summary = "Battery reply: \(payload.hex) (\(value), \(second); units undecoded)."
        } else if payload.isEmpty {
            summary = "No battery reply."
        } else {
            warnings.append("The battery reply did not match the observed framing.")
            summary = "Unparsed battery reply: \(Privacy.redact(payload.hex))\(battery.truncated ? " (truncated)" : "")."
        }
        let rollSummary = roll.paperCode == nil ? "No readable roll tag." :
            "Roll: \(roll.colorName), \(roll.styleName), \(roll.labelWidthMM) x \(roll.labelLengthMM) mm."
        return ([
            "ready": .bool(status.status == .ready), "readiness_hex": .string(ready.bytes.hex),
            "readiness_truncated": .bool(ready.truncated),
            "status": .object(["name": .string(status.status.name), "raw": .integer(Int(status.raw))]),
            "roll": .object(roll.fields),
            "battery": .object([
                "reply_hex": .string(payload.hex), "reply_bytes": .integer(payload.count),
                "reply_truncated": .bool(battery.truncated),
                "value": value.map(JSONValue.integer) ?? .null,
                "second_byte": second.map(JSONValue.integer) ?? .null,
                "units": .string("undecoded")
            ])
        ], warnings, "\(status.status.name) (0x\(ready.bytes.hex)).\n\(rollSummary)\n\(summary)")
    }

    func battery(_ session: any Session) throws -> P21Battery {
        try P21Reply.battery(query(Self.battery, session: session))
    }

    func config(_ settings: P21Settings, session: any Session) throws -> P21Config {
        let commands = settings.writes
        do {
            for command in commands { try write(command, session: session, isJob: false) }
            let result = try P21Reply.config(query(Self.configQuery, session: session))
            if let timer = settings.timer, result.autoOffCode != timer.rawValue {
                throw OperationFailure(.configVerificationFailed, "CONFIG read-back did not confirm the auto-off timer.",
                                       details: ["config": .object(result.fields)])
            }
            if let beep = settings.beep, result.beep != beep {
                throw OperationFailure(.configVerificationFailed, "CONFIG read-back did not confirm the beep setting.",
                                       details: ["config": .object(result.fields)])
            }
            return result
        } catch var failure as OperationFailure {
            if !commands.isEmpty {
                failure.retryable = false
                failure.details["settings_may_have_changed"] = .bool(true)
            }
            throw failure
        }
    }

    func submit(_ job: PreparedJob, session: any Session, poll: Bool) throws -> [String: JSONValue] {
        try waitUntilReady(session, poll: poll)
        try write(job.data, session: session, isJob: true)
        let ack = response(session, deadline: clock.now() + timing.ackTimeout)
        guard !ack.bytes.isEmpty else {
            throw OperationFailure(.ackTimeout, "No acknowledgement bytes arrived after the job write.", jobMayHavePrinted: true)
        }
        guard ack.bytes.count == 16, !ack.truncated else {
            throw OperationFailure(.ackInvalid, "Expected a 16-byte acknowledgement.", jobMayHavePrinted: true,
                                   details: ["received_bytes": .integer(ack.bytes.count), "truncated": .bool(ack.truncated)])
        }
        return job.fields.merging([
            "state": .string("acknowledged"), "printer_acknowledged": .bool(true),
            "ack_hex": .string(ack.bytes.hex), "ack_bytes": .integer(ack.bytes.count)
        ]) { _, new in new }
    }

    private func waitUntilReady(_ session: any Session, poll: Bool) throws {
        let deadline = clock.now() + timing.readinessTimeout
        while true {
            let probeDeadline = min(deadline, clock.now() + ProtocolTiming.readinessProbeTimeout)
            try write(Self.readiness, session: session, isJob: false)
            let reply = response(session, deadline: probeDeadline)
            if isReady(reply) { return }
            if reply.truncated || reply.bytes.count > 1 || (!poll && !reply.bytes.isEmpty) {
                throw OperationFailure(.notReady, "Readiness did not return exactly one zero byte.", retryable: true)
            }
            if !poll || clock.now() + ProtocolTiming.pollInterval >= deadline {
                throw OperationFailure(.readinessTimeout, "No ready response arrived before the readiness gate ended.", retryable: true)
            }
            clock.pause(ProtocolTiming.pollInterval)
        }
    }

    private func isReady(_ reply: Response) -> Bool { !reply.truncated && reply.bytes == Data([0]) }

    private func query(_ request: Data, session: any Session, requiresReply: Bool = true) throws -> Response {
        try write(request, session: session, isJob: false)
        let reply = response(session, deadline: clock.now() + timing.ackTimeout)
        if requiresReply, reply.bytes.isEmpty {
            throw OperationFailure(.replyTimeout, "No reply bytes arrived before the query timeout.", retryable: true)
        }
        return reply
    }

    private func response(_ session: any Session, deadline: TimeInterval) -> Response {
        session.readResponse(deadline: ResponseWindow(deadline: deadline, trailingGrace: ProtocolTiming.grace,
                                                     byteLimit: Self.responseByteLimit))
    }

    private func write(_ data: Data, session: any Session, isJob: Bool) throws {
        var offset = 0
        while offset < data.count {
            let mtu = session.mtu
            guard mtu > 0 else {
                throw OperationFailure(.transportWriteFailed, "The Bluetooth session has no usable MTU.",
                                       retryable: true, jobMayHavePrinted: isJob && offset > 0)
            }
            let end = offset + min(mtu, data.count - offset)
            do {
                try session.write(Data(data[offset..<end]))
            } catch {
                // A failed synchronous write does not say how many bytes reached the printer.
                throw OperationFailure(.transportWriteFailed, "A Bluetooth session write failed.",
                                       retryable: !isJob, jobMayHavePrinted: isJob)
            }
            offset = end
        }
    }
}
