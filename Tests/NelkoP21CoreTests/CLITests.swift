import Foundation
@testable import NelkoP21Core
import XCTest

final class CLITests: XCTestCase {
    func testJSONContractAndExplicitResultsOnly() throws {
        let cli = FakeTransport().cli
        let reply = cli.run(["version"])
        XCTAssertEqual(reply.exitCode, 0)
        let object = try jsonObject(reply)
        XCTAssertEqual(Set(object.keys), ["ok", "operation", "dry_run", "result", "warnings"])
        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(object["operation"] as? String, "p21.version")
        XCTAssertEqual(object["dry_run"] as? Bool, false)
        XCTAssertEqual(object["warnings"] as? [String], [])
        let version = try jsonObject(cli.run(["-j", "version", "--results-only"], stdoutIsTTY: true))
        XCTAssertEqual(version["version"] as? String, "0.0.4")
        XCTAssertEqual(Set(version.keys), ["version"])
        let failure = cli.run(["print", "--results-only", "-j"], stdoutIsTTY: true)
        _ = try assertFailure(failure, .invalidRequest, exit: 2, mayHavePrinted: false)
        XCTAssertEqual(Set(try jsonObject(failure).keys), ["ok", "operation", "error"])
    }

    func testSchemaMapsEveryCommandFlagAndErrorToExpectedContract() throws {
        let reply = FakeTransport().cli.run(["schema", "--json"])
        let schema = try XCTUnwrap(try jsonObject(reply)["result"] as? [String: Any])
        let commands = try XCTUnwrap(schema["commands"] as? [[String: Any]])
        XCTAssertEqual(commands.compactMap { $0["name"] as? String },
                       ["version", "schema", "devices", "status", "battery", "config", "preview", "encode", "print", "print-batch", "doctor"])
        let global = try XCTUnwrap(schema["global_flags"] as? [[String: Any]])
        let specific = commands.compactMap { $0["flags"] as? [[String: Any]] }.flatMap { $0 }
        let allFlags = (global + specific).compactMap { $0["names"] as? [String] }.flatMap { $0 }
        XCTAssertEqual(Set(allFlags), Set(Flag.allCases.flatMap(\.names)))
        let expected = [
            "invalid_request": 2, "unsupported_target": 3, "device_not_found": 6, "device_ambiguous": 6,
            "confirmation_required": 4, "output_conflict": 5, "render_failed": 5, "encode_failed": 5,
            "png_invalid": 2, "transport_busy": 6, "transport_open_failed": 6, "transport_write_failed": 6,
            "not_ready": 7, "readiness_timeout": 7, "ack_timeout": 8, "ack_invalid": 8, "internal": 9,
            "reply_timeout": 6, "reply_malformed": 6, "reply_wrong_prefix": 6, "reply_wrong_length": 6, "reply_crc_mismatch": 6,
            "reply_invalid_bcd": 6, "config_verification_failed": 6
        ]
        let errors = try XCTUnwrap(schema["errors"] as? [[String: Any]])
        let byName = try Dictionary(uniqueKeysWithValues: errors.map { (try XCTUnwrap($0["code"] as? String), try XCTUnwrap($0["exit_code"] as? Int)) })
        XCTAssertEqual(byName, expected)
        XCTAssertTrue(errors.allSatisfy { !($0["hint"] as? String ?? "").isEmpty })
        XCTAssertEqual(errors.first { $0["code"] as? String == "transport_write_failed" }?["ambiguous_exit_code"] as? Int, 8)
        let codes = try XCTUnwrap(schema["exit_codes"] as? [[String: Any]])
        XCTAssertEqual(codes.compactMap { $0["code"] as? Int }, [0, 2, 3, 4, 5, 6, 7, 8, 9])

        let statusFields = try XCTUnwrap(commands.first { $0["name"] as? String == "status" }?["result_fields"] as? [String: Any])
        XCTAssertEqual(Set((statusFields["status"] as? [String: String] ?? [:]).keys), ["name", "raw"])
        XCTAssertNotNil((statusFields["roll"] as? [String: String])?["paper_code"])
        let battery = try XCTUnwrap(commands.first { $0["name"] as? String == "battery" })
        XCTAssertEqual(Set((battery["result_fields"] as? [String: String] ?? [:]).keys), ["percent", "charging", "percent_reliable"])
        let config = try XCTUnwrap(commands.first { $0["name"] as? String == "config" })
        let configFlags = try XCTUnwrap(config["flags"] as? [[String: Any]])
        XCTAssertEqual(configFlags.first { $0["names"] as? [String] == ["--timeout"] }?["value"] as? String, "0|15|30|60")
        XCTAssertEqual(configFlags.first { $0["names"] as? [String] == ["--beep"] }?["value"] as? String, "on|off")
        XCTAssertNotNil((config["result_fields"] as? [String: String])?["auto_off_minutes"])
    }

