import AppKit
import Darwin

signal(SIGPIPE, SIG_IGN)
let application = NSApplication.shared

if CommandLine.arguments.dropFirst().first == "--askpass" {
    application.setActivationPolicy(.accessory)
    let prompt = CommandLine.arguments.dropFirst(2).joined(separator: " ")
    let mode = ProcessInfo.processInfo.environment["SSH_ASKPASS_PROMPT"] ?? ""
    let confirmation = mode == "confirm" || prompt.contains("(yes/no")
    let environment = ProcessInfo.processInfo.environment
    let interactive = environment["REMOTEFINDER_AUTH_INTERACTIVE"] != "0"
    let passwordPrompt = confirmation ? nil : SSHPasswordStore.passwordPrompt(prompt)
    let store = environment["REMOTEFINDER_PASSWORD_SERVICE"].map { SSHPasswordStore(service: $0) }
    var savedWasRejected = false
    var keychainNotice: String?
    if let passwordPrompt = passwordPrompt, let store = store, let directory = environment["REMOTEFINDER_AUTH_STATE"] {
        if SSHPasswordStore.claimSavedPassword(prompt: passwordPrompt, directory: directory) {
            do {
                if let password = try store.password(prompt: passwordPrompt, allowInteraction: interactive) {
                    let marker = URL(fileURLWithPath: directory).appendingPathComponent("used-saved-password")
                    guard FileManager.default.createFile(atPath: marker.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else { exit(1) }
                    print(password); exit(0)
                }
            } catch { keychainNotice = error.localizedDescription }
        } else { savedWasRejected = true }
    }
    // Background authentication may use a saved password but must never open a dialog.
    guard interactive else { exit(1) }
    let alert = NSAlert()
    alert.messageText = confirmation ? "确认 SSH 服务器指纹" : "SSH 身份验证"
    alert.informativeText = prompt
    if savedWasRejected { alert.informativeText += "\n\n上次密码未通过认证，请重新输入。" }
    if let notice = keychainNotice { alert.informativeText += "\n\n" + notice }
    alert.addButton(withTitle: confirmation ? "信任并连接" : "继续").toolTip = confirmation ? "信任显示的服务器指纹并连接" : "将输入提交给系统 SSH 以继续认证"
    alert.addButton(withTitle: "取消").toolTip = "取消 SSH 身份验证"
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 390, height: 26))
    field.setAccessibilityLabel(passwordPrompt == nil ? "认证信息" : "SSH 密码")
    let remember = NSButton(checkboxWithTitle: "保存密码到 macOS 钥匙串", target: nil, action: nil)
    remember.toolTip = "下次连接自动使用；验证码和私钥口令不会保存。可从文件菜单或常用连接菜单忘记密码。"
    if !confirmation {
        if passwordPrompt != nil && store != nil {
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 58))
            field.frame.origin.y = 32
            remember.frame = NSRect(x: 0, y: 0, width: 390, height: 24)
            content.addSubview(field); content.addSubview(remember); alert.accessoryView = content
        } else { alert.accessoryView = field }
    }
    let parentPID = getppid()
    let parentWatch = Timer(timeInterval: 0.3, repeats: true) { _ in
        if getppid() != parentPID { exit(1) }
    }
    RunLoop.current.add(parentWatch, forMode: .modalPanel)
    application.activate(ignoringOtherApps: true)
    if !confirmation { alert.window.initialFirstResponder = field }
    if alert.runModal() == .alertFirstButtonReturn {
        if let passwordPrompt = passwordPrompt, let store = store {
            do {
                if remember.state == .on {
                    try store.save(field.stringValue, prompt: passwordPrompt, label: environment["REMOTEFINDER_CONNECTION_LABEL"] ?? passwordPrompt)
                } else { try store.forget(prompt: passwordPrompt) }
            } catch {
                let warning = NSAlert(); warning.messageText = "密码未保存"
                warning.informativeText = error.localizedDescription + "\n本次连接仍会继续；下次可能需要重新输入密码。"
                warning.addButton(withTitle: "继续连接"); warning.runModal()
            }
        }
        print(confirmation ? "yes" : field.stringValue)
        exit(0)
    }
    exit(1)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var browsers: [BrowserController] = []
    private weak var activeBrowser: BrowserController?
    private var restoringSession = false
    private var terminating = false
    private func saveSession() {
        guard !restoringSession, !terminating else { return }
        BrowserSession(tabs: browsers.map { $0.restorationProfile },
                       selectedIndex: browsers.firstIndex { $0 === activeBrowser } ?? 0).save()
    }
    @objc func newTab() { if let browser = activeBrowser { browser.newTab() } else { addBrowser() } }
    private lazy var transfers = BrowserController.makeTransfers()
    private var fileMenu: NSMenu?
    private func refreshTabs() {
        let items = browsers.map { $0.tabInfo }
        for browser in browsers { browser.tabBar.update(items, selected: browser.tabID) }
        saveSession()
    }
    private func selectBrowser(_ browser: BrowserController) {
        if let previous = activeBrowser, previous !== browser, let frame = previous.window?.frame {
            previous.window?.orderOut(nil); browser.window?.setFrame(frame, display: false)
        }
        activeBrowser = browser
        browser.showWindow(nil); browser.window?.makeKeyAndOrderFront(nil); browser.onActivate?()
    }
    private func addBrowser(connection: ConnectionProfile? = nil, beside previous: BrowserController? = nil, restoring: Bool = false) {
        let browser = BrowserController(transfers: transfers)
        browsers.append(browser)
        browser.onActivate = { [weak self, weak browser] in
            guard let self = self, let browser = browser else { return }
            self.activeBrowser = browser
            for item in self.fileMenu?.items ?? [] { item.target = item.action == #selector(AppDelegate.newTab) ? self : browser }
            self.refreshTabs()
        }
        browser.onTabInfoChange = { [weak self] in self?.refreshTabs() }
        browser.tabBar.onSelect = { [weak self] id in
            guard let self = self, let target = self.browsers.first(where: { $0.tabID == id }) else { return }
            self.selectBrowser(target)
        }
        browser.tabBar.onClose = { [weak self] id in self?.browsers.first(where: { $0.tabID == id })?.closeTab() }
        browser.onSwitchTab = { [weak self, weak browser] offset in
            guard let self = self, let index = self.browsers.firstIndex(where: { $0 === browser }), !self.browsers.isEmpty else { return }
            self.selectBrowser(self.browsers[(index + offset + self.browsers.count) % self.browsers.count])
        }
        browser.onNewTab = { [weak self, weak browser] connection in self?.addBrowser(connection: connection, beside: browser) }
        browser.onClose = { [weak self, weak browser] in
            guard let self = self else { return }
            let frame = browser?.window?.frame
            self.browsers.removeAll { $0 === browser }
            if self.activeBrowser === browser {
                self.activeBrowser = nil
                if let next = self.browsers.last {
                    if let frame = frame { next.window?.setFrame(frame, display: false) }
                    self.selectBrowser(next)
                }
            }
            for item in self.fileMenu?.items ?? [] { item.target = item.action == #selector(AppDelegate.newTab) ? self : self.activeBrowser }
            self.refreshTabs()
        }
        if !restoring { selectBrowser(browser) }
        if let connection = connection { browser.connect(connection, restoring: restoring) }
        refreshTabs()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.applicationIconImage = Bundle.main.image(forResource: "RemoteFinder")
        let menu = NSMenu()
        let appItem = NSMenuItem(); let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 RemoteFinder", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 RemoteFinder", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu; menu.addItem(appItem)
        let fileItem = NSMenuItem(); let fileMenu = NSMenu(title: "文件")
        self.fileMenu = fileMenu
        fileMenu.addItem(withTitle: "新建标签页", action: #selector(AppDelegate.newTab), keyEquivalent: "t")
        fileMenu.items.last?.toolTip = "在新标签页打开当前连接；也可选择其他服务器"
        fileMenu.addItem(withTitle: "关闭标签页", action: #selector(BrowserController.closeTab), keyEquivalent: "w")
        fileMenu.addItem(withTitle: "下一个标签页", action: #selector(BrowserController.nextTab), keyEquivalent: "\t")
        fileMenu.items.last?.keyEquivalentModifierMask = [.control]
        fileMenu.addItem(withTitle: "上一个标签页", action: #selector(BrowserController.previousTab), keyEquivalent: "\t")
        fileMenu.items.last?.keyEquivalentModifierMask = [.control, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "连接服务器…", action: #selector(BrowserController.showConnect), keyEquivalent: "k")
        fileMenu.addItem(withTitle: "新建文件夹…", action: #selector(BrowserController.createFolder), keyEquivalent: "n")
        fileMenu.items.last?.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.items.last?.toolTip = "在当前远程目录下新建文件夹"
        fileMenu.addItem(withTitle: "上传文件或文件夹…", action: #selector(BrowserController.chooseUploads), keyEquivalent: "u")
        fileMenu.addItem(withTitle: "传输与正在编辑…", action: #selector(BrowserController.showTransfers), keyEquivalent: "j")
        fileMenu.addItem(withTitle: "打开", action: #selector(BrowserController.openSelected), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "取消下载", action: #selector(BrowserController.cancelDownload), keyEquivalent: "")
        fileMenu.addItem(withTitle: "管理下载缓存…", action: #selector(BrowserController.manageCache), keyEquivalent: "")
        fileMenu.addItem(withTitle: "收藏当前目录…", action: #selector(BrowserController.saveCurrentLocation), keyEquivalent: "d")
        fileMenu.addItem(withTitle: "重命名选中项目…", action: #selector(BrowserController.renameSelected), keyEquivalent: "")
        fileMenu.addItem(withTitle: "刷新", action: #selector(BrowserController.refresh), keyEquivalent: "r")
        fileMenu.addItem(withTitle: "前往文件夹…", action: #selector(BrowserController.focusPath), keyEquivalent: "l")
        fileMenu.addItem(withTitle: "目录变量…", action: #selector(BrowserController.configurePathVariables), keyEquivalent: "")
        fileMenu.items.last?.toolTip = "为当前服务器保存 $GROUP_HOME 等变量对应的远程目录"
        fileMenu.addItem(withTitle: "显示 / 隐藏隐藏文件", action: #selector(BrowserController.toggleHidden), keyEquivalent: ".")
        fileMenu.items.last?.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "忘记连接密码…", action: #selector(BrowserController.forgetCurrentPassword), keyEquivalent: "")
        fileMenu.addItem(withTitle: "断开连接", action: #selector(BrowserController.disconnect), keyEquivalent: "")
        fileItem.submenu = fileMenu; menu.addItem(fileItem)
        let editItem = NSMenuItem(); let editMenu = NSMenu(title: "编辑")
        for (name, action, key) in [("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            editMenu.addItem(withTitle: name, action: Selector(action), keyEquivalent: key)
        }
        editItem.submenu = editMenu; menu.addItem(editItem)
        NSApplication.shared.mainMenu = menu
        if let session = BrowserSession.load(), !session.tabs.isEmpty {
            restoringSession = true
            for connection in session.tabs { addBrowser(connection: connection, restoring: true) }
            selectBrowser(browsers[session.selectedIndex])
            restoringSession = false
            saveSession()
        } else { addBrowser() }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { if let browser = activeBrowser ?? browsers.last { selectBrowser(browser) } else { addBrowser() } }; return true
    }
    func applicationWillTerminate(_ notification: Notification) {
        saveSession(); terminating = true
        for browser in browsers { browser.disconnect() }
        transfers.shutdown()
    }
}

let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
