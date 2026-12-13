import CoreGraphics
import Foundation
import ImageIO
@testable import NelkoP21Core
import UniformTypeIdentifiers
import XCTest

final class RasterTests: XCTestCase {
    func testLiveRasterEncodesByteForByteToGoldenJob() throws {
        let png = try XCTUnwrap(Bundle.module.url(forResource: "02-valves-raster", withExtension: "png", subdirectory: "Fixtures"))
        let reference = try XCTUnwrap(Bundle.module.url(forResource: "02-valves", withExtension: "p21", subdirectory: "Fixtures"))
        let raster = try Renderer.decodePNG(Data(contentsOf: png), maximumWidth: 96, maximumHeight: 284)
        let encoded = try JobEncoder.encode(raster: raster)
        XCTAssertEqual(encoded.count, 3515)
        XCTAssertEqual(encoded, try Data(contentsOf: reference))
    }

    func testExactFramingAndClockwisePacking() throws {
        let header = Data([27, 33, 111]) +
            Data("\r\nSIZE 14.0 mm,40.0 mm\r\nGAP 5.0 mm,0 mm\r\nDIRECTION 1,1\r\nDENSITY 15\r\nCLS\r\nBITMAP 0,0,12,284,1,".utf8)
        let trailer = Data("\r\nPRINT 1\r\n".utf8)
        var pixels = [UInt8](repeating: 1, count: 284 * 96)
        pixels[0] = 0
        pixels[283] = 0
        pixels[95 * 284 + 1] = 0
        let rotated = try Bitmap(width: 284, height: 96, pixels: pixels).clockwise()
        var bytes = Data(repeating: 255, count: 3408)
        bytes[11] = 254
        bytes[283 * 12 + 11] = 254
        bytes[12] = 127
        XCTAssertEqual(try rotated.packed(), bytes)
        XCTAssertEqual(try JobEncoder.encode(raster: rotated), header + bytes + trailer)
        XCTAssertEqual(header.count + bytes.count + trailer.count, 3515)
    }

    func testPNGCentersWithoutResizingFlattensAlphaAndUsesInclusiveWhiteThreshold() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("source.png")
        let rgba: [UInt8] = [
            0, 0, 0, 255,    0, 0, 0, 0,      127, 127, 127, 255,
            128, 128, 128, 255,    0, 0, 0, 64,      0, 0, 0, 224
        ]
        try makePNG(width: 3, height: 2, rgba: rgba).write(to: url)
        let rendered = try Renderer.render(.png(url))
        var expected = [UInt8](repeating: 1, count: 284 * 96)
        expected[47 * 284 + 140] = 0
        expected[47 * 284 + 142] = 0
        expected[48 * 284 + 142] = 0
        XCTAssertEqual(rendered.pixels, expected)
        let preview = try Renderer.previewPNG(rendered)
        XCTAssertEqual(try Renderer.decodePNG(preview, maximumWidth: 284, maximumHeight: 96).pixels, expected)
    }

    func testPNGRejectsWrongDimensionsInvalidBytesCrcAndOversizeFile() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("wrong.png")
        let wide = try makePNG(width: 285, height: 1, rgba: [UInt8](repeating: 255, count: 285 * 4))
        let tall = try makePNG(width: 1, height: 97, rgba: [UInt8](repeating: 255, count: 97 * 4))
        var corrupt = try makePNG(width: 1, height: 1, rgba: [0, 0, 0, 255])
        corrupt[corrupt.count - 1] ^= 1
        for data in [wide, tall, Data("not PNG".utf8), corrupt, Data(corrupt.dropLast(12)),
                     Data(repeating: 0, count: Renderer.pngLimit + 1)] {
            try data.write(to: url)
            XCTAssertThrowsError(try Renderer.render(.png(url))) { error in
                XCTAssertEqual((error as? OperationFailure)?.code, .pngInvalid)
            }
        }
    }

    func testTextFitLeavesSixPixelMarginsAndDoesNotClip() throws {
        let bitmap = try Renderer.render(.text(["Centered", "Second line"]))
        let positions = bitmap.pixels.indices.filter { bitmap.pixels[$0] == 0 }
        XCTAssertFalse(positions.isEmpty)
        XCTAssertTrue(positions.allSatisfy { (6..<278).contains($0 % 284) && (6..<90).contains($0 / 284) })
        XCTAssertThrowsError(try Renderer.render(.text([String(repeating: "W", count: 400)]))) {
            XCTAssertEqual(($0 as? OperationFailure)?.code, .renderFailed)
        }
        XCTAssertThrowsError(try Renderer.render(.text([" "]))) {
            XCTAssertEqual(($0 as? OperationFailure)?.code, .invalidRequest)
        }
    }

    private func makePNG(width: Int, height: Int, rgba: [UInt8]) throws -> Data {
        let provider = try XCTUnwrap(CGDataProvider(data: Data(rgba) as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = try XCTUnwrap(CFDataCreateMutable(nil, 0))
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return data as Data
    }
}
