import Foundation
import UIKit

enum AppStorageLocation {
    @MainActor static var localizedFilesPath: String {
        let deviceRoot = UIDevice.current.userInterfaceIdiom == .pad
            ? L10n.string("我的 iPad")
            : L10n.string("我的 iPhone")
        return "\(deviceRoot) > Whisper"
    }

    @MainActor static func localizedFilesPath(relativePath: String) -> String {
        guard !relativePath.isEmpty else { return localizedFilesPath }
        return "\(localizedFilesPath) > \(relativePath)"
    }
    static var applicationSupportDirectory: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Whisper", isDirectory: true)
    }

    static var videoThumbnailDirectory: URL {
        FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Whisper/VideoThumbnails", isDirectory: true)
    }

    static func ensureDirectory(for fileURL: URL) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    static func ensureDirectory(_ directoryURL: URL) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
    }
}
