import CoreGraphics
import XCTest
@testable import TranslateBotCore

final class SelectionGuardTests: XCTestCase {
    private func makeValidDragContext(
        text: String = "Hello world",
        bundleID: String? = "com.apple.Safari",
        role: String? = "AXStaticText",
        isSecureField: Bool = false,
        selectionBefore: String? = nil,
        rangeBefore: String? = nil,
        rangeAfter: String? = nil,
        down: CGPoint = CGPoint(x: 100, y: 100),
        up: CGPoint = CGPoint(x: 160, y: 100),
        clickCount: Int = 1,
        modifiers: UInt = 0,
        timestamp: Date = Date(timeIntervalSince1970: 1000),
        isManualTrigger: Bool = false
    ) -> SelectionContext {
        SelectionContext(
            text: text,
            sourceAppBundleID: bundleID,
            sourceAppName: "Safari",
            focusedRole: role,
            isSecureField: isSecureField,
            selectionBeforeGesture: selectionBefore,
            rangeBeforeGesture: rangeBefore,
            rangeAfterGesture: rangeAfter,
            mouseDownPoint: down,
            mouseUpPoint: up,
            clickCount: clickCount,
            modifierFlagsRaw: modifiers,
            timestamp: timestamp,
            isManualTrigger: isManualTrigger
        )
    }

