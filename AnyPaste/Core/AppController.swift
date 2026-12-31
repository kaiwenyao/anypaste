import AppKit
import SwiftUI

/// Central coordinator: owns the hotkey, the menu bar state and the typing flow.
final class AppController: ObservableObject {
    static let shared = AppController()

    let settings = AppSettings.shared

    @Published private(set) var isTyping = false
    @Published private(set) var sent = 0
    @Published private(set) var total = 0
    @Published private(set) var permissionGranted = PermissionService.isAccessibilityTrusted
    @Published private(set) var hotKeyError: String?
    @Published private(set) var menuBarItemVisible = true
    @Published private(set) var lastMessage: String?

    private var permissionTimer: Timer?
    private var hotKeySuspended = false

    private init() {}

    // MARK: - Lifecycle

    func start() {
        AppInfo.ensureDirectories()

        HotKeyManager.shared.onPressed = { [weak self] in
            self?.typeClipboardNow(fromMenu: false)
        }

        NotificationCenter.default.addObserver(
            forName: AppSettings.hotKeyDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyHotKey()
        }

        NotificationCenter.default.addObserver(
            forName: AppSettings.showInDockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.applyActivationPolicy()
            if !self.settings.showInDock && !self.menuBarItemVisible {
                HUDWindow.show("菜单栏图标当前不可用,已保留 Dock 图标作为入口")
            }
        }

        applyActivationPolicy()
        applyHotKey()
        startPermissionPolling()

        AppLog.info(
            "AnyPaste \(AppInfo.version) 已启动;热键=\(settings.hotKey.displayString);"
                + "键盘布局=\(KeyboardLayout.shared.displayName);辅助功能=\(permissionGranted)"
        )
    }

    /// Keeps the app reachable: a normal menu bar agent when the status item is
    /// presented and the Dock icon is turned off, a Dock-icon app otherwise.
    /// Toggling the preference or the menu bar availability both funnel through
    /// this single policy decision.
    func applyActivationPolicy() {
        let wantsDock = settings.showInDock || !menuBarItemVisible
        let policy: NSApplication.ActivationPolicy = wantsDock ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        guard NSApp.setActivationPolicy(policy) else {
            AppLog.error("激活策略切换失败: \(wantsDock ? "regular" : "accessory")")
            return
        }
        let reason = wantsDock
            ? (settings.showInDock ? "Dock 图标已启用" : "Dock 备用入口")
            : "仅菜单栏"
        AppLog.info("激活策略切换为 \(wantsDock ? "regular(\(reason))" : "accessory(\(reason))")")
        // Changing the activation policy can invalidate the Carbon hotkey
        // registration on some macOS builds, so register again.
        DispatchQueue.main.async { [weak self] in self?.applyHotKey() }
    }

    func setMenuBarItemVisible(_ visible: Bool) {
        guard menuBarItemVisible != visible else { return }
        menuBarItemVisible = visible
        applyActivationPolicy()
        // Only explain the Dock icon when it exists *because* the status item
        // is missing; with the Dock icon already enabled there is nothing to
        // announce.
        if !visible && !settings.showInDock {
            HUDWindow.show("菜单栏图标未显示,已启用 Dock 图标作为入口")
        }
    }

