import AppKit
import Darwin

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
var testErrors: [String] = []
var testRemoteEnvironment: [String: String] = [:]
var testNamePrompt: ((String) -> Void)?
var testNameDetail = ""
var automaticAttempts = 0
var failAutomatic = false
var slowDownloads = false
var testOpened: [URL] = []
func testOpen(_ url: URL) -> Bool { testOpened.append(url); return true }
func testSession(profile: ConnectionProfile, askpass: String, interactive: Bool = true) throws -> SFTPClient {
    if slowDownloads { return SFTPClient(serverExecutable: "/usr/bin/python3", arguments: ["Tests/short_read_server.py", "--slow"]) }
    if !interactive {
        automaticAttempts += 1
        if failAutomatic {
            return SFTPClient(serverExecutable: "/usr/bin/python3", arguments: ["Tests/fault_server.py", "disconnect"], timeout: 0.5)
        }
    }
    return SFTPClient(serverExecutable: "/usr/libexec/sftp-server", remoteEnvironment: testRemoteEnvironment)
}
func pump(_ duration: TimeInterval) {
    let end = Date().addingTimeInterval(duration)
    while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
}
func waitFor(_ description: String, _ condition: () -> Bool) {
    let end = Date().addingTimeInterval(5)
    while !condition() && Date() < end { pump(0.01) }
    precondition(condition(), description)
}
final class FileDrop: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
let root = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteFinder-recovery-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let controller = BrowserController()
let profile = ConnectionProfile(host: "local-fixture", path: root.path)
controller.connect(profile)
waitFor("initial connection") { !controller.busy && !controller.path.isEmpty }
let original = controller.path
precondition(controller.restorationProfile?.path == original)
let restored = BrowserController()
failAutomatic = true
let beforeRestoreErrors = testErrors.count
restored.connect(profile, restoring: true)
waitFor("offline restored tab stops without prompting") { !restored.busy }
precondition(restored.restorationProfile == profile && restored.path == profile.path)
precondition(restored.client == nil && restored.refreshButton.isEnabled && testErrors.count == beforeRestoreErrors)
precondition(restored.status.stringValue.contains("连接未恢复"))
failAutomatic = false
restored.refresh()
waitFor("offline restored tab can reconnect manually") { !restored.busy && restored.client?.isUsable == true }
restored.navigate(root.appendingPathComponent("child").path)
waitFor("restored tab records new directory") { !restored.busy && restored.path.hasSuffix("/child") }
precondition(restored.restorationProfile?.path == restored.path)
restored.disconnect()
precondition(restored.restorationProfile == nil)
restored.connect(profile, restoring: true)
waitFor("background restore succeeds") { !restored.busy && restored.client?.isUsable == true }
precondition(restored.path == original && testErrors.count == beforeRestoreErrors)
restored.disconnect()
automaticAttempts = 0


let createItem = controller.table.menu!.items.first { $0.action == #selector(BrowserController.createFolder) }!
precondition(controller.validateMenuItem(createItem), "create is available without a selection in an empty directory")
controller.busy = true
precondition(!controller.validateMenuItem(createItem), "create disabled while busy")
controller.busy = false
controller.createFolder()
precondition(testNameDetail.contains(original))
testNamePrompt = nil // Cancelling the name prompt performs no mutation.
precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("未命名文件夹").path))
controller.search.stringValue = "does-not-match"
controller.createFolder(); testNamePrompt?("新建 测试")
waitFor("mkdir refresh selects created folder and clears search") {
    !controller.busy && !controller.filtering && controller.visible.indices.contains(controller.table.selectedRow)
        && controller.visible[controller.table.selectedRow].name == "新建 测试"
}
precondition(controller.path == original && controller.search.stringValue.isEmpty)
controller.createFolder(); testNamePrompt?("新建 测试")
waitFor("mkdir collision is reported") { !controller.busy && testErrors.contains { $0.contains("新建文件夹失败") } }
precondition(controller.client?.isUsable == true)
testErrors.removeAll()
controller.createFolder(); testNamePrompt?(".hidden-folder")
waitFor("hidden folder is visible and selected") {
    !controller.busy && !controller.filtering && controller.visible.indices.contains(controller.table.selectedRow)
        && controller.visible[controller.table.selectedRow].name == ".hidden-folder"
}
precondition(controller.showHidden)
controller.createFolder()
let stalePrompt = testNamePrompt
controller.navigate("child")
waitFor("navigate before stale create confirmation") { !controller.busy && controller.path == original + "/child" }
stalePrompt?("wrong-directory")
precondition(!controller.busy && !FileManager.default.fileExists(atPath: root.appendingPathComponent("wrong-directory").path))
controller.connect(profile)
waitFor("reset history after mkdir checks") { !controller.busy && controller.path == original }

