import AppKit
import Foundation
import TranslateBotCore
import WebKit

private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: FloatingPanelController?

    init(target: FloatingPanelController) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            target?.handleScriptMessage(message)
        }
    }
}

@MainActor
public final class FloatingPanelController: NSObject, WKNavigationDelegate {
    private enum Layout {
        static let panelWidth: CGFloat = 380
        static let paddingLeft: CGFloat = 28
        static let paddingRight: CGFloat = 28
        static let paddingTop: CGFloat = 16
        static let paddingBottom: CGFloat = 40
        static let windowWidth: CGFloat = panelWidth + paddingLeft + paddingRight // 436
        static let minWindowHeight: CGFloat = 196
        static let maxWindowHeight: CGFloat = 500
        static let defaultWindowHeight: CGFloat = 260
        static let screenMargin: CGFloat = 8
        static let cursorOffsetY: CGFloat = 14
    }

    private static let themeDefaultsKey = "TranslateBot.ThemePreference"
    private static let messageHandlerName = "translateBot"
    private static let streamingCoalesceInterval: TimeInterval = 0.033

    public var onClose: (() -> Void)?
    public var onRetry: ((String) -> Void)?
    public var onThemeChanged: ((ThemePreference) -> Void)?

    public var isVisible: Bool {
        panel.isVisible
    }

    public private(set) var isPinned: Bool = false

    public var panelFrame: NSRect {
        let frame = panel.frame
        return NSRect(
            x: frame.minX + Layout.paddingLeft,
            y: frame.minY + Layout.paddingBottom,
            width: max(0, frame.width - Layout.paddingLeft - Layout.paddingRight),
            height: max(0, frame.height - Layout.paddingTop - Layout.paddingBottom)
        )
    }

    private let panel: NonActivatingPanel
    private let webView: WKWebView
    private var themePreference: ThemePreference
    private var isWebViewReady = false
    private var pendingScripts: [String] = []

    private var currentSourceText: String = ""
    private var currentTranslationText: String = ""

    private var hasRenderedFirstStreamingChunk = false
    private var lastStreamingRenderTime: TimeInterval = 0
    private var pendingStreamingUpdate: (text: String, elapsedSeconds: Double)?
    private var streamingFlushWorkItem: DispatchWorkItem?

    private var dragStartMouseLocation: NSPoint?
    private var dragStartWindowOrigin: NSPoint?

    private nonisolated(unsafe) var globalKeyMonitor: Any?
    private nonisolated(unsafe) var localKeyMonitor: Any?
    private nonisolated(unsafe) var globalMouseMonitor: Any?
    private nonisolated(unsafe) var localMouseMonitor: Any?

    public init(initialTheme: ThemePreference = .system) {
        self.themePreference = initialTheme

        let initialRect = NSRect(
            x: 0,
            y: 0,
            width: Layout.windowWidth,
            height: Layout.defaultWindowHeight
        )
        let panel = NonActivatingPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        self.panel = panel

        let config = WKWebViewConfiguration()
        config.preferences.setValue(false, forKey: "developerExtrasEnabled")
        let webView = WKWebView(frame: NSRect(origin: .zero, size: initialRect.size), configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.layer?.backgroundColor = NSColor.clear.cgColor
        self.webView = webView

        super.init()

        let proxy = WeakScriptMessageHandler(target: self)
        config.userContentController.add(proxy, name: Self.messageHandlerName)
        webView.navigationDelegate = self

        let container = NSView(frame: NSRect(origin: .zero, size: initialRect.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.addSubview(webView)
        panel.contentView = container

        loadPanelHTML()
    }

    deinit {
        if let monitor = globalKeyMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = localKeyMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = globalMouseMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = localMouseMonitor { NSEvent.removeMonitor(monitor) }
    }

    public static func resolveResourceBundle() -> Bundle? {
        let bundleName = "TranslateBot_TranslateBotUI.bundle"
        var candidates: [URL] = []

        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent(bundleName))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent(bundleName))

        if let executableDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(executableDir.appendingPathComponent(bundleName))
            candidates.append(
                executableDir
                    .deletingLastPathComponent()
                    .appendingPathComponent("Resources")
                    .appendingPathComponent(bundleName)
            )
        }

        let classBundle = Bundle(for: FloatingPanelController.self)
        candidates.append(classBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleName))
        candidates.append(classBundle.bundleURL)

