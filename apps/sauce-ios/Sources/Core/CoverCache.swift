import ImageIO
import UIKit

actor CoverCache {
    private let images = NSCache<NSString, UIImage>()

    init() {
        images.totalCostLimit = 32 * 1024 * 1024
        images.countLimit = 200
    }

    func image(for asset: FfiSauceAsset, pixels: Int, core: SauceCore) -> UIImage? {
        let key = "\(asset.blake3Hash)-\(pixels)" as NSString
        if let image = images.object(forKey: key) { return image }
        guard !Task.isCancelled, asset.hasCover || asset.source == .synced else { return nil }
        // A smoke sender may not have probed the embedded cover.
        let data = try? FilesBookmarkManager.withFileAccess(asset.filePath) {
            try core.readCoverArt(audioPath: asset.filePath)
        }
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        guard let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = UIImage(cgImage: bitmap)
        images.setObject(image, forKey: key, cost: bitmap.bytesPerRow * bitmap.height)
        return image
    }
}
