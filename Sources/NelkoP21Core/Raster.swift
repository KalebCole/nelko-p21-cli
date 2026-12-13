import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum LabelRequest {
    case png(URL)
    case text([String])
}

public struct Bitmap {
    public let width: Int
    public let height: Int
    // Row major from the top left. Zero is black, one is white.
    public let pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) throws {
        guard width > 0, height > 0, width <= 284, height <= 284,
              pixels.count == width * height, pixels.allSatisfy({ $0 <= 1 }) else {
            throw OperationFailure(.encodeFailed, "Invalid monochrome bitmap.")
        }
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public func clockwise() throws -> Bitmap {
        var rotated = pixels
        for y in 0..<height {
            for x in 0..<width {
                rotated[x * height + height - 1 - y] = pixels[y * width + x]
            }
        }
        return try Bitmap(width: height, height: width, pixels: rotated)
    }

    public func packed() throws -> Data {
        guard width.isMultiple(of: 8) else {
            throw OperationFailure(.encodeFailed, "Bitmap width must be a multiple of eight.")
        }
        var result = Data(repeating: 0, count: pixels.count / 8)
        for (index, pixel) in pixels.enumerated() {
            result[index / 8] |= pixel << (7 - index % 8)
        }
        return result
    }
}

public enum Renderer {
    public static let width = 284
    public static let height = 96
    public static let pngLimit = 1_048_576

    public static func render(_ request: LabelRequest) throws -> Bitmap {
        switch request {
        case .png(let url):
            let data = try readBoundedFile(url, limit: pngLimit, code: .pngInvalid, kind: "PNG")
            let source = try decodePNG(data, maximumWidth: width, maximumHeight: height)
            var pixels = [UInt8](repeating: 1, count: width * height)
            let left = (width - source.width) / 2
            let top = (height - source.height) / 2
            for y in 0..<source.height {
                let start = (top + y) * width + left
                pixels.replaceSubrange(start..<(start + source.width),
                                       with: source.pixels[(y * source.width)..<((y + 1) * source.width)])
            }
            return try Bitmap(width: width, height: height, pixels: pixels)
        case .text(let lines):
            return try renderText(lines)
        }
    }

    // Also accepts an already rotated reference raster when given its dimensions.
    static func decodePNG(_ data: Data, maximumWidth: Int, maximumHeight: Int) throws -> Bitmap {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), isStaticPNG(data),
              let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) == UTType.png.identifier as CFString,
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, (1...maximumWidth).contains(w),
              let h = info[kCGImagePropertyPixelHeight] as? Int, (1...maximumHeight).contains(h),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == w, image.height == h else {
            throw OperationFailure(.pngInvalid, "Expected a complete static PNG within the canvas dimensions.")
        }
        return try monochrome(width: w, height: h) { context in
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }

    // Validate chunk boundaries and CRCs, and reject APNG even if ImageIO exposes only its default frame.
    private static func isStaticPNG(_ data: Data) -> Bool {
        var offset = data.startIndex + 8
        while data.endIndex - offset >= 12 {
            let size = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard size <= data.endIndex - offset - 12 else { return false }
            let type = data[(offset + 4)..<(offset + 8)]
            if type.elementsEqual("acTL".utf8) { return false }
            let checksum = offset + size + 8
            let stored = data[checksum..<(checksum + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let crc = data[(offset + 4)..<checksum].reduce(UInt32.max) {
                crcTable[Int(($0 ^ UInt32($1)) & 255)] ^ ($0 >> 8)
            }
            guard ~crc == stored else { return false }
            offset = checksum + 4
            if type.elementsEqual("IEND".utf8) { return size == 0 && offset == data.endIndex }
        }
        return false
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        (0..<8).reduce(UInt32(value)) { crc, _ in
            (crc >> 1) ^ (crc.isMultiple(of: 2) ? 0 : 0xedb88320)
        }
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let rgba = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

    private static func monochrome(width: Int, height: Int, draw: (CGContext) -> Void) throws -> Bitmap {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: colorSpace, bitmapInfo: rgba),
              let data = context.data else {
            throw OperationFailure(.renderFailed, "Could not allocate the raster canvas.")
        }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .none
        draw(context)
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let pixels: [UInt8] = (0..<(width * height)).map { i in
            let offset = i * 4
            let luma = 2126 * Int(bytes[offset]) + 7152 * Int(bytes[offset + 1]) + 722 * Int(bytes[offset + 2])
            return luma < 1_280_000 ? 0 : 1
        }
        return try Bitmap(width: width, height: height, pixels: pixels)
    }

    private static func renderText(_ lines: [String]) throws -> Bitmap {
        guard (1...8).contains(lines.count), lines.allSatisfy({
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                $0.utf8.count <= 512 &&
                $0.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        }) else {
            throw OperationFailure(.invalidRequest, "Use 1 to 8 nonblank text lines, each at most 512 UTF-8 bytes and free of control characters.")
        }

        return try monochrome(width: width, height: height) { context in
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.textMatrix = .identity
            for size in stride(from: 90, through: 8, by: -1) {
                let font = boldFont(size: CGFloat(size))
                let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
                let shaped: [(line: CTLine, bounds: CGRect)] = lines.map {
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: $0, attributes: [fontKey: font]))
                    return (line, CTLineGetImageBounds(line, context).integral)
                }
                let gap = CGFloat(max(4, size / 5))
                let total = shaped.reduce(gap * CGFloat(lines.count - 1)) { $0 + $1.bounds.height }
                guard shaped.allSatisfy({ !$0.bounds.isEmpty && $0.bounds.width <= CGFloat(width - 12) }),
                      total <= CGFloat(height - 12) else { continue }

                var top = (CGFloat(height) + total) / 2
                for (line, bounds) in shaped {
                    context.textPosition = CGPoint(x: ((CGFloat(width) - bounds.width) / 2).rounded(.down) - bounds.minX,
                                                   y: top.rounded(.down) - bounds.maxY)
                    CTLineDraw(line, context)
                    top -= bounds.height + gap
                }
                return
            }
        }.requiringInk()
    }

    private static func boldFont(size: CGFloat) -> CTFont {
        for name in ["Arial-BoldMT", "Helvetica-Bold"] {
            let font = CTFontCreateWithName(name as CFString, size, nil)
            if CTFontCopyPostScriptName(font) as String == name { return font }
        }
        let system = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        return CTFontCreateCopyWithSymbolicTraits(system, size, nil, .boldTrait, .boldTrait) ?? system
    }

    public static func previewPNG(_ bitmap: Bitmap) throws -> Data {
        let gray = Data(bitmap.pixels.map { $0 * 255 })
        guard let provider = CGDataProvider(data: gray as CFData),
              let image = CGImage(width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: bitmap.width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw OperationFailure(.renderFailed, "Could not create the preview PNG.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw OperationFailure(.renderFailed, "Could not finalize the preview PNG.")
        }
        return data as Data
    }
}

