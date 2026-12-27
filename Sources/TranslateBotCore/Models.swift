import CoreGraphics
import Foundation

public enum TriggerMode: String, Codable, CaseIterable, Sendable {
    case smartAuto
    case iconConfirm
    case hotkeyOnly
}

public enum ThemePreference: String, Codable, CaseIterable, Sendable {
    case system
    case light
    case dark
}

public struct TranslationConfig: Sendable, Equatable {
    public var agyPath: String?
    public var model: String
    public var effort: String
    public var timeoutSeconds: TimeInterval

    public init(
        agyPath: String? = nil,
        model: String = "gemini-helium-low",
        effort: String = "low",
        timeoutSeconds: TimeInterval = 30
    ) {
        self.agyPath = agyPath
        self.model = model
        self.effort = effort
        self.timeoutSeconds = timeoutSeconds
    }

    public static let `default` = TranslationConfig()
}

public struct SelectionContext: Sendable, Equatable {
    public var text: String
    public var sourceAppBundleID: String?
    public var sourceAppName: String?
    public var focusedRole: String?
    public var isSecureField: Bool
    public var selectionBeforeGesture: String?
    public var rangeBeforeGesture: String?
    public var rangeAfterGesture: String?
    public var mouseDownPoint: CGPoint
    public var mouseUpPoint: CGPoint
    public var clickCount: Int
    public var modifierFlagsRaw: UInt
    public var timestamp: Date
    public var isManualTrigger: Bool

    public init(
        text: String,
        sourceAppBundleID: String? = nil,
        sourceAppName: String? = nil,
        focusedRole: String? = nil,
        isSecureField: Bool = false,
        selectionBeforeGesture: String? = nil,
        rangeBeforeGesture: String? = nil,
        rangeAfterGesture: String? = nil,
        mouseDownPoint: CGPoint = .zero,
        mouseUpPoint: CGPoint = .zero,
        clickCount: Int = 1,
        modifierFlagsRaw: UInt = 0,
        timestamp: Date = Date(),
        isManualTrigger: Bool = false
    ) {
        self.text = text
        self.sourceAppBundleID = sourceAppBundleID
        self.sourceAppName = sourceAppName
        self.focusedRole = focusedRole
        self.isSecureField = isSecureField
        self.selectionBeforeGesture = selectionBeforeGesture
        self.rangeBeforeGesture = rangeBeforeGesture
        self.rangeAfterGesture = rangeAfterGesture
        self.mouseDownPoint = mouseDownPoint
        self.mouseUpPoint = mouseUpPoint
        self.clickCount = clickCount
        self.modifierFlagsRaw = modifierFlagsRaw
        self.timestamp = timestamp
        self.isManualTrigger = isManualTrigger
    }
}

public enum GuardDecision: Equatable, Sendable {
    case allow(cleanedText: String)
    case reject(reason: String)
}

public enum TranslationEvent: Sendable, Equatable {
    case started
    case delta(String)
    case completed(text: String, elapsedSeconds: Double, fromCache: Bool)
    case failed(message: String, elapsedSeconds: Double)
}
