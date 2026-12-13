import Foundation
@testable import NelkoP21Core
import XCTest

final class SharedContractTests: XCTestCase {
    private var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("contract/fixtures")
    }

    private func data(_ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent(name))
    }

    private func fixture<T>(_ name: String, as type: T.Type) throws -> T {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data(name)) as? T)
    }

    private func hexBytes(_ hex: String) throws -> Data {
        let bytes = Array(hex)
        return try Data(stride(from: 0, to: bytes.count, by: 2).map { offset in
            try XCTUnwrap(UInt8(String(bytes[offset..<offset + 2]), radix: 16))
        })
    }

    func testSharedSchema() throws {
        let reply = FakeTransport().cli.run(["schema", "--json", "--results-only"])
        XCTAssertEqual(reply.exitCode, 0)
        XCTAssertEqual(try jsonObject(reply) as NSDictionary, try fixture("schema.json", as: NSDictionary.self))
    }

    func testSharedEncoderForBitmapAndImage() throws {
        let width = Renderer.width
        let height = Renderer.height
        let packed = try data("label.bits")
        XCTAssertEqual(packed.count * 8, width * height)
        let pixels = (0..<(width * height)).map { (packed[$0 / 8] >> (7 - $0 % 8)) & 1 }
        let bitmap = try Bitmap(width: width, height: height, pixels: pixels)
        let golden = try data("label.p21")
        XCTAssertEqual(try JobEncoder.encode(raster: bitmap.clockwise()), golden)
        let png = fixtures.appendingPathComponent("label.png")
        XCTAssertEqual(try Renderer.render(.png(png)).pixels, pixels)
        XCTAssertEqual(try PreparedJob(.png(png)).data, golden)
    }

    func testSharedCommandBytes() throws {
        var actual = [
            "readiness": P21Protocol.readiness.hex, "status": P21Protocol.statusQuery.hex,
            "roll": P21Protocol.rollQuery.hex, "battery": P21Protocol.battery.hex,
            "config": P21Protocol.configQuery.hex
        ]
        for timer in AutoOffTimer.allCases {
            actual["timer_\(timer.minutes)"] = P21Settings(timer: timer).writes.first?.hex
        }
        for beep in [false, true] {
            actual[beep ? "beep_on" : "beep_off"] = P21Settings(beep: beep).writes.first?.hex
        }
        XCTAssertEqual(actual, try fixture("commands.json", as: [String: String].self))
    }

    func testSharedReplyDecoding() throws {
        for item in try fixture("replies.json", as: [[String: Any]].self) {
            let name = try XCTUnwrap(item["name"] as? String)
            let response = try Response(hexBytes(XCTUnwrap(item["hex"] as? String)),
                                        truncated: XCTUnwrap(item["truncated"] as? Bool))
            do {
                let actual: [String: JSONValue]
                switch item["decoder"] as? String {
                case "status":
                    let result = try P21Reply.status(response)
                    actual = ["name": .string(result.status.name), "raw": .integer(Int(result.raw))]
                case "roll":
                    let roll = try P21Reply.roll(response)
                    actual = ["status": .string(roll.status.name), "roll": .object(roll.fields)]
                case "battery":
                    actual = try P21Reply.battery(response).fields
                case "config":
                    actual = try P21Reply.config(response).fields
                default:
                    XCTFail("Unknown decoder for \(name)")
                    continue
                }
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(actual)) as? NSDictionary
                XCTAssertEqual(object, item["result"] as? NSDictionary, name)
            } catch let failure as OperationFailure {
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(failure.json)) as? NSDictionary
                XCTAssertEqual(object, item["error"] as? NSDictionary, name)
            }
        }
    }

    func testSharedCLIEnvelopesAndExitCodes() throws {
        for item in try fixture("cli.json", as: [[String: Any]].self) {
            let fake = FakeTransport()
            fake.session.replies = try (item["replies"] as? [String] ?? []).map { try Response(hexBytes($0)) }
            let args = try XCTUnwrap(item["args"] as? [String])
            let reply = fake.cli.run(args)
            XCTAssertEqual(reply.exitCode, try XCTUnwrap(item["exit"] as? Int32), args.joined(separator: " "))
            XCTAssertEqual(try jsonObject(reply) as NSDictionary, item["json"] as? NSDictionary)
            if item["replies"] == nil {
                XCTAssertEqual(fake.pairingReads, 0)
                XCTAssertTrue(fake.opened.isEmpty)
            }
        }
    }
}