    func testAllowsValidDragAndMultiClickGestures() {
        let guardObj = SelectionGuard()

        // Valid drag (>= 8pt)
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(down: .zero, up: CGPoint(x: 8, y: 0))),
            .allow(cleanedText: "Hello world")
        )

        // Valid double-click (<= 6pt movement)
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "translate",
                down: CGPoint(x: 50, y: 50),
                up: CGPoint(x: 53, y: 54),
                clickCount: 2
            )),
            .allow(cleanedText: "translate")
        )

        // Valid triple-click (<= 6pt movement)
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "This is a full paragraph.",
                down: CGPoint(x: 50, y: 50),
                up: CGPoint(x: 50, y: 50),
                clickCount: 3
            )),
            .allow(cleanedText: "This is a full paragraph.")
        )
    }

    func testRejectsSecureFieldAndChromeRolesEvenOnManualTrigger() {
        let guardObj = SelectionGuard()

        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(isSecureField: true, isManualTrigger: false)),
            .reject(reason: "secure_field")
        )
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(isSecureField: true, isManualTrigger: true)),
            .reject(reason: "secure_field")
        )

        for role in SelectionGuard.chromeRoles {
            let autoDecision = guardObj.evaluate(makeValidDragContext(role: role, isManualTrigger: false))
            let manualDecision = guardObj.evaluate(makeValidDragContext(role: role, isManualTrigger: true))
            XCTAssertEqual(autoDecision, .reject(reason: "ui_chrome_role:\(role)"))
            XCTAssertEqual(manualDecision, .reject(reason: "ui_chrome_role:\(role)"))
        }
    }

    func testRejectsExcludedApps() {
        let guardObj = SelectionGuard()
        let blockedApps = [
            "com.translatebot.app",
            "com.1password.1password",
            "com.bitwarden.desktop",
            "com.apple.keychainaccess",
            "org.keepassxc.keepassxc",
            "com.figma.Desktop",
            "com.bohemiancoding.sketch3",
            "com.adobe.Photoshop",
            "com.adobe.illustrator",
            "org.blenderfoundation.blender",
            "com.apple.ScreenSharing"
        ]

        for bundleID in blockedApps {
            XCTAssertEqual(
                guardObj.evaluate(makeValidDragContext(bundleID: bundleID)),
                .reject(reason: "excluded_app"),
                "Expected excluded_app for \(bundleID)"
            )
        }
    }

    func testModifierKeysRejectCmdCtrlOptAndAllowShift() {
        let guardObj = SelectionGuard()

        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(modifiers: SelectionGuard.commandModifierMask)),
            .reject(reason: "modifier_key_pressed")
        )
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(modifiers: SelectionGuard.controlModifierMask)),
            .reject(reason: "modifier_key_pressed")
        )
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(modifiers: SelectionGuard.optionModifierMask)),
            .reject(reason: "modifier_key_pressed")
        )
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(modifiers: SelectionGuard.shiftModifierMask)),
            .allow(cleanedText: "Hello world")
        )
    }

    func testRejectsInvalidGestureDistances() {
        let guardObj = SelectionGuard()

        // Single click with 4pt move (< 8pt)
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(down: .zero, up: CGPoint(x: 4, y: 0), clickCount: 1)),
            .reject(reason: "invalid_gesture")
        )

        // Double click with 7pt move (> 6pt and < 8pt)
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(down: .zero, up: CGPoint(x: 7, y: 0), clickCount: 2)),
            .reject(reason: "invalid_gesture")
        )
    }

    func testSelectionDiffCheck() {
        let guardObj = SelectionGuard(dedupWindowSeconds: 2.0)
        let t0 = Date(timeIntervalSince1970: 2000)

        // Drag (clickCount == 1): same text and same range -> reject
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "Hello world",
                selectionBefore: "Hello world",
                rangeBefore: "{0,11}",
                rangeAfter: "{0,11}",
                clickCount: 1,
                timestamp: t0
            )),
            .reject(reason: "selection_unchanged")
        )

        // Drag (clickCount == 1): same text and both ranges nil -> reject
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "Hello world",
                selectionBefore: "Hello world",
                rangeBefore: nil,
                rangeAfter: nil,
                clickCount: 1,
                timestamp: t0
            )),
            .reject(reason: "selection_unchanged")
        )

        // Drag (clickCount == 1): same text but different range -> allow
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "Hello world",
                selectionBefore: "Hello world",
                rangeBefore: "{0,11}",
                rangeAfter: "{42,11}",
                clickCount: 1,
                timestamp: t0
            )),
            .allow(cleanedText: "Hello world")
        )

        // Drag (clickCount == 1): different text -> allow
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "New selection",
                selectionBefore: "Old selection",
                rangeBefore: "{0,13}",
                rangeAfter: "{0,13}",
                clickCount: 1,
                timestamp: t0
            )),
            .allow(cleanedText: "New selection")
        )

        // Deliberate double-click (clickCount == 2) on already-selected word outside dedupWindowSeconds -> allow
        guardObj.recordTriggered(bundleID: "com.apple.Safari", text: "translate", at: t0)
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "translate",
                selectionBefore: "translate",
                rangeBefore: "{5,9}",
                rangeAfter: "{5,9}",
                down: CGPoint(x: 100, y: 100),
                up: CGPoint(x: 101, y: 101),
                clickCount: 2,
                timestamp: t0.addingTimeInterval(0.5)
            )),
            .reject(reason: "duplicate_selection")
        )
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "translate",
                selectionBefore: "translate",
                rangeBefore: "{5,9}",
                rangeAfter: "{5,9}",
                down: CGPoint(x: 100, y: 100),
                up: CGPoint(x: 101, y: 101),
                clickCount: 2,
                timestamp: t0.addingTimeInterval(2.5)
            )),
            .allow(cleanedText: "translate")
        )

        // Deliberate triple-click (clickCount == 3) with unchanged selection outside dedupWindowSeconds -> allow
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "This is a full paragraph.",
                selectionBefore: "This is a full paragraph.",
                rangeBefore: "{0,25}",
                rangeAfter: "{0,25}",
                down: CGPoint(x: 100, y: 100),
                up: CGPoint(x: 100, y: 100),
                clickCount: 3,
                timestamp: t0.addingTimeInterval(2.5)
            )),
            .allow(cleanedText: "This is a full paragraph.")
        )
    }

    func testDeduplicationWindowAndReset() {
        let guardObj = SelectionGuard(dedupWindowSeconds: 2.0)
        let t0 = Date(timeIntervalSince1970: 5000)

        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(text: "Hello world", timestamp: t0)),
            .allow(cleanedText: "Hello world")
        )
        guardObj.recordTriggered(bundleID: "com.apple.Safari", text: "Hello world", at: t0)

        // Same app & text within 2.0s -> rejected
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "Hello   world",
                timestamp: t0.addingTimeInterval(1.5)
            )),
            .reject(reason: "duplicate_selection")
        )

        // Different app within 2.0s -> allowed
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "Hello world",
                bundleID: "com.google.Chrome",
                timestamp: t0.addingTimeInterval(1.5)
            )),
            .allow(cleanedText: "Hello world")
        )

        // After window expires -> allowed
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "Hello world",
                timestamp: t0.addingTimeInterval(2.1)
            )),
            .allow(cleanedText: "Hello world")
        )

        // Explicit reset allows immediately
        guardObj.recordTriggered(bundleID: "com.apple.Safari", text: "Hello world", at: t0.addingTimeInterval(3.0))
        guardObj.resetDedup()
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(
                text: "Hello world",
                timestamp: t0.addingTimeInterval(3.1)
            )),
            .allow(cleanedText: "Hello world")
        )
    }

    func testManualTriggerBypassesGestureAppModifierAndEnglishChecks() {
        let guardObj = SelectionGuard()
        let context = makeValidDragContext(
            text: "  使用 AI 写代码  ",
            bundleID: "com.figma.Desktop",
            selectionBefore: "  使用 AI 写代码  ",
            rangeBefore: "{0,9}",
            rangeAfter: "{0,9}",
            down: .zero,
            up: .zero,
            clickCount: 1,
            modifiers: SelectionGuard.commandModifierMask,
            isManualTrigger: true
        )

        XCTAssertEqual(guardObj.evaluate(context), .allow(cleanedText: "使用 AI 写代码"))

        // Still rejects empty and > 4000 chars
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(text: "   ", isManualTrigger: true)),
            .reject(reason: "empty")
        )
        XCTAssertEqual(
            guardObj.evaluate(makeValidDragContext(text: String(repeating: "x", count: 4001), isManualTrigger: true)),
            .reject(reason: "too_long")
        )
    }
}
