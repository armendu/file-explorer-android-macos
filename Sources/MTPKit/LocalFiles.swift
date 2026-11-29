import CoreServices
import Foundation

public enum LocalFiles {
    public static let temporaryDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("AndroidExplorer", isDirectory: true)

    public static func clearTemporaryFiles() {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    /// True for anything at `path`, including a symlink whose target is missing.
    static func itemExists(atPath path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Tags a file from the device so Gatekeeper checks it before it can run.
    public static func markQuarantined(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Android Explorer",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        try? target.setResourceValues(values)
    }
}

public struct PlannedDownload: Sendable {
    public let object: MTPObject
    public let destination: URL
}

public struct DownloadPlan: Sendable {
    public var roots: [URL] = []
    public var folders: [URL] = []
    public var files: [PlannedDownload] = []
}

public struct PlannedUpload: Sendable {
    public let source: URL
    /// Path components relative to the upload destination; the first is the top-level item.
    public let path: [String]
    public let isFolder: Bool
    public let size: UInt64
}

public enum TransferPlanner {
    /// Unique Mac paths inside `folder`; each object is visited once, so folder cycles can't loop.
    public static func download(_ roots: [MTPObject], into folder: URL,
                                children: @Sendable (MTPObject) async throws -> [MTPObject]) async throws -> DownloadPlan {
        let base = folder.standardizedFileURL
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        var plan = DownloadPlan()
        var visited = Set<UInt32>()
        var claimed = Set<String>()

        func claim(_ object: MTPObject, in directory: URL) throws -> URL {
            let name = FileName.unique(FileName.sanitized(object.name), isFolder: object.isFolder) { candidate in
                let path = directory.appendingPathComponent(candidate).path
                return claimed.contains(FileName.matchKey(path)) || LocalFiles.itemExists(atPath: path)
            }
            let url = directory.appendingPathComponent(name).standardizedFileURL
            guard url.path.hasPrefix(basePrefix) else {
                throw MTPError.invalidName("Refusing to write “\(object.name)” outside the chosen folder.")
            }
            claimed.insert(FileName.matchKey(url.path))
            return url
        }

        var queue: [(MTPObject, URL)] = []
        for root in roots where visited.insert(root.id).inserted {
            let url = try claim(root, in: base)
            plan.roots.append(url)
            queue.append((root, url))
        }
        var index = 0
        while index < queue.count {
            let (object, url) = queue[index]
            index += 1
            guard object.isFolder else {
                plan.files.append(PlannedDownload(object: object, destination: url))
                continue
            }
            plan.folders.append(url)
            for child in try await children(object) where visited.insert(child.id).inserted {
                queue.append((child, try claim(child, in: url)))
            }
        }
        return plan
    }

    /// Device names for each planned item: cleaned up, unique within each folder and against `existing`.
    public static func deviceNames(for plan: [PlannedUpload], existing: [String]) throws -> [String] {
        var taken: [[String]: Set<String>] = [[]: Set(existing.map(FileName.matchKey))]
        return try plan.map { item in
            let parent = Array(item.path.dropLast())
            let base = FileName.truncated(FileName.sanitized(item.path.last ?? ""), toBytes: FileName.maxDeviceBytes)
            let name = FileName.unique(base, isFolder: item.isFolder, limit: FileName.maxDeviceBytes) {
                taken[parent, default: []].contains(FileName.matchKey($0))
            }
            taken[parent, default: []].insert(FileName.matchKey(name))
            if let problem = FileName.deviceNameProblem(name) { throw MTPError.invalidName(problem) }
            return name
        }
    }

    /// Lists Mac files and folders to send, parents first. Skips symlinks inside folders and .DS_Store.
    public static func upload(_ urls: [URL]) throws -> [PlannedUpload] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        var result: [PlannedUpload] = []

        func visit(_ url: URL, path: [String]) throws {
            guard url.lastPathComponent != ".DS_Store" else { return }
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true { return }
            if values.isDirectory == true {
                result.append(PlannedUpload(source: url, path: path, isFolder: true, size: 0))
                let contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
                for child in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    try visit(child, path: path + [child.lastPathComponent])
                }
            } else if values.isRegularFile == true {
                result.append(PlannedUpload(source: url, path: path, isFolder: false, size: UInt64(values.fileSize ?? 0)))
            }
        }

        for url in urls {
            let resolved = url.resolvingSymlinksInPath()
            try visit(resolved, path: [resolved.lastPathComponent])
        }
        return result
    }
}
