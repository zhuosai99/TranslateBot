import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import TranslateBotCore

@MainActor
final class SelectionMonitor {
    private static let chromiumElectronBundleIDs: Set<String> = [
        "com.google.Chrome",
        "company.thebrowser.Browser",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "com.tinyspeck.slackmacgap",
        "notion.id",
        "md.obsidian",
        "com.google.antigravity",
    ]

    private static let blockedChromeRoles: Set<String> = [
        "AXSecureTextField",
        "AXScrollBar",
        "AXSlider",
        "AXSplitGroup",
        "AXToolbar",
        "AXButton",
        "AXMenuBar",
        "AXDockItem",
        "AXTitleBar",
        "AXMenuItem",
        "AXGrowArea",
        "AXCloseButton",
        "AXZoomButton",
        "AXMinimizeButton",
    ]

    nonisolated private static let syntheticCopyMarker: Int64 = 0x54424350 // "TBCP"
    private static let dragSettleDelayMilliseconds = 140
    private static let doubleClickSettleDelayMilliseconds = 210
    private static let tripleClickSettleDelayMilliseconds = 120
    private static let windowMoveThresholdPoints: CGFloat = 2.0
    private static let hitTestMaxParentDepth = 4
    nonisolated private static let syntheticKeyPressHoldSeconds: TimeInterval = 0.004
    nonisolated private static let clipboardPollTimeoutSeconds: TimeInterval = 0.25
    nonisolated private static let clipboardPollIntervalSeconds: TimeInterval = 0.005

    private enum AXTextReadResult {
        case value(text: String, source: String)
        case empty
        case unavailable

        var summary: String {
            switch self {
            case .value(let text, let source):
                return "\(source)(len=\(text.count))"
            case .empty:
                return "empty"
            case .unavailable:
                return "unavailable"
            }
        }
    }

    private struct WindowFrameSnapshot {
        let pid: pid_t
        let frame: CGRect
    }

    private struct HitElementInfo {
        let element: AXUIElement?
        let role: String?
        let subrole: String?
        let isSecureField: Bool
    }

    private struct AXSnapshot {
        let role: String?
        let subrole: String?
        let isSecureField: Bool
        let selectedText: AXTextReadResult
        let selectedRange: String?
    }

    private struct ClipboardCaptureResult: Sendable {
        let text: String?
        let savedItems: [[(String, Data)]]
    }

    private struct GestureSnapshot {
        let mouseDownPoint: NSPoint
        let mouseUpPoint: NSPoint
        let distance: CGFloat
        let clickCount: Int
        let modifierFlagsRaw: UInt
        let selectionBeforeGesture: String?
        let rangeBeforeGesture: String?
        let sourceBundleID: String?
        let mouseDownHitRole: String?
        let mouseDownHitSubrole: String?
        let mouseUpHitRole: String?
        let mouseUpHitSubrole: String?
        let hitSecureField: Bool
    }

    private final class MonitorRegistration: @unchecked Sendable {
        var globalMonitor: Any?
        var appActivationObserver: NSObjectProtocol?

        func clear() {
            if let globalMonitor {
                NSEvent.removeMonitor(globalMonitor)
                self.globalMonitor = nil
            }
            if let appActivationObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
                self.appActivationObserver = nil
            }
        }

