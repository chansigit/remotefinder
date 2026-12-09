import Foundation
import Darwin
signal(SIGPIPE, SIG_IGN)
let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("RF-reopen-\(UUID().uuidString)")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }
func pump(_ seconds: TimeInterval) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
}
func waitFor(_ message: String, _ condition: () -> Bool) {
    let end = Date().addingTimeInterval(8)
    while !condition() && Date() < end { pump(0.01) }
    precondition(condition(), message)
}
func bytes(_ url: URL) -> Data { try! Data(contentsOf: url) }
let old = Data("<html>old</html>".utf8), new = Data("<html>new</html>".utf8)
let local = root.appendingPathComponent("index.html"), remote = root.appendingPathComponent("remote.html")
try old.write(to: local); try old.write(to: remote)
let stamp = Date(timeIntervalSince1970: 1_700_000_000)
try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: remote.path)
let state = root.appendingPathComponent("state"), connection = ConnectionProfile(host: "fixture")
let manager = TransferManager(root: state) { _, _ in SFTPClient(serverExecutable: "/usr/libexec/sftp-server") }
var items: [TransferItem] = []
manager.onChange = { items = $0 }
manager.watch(local, connection: connection, remote: remote.path, baseline: try localFingerprint(local))
waitFor("register editor") { items.count == 1 }
let id = items[0].id
func reopen() throws -> TransferItem {
    var result: Result<TransferItem, Error>?
    manager.reopen(id) { result = $0 }
    waitFor("reopen callback") { result != nil }
    return try result!.get()
}
try new.write(to: remote)
try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: remote.path)
let refreshed = try reopen()
precondition(bytes(local) == new && refreshed.local == local && refreshed.baseline == (try! localFingerprint(remote)))
precondition(refreshed.state == "watching" && refreshed.snapshot == nil)
let backups = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains(".backup-") }
precondition(backups.count == 1 && bytes(backups[0]) == old)
precondition(local.path.withCString { getxattr($0, "com.apple.quarantine", nil, 0, 0, 0) } > 0)
let inode = try fm.attributesOfItem(atPath: local.path)[.systemFileNumber] as! NSNumber
_ = try reopen()
precondition(try! fm.attributesOfItem(atPath: local.path)[.systemFileNumber] as! NSNumber == inode, "unchanged content is not rewritten")
pump(2.2)
precondition(bytes(remote) == new && items[0].snapshot == nil, "refresh must not trigger an upload")
try fm.removeItem(at: local)
_ = try reopen()
precondition(bytes(local) == new, "missing working copy is recovered")
try Data("local save".utf8).write(to: local, options: .atomic)
let dirty = try reopen()
precondition(bytes(local) == Data("local save".utf8) && dirty.detail.contains("本地修改"))
waitFor("saving after a refresh uses the new baseline") { bytes(remote) == Data("local save".utf8) && items[0].state == "watching" }
manager.shutdown(); pump(0.1)
let restored = TransferManager(root: state) { _, _ in SFTPClient(serverExecutable: "/usr/libexec/sftp-server") }
defer { restored.shutdown() }
var restoredItems: [TransferItem] = []; restored.onChange = { restoredItems = $0 }
waitFor("baseline persisted") { restoredItems.count == 1 }
precondition(restoredItems[0].baseline == (try! localFingerprint(remote)))
try new.write(to: remote)
var restoredResult: Result<TransferItem, Error>?
restored.reopen(id) { restoredResult = $0 }
waitFor("reopen after restart") { restoredResult != nil }
_ = try restoredResult!.get()
precondition(bytes(local) == new)
restored.shutdown()