controller.client!.cancel()
controller.navigate("child")
waitFor("failed navigation is replayed on a fresh session") { !controller.busy && controller.path == original + "/child" }
precondition(automaticAttempts == 1 && controller.backHistory == [original])
precondition(testErrors.isEmpty)

controller.search.stringValue = "keep-search"
controller.client!.cancel()
controller.connectionMonitor!.fire()
waitFor("idle connection restores directory") { !controller.busy && controller.client?.isUsable == true }
precondition(automaticAttempts == 2 && controller.path == original + "/child")
precondition(controller.search.stringValue == "keep-search")

var reads = 0
controller.run("read fixture", retryRead: true) { session -> String in
    reads += 1
    session.cancel()
    throw RemoteError("lost reply")
} completion: { _ in preconditionFailure("failed read completed") }
waitFor("read retry is bounded") { reads == 2 && !controller.busy }
pump(0.1)
precondition(automaticAttempts == 3 && controller.connectionMonitor == nil)

controller.connect(profile)
waitFor("manual connection after failure") { !controller.busy && controller.client?.isUsable == true }
var mutations = 0
controller.run("mkdir fixture", mutation: true) { session in
    mutations += 1
    try session.createDirectory(in: original, name: "lost-reply-folder")
    session.cancel()
    throw RemoteError("lost mkdir response")
} completion: { _ in preconditionFailure("failed rename completed") }
waitFor("mutation recovery") { automaticAttempts == 4 && !controller.busy }
precondition(FileManager.default.fileExists(atPath: root.appendingPathComponent("lost-reply-folder").path))
precondition(mutations == 1 && testErrors.contains { $0.contains("远程修改结果未确认") })

failAutomatic = true
controller.client!.cancel()
controller.connectionMonitor!.fire()
waitFor("background failure budget") { automaticAttempts == 9 && !controller.busy }
precondition(controller.path == original && controller.connectionMonitor == nil)
precondition(controller.status.stringValue.contains("自动重连未成功"))

failAutomatic = false
controller.connect(profile)
waitFor("reconnect before cancellation") { !controller.busy && controller.client?.isUsable == true }
controller.client!.cancel()
controller.connectionMonitor!.fire()
controller.disconnect()
pump(0.3)
precondition(automaticAttempts == 9 && controller.client == nil && controller.path.isEmpty)

