import AppKit

@MainActor final class WindowDockState: NSObject {
    static let shared = WindowDockState()
    var openMainWindow: (() -> Void)?
    private var backgroundLaunch = false
    private var closeGeneration = 0

    private override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didUpdateNotification, object: nil)
        center.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
    }

    func start(inBackground: Bool) {
        backgroundLaunch = inBackground
        if inBackground {
            NSApp.setActivationPolicy(.accessory)
            // SwiftUI 可能在启动回调之后才创建主窗口，通知和下一轮事件循环都要覆盖。
            DispatchQueue.main.async { [weak self] in
                guard self?.backgroundLaunch == true else { return }
                NSApp.windows.filter(Self.isMainWindow).forEach { $0.orderOut(nil) }
            }
        }
    }

    func prepareToOpen() {
        // 重新打开时作废旧的关闭检查，避免 SwiftUI 创建窗口前被切回后台。
        closeGeneration += 1
        backgroundLaunch = false
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    }

    func reopenMainWindow() {
        prepareToOpen()
        // 后台启动时内容可能尚未 onAppear，已有的隐藏窗口可以直接恢复。
        if let window = NSApp.windows.first(where: Self.isMainWindow) { window.makeKeyAndOrderFront(nil) }
        else { openMainWindow?() }
    }

    static func isMainWindow(_ window: NSWindow) -> Bool {
        window.identifier?.rawValue == "main" || window.title == "iPad 控制台"
    }

    static func keepsDock(_ window: NSWindow) -> Bool {
        // 菜单栏弹层、工作表不单独占 Dock；最小化的窗口仍需要 Dock 来恢复。
        !window.isSheet && window.styleMask.contains(.titled) && (window.isVisible || window.isMiniaturized)
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, Self.keepsDock(window) else { return }
        if backgroundLaunch && Self.isMainWindow(window) { window.orderOut(nil); return }
        if NSApp.activationPolicy() != .regular { prepareToOpen() }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              !window.isSheet, window.styleMask.contains(.titled) else { return }
        closeGeneration += 1
        let generation = closeGeneration
        // willClose 仍在关闭事务内；下一轮按真实状态统计，不留下依赖成为 key 才清除的关闭标记。
        DispatchQueue.main.async { [weak self] in
            guard self?.closeGeneration == generation,
                  !NSApp.windows.contains(where: Self.keepsDock) else { return }
            if NSApp.activationPolicy() != .accessory { NSApp.setActivationPolicy(.accessory) }
        }
    }
}
