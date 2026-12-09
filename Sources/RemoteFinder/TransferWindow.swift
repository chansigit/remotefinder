import AppKit

final class TransferProgress: NSProgressIndicator {
    var onClick: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

final class TransferWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private var buttons: [String: NSButton] = [:]
    private let explanation = NSTextField(wrappingLabelWithString: "选择一个任务，查看可用操作。")
    private let more = NSPopUpButton(frame: .zero, pullsDown: true)
    private var allowedActions = Set<String>()
    private var actionContext: String?
    var items: [TransferItem] = [] { didSet { let selected = table.selectedRow; table.reloadData(); if items.indices.contains(selected) { table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false) }; updateButtons() } }
    var action: ((UUID, String) -> Void)?
    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.tabbingMode = .disallowed
        window.title = "传输与正在编辑"; window.minSize = NSSize(width: 760, height: 300)
        super.init(window: window)
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = table
        for (id, title, width) in [("name", "文件", 220.0), ("progress", "进度", 170.0), ("state", "状态", 440.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = CGFloat(width); table.addTableColumn(column)
        }
        table.dataSource = self; table.delegate = self; table.rowHeight = 30
        table.setAccessibilityLabel("上传、下载与自动同步任务")
        let buttons = NSStackView(); buttons.spacing = 8
        for value in ["retry", "copy", "overwrite", "reload", "pause", "local"] {
            let button = NSButton(title: "", target: self, action: #selector(performAction(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(value); button.bezelStyle = .rounded
            buttons.addArrangedSubview(button); self.buttons[value] = button
        }
        more.bezelStyle = .rounded; more.toolTip = "其他操作：仅在需要从头重传时使用"
        buttons.addArrangedSubview(more)
        explanation.textColor = .secondaryLabelColor; explanation.font = .systemFont(ofSize: 12)
        let help = NSTextField(labelWithString: "同时传输 2 项 · 其余自动排队")
        help.textColor = .tertiaryLabelColor; help.font = .systemFont(ofSize: 11)
        let stack = NSStackView(views: [scroll, explanation, buttons, help]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        window.contentView?.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -12), stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 12), stack.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor, constant: -12), scroll.widthAnchor.constraint(equalTo: stack.widthAnchor), explanation.widthAnchor.constraint(equalTo: stack.widthAnchor), scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150)])
        window.center()
        updateButtons()
    }
    required init?(coder: NSCoder) { fatalError() }
    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }
    private func updateButtons() {
        let selected = items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil
        let context = selected.map { "\($0.id):\($0.state):\($0.phase != nil):\($0.editing):\($0.isDownload == true):\($0.isFolder == true):\($0.snapshot != nil)" } ?? "none"
        guard context != actionContext else { return } // Progress ticks must not dismiss an open More menu.
        actionContext = context
        allowedActions.removeAll(); buttons.values.forEach { $0.isHidden = true }
        more.removeAllItems(); more.addItem(withTitle: "更多…"); more.isHidden = true
        guard items.indices.contains(table.selectedRow) else { explanation.stringValue = "选择一个任务，查看可用操作。"; return }
        let item = items[table.selectedRow]
        func show(_ value: String, _ title: String, _ help: String) {
            allowedActions.insert(value)
            buttons[value]?.title = title; buttons[value]?.toolTip = help; buttons[value]?.isHidden = false
        }
        show("local", "在 Finder 中查看", "找到这项任务的本地文件；文件尚未下载时打开目标文件夹。")
        if item.state == "stopping" { explanation.stringValue = "正在停止传输，请稍候。已上传的数据会保留。"; return }
        if item.isDownload == true {
            if item.state == "queued" || item.phase != nil {
                show("pause", "取消下载", "取消这项下载并清理未完成的文件；其他任务继续。")
                explanation.stringValue = "正在下载到本地。取消后如需重新下载，请再次把文件拖到 Finder。"
            } else { explanation.stringValue = item.state == "done" ? "已下载到本地。修改这份文件不会自动更新服务器。" : "这项下载没有完成。需要继续时，请重新把文件拖到 Finder。" }
            return
        }
        if item.state == "queued" || item.state == "preparing" || item.phase != nil || item.state == "watching" {
            show("pause", item.editing ? "暂停自动同步" : "暂停上传", "仅暂停这项任务，保留上传副本和续传数据；其他任务继续。")
            explanation.stringValue = item.editing ? "本地编辑器保存后，会自动更新服务器文件。暂停后将不再自动上传修改。" : "上传在后台进行。暂停后保留已传数据，稍后可以继续。"
        } else if item.state == "conflict" {
            show("copy", "另存一份", "给上传的文件或文件夹加上新名字，服务器上原来的内容保持不变。")
            explanation.stringValue = "服务器已有同名内容或内容发生了变化。另存一份会使用新名字，保留双方内容。"
            if item.isFolder != true {
                show("overwrite", item.editing ? "用本地版本更新服务器…" : "替换服务器文件…", "使用本次上传副本替换服务器文件；确认前会说明替换内容。")
                if item.editing {
                    show("reload", "用服务器版本更新本地…", "下载服务器版本替换本地工作文件；原本地内容另存为 backup 文件。")
                    // Keep the common conflict choices on the surface; the copy action remains available below.
                    buttons["copy"]?.isHidden = true
                }
            }
        } else if item.state == "done" {
            explanation.stringValue = "上传完成，服务器已收到这项内容。"
        } else {
            show("retry", item.editing ? "恢复自动同步" : item.snapshot == nil ? "重试上传" : "继续上传",
                 item.snapshot == nil ? "重新准备本地文件并上传。" : "先核对已上传内容，再接着上传；不会盲目覆盖服务器文件。")
            explanation.stringValue = item.editing ? "自动同步已暂停。恢复后会检测本地修改并同步到服务器。" : item.snapshot == nil ? "上传尚未完成。重试会重新读取本地文件。" : "上传副本和续传数据已保留，点击“继续上传”接着传。"
        }
        func menuAction(_ value: String, _ title: String, _ help: String) {
            allowedActions.insert(value); more.isHidden = false
            let entry = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            entry.target = self; entry.representedObject = value; entry.toolTip = help; more.menu?.addItem(entry)
        }
        if item.state == "conflict" && item.editing && item.isFolder != true {
            menuAction("copy", "另存一份到服务器", "上传到一个新名字，保留服务器原文件。")
        }
        if ["stopped", "paused", "error"].contains(item.state), item.snapshot != nil {
            menuAction("restart", "放弃续传，从头上传…", "保留同一份上传内容，使用新的临时文件从头上传；不会直接替换目标文件。")
        }
    }
    @objc private func performAction(_ sender: NSButton) {
        if let value = sender.identifier?.rawValue { perform(value) }
    }
    @objc private func performMenuAction(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? String { perform(value) }
    }
    private func perform(_ value: String) {
        guard items.indices.contains(table.selectedRow), allowedActions.contains(value) else { return }
        let item = items[table.selectedRow]
        if value == "local" {
            let location = FileManager.default.fileExists(atPath: item.local.path) ? item.local : item.local.deletingLastPathComponent()
            NSWorkspace.shared.activateFileViewerSelecting([location]); return
        }
        if ["overwrite", "reload", "restart"].contains(value), let window = window {
            let alert = NSAlert()
            switch value {
            case "overwrite":
                alert.messageText = "用本次上传的内容替换服务器文件？"
                alert.informativeText = item.remote + "\n\n服务器现有内容将被替换；若它再次变化，会再次提示冲突。"
                alert.addButton(withTitle: "替换服务器文件")
            case "reload":
                alert.messageText = "用服务器版本更新本地工作文件？"
                alert.informativeText = item.local.path + "\n\n当前本地内容会另存为 backup 文件，然后下载服务器版本。之后本地保存仍会自动同步。"
                alert.addButton(withTitle: "更新本地文件")
            default:
                alert.messageText = "放弃续传，从头上传？"
                alert.informativeText = "将重新上传本次保存的副本，耗时和流量会增加。服务器原文件保持不变，直到上传成功提交。"
                alert.addButton(withTitle: "从头上传")
            }
            alert.addButton(withTitle: "取消")
            alert.beginSheetModal(for: window) { [weak self] result in
                guard let self = self, result == .alertFirstButtonReturn,
                      let current = self.items.first(where: { $0.id == item.id }), current.state == item.state,
                      current.phase == nil, current.conflictHash == item.conflictHash else { return }
                self.action?(item.id, value)
            }
        } else { action?(item.id, value) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = items[row]
        if tableColumn?.identifier.rawValue == "progress" {
            let bar = NSProgressIndicator(); bar.style = .bar; bar.controlSize = .small
            bar.minValue = 0; bar.maxValue = 100
            bar.isIndeterminate = item.phase != nil && item.percent == nil
            bar.doubleValue = Double(item.percent ?? 0)
            if bar.isIndeterminate { bar.startAnimation(nil) }
            bar.setAccessibilityLabel("传输进度")
            let label = NSTextField(labelWithString: item.percent.map { "\($0)%" } ?? "—")
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            let row = NSStackView(views: [bar, label]); row.spacing = 6; row.alignment = .centerY
            bar.widthAnchor.constraint(equalToConstant: 90).isActive = true
            row.toolTip = item.detail; return row
        }
        let status: String
        if ["paused", "stopped"].contains(item.state) {
            status = item.isDownload == true ? "下载已取消 · 请重新拖出" : item.editing ? "自动同步已暂停" : item.snapshot == nil ? "上传已暂停 · 可重试上传" : "上传已暂停 · 可继续上传"
        } else { status = item.detail }
        let text = NSTextField(labelWithString: tableColumn?.identifier.rawValue == "name" ? (item.remote as NSString).lastPathComponent : status)
        text.lineBreakMode = .byTruncatingMiddle; text.toolTip = "\(item.connection.label)\n\(item.remote)\n\(item.detail)\n\(item.local.path)"
        return text
    }
}