controller.connect(profile)
waitFor("connect before server switch") { !controller.busy && controller.client?.isUsable == true }
controller.client!.cancel()
controller.connectionMonitor!.fire()
controller.connect(ConnectionProfile(host: "second-fixture", path: root.appendingPathComponent("child").path))
waitFor("new connection supersedes queued recovery") { !controller.busy && controller.path == original + "/child" }
pump(0.3)
precondition(automaticAttempts == 9 && controller.profile?.host == "second-fixture")
let dropFile = root.appendingPathComponent("dragged.txt")
try Data("drop fixture".utf8).write(to: dropFile)
let drop = FileDrop(); drop.draggingPasteboard.writeObjects([dropFile as NSURL])
precondition(controller.tableView(controller.table, validateDrop: drop, proposedRow: -1, proposedDropOperation: .above) == .copy)
precondition(controller.tableView(controller.table, acceptDrop: drop, row: -1, dropOperation: .above))
precondition(controller.transferWindow == nil, "drop upload stays in background")
waitFor("native file URL drop uploads into empty current folder") { FileManager.default.fileExists(atPath: root.appendingPathComponent("child/dragged.txt").path) }
waitFor("upload refresh finishes before navigating") { controller.transferItems.first?.state == "done" && !controller.busy && !controller.filtering }
controller.navigate(original)
waitFor("directory row is available") { !controller.busy && !controller.filtering && controller.path == original }
let folderRow = controller.visible.firstIndex(where: { $0.name == "child" })!
let secondFile = root.appendingPathComponent("second.txt"); try Data("folder drop".utf8).write(to: secondFile)
let secondDrop = FileDrop(); secondDrop.draggingPasteboard.writeObjects([secondFile as NSURL])
precondition(controller.tableView(controller.table, validateDrop: secondDrop, proposedRow: folderRow, proposedDropOperation: .on) == .copy)
precondition(controller.tableView(controller.table, acceptDrop: secondDrop, row: folderRow, dropOperation: .on))
waitFor("drop onto folder row uses that folder") { FileManager.default.fileExists(atPath: root.appendingPathComponent("child/second.txt").path) }
waitFor("folder upload completes before dragging out") { controller.transferItems.last?.state == "done" && !controller.busy && !controller.filtering }
let exportFolder = root.appendingPathComponent("exports")
try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
let fileRow = controller.visible.firstIndex(where: { $0.name == "dragged.txt" })!
let filePromise = controller.tableView(controller.table, pasteboardWriterForRow: fileRow) as! NSFilePromiseProvider
let folderPromise = controller.tableView(controller.table, pasteboardWriterForRow: folderRow) as! NSFilePromiseProvider
precondition(folderPromise.fileType == "public.folder")
precondition(controller.filePromiseProvider(filePromise, fileNameForType: filePromise.fileType) == "dragged.txt")
precondition(controller.operationQueue(for: filePromise) !== OperationQueue.main)
let exportBoard = NSPasteboard.withUniqueName()
precondition(exportBoard.writeObjects([filePromise, folderPromise]))
let receivers = exportBoard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as! [NSFilePromiseReceiver]
precondition(receivers.count == 2, "native pasteboard exposes both promises")
controller.disconnect() // Promises keep the original server/path when the browser changes.
var exports = 0; var exportErrors: [Error] = []
for promise in [filePromise, folderPromise] {
    let name = controller.filePromiseProvider(promise, fileNameForType: promise.fileType)
    controller.operationQueue(for: promise).addOperation {
        controller.filePromiseProvider(promise, writePromiseTo: exportFolder.appendingPathComponent(name)) { error in
            DispatchQueue.main.async { exports += 1; if let error = error { exportErrors.append(error) } }
        }
    }
}
waitFor("file promise callbacks download file and recursive folder") { exports == 2 }
precondition(exportErrors.isEmpty, "file promises complete without errors: \(exportErrors)")
let exportedFile = try Data(contentsOf: exportFolder.appendingPathComponent("dragged.txt"))
precondition(exportedFile == Data("drop fixture".utf8))
let exportedChild = try Data(contentsOf: exportFolder.appendingPathComponent("child/second.txt"))
precondition(exportedChild == Data("folder drop".utf8))
precondition(controller.transferItems.filter { $0.isDownload == true && $0.state == "done" && $0.percent == 100 }.count == 2)
precondition(controller.transferWindow == nil, "downloads remain in background")
precondition(controller.transferItems.filter { $0.isDownload == true }.allSatisfy { !$0.editing }, "dragged text never enables autosync")

