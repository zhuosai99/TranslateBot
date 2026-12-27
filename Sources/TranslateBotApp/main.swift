import AppKit
import Foundation
import TranslateBotCore
import TranslateBotUI

@MainActor
private func runSmokeCheck() -> Int32 {
    var failures: [String] = []

    // 1. Verify TranslationConfig.default
    let config = TranslationConfig.default
    if config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        failures.append("TranslationConfig.default.model is empty")
    }
    if config.effort != "low" {
        failures.append("Expected TranslationConfig.default.effort == \"low\", got \"\(config.effort)\"")
    }

    // 2. Verify EnglishTextFilter
    let allowSample = EnglishTextFilter.evaluate("Machine learning systems improve developer productivity.")
    if case .allow = allowSample {
        // ok
    } else {
        failures.append("EnglishTextFilter rejected valid English sentence: \(allowSample)")
    }

    let cjkSample = EnglishTextFilter.evaluate("使用 AI 写代码")
    if case .reject = cjkSample {
        // ok
    } else {
        failures.append("EnglishTextFilter unexpectedly allowed CJK-dominant text: \(cjkSample)")
    }

    let urlSample = EnglishTextFilter.evaluate("https://openai.com/research")
    if case .reject = urlSample {
        // ok
    } else {
        failures.append("EnglishTextFilter unexpectedly allowed pure URL: \(urlSample)")
    }

    // 3. Verify TextFormatter
    let formattedParagraphs = TextFormatter.formatParagraphs(
        "第一段由于 PDF 换行被\n意外折断了。\n\n1. 第一条要点 2. 第二条要点"
    )
    if formattedParagraphs.count < 2 {
        failures.append("TextFormatter.formatParagraphs expected >= 2 paragraphs, got \(formattedParagraphs.count)")
    }
    let cleanedCopy = TextFormatter.cleanForCopy("Line one\nline two\n\nSecond paragraph")
    if cleanedCopy.isEmpty {
        failures.append("TextFormatter.cleanForCopy returned empty string")
    }

    // 4. Verify SelectionGuard
    let guardInstance = SelectionGuard()
    let secureContext = SelectionContext(
        text: "Secret English Phrase",
        sourceAppBundleID: "com.apple.Safari",
        sourceAppName: "Safari",
        focusedRole: "AXSecureTextField",
        isSecureField: true,
        selectionBeforeGesture: nil,
        rangeBeforeGesture: nil,
        rangeAfterGesture: "0:21",
        mouseDownPoint: CGPoint(x: 100, y: 100),
        mouseUpPoint: CGPoint(x: 220, y: 100),
        clickCount: 1,
        modifierFlagsRaw: 0,
        timestamp: Date(),
        isManualTrigger: false
    )
    if case .reject = guardInstance.evaluate(secureContext) {
        // ok
    } else {
        failures.append("SelectionGuard failed to reject secure text field")
    }

    let validDragContext = SelectionContext(
        text: "Natural language processing",
        sourceAppBundleID: "com.apple.Safari",
        sourceAppName: "Safari",
        focusedRole: "AXStaticText",
        isSecureField: false,
        selectionBeforeGesture: "",
        rangeBeforeGesture: "0:0",
        rangeAfterGesture: "0:27",
        mouseDownPoint: CGPoint(x: 100, y: 100),
        mouseUpPoint: CGPoint(x: 240, y: 100),
        clickCount: 1,
        modifierFlagsRaw: 0,
        timestamp: Date(),
        isManualTrigger: false
    )
    if case .allow = guardInstance.evaluate(validDragContext) {
        // ok
    } else {
        failures.append("SelectionGuard rejected valid English drag selection")
    }

    let manualContext = SelectionContext(
        text: "Hello world",
        sourceAppBundleID: "com.apple.Safari",
        sourceAppName: "Safari",
        focusedRole: "AXStaticText",
        isSecureField: false,
        selectionBeforeGesture: nil,
        rangeBeforeGesture: nil,
        rangeAfterGesture: nil,
        mouseDownPoint: .zero,
        mouseUpPoint: .zero,
        clickCount: 1,
        modifierFlagsRaw: 0,
        timestamp: Date(),
        isManualTrigger: true
    )
    if case .allow = guardInstance.evaluate(manualContext) {
        // ok
    } else {
        failures.append("SelectionGuard rejected valid manual trigger")
    }

    // 5. Verify FloatingPanelController resource bundle & panel.html
    guard let resourceBundle = FloatingPanelController.resolveResourceBundle() else {
        failures.append("FloatingPanelController.resolveResourceBundle() returned nil")
        printFailures(failures)
        return 1
    }
    guard let panelURL = resourceBundle.url(forResource: "panel", withExtension: "html") else {
        failures.append("panel.html not found in resource bundle at \(resourceBundle.bundlePath)")
        printFailures(failures)
        return 1
    }

    if !failures.isEmpty {
        printFailures(failures)
        return 1
    }

    print(
        """
        TranslateBot smoke-check OK
        - model: \(config.model) (effort: \(config.effort), timeout: \(Int(config.timeoutSeconds))s)
        - EnglishTextFilter: OK
        - TextFormatter: OK (\(formattedParagraphs.count) paragraphs)
        - SelectionGuard: OK
        - UI bundle: \(panelURL.path)
        """
    )
    return 0
}

private func printFailures(_ failures: [String]) {
    for failure in failures {
        fputs("SMOKE-CHECK FAIL: \(failure)\n", stderr)
    }
}

if CommandLine.arguments.contains("--smoke-check") {
    let exitCode = MainActor.assumeIsolated {
        runSmokeCheck()
    }
    exit(exitCode)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
