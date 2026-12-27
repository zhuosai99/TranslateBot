import AppKit
import Foundation
import TranslateBotCore

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    struct TargetAppInfo {
        let bundleID: String
        let displayName: String
    }

    var isEnabledProvider: (() -> Bool)?
    var triggerModeProvider: (() -> TriggerMode)?
    var currentTargetAppProvider: (() -> TargetAppInfo?)?
    var isAppExcludedProvider: ((String) -> Bool)?

    var onToggleEnabled: (() -> Void)?
    var onSelectTriggerMode: ((TriggerMode) -> Void)?
    var onToggleExcludeCurrentApp: ((String) -> Void)?
    var onManualTranslate: (() -> Void)?
    var onTestFloatingPanel: (() -> Void)?
    var onOpenDiagnosticLog: (() -> Void)?
    var onOpenAccessibilitySettings: (() -> Void)?
    var onQuit: (() -> Void)?

    private let statusItem: NSStatusItem
    private let menu: NSMenu

    private let toggleEnabledItem: NSMenuItem
    private let triggerModeMenu: NSMenu
    private let smartAutoItem: NSMenuItem
    private let iconConfirmItem: NSMenuItem
    private let hotkeyOnlyItem: NSMenuItem
    private let engineInfoItem: NSMenuItem
    private let excludeCurrentAppItem: NSMenuItem
    private let accessibilityStatusItem: NSMenuItem
    private let openAccessibilityItem: NSMenuItem
    private let manualTranslateItem: NSMenuItem
    private let testFloatingPanelItem: NSMenuItem
    private let openDiagnosticLogItem: NSMenuItem
    private let quitItem: NSMenuItem

    private var currentExcludeBundleID: String?
    private var hasSymbolImage = false

    init(engineSummary: String = "内核: agy · Helium · 思考:低") {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu = NSMenu()

        toggleEnabledItem = NSMenuItem(
            title: "启用划词翻译",
            action: #selector(handleToggleEnabled),
            keyEquivalent: ""
        )

        triggerModeMenu = NSMenu(title: "触发模式")
        smartAutoItem = NSMenuItem(
            title: "智能划词直译（默认）",
            action: #selector(handleSelectSmartAuto),
            keyEquivalent: ""
        )
        iconConfirmItem = NSMenuItem(
            title: "划词图标确认",
            action: #selector(handleSelectIconConfirm),
            keyEquivalent: ""
        )
        hotkeyOnlyItem = NSMenuItem(
            title: "仅快捷键 ⌥T",
            action: #selector(handleSelectHotkeyOnly),
            keyEquivalent: ""
        )

        engineInfoItem = NSMenuItem(title: engineSummary, action: nil, keyEquivalent: "")
        engineInfoItem.isEnabled = false

        excludeCurrentAppItem = NSMenuItem(
            title: "忽略当前应用",
            action: #selector(handleToggleExcludeCurrentApp),
            keyEquivalent: ""
        )

        accessibilityStatusItem = NSMenuItem(
            title: "辅助功能权限: 未授权",
            action: nil,
            keyEquivalent: ""
        )
        accessibilityStatusItem.isEnabled = false

        openAccessibilityItem = NSMenuItem(
            title: "打开辅助功能设置…",
            action: #selector(handleOpenAccessibilitySettings),
            keyEquivalent: ""
        )

        manualTranslateItem = NSMenuItem(
            title: "立即翻译当前选中 (⌥T)",
            action: #selector(handleManualTranslate),
            keyEquivalent: ""
        )

        testFloatingPanelItem = NSMenuItem(
            title: "测试浮窗翻译",
            action: #selector(handleTestFloatingPanel),
            keyEquivalent: ""
        )

        openDiagnosticLogItem = NSMenuItem(
            title: "打开诊断日志…",
            action: #selector(handleOpenDiagnosticLog),
            keyEquivalent: ""
        )

        quitItem = NSMenuItem(
            title: "退出 TranslateBot",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )

        super.init()

        configureStatusButton()
        configureMenu()
        refreshMenuState()
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }

        if let symbolImage = NSImage(
            systemSymbolName: "character.book.closed",
            accessibilityDescription: "TranslateBot"
        ) {
            symbolImage.isTemplate = true
            button.image = symbolImage
            hasSymbolImage = true
        } else {
            hasSymbolImage = false
        }

        updateStatusButtonAppearance(trusted: AccessibilityHelper.isTrusted())
    }

    private func updateStatusButtonAppearance(trusted: Bool) {
        guard let button = statusItem.button else { return }

        if trusted {
            if hasSymbolImage {
                button.imagePosition = .imageOnly
                button.title = ""
            } else {
                button.title = "译"
            }
            button.toolTip = "TranslateBot 划词翻译"
        } else {
            if hasSymbolImage {
                button.imagePosition = .imageLeading
                button.title = " !"
            } else {
                button.title = "译 !"
            }
            button.toolTip = "TranslateBot（未授予辅助功能权限）"
        }
    }

    private func configureMenu() {
        menu.delegate = self
        menu.autoenablesItems = false

        toggleEnabledItem.target = self
        smartAutoItem.target = self
        iconConfirmItem.target = self
        hotkeyOnlyItem.target = self
        excludeCurrentAppItem.target = self
        openAccessibilityItem.target = self
        manualTranslateItem.target = self
        testFloatingPanelItem.target = self
        openDiagnosticLogItem.target = self
        quitItem.target = self

        triggerModeMenu.autoenablesItems = false
        triggerModeMenu.addItem(smartAutoItem)
        triggerModeMenu.addItem(iconConfirmItem)
        triggerModeMenu.addItem(hotkeyOnlyItem)

        let triggerModeRootItem = NSMenuItem(title: "触发模式", action: nil, keyEquivalent: "")
        triggerModeRootItem.submenu = triggerModeMenu

        menu.addItem(toggleEnabledItem)
        menu.addItem(triggerModeRootItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(engineInfoItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(excludeCurrentAppItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(accessibilityStatusItem)
        menu.addItem(openAccessibilityItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(manualTranslateItem)
        menu.addItem(testFloatingPanelItem)
        menu.addItem(openDiagnosticLogItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    func refreshMenuState() {
        let isEnabled = isEnabledProvider?() ?? true
        toggleEnabledItem.state = isEnabled ? .on : .off

        let mode = triggerModeProvider?() ?? .smartAuto
        smartAutoItem.state = (mode == .smartAuto) ? .on : .off
        iconConfirmItem.state = (mode == .iconConfirm) ? .on : .off
        hotkeyOnlyItem.state = (mode == .hotkeyOnly) ? .on : .off

        if let targetApp = currentTargetAppProvider?() {
            currentExcludeBundleID = targetApp.bundleID
            excludeCurrentAppItem.title = "忽略当前应用: \(targetApp.displayName)"
            excludeCurrentAppItem.isEnabled = true
            let excluded = isAppExcludedProvider?(targetApp.bundleID) ?? false
            excludeCurrentAppItem.state = excluded ? .on : .off
        } else {
            currentExcludeBundleID = nil
            excludeCurrentAppItem.title = "忽略当前应用: 无"
            excludeCurrentAppItem.isEnabled = false
            excludeCurrentAppItem.state = .off
        }

        let trusted = AccessibilityHelper.isTrusted()
        accessibilityStatusItem.title = trusted
            ? "辅助功能权限: 已授权"
            : "辅助功能权限: 未授权"
        updateStatusButtonAppearance(trusted: trusted)
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuState()
    }

    // MARK: - Actions

    @objc private func handleToggleEnabled() {
        onToggleEnabled?()
        refreshMenuState()
    }

    @objc private func handleSelectSmartAuto() {
        onSelectTriggerMode?(.smartAuto)
        refreshMenuState()
    }

    @objc private func handleSelectIconConfirm() {
        onSelectTriggerMode?(.iconConfirm)
        refreshMenuState()
    }

    @objc private func handleSelectHotkeyOnly() {
        onSelectTriggerMode?(.hotkeyOnly)
        refreshMenuState()
    }

    @objc private func handleToggleExcludeCurrentApp() {
        guard let bundleID = currentExcludeBundleID else { return }
        onToggleExcludeCurrentApp?(bundleID)
        refreshMenuState()
    }

    @objc private func handleOpenAccessibilitySettings() {
        onOpenAccessibilitySettings?()
    }

    @objc private func handleManualTranslate() {
        onManualTranslate?()
    }

    @objc private func handleTestFloatingPanel() {
        onTestFloatingPanel?()
    }

    @objc private func handleOpenDiagnosticLog() {
        onOpenDiagnosticLog?()
    }

    @objc private func handleQuit() {
        onQuit?()
    }
}
