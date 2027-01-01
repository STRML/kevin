import Foundation

/// App-owned temporary copies: readable only while the device is unlocked and
/// kept out of backups.
enum ProtectedStorage {
    static func ensureDirectory(_ directory: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete])
        try excludeFromBackup(directory)
    }

    static func protectFile(_ url: URL, fileManager: FileManager) throws {
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: url.path)
        try excludeFromBackup(url)
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
    }
}

/// A preparer that writes into a per-launch directory under its own root, and
/// removes what earlier launches left there.
protocol LaunchScopedTemporaryStore {
    static var rootDirectory: URL { get }
    static var launchDirectoryName: String { get }
}

extension LaunchScopedTemporaryStore {
    static func cleanupRemnants(
        in directory: URL,
        preserving preservedName: String? = nil,
        fileManager: FileManager = .default
    ) throws {
        guard fileManager.fileExists(atPath: directory.path) else { return }
        for url in try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        {
            if let preservedName, url.lastPathComponent == preservedName { continue }
            try fileManager.removeItem(at: url)
        }
    }

    static func cleanupRemnants(fileManager: FileManager = .default) throws {
        try cleanupRemnants(
            in: rootDirectory,
            preserving: launchDirectoryName,
            fileManager: fileManager)
    }
}