// Hold the first connection so an editor save can occur while refresh is in flight.
final class Gate {
    let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func session(_: ConnectionProfile, _: Bool) -> SFTPClient {
        lock.lock(); count += 1; let first = count == 1; lock.unlock()
        if first { gate.wait() }
        return SFTPClient(serverExecutable: "/usr/libexec/sftp-server")
    }
}
func gatedCheck(_ name: String, cancel: Bool) throws {
    let gate = Gate(), folder = root.appendingPathComponent(name)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let local = folder.appendingPathComponent("index.html"), remote = folder.appendingPathComponent("server.html")
    try old.write(to: local); try new.write(to: remote)
    let manager = TransferManager(root: folder.appendingPathComponent("state"), factory: gate.session)
    defer { manager.shutdown() }
    var items: [TransferItem] = [], result: Result<TransferItem, Error>?, completions = 0
    manager.onChange = { items = $0 }
    manager.watch(local, connection: connection, remote: remote.path, baseline: try localFingerprint(local))
    waitFor("gated watcher") { items.count == 1 }
    let id = items[0].id
    manager.reopen(id) { result = $0; completions += 1 }
    waitFor("refresh in flight") { gate.calls == 1 }
    if cancel { manager.cancelOpening(id); pump(0.05) }
    else { try Data("unsynced local edit".utf8).write(to: local, options: .atomic) }
    gate.gate.signal()
    waitFor("gated callback") { result != nil }
    guard case .failure = result! else { fatalError("must not open a stale or conflicting copy") }
    precondition(bytes(remote) == new && completions == 1)
    if cancel {
        precondition(items[0].state == "watching" && bytes(local) == old)
        result = nil
        manager.reopen(id) { result = $0 }
        waitFor("retry after cancellation") { result != nil }
        _ = try result!.get()
        precondition(bytes(local) == new)
    } else {
        precondition(items[0].state == "conflict" && bytes(local) == Data("unsynced local edit".utf8))
        precondition(items[0].conflictHash == (try! localFingerprint(remote)))
        pump(2.2)
        precondition(bytes(remote) == new, "conflict never auto-uploads")
        manager.action(id, "reload")
        waitFor("explicit server version resolves conflict") { items[0].state == "watching" && bytes(local) == new }
        let backups = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains(".backup-") }
        precondition(backups.contains { bytes($0) == Data("unsynced local edit".utf8) })
    }
}
try gatedCheck("concurrent-edit", cancel: false)
try gatedCheck("cancel-opening", cancel: true)

// A failed check must report failure, retain the working copy and allow the next explicit attempt.
let errorLocal = root.appendingPathComponent("error.html"), errorRemote = root.appendingPathComponent("missing.html")
try old.write(to: errorLocal)
let errorManager = TransferManager(root: root.appendingPathComponent("error-state")) { _, _ in SFTPClient(serverExecutable: "/usr/libexec/sftp-server") }
defer { errorManager.shutdown() }
var errorItems: [TransferItem] = [], errorResult: Result<TransferItem, Error>?
errorManager.onChange = { errorItems = $0 }
errorManager.watch(errorLocal, connection: connection, remote: errorRemote.path, baseline: try localFingerprint(errorLocal))
waitFor("error watcher") { errorItems.count == 1 }
let errorID = errorItems[0].id
errorManager.reopen(errorID) { errorResult = $0 }
waitFor("missing remote error") { errorResult != nil }
guard case .failure = errorResult! else { fatalError("missing remote must not open old cache") }
precondition(bytes(errorLocal) == old && errorItems[0].state == "watching")
try Data(repeating: 65, count: 5 * 1024 * 1024 + 1).write(to: errorRemote)
errorResult = nil; errorManager.reopen(errorID) { errorResult = $0 }
waitFor("oversize remote error") { errorResult != nil }
guard case .failure = errorResult! else { fatalError("oversize text must not replace editor") }
precondition(bytes(errorLocal) == old)
try new.write(to: errorRemote)
errorResult = nil; errorManager.reopen(errorID) { errorResult = $0 }
waitFor("explicit retry succeeds") { errorResult != nil }
_ = try errorResult!.get()
precondition(bytes(errorLocal) == new)
print("PASS: fresh HTML with unchanged size/mtime, stable working path, backup/quarantine, unchanged-file reuse, missing copy recovery, no refresh upload, subsequent saves, persisted baseline, concurrent local edits, conflict resolution, cancellation and retry, missing/oversize remote protection")
