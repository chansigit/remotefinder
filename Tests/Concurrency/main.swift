import Foundation
import Darwin
signal(SIGPIPE, SIG_IGN)
let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("RF-concurrency-\(UUID().uuidString)")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }
func pump(_ seconds: TimeInterval) {
    let until = Date().addingTimeInterval(seconds)
    while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
}
func waitFor(_ message: String, _ condition: () -> Bool) {
    let until = Date().addingTimeInterval(8)
    while !condition() && Date() < until { pump(0.01) }
    precondition(condition(), message)
}
// Hold individual connection attempts so concurrency assertions do not depend on disk/network speed.
final class Gates {
    let lock = NSLock()
    var counts: [String: Int] = [:]
    var held: [String: DispatchSemaphore] = [:]
    init(_ names: [String]) { for name in names { held[name] = DispatchSemaphore(value: 0) } }
    func attempts(_ name: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[name] ?? 0 }
    func session(_ connection: ConnectionProfile, _ interactive: Bool) -> SFTPClient {
        lock.lock(); counts[connection.path, default: 0] += 1
        let gate = counts[connection.path] == 1 ? held[connection.path] : nil; lock.unlock()
        gate?.wait()
        return SFTPClient(serverExecutable: "/usr/libexec/sftp-server")
    }
    func release(_ name: String) { held[name]!.signal() }
}
let destination = root.appendingPathComponent("destination")
try fm.createDirectory(at: destination, withIntermediateDirectories: true)
let gates = Gates(["a", "b", "c"])
let manager = TransferManager(root: root.appendingPathComponent("queue"), factory: gates.session)
var records: [TransferItem] = []
var maximumActive = 0
manager.onChange = {
    records = $0
    maximumActive = max(maximumActive, $0.filter { $0.phase != nil && ["queued", "preparing", "stopping"].contains($0.state) }.count)
}
for name in ["a", "b", "c"] {
    let folder = root.appendingPathComponent(name)
    try fm.createDirectory(at: folder.appendingPathComponent("nested/empty"), withIntermediateDirectories: true)
    try Data(name.utf8).write(to: folder.appendingPathComponent("nested/file"))
    manager.add([folder], connection: ConnectionProfile(host: "fixture", path: name), directory: destination.path)
}
waitFor("two folders enter independent workers") { gates.attempts("a") == 1 && gates.attempts("b") == 1 && records.count == 3 }
precondition(gates.attempts("c") == 0 && maximumActive == 2)
let aID = records[0].id
manager.action(aID, "pause"); gates.release("a")
waitFor("cancel releases a slot while the second folder remains active") { gates.attempts("c") == 1 && records[0].state == "stopped" }
precondition(records[1].phase != nil && records[1].state != "stopped")
gates.release("c")
waitFor("third folder finishes without waiting for second") { records[2].state == "done" }
gates.release("b")
waitFor("second folder finishes") { records[1].state == "done" }
manager.action(aID, "retry")
waitFor("only cancelled folder retries") { records[0].state == "done" }
for name in ["a", "b", "c"] {
    let bytes = try Data(contentsOf: destination.appendingPathComponent(name + "/nested/file"))
    precondition(bytes == Data(name.utf8))
}
precondition(maximumActive == 2 && gates.attempts("b") == 1)
manager.shutdown()

