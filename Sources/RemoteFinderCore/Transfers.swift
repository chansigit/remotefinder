import Foundation
import CryptoKit

struct TransferConflict: LocalizedError {
    let remoteHash: String?
    var errorDescription: String? { "远程文件已存在或已被修改，请选择保留两份、重新加载或明确覆盖。" }
}

func localFingerprint(_ url: URL, limit: UInt64? = nil, check: () throws -> Void = {}) throws -> String {
    let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
    var remaining = limit ?? UInt64.max; var hash = SHA256()
    while remaining > 0 {
        try check()
        let data = try input.read(upToCount: Int(min(65536, remaining))) ?? Data()
        if data.isEmpty { break }
        hash.update(data: data); remaining -= UInt64(data.count)
    }
    if limit != nil && remaining != 0 { throw RemoteError("本地文件长度不匹配。") }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

func isEditableText(_ url: URL) throws -> Bool {
    let extensions = Set(["", "txt", "md", "markdown", "py", "r", "sh", "bash", "zsh", "yaml", "yml", "json", "toml", "ini", "conf", "cfg", "csv", "tsv", "log", "sql", "js", "ts", "jsx", "tsx", "c", "h", "cpp", "hpp", "swift", "rs", "go", "html", "css", "xml", "svg", "tex", "bib", "rb", "pl", "lua", "jl", "ipynb"])
    guard extensions.contains(url.pathExtension.lowercased()),
          (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? Int.max <= 5 * 1024 * 1024 else { return false }
    let data = try Data(contentsOf: url)
    return !data.contains(0) && String(data: data, encoding: .utf8) != nil
}

struct TransferItem: Codable {
    var id = UUID()
    var connection: ConnectionProfile
    var remote: String
    var local: URL
    var editing: Bool
    var snapshot: URL?
    var temporary: String
    var baseline: String?
    var observed: String?
    var conflictHash: String?
    var state = "queued"
    var detail = "等待上传"
    var attempts = 0
    var retryAt = Date.distantPast
    var phase: String?
    var completedBytes: UInt64?
    var totalBytes: UInt64?
    var isDownload: Bool?
    var isFolder: Bool?
    var percent: Int? {
        guard let completed = completedBytes, let total = totalBytes else { return nil }
        if total == 0 { return phase == nil && ["done", "watching"].contains(state) ? 100 : nil }
        return Int(min(100, max(0, (Double(completed) / Double(total) * 100).rounded(.down))))
    }
    var progressText: String {
        guard let percent = percent else { return phase ?? detail }
        return "\(phase ?? (state == "done" || state == "watching" ? "已完成" : "已传")) \(percent)%"
    }
}

final class TransferManager {
    private let queue = DispatchQueue(label: "RemoteFinder.transfers", qos: .utility)
    private var items: [TransferItem] = []
    private var localSignatures: [UUID: String] = [:]
    private let root: URL
    private let factory: (ConnectionProfile, Bool) throws -> SFTPClient
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var sessions: [UUID: SFTPClient] = [:]
    private var running = Set<UUID>()
    private var idleSessions: [(ConnectionProfile, SFTPClient)] = []
    private var reloads = Set<UUID>()
    private var openings: [UUID: (Result<TransferItem, Error>) -> Void] = [:]
    private var cancelledOpenings = Set<UUID>()
    private var downloads: [UUID: (Result<Void, Error>) -> Void] = [:]
    private let maximumConcurrent = 2
    private var stopped = false
    private var cancelledIDs = Set<UUID>()
    var onChange: (([TransferItem]) -> Void)?
    // Observers belong to the main queue; all tabs share one persistent transfer queue.
    private var observers: [UUID: ([TransferItem]) -> Void] = [:]
    func observe(_ id: UUID, _ callback: @escaping ([TransferItem]) -> Void) {
        observers[id] = callback
        queue.async { let current = self.items; DispatchQueue.main.async { [weak self] in self?.observers[id]?(current) } }
    }
    func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func deliver(_ result: [TransferItem]) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.onChange?(result)
            for callback in self.observers.values { callback(result) }
        }
    }
    private func checkStopped(_ id: UUID) throws {
        lock.lock(); let cancelled = stopped || cancelledIDs.contains(id); lock.unlock()
        if cancelled { throw RemoteError("上传已停止，本地副本和续传数据保留。") }
    }

    init(root: URL, factory: @escaping (ConnectionProfile, Bool) throws -> SFTPClient) {
        self.root = root; self.factory = factory
        queue.async {
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let manifest = root.appendingPathComponent("transfers.json")
                if FileManager.default.fileExists(atPath: manifest.path) {
                    self.items = try JSONDecoder().decode([TransferItem].self, from: Data(contentsOf: manifest))
                    for i in self.items.indices where ["queued", "preparing", "stopping"].contains(self.items[i].state) {
                        self.items[i].phase = nil; self.items[i].state = "paused"; self.items[i].detail = "应用已重启，点击重试续传"
                        if self.items[i].isDownload == true { self.items[i].detail = "下载已中断，请重新拖出文件" }
                    }
                }
                self.publish()
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + 1, repeating: 1)
                timer.setEventHandler { [weak self] in self?.tick() }
                self.timer = timer; timer.resume()
            } catch { self.publishError(error) }
        }
    }

    private func publishError(_ error: Error) {
        var item = TransferItem(connection: ConnectionProfile(host: ""), remote: "传输记录", local: root, editing: false, temporary: "")
        item.state = "error"; item.detail = error.localizedDescription
        let result = items + [item]
        deliver(result)
    }

    private func persist() throws {
        let file = root.appendingPathComponent("transfers.json")
        try JSONEncoder().encode(items).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    private func publish() {
        do { try persist() } catch { publishError(error); return }
        let result = items
        deliver(result)
    }
    static func temporary(for remote: String) -> String {
        (remote as NSString).deletingLastPathComponent + "/.remotefinder-" + UUID().uuidString + ".partial"
    }
    private func snapshot(_ local: URL, check: () throws -> Void = {}, progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> URL {
        let target = root.appendingPathComponent(UUID().uuidString)
        try copyUploadSnapshot(local, to: target, check: check, progress: progress)
        return target
    }
    private func folderSnapshot(_ local: URL, id: UUID, progress: (UInt64, UInt64) -> Void) throws -> URL {
        let fm = FileManager.default
        let tree = try UploadTree(local) { try self.checkStopped(id) }
        var completed: UInt64 = 0; progress(0, tree.total)
        let destination = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for entry in tree.entries {
                try checkStopped(id)
                let source = local.appendingPathComponent(entry.relative)
                let target = destination.appendingPathComponent(entry.relative)
                if entry.directory {
                    try fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                } else {
                    try copyUploadSnapshot(source, to: target, check: { try self.checkStopped(id) }) { count, _ in
                        progress(completed + count, tree.total)
                    }
                    completed += entry.size
                }
            }
            guard try UploadTree(local, check: { try self.checkStopped(id) }).entries == tree.entries else {
                throw RemoteError("本地目录内容发生变化，请重试。")
            }
            return destination
        } catch { try? fm.removeItem(at: destination); throw error }
    }
    private func prepare(_ item: inout TransferItem, changed: (TransferItem) -> Void) throws {
        let id = item.id
        try checkStopped(id)
        let values = try URL(fileURLWithPath: item.local.path).resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard item.local.isFileURL, values.isSymbolicLink != true, RemoteEntry.isSafeName(item.local.lastPathComponent) else {
            throw RemoteError("请选择本地普通文件或文件夹，不支持符号链接。")
        }
        item.isFolder = values.isDirectory == true
        item.state = "preparing"; item.phase = item.isFolder == true ? "扫描本地文件夹" : "准备上传"
        item.completedBytes = nil; item.totalBytes = nil; item.detail = item.phase!; changed(item)
        var progressItem = item
        var last = Date.distantPast
        var reported: UInt64?
        func report(_ completed: UInt64, _ total: UInt64) {
            guard reported != completed, Date().timeIntervalSince(last) >= 0.25 || completed == total else { return }
            last = Date(); reported = completed; progressItem.phase = "准备上传"
            progressItem.completedBytes = completed; progressItem.totalBytes = total
            progressItem.detail = progressItem.progressText
            changed(progressItem)
        }
        item.snapshot = try item.isFolder == true ? folderSnapshot(item.local, id: id, progress: report) : snapshot(item.local, check: { try self.checkStopped(id) }, progress: report)
        item.state = "queued"; item.phase = nil; item.completedBytes = nil; item.totalBytes = nil
        changed(item)
    }
    func add(_ urls: [URL], connection: ConnectionProfile, directory: String) {
        queue.async {
            for url in urls {
                let remote = (directory == "/" ? "" : directory) + "/" + url.lastPathComponent
                self.items.append(TransferItem(connection: connection, remote: remote, local: url, editing: false, temporary: Self.temporary(for: remote)))
            }
            self.publish(); self.schedule()
        }
    }
    func watch(_ local: URL, connection: ConnectionProfile, remote: String, baseline: String) {
        queue.async {
            guard !self.items.contains(where: { $0.editing && $0.state != "stopped" && $0.connection.sameServer(as: connection) && $0.remote == remote }) else { return }
            guard self.items.filter({ $0.editing && $0.state != "stopped" }).count < 20 else { self.publishError(RemoteError("最多同时监听 20 个文本文件，请先停止不需要的同步。")); return }
            var item = TransferItem(connection: connection, remote: remote, local: local, editing: true, temporary: Self.temporary(for: remote), baseline: baseline)
            item.state = "watching"; item.detail = "监听本地保存 · 尚无修改"
            self.items.append(item); self.publish()
        }
    }
    func reopen(_ id: UUID, completion: @escaping (Result<TransferItem, Error>) -> Void) {
        queue.async {
            let finish: (Result<TransferItem, Error>) -> Void = { result in DispatchQueue.main.async { completion(result) } }
            do { try self.checkStopped(id) } catch { finish(.failure(error)); return }
            guard let i = self.items.firstIndex(where: { $0.id == id && $0.editing }),
                  self.items[i].state == "watching", self.items[i].snapshot == nil, !self.running.contains(id) else {
                finish(.failure(RemoteError("这个文件有待处理的同步任务。请在“传输与编辑”中完成或处理冲突后再打开；本地副本已保留。"))); return
            }
            self.openings[id] = finish; self.reloads.insert(id)
            self.items[i].state = "queued"; self.items[i].detail = "正在检查服务器版本…"
            self.items[i].attempts = 0; self.items[i].retryAt = .distantPast
            self.publish(); self.schedule()
        }
    }
    func cancelOpening(_ id: UUID) {
        queue.async {
            guard let completion = self.openings[id], let i = self.items.firstIndex(where: { $0.id == id }) else { return }
            if self.running.contains(id) {
                self.cancelledOpenings.insert(id)
                self.lock.lock(); self.cancelledIDs.insert(id); let session = self.sessions[id]; self.lock.unlock()
                session?.cancel()
                self.items[i].state = "stopping"
            } else {
                self.openings.removeValue(forKey: id); self.reloads.remove(id)
                self.items[i].state = "watching"; self.items[i].detail = "已取消检查 · 本地副本保留"
                completion(.failure(RemoteError("已取消检查服务器版本。")))
            }
            self.publish()
        }
    }
    // File promise callbacks wait off the main thread; the scheduler owns both directions.
    func download(_ remote: String, connection: ConnectionProfile, to local: URL) throws {
        let done = DispatchSemaphore(value: 0)
        var result: Result<Void, Error> = .success(())
        queue.async {
            do { try self.checkStopped(UUID()) } catch { result = .failure(error); done.signal(); return }
            var item = TransferItem(connection: connection, remote: remote, local: local, editing: false, temporary: "")
            item.isDownload = true; item.detail = "等待下载"
            self.downloads[item.id] = { result = $0; done.signal() }
            self.items.append(item); self.publish(); self.schedule()
        }
        done.wait(); try result.get()
    }
    func action(_ id: UUID, _ action: String) {
        if action == "pause" {
            lock.lock(); cancelledIDs.insert(id); let session = sessions[id]; lock.unlock()
            session?.cancel()
        }
        queue.async {
            guard let i = self.items.firstIndex(where: { $0.id == id }) else { return }
            if self.running.contains(id) {
                if action == "pause" { self.items[i].state = "stopping"; self.items[i].detail = "正在停止…"; self.publish() }
                return // Never retarget a worker while it owns a snapshot or remote temporary file.
            }
            if self.items[i].isDownload == true {
                if action == "pause", self.items[i].state != "done" {
                    self.items[i].state = "stopped"; self.items[i].detail = "下载已取消 · 请重新拖出文件"
                    self.downloads.removeValue(forKey: id)?(.failure(RemoteError("下载已取消"))); self.publish()
                }
                return
            }
            if self.items[i].isFolder == true && ["overwrite", "reload"].contains(action) { return }
            if action == "pause" {
                self.items[i].state = "stopped"; self.items[i].detail = "已停止 · 本地副本和续传数据保留"
                self.reloads.remove(id)
                self.openings.removeValue(forKey: id)?(.failure(RemoteError("已取消检查服务器版本。")))
            } else {
                self.lock.lock(); self.cancelledIDs.remove(id); self.lock.unlock()
                if action == "reload" {
                    guard self.items[i].editing else { return }
                    self.reloads.insert(id)
                }
                if action == "overwrite" { self.items[i].baseline = self.items[i].conflictHash }
                if action == "copy" {
                    let old = self.items[i].remote as NSString
                    self.items[i].remote = self.items[i].isFolder == true ? String(old) + "-copy-" + UUID().uuidString.prefix(8) : old.deletingPathExtension + "-copy-" + UUID().uuidString.prefix(8) + (old.pathExtension.isEmpty ? "" : "." + old.pathExtension)
                    self.items[i].baseline = nil
                }
                if action == "restart" || action == "copy" { self.items[i].temporary = Self.temporary(for: self.items[i].remote) }
                self.items[i].phase = nil; self.items[i].completedBytes = nil; self.items[i].totalBytes = nil
                self.items[i].attempts = 0; self.items[i].retryAt = .distantPast
                self.items[i].state = self.items[i].snapshot == nil && self.items[i].editing && action != "reload" ? "watching" : "queued"
                self.items[i].detail = "等待重试 / 检测本地修改"
            }
            self.publish(); self.schedule()
        }
    }
    private func tick() {
        lock.lock(); let stop = stopped; lock.unlock(); if stop { return }
        for i in items.indices where items[i].editing && items[i].state == "watching" && !running.contains(items[i].id) {
            do {
                let values = try URL(fileURLWithPath: items[i].local.path).resourceValues(forKeys: [.fileSizeKey])
                guard (values.fileSize ?? 0) <= 5 * 1024 * 1024 else { throw RemoteError("自动同步文本上限为 5 MiB；请使用拖放上传。") }
                let attributes = try FileManager.default.attributesOfItem(atPath: items[i].local.path)
                let signature = "\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\(attributes[.size] ?? "")-\(attributes[.systemFileNumber] ?? "")"
                if localSignatures[items[i].id] == signature && items[i].observed == nil { continue }
                localSignatures[items[i].id] = signature
                let content = try Data(contentsOf: items[i].local)
                guard !content.contains(0), String(data: content, encoding: .utf8) != nil else { throw RemoteError("文件已不再是 UTF-8 文本，已停止自动同步。") }
                let hash = try localFingerprint(items[i].local)
                if hash == items[i].baseline { items[i].observed = nil; continue }
                if items[i].observed != hash { items[i].observed = hash; continue }
                items[i].snapshot = try snapshot(items[i].local)
                items[i].temporary = Self.temporary(for: items[i].remote)
                items[i].state = "queued"; items[i].detail = "检测到保存，等待同步"; items[i].attempts = 0
                publish()
            } catch { items[i].state = "error"; items[i].detail = error.localizedDescription; publish() }
        }
        schedule()
    }
    private func overlaps(_ a: TransferItem, _ b: TransferItem) -> Bool {
        func related(_ x: String, _ y: String) -> Bool {
            let x = (x as NSString).standardizingPath, y = (y as NSString).standardizingPath
            return x == y || x.hasPrefix(y == "/" ? "/" : y + "/") || y.hasPrefix(x == "/" ? "/" : x + "/")
        }
        if a.isDownload == true && b.isDownload == true { return related(a.local.path, b.local.path) }
        return a.connection.sameServer(as: b.connection) && related(a.remote, b.remote)
    }
    private func schedule() {
        lock.lock(); let stop = stopped; lock.unlock(); guard !stop else { return }
        for i in items.indices where running.count < maximumConcurrent && items[i].state == "queued" && !running.contains(items[i].id) && items[i].retryAt <= Date() {
            guard !items.contains(where: { running.contains($0.id) && overlaps(items[i], $0) }) else { continue }
            let item = items[i], reload = reloads.remove(item.id) != nil, opening = openings[item.id] != nil
            idleSessions.removeAll { if !$0.1.isUsable { $0.1.cancel(); return true }; return false }
            let reusable: SFTPClient?
            if let index = idleSessions.firstIndex(where: { $0.0.sameServer(as: item.connection) }) {
                reusable = idleSessions.remove(at: index).1
            } else {
                reusable = nil
                if running.count + idleSessions.count >= maximumConcurrent { idleSessions.removeFirst().1.cancel() }
            }
            running.insert(item.id)
            items[i].phase = "开始传输"; items[i].detail = "开始传输…"
            publish()
            DispatchQueue.global(qos: .utility).async { self.perform(item, reload: reload, opening: opening, reusing: reusable) }
        }
    }
    private func perform(_ original: TransferItem, reload: Bool, opening: Bool, reusing reusable: SFTPClient?) {
        var item = original
        let id = item.id
        func changed(_ value: TransferItem) {
            queue.async {
                guard let i = self.items.firstIndex(where: { $0.id == id }), self.items[i].state != "stopping" else { return }
                self.items[i] = value; self.publish()
            }
        }
        var session: SFTPClient? = reusable
        var result: Result<Void, Error> = .success(())
        do {
            try checkStopped(id)
            if item.isDownload != true && !reload && item.snapshot == nil { try prepare(&item, changed: changed) }
            try checkStopped(id)
            try queue.sync { try self.persist() } // Snapshot metadata must reach disk before remote writes.
            item.state = "queued"; item.phase = "正在连接"; item.completedBytes = nil; item.totalBytes = nil
            item.detail = "正在连接…"; changed(item)
            let client: SFTPClient
            let reused = reusable?.isUsable == true
            if reused { client = reusable! }
            else { reusable?.cancel(); client = try factory(item.connection, item.attempts == 0) }
            session = client
            lock.lock(); sessions[id] = client; let cancelled = stopped || cancelledIDs.contains(id); lock.unlock()
            if cancelled { client.cancel(); try checkStopped(id) }
            if !reused { try client.start() }
            var last = Date.distantPast
            func report(_ phase: String, _ completed: UInt64, _ total: UInt64) {
                if item.phase != phase || completed == total || Date().timeIntervalSince(last) > 0.25 {
                    last = Date(); item.phase = phase; item.completedBytes = completed; item.totalBytes = total
                    item.detail = item.progressText
                    if total > 0 { item.detail += " · \(ByteCountFormatter.string(fromByteCount: Int64(clamping: completed), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .file))" }
                    changed(item)
                }
            }
            if item.isDownload == true {
                guard item.local.isFileURL else { throw RemoteError("下载目标必须是本地文件夹。") }
                report("读取下载列表", 0, 0)
                try client.downloadExport(item.remote, to: item.local) { report("下载", $0, $1) }
                item.state = "done"; item.detail = "已下载到本地 · " + item.local.deletingLastPathComponent().path
            } else if reload {
                let downloaded = root.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: downloaded) }
                if opening, (try client.stat(item.remote).size ?? UInt64.max) > 5 * 1024 * 1024 {
                    throw RemoteError("服务器文件已超过自动同步文本的 5 MiB 上限。请暂停此文件的自动同步后重新打开。")
                }
                try client.download(item.remote, to: downloaded) { report(opening ? "检查服务器版本" : "重新加载", $0, $1) }
                let hash = try localFingerprint(downloaded)
                if opening {
                    guard try isEditableText(downloaded) else { throw RemoteError("服务器文件已不再是 UTF-8 文本，请暂停自动同步后重新打开。") }
                    var coordinationError: NSError?, replacementError: Error?
                    NSFileCoordinator().coordinate(writingItemAt: item.local, options: .forReplacing, error: &coordinationError) { url in
                        do {
                            try checkStopped(id)
                            let exists = FileManager.default.fileExists(atPath: url.path)
                            let localHash = exists ? try localFingerprint(url) : nil
                            if hash == item.baseline && exists {
                                item.detail = localHash == hash ? "已核对服务器版本 · 内容未变化" : "已保留本地修改 · 保存后自动同步"
                                return
                            }
                            guard localHash == nil || localHash == item.baseline || localHash == hash else {
                                throw TransferConflict(remoteHash: hash)
                            }
                            if localHash != hash {
                                try checkStopped(id)
                                if exists {
                                    // Keep the replaced version, including saves from editors that do not coordinate writes.
                                    _ = try FileManager.default.replaceItemAt(url, withItemAt: downloaded,
                                        backupItemName: url.lastPathComponent + ".backup-" + UUID().uuidString,
                                        options: [.usingNewMetadataOnly, .withoutDeletingBackupItem])
                                } else {
                                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                                    try FileManager.default.moveItem(at: downloaded, to: url)
                                }
                            }
                            item.baseline = hash; item.observed = nil; item.conflictHash = nil
                            item.detail = "已更新为服务器最新版本 · 本地保存后自动同步"
                        } catch { replacementError = error }
                    }
                    if let error = coordinationError { throw error }
                    if let error = replacementError { throw error }
                    item.state = "watching"
                } else {
                    let backup = item.local.appendingPathExtension("backup-" + UUID().uuidString)
                    try FileManager.default.copyItem(at: item.local, to: backup)
                    try checkStopped(id)
                    try Data(contentsOf: downloaded).write(to: item.local, options: .atomic)
                    if let snapshot = item.snapshot { try? FileManager.default.removeItem(at: snapshot) }
                    item.baseline = hash; item.snapshot = nil; item.state = "watching"
                    item.detail = "已重新加载 · 原本地内容保留为 backup 文件"
                }
            } else {
                guard let snapshot = item.snapshot else { throw RemoteError("上传副本丢失，请重新上传。") }
                let hash: String
                if item.isFolder == true {
                    hash = try client.uploadFolder(snapshot, to: item.remote, temporary: item.temporary, report: report)
                } else {
                    hash = try client.upload(snapshot, to: item.remote, temporary: item.temporary, expected: item.baseline,
                                             verification: report) { report("上传", $0, $1) }
                    item.totalBytes = (try FileManager.default.attributesOfItem(atPath: snapshot.path)[.size] as? NSNumber)?.uint64Value ?? 0
                }
                item.completedBytes = item.totalBytes; item.baseline = hash; item.observed = nil
                item.state = item.editing ? "watching" : "done"
                item.detail = item.isFolder == true ? "文件夹已完整上传" : "已同步到远程"; item.attempts = 0
            }
        } catch let conflict as TransferConflict {
            item.state = "conflict"; item.conflictHash = conflict.remoteHash
            item.detail = opening ? "服务器和本地都已修改，未覆盖本地副本。请在“传输与编辑”中选择要保留的版本。" : item.isFolder == true ? "远程同名项目或续传内容发生冲突，请选择保留两份；不会合并或覆盖已有文件夹。" : conflict.localizedDescription
            result = .failure(opening ? RemoteError(item.detail) : conflict)
        } catch {
            result = .failure(error); item.attempts += 1
            lock.lock(); let cancelled = stopped || cancelledIDs.contains(id); lock.unlock()
            if cancelled { item.state = "stopped"; item.detail = "已停止 · 本地副本和续传数据保留" }
            else if item.isDownload != true && !reload, session?.isUsable == false && session?.usedSavedPassword != true && item.attempts < 5 {
                item.state = "queued"; item.retryAt = Date().addingTimeInterval(pow(2, Double(item.attempts)))
                item.detail = "连接中断，稍后校验续传 · " + error.localizedDescription
            } else { item.state = "error"; item.detail = error.localizedDescription + " · 本地副本已保留" }
            if opening && !cancelled { item.state = "watching" }
            if item.isDownload == true { item.detail = (cancelled ? "下载已取消" : error.localizedDescription) + " · 请重新拖出文件" }
        }
        lock.lock(); sessions.removeValue(forKey: id); lock.unlock()
        item.phase = nil
        let final = item, outcome = result, finishedSession = session
        queue.async {
            guard let i = self.items.firstIndex(where: { $0.id == id }) else { return }
            self.items[i] = final; self.running.remove(id)
            if self.cancelledOpenings.remove(id) != nil {
                self.items[i].state = "watching"; self.items[i].detail = "已取消检查 · 本地副本保留"
                self.lock.lock(); self.cancelledIDs.remove(id); self.lock.unlock()
            }
            if opening { self.localSignatures.removeValue(forKey: id) }
            self.lock.lock(); let stop = self.stopped; self.lock.unlock()
            if let session = finishedSession {
                if !stop && session.isUsable { self.idleSessions.append((final.connection, session)) }
                else { session.cancel() }
            }
            if case .success = outcome, let snapshot = final.snapshot {
                self.items[i].snapshot = nil
                do { try self.persist(); try? FileManager.default.removeItem(at: snapshot) }
                catch { self.items[i].snapshot = snapshot; self.publishError(error) }
            }
            self.publish()
            self.downloads.removeValue(forKey: id)?(outcome)
            self.openings.removeValue(forKey: id)?(outcome.map { self.items[i] })
            self.schedule()
        }
    }
    func shutdown() {
        lock.lock(); stopped = true; let active = Array(sessions.values); lock.unlock()
        for session in active { session.cancel() }
        queue.async {
            self.timer?.cancel(); self.timer = nil
            for (_, session) in self.idleSessions { session.cancel() }; self.idleSessions.removeAll()
            for id in Array(self.downloads.keys) where !self.running.contains(id) {
                self.downloads.removeValue(forKey: id)?(.failure(RemoteError("应用正在退出，请重新拖出文件。")))
            }
            for id in Array(self.openings.keys) where !self.running.contains(id) {
                self.reloads.remove(id)
                self.openings.removeValue(forKey: id)?(.failure(RemoteError("应用正在退出。")))
            }
        }
    }
}
