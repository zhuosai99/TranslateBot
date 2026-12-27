import AppKit
import Foundation
import TranslateBotCore
import TranslateBotUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum DefaultsKey {
        static let triggerMode = "TranslateBot.triggerMode"
        static let isEnabled = "TranslateBot.isEnabled"
        static let excludedBundleIDs = "TranslateBot.excludedBundleIDs"
        static let themePreference = "TranslateBot.ThemePreference"
    }

    private static let accessibilityPollIntervalSeconds: TimeInterval = 1.5
    private static let testTranslationSample =
        "Hello, TranslateBot is ready for instant English-to-Chinese translation."

    private let defaults = UserDefaults.standard
    private let selectionGuard: SelectionGuard
    private let translator: AgyTranslator
    private let floatingPanel: FloatingPanelController
    private let triggerBadge: TriggerBadgeController
    private let selectionMonitor: SelectionMonitor
    private let hotkeyManager: HotkeyManager
    private let menuBarController: MenuBarController

    private var triggerMode: TriggerMode
    private var isEnabled: Bool
    private var lastExternalApp: MenuBarController.TargetAppInfo?
    private var workspaceObserver: NSObjectProtocol?
    private var accessibilityPollTimer: Timer?
    private var lastAccessibilityTrusted = false

    private var activeRequestID: UUID?
    private var translationGeneration: UInt64 = 0
    private var activeSourceText: String?
    private var activeAnchorPoint: NSPoint = .zero
    private var activeStartTime: Date = .distantPast
    private var activeFirstTokenTime: Date?
    private var accumulatedStreamText: String = ""

    override init() {
        let savedTriggerMode = defaults.string(forKey: DefaultsKey.triggerMode)
            .flatMap(TriggerMode.init(rawValue:)) ?? .smartAuto
        let savedEnabled = defaults.object(forKey: DefaultsKey.isEnabled) as? Bool ?? true
        let savedTheme = defaults.string(forKey: DefaultsKey.themePreference)
            .flatMap(ThemePreference.init(rawValue:)) ?? .system

        let guardInstance = SelectionGuard()
        if let savedExcluded = defaults.stringArray(forKey: DefaultsKey.excludedBundleIDs) {
            guardInstance.excludedBundleIDs = Set(savedExcluded)
        } else {
            defaults.set(Array(guardInstance.excludedBundleIDs).sorted(), forKey: DefaultsKey.excludedBundleIDs)
        }

        self.triggerMode = savedTriggerMode
        self.isEnabled = savedEnabled
        self.selectionGuard = guardInstance
        self.translator = AgyTranslator(config: .default)
        self.floatingPanel = FloatingPanelController(initialTheme: savedTheme)
        self.triggerBadge = TriggerBadgeController()
        self.selectionMonitor = SelectionMonitor(selectionGuard: guardInstance)
        self.hotkeyManager = HotkeyManager()
        self.menuBarController = MenuBarController(engineSummary: "内核: agy · Helium · 思考:低")

        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let trusted = AccessibilityHelper.isTrusted()
        lastAccessibilityTrusted = trusted
        DiagnosticLogger.log(
            "App launched (trusted=\(trusted), enabled=\(isEnabled), mode=\(triggerMode.rawValue), " +
            "model=\(translator.config.model), effort=\(translator.config.effort))"
        )

        captureExternalFrontmostApp()
        observeWorkspaceActivation()
        wireComponents()

        selectionMonitor.isEnabled = isEnabled
        selectionMonitor.start()
        translator.prewarm()
        let hotkeyRegistered = hotkeyManager.registerOptionT()
        DiagnosticLogger.log("Hotkey Option+T registered=\(hotkeyRegistered)")

        menuBarController.refreshMenuState()

        if !trusted {
            AccessibilityHelper.requestPermissionPrompt()
            startAccessibilityPolling()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopAccessibilityPolling()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        selectionMonitor.stop()
        hotkeyManager.unregister()
        translator.shutdown()
        DiagnosticLogger.log("App terminating")
    }

    // MARK: - Accessibility Polling

    private func startAccessibilityPolling() {
        stopAccessibilityPolling()
        let timer = Timer(
            timeInterval: Self.accessibilityPollIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkAccessibilityTrustTransition()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        accessibilityPollTimer = timer
    }

    private func stopAccessibilityPolling() {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = nil
    }

    private func checkAccessibilityTrustTransition() {
        let trustedNow = AccessibilityHelper.isTrusted()
        guard trustedNow != lastAccessibilityTrusted else {
            return
        }
        lastAccessibilityTrusted = trustedNow
        DiagnosticLogger.log("Accessibility trust changed -> trusted=\(trustedNow)")

        if trustedNow {
            stopAccessibilityPolling()
            selectionMonitor.start()
            menuBarController.refreshMenuState()
        } else {
            menuBarController.refreshMenuState()
        }
    }

    // MARK: - Wiring

    private func wireComponents() {
        selectionMonitor.isPointInOwnWindow = { [weak self] point in
            guard let self else { return false }
            return self.floatingPanel.contains(screenPoint: point)
                || self.triggerBadge.contains(screenPoint: point)
        }

        selectionMonitor.onSelectionDetected = { [weak self] text, point in
            self?.handleDetectedSelection(text: text, anchorPoint: point)
        }

        triggerBadge.onTrigger = { [weak self] text, point in
            self?.startTranslation(text: text, anchorPoint: point)
        }

        floatingPanel.onClose = { [weak self] in
            self?.cancelActiveTranslation()
        }

        floatingPanel.onRetry = { [weak self] sourceText in
            guard let self else { return }
            self.startTranslation(text: sourceText, anchorPoint: self.activeAnchorPoint)
        }

        floatingPanel.onThemeChanged = { [weak self] preference in
            self?.defaults.set(preference.rawValue, forKey: DefaultsKey.themePreference)
        }

        hotkeyManager.onHotkeyPressed = { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerManualTranslation()
            }
        }

        menuBarController.isEnabledProvider = { [weak self] in
            self?.isEnabled ?? true
        }

        menuBarController.triggerModeProvider = { [weak self] in
            self?.triggerMode ?? .smartAuto
        }

        menuBarController.currentTargetAppProvider = { [weak self] in
            self?.captureExternalFrontmostApp()
            return self?.lastExternalApp
        }

        menuBarController.isAppExcludedProvider = { [weak self] bundleID in
            self?.selectionGuard.excludedBundleIDs.contains(bundleID) ?? false
        }

        menuBarController.onToggleEnabled = { [weak self] in
            guard let self else { return }
            self.isEnabled.toggle()
            self.selectionMonitor.isEnabled = self.isEnabled
            self.defaults.set(self.isEnabled, forKey: DefaultsKey.isEnabled)
            DiagnosticLogger.log("Selection translation toggled -> enabled=\(self.isEnabled)")
            if !self.isEnabled {
                self.selectionMonitor.cancelPendingEvaluation(resetMouseState: true)
                self.triggerBadge.hide()
            }
        }

        menuBarController.onSelectTriggerMode = { [weak self] mode in
            guard let self else { return }
            self.triggerMode = mode
            self.defaults.set(mode.rawValue, forKey: DefaultsKey.triggerMode)
            DiagnosticLogger.log("TriggerMode changed -> \(mode.rawValue)")
            if mode == .hotkeyOnly {
                self.triggerBadge.hide()
            }
        }

        menuBarController.onToggleExcludeCurrentApp = { [weak self] bundleID in
            guard let self else { return }
            let nowExcluded: Bool
            if self.selectionGuard.excludedBundleIDs.contains(bundleID) {
                self.selectionGuard.excludedBundleIDs.remove(bundleID)
                nowExcluded = false
            } else {
                self.selectionGuard.excludedBundleIDs.insert(bundleID)
                nowExcluded = true
            }
            self.defaults.set(
                Array(self.selectionGuard.excludedBundleIDs).sorted(),
                forKey: DefaultsKey.excludedBundleIDs
            )
            DiagnosticLogger.log("Excluded app toggled bundle=\(bundleID) excluded=\(nowExcluded)")
        }

        menuBarController.onManualTranslate = { [weak self] in
            self?.triggerManualTranslation()
        }

        menuBarController.onTestFloatingPanel = { [weak self] in
            guard let self else { return }
            DiagnosticLogger.log("Menu test floating panel triggered")
            self.startTranslation(
                text: Self.testTranslationSample,
                anchorPoint: NSEvent.mouseLocation
            )
        }

        menuBarController.onOpenDiagnosticLog = {
            DiagnosticLogger.openLogFile()
        }

        menuBarController.onOpenAccessibilitySettings = {
            AccessibilityHelper.openAccessibilitySettings()
        }

        menuBarController.onQuit = {
            NSApp.terminate(nil)
        }
    }

    private func observeWorkspaceActivation() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            Task { @MainActor in
                self?.recordExternalAppIfApplicable(app)
            }
        }
    }

    private func captureExternalFrontmostApp() {
        if let app = NSWorkspace.shared.frontmostApplication {
            recordExternalAppIfApplicable(app)
        }
    }

    private func recordExternalAppIfApplicable(_ app: NSRunningApplication) {
        guard let bundleID = app.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier
        else {
            return
        }
        let name = app.localizedName ?? bundleID
        lastExternalApp = MenuBarController.TargetAppInfo(bundleID: bundleID, displayName: name)
    }

    // MARK: - Translation Flow

    private func handleDetectedSelection(text: String, anchorPoint: NSPoint) {
        guard isEnabled else { return }

        switch triggerMode {
        case .smartAuto:
            triggerBadge.hide()
            startTranslation(text: text, anchorPoint: anchorPoint)
        case .iconConfirm:
            triggerBadge.show(for: text, near: anchorPoint)
        case .hotkeyOnly:
            break
        }
    }

    private func triggerManualTranslation() {
        let capture = selectionMonitor.captureCurrentSelectionForManualTrigger()
        switch capture.decision {
        case .allow(let cleanedText):
            triggerBadge.hide()
            startTranslation(text: cleanedText, anchorPoint: capture.anchorPoint)
        case .reject:
            if !AccessibilityHelper.isTrusted() {
                AccessibilityHelper.requestPermissionPrompt()
                startAccessibilityPolling()
                menuBarController.refreshMenuState()
            }
        }
    }

    private func startTranslation(text: String, anchorPoint: NSPoint) {
        cancelActiveTranslation()
        triggerBadge.hide()

        translationGeneration &+= 1
        let generation = translationGeneration

        activeSourceText = text
        activeAnchorPoint = anchorPoint
        activeStartTime = Date()
        activeFirstTokenTime = nil
        accumulatedStreamText = ""

        DiagnosticLogger.log("Translation started gen=\(generation) sourceLen=\(text.count)")
        floatingPanel.showLoading(sourceText: text, near: anchorPoint)

        let requestID = translator.translate(
            text: text,
            targetLanguage: "Simplified Chinese"
        ) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.translationGeneration == generation else {
                    return
                }
                self.handleTranslationEvent(event, generation: generation)
            }
        }
        activeRequestID = requestID
    }

    private func handleTranslationEvent(_ event: TranslationEvent, generation: UInt64) {
        switch event {
        case .started:
            break
        case .delta(let chunk):
            if activeFirstTokenTime == nil && !chunk.isEmpty {
                let now = Date()
                activeFirstTokenTime = now
                let ttftMs = Int(max(0, now.timeIntervalSince(activeStartTime) * 1000).rounded())
                DiagnosticLogger.log("Translation first-token gen=\(generation) ttftMs=\(ttftMs)")
            }
            accumulatedStreamText += chunk
            let elapsed = max(0, Date().timeIntervalSince(activeStartTime))
            floatingPanel.updateStreaming(text: accumulatedStreamText, elapsedSeconds: elapsed)
        case .completed(let text, let elapsedSeconds, let fromCache):
            activeRequestID = nil
            let now = Date()
            let totalMs = Int(max(0, now.timeIntervalSince(activeStartTime) * 1000).rounded())
            let ttftMs = activeFirstTokenTime.map {
                Int(max(0, $0.timeIntervalSince(activeStartTime) * 1000).rounded())
            } ?? totalMs
            DiagnosticLogger.log(
                "Translation completed gen=\(generation) resultLen=\(text.count) " +
                "ttftMs=\(ttftMs) totalMs=\(totalMs) elapsed=\(String(format: "%.2f", elapsedSeconds))s " +
                "fromCache=\(fromCache)"
            )
            floatingPanel.showResult(text: text, elapsedSeconds: elapsedSeconds, fromCache: fromCache)
        case .failed(let message, let elapsedSeconds):
            activeRequestID = nil
            let totalMs = Int(max(0, Date().timeIntervalSince(activeStartTime) * 1000).rounded())
            DiagnosticLogger.log(
                "Translation failed gen=\(generation) totalMs=\(totalMs) " +
                "elapsed=\(String(format: "%.2f", elapsedSeconds))s error=\(message)"
            )
            floatingPanel.showError(message: message, elapsedSeconds: elapsedSeconds)
        }
    }

    private func cancelActiveTranslation() {
        translationGeneration &+= 1
        if let activeRequestID {
            translator.cancel(requestID: activeRequestID)
            self.activeRequestID = nil
            DiagnosticLogger.log("Translation cancelled active request")
        }
    }
}
