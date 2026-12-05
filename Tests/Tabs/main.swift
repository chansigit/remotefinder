import AppKit
let app = NSApplication.shared
let bar = BrowserTabBar(frame: NSRect(x: 0, y: 0, width: 800, height: 42))
let items = (0..<20).map { BrowserTabInfo(id: UUID(), title: "very-long-directory-\($0)", server: "Sherlock", detail: "server/path/\($0)") }
var selected: UUID?, closed: UUID?, added = 0
bar.onSelect = { selected = $0 }; bar.onClose = { closed = $0 }; bar.onNew = { added += 1 }
bar.update(items, selected: items.last!.id); bar.layoutSubtreeIfNeeded()
let scroll = bar.subviews.compactMap { $0 as? NSScrollView }.first!
let buttons = scroll.documentView!.subviews.compactMap { $0 as? NSButton }
precondition(buttons.allSatisfy { $0.accessibilityChildren()?.count == 2 }, "select and close remain separate accessible controls")
precondition(buttons.count == 20 && buttons.allSatisfy { $0.frame.width == 184 && $0.toolTip != nil })
precondition(scroll.documentVisibleRect.intersects(buttons.last!.frame), "active overflow tab is visible")
buttons[3].subviews.compactMap { $0 as? NSButton }.first!.performClick(nil)
precondition(selected == items[3].id, "tab click targets its own connection")
buttons[7].layoutSubtreeIfNeeded()
buttons[7].subviews.compactMap { $0 as? NSButton }.last!.performClick(nil)
precondition(closed == items[7].id && selected == items[3].id, "close targets its own tab without selecting it")
bar.subviews.compactMap { $0 as? NSButton }.first!.performClick(nil)
precondition(added == 1, "new-tab button invokes creation")
bar.frame.size.width = 320; bar.update(items, selected: items[10].id); bar.layoutSubtreeIfNeeded()
precondition(scroll.frame.maxX <= 320 - 60 && scroll.documentVisibleRect.contains(NSPoint(x: 1900 + 92, y: 20)), "narrow tab strip keeps active tab and controls reachable")
print("PASS: compact tab selection, isolated close, new tab, overflow and narrow-window layout")
