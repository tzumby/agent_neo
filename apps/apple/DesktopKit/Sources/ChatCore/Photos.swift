import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Photos attached to a message (docs/photos.md). Each one is shrunk and
/// re-encoded on the device before it's uploaded, as the web app does: a
/// JPEG the model reads without resizing it again (about 1,600 tokens), and
/// none of the camera's metadata, such as where it was taken, goes along.
public enum Photos {
    /// The most photos one message takes (agentd's photos::PER_MESSAGE).
    public static let perMessage = 8
    /// Claude reads an image up to this long side and area without shrinking it.
    static let longSide = 1568.0
    static let area = 1_150_000.0
    static let quality = 0.85

    public enum Failure: Error, LocalizedError {
        case unreadable
        public var errorDescription: String? {
            "Couldn't read that image: send a JPEG, PNG or HEIC photo."
        }
    }

    /// The size a photo is sent at: within `longSide` and `area`, never enlarged.
    public static func fit(width: Int, height: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let w = Double(width)
        let h = Double(height)
        let scale = min(1, longSide / max(w, h), (area / (w * h)).squareRoot())
        // Down, so the area stays within it.
        return (max(1, Int((w * scale).rounded(.down))), max(1, Int((h * scale).rounded(.down))))
    }

    /// Any image the system reads (HEIC, JPEG, PNG…), upright, as the JPEG to upload.
    public static func jpeg(from data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        else { throw Failure.unreadable }
        // Orientations 5–8 turn the picture a quarter: its upright sides swap.
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let (width, height) = orientation >= 5 ? (pixelHeight, pixelWidth) : (pixelWidth, pixelHeight)
        let target = fit(width: width, height: height)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,  // upright
            kCGImageSourceThumbnailMaxPixelSize: max(target.width, target.height),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw Failure.unreadable
        }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure.unreadable }
        // Only the quality: no EXIF, GPS or other metadata is copied over.
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable }
        return out as Data
    }
}
