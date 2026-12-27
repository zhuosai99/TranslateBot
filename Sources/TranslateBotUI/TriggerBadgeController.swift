import AppKit
import Foundation

private final class NonActivatingBadgePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class MonochromeBadgeView: NSView {
    var onClick: (() -> Void)?

    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        layer?.shadowRadius = 8
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateColors()
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateColors()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if bounds.contains(localPoint) {
            onClick?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        updateColors()

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let textColor = isDark
            ? NSColor(white: 0.925, alpha: 1.0) // #ececec
            : NSColor(white: 0.051, alpha: 1.0) // #0d0d0d

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: textColor
        ]
        let label = NSAttributedString(string: "译", attributes: attributes)
        let size = label.size()
        let drawPoint = NSPoint(
            x: (bounds.width - size.width) / 2.0,
            y: (bounds.height - size.height) / 2.0
        )
        label.draw(at: drawPoint)
    }

    private func updateColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            let bg = isHovered
                ? NSColor(white: 0.16, alpha: 1.0) // #292929
                : NSColor(white: 0.09, alpha: 1.0) // #171717
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = NSColor(white: 1.0, alpha: 0.12).cgColor
            layer?.shadowOpacity = 0.45
        } else {
            let bg = isHovered
                ? NSColor(white: 0.94, alpha: 1.0) // #f0f0f0
                : NSColor(white: 1.0, alpha: 1.0)  // #ffffff
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = NSColor(white: 0.0, alpha: 0.10).cgColor
            layer?.shadowOpacity = 0.16
        }
    }
}

@MainActor
public final class TriggerBadgeController: NSObject {
    private enum Layout {
        static let pillWidth: CGFloat = 34
        static let pillHeight: CGFloat = 28
        static let shadowPadding: CGFloat = 10
        static let windowWidth: CGFloat = pillWidth + shadowPadding * 2
        static let windowHeight: CGFloat = pillHeight + shadowPadding * 2
        static let autoHideDelay: TimeInterval = 3.5
    }

    public var onTrigger: ((String, NSPoint) -> Void)?

    private let panel: NonActivatingBadgePanel
    private let badgeView: MonochromeBadgeView
    private var pendingText: String = ""
    private var anchorPoint: NSPoint = .zero
    private var autoHideWorkItem: DispatchWorkItem?
    private nonisolated(unsafe) var outsideClickMonitor: Any?

    public override init() {
        let panelRect = NSRect(x: 0, y: 0, width: Layout.windowWidth, height: Layout.windowHeight)
        let panel = NonActivatingBadgePanel(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        self.panel = panel

        let container = NSView(frame: NSRect(origin: .zero, size: panelRect.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let badgeView = MonochromeBadgeView(
            frame: NSRect(
                x: Layout.shadowPadding,
                y: Layout.shadowPadding,
                width: Layout.pillWidth,
                height: Layout.pillHeight
            )
        )
        container.addSubview(badgeView)
        panel.contentView = container
        self.badgeView = badgeView

        super.init()

        self.badgeView.onClick = { [weak self] in
            self?.handleBadgeClicked()
        }
    }

    deinit {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    public func show(for text: String, near point: NSPoint) {
        pendingText = text
        anchorPoint = point

        positionBadge(near: point)
        badgeView.needsDisplay = true
        panel.orderFrontRegardless()
        installOutsideClickMonitor()
        scheduleAutoHide()
    }

    public func hide() {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        removeOutsideClickMonitor()
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    public func contains(screenPoint: NSPoint) -> Bool {
        guard panel.isVisible else { return false }
        let pillFrame = panel.frame.insetBy(dx: Layout.shadowPadding, dy: Layout.shadowPadding)
        return pillFrame.contains(screenPoint)
    }

    // MARK: - Private

    private func handleBadgeClicked() {
        let text = pendingText
        let point = anchorPoint
        hide()
        if !text.isEmpty {
            onTrigger?(text, point)
        }
    }

    private func scheduleAutoHide() {
        autoHideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.hide()
            }
        }
        autoHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Layout.autoHideDelay, execute: item)
    }

    private func positionBadge(near point: NSPoint) {
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var pillX = point.x + 10
        var pillY = point.y - Layout.pillHeight - 10

        if pillX + Layout.pillWidth > visibleFrame.maxX - 8 {
            pillX = point.x - Layout.pillWidth - 10
        }
        if pillY < visibleFrame.minY + 8 {
            pillY = point.y + 10
        }

        pillX = min(max(pillX, visibleFrame.minX + 8), visibleFrame.maxX - Layout.pillWidth - 8)
        pillY = min(max(pillY, visibleFrame.minY + 8), visibleFrame.maxY - Layout.pillHeight - 8)

        panel.setFrameOrigin(
            NSPoint(
                x: round(pillX - Layout.shadowPadding),
                y: round(pillY - Layout.shadowPadding)
            )
        )
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                if !self.contains(screenPoint: NSEvent.mouseLocation) {
                    self.hide()
                }
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }
}