final class ClickedTable: NSTableView {
    var hitRow = -1
    override var clickedRow: Int { hitRow }
}
controller.connect(profile)
waitFor("ready for double-click regression") { !controller.busy && !controller.filtering && controller.path == original }
let selectedFolder = controller.visible.firstIndex(where: { $0.name == "child" })!
let clickedFolder = controller.visible.firstIndex(where: { $0.name == "exports" })!
controller.table.selectRowIndexes(IndexSet(integer: selectedFolder), byExtendingSelection: false)
let clickSource = ClickedTable()
precondition(app.sendAction(controller.table.doubleAction!, to: controller, from: clickSource))
pump(0.1)
precondition(controller.path == original && !controller.busy, "double-clicking empty space must not open the selected item")
clickSource.hitRow = clickedFolder
precondition(app.sendAction(controller.table.doubleAction!, to: controller, from: clickSource))
waitFor("double-click opens hit row, not previous selection") { !controller.busy && !controller.filtering && controller.path == original + "/exports" }
controller.navigate(original)
waitFor("return for keyboard open") { !controller.busy && !controller.filtering && controller.path == original }
controller.table.selectRowIndexes(IndexSet(integer: controller.visible.firstIndex(where: { $0.name == "child" })!), byExtendingSelection: false)
controller.table.openSelection?()
waitFor("keyboard open still uses selection") { !controller.busy && controller.path == original + "/child" }
controller.navigate(original)
waitFor("ready for cancellation") { !controller.busy && !controller.filtering && controller.path == original }
let selectedFile = controller.visible.firstIndex(where: { $0.name == "dragged.txt" })!
controller.table.selectRowIndexes(IndexSet(integer: selectedFile), byExtendingSelection: false)
pump(0.1)
precondition(controller.openingDownload == nil && testOpened.isEmpty, "single click only selects")
let browsingSession = controller.client!
let attemptsBeforeCancel = automaticAttempts
slowDownloads = true
controller.openSelected()
precondition(!controller.cancelDownloadButton.isHidden && controller.busy)
waitFor("download starts writing its temporary copy") {
    let enumerator = FileManager.default.enumerator(at: controller.downloadCache.root, includingPropertiesForKeys: [.fileSizeKey])
    return (enumerator?.allObjects as? [URL] ?? []).contains { $0.pathExtension == "partial" && ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0 }
}
controller.cancelDownload(); slowDownloads = false
precondition(controller.client === browsingSession && browsingSession.isUsable && !controller.busy && controller.cancelDownloadButton.isHidden)
waitFor("cancel removes entire download cache folder") { (try? FileManager.default.contentsOfDirectory(atPath: controller.downloadCache.root.path).isEmpty) == true }
pump(0.2)
precondition(testOpened.isEmpty && automaticAttempts == attemptsBeforeCancel, "cancel cannot open or retry the download")
controller.download(dropFile.path, name: "dragged.txt")
controller.worker.sync {} // Completion is queued to main but has not opened the editor yet.
controller.cancelDownload()
waitFor("late completion is discarded without opening") {
    let editing = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RF_TRANSFER_TEST_ROOT"]!).appendingPathComponent("editing")
    return (try? FileManager.default.contentsOfDirectory(atPath: editing.path).isEmpty) == true
}
precondition(testOpened.isEmpty)
controller.download(controller.childPath("dragged.txt"), name: "dragged.txt")
waitFor("normal download still opens and enables text sync") { testOpened.count == 1 && !controller.busy && controller.transferItems.contains { $0.editing && $0.local == testOpened[0] } }
precondition(controller.cancelDownloadButton.isHidden)
waitFor("ready to reopen existing editor") { !controller.busy && !controller.filtering }
let openedCopy = testOpened[0]
let remoteBefore = try Data(contentsOf: dropFile)
let changedRemote = Data(repeating: 78, count: remoteBefore.count)
try changedRemote.write(to: dropFile)
controller.table.selectRowIndexes(IndexSet(integer: controller.visible.firstIndex(where: { $0.name == "dragged.txt" })!), byExtendingSelection: false)
controller.openSelected()
waitFor("reopening checks server before launching editor") { testOpened.count == 2 && !controller.busy }
precondition(testOpened[1] == openedCopy && (try! Data(contentsOf: openedCopy)) == changedRemote, "existing working copy contains the fresh server content before launch")
precondition(controller.transferItems.filter { $0.editing && $0.local == openedCopy }.count == 1, "refresh reuses the existing watcher")
controller.stopTransfers()
controller.disconnect()
let tabState = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RF_TRANSFER_TEST_ROOT"]!).appendingPathComponent("tabs")
let sharedTransfers = TransferManager(root: tabState) { _, _ in SFTPClient(serverExecutable: "/usr/libexec/sftp-server") }
let firstTab = BrowserController(transfers: sharedTransfers)
let secondTab = BrowserController(transfers: sharedTransfers)
let firstFolder = root.appendingPathComponent("server-a")
let secondFolder = root.appendingPathComponent("server-b")
try FileManager.default.createDirectory(at: firstFolder.appendingPathComponent("sub"), withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: true)
firstTab.connect(ConnectionProfile(host: "server-a", path: firstFolder.path))
secondTab.connect(ConnectionProfile(host: "server-b", path: secondFolder.path))
waitFor("independent tab connections") { !firstTab.busy && !secondTab.busy && !firstTab.filtering && !secondTab.filtering }
precondition(firstTab.client !== secondTab.client && firstTab.path != secondTab.path)
firstTab.openingDownloadID = UUID()
secondTab.manageCache()
precondition(testErrors.last?.contains("各标签页") == true && !secondTab.cacheBusy, "cache clear blocked while any tab is downloading")
firstTab.openingDownloadID = nil
firstTab.navigate("sub")
waitFor("first tab navigates independently") { !firstTab.busy && firstTab.path.hasSuffix("/sub") }
let secondCanonical = try secondTab.client!.realpath(secondFolder.path)
precondition(secondTab.path == secondCanonical && secondTab.backHistory.isEmpty)
var newTabConnection: ConnectionProfile?
firstTab.onNewTab = { newTabConnection = $0 }
firstTab.newTab()
precondition(newTabConnection?.host == "server-a" && newTabConnection?.path == firstTab.path)
firstTab.navigate(firstFolder.path)
waitFor("first tab ready for folder drop") { !firstTab.busy && !firstTab.filtering && firstTab.visible.count == 1 }
firstTab.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
firstTab.openInNewTab()
precondition(newTabConnection?.path == firstTab.path + "/sub", "open in new tab uses clicked folder")
let uploadFolder = root.appendingPathComponent("拖入的文件夹")
try FileManager.default.createDirectory(at: uploadFolder.appendingPathComponent("nested/empty"), withIntermediateDirectories: true)
try Data("folder drop".utf8).write(to: uploadFolder.appendingPathComponent("nested/.hidden"))
let folderDrop = FileDrop(); folderDrop.draggingPasteboard.writeObjects([uploadFolder as NSURL])
precondition(firstTab.tableView(firstTab.table, acceptDrop: folderDrop, row: -1, dropOperation: .above))
firstTab.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: firstTab.window))
waitFor("folder upload continues after closing originating tab") { secondTab.transferItems.contains { $0.isFolder == true && $0.state == "done" } }
precondition(firstTab.client == nil && secondTab.client?.isUsable == true)
precondition(firstTab.window?.tab.title == "新建连接", "disconnected tabs do not retain stale connection names")
let deliveredFolder = firstFolder.appendingPathComponent("拖入的文件夹")
let deliveredBytes = try Data(contentsOf: deliveredFolder.appendingPathComponent("nested/.hidden"))
precondition(deliveredBytes == Data("folder drop".utf8))
precondition(FileManager.default.fileExists(atPath: deliveredFolder.appendingPathComponent("nested/empty").path))
precondition(secondTab.transferWindow == nil, "folder transfer remains in background")
secondTab.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: secondTab.window))
sharedTransfers.shutdown()
print("PASS: independent tabs, folder drag upload, shared queue survives tab close; controller recovery; create-folder selection, collision, stale prompt and no replay; idle detection, navigation replay, bounded read retry, no mutation replay, retry budget, cancel and server switch")

