import Foundation

// Enumerate without following links, with the same bounds as recursive downloads.
struct UploadTree {
    struct Entry: Equatable {
        let relative: String
        let directory: Bool
        let size: UInt64
    }
    var entries: [Entry] = []
    var total: UInt64 = 0
    init(_ root: URL, check: () throws -> Void = {}) throws {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let rootValues = try URL(fileURLWithPath: root.path).resourceValues(forKeys: keys)
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw RemoteError("请选择普通文件夹，不支持符号链接。") }
        var pathBytes = 0
        func scan(_ folder: URL, _ prefix: String, _ depth: Int) throws {
            try check()
            guard depth < 128 else { throw RemoteError("文件夹超过 128 层，请分批上传。") }
            for url in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try check()
                let name = url.lastPathComponent
                guard RemoteEntry.isSafeName(name) else { throw RemoteError("文件名无效：\(name)") }
                let relative = prefix.isEmpty ? name : prefix + "/" + name
                pathBytes += relative.utf8.count
                guard entries.count < 200000, pathBytes <= 64 * 1024 * 1024 else { throw RemoteError("文件夹超过 20 万项或路径记录过大，请分批上传。") }
                let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
                    throw RemoteError("文件夹包含符号链接或特殊文件，未上传：\(relative)")
                }
                let isDirectory = values.isDirectory == true
                let size = isDirectory ? 0 : UInt64(max(0, values.fileSize ?? 0))
                let sum = total.addingReportingOverflow(size)
                guard !sum.overflow else { throw RemoteError("上传总大小超出支持范围。") }
                total = sum.partialValue
                entries.append(Entry(relative: relative, directory: isDirectory, size: size))
                if isDirectory { try scan(url, relative, depth + 1) }
            }
        }
        try scan(root, "", 0)
    }
}
