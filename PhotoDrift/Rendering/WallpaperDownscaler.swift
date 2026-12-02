import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// WallpaperImageExtension keeps decoded wallpapers resident, so pixels beyond the
/// screen's cost memory without improving the picture.
nonisolated enum WallpaperDownscaler {
    /// Returns JPEG data no larger than needed to cover every screen in `screenSizes`
    /// (pixels), or nil when the image is already small enough or cannot be decoded.
    static func downscaled(imageData: Data, toCover screenSizes: [CGSize]) -> Data? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue
        else { return nil }

        // EXIF orientations 5–8 swap the axes the screen will see.
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let imageSize = orientation >= 5
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
        guard let maxPixelSize = targetMaxPixelSize(imageSize: imageSize, toCover: screenSizes) else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// The longest side that still covers the largest screen, or nil if no reduction is needed.
    static func targetMaxPixelSize(imageSize: CGSize, toCover screenSizes: [CGSize]) -> Int? {
        guard imageSize.width > 0, imageSize.height > 0 else { return nil }
        let scale = screenSizes
            .map { max($0.width / imageSize.width, $0.height / imageSize.height) }
            .max() ?? 1
        guard scale < 1 else { return nil }
        return Int((max(imageSize.width, imageSize.height) * scale).rounded(.up))
    }
}
