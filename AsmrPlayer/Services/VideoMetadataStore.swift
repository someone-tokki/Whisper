import AVFoundation
import CryptoKit
import Foundation
import UIKit

struct VideoMetadata: Equatable, Sendable {
    var duration: TimeInterval?
    var thumbnailURL: URL?
}

private struct GeneratedVideoMetadata: Sendable {
    let metadata: VideoMetadata
    let thumbnailData: Data?
}

@MainActor
final class VideoMetadataStore: ObservableObject {
    static let shared = VideoMetadataStore()

    @Published private(set) var cache: [URL: VideoMetadata] = [:]

    private let fileManager = FileManager.default
    private let thumbnailDirectory: URL
    private var loading: Set<URL> = []
    private let imageCache = NSCache<NSURL, UIImage>()

    private init() {
        thumbnailDirectory = AppStorageLocation.videoThumbnailDirectory
    }

    func metadata(for url: URL) -> VideoMetadata? {
        cache[url]
    }

    func loadIfNeeded(for url: URL) {
        guard MediaLibrary.isVideo(url), cache[url] == nil, !loading.contains(url) else { return }
        loading.insert(url)
        let thumbnailDirectory = self.thumbnailDirectory
        Task {
            let generated = await Task.detached(priority: .utility) {
                await Self.generateMetadata(for: url, thumbnailDirectory: thumbnailDirectory)
            }.value

            if let thumbnailURL = generated.metadata.thumbnailURL,
               let thumbnailData = generated.thumbnailData,
               let image = UIImage(data: thumbnailData) {
                imageCache.setObject(image, forKey: thumbnailURL as NSURL)
            }
            cache[url] = generated.metadata
            loading.remove(url)
        }
    }

    func remove(for url: URL) {
        cache.removeValue(forKey: url)
        let thumb = Self.thumbnailURL(for: url, directory: thumbnailDirectory)
        imageCache.removeObject(forKey: thumb as NSURL)
        try? fileManager.removeItem(at: thumb)
    }

    func cachedThumbnail(for url: URL) -> UIImage? {
        guard let thumbnailURL = cache[url]?.thumbnailURL else { return nil }
        if let cached = imageCache.object(forKey: thumbnailURL as NSURL) {
            return cached
        }
        guard let image = UIImage(contentsOfFile: thumbnailURL.path) else { return nil }
        imageCache.setObject(image, forKey: thumbnailURL as NSURL)
        return image
    }

    private static func generateMetadata(
        for url: URL,
        thumbnailDirectory: URL
    ) async -> GeneratedVideoMetadata {
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration).seconds
        let thumbnail = generateThumbnail(
            for: asset,
            sourceURL: url,
            thumbnailDirectory: thumbnailDirectory
        )
        return GeneratedVideoMetadata(
            metadata: VideoMetadata(
                duration: duration?.isFinite == true ? duration : nil,
                thumbnailURL: thumbnail.url
            ),
            thumbnailData: thumbnail.data
        )
    }

    private static func generateThumbnail(
        for asset: AVURLAsset,
        sourceURL: URL,
        thumbnailDirectory: URL
    ) -> (url: URL?, data: Data?) {
        let destination = thumbnailURL(for: sourceURL, directory: thumbnailDirectory)
        if FileManager.default.fileExists(atPath: destination.path) {
            return (destination, try? Data(contentsOf: destination))
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 420, height: 260)

        do {
            let image = try generator.copyCGImage(at: CMTime(seconds: 0.4, preferredTimescale: 600), actualTime: nil)
            let uiImage = UIImage(cgImage: image)
            guard let data = uiImage.jpegData(compressionQuality: 0.74) else { return (nil, nil) }
            try AppStorageLocation.ensureDirectory(thumbnailDirectory)
            try data.write(to: destination, options: .atomic)
            return (destination, data)
        } catch {
            return (nil, nil)
        }
    }

    private static func thumbnailURL(for url: URL, directory: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appendingPathComponent("\(digest).jpg")
    }
}
