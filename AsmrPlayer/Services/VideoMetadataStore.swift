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
    private var loading: [URL: UUID] = [:]
    private var pending: [URL] = []
    private var workers: [UUID: Task<GeneratedVideoMetadata, Never>] = [:]
    private var versions: [URL: String] = [:]
    private let imageCache = NSCache<NSURL, UIImage>()

    private init() {
        thumbnailDirectory = AppStorageLocation.videoThumbnailDirectory
    }

    func metadata(for url: URL) -> VideoMetadata? {
        cache[url]
    }

    func loadIfNeeded(for url: URL) {
        guard MediaLibrary.isVideo(url) else { return }
        let version = Self.cacheKey(url)
        if versions[url] != version { remove(for: url) }
        guard cache[url] == nil, loading[url] == nil else { return }
        let token = UUID()
        versions[url] = version
        loading[url] = token
        pending.append(url)
        startPendingJobs()
    }

    private func startPendingJobs() {
        let thumbnailDirectory = self.thumbnailDirectory
        while workers.count < 2, !pending.isEmpty {
            let url = pending.removeFirst()
            guard let token = loading[url], let version = versions[url] else { continue }
            let worker = Task.detached(priority: .utility) {
                await Self.generateMetadata(for: url, version: version, thumbnailDirectory: thumbnailDirectory)
            }
            workers[token] = worker
            Task {
                let generated = await worker.value
                workers[token] = nil
                defer { startPendingJobs() }
                guard loading[url] == token else { return }
                loading[url] = nil
                guard Self.cacheKey(url) == version else {
                    loadIfNeeded(for: url)
                    return
                }
                if let thumbnailURL = generated.metadata.thumbnailURL,
                   let thumbnailData = generated.thumbnailData,
                   let image = UIImage(data: thumbnailData) {
                    imageCache.setObject(image, forKey: thumbnailURL as NSURL)
                }
                cache[url] = generated.metadata
            }
        }
    }

    func remove(for url: URL) {
        if let token = loading.removeValue(forKey: url) {
            workers[token]?.cancel()
            pending.removeAll { $0 == url }
        }
        versions[url] = nil
        if let thumb = cache.removeValue(forKey: url)?.thumbnailURL {
            imageCache.removeObject(forKey: thumb as NSURL)
            try? fileManager.removeItem(at: thumb)
        }
    }

    func apply(_ change: LibraryChange) {
        for url in Array(versions.keys) where change.includes(url.standardizedFileURL.path) {
            remove(for: url)
        }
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

    nonisolated private static func generateMetadata(
        for url: URL,
        version: String,
        thumbnailDirectory: URL
    ) async -> GeneratedVideoMetadata {
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration).seconds
        let thumbnail = await generateThumbnail(
            for: asset,
            version: version,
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

    nonisolated private static func generateThumbnail(
        for asset: AVURLAsset,
        version: String,
        thumbnailDirectory: URL
    ) async -> (url: URL?, data: Data?) {
        guard !Task.isCancelled else { return (nil, nil) }
        let destination = thumbnailURL(for: version, directory: thumbnailDirectory)
        if FileManager.default.fileExists(atPath: destination.path) {
            return (destination, try? Data(contentsOf: destination))
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 420, height: 260)

        do {
            let image = try await generator.image(at: CMTime(seconds: 0.4, preferredTimescale: 600)).image
            try Task.checkCancellation()
            let uiImage = UIImage(cgImage: image)
            guard let data = uiImage.jpegData(compressionQuality: 0.74) else { return (nil, nil) }
            try AppStorageLocation.ensureDirectory(thumbnailDirectory)
            try data.write(to: destination, options: .atomic)
            return (destination, data)
        } catch {
            return (nil, nil)
        }
    }

    nonisolated static func cacheKey(_ url: URL) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let version = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let inode = (attributes?[.systemFileNumber] as? NSNumber)?.int64Value ?? 0
        return "\(url.standardizedFileURL.path)|\(version)|\(size)|\(inode)"
    }

    nonisolated private static func thumbnailURL(for version: String, directory: URL) -> URL {
        let digest = SHA256.hash(data: Data(version.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appendingPathComponent("\(digest).jpg")
    }
}
