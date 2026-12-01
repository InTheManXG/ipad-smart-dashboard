import AppKit

@MainActor private final class DockTestApplication: NSApplication {
    var windowsForTest: [NSWindow] = []
    var policyForTest: NSApplication.ActivationPolicy = .prohibited
    var policyChanges: [NSApplication.ActivationPolicy] = []
    override var windows: [NSWindow] { windowsForTest }
    override func activationPolicy() -> NSApplication.ActivationPolicy { policyForTest }
    override func setActivationPolicy(_ activationPolicy: NSApplication.ActivationPolicy) -> Bool {
        policyForTest = activationPolicy
        policyChanges.append(activationPolicy)
        return true
    }
}

@MainActor private final class DockTestWindow: NSWindow {
    var visibleForTest = false
    var miniaturizedForTest = false
    var sheetForTest = false
    override var isVisible: Bool { visibleForTest }
    override var isMiniaturized: Bool { miniaturizedForTest }
    override var isSheet: Bool { sheetForTest }
}

@main struct WindowDockStateTests {
    struct Failure: Error { let message: String }
    @MainActor static var checks = 0

    @MainActor static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
        checks += 1
    }

    @MainActor static func settleWindowEvents() async {
        // 关闭事务完成后才统计窗口；按相同主队列顺序等待，避免依赖固定休眠。
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor static func main() async throws {
        // 用应用子类记录策略变化，不显示窗口，也不改变测试进程在 Dock 中的真实状态。
        let app = DockTestApplication.shared as! DockTestApplication
        let main = DockTestWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let about = DockTestWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let menu = DockTestWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        let sharing = DockTestWindow(contentRect: .zero, styleMask: [.fullSizeContentView], backing: .buffered, defer: true)
        main.title = "iPad 控制台"
        about.title = "关于 iPad 控制台"
        sharing.title = "Window"

        try check(!WindowDockState.keepsDock(main), "不可见且未最小化的窗口不保留 Dock")
        main.visibleForTest = true
        try check(WindowDockState.keepsDock(main), "可见主窗口保留 Dock")
        main.visibleForTest = false
        main.miniaturizedForTest = true
        try check(WindowDockState.keepsDock(main), "最小化窗口仍需 Dock 恢复入口")
        main.visibleForTest = true
        main.sheetForTest = true
        try check(!WindowDockState.keepsDock(main), "工作表不单独保留 Dock")
        main.sheetForTest = false
        about.visibleForTest = true
        try check(WindowDockState.keepsDock(about), "独立关于或更新窗口保留 Dock")
        menu.visibleForTest = true
        try check(!WindowDockState.keepsDock(menu), "无标题菜单弹层不保留 Dock")
        menu.miniaturizedForTest = true
        try check(!WindowDockState.keepsDock(menu), "窗口状态不能使无标题弹层成为管理窗口")
        sharing.visibleForTest = true
        try check(!WindowDockState.keepsDock(sharing), "系统分享辅助窗口不保留 Dock")

        try check(WindowDockState.isMainWindow(main), "主窗口标题可识别")
        try check(!WindowDockState.isMainWindow(about), "关于窗口不当成启动时应隐藏的主窗口")
        about.identifier = NSUserInterfaceItemIdentifier("main")
        try check(WindowDockState.isMainWindow(about), "主窗口标识优先于展示标题")
        about.identifier = NSUserInterfaceItemIdentifier("main-extra")
        try check(!WindowDockState.isMainWindow(about), "相似标识不误识别为主窗口")
        about.identifier = NSUserInterfaceItemIdentifier("Main")
        try check(!WindowDockState.isMainWindow(about), "主窗口标识精确匹配")
        main.identifier = NSUserInterfaceItemIdentifier("other")
        try check(WindowDockState.isMainWindow(main), "标识不同仍可用固定主窗口标题识别")

        app.windowsForTest = [main, about, menu, sharing]
        WindowDockState.shared.start(inBackground: false)
        let center = NotificationCenter.default
        main.miniaturizedForTest = false
        about.visibleForTest = false
        app.policyForTest = .regular
        app.policyChanges.removeAll()
        center.post(name: NSWindow.willCloseNotification, object: main)
        try check(app.activationPolicy() == .regular && app.policyChanges.isEmpty,
                  "willClose 内不立即切换策略，避免与 AppKit 关闭事务重入")
        center.post(name: NSWindow.didUpdateNotification, object: main)
        main.visibleForTest = false
        await settleWindowEvents()
        try check(app.activationPolicy() == .accessory && app.policyChanges == [.accessory],
                  "最后一个真实窗口关闭后，下一轮事件循环只切换一次后台模式")

        // 恢复窗口不保证触发 didBecomeKey，不能依赖该通知清理持久关闭标记。
        main.visibleForTest = true
        center.post(name: NSWindow.didUpdateNotification, object: main)
        try check(app.activationPolicy() == .regular, "没有 didBecomeKey 的重新显示仍恢复 Dock")
        center.post(name: NSWindow.willCloseNotification, object: sharing)
        await settleWindowEvents()
        try check(app.activationPolicy() == .regular, "分享辅助窗口关闭不会隐藏已恢复主窗口的 Dock")

        center.post(name: NSWindow.willCloseNotification, object: main)
        main.visibleForTest = false
        main.visibleForTest = true
        center.post(name: NSWindow.didUpdateNotification, object: main)
        await settleWindowEvents()
        try check(app.activationPolicy() == .regular, "同轮关闭后重开，以最终可见状态保留 Dock")

        center.post(name: NSWindow.willCloseNotification, object: main)
        main.visibleForTest = false
        WindowDockState.shared.prepareToOpen()
        await settleWindowEvents()
        try check(app.activationPolicy() == .regular,
                  "关闭后显式打开会取消旧检查，SwiftUI 尚未创建新窗口时也不隐藏 Dock")
        main.visibleForTest = true
        center.post(name: NSWindow.didUpdateNotification, object: main)

        main.visibleForTest = false
        app.policyChanges.removeAll()
        center.post(name: NSWindow.willCloseNotification, object: sharing)
        center.post(name: NSWindow.willCloseNotification, object: menu)
        await settleWindowEvents()
        try check(app.activationPolicy() == .regular && app.policyChanges.isEmpty,
                  "打开真实窗口前的辅助窗口关闭不更改前台策略")

        main.visibleForTest = true
        about.visibleForTest = true
        center.post(name: NSWindow.willCloseNotification, object: main)
        main.visibleForTest = false
        await settleWindowEvents()
        try check(app.activationPolicy() == .regular, "关闭主窗口时独立关于窗口仍保留 Dock")
        center.post(name: NSWindow.willCloseNotification, object: about)
        about.visibleForTest = false
        await settleWindowEvents()
        try check(app.activationPolicy() == .accessory, "关于窗口也是最后一个窗口时关闭后进入后台")

        app.policyForTest = .regular
        app.policyChanges.removeAll()
        main.visibleForTest = true
        about.visibleForTest = true
        center.post(name: NSWindow.willCloseNotification, object: main)
        main.visibleForTest = false
        center.post(name: NSWindow.willCloseNotification, object: about)
        about.visibleForTest = false
        await settleWindowEvents()
        try check(app.activationPolicy() == .accessory && app.policyChanges == [.accessory],
                  "同轮关闭多个窗口时只执行最终状态的切换")

        app.policyForTest = .regular
        main.miniaturizedForTest = true
        about.visibleForTest = true
        center.post(name: NSWindow.willCloseNotification, object: about)
        about.visibleForTest = false
        await settleWindowEvents()
        try check(app.activationPolicy() == .regular, "最小化主窗口在其他窗口关闭后仍保留 Dock")
        main.miniaturizedForTest = false
        center.post(name: NSWindow.willCloseNotification, object: main)
        await settleWindowEvents()
        try check(app.activationPolicy() == .accessory, "关闭最后一个最小化窗口后进入后台")
        print("Dock 窗口生命周期 \(checks) 项检查通过：关闭事务、重开、辅助窗口、关于窗口与最小化")
    }
}
