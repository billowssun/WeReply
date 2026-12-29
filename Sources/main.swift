import Carbon.HIToolbox
import Cocoa
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    static private(set) var model = AppModel()
    var panel: FloatingPanel!

    func applicationDidFinishLaunching(_ n: Notification) {
        let m = Self.model
        panel = FloatingPanel(m)
        m.isVisible = { [weak self] in self?.panel.occlusionState.contains(.visible) == true }
        if let s = NSScreen.main?.visibleFrame { panel.setFrameOrigin(NSPoint(x: s.maxX - 400, y: s.maxY - 780)) }
        placed = panel.setFrameUsingName("main")
        panel.setFrameAutosaveName("main")
        m.onWeChat = { [weak self] in self?.follow() }
        m.isFocused = { [weak self] in self?.panel.isKeyWindow == true }
        m.onSpot = { [weak self] in self?.track($0, $1) }
        panel.orderFrontRegardless()
        buildMenu()
        registerHotKey()
        if CommandLine.arguments.contains("--sample") { m.loadSample() }
        m.start()
    }

    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { summon(); return true }

    func applicationDidBecomeActive(_ n: Notification) { if panel?.isMiniaturized == false { panel.orderFront(nil) } }

    func summon(focus: Bool = false) {
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        _ = settle()
        panel.orderFrontRegardless()
        if focus { panel.makeKey() } // 接着就能按 ⌘1 复制，不用碰鼠标
    }

    // MARK: 像侧栏一样跟着微信

    private var placed = false // 放过位置了，之后以用户摆的为准
    private var wechat: (id: CGWindowID, frame: CGRect)?

    /// 系统窗口列表以左上角为原点，换成界面用的左下角；再找出它在哪块屏幕
    private func locate(_ f: CGRect) -> (frame: CGRect, screen: CGRect)? {
        guard let top = NSScreen.screens.first?.frame.maxY else { return nil }
        let w = CGRect(x: f.minX, y: top - f.maxY, width: f.width, height: f.height)
        func share(_ s: NSScreen) -> CGFloat { let o = s.frame.intersection(w); return o.isNull ? 0 : o.width * o.height }
        return NSScreen.screens.max { share($0) < share($1) }.map { (w, $0.visibleFrame) }
    }

    /// 挡住聊天时挪到旁边；旁边放不下返回 false
    private func settle() -> Bool {
        guard let w = WeChatWatcher.frontFrame().flatMap(locate), Dock.covers(panel.frame, w.frame) else { return true }
        guard Self.model.follow, !Self.model.pinned, let r = Dock.beside(w.frame, size: panel.frame.size, in: w.screen) else { return false }
        panel.setFrame(r, display: true); return true
    }

    /// 切到微信时一起露出来，不抢键盘
    private func follow() {
        if Self.model.follow, panel.isVisible, !panel.isMiniaturized, settle() { panel.orderFrontRegardless() }
    }

    /// 微信挪动时跟着走；第一次用时贴到它旁边，和它一样高
    private func track(_ id: CGWindowID, _ f: CGRect) {
        guard NSEvent.pressedMouseButtons == 0, !panel.isMiniaturized, let w = locate(f) else { return } // 正在拖，等松手
        let old = wechat; wechat = (id, w.frame)
        if !placed {
            placed = true
            if let r = Dock.beside(w.frame, size: CGSize(width: 380, height: max(w.frame.height, 640)), in: w.screen) { panel.setFrame(r, display: true) }
        } else if Self.model.follow, let old, old.id == id, let r = Dock.follow(panel.frame, from: old.frame, to: w.frame, in: w.screen) { panel.setFrame(r, display: true) }
    }

    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        guard Self.model.hasPending else { return .terminateNow }
        panel.orderOut(nil) // 窗口先关掉，后台把没归档的消息整理完再退出
        Task { await Self.model.flush(); s.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    @objc func openSettings() { summon(); Self.model.showSettings = true }

    private func buildMenu() { // 没有编辑菜单的话，输入框里 ⌘C/⌘V 不起作用
        let bar = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let sub = NSMenu(title: title)
            for (t, s, k) in items { sub.addItem(withTitle: t, action: s, keyEquivalent: k) }
            let it = NSMenuItem(); it.submenu = sub; bar.addItem(it)
        }
        add("WeReply", [("设置…", #selector(openSettings), ","), ("隐藏", #selector(NSApplication.hide(_:)), "h"), ("退出", #selector(NSApplication.terminate(_:)), "q")])
        add("编辑", [("撤销", Selector(("undo:")), "z"), ("剪切", #selector(NSText.cut(_:)), "x"), ("拷贝", #selector(NSText.copy(_:)), "c"),
                    ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")])
        add("窗口", [("关闭", #selector(NSWindow.performClose(_:)), "w"), ("最小化", #selector(NSWindow.performMiniaturize(_:)), "m")])
        NSApp.mainMenu = bar
    }

    private func registerHotKey() { // ⌥⌘R
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in (NSApp.delegate as? AppDelegate)?.summon(focus: true); AppDelegate.model.summoned() }
            return noErr
        }, 1, &spec, nil, nil)
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | optionKey), EventHotKeyID(signature: 0x57585250, id: 1),
                            GetApplicationEventTarget(), 0, &ref)
    }
}

signal(SIGPIPE, SIG_IGN) // 命令行进程意外退出时，写入报错而不是带崩应用
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
