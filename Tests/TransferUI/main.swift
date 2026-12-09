import AppKit
let app = NSApplication.shared
let panel = TransferWindow()
func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
let views = descendants(panel.window!.contentView!)
let table = views.compactMap { $0 as? NSTableView }.first!
let buttons = Dictionary(uniqueKeysWithValues: views.compactMap { $0 as? NSButton }.compactMap { button in button.identifier.map { ($0.rawValue, button) } })
let more = views.compactMap { $0 as? NSPopUpButton }.first!
var item = TransferItem(connection: ConnectionProfile(host: "fixture"), remote: "/file.txt", local: URL(fileURLWithPath: "/tmp/file.txt"), editing: false, temporary: "/.partial")
func select(_ value: TransferItem) {
    panel.items = [value]; table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    panel.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
}
func visible() -> Set<String> { Set(buttons.filter { !$0.value.isHidden }.keys) }
select(item)
precondition(visible() == ["pause", "local"] && buttons["pause"]?.title == "暂停上传")
var performed: String?
panel.action = { id, action in precondition(id == item.id); performed = action }
buttons["pause"]!.performClick(nil); precondition(performed == "pause")
item.state = "stopped"; item.snapshot = URL(fileURLWithPath: "/tmp/frozen"); select(item)
precondition(visible() == ["retry", "local"] && buttons["retry"]?.title == "继续上传" && !more.isHidden)
buttons["retry"]!.performClick(nil); precondition(performed == "retry")
let menuItems = more.itemArray.map(ObjectIdentifier.init)
item.completedBytes = 100; select(item)
precondition(more.itemArray.map(ObjectIdentifier.init) == menuItems, "progress refresh preserves an open action menu")
item.state = "conflict"; select(item)
precondition(visible() == ["copy", "overwrite", "local"] && buttons["copy"]?.title == "另存一份")
item.isFolder = true; select(item)
precondition(visible() == ["copy", "local"], "folder conflicts never offer overwrite")
item.isFolder = false; item.editing = true; select(item)
precondition(visible() == ["overwrite", "reload", "local"] && !more.isHidden)
precondition(buttons["reload"]?.title == "用服务器版本更新本地…")
item.state = "watching"; select(item)
precondition(visible() == ["pause", "local"] && buttons["pause"]?.title == "暂停自动同步")
item.editing = false; item.isDownload = true; item.state = "queued"; select(item)
precondition(visible() == ["pause", "local"] && buttons["pause"]?.title == "取消下载")
item.state = "stopped"; select(item)
precondition(visible() == ["local"] && more.isHidden, "downloads do not offer upload actions or unsupported resume")
item.state = "done"; select(item); precondition(visible() == ["local"])
precondition(buttons.values.filter { !$0.isHidden }.allSatisfy { $0.toolTip?.isEmpty == false })
print("PASS: contextual transfer actions, plain language, action routing, file/folder conflict safety, editor direction choices, download cancellation and tooltips")
