import Foundation
@testable import NelkoP21Core
import XCTest

let fakeOctets: [UInt8] = [2, 34, 79, 143, 180, 218]
let fakeHexParts = fakeOctets.map { String(format: "%02x", $0) }
let fakeAddress = fakeHexParts.joined(separator: ":")
let defaultDevice = Device(name: "P21 Test", address: fakeAddress)!
let knownAck = Data([0, 12, 1, 18, 3, 0, 3, 1, 18, 18, 21, 40, 15, 14, 237, 3])

func textReply(_ prefix: String, _ payload: [UInt8], terminator: [UInt8] = [13, 10]) -> Response {
    Response(Data(prefix.utf8) + Data(payload + terminator))
}

func configBytes(timer: UInt8 = 2, beep: UInt8 = 1) -> [UInt8] {
    [0, 203, 0, 0, 3, 4, 2, 4, timer, beep]
}

final class TestClock {
    var now: TimeInterval = 10
    var pauses: [TimeInterval] = []
    var clock: ProtocolClock {
        ProtocolClock(now: { self.now }, pause: { self.pauses.append($0); self.now += $0 })
    }
}

final class FakeSession: Session {
    var mtu = 666
    var writes: [Data] = []
    var replies: [Response] = []
    var deadlines: [ResponseWindow] = []
    var writesBeforeReads: [Int] = []
    var closeCount = 0
    var failWriteNumber: Int?
    var afterWrite: ((Int) -> Void)?
    let clock: TestClock

    init(clock: TestClock) { self.clock = clock }

    func write(_ data: Data) throws {
        writes.append(data)
        afterWrite?(writes.count)
        if writes.count == failWriteNumber { throw TransportFailure.write }
    }

    func readResponse(deadline: ResponseWindow) -> Response {
        deadlines.append(deadline)
        writesBeforeReads.append(writes.count)
        let reply = replies.isEmpty ? Response(Data()) : replies.removeFirst()
        clock.now = reply.bytes.isEmpty ? deadline.deadline : clock.now + deadline.trailingGrace
        return reply
    }

    func close() { closeCount += 1 }
}

final class FakeTransport: Transport {
    var isAvailable = true
    var devices = [defaultDevice]
    var pairingReads = 0
    var opened: [String] = []
    var openFailures: [TransportFailure] = []
    var openBlockChecks = 0
    var openBlockStates: [Bool] = []
    var staysBlocked = false
    let clock = TestClock()
    lazy var session = FakeSession(clock: clock)

    var cli: CommandLineAdapter {
        CommandLineAdapter(catalog: OperationCatalog(transport: self, clock: clock.clock))
    }

    func pairedDevices() -> [Device] { pairingReads += 1; return devices }

    func isOpenBlocked(_ target: Device) -> Bool {
        openBlockChecks += 1
        return openBlockStates.isEmpty ? staysBlocked : openBlockStates.removeFirst()
    }

    func open(_ target: Device) throws -> any Session {
        opened.append(target.id)
        if !openFailures.isEmpty { throw openFailures.removeFirst() }
        return session
    }
}

func tempDirectory() throws -> URL {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("p21-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    return path
}

func jsonObject(_ reply: CLIReply, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
    XCTAssertEqual(reply.stderr, "", file: file, line: line)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.stdout.utf8)) as? [String: Any], file: file, line: line)
}

func assertFailure(_ reply: CLIReply, _ code: ErrorCode, exit: Int32,
                   mayHavePrinted: Bool, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
    XCTAssertEqual(reply.exitCode, exit, file: file, line: line)
    let root = try jsonObject(reply, file: file, line: line)
    XCTAssertEqual(root["ok"] as? Bool, false, file: file, line: line)
    let error = try XCTUnwrap(root["error"] as? [String: Any], file: file, line: line)
    XCTAssertEqual(error["code"] as? String, code.rawValue, file: file, line: line)
    XCTAssertEqual(error["job_may_have_printed"] as? Bool, mayHavePrinted, file: file, line: line)
    XCTAssertFalse((error["hint"] as? String ?? "").isEmpty, file: file, line: line)
    if mayHavePrinted { XCTAssertEqual(error["retryable"] as? Bool, false, file: file, line: line) }
    return error
}
