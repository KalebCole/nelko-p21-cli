import Foundation
@testable import NelkoP21Core
import XCTest

final class PrivacyTests: XCTestCase {
    func testGuardCatchesAllAddressFormsAndNeverEchoesTheMatch() throws {
        for separator in [":", "-", ""] {
            let input = fakeHexParts.joined(separator: separator).uppercased()
            let (status, error) = try guardInput("first line\nname (\(input))\n")
            XCTAssertEqual(status, 1)
            XCTAssertTrue(error == "<stdin>:2: possible hardware address\n")
            XCTAssertFalse(error.contains(input))
        }
        let (status, error) = try guardInput(defaultDevice.id + " " + knownAck.hex + " " + knownAck.sha256)
        XCTAssertEqual(status, 0)
        XCTAssertTrue(error.isEmpty)
    }

    func testCommandsRedactDeviceNamesSelectorsAndAddressShapedRepliesInAllModes() throws {
        let fake = FakeTransport()
        let alternate = (fakeHexParts.dropLast() + ["10"]).joined(separator: ":")
        fake.devices = [
            try XCTUnwrap(Device(name: "P21 \(fakeAddress) \(fakeHexParts.joined())", address: fakeAddress)),
            try XCTUnwrap(Device(name: "Nelko \(fakeHexParts.joined(separator: "-"))", address: alternate))
        ]
        for options in [["--json"], ["--plain"], ["--color", "never"]] {
            for args in [["devices"], ["doctor"], ["schema"], ["status", "--yes"],
                         ["status", "--yes", "--device", fakeHexParts.joined() + "unknown"]] {
                let reply = fake.cli.run(args + options, stdoutIsTTY: true, stderrIsTTY: true)
                XCTAssertEqual(try guardInput(reply.stdout + reply.stderr).0, 0, "Output contained an address-shaped token.")
                if args.first == "devices" { XCTAssertTrue(reply.stdout.contains("[redacted]")) }
            }
        }

        fake.devices = [fake.devices[0]]
        fake.openFailures = [.open]
        let failure = fake.cli.run(["status", "--yes", "--device", fakeAddress])
        _ = try assertFailure(failure, .transportOpenFailed, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(try guardInput(failure.stdout + failure.stderr).0, 0)

        fake.session.replies = [Response(Data([0])), Response(knownAck), Response(Data(fakeOctets))]
        let status = fake.cli.run(["status", "--yes", "--device", fakeAddress])
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertEqual(try guardInput(status.stdout + status.stderr).0, 0)
        let fields = try XCTUnwrap(try jsonObject(status)["result"] as? [String: Any])
        let battery = try XCTUnwrap(fields["battery"] as? [String: Any])
        XCTAssertTrue(battery["reply_hex"] as? String == "[redacted]")
        XCTAssertEqual(battery["reply_bytes"] as? Int, 6)
    }

    private func guardInput(_ text: String) throws -> (Int32, String) {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/check-no-hardware-address.sh")
        let process = Process()
        let stdin = Pipe(), stderr = Pipe()
        process.executableURL = script
        process.arguments = ["--stdin"]
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try stdin.fileHandleForWriting.close()
        let diagnostics = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: diagnostics, as: UTF8.self))
    }
}
