import CoreGraphics
import Foundation

public final class SelectionGuard: @unchecked Sendable {
    public static let defaultExcludedBundleIDs: Set<String> = [
        // Own app
        "com.translatebot.app",
        // Password managers
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "2BUA8C4S2C.com.1password.browser-helper",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "org.keepassxc.keepassxc",
        // Creative / canvas / remote apps
        "com.figma.Desktop",
        "com.bohemiancoding.sketch3",
        "com.adobe.Photoshop",
        "com.adobe.illustrator",
        "org.blenderfoundation.blender",
        "com.apple.ScreenSharing"
    ]

    public static let chromeRoles: Set<String> = [
        "AXSecureTextField",
        "AXScrollBar",
        "AXSlider",
        "AXSplitGroup",
        "AXToolbar",
        "AXButton",
        "AXMenuBar",
        "AXDockItem",
        "AXTitleBar",
        "AXMenuItem"
    ]

    // NSEvent.ModifierFlags raw masks
    public static let shiftModifierMask: UInt = 1 << 17
    public static let controlModifierMask: UInt = 1 << 18
    public static let optionModifierMask: UInt = 1 << 19
    public static let commandModifierMask: UInt = 1 << 20

    private static let disallowedModifierMask: UInt = controlModifierMask | optionModifierMask | commandModifierMask

    public var excludedBundleIDs: Set<String>
    public var minDragDistance: CGFloat
    public var maxClickMoveDistance: CGFloat
    public var dedupWindowSeconds: TimeInterval

    private struct TriggerRecord {
        let bundleID: String
        let normalizedText: String
        let timestamp: Date
    }

    private let lock = NSLock()
    private var recentRecords: [TriggerRecord] = []

    public init(
        excludedBundleIDs: Set<String> = SelectionGuard.defaultExcludedBundleIDs,
        minDragDistance: CGFloat = 8,
        maxClickMoveDistance: CGFloat = 6,
        dedupWindowSeconds: TimeInterval = 2.0
    ) {
        self.excludedBundleIDs = excludedBundleIDs
        self.minDragDistance = minDragDistance
        self.maxClickMoveDistance = maxClickMoveDistance
        self.dedupWindowSeconds = dedupWindowSeconds
    }

    public func evaluate(_ context: SelectionContext) -> GuardDecision {
        // 1. Secure field & UI chrome role check (applies even to manual triggers)
        if context.isSecureField {
            return .reject(reason: "secure_field")
        }
        if let role = context.focusedRole, Self.chromeRoles.contains(role) {
            return .reject(reason: "ui_chrome_role:\(role)")
        }

        // 2. Manual trigger fast path (skip gesture/modifier/selection-diff/dedup/English checks)
        if context.isManualTrigger {
            let cleaned = EnglishTextFilter.cleanInput(context.text)
            if cleaned.isEmpty {
                return .reject(reason: "empty")
            }
            if cleaned.count > EnglishTextFilter.maxLength {
                return .reject(reason: "too_long")
            }
            return .allow(cleanedText: cleaned)
        }

        // 3. Blocklisted bundle ID
        if let bundleID = context.sourceAppBundleID, excludedBundleIDs.contains(bundleID) {
            return .reject(reason: "excluded_app")
        }

        // 4. Modifier key check (reject Cmd / Ctrl / Opt; allow Shift)
        if (context.modifierFlagsRaw & Self.disallowedModifierMask) != 0 {
            return .reject(reason: "modifier_key_pressed")
        }

        // 5. Gesture validation (drag >= minDragDistance OR double/triple click within maxClickMoveDistance)
        let dx = context.mouseUpPoint.x - context.mouseDownPoint.x
        let dy = context.mouseUpPoint.y - context.mouseDownPoint.y
        let distance = hypot(dx, dy)
        let isValidDrag = distance >= minDragDistance
        let isValidMultiClick = (context.clickCount == 2 || context.clickCount == 3) && distance <= maxClickMoveDistance
        if !isValidDrag && !isValidMultiClick {
            return .reject(reason: "invalid_gesture")
        }

        // 6. Selection diff check: apply ONLY on drag gestures (clickCount == 1),
        // so deliberate double/triple-click (clickCount >= 2) on a previously selected word
        // after closing the panel (outside dedupWindowSeconds) is allowed, while drag-on-non-text
        // with a stale selection remains rejected.
        if context.clickCount == 1 {
            let hasBeforeSelection = context.selectionBeforeGesture != nil
            let hasRangeInfo = context.rangeBeforeGesture != nil || context.rangeAfterGesture != nil
            if hasBeforeSelection || hasRangeInfo {
                if context.selectionBeforeGesture == context.text && context.rangeBeforeGesture == context.rangeAfterGesture {
                    return .reject(reason: "selection_unchanged")
                }
            }
        }

        // 7. English text filter
        let filterDecision = EnglishTextFilter.evaluate(context.text)
        guard case .allow(let cleanedText) = filterDecision else {
            return filterDecision
        }

        // 8. Deduplication within dedupWindowSeconds
        if isDuplicate(bundleID: context.sourceAppBundleID, text: cleanedText, at: context.timestamp) {
            return .reject(reason: "duplicate_selection")
        }

        return .allow(cleanedText: cleanedText)
    }

    public func recordTriggered(bundleID: String?, text: String, at: Date = Date()) {
        let normalized = normalizeForDedup(text)
        let keyBundle = bundleID ?? ""
        lock.lock()
        defer { lock.unlock() }

        pruneExpired(relativeTo: at)
        recentRecords.append(TriggerRecord(bundleID: keyBundle, normalizedText: normalized, timestamp: at))
        if recentRecords.count > 32 {
            recentRecords.removeFirst(recentRecords.count - 32)
        }
    }

    public func resetDedup() {
        lock.lock()
        recentRecords.removeAll()
        lock.unlock()
    }

    private func isDuplicate(bundleID: String?, text: String, at timestamp: Date) -> Bool {
        let normalized = normalizeForDedup(text)
        let keyBundle = bundleID ?? ""
        lock.lock()
        defer { lock.unlock() }

        pruneExpired(relativeTo: timestamp)
        return recentRecords.contains { record in
            record.bundleID == keyBundle
                && record.normalizedText == normalized
                && timestamp.timeIntervalSince(record.timestamp) >= 0
                && timestamp.timeIntervalSince(record.timestamp) < dedupWindowSeconds
        }
    }

    private func pruneExpired(relativeTo now: Date) {
        recentRecords.removeAll { record in
            now.timeIntervalSince(record.timestamp) >= dedupWindowSeconds
        }
    }

    private func normalizeForDedup(_ text: String) -> String {
        let cleaned = EnglishTextFilter.cleanInput(text)
        return cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