    func startPermissionPolling() {
        permissionTimer?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshPermission()
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    func refreshPermission() {
        let granted = PermissionService.isAccessibilityTrusted
        if granted != permissionGranted {
            permissionGranted = granted
            AppLog.info("辅助功能授权状态变更为 \(granted)")
            // A permission transition can also drop the hotkey registration.
            applyHotKey()
        }
    }

    // MARK: - Hotkey

    func applyHotKey() {
        guard settings.isEnabled, !hotKeySuspended else {
            HotKeyManager.shared.unregister()
            return
        }
        do {
            try HotKeyManager.shared.register(settings.hotKey)
            hotKeyError = nil
        } catch {
            hotKeyError = error.localizedDescription
            AppLog.error("热键注册失败: \(error.localizedDescription)")
        }
    }

    func suspendHotKey() {
        hotKeySuspended = true
        HotKeyManager.shared.unregister()
    }

    func resumeHotKey() {
        hotKeySuspended = false
        applyHotKey()
    }

    func applyHotKey(_ config: HotKeyConfig) throws {
        guard config.isUsable else {
            throw HotKeyManager.RegistrationError.failed(OSStatus(-1))
        }
        try HotKeyManager.shared.register(config)
        settings.hotKey = config
        hotKeyError = nil
    }

    // MARK: - Typing

    func typeClipboardNow(fromMenu: Bool, byTag: Bool = false) {
        AppLog.info("触发输入(fromMenu=\(fromMenu), byTag=\(byTag))")
        guard !isTyping else { return }
        guard settings.isEnabled else {
            HUDWindow.show("AnyPaste 已暂停")
            return
        }

        refreshPermission()
        guard permissionGranted else {
            HUDWindow.show("请先在系统设置的「辅助功能」中允许 AnyPaste")
            PermissionService.requestAccessibilityPrompt()
            PermissionService.openAccessibilitySettings()
            return
        }

        guard !PermissionService.isSecureInputEnabled else {
            HUDWindow.show("当前应用处于安全输入状态,无法模拟按键")
            return
        }

        guard let text = ClipboardService.text(), !text.isEmpty else {
            HUDWindow.show("剪贴板中没有可输入的文本")
            return
        }

        // A menu item needs the menu to dismiss before keystrokes land in the
        // previously focused app; the hotkey path can start almost immediately.
        let delay = fromMenu ? settings.menuTriggerDelayMs : 60
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            self?.beginTyping(text, byTag: byTag)
        }
    }

    func stopTyping() {
        KeystrokeTyper.shared.cancel()
    }

    private func beginTyping(_ text: String, byTag: Bool) {
        guard !isTyping else { return }
        isTyping = true
        sent = 0
        total = text.count
        lastMessage = nil

        let progress: (Int, Int) -> Void = { [weak self] sent, total in
            self?.sent = sent
            self?.total = total
        }
        let completion: (Result<Int, Error>) -> Void = { [weak self] result in
            guard let self else { return }
            self.isTyping = false
            switch result {
            case .success(let count) where byTag && count == 0:
                self.lastMessage = "没有可输入的标签"
                HUDWindow.show("剪贴板中没有可输入的标签")
            case .success(let count):
                AppLog.info(byTag ? "标签输入完成,共 \(count) 个按键" : "输入完成,共 \(count) 个字符")
                self.lastMessage = byTag ? "已完成标签输入(含 \(count) 个按键)" : "已输入 \(count) 个字符"
            case .failure(let error):
                AppLog.error("输入失败: \(error.localizedDescription)")
                self.lastMessage = error.localizedDescription
                HUDWindow.show(error.localizedDescription)
            }
        }

        if byTag {
            KeystrokeTyper.shared.startTags(
                text: text,
                separator: settings.tagSeparator,
                returnDelayMs: settings.tagReturnDelayMs,
                delayMs: settings.delayMs,
                progress: progress,
                completion: completion
            )
        } else {
            KeystrokeTyper.shared.start(
                text: text,
                delayMs: settings.delayMs,
                progress: progress,
                completion: completion
            )
        }
    }

    // MARK: - Menu bar presentation

    var menuBarTitle: String {
        if isTyping && settings.showProgress {
            return "\(sent)/\(total)"
        }
        return ""
    }

    var menuBarSymbol: String {
        if isTyping { return "keyboard.badge.ellipsis" }
        if !settings.isEnabled { return "pause.circle" }
        return permissionGranted ? "keyboard.badge.ellipsis" : "exclamationmark.triangle"
    }

    var statusText: String {
        if isTyping { return "正在输入 \(sent)/\(total)" }
        if !settings.isEnabled { return "已暂停(热键未启用)" }
        if !permissionGranted { return "缺少辅助功能权限" }
        return "就绪 · \(settings.hotKey.displayString)"
    }
}