    func testAllCommandHelpStaysOffline() throws {
        let fake = FakeTransport()
        for command in Command.allCases {
            let help = try XCTUnwrap(try jsonObject(fake.cli.run([command.rawValue, "--help"]))["result"] as? [String: String])
            XCTAssertTrue(help["help"]?.hasPrefix("Usage: nelko-p21 \(command.rawValue) ") == true)
        }
        XCTAssertEqual(fake.pairingReads, 0)
        XCTAssertTrue(fake.opened.isEmpty)
    }

    func testPlainOutputIsStableNoColorAndEscapesTabs() throws {
        let fake = FakeTransport()
        XCTAssertEqual(fake.cli.run(["version", "-p", "--color", "always"], stdoutIsTTY: true).stdout, "version\t0.0.4\n")
        let url = URL(fileURLWithPath: "/tmp/example\tfile.p21")
        let output = fake.cli.run(["encode", "--text", "Hello", "--out", url.path, "-p", "-n"])
        let fields = output.stdout.split(separator: "\n").map(String.init)
        XCTAssertEqual(fields.count, 3)
        XCTAssertEqual(fields[0], "job_bytes\t3515")
        XCTAssertEqual(fields[1], "output\t/tmp/example\\tfile.p21")
        XCTAssertTrue(fields[2].hasPrefix("sha256\t"))
        XCTAssertEqual(output.stderr, "")
    }

