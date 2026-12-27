import BerryDriverKit
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import BerryUI

/// What the Image tab of the cell viewer decodes, and what it only names.
@Suite("Pictures in binary cells")
@MainActor
struct CellPictureTests {
    private static func file(_ type: String, width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        return try file(type, of: try #require(context.makeImage()))
    }

    private static func file(_ type: String, of image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The checksum of a PNG chunk
    /// (https://www.w3.org/TR/png-3/#samplecrccode).
    private static func checksum(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
        }
        return ~crc
    }

    private static func bigEndian(_ number: UInt32) -> Data {
        withUnsafeBytes(of: number.bigEndian) { Data($0) }
    }

    /// A white picture with one bit for each pixel, so that a large one takes
    /// little memory.
    private static func blank(side: Int) throws -> Data {
        let bytesPerRow = (side + 7) / 8
        let provider = try #require(CGDataProvider(data: Data(repeating: 0xFF, count: bytesPerRow * side) as CFData))
        let image = CGImage(
            width: side, height: side, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
        return try file("public.png", of: try #require(image))
    }

    /// A small PNG whose header declares `side` pixels each way. The size is
    /// in bytes 16 to 23 and the checksum of the chunk in 29 to 32.
    private static func declaring(side: UInt32) throws -> Data {
        var data = try file("public.png", width: 4, height: 4)
        data.replaceSubrange(16..<24, with: bigEndian(side) + bigEndian(side))
        data.replaceSubrange(29..<33, with: bigEndian(checksum(data.subdata(in: 12..<29))))
        return data
    }

    @Test(arguments: [
        ("public.png", "PNG"), ("public.jpeg", "JPEG"), ("com.compuserve.gif", "GIF"),
        ("public.tiff", "TIFF"), ("com.microsoft.bmp", "BMP"),
    ])
    func aPictureIsShown(type: String, format: String) async throws {
        let data = try Self.file(type, width: 30, height: 20)
        #expect(CellPicture.header(of: data) == CellPicture.Header(format: format, width: 30, height: 20))
        guard case .picture(let image) = CellPicture.read(data) else {
            Issue.record("\(format) is not shown")
            return
        }
        #expect(image.width == 30 && image.height == 20)
        let found = await CellViewerSheet.tabs(for: .bytes(data), isJSONColumn: false)
        #expect(found.tabs == [.hex, .image] && found.first == .hex)
    }

    @Test func aLongPictureIsReduced() throws {
        let data = try Self.file("public.png", width: 5000, height: 10)
        guard case .picture(let image) = CellPicture.read(data) else {
            Issue.record("not shown")
            return
        }
        #expect(image.width == CellPicture.longestSide)
    }

    @Test func aPictureWithTooManyPixelsIsNamedAndNotDecoded() throws {
        let data = try Self.blank(side: 9_000)
        #expect(data.count < 100_000)
        guard case .tooLarge(let header) = CellPicture.read(data) else {
            Issue.record("\(String(describing: CellPicture.read(data)))")
            return
        }
        #expect(header == CellPicture.Header(format: "PNG", width: 9_000, height: 9_000))
    }

    /// ImageIO of macOS 27 names no size for a PNG with far fewer bytes than
    /// the declared size needs, and it is then no picture.
    @Test func aPictureWithoutItsPixelsIsNotDecoded() throws {
        switch CellPicture.read(try Self.declaring(side: 50_000)) {
        case nil, .tooLarge: break
        case let other?: Issue.record("\(other)")
        }
    }

    @Test(arguments: [
        "%PDF-1.7\n1 0 obj", "<svg xmlns=\"http://www.w3.org/2000/svg\"/>", "BMnot a picture", "GIF89a", "RIFF0000WAVE", "",
    ])
    func otherDataHasOnlyTheHexTab(text: String) async {
        #expect(CellPicture.header(of: Data(text.utf8)) == nil)
        #expect(await CellViewerSheet.tabs(for: .bytes(Data(text.utf8)), isJSONColumn: false).tabs == [.hex])
    }
}