        for candidateURL in candidates {
            if let bundle = Bundle(url: candidateURL),
               bundle.url(forResource: "panel", withExtension: "html") != nil {
                return bundle
            }
        }

        #if SWIFT_PACKAGE
        if Bundle.module.url(forResource: "panel", withExtension: "html") != nil {
            return Bundle.module
        }
        #endif

        return nil
    }

    public func showLoading(sourceText: String, near point: NSPoint) {
        cancelPendingStreamingUpdate(resetFirstChunk: true)
        currentSourceText = sourceText
        currentTranslationText = ""

        if !(isVisible && isPinned) {
            positionPanel(near: point)
        }

        panel.orderFrontRegardless()
        installDismissMonitors()

        callUI("setLoading", payload: [
            "sourceText": sourceText,
            "elapsedSeconds": 0.0
        ])
    }

    public func updateStreaming(text: String, elapsedSeconds: Double) {
        currentTranslationText = text

        // Always render the first streaming chunk immediately (0ms delay) for instant TTFT perception
        if !hasRenderedFirstStreamingChunk {
            cancelPendingStreamingUpdate(resetFirstChunk: false)
            renderStreamingNow(text: text, elapsedSeconds: elapsedSeconds)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsedSinceLastRender = now - lastStreamingRenderTime

        if streamingFlushWorkItem == nil && elapsedSinceLastRender >= Self.streamingCoalesceInterval {
            renderStreamingNow(text: text, elapsedSeconds: elapsedSeconds)
            return
        }

        pendingStreamingUpdate = (text: text, elapsedSeconds: elapsedSeconds)

        if streamingFlushWorkItem == nil {
            let delay = max(0.001, Self.streamingCoalesceInterval - elapsedSinceLastRender)
            let workItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.streamingFlushWorkItem = nil
                    guard let pending = self.pendingStreamingUpdate else { return }
                    self.pendingStreamingUpdate = nil
                    self.renderStreamingNow(text: pending.text, elapsedSeconds: pending.elapsedSeconds)
                }
            }
            streamingFlushWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }

    public func showResult(text: String, elapsedSeconds: Double, fromCache: Bool) {
        cancelPendingStreamingUpdate(resetFirstChunk: true)
        currentTranslationText = text
        let paragraphs = TextFormatter.formatParagraphs(text)
        callUI("setResult", payload: [
            "text": text,
            "paragraphs": paragraphs,
            "elapsedSeconds": elapsedSeconds,
            "fromCache": fromCache
        ])
    }

    public func showError(message: String, elapsedSeconds: Double) {
        cancelPendingStreamingUpdate(resetFirstChunk: true)
        currentTranslationText = ""
        callUI("setError", payload: [
            "message": message,
            "elapsedSeconds": elapsedSeconds
        ])
    }

    public func hide(force: Bool = false) {
        if !force && isPinned {
            return
        }
        cancelPendingStreamingUpdate(resetFirstChunk: true)
        dragStartMouseLocation = nil
        dragStartWindowOrigin = nil
        removeDismissMonitors()
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    private func renderStreamingNow(text: String, elapsedSeconds: Double) {
        hasRenderedFirstStreamingChunk = true
        lastStreamingRenderTime = ProcessInfo.processInfo.systemUptime
        currentTranslationText = text
        let paragraphs = TextFormatter.formatParagraphs(text)
        callUI("setStreaming", payload: [
            "text": text,
            "paragraphs": paragraphs,
            "elapsedSeconds": elapsedSeconds
        ])
    }

    private func cancelPendingStreamingUpdate(resetFirstChunk: Bool) {
        streamingFlushWorkItem?.cancel()
        streamingFlushWorkItem = nil
        pendingStreamingUpdate = nil
        if resetFirstChunk {
            hasRenderedFirstStreamingChunk = false
            lastStreamingRenderTime = 0
        }
    }

    public func contains(screenPoint: NSPoint) -> Bool {
        guard panel.isVisible else { return false }
        return panelFrame.contains(screenPoint)
    }

    public func setThemePreference(_ preference: ThemePreference) {
        themePreference = preference
        UserDefaults.standard.set(preference.rawValue, forKey: Self.themeDefaultsKey)
        evaluateOrQueue("window.TranslateBotUI && window.TranslateBotUI.setTheme(\(jsonStringLiteral(preference.rawValue)));")
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isWebViewReady = true
        let initThemeJS = "window.TranslateBotUI && window.TranslateBotUI.setTheme(\(jsonStringLiteral(themePreference.rawValue)));"
        let initPinJS = "window.TranslateBotUI && window.TranslateBotUI.setPinned(\(isPinned ? "true" : "false"));"
        webView.evaluateJavaScript(initThemeJS, completionHandler: nil)
        webView.evaluateJavaScript(initPinJS, completionHandler: nil)

        let queued = pendingScripts
        pendingScripts.removeAll()
        for script in queued {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    // MARK: - JS Bridge

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            return
        }

        switch type {
        case "close":
            closeByUser()

        case "retry":
            if !currentSourceText.isEmpty {
                onRetry?(currentSourceText)
            }

        case "pinChanged":
            if let pinned = body["pinned"] as? Bool {
                isPinned = pinned
            }

        case "themeChanged":
            if let raw = body["theme"] as? String,
               let pref = ThemePreference(rawValue: raw) {
                themePreference = pref
                UserDefaults.standard.set(pref.rawValue, forKey: Self.themeDefaultsKey)
                onThemeChanged?(pref)
            }

        case "copy":
            let textToCopy: String
            if let provided = body["text"] as? String, !provided.isEmpty {
                textToCopy = provided
            } else {
                textToCopy = TextFormatter.cleanForCopy(currentTranslationText)
            }
            if !textToCopy.isEmpty {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(textToCopy, forType: .string)
            }

        case "resize":
            if let totalHeight = body["totalHeight"] as? Double {
                resizeWindowTopAnchored(to: CGFloat(totalHeight))
            } else if let totalHeight = body["totalHeight"] as? Int {
                resizeWindowTopAnchored(to: CGFloat(totalHeight))
            }

        case "dragStart":
            dragStartMouseLocation = NSEvent.mouseLocation
            dragStartWindowOrigin = panel.frame.origin

        case "dragMove":
            guard let startMouse = dragStartMouseLocation,
                  let startOrigin = dragStartWindowOrigin else {
                return
            }
            let currentMouse = NSEvent.mouseLocation
            let newOrigin = NSPoint(
                x: startOrigin.x + (currentMouse.x - startMouse.x),
                y: startOrigin.y + (currentMouse.y - startMouse.y)
            )
            panel.setFrameOrigin(newOrigin)

        case "dragEnd":
            dragStartMouseLocation = nil
            dragStartWindowOrigin = nil

        default:
            break
        }
    }

    // MARK: - Private Helpers

    private func loadPanelHTML() {
        guard let bundle = Self.resolveResourceBundle(),
              let htmlURL = bundle.url(forResource: "panel", withExtension: "html") else {
            return
        }
        webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
    }

    private func callUI(_ method: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        evaluateOrQueue("window.TranslateBotUI && window.TranslateBotUI.\(method)(\(json));")
    }

    private func evaluateOrQueue(_ script: String) {
        if isWebViewReady {
            webView.evaluateJavaScript(script, completionHandler: nil)
        } else {
            pendingScripts.append(script)
        }
    }

    private func jsonStringLiteral(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string], options: []),
              let encoded = String(data: data, encoding: .utf8),
              encoded.count >= 2 else {
            return "\"\""
        }
        return String(encoded.dropFirst().dropLast())
    }

    private func closeByUser() {
        let wasVisible = panel.isVisible
        hide(force: true)
        if wasVisible {
            onClose?()
        }
    }

    private func positionPanel(near point: NSPoint) {
        let screen = screenContaining(point: point) ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let windowSize = panel.frame.size
        let visiblePanelHeight = windowSize.height - Layout.paddingTop - Layout.paddingBottom

        // Desired visible card top-left slightly offset below cursor
        var cardMinX = point.x - 24
        var cardMaxY = point.y - Layout.cursorOffsetY
        var cardMinY = cardMaxY - visiblePanelHeight

        // Flip above cursor if placing below overflows bottom of screen
        if cardMinY < visibleFrame.minY + Layout.screenMargin {
            let flippedMinY = point.y + Layout.cursorOffsetY
            if flippedMinY + visiblePanelHeight <= visibleFrame.maxY - Layout.screenMargin {
                cardMinY = flippedMinY
                cardMaxY = cardMinY + visiblePanelHeight
            }
        }

        // Clamp visible card strictly within screen visibleFrame
        let minCardX = visibleFrame.minX + Layout.screenMargin
        let maxCardX = visibleFrame.maxX - Layout.screenMargin - Layout.panelWidth
        cardMinX = min(max(cardMinX, minCardX), max(minCardX, maxCardX))

        let minCardY = visibleFrame.minY + Layout.screenMargin
        let maxCardY = visibleFrame.maxY - Layout.screenMargin - visiblePanelHeight
        cardMinY = min(max(cardMinY, minCardY), max(minCardY, maxCardY))

        let windowOrigin = NSPoint(
            x: round(cardMinX - Layout.paddingLeft),
            y: round(cardMinY - Layout.paddingBottom)
        )
        panel.setFrameOrigin(windowOrigin)
    }

    private func resizeWindowTopAnchored(to requestedHeight: CGFloat) {
        let clampedHeight = round(min(max(requestedHeight, Layout.minWindowHeight), Layout.maxWindowHeight))
        var frame = panel.frame
        if abs(frame.height - clampedHeight) < 1 {
            return
        }

        let anchoredTopY = frame.maxY
        var newOriginY = anchoredTopY - clampedHeight

        let referencePoint = NSPoint(x: frame.midX, y: frame.midY)
        if let visibleFrame = (screenContaining(point: referencePoint) ?? NSScreen.main)?.visibleFrame {
            let minWindowY = visibleFrame.minY + Layout.screenMargin - Layout.paddingBottom
            let maxWindowY = visibleFrame.maxY - Layout.screenMargin + Layout.paddingTop - clampedHeight
            if newOriginY < minWindowY {
                newOriginY = min(minWindowY, maxWindowY)
            }
            if newOriginY > maxWindowY {
                newOriginY = maxWindowY
            }
        }

        frame.origin.y = round(newOriginY)
        frame.size.height = clampedHeight
        frame.size.width = Layout.windowWidth
        panel.setFrame(frame, display: true)
    }

    private func screenContaining(point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                Task { @MainActor [weak self] in
                    self?.closeByUser()
                }
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                Task { @MainActor [weak self] in
                    self?.closeByUser()
                }
                return nil
            }
            return event
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, !self.isPinned else { return }
                let mouseLocation = NSEvent.mouseLocation
                if !self.contains(screenPoint: mouseLocation) {
                    self.closeByUser()
                }
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, !self.isPinned else { return }
                let mouseLocation = NSEvent.mouseLocation
                if !self.contains(screenPoint: mouseLocation) {
                    self.closeByUser()
                }
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }
}
