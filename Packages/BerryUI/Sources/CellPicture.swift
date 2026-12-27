import CoreGraphics
import Foundation
import ImageIO

/// The picture a binary value holds, for the cell viewer.
///
/// The bytes come from a database, and a few of them can declare a picture of
/// any size. So the format and the size are read from the header first, only
/// the formats of the list are handed to a decoder, and what is decoded is a
/// reduced picture of at most `longestSide`.
enum CellPicture: @unchecked Sendable {
    case picture(CGImage)
    /// Has more pixels than are decoded here.
    case tooLarge(Header)
    case damaged(Header)

    struct Header: Equatable, Sendable {
        /// The name of the format, the same in every language.
        var format: String
        var width: Int
        var height: Int
    }

    /// Two pixels for each point of the viewer, and some to spare.
    static let longestSide = 2048
    /// A photo of 48 megapixels is shown. A decoder takes at least four bytes
    /// for a pixel, 256 MB for this many.
    static let mostPixels = 64_000_000

    /// The header of a picture in one of the formats of the list, nil for any
    /// other data. Decodes no pixel.
    static func header(of data: Data) -> Header? { opened(data)?.header }

    /// Nil for data that is no picture. Takes as long as the decoder does, so
    /// it does not belong on the main thread.
    static func read(_ data: Data) -> CellPicture? {
        guard let (source, index, header) = opened(data) else { return nil }
        let (pixels, isMore) = header.width.multipliedReportingOverflow(by: header.height)
        guard !isMore, pixels <= mostPixels else { return .tooLarge(header) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longestSide,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
            return .damaged(header)
        }
        return .picture(image)
    }

    private static func opened(_ data: Data) -> (source: CGImageSource, index: Int, header: Header)? {
        guard let format = Format(startOf: data) else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String?, format.types.contains(type) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        return (source, index, Header(format: format.rawValue, width: width, height: height))
    }

    /// The formats that are shown, told apart by their first bytes, so that no
    /// other decoder of the system sees the data.
    private enum Format: String {
        case png = "PNG", jpeg = "JPEG", gif = "GIF", webp = "WebP", heic = "HEIC", tiff = "TIFF", bmp = "BMP"

        init?(startOf data: Data) {
            let start = Array(data.prefix(12))
            func has(_ text: String, at offset: Int = 0) -> Bool {
                start.dropFirst(offset).starts(with: Array(text.utf8))
            }
            if start.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
                self = .png
            } else if start.starts(with: [0xFF, 0xD8, 0xFF]) {
                self = .jpeg
            } else if has("GIF87a") || has("GIF89a") {
                self = .gif
            } else if has("RIFF"), has("WEBP", at: 8) {
                self = .webp
            } else if has("ftyp", at: 4), ["heic", "heix", "heim", "heis", "mif1"].contains(where: { has($0, at: 8) }) {
                self = .heic
            } else if start.starts(with: [0x49, 0x49, 0x2A, 0x00]) || start.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
                self = .tiff
            } else if has("BM") {
                self = .bmp
            } else {
                return nil
            }
        }

        /// What ImageIO calls the format. Camera raw files start like TIFF
        /// and have types of their own.
        var types: [String] {
            switch self {
            case .png: ["public.png"]
            case .jpeg: ["public.jpeg"]
            case .gif: ["com.compuserve.gif"]
            case .webp: ["org.webmproject.webp"]
            case .heic: ["public.heic", "public.heif"]
            case .tiff: ["public.tiff"]
            case .bmp: ["com.microsoft.bmp"]
            }
        }
    }
}
