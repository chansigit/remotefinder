import Foundation
import Darwin

// Pin the source inode; clone on APFS, stream once across volumes/other file systems.
@discardableResult
func copyUploadSnapshot(_ source: URL, to target: URL, preferClone: Bool = true,
                        check: () throws -> Void = {}, progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> Bool {
    try check()
    let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard input >= 0 else { throw RemoteError("无法读取上传来源：\(source.lastPathComponent)") }
    defer { Darwin.close(input) }
    var before = stat()
    guard fstat(input, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_size >= 0 else {
        throw RemoteError("上传来源必须是普通文件，不支持符号链接或特殊文件。")
    }
    let size = UInt64(before.st_size)
    progress(0, size)
    var created = false
    do {
        let cloned = preferClone && fclonefileat(input, AT_FDCWD, target.path, UInt32(CLONE_NOOWNERCOPY)) == 0
        if cloned {
            created = true
            guard chmod(target.path, 0o600) == 0 else { throw RemoteError("无法设置上传副本权限。") }
        } else {
            let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard output >= 0 else { throw RemoteError("无法创建上传副本：\(String(cString: strerror(errno)))") }
            created = true
            defer { Darwin.close(output) }
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            var completed: UInt64 = 0
            while completed < size {
                try check()
                let count = Darwin.read(input, &buffer, Int(min(UInt64(buffer.count), size - completed)))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw RemoteError("读取上传来源失败或文件长度发生变化。") }
                var written = 0
                try buffer.withUnsafeBytes { bytes in
                    while written < count {
                        try check()
                        let result = Darwin.write(output, bytes.baseAddress!.advanced(by: written), count - written)
                        if result < 0 && errno == EINTR { continue }
                        guard result > 0 else { throw RemoteError("写入上传副本失败：\(String(cString: strerror(errno)))") }
                        written += result
                    }
                }
                completed += UInt64(count); progress(completed, size)
            }
            guard fsync(output) == 0 else { throw RemoteError("无法保存上传副本。") }
        }
        try check()
        var after = stat(), pathState = stat()
        guard fstat(input, &after) == 0, lstat(source.path, &pathState) == 0,
              after.st_dev == pathState.st_dev, after.st_ino == pathState.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw RemoteError("文件在准备时发生变化，请保存完成后重试：\(source.lastPathComponent)")
        }
        progress(size, size)
        return cloned
    } catch {
        if created { try? FileManager.default.removeItem(at: target) }
        throw error
    }
}