// A queued child target must not race its parent folder, but unrelated work can pass it.
let overlaps = Gates(["parent", "child", "unrelated"])
let guarded = TransferManager(root: root.appendingPathComponent("guarded"), factory: overlaps.session)
var guardedItems: [TransferItem] = []
guarded.onChange = { guardedItems = $0 }
let parent = root.appendingPathComponent("parent")
try fm.createDirectory(at: parent, withIntermediateDirectories: true)
try Data("original".utf8).write(to: parent.appendingPathComponent("inside"))
let other = root.appendingPathComponent("inside")
try Data("new data".utf8).write(to: other)
let unrelated = root.appendingPathComponent("unrelated")
try Data("other".utf8).write(to: unrelated)
guarded.add([parent], connection: ConnectionProfile(host: "fixture", path: "parent"), directory: destination.path)
guarded.add([other], connection: ConnectionProfile(host: "fixture", path: "child"), directory: destination.appendingPathComponent("parent").path)
guarded.add([unrelated], connection: ConnectionProfile(host: "fixture", path: "unrelated"), directory: destination.path)
waitFor("unrelated task bypasses blocked child") { overlaps.attempts("parent") == 1 && overlaps.attempts("unrelated") == 1 }
precondition(overlaps.attempts("child") == 0)
overlaps.release("parent")
waitFor("child reuses parent connection after destination is released") { guardedItems.count == 3 && guardedItems[1].state == "conflict" }
precondition(overlaps.attempts("child") == 0, "completed connection is reused")
overlaps.release("unrelated")
waitFor("child pauses for conflict without overwriting") { guardedItems.count == 3 && guardedItems[1].state == "conflict" && guardedItems[2].state == "done" }
let untouched = try Data(contentsOf: destination.appendingPathComponent("parent/inside"))
precondition(untouched == Data("original".utf8))
guarded.shutdown()

// Downloads use the same two slots; cancelling pending work must unblock file-promise callers.
let downloadGates = Gates(["d1", "d2", "d3"])
let downloads = TransferManager(root: root.appendingPathComponent("download-queue"), factory: downloadGates.session)
var downloadItems: [TransferItem] = []
downloads.onChange = { downloadItems = $0 }
let finished = NSLock()
var outcomes: [String: Bool] = [:]
for name in ["d1", "d2", "d3"] {
    DispatchQueue.global().async {
        var ok = false
        do {
            try downloads.download(unrelated.path, connection: ConnectionProfile(host: "fixture", path: name), to: root.appendingPathComponent(name))
            ok = true
        } catch {}
        finished.lock(); outcomes[name] = ok; finished.unlock()
    }
}
waitFor("two downloads start and a third queues") { downloadItems.count == 3 && downloadItems.filter { $0.phase != nil }.count == 2 }
let queued = downloadItems.first { $0.phase == nil }!
downloads.action(queued.id, "pause")
waitFor("queued download cancellation wakes caller") { finished.lock(); defer { finished.unlock() }; return outcomes[queued.connection.path] == false }
for name in ["d1", "d2", "d3"] { downloadGates.release(name) }
waitFor("other downloads complete") { finished.lock(); defer { finished.unlock() }; return outcomes.count == 3 }
precondition(outcomes.values.filter { $0 }.count == 2)
downloads.shutdown()
print("PASS: two independent folder workers, bounded concurrency, isolated stop/retry, queued work advances, parent/child target serialization, conflicts preserved, independent parallel downloads and pending cancellation")

let live = TransferManager(root: root.appendingPathComponent("live-queue")) { _, _ in
    SFTPClient(serverExecutable: "/usr/bin/python3", arguments: ["Tests/short_read_server.py", "--slow"], timeout: 5)
}
var liveItems: [TransferItem] = []
live.onChange = { liveItems = $0 }
var liveResults: [String: Bool] = [:]
for name in ["live-a", "live-b"] {
    DispatchQueue.global().async {
        var ok = false
        do {
            try live.download("/file", connection: ConnectionProfile(host: "fixture"), to: root.appendingPathComponent(name))
            ok = true
        } catch {}
        finished.lock(); liveResults[name] = ok; finished.unlock()
    }
}
waitFor("both independent sessions are actively receiving bytes") {
    liveItems.count == 2 && liveItems.allSatisfy { ($0.completedBytes ?? 0) > 0 && $0.state == "queued" }
}
let stoppedDownload = liveItems[0], keptDownload = liveItems[1]
live.action(stoppedDownload.id, "pause")
waitFor("active cancellation leaves the other session transferring to completion") {
    finished.lock(); defer { finished.unlock() }; return liveResults.count == 2
}
precondition(liveResults[stoppedDownload.local.lastPathComponent] == false)
precondition(liveResults[keptDownload.local.lastPathComponent] == true)
precondition(!fm.fileExists(atPath: stoppedDownload.local.path))
let received = try Data(contentsOf: keptDownload.local)
precondition(received == Data((0..<700123).map { UInt8(($0 * 31) % 256) }))
live.shutdown()
print("PASS: cancelling one active SFTP session cleans its partial download while the other delivers all bytes correctly")
