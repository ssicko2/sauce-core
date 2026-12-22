import ImageIO
import UIKit

actor CoverCache {
    private let images = NSCache<NSString, Entry>()

    init() {
        images.totalCostLimit = 32 * 1024 * 1024
        images.countLimit = 200
    }

    func removeAll() { images.removeAllObjects() }

    func invalidate(_ id: String) {
        for size in [160, 1080, 1100] { images.removeObject(forKey: "\(id)-\(size)" as NSString) }
    }

    private final class Entry: NSObject {
        let image: UIImage
        let digest: String
        init(image: UIImage, digest: String) {
            self.image = image
            self.digest = digest
        }
    }

    func image(for asset: FfiSauceAsset, pixels: Int, core: SauceCore) -> UIImage? {
        let key = "\(asset.sauceId)-\(pixels)" as NSString
        if let hit = images.object(forKey: key), hit.digest == asset.blake3Hash { return hit.image }
        guard !Task.isCancelled, asset.hasCover || asset.source == .synced else { return nil }
        // A smoke sender may not have probed the embedded cover.
        let data = try? FilesBookmarkManager.withScopedAccess(for: asset.filePath) {
            try core.readCoverArt(audioPath: asset.filePath)
        }
        guard let data, let bitmap = Self.thumbnail(data, pixels: pixels) else { return nil }
        let image = UIImage(cgImage: bitmap)
        images.setObject(Entry(image: image, digest: asset.blake3Hash), forKey: key,
                         cost: bitmap.bytesPerRow * bitmap.height)
        return image
    }

    // ImageIO understands HEIC and applies the camera orientation. Hand Rust
    // a bounded, lossless intermediate for its square crop and JPEG encode.
    static func prepareForEmbedding(_ data: Data) throws -> (UIImage, Data) {
        guard let bitmap = thumbnail(data, pixels: 2048) else { throw CocoaError(.fileReadCorruptFile) }
        let image = UIImage(cgImage: bitmap)
        guard let bytes = image.pngData() else { throw CocoaError(.fileReadCorruptFile) }
        return (image, bytes)
    }

    private static func thumbnail(_ data: Data, pixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
