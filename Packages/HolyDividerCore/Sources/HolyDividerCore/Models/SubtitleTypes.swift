import Foundation

/// 一条已定稿归档的双语字幕记录
public struct SubtitleSegment: Identifiable, Sendable, Equatable, Codable {
    public let id: UUID
    public let sourceText: String
    public let translatedText: String
    public let timestamp: Date
    public let sourceLocaleIdentifier: String
    public let targetLocaleIdentifier: String

    public init(
        id: UUID = UUID(),
        sourceText: String,
        translatedText: String,
        timestamp: Date = Date(),
        sourceLocaleIdentifier: String,
        targetLocaleIdentifier: String
    ) {
        self.id = id
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.timestamp = timestamp
        self.sourceLocaleIdentifier = sourceLocaleIdentifier
        self.targetLocaleIdentifier = targetLocaleIdentifier
    }
}

/// 悬浮窗当前正在流动展示的实时字幕状态
public struct ActiveSubtitleState: Sendable, Equatable {
    public var sourceText: String
    public var translatedText: String
    public var isTranslating: Bool
    public var isSpeechDetected: Bool

    public static let empty = ActiveSubtitleState(
        sourceText: "",
        translatedText: "",
        isTranslating: false,
        isSpeechDetected: false
    )

    public var isEmpty: Bool {
        sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(
        sourceText: String,
        translatedText: String,
        isTranslating: Bool = false,
        isSpeechDetected: Bool = false
    ) {
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.isTranslating = isTranslating
        self.isSpeechDetected = isSpeechDetected
    }
}

/// 悬浮字幕显示模式
public enum SubtitleDisplayMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case bilingual
    case translatedOnly
    case sourceOnly

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bilingual: return "双语"
        case .translatedOnly: return "仅译文"
        case .sourceOnly: return "仅原文"
        }
    }
}

/// 悬浮字幕外观与交互配置
public struct OverlayAppearanceConfig: Sendable, Equatable, Codable {
    public var fontSize: Double
    public var backgroundOpacity: Double
    public var displayMode: SubtitleDisplayMode
    public var maxLinesPerTrack: Int
    public var isClickThroughLocked: Bool
    public var isOverlayVisible: Bool

    public static let `default` = OverlayAppearanceConfig(
        fontSize: 21,
        backgroundOpacity: 0.72,
        displayMode: .bilingual,
        maxLinesPerTrack: 2,
        isClickThroughLocked: false,
        isOverlayVisible: true
    )

    public init(
        fontSize: Double,
        backgroundOpacity: Double,
        displayMode: SubtitleDisplayMode,
        maxLinesPerTrack: Int,
        isClickThroughLocked: Bool,
        isOverlayVisible: Bool
    ) {
        self.fontSize = fontSize
        self.backgroundOpacity = backgroundOpacity
        self.displayMode = displayMode
        self.maxLinesPerTrack = maxLinesPerTrack
        self.isClickThroughLocked = isClickThroughLocked
        self.isOverlayVisible = isOverlayVisible
    }
}

/// 会话运行阶段
public enum SessionPhase: Sendable, Equatable {
    case idle
    case preparingModels(progress: Double?, message: String)
    case listening
    case error(String)

    public var isActive: Bool {
        switch self {
        case .preparingModels, .listening:
            return true
        case .idle, .error:
            return false
        }
    }
}
