import Foundation
import Darwin

let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("RF-snapshots-\(UUID().uuidString)")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }
let source = root.appendingPathComponent("source")
let content = Data(repeating: 0x61, count: 3 * 1024 * 1024 + 7)
try content.write(to: source)
func rejects(_ name: String, _ body: () throws -> Void) {
    do { try body(); fatalError("Expected rejection: \(name)") } catch {}
}
let cloned = root.appendingPathComponent("cloned")
let usedClone = try copyUploadSnapshot(source, to: cloned)
try Data("changed".utf8).write(to: source)
let clonedData = try Data(contentsOf: cloned)
precondition(clonedData == content, "source edits cannot alter snapshot")
let permissions = try fm.attributesOfItem(atPath: cloned.path)[.posixPermissions] as! NSNumber
precondition(permissions.intValue == 0o600)
try content.write(to: source)
let streamed = root.appendingPathComponent("streamed")
var progress: [UInt64] = []
let streamedClone = try copyUploadSnapshot(source, to: streamed, preferClone: false) { count, total in
    precondition(total == UInt64(content.count)); progress.append(count)
}
precondition(!streamedClone && progress == progress.sorted() && progress.last == UInt64(content.count))
let streamedData = try Data(contentsOf: streamed)
precondition(streamedData == content)
rejects("existing destination") { try copyUploadSnapshot(source, to: cloned) }
let existingData = try Data(contentsOf: cloned)
precondition(existingData == content)
let cancelled = root.appendingPathComponent("cancelled")
var stop = false
rejects("mid-copy cancellation") {
    try copyUploadSnapshot(source, to: cancelled, preferClone: false, check: {
        if stop { throw RemoteError("cancelled") }
    }) { count, _ in if count > 0 { stop = true } }
}
precondition(!fm.fileExists(atPath: cancelled.path))
let changed = root.appendingPathComponent("changed")
var mutated = false
rejects("source changes during streaming") {
    try copyUploadSnapshot(source, to: changed, preferClone: false) { count, _ in
        if count > 0 && !mutated {
            mutated = true
            let handle = try! FileHandle(forWritingTo: source)
            handle.write(Data([0x62])); handle.closeFile()
        }
    }
}
precondition(!fm.fileExists(atPath: changed.path))
let link = root.appendingPathComponent("link")
try fm.createSymbolicLink(at: link, withDestinationURL: source)
rejects("symlink") { try copyUploadSnapshot(link, to: changed) }
let fifo = root.appendingPathComponent("fifo")
precondition(mkfifo(fifo.path, 0o600) == 0)
rejects("FIFO without blocking") { try copyUploadSnapshot(fifo, to: changed) }
let empty = root.appendingPathComponent("empty")
try Data().write(to: empty)
try copyUploadSnapshot(empty, to: changed, preferClone: false)
let emptyData = try Data(contentsOf: changed)
precondition(emptyData.isEmpty)
// Compare the former three full reads + copy against the new snapshot path on this volume.
let large = root.appendingPathComponent("large")
fm.createFile(atPath: large.path, contents: nil)
let handle = try FileHandle(forWritingTo: large)
let block = Data(repeating: 0x5a, count: 1024 * 1024)
for _ in 0..<256 { handle.write(block) }
handle.closeFile()
let old = root.appendingPathComponent("old")
let oldStart = Date()
let before = try localFingerprint(large)
try fm.copyItem(at: large, to: old)
let copyHash = try localFingerprint(old), after = try localFingerprint(large)
precondition(before == copyHash && before == after)
let oldSeconds = Date().timeIntervalSince(oldStart)
let newStart = Date()
let largeCloned = try copyUploadSnapshot(large, to: root.appendingPathComponent("fast"))
let newSeconds = Date().timeIntervalSince(newStart)
let fallbackStart = Date()
try copyUploadSnapshot(large, to: root.appendingPathComponent("fallback"), preferClone: false)
print(String(format: "PASS: snapshot isolation, permissions, single-pass fallback, progress, cancellation cleanup, concurrent edits, existing destination, symlink/FIFO, empty file; 256 MiB old=%.3fs new=%.3fs fallback=%.3fs clone=%@/%@", oldSeconds, newSeconds, Date().timeIntervalSince(fallbackStart), String(usedClone), String(largeCloned)))
