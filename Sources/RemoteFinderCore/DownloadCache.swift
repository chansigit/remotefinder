import Foundation

struct DownloadCache {
    let root: URL
    static var standard: DownloadCache {
        DownloadCache(root: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("RemoteFinder", isDirectory: true))
    }
    private func contents() throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw RemoteError("缓存目录是符号链接，不能安全清理。")
        }
        return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    }
    func size() throws -> Int64 {
        _ = try contents()
        guard FileManager.default.fileExists(atPath: root.path) else { return 0 }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .fileAllocatedSizeKey]
        var failure: Error?
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in failure = error; return false }) else {
            throw RemoteError("无法读取缓存目录。")
        }
        var bytes: Int64 = 0
        for case let url as URL in files {
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true { files.skipDescendants(); continue }
            if values.isDirectory != true { bytes += Int64(values.fileAllocatedSize ?? 0) }
        }
        if let failure = failure { throw failure }
        return bytes
    }
    func clear() throws {
        for url in try contents() { try FileManager.default.removeItem(at: url) }
    }
}