    func testDryRunAndOfflineEncodeShareJobAndNeverOpenOrDiscover() throws {
        let fake = FakeTransport()
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let jobURL = dir.appendingPathComponent("example.p21")
        let previewURL = dir.appendingPathComponent("example.png")
        let labelArgs = ["--text", "Hello", "--text", "There"]
        let dry = fake.cli.run(["print", "-n", "--no-input"] + labelArgs)
        let planned = try XCTUnwrap(try jsonObject(dry)["result"] as? [String: Any])
        XCTAssertEqual(planned["state"] as? String, "planned")
        XCTAssertEqual(planned["job_bytes"] as? Int, 3515)
        XCTAssertEqual(fake.cli.run(["encode", "-n", "--out", jobURL.path] + labelArgs).exitCode, 0)
        XCTAssertEqual(fake.cli.run(["preview", "-n", "--out", previewURL.path] + labelArgs).exitCode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: jobURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURL.path))
        let encoded = fake.cli.run(["encode", "--out", jobURL.path] + labelArgs)
        let result = try XCTUnwrap(try jsonObject(encoded)["result"] as? [String: Any])
        let bytes = try Data(contentsOf: jobURL)
        XCTAssertEqual(planned["sha256"] as? String, bytes.sha256)
        XCTAssertEqual(result["sha256"] as? String, bytes.sha256)
        _ = try assertFailure(fake.cli.run(["encode", "--out", jobURL.path, "--text", "Different"]),
                              .outputConflict, exit: 5, mayHavePrinted: false)
        XCTAssertEqual(try Data(contentsOf: jobURL), bytes)
        XCTAssertEqual(fake.cli.run(["preview", "--out", previewURL.path] + labelArgs).exitCode, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: previewURL.path))
        XCTAssertEqual(fake.pairingReads, 0)
        XCTAssertTrue(fake.opened.isEmpty)
    }

    func testBatchDryRunResolvesPngRelativeToFileAndPreflightsEveryLine() throws {
        let fake = FakeTransport()
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let jobList = dir.appendingPathComponent("batch.ndjson")
        let png = dir.appendingPathComponent("input.png")
        try Renderer.previewPNG(Renderer.render(.text(["From PNG"]))).write(to: png)
        try Data("{\"png\":\"input.png\"}\r\n{\"text\":[\"Second\"]}\r\n".utf8).write(to: jobList)
        let prefix = ["print-batch", "--file", jobList.path]
        let reply = fake.cli.run(prefix + ["--dry-run", "--ack-timeout", "2.5", "--acl-timeout", "1"])
        XCTAssertEqual(reply.exitCode, 0)
        let result = try XCTUnwrap(try jsonObject(reply)["result"] as? [String: Any])
        let jobs = try XCTUnwrap(result["jobs"] as? [[String: Any]])
        XCTAssertEqual(result["planned_count"] as? Int, 2)
        XCTAssertEqual(jobs.first?["sha256"] as? String, try PreparedJob(.png(png)).sha256)
        let tooMany = try assertFailure(fake.cli.run(prefix + ["--max-count", "1", "--yes"]),
                                        .invalidRequest, exit: 2, mayHavePrinted: false)
        XCTAssertEqual((tooMany["details"] as? [String: Any])?["stopped_at"] as? Int, 2)
        try Data("{\"text\":[\"First\"]}\n{\"png\":\"missing.png\"}\n".utf8).write(to: jobList)
        let invalid = try assertFailure(fake.cli.run(prefix + ["--yes"]), .pngInvalid, exit: 2, mayHavePrinted: false)
        XCTAssertEqual((invalid["details"] as? [String: Any])?["stopped_at"] as? Int, 2)
        XCTAssertEqual(fake.pairingReads, 0)
        XCTAssertTrue(fake.opened.isEmpty)
    }

    func testPhysicalCommandsNeedYesAndStatusReportsRawBattery() throws {
        let fake = FakeTransport()
        _ = try assertFailure(fake.cli.run(["status", "--no-input"]), .confirmationRequired, exit: 4, mayHavePrinted: false)
        _ = try assertFailure(fake.cli.run(["print", "--text", "Hello"]), .confirmationRequired, exit: 4, mayHavePrinted: false)
        XCTAssertEqual(fake.pairingReads, 0)
        XCTAssertTrue(fake.opened.isEmpty)
        fake.session.replies = [Response(Data([0])), Response(knownAck), textReply("BATTERY ", [0x75, 0])]
        let root = try jsonObject(fake.cli.run(["status", "--yes", "--no-input"]))
        let status = try XCTUnwrap(root["result"] as? [String: Any])
        let battery = try XCTUnwrap(status["battery"] as? [String: Any])
        XCTAssertEqual(status["ready"] as? Bool, true)
        XCTAssertEqual(battery["value"] as? Int, 0x75)
        XCTAssertEqual(battery["second_byte"] as? Int, 0)
        XCTAssertEqual(battery["units"] as? String, "undecoded")
        XCTAssertEqual(battery["reply_hex"] as? String, "424154544552592075000d0a")
        XCTAssertEqual(fake.session.writes, [Data([27, 33, 63]), Data([27, 33, 111]), Data("BATTERY?\r\n".utf8)])
        XCTAssertEqual(fake.session.writesBeforeReads, [1, 2, 3])
        XCTAssertEqual(fake.session.closeCount, 1)
    }

    func testUnavailableTransportRefusesBeforeDiscovery() throws {
        let fake = FakeTransport()
        fake.isAvailable = false
        let error = try assertFailure(fake.cli.run(["status", "--yes"]), .unsupportedTarget, exit: 3, mayHavePrinted: false)
        XCTAssertEqual(error["message"] as? String, "No Bluetooth transport is available on this platform.")
        let doctor = try XCTUnwrap(try jsonObject(fake.cli.run(["doctor"]))["result"] as? [String: Any])
        XCTAssertEqual(doctor["bluetooth_framework_available"] as? Bool, false)
        XCTAssertEqual(fake.pairingReads, 0)
        XCTAssertTrue(fake.opened.isEmpty)
    }

    func testPairedSelectionUsesFlagThenEnvironmentAndRejectsOtherDevices() throws {
        let fake = FakeTransport()
        let secondAddress = (fakeHexParts.dropLast() + ["10"]).joined(separator: "-")
        let second = try XCTUnwrap(Device(name: "Other nELKo", address: secondAddress))
        let third = try XCTUnwrap(Device(name: "Keyboard", address: (fakeHexParts.dropLast() + ["11"]).joined()))
        fake.devices = [defaultDevice, second, third]
        let ambiguous = try assertFailure(fake.cli.run(["status", "--yes"]), .deviceAmbiguous, exit: 6, mayHavePrinted: false)
        XCTAssertEqual(((ambiguous["details"] as? [String: Any])?["candidates"] as? [[String: String]])?.count, 2)
        _ = try assertFailure(fake.cli.run(["status", "--yes", "--device", "keyboard"]), .unsupportedTarget, exit: 3, mayHavePrinted: false)
        _ = try assertFailure(fake.cli.run(["status", "--yes", "--device", "missing"]), .deviceNotFound, exit: 6, mayHavePrinted: false)
        XCTAssertTrue(fake.opened.isEmpty)
        let statusReplies = [Response(Data([0])), Response(knownAck), textReply("BATTERY ", [0x75, 0])]
        fake.session.replies = statusReplies + statusReplies
        XCTAssertEqual(fake.cli.run(["status", "--yes"], environment: ["NELKO_P21_DEVICE": second.id]).exitCode, 0)
        XCTAssertEqual(fake.cli.run(["status", "--yes", "--device", fakeHexParts.joined().uppercased()],
                                    environment: ["NELKO_P21_DEVICE": second.id]).exitCode, 0)
        XCTAssertEqual(fake.opened, [second.id, defaultDevice.id])
        fake.devices = []
        _ = try assertFailure(fake.cli.run(["status", "--yes"]), .deviceNotFound, exit: 6, mayHavePrinted: false)
    }

    func testJSONProcessStdoutHasOneDocumentOnBothExitPaths() throws {
        var location = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        var binary: URL?
        for _ in 0..<8 {
            let candidate = location.appendingPathComponent("nelko-p21")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { binary = candidate; break }
            location = location.deletingLastPathComponent()
        }
        let executable = try XCTUnwrap(binary, "SwiftPM did not build the executable beside the test bundle.")
        for (arguments, expected): ([String], Int32) in [(["version", "--json"], 0), (["unknown", "--json"], 2)] {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let diagnostics = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, expected)
            XCTAssertTrue(diagnostics.isEmpty)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["ok"] as? Bool, expected == 0)
            XCTAssertEqual(data.filter { $0 == 10 }.count, 1)
        }
    }
}