let sessionSuite = "RF-session-lifecycle-\(UUID().uuidString)"
let testSessionDefaults = UserDefaults(suiteName: sessionSuite)!
defer { testSessionDefaults.removePersistentDomain(forName: sessionSuite) }
let lifecycle = AppDelegate()
lifecycle.addBrowser(connection: ConnectionProfile(host: "tab-a", path: firstFolder.path))
lifecycle.addBrowser()
lifecycle.addBrowser(connection: ConnectionProfile(host: "tab-b", path: secondFolder.path))
waitFor("session tabs connect") { lifecycle.browsers.allSatisfy { !$0.busy } }
lifecycle.selectBrowser(lifecycle.browsers[0])
let beforeQuit = BrowserSession.load(from: testSessionDefaults)!
precondition(beforeQuit.tabs.count == 3 && beforeQuit.tabs[1] == nil && beforeQuit.selectedIndex == 0)
lifecycle.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
precondition(BrowserSession.load(from: testSessionDefaults) == beforeQuit, "shutdown disconnect cannot erase saved tabs")
for browser in lifecycle.browsers { browser.closeTab() }
let relaunched = AppDelegate()
relaunched.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
waitFor("app delegate restores all tabs") { relaunched.browsers.count == 3 && relaunched.browsers.allSatisfy { !$0.busy } }
precondition(relaunched.activeBrowser === relaunched.browsers[0])
precondition(BrowserSession.load(from: testSessionDefaults) == beforeQuit)
relaunched.browsers[1].closeTab()
precondition(BrowserSession.load(from: testSessionDefaults)?.tabs.count == 2, "closing tab updates saved session")
relaunched.selectBrowser(relaunched.browsers[1])
precondition(BrowserSession.load(from: testSessionDefaults)?.selectedIndex == 1)
relaunched.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
for browser in relaunched.browsers { browser.closeTab() }
print("PASS: real app delegate saves tab order/blank tabs/selection, preserves session on shutdown, restores after relaunch and persists close/switch")

