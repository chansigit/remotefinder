import AppKit

struct BrowserTabInfo {
    let id: UUID
    let title: String
    let server: String
    let detail: String
}

private final class BrowserTabButton: NSButton {
    var info: BrowserTabInfo
    var selected: Bool
    var onClose: (() -> Void)?
    private var hovered = false
    private var tracking: NSTrackingArea?
    private let closeButton = NSButton()
    private let selectionButton = NSButton()
    private let teal = NSColor(calibratedRed: 0, green: 0.43, blue: 0.41, alpha: 1)

    init(_ info: BrowserTabInfo, selected: Bool) {
        self.info = info; self.selected = selected
        super.init(frame: .zero)
        isBordered = false; title = ""; focusRingType = .none
        toolTip = info.detail
        setAccessibilityLabel("标签页：\(info.title) · \(info.server)\(selected ? "，已选中" : "")")
        selectionButton.title = ""; selectionButton.isTransparent = true; selectionButton.isBordered = false
        selectionButton.toolTip = info.detail
        selectionButton.setAccessibilityLabel("标签页：\(info.title) · \(info.server)\(selected ? "，已选中" : "")")
        selectionButton.target = self; selectionButton.action = #selector(selectTab)
        addSubview(selectionButton)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭标签页")
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.isBordered = false; closeButton.contentTintColor = .secondaryLabelColor
        closeButton.toolTip = "关闭“\(info.title)”；后台传输继续"
        closeButton.setAccessibilityLabel("关闭标签页：\(info.title)")
        closeButton.target = self; closeButton.action = #selector(closeTab)
        addSubview(closeButton)
        setAccessibilityElement(false)
        setAccessibilityChildren([selectionButton, closeButton])
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func selectTab() { if let action = action { NSApplication.shared.sendAction(action, to: target, from: self) } }
    @objc private func closeTab() { onClose?() }
    override func layout() {
        super.layout(); selectionButton.frame = NSRect(x: 0, y: 0, width: bounds.width - 28, height: bounds.height)
        closeButton.frame = NSRect(x: bounds.width - 27, y: 10, width: 20, height: 22)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: 7, yRadius: 7)
        (selected ? NSColor.white : NSColor(calibratedWhite: hovered ? 0.91 : 0.945, alpha: 1)).setFill(); shape.fill()
        (selected ? teal.withAlphaComponent(0.32) : NSColor.black.withAlphaComponent(0.055)).setStroke(); shape.lineWidth = 1; shape.stroke()
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        let width = max(0, bounds.width - 46)
        (info.title as NSString).draw(in: NSRect(x: 12, y: 6, width: width, height: 16), withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: selected ? .semibold : .medium), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        (info.server as NSString).draw(in: NSRect(x: 12, y: 23, width: width, height: 13), withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: selected ? teal : NSColor.secondaryLabelColor, .paragraphStyle: paragraph])
    }
}

final class BrowserTabBar: NSView {
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onNew: (() -> Void)?
    private let scroll = NSScrollView()
    private let document = NSView()
    private let add = NSButton()
    private let more = NSButton()
    private var items: [BrowserTabInfo] = []
    private var selected: UUID?
    private var buttons: [BrowserTabButton] = []
    private var revealSelected = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false; scroll.contentView.drawsBackground = false
        scroll.hasHorizontalScroller = false; scroll.hasVerticalScroller = false
        scroll.documentView = document
        addSubview(scroll)
        for (button, symbol, help, action) in [(add, "plus", "新建标签页（⌘T）", #selector(newTab)), (more, "chevron.down", "显示所有标签页", #selector(allTabs))] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
            button.isBordered = false; button.contentTintColor = .secondaryLabelColor
            button.toolTip = help; button.setAccessibilityLabel(help)
            button.target = self; button.action = action; addSubview(button)
        }
        setAccessibilityLabel("浏览标签栏")
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(_ items: [BrowserTabInfo], selected: UUID) {
        self.items = items; self.selected = selected
        buttons.forEach { $0.removeFromSuperview() }
        buttons = items.enumerated().map { index, item in
            let button = BrowserTabButton(item, selected: item.id == selected)
            button.tag = index; button.target = self; button.action = #selector(selectTab(_:))
            button.onClose = { [weak self] in self?.onClose?(item.id) }
            document.addSubview(button); return button
        }
        revealSelected = true; needsLayout = true
    }
    override func layout() {
        super.layout()
        let available = max(0, bounds.width - 64)
        let tabWidth: CGFloat = 184
        let documentWidth = CGFloat(buttons.count) * (tabWidth + 6)
        let visibleWidth = min(available, documentWidth)
        scroll.frame = NSRect(x: 0, y: 0, width: visibleWidth, height: 42)
        document.frame = NSRect(x: 0, y: 0, width: max(visibleWidth, documentWidth), height: 42)
        for (index, button) in buttons.enumerated() { button.frame = NSRect(x: CGFloat(index) * (tabWidth + 6), y: 0, width: tabWidth, height: 42) }
        add.frame = NSRect(x: visibleWidth + 3, y: 6, width: 28, height: 30)
        more.frame = NSRect(x: visibleWidth + 33, y: 6, width: 28, height: 30)
        more.isHidden = documentWidth <= available
        if revealSelected, let button = buttons.first(where: { $0.info.id == selected }) {
            button.scrollToVisible(button.bounds); revealSelected = false
        }
    }
    @objc private func newTab() { onNew?() }
    @objc private func selectTab(_ sender: NSButton) { if items.indices.contains(sender.tag) { onSelect?(items[sender.tag].id) } }
    @objc private func allTabs() {
        let menu = NSMenu()
        for (index, item) in items.enumerated() {
            let entry = menu.addItem(withTitle: "\(item.title) — \(item.server)", action: #selector(selectMenuTab(_:)), keyEquivalent: "")
            entry.tag = index; entry.target = self; entry.state = item.id == selected ? .on : .off; entry.toolTip = item.detail
        }
        menu.popUp(positioning: nil, at: NSPoint(x: more.frame.minX, y: more.frame.minY), in: self)
    }
    @objc private func selectMenuTab(_ sender: NSMenuItem) { if items.indices.contains(sender.tag) { onSelect?(items[sender.tag].id) } }
}
