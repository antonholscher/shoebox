import AVFoundation
import BackupCore
import ImageIO
import UIKit

/// Loads pictures from the drive for browsing. Files are read, never mapped into memory: a mapped file
/// crashes the app when the cable is pulled. Nothing is stored on the phone.
@MainActor
final class DriveImages {
    static let shared = DriveImages()
    private let cache = NSCache<NSString, UIImage>()
    private let lanes = Lanes(4)
    private let fullLanes = Lanes(2)

    private init() { cache.totalCostLimit = 150_000_000 }

    func cached(_ item: GalleryItem) -> UIImage? { cache.object(forKey: key(item)) }

    func thumbnail(_ item: GalleryItem, on drive: ConnectedDrive) async -> UIImage? {
        if let known = cached(item) { return known }
        await lanes.enter()
        // Scrolled past while waiting.
        let image = Task.isCancelled ? nil : await Self.load(item, on: drive, pixels: 400)
        await lanes.leave()
        if let image { cache.setObject(image, forKey: key(item), cost: Int(image.size.width * image.size.height * 4)) }
        return image
    }

    /// Not kept: one picture takes about 30 MB.
    func full(_ item: GalleryItem, on drive: ConnectedDrive) async -> UIImage? {
        await fullLanes.enter()
        let image = Task.isCancelled ? nil : await Self.load(item, on: drive, pixels: 3000)
        await fullLanes.leave()
        return image
    }

    /// For playing. A movie file can point at other files or addresses; those are never followed.
    nonisolated static func movie(_ file: FileRecord, on drive: ConnectedDrive) -> AVURLAsset {
        AVURLAsset(url: drive.folder.appendingPathComponent(file.path.text), options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
    }

    private func key(_ item: GalleryItem) -> NSString { item.file.sha256 as NSString }

    private nonisolated static func load(_ item: GalleryItem, on drive: ConnectedDrive, pixels: Int) async -> UIImage? {
        // Holds on to iOS's permission for the drive.
        defer { withExtendedLifetime(drive) {} }
        if item.isVideo {
            let generator = AVAssetImageGenerator(asset: movie(item.file, on: drive))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: pixels, height: pixels)
            return (try? await generator.image(at: .zero)).map { UIImage(cgImage: $0.image) }
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: autoreleasepool { decode(item.file, on: drive, pixels: pixels) })
            }
        }
    }

    private nonisolated static func decode(_ file: FileRecord, on drive: ConnectedDrive, pixels: Int) -> UIImage? {
        guard file.bytes < 400_000_000, let data = try? drive.backup.volume.read(file.path),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        func picture(_ when: CFString) -> CGImage? {
            CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), [
                when: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels
            ] as [CFString: Any] as CFDictionary)
        }
        if pixels <= 400, let small = picture(kCGImageSourceCreateThumbnailFromImageIfAbsent), max(small.width, small.height) >= 300 {
            return UIImage(cgImage: small)
        }
        // The small picture stored in many JPEGs is too coarse.
        return picture(kCGImageSourceCreateThumbnailFromImageAlways).map { UIImage(cgImage: $0) }
    }
}

/// Lets a few loads run at once. The newest goes first, because that is what is on screen.
private actor Lanes {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ count: Int) { free = count }

    func enter() async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if let next = waiting.popLast() { next.resume() } else { free += 1 }
    }
}