let address = BrowserController()
let addressFolder = root.appendingPathComponent("address space/board")
try FileManager.default.createDirectory(at: addressFolder, withIntermediateDirectories: true)
try Data("index".utf8).write(to: addressFolder.appendingPathComponent("index.html"))
testRemoteEnvironment = ["GROUP_HOME": root.appendingPathComponent("address space").path]
address.connect(profile)
waitFor("address fixture connected") { !address.busy && address.client?.isUsable == true }
let openedBeforeAddress = testOpened.count
address.navigate("  $GROUP_HOME/board/index.html \n", typed: true)
waitFor("file address opens parent and selects item") { !address.busy && !address.filtering && address.visible.indices.contains(address.table.selectedRow) }
precondition(address.path.hasSuffix("/address space/board") && address.visible[address.table.selectedRow].name == "index.html")
precondition(testOpened.count == openedBeforeAddress && address.openingDownload == nil)
let addressHistory = address.backHistory
address.navigate("$UNDEFINED/path", typed: true)
waitFor("undefined variable leaves current directory intact") { !address.busy && testErrors.last?.contains("UNDEFINED") == true }
precondition(address.path.hasSuffix("/address space/board") && address.backHistory == addressHistory)
address.disconnect(); address.closeTab()
print("PASS: typed file path selects parent entry without download/editor; undefined variable preserves current directory and history")
