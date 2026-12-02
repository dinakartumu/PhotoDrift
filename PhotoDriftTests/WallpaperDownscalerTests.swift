import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PhotoDrift

struct WallpaperDownscalerTests {
    private let retina = CGSize(width: 3024, height: 1964)

    private func jpeg(width: Int, height: Int, orientation: Int = 1) throws -> Data {
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func pixelSize(of data: Data) throws -> CGSize {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try #require(props[kCGImagePropertyPixelWidth] as? Int)
        let height = try #require(props[kCGImagePropertyPixelHeight] as? Int)
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    @Test func largeImageShrinksButStillCoversTheScreen() throws {
        let data = try jpeg(width: 6000, height: 4000)
        let size = try pixelSize(of: try #require(WallpaperDownscaler.downscaled(imageData: data, toCover: [retina])))
        #expect(size.width >= retina.width && size.height >= retina.height)
        #expect(size.width < 6000)
        #expect(abs(size.width / size.height - 1.5) < 0.01)
    }

    @Test func imageNoLargerThanTheScreenIsLeftAlone() throws {
        #expect(WallpaperDownscaler.downscaled(imageData: try jpeg(width: 1920, height: 1080), toCover: [retina]) == nil)
        #expect(WallpaperDownscaler.downscaled(imageData: Data("not an image".utf8), toCover: [retina]) == nil)
    }

    @Test func largestScreenDecidesTheSize() {
        let image = CGSize(width: 8000, height: 4500)
        let small = WallpaperDownscaler.targetMaxPixelSize(imageSize: image, toCover: [CGSize(width: 1920, height: 1080)])
        let both = WallpaperDownscaler.targetMaxPixelSize(
            imageSize: image, toCover: [CGSize(width: 1920, height: 1080), CGSize(width: 5120, height: 2880)])
        #expect(small == 1920)
        #expect(both == 5120)
    }

    @Test func rotatedPortraitPhotoKeepsItsOrientation() throws {
        // Stored landscape, displayed portrait (EXIF 6 = rotate 90° clockwise).
        let data = try jpeg(width: 6000, height: 4000, orientation: 6)
        let size = try pixelSize(of: try #require(WallpaperDownscaler.downscaled(imageData: data, toCover: [retina])))
        #expect(size.height > size.width)
        #expect(size.width >= retina.width && size.height >= retina.height)
    }
}
