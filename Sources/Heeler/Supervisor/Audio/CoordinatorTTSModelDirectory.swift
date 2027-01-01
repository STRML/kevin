import Foundation

/// Where an on-device TTS model lives: a backup-excluded directory holding a
/// ready marker once the download finished.
struct CoordinatorTTSModelDirectory {
    private let override: URL?
    private let folder: String
    private let readyMarkerFilename: String
    private var counted: (root: URL, bytes: Int64)?

    init(override: URL?, folder: String, readyMarkerFilename: String) {
        self.override = override
        self.folder = folder
        self.readyMarkerFilename = readyMarkerFilename
    }

    static func defaultRoot(folder: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Heeler", isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
    }

    var root: URL? {
        override ?? Self.defaultRoot(folder: folder)
    }

    var installedRoot: URL? {
        mutating get { installed()?.root }
    }

    /// Caches the count, so `prewarm()` and `synthesize()` do not enumerate
    /// thousands of `.mlmodelc` files on every call.
    mutating func installed() -> (root: URL, bytes: Int64)? {
        guard let root, FileManager.default.fileExists(atPath: marker(in: root).path) else {
            counted = nil
            return nil
        }
        if let counted, counted.root == root, counted.bytes > 1024 { return counted }
        let bytes = Self.byteCount(at: root)
        guard bytes > 1024 else { return nil }
        counted = (root, bytes)
        return counted
    }

    mutating func didInstall(at root: URL, bytes: Int64) {
        counted = (root, bytes)
    }

    func marker(in root: URL) -> URL {
        root.appendingPathComponent(readyMarkerFilename)
    }

    static func prepare(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    mutating func remove() throws {
        counted = nil
        guard let root, FileManager.default.fileExists(atPath: root.path) else { return }
        try FileManager.default.removeItem(at: root)
    }

    static func byteCount(at root: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                values.isRegularFile == true,
                let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }

    static func milliseconds(_ duration: Duration) -> Double {
        duration / .milliseconds(1)
    }
}