private extension Bitmap {
    func requiringInk() throws -> Bitmap {
        guard pixels.contains(0) else {
            throw OperationFailure(.renderFailed, "Text did not fit the canvas or had no visible glyphs.")
        }
        return self
    }
}

func readBoundedFile(_ url: URL, limit: Int, code: ErrorCode, kind: String) throws -> Data {
    let descriptor = url.withUnsafeFileSystemRepresentation { path in
        path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
    }
    guard descriptor >= 0 else { throw OperationFailure(code, "Could not open the \(kind) file.") }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw OperationFailure(code, "The \(kind) input must be a regular file.")
    }
    guard info.st_size <= limit else { throw OperationFailure(code, "The \(kind) file exceeds its byte limit.") }
    var data = Data()
    do {
        while data.count <= limit, let chunk = try file.read(upToCount: min(65_536, limit + 1 - data.count)),
              !chunk.isEmpty {
            data.append(chunk)
        }
    } catch {
        throw OperationFailure(code, "Could not read the \(kind) file.")
    }
    guard data.count <= limit else { throw OperationFailure(code, "The \(kind) file exceeds its byte limit.") }
    return data
}

public enum JobEncoder {
    public static let header = Data("\u{1b}!o\r\nSIZE 14.0 mm,40.0 mm\r\nGAP 5.0 mm,0 mm\r\nDIRECTION 1,1\r\nDENSITY 15\r\nCLS\r\nBITMAP 0,0,12,284,1,".utf8)
    public static let trailer = Data("\r\nPRINT 1\r\n".utf8)

    public static func encode(raster: Bitmap) throws -> Data {
        guard raster.width == 96, raster.height == 284 else {
            throw OperationFailure(.encodeFailed, "Expected a 96 by 284 raster.")
        }
        return header + (try raster.packed()) + trailer
    }
}

struct PreparedJob {
    let data: Data
    let sha256: String

    init(_ request: LabelRequest) throws {
        let landscape = try Renderer.render(request)
        data = try JobEncoder.encode(raster: landscape.clockwise())
        sha256 = data.sha256
    }

    var fields: [String: JSONValue] { ["job_bytes": .integer(data.count), "sha256": .string(sha256)] }
}