        deinit {
            clear()
        }
    }

    let selectionGuard: SelectionGuard
    var isEnabled: Bool = true
    var isPointInOwnWindow: ((NSPoint) -> Bool)?
    var onSelectionDetected: ((String, NSPoint) -> Void)?

    private let registration = MonitorRegistration()
    private var pendingWorkItem: DispatchWorkItem?
    private var evaluationGeneration: UInt64 = 0
    private var isPerformingSyntheticCopy = false

    private var hasActiveMouseDown = false
    private var gestureStartedInOwnWindow = false
    private var mouseDownPoint: NSPoint = .zero
    private var mouseDownClickCount: Int = 1
    private var selectionBeforeGesture: String?
    private var rangeBeforeGesture: String?
    private var mouseDownWindowSnapshot: WindowFrameSnapshot?
    private var mouseDownHitRole: String?
    private var mouseDownHitSubrole: String?
    private var mouseDownHitSecureField = false

    private let clipboardFallbackQueue = DispatchQueue(
        label: "com.translatebot.selection.clipboard-fallback",
        qos: .userInitiated
    )

    init(selectionGuard: SelectionGuard) {
        self.selectionGuard = selectionGuard
    }

    func start() {
        stop()

        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .leftMouseDragged,
            .leftMouseUp,
            .keyDown,
            .scrollWheel,
        ]

        registration.globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            // Immediately ignore our own tagged synthetic Cmd+C events before dispatching.
            if event.type == .keyDown,
               event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.syntheticCopyMarker
            {
                return
            }

            Task { @MainActor [weak self] in
                self?.handleGlobalEvent(event)
            }
        }

        registration.appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                self?.handleAppActivation(activatedApp)
            }
        }

        // Proactively enable AXManualAccessibility if frontmost app is already Chromium/Electron.
        enableManualAccessibilityIfNeeded(for: NSWorkspace.shared.frontmostApplication)
        DiagnosticLogger.log("SelectionMonitor started (trusted=\(AXIsProcessTrusted()))")
    }

    func stop() {
        cancelPendingEvaluation(resetMouseState: true)
        registration.clear()
    }

    func cancelPendingEvaluation(resetMouseState: Bool = false) {
        evaluationGeneration &+= 1
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        if resetMouseState {
            hasActiveMouseDown = false
            gestureStartedInOwnWindow = false
            selectionBeforeGesture = nil
            rangeBeforeGesture = nil
            mouseDownWindowSnapshot = nil
            mouseDownHitRole = nil
            mouseDownHitSubrole = nil
            mouseDownHitSecureField = false
        }
    }

    /// Captures the current focused selection for explicit manual trigger (e.g. Option+T).
    func captureCurrentSelectionForManualTrigger() -> (decision: GuardDecision, anchorPoint: NSPoint) {
        cancelPendingEvaluation(resetMouseState: true)

        let anchorPoint = NSEvent.mouseLocation
        let frontApp = NSWorkspace.shared.frontmostApplication
        let bundleID = frontApp?.bundleIdentifier
        let appName = frontApp?.localizedName

        let axSnapshot = readFocusedAXSnapshot(for: frontApp, hitTestPoint: anchorPoint)
        var fallbackSummary = "skipped"
        let resolvedText: String
        switch axSnapshot.selectedText {
        case .value(let text, _):
            resolvedText = text
        case .empty, .unavailable:
            if canUseClipboardFallback(
                bundleID: bundleID,
                axSnapshot: axSnapshot,
                extraBlockedRoles: []
            ) {
                isPerformingSyntheticCopy = true
                let captureResult = Self.captureViaSyntheticCommandC()
                isPerformingSyntheticCopy = false
                let savedItems = captureResult.savedItems
                clipboardFallbackQueue.async {
                    Self.restorePasteboardItems(savedItems, to: NSPasteboard.general)
                }

                if let copied = captureResult.text, !copied.isEmpty {
                    fallbackSummary = "copied(len=\(copied.count))"
                    resolvedText = copied
                } else {
                    fallbackSummary = "empty"
                    resolvedText = ""
                }
            } else {
                fallbackSummary = "blocked"
                resolvedText = ""
            }
        }

        let effectiveRole = axSnapshot.isSecureField ? "AXSecureTextField" : axSnapshot.role

        let context = SelectionContext(
            text: resolvedText,
            sourceAppBundleID: bundleID,
            sourceAppName: appName,
            focusedRole: effectiveRole,
            isSecureField: axSnapshot.isSecureField,
            selectionBeforeGesture: nil,
            rangeBeforeGesture: nil,
            rangeAfterGesture: axSnapshot.selectedRange,
            mouseDownPoint: anchorPoint,
            mouseUpPoint: anchorPoint,
            clickCount: 1,
            modifierFlagsRaw: 0,
            timestamp: Date(),
            isManualTrigger: true
        )

        let decision = selectionGuard.evaluate(context)
        DiagnosticLogger.log(
            "manualTrigger bundle=\(bundleID ?? "nil") ax=\(axSnapshot.selectedText.summary) " +
            "fallback=\(fallbackSummary) decision=\(describeDecision(decision))"
        )
        return (decision, anchorPoint)
    }

    // MARK: - Event Handling

    private func handleAppActivation(_ app: NSRunningApplication?) {
        enableManualAccessibilityIfNeeded(for: app)
        // Only cancel a pending post-mouseUp debounce timer; NEVER reset hasActiveMouseDown
        // so dragging text inside an inactive window is not dropped when the window activates.
        cancelPendingEvaluation(resetMouseState: false)
    }

    private func handleGlobalEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            handleLeftMouseDown(event)
        case .leftMouseDragged:
            break
        case .leftMouseUp:
            handleLeftMouseUp(event)
        case .keyDown:
            if isPerformingSyntheticCopy
                || event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.syntheticCopyMarker
            {
                return
            }
            cancelPendingEvaluation(resetMouseState: true)
        case .scrollWheel:
            cancelPendingEvaluation(resetMouseState: true)
        default:
            break
        }
    }

    private func handleLeftMouseDown(_ event: NSEvent) {
        cancelPendingEvaluation(resetMouseState: false)

        guard isEnabled else {
            hasActiveMouseDown = false
            return
        }

        let location = NSEvent.mouseLocation
        if isSelfWindowOrApp(at: location) {
            gestureStartedInOwnWindow = true
            hasActiveMouseDown = false
            selectionBeforeGesture = nil
            rangeBeforeGesture = nil
            mouseDownWindowSnapshot = nil
            mouseDownHitRole = nil
            mouseDownHitSubrole = nil
            mouseDownHitSecureField = false
            return
        }

        gestureStartedInOwnWindow = false
        hasActiveMouseDown = true
        mouseDownPoint = location
        mouseDownClickCount = max(1, event.clickCount)

        let frontApp = NSWorkspace.shared.frontmostApplication
        mouseDownWindowSnapshot = readFocusedWindowFrame(for: frontApp)

        let hitInfo = hitTestElement(at: location, preferredApp: frontApp)
        mouseDownHitRole = hitInfo.role
        mouseDownHitSubrole = hitInfo.subrole
        mouseDownHitSecureField = hitInfo.isSecureField

        // Lightweight mouseDown AX read: focused kAXSelectedTextAttribute + range only
        // (skip Stage 2/3 marker-range & 4-parent traversals for low latency).
        let preGesture = readLightweightPreGestureSelection(for: frontApp)
        selectionBeforeGesture = preGesture.text
        rangeBeforeGesture = preGesture.range
    }

    private func handleLeftMouseUp(_ event: NSEvent) {
        cancelPendingEvaluation(resetMouseState: false)

        guard isEnabled, hasActiveMouseDown, !gestureStartedInOwnWindow else {
            hasActiveMouseDown = false
            gestureStartedInOwnWindow = false
            return
        }

        let downPoint = mouseDownPoint
        let clickCount = max(mouseDownClickCount, event.clickCount)
        let preText = selectionBeforeGesture
        let preRange = rangeBeforeGesture
        let downWindowSnapshot = mouseDownWindowSnapshot
        let downHitRole = mouseDownHitRole
        let downHitSubrole = mouseDownHitSubrole
        let downHitSecureField = mouseDownHitSecureField

        hasActiveMouseDown = false
        selectionBeforeGesture = nil
        rangeBeforeGesture = nil
        mouseDownWindowSnapshot = nil
        mouseDownHitRole = nil
        mouseDownHitSubrole = nil
        mouseDownHitSecureField = false

        let upPoint = NSEvent.mouseLocation
        if isSelfWindowOrApp(at: upPoint) {
            return
        }

        let flags = event.modifierFlags
        let forbiddenModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        if !flags.intersection(forbiddenModifiers).isEmpty {
            return
        }

        let distance = hypot(upPoint.x - downPoint.x, upPoint.y - downPoint.y)
        let isValidDrag = distance >= selectionGuard.minDragDistance
        let isValidMultiClick = (clickCount == 2 || clickCount == 3)
            && distance <= selectionGuard.maxClickMoveDistance

        guard isValidDrag || isValidMultiClick else {
            return
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontBundleID = frontApp?.bundleIdentifier
        if frontBundleID == Bundle.main.bundleIdentifier {
            return
        }

        // Reject window move / resize gestures immediately.
        let upWindowSnapshot = readFocusedWindowFrame(for: frontApp)
        if didWindowMoveOrResize(from: downWindowSnapshot, to: upWindowSnapshot) {
            DiagnosticLogger.log(
                "mouseUp bundle=\(frontBundleID ?? "nil") dist=\(String(format: "%.1f", distance)) " +
                "clicks=\(clickCount) windowMoved=true -> rejected(window_drag_or_resize)"
            )
            return
        }

        let upHitInfo = hitTestElement(at: upPoint, preferredApp: frontApp)
        let endpointRoles = [downHitRole, downHitSubrole, upHitInfo.role, upHitInfo.subrole]
        if downHitSecureField || upHitInfo.isSecureField
            || endpointRoles.contains(where: { role in role.map(Self.blockedChromeRoles.contains) == true })
        {
            let matchedRole = endpointRoles.compactMap { $0 }.first(where: Self.blockedChromeRoles.contains) ?? "AXSecureTextField"
            DiagnosticLogger.log(
                "mouseUp bundle=\(frontBundleID ?? "nil") dist=\(String(format: "%.1f", distance)) " +
                "clicks=\(clickCount) windowMoved=false hitRole=\(matchedRole) -> rejected(blocked_chrome_hit)"
            )
            return
        }

        let gesture = GestureSnapshot(
            mouseDownPoint: downPoint,
            mouseUpPoint: upPoint,
            distance: distance,
            clickCount: clickCount,
            modifierFlagsRaw: flags.rawValue,
            selectionBeforeGesture: preText,
            rangeBeforeGesture: preRange,
            sourceBundleID: frontBundleID,
            mouseDownHitRole: downHitRole,
            mouseDownHitSubrole: downHitSubrole,
            mouseUpHitRole: upHitInfo.role,
            mouseUpHitSubrole: upHitInfo.subrole,
            hitSecureField: downHitSecureField || upHitInfo.isSecureField
        )

        let settleDelayMs = Self.settleDelayMilliseconds(for: clickCount)
        let generation = evaluationGeneration
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.evaluateSettledGesture(gesture, generation: generation)
            }
        }
        pendingWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(settleDelayMs),
            execute: workItem
        )
    }

    private static func settleDelayMilliseconds(for clickCount: Int) -> Int {
        if clickCount >= 3 {
            return tripleClickSettleDelayMilliseconds
        } else if clickCount == 2 {
            return doubleClickSettleDelayMilliseconds
        } else {
            return dragSettleDelayMilliseconds
        }
    }

    private func evaluateSettledGesture(_ gesture: GestureSnapshot, generation: UInt64) {
        guard isEnabled, generation == evaluationGeneration else {
            return
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let bundleID = frontApp?.bundleIdentifier
        let appName = frontApp?.localizedName

        if bundleID == Bundle.main.bundleIdentifier {
            return
        }
        if let expected = gesture.sourceBundleID, expected != bundleID {
            DiagnosticLogger.log(
                "mouseUp bundle=\(expected) -> cancelled(app_changed_to:\(bundleID ?? "nil"))"
            )
            return
        }
        if isPointInOwnWindow?(gesture.mouseUpPoint) == true {
            return
        }

        let axSnapshot = readFocusedAXSnapshot(for: frontApp, hitTestPoint: gesture.mouseUpPoint)
        let isSecureField = axSnapshot.isSecureField || gesture.hitSecureField
        let effectiveRole = isSecureField ? "AXSecureTextField" : axSnapshot.role
        let rangeAfterGesture = axSnapshot.selectedRange

        switch axSnapshot.selectedText {
        case .value(let axText, _):
            finalizeEvaluation(
                text: axText,
                bundleID: bundleID,
                appName: appName,
                effectiveRole: effectiveRole,
                isSecureField: isSecureField,
                rangeAfterGesture: rangeAfterGesture,
                axSummary: axSnapshot.selectedText.summary,
                fallbackSummary: "not_needed",
                gesture: gesture,
                generation: generation
            )
        case .empty, .unavailable:
            let extraRoles = [
                gesture.mouseDownHitRole,
                gesture.mouseDownHitSubrole,
                gesture.mouseUpHitRole,
                gesture.mouseUpHitSubrole,
            ]
            guard canUseClipboardFallback(
                bundleID: bundleID,
                axSnapshot: axSnapshot,
                extraBlockedRoles: extraRoles
            ) else {
                DiagnosticLogger.log(
                    "mouseUp bundle=\(bundleID ?? "nil") dist=\(String(format: "%.1f", gesture.distance)) " +
                    "clicks=\(gesture.clickCount) windowMoved=false ax=\(axSnapshot.selectedText.summary) " +
                    "fallback=blocked"
                )
                return
            }

            isPerformingSyntheticCopy = true
            clipboardFallbackQueue.async { [weak self] in
                let captureResult = Self.captureViaSyntheticCommandC()
                let copiedText = captureResult.text

                // Deliver captured text immediately on MainActor before restoring pasteboard,
                // keeping restore off the critical path for translation startup.
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isPerformingSyntheticCopy = false

                    guard self.isEnabled, generation == self.evaluationGeneration else {
                        DiagnosticLogger.log(
                            "mouseUp bundle=\(bundleID ?? "nil") ax=\(axSnapshot.selectedText.summary) " +
                            "fallback=discarded(superseded)"
                        )
                        return
                    }

                    guard let copiedText, !copiedText.isEmpty else {
                        DiagnosticLogger.log(
                            "mouseUp bundle=\(bundleID ?? "nil") dist=\(String(format: "%.1f", gesture.distance)) " +
                            "clicks=\(gesture.clickCount) windowMoved=false ax=\(axSnapshot.selectedText.summary) " +
                            "fallback=empty"
                        )
                        return
                    }

                    self.finalizeEvaluation(
                        text: copiedText,
                        bundleID: bundleID,
                        appName: appName,
                        effectiveRole: effectiveRole,
                        isSecureField: isSecureField,
                        rangeAfterGesture: rangeAfterGesture,
                        axSummary: axSnapshot.selectedText.summary,
                        fallbackSummary: "copied(len=\(copiedText.count))",
                        gesture: gesture,
                        generation: generation
                    )
                }

                // Always restore original pasteboard items right after delivery (including timeout).
                Self.restorePasteboardItems(captureResult.savedItems, to: NSPasteboard.general)
            }
        }
    }

    private func finalizeEvaluation(
        text: String,
        bundleID: String?,
        appName: String?,
        effectiveRole: String?,
        isSecureField: Bool,
        rangeAfterGesture: String?,
        axSummary: String,
        fallbackSummary: String,
        gesture: GestureSnapshot,
        generation: UInt64
    ) {
        guard generation == evaluationGeneration else {
            return
        }

        let now = Date()
        let context = SelectionContext(
            text: text,
            sourceAppBundleID: bundleID,
            sourceAppName: appName,
            focusedRole: effectiveRole,
            isSecureField: isSecureField,
            selectionBeforeGesture: gesture.selectionBeforeGesture,
            rangeBeforeGesture: gesture.rangeBeforeGesture,
            rangeAfterGesture: rangeAfterGesture,
            mouseDownPoint: gesture.mouseDownPoint,
            mouseUpPoint: gesture.mouseUpPoint,
            clickCount: gesture.clickCount,
            modifierFlagsRaw: gesture.modifierFlagsRaw,
            timestamp: now,
            isManualTrigger: false
        )

        let decision = selectionGuard.evaluate(context)
        DiagnosticLogger.log(
            "mouseUp bundle=\(bundleID ?? "nil") dist=\(String(format: "%.1f", gesture.distance)) " +
            "clicks=\(gesture.clickCount) windowMoved=false ax=\(axSummary) " +
            "fallback=\(fallbackSummary) decision=\(describeDecision(decision))"
        )

        if case .allow(let cleanedText) = decision {
            selectionGuard.recordTriggered(bundleID: bundleID, text: cleanedText, at: now)
            onSelectionDetected?(cleanedText, gesture.mouseUpPoint)
        }
    }

    private func isSelfWindowOrApp(at point: NSPoint) -> Bool {
        if isPointInOwnWindow?(point) == true {
            return true
        }
        if let myBundleID = Bundle.main.bundleIdentifier,
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == myBundleID
        {
            return true
        }
        return false
    }

    private func didWindowMoveOrResize(
        from start: WindowFrameSnapshot?,
        to end: WindowFrameSnapshot?
    ) -> Bool {
        guard let start, let end, start.pid == end.pid else {
            return false
        }
        let threshold = Self.windowMoveThresholdPoints
        return abs(end.frame.origin.x - start.frame.origin.x) > threshold
            || abs(end.frame.origin.y - start.frame.origin.y) > threshold
            || abs(end.frame.size.width - start.frame.size.width) > threshold
            || abs(end.frame.size.height - start.frame.size.height) > threshold
    }

    private func describeDecision(_ decision: GuardDecision) -> String {
        switch decision {
        case .allow(let cleanedText):
            return "allow(len=\(cleanedText.count))"
        case .reject(let reason):
            return "reject(\(reason))"
        }
    }

    // MARK: - Accessibility Reading

    private func enableManualAccessibilityIfNeeded(for app: NSRunningApplication?) {
        guard AXIsProcessTrusted(),
              let app,
              let bundleID = app.bundleIdentifier,
              Self.chromiumElectronBundleIDs.contains(bundleID)
        else {
            return
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(
            appElement,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )
    }

    private func readFocusedWindowFrame(for app: NSRunningApplication?) -> WindowFrameSnapshot? {
        guard AXIsProcessTrusted(), let app else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)

        var windowRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &windowRef
        )
        guard err == .success,
              let rawWindow = windowRef,
              CFGetTypeID(rawWindow) == AXUIElementGetTypeID()
        else {
            return nil
        }

        let windowElement = rawWindow as! AXUIElement
        guard let position = copyCGPointAttribute(windowElement, attribute: kAXPositionAttribute as CFString),
              let size = copyCGSizeAttribute(windowElement, attribute: kAXSizeAttribute as CFString)
        else {
            return nil
        }

        return WindowFrameSnapshot(
            pid: app.processIdentifier,
            frame: CGRect(origin: position, size: size)
        )
    }

    private func readLightweightPreGestureSelection(
        for app: NSRunningApplication?
    ) -> (text: String?, range: String?) {
        guard AXIsProcessTrusted() else {
            return (nil, nil)
        }

        var focusedElement: AXUIElement?
        if let app {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            var focusedValue: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(
                appElement,
                kAXFocusedUIElementAttribute as CFString,
                &focusedValue
            )
            if err == .success, let value = focusedValue, CFGetTypeID(value) == AXUIElementGetTypeID() {
                focusedElement = (value as! AXUIElement)
            }
        }

        if focusedElement == nil {
            let systemWide = AXUIElementCreateSystemWide()
            var focusedValue: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(
                systemWide,
                kAXFocusedUIElementAttribute as CFString,
                &focusedValue
            )
            if err == .success, let value = focusedValue, CFGetTypeID(value) == AXUIElementGetTypeID() {
                focusedElement = (value as! AXUIElement)
            }
        }

        guard let element = focusedElement else {
            return (nil, nil)
        }

        let text: String?
        switch readSelectedTextAttribute(from: element) {
        case .nonEmpty(let value):
            text = value
        case .empty:
            text = ""
        case .unavailable:
            text = nil
        }
        let range = copyRangeDescription(element)
        return (text, range)
    }

    private func hitTestElement(at cocoaPoint: NSPoint, preferredApp: NSRunningApplication?) -> HitElementInfo {
        guard AXIsProcessTrusted() else {
            return HitElementInfo(element: nil, role: nil, subrole: nil, isSecureField: false)
        }

        let cgPoint = cocoaToCGPoint(cocoaPoint)
        var hitElement: AXUIElement?

        let systemWide = AXUIElementCreateSystemWide()
        var systemOut: AXUIElement?
        if AXUIElementCopyElementAtPosition(
            systemWide,
            Float(cgPoint.x),
            Float(cgPoint.y),
            &systemOut
        ) == .success {
            hitElement = systemOut
        }

        if hitElement == nil, let preferredApp {
            enableManualAccessibilityIfNeeded(for: preferredApp)
            let appElement = AXUIElementCreateApplication(preferredApp.processIdentifier)
            var appOut: AXUIElement?
            if AXUIElementCopyElementAtPosition(
                appElement,
                Float(cgPoint.x),
                Float(cgPoint.y),
                &appOut
            ) == .success {
                hitElement = appOut
            }
        }

        guard let element = hitElement else {
            return HitElementInfo(element: nil, role: nil, subrole: nil, isSecureField: false)
        }

        let role = copyStringAttribute(element, attribute: kAXRoleAttribute as CFString)
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
        let isSecure = (role == "AXSecureTextField") || (subrole == "AXSecureTextField")
        return HitElementInfo(element: element, role: role, subrole: subrole, isSecureField: isSecure)
    }

    private func cocoaToCGPoint(_ point: NSPoint) -> CGPoint {
        let primaryScreenHeight = NSScreen.screens
            .first(where: { $0.frame.origin == .zero })?
            .frame.height
            ?? NSScreen.main?.frame.height
            ?? 0
        return CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    private func readFocusedAXSnapshot(
        for app: NSRunningApplication?,
        hitTestPoint: NSPoint?
    ) -> AXSnapshot {
        guard AXIsProcessTrusted() else {
            return AXSnapshot(
                role: nil,
                subrole: nil,
                isSecureField: false,
                selectedText: .unavailable,
                selectedRange: nil
            )
        }

        var focusedElement: AXUIElement?
        var appElement: AXUIElement?

        if let app {
            let createdAppElement = AXUIElementCreateApplication(app.processIdentifier)
            appElement = createdAppElement
            enableManualAccessibilityIfNeeded(for: app)

            var focusedValue: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(
                createdAppElement,
                kAXFocusedUIElementAttribute as CFString,
                &focusedValue
            )
            if err == .success, let value = focusedValue, CFGetTypeID(value) == AXUIElementGetTypeID() {
                focusedElement = (value as! AXUIElement)
            }
        }

        if focusedElement == nil {
            let systemWide = AXUIElementCreateSystemWide()
            var focusedValue: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(
                systemWide,
                kAXFocusedUIElementAttribute as CFString,
                &focusedValue
            )
            if err == .success, let value = focusedValue, CFGetTypeID(value) == AXUIElementGetTypeID() {
                focusedElement = (value as! AXUIElement)
            }
        }

        var role: String?
        var subrole: String?
        var isSecureField = false
        var selectedRange: String?
        var sawEmptyAXString = false

        if let element = focusedElement {
            role = copyStringAttribute(element, attribute: kAXRoleAttribute as CFString)
            subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
            isSecureField = (role == "AXSecureTextField") || (subrole == "AXSecureTextField")
            selectedRange = copyRangeDescription(element)

            if isSecureField {
                return AXSnapshot(
                    role: role,
                    subrole: subrole,
                    isSecureField: true,
                    selectedText: .empty,
                    selectedRange: selectedRange
                )
            }

            // Stage 1: Focused element kAXSelectedTextAttribute
            switch readSelectedTextAttribute(from: element) {
            case .nonEmpty(let text):
                return AXSnapshot(
                    role: role,
                    subrole: subrole,
                    isSecureField: false,
                    selectedText: .value(text: text, source: "ax_focused"),
                    selectedRange: selectedRange
                )
            case .empty:
                sawEmptyAXString = true
            case .unavailable:
                break
            }

            // Stage 2: Focused element kAXSelectedTextMarkerRangeAttribute (WebKit/Safari)
            switch readTextMarkerRangeSelection(from: element) {
            case .nonEmpty(let text):
                return AXSnapshot(
                    role: role,
                    subrole: subrole,
                    isSecureField: false,
                    selectedText: .value(text: text, source: "ax_marker_range"),
                    selectedRange: selectedRange
                )
            case .empty:
                sawEmptyAXString = true
            case .unavailable:
                break
            }
        }

        // Stage 3: Hit-test at mouseUpPoint and walk up to 4 kAXParentAttribute levels
        if let hitTestPoint {
            let cgPoint = cocoaToCGPoint(hitTestPoint)
            var currentElement: AXUIElement?

            if let appElement {
                var outElement: AXUIElement?
                let err = AXUIElementCopyElementAtPosition(
                    appElement,
                    Float(cgPoint.x),
                    Float(cgPoint.y),
                    &outElement
                )
                if err == .success {
                    currentElement = outElement
                }
            }

            if currentElement == nil {
                let systemWide = AXUIElementCreateSystemWide()
                var outElement: AXUIElement?
                let err = AXUIElementCopyElementAtPosition(
                    systemWide,
                    Float(cgPoint.x),
                    Float(cgPoint.y),
                    &outElement
                )
                if err == .success {
                    currentElement = outElement
                }
            }

            for depth in 0...Self.hitTestMaxParentDepth {
                guard let candidate = currentElement else { break }

                let candidateRole = copyStringAttribute(candidate, attribute: kAXRoleAttribute as CFString)
                let candidateSubrole = copyStringAttribute(candidate, attribute: kAXSubroleAttribute as CFString)
                if role == nil { role = candidateRole }
                if subrole == nil { subrole = candidateSubrole }

                if candidateRole == "AXSecureTextField" || candidateSubrole == "AXSecureTextField" {
                    return AXSnapshot(
                        role: candidateRole,
                        subrole: candidateSubrole,
                        isSecureField: true,
                        selectedText: .empty,
                        selectedRange: selectedRange
                    )
                }

                switch readSelectedTextAttribute(from: candidate) {
                case .nonEmpty(let text):
                    return AXSnapshot(
                        role: role,
                        subrole: subrole,
                        isSecureField: false,
                        selectedText: .value(text: text, source: "ax_hit_text(d=\(depth))"),
                        selectedRange: selectedRange ?? copyRangeDescription(candidate)
                    )
                case .empty:
                    sawEmptyAXString = true
                case .unavailable:
                    break
                }

                switch readTextMarkerRangeSelection(from: candidate) {
                case .nonEmpty(let text):
                    return AXSnapshot(
                        role: role,
                        subrole: subrole,
                        isSecureField: false,
                        selectedText: .value(text: text, source: "ax_hit_marker(d=\(depth))"),
                        selectedRange: selectedRange ?? copyRangeDescription(candidate)
                    )
                case .empty:
                    sawEmptyAXString = true
                case .unavailable:
                    break
                }

                if depth < Self.hitTestMaxParentDepth {
                    currentElement = copyParentElement(of: candidate)
                }
            }
        }

        return AXSnapshot(
            role: role,
            subrole: subrole,
            isSecureField: isSecureField,
            selectedText: sawEmptyAXString ? .empty : .unavailable,
            selectedRange: selectedRange
        )
    }

    private enum SingleProbeResult {
        case nonEmpty(String)
        case empty
        case unavailable
    }

    private func readSelectedTextAttribute(from element: AXUIElement) -> SingleProbeResult {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            &value
        )
        guard err == .success, let text = value as? String else {
            return .unavailable
        }
        return text.isEmpty ? .empty : .nonEmpty(text)
    }

    private func readTextMarkerRangeSelection(from element: AXUIElement) -> SingleProbeResult {
        var markerRange: CFTypeRef?
        let rangeErr = AXUIElementCopyAttributeValue(
            element,
            "AXSelectedTextMarkerRange" as CFString,
            &markerRange
        )
        guard rangeErr == .success, let markerRange else {
            return .unavailable
        }

        var stringValue: CFTypeRef?
        let strErr = AXUIElementCopyParameterizedAttributeValue(
            element,
            "AXStringForTextMarkerRange" as CFString,
            markerRange,
            &stringValue
        )
        guard strErr == .success, let text = stringValue as? String else {
            return .unavailable
        }
        return text.isEmpty ? .empty : .nonEmpty(text)
    }

    private func copyParentElement(of element: AXUIElement) -> AXUIElement? {
        var parentValue: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            element,
            kAXParentAttribute as CFString,
            &parentValue
        )
        guard err == .success,
              let raw = parentValue,
              CFGetTypeID(raw) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return (raw as! AXUIElement)
    }

    private func copyStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    private func copyCGPointAttribute(_ element: AXUIElement, attribute: CFString) -> CGPoint? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success,
              let rawValue = value,
              CFGetTypeID(rawValue) == AXValueGetTypeID()
        else {
            return nil
        }

        let axValue = rawValue as! AXValue
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func copyCGSizeAttribute(_ element: AXUIElement, attribute: CFString) -> CGSize? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success,
              let rawValue = value,
              CFGetTypeID(rawValue) == AXValueGetTypeID()
        else {
            return nil
        }

        let axValue = rawValue as! AXValue
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }

    private func copyRangeDescription(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &value
        )
        guard err == .success, let rawValue = value, CFGetTypeID(rawValue) == AXValueGetTypeID() else {
            return nil
        }

        let axValue = rawValue as! AXValue
        guard AXValueGetType(axValue) == .cfRange else {
            return nil
        }

        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axValue, .cfRange, &cfRange) else {
            return nil
        }
        return "\(cfRange.location):\(cfRange.length)"
    }

    // MARK: - Clipboard-Safe Cmd+C Fallback

    private func canUseClipboardFallback(
        bundleID: String?,
        axSnapshot: AXSnapshot,
        extraBlockedRoles: [String?]
    ) -> Bool {
        if axSnapshot.isSecureField {
            return false
        }
        if let role = axSnapshot.role, Self.blockedChromeRoles.contains(role) {
            return false
        }
        if let subrole = axSnapshot.subrole, Self.blockedChromeRoles.contains(subrole) {
            return false
        }
        if extraBlockedRoles.contains(where: { role in role.map(Self.blockedChromeRoles.contains) == true }) {
            return false
        }
        if let bundleID {
            if selectionGuard.excludedBundleIDs.contains(bundleID) {
                return false
            }
            if bundleID == Bundle.main.bundleIdentifier {
                return false
            }
        }
        return true
    }

    nonisolated private static func captureViaSyntheticCommandC() -> ClipboardCaptureResult {
        let pasteboard = NSPasteboard.general
        let savedItems = snapshotPasteboardItems(pasteboard)
        let initialChangeCount = pasteboard.changeCount

        guard postSyntheticCommandC() else {
            return ClipboardCaptureResult(text: nil, savedItems: savedItems)
        }

        let deadline = Date().addingTimeInterval(clipboardPollTimeoutSeconds)
        var changed = false
        while Date() < deadline {
            if pasteboard.changeCount != initialChangeCount {
                changed = true
                break
            }
            Thread.sleep(forTimeInterval: clipboardPollIntervalSeconds)
        }

        if !changed && pasteboard.changeCount != initialChangeCount {
            changed = true
        }

        let copiedText = changed ? pasteboard.string(forType: .string) : nil
        return ClipboardCaptureResult(text: copiedText, savedItems: savedItems)
    }

    nonisolated private static func snapshotPasteboardItems(
        _ pasteboard: NSPasteboard
    ) -> [[(String, Data)]] {
        guard let items = pasteboard.pasteboardItems else {
            return []
        }

        return items.compactMap { item in
            var entries: [(String, Data)] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    entries.append((type.rawValue, data))
                }
            }
            return entries.isEmpty ? nil : entries
        }
    }

    nonisolated private static func restorePasteboardItems(
        _ snapshot: [[(String, Data)]],
        to pasteboard: NSPasteboard
    ) {
        pasteboard.clearContents()
        guard !snapshot.isEmpty else {
            return
        }

        let restoredItems: [NSPasteboardItem] = snapshot.map { entries in
            let item = NSPasteboardItem()
            for (rawType, data) in entries {
                item.setData(data, forType: NSPasteboard.PasteboardType(rawType))
            }
            return item
        }
        pasteboard.writeObjects(restoredItems)
    }

    nonisolated private static func postSyntheticCommandC() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return false
        }

        let keyCode = CGKeyCode(kVK_ANSI_C)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else {
            return false
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.setIntegerValueField(.eventSourceUserData, value: syntheticCopyMarker)
        keyUp.setIntegerValueField(.eventSourceUserData, value: syntheticCopyMarker)

        keyDown.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: syntheticKeyPressHoldSeconds)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}
