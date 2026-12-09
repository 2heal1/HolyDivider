import Foundation

/// 支持的常用视频/直播语种
public struct SupportedLanguage: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let displayName: String
    public let shortCode: String
    public let speechLocaleIdentifier: String
    public let translationLanguageIdentifier: String

    public init(
        id: String,
        displayName: String,
        shortCode: String,
        speechLocaleIdentifier: String,
        translationLanguageIdentifier: String
    ) {
        self.id = id
        self.displayName = displayName
        self.shortCode = shortCode
        self.speechLocaleIdentifier = speechLocaleIdentifier
        self.translationLanguageIdentifier = translationLanguageIdentifier
    }

    public var speechLocale: Locale {
        Locale(identifier: speechLocaleIdentifier)
    }

    public var translationLanguage: Locale.Language {
        Locale.Language(identifier: translationLanguageIdentifier)
    }

    public static let english = SupportedLanguage(
        id: "en-US",
        displayName: "英语 (English)",
        shortCode: "EN",
        speechLocaleIdentifier: "en_US",
        translationLanguageIdentifier: "en"
    )

    public static let japanese = SupportedLanguage(
        id: "ja-JP",
        displayName: "日语 (日本語)",
        shortCode: "JA",
        speechLocaleIdentifier: "ja_JP",
        translationLanguageIdentifier: "ja"
    )

    public static let korean = SupportedLanguage(
        id: "ko-KR",
        displayName: "韩语 (한국어)",
        shortCode: "KO",
        speechLocaleIdentifier: "ko_KR",
        translationLanguageIdentifier: "ko"
    )

    public static let chineseSimplified = SupportedLanguage(
        id: "zh-Hans",
        displayName: "简体中文",
        shortCode: "中",
        speechLocaleIdentifier: "zh_CN",
        translationLanguageIdentifier: "zh-Hans"
    )

    public static let chineseTraditional = SupportedLanguage(
        id: "zh-Hant",
        displayName: "繁體中文",
        shortCode: "繁",
        speechLocaleIdentifier: "zh_TW",
        translationLanguageIdentifier: "zh-Hant"
    )

    public static let spanish = SupportedLanguage(
        id: "es-ES",
        displayName: "西班牙语 (Español)",
        shortCode: "ES",
        speechLocaleIdentifier: "es_ES",
        translationLanguageIdentifier: "es"
    )

    public static let french = SupportedLanguage(
        id: "fr-FR",
        displayName: "法语 (Français)",
        shortCode: "FR",
        speechLocaleIdentifier: "fr_FR",
        translationLanguageIdentifier: "fr"
    )

    public static let german = SupportedLanguage(
        id: "de-DE",
        displayName: "德语 (Deutsch)",
        shortCode: "DE",
        speechLocaleIdentifier: "de_DE",
        translationLanguageIdentifier: "de"
    )

    public static let allPresets: [SupportedLanguage] = [
        .english,
        .japanese,
        .korean,
        .chineseSimplified,
        .chineseTraditional,
        .spanish,
        .french,
        .german
    ]
}

/// 源语言 -> 目标语言配对
public struct LanguagePair: Hashable, Sendable, Codable {
    public var source: SupportedLanguage
    public var target: SupportedLanguage

    public init(source: SupportedLanguage, target: SupportedLanguage) {
        self.source = source
        self.target = target
    }

    public static let englishToChinese = LanguagePair(source: .english, target: .chineseSimplified)
    public static let japaneseToChinese = LanguagePair(source: .japanese, target: .chineseSimplified)
    public static let koreanToChinese = LanguagePair(source: .korean, target: .chineseSimplified)

    /// 跨平台语种预设：macOS 支持 英/日/韩 → 中；iOS 聚焦高精 英/日 → 中
    #if os(iOS)
    public static let quickPresets: [LanguagePair] = [
        .englishToChinese,
        .japaneseToChinese
    ]
    #else
    public static let quickPresets: [LanguagePair] = [
        .englishToChinese,
        .japaneseToChinese,
        .koreanToChinese
    ]
    #endif

    public var badgeText: String {
        "\(source.shortCode) → \(target.shortCode)"
    }

    /// 按平台与语种自动匹配最优离线语音识别引擎：
    /// - 英语：两端均用 Apple 原生离线（0 下载、毫秒级）
    /// - 日语：macOS 用 Qwen3-ASR 0.6B GPU；iOS 用 Parakeet 0.6B INT8 纯 CPU
    /// - 韩语：macOS 用 Cohere Transcribe 2.0 Nano (8-bit, ~540 MB) Metal GPU（CER 2.67%，极速高精）
    public var optimalASREngine: ASREngineKind {
        switch source.id {
        case SupportedLanguage.japanese.id:
            #if os(iOS)
            return .reazonSpeechCPU
            #else
            return .qwen3ASR
            #endif
        case SupportedLanguage.korean.id:
            #if os(iOS)
            return .appleSpeechAnalyzer
            #else
            return .cohereTranscribe2
            #endif
        default:
            return .appleSpeechAnalyzer
        }
    }

    /// 需要按需下载本地权重的语种（英语免额外下载返回 nil）
    public var requiredQwenVariant: Qwen3ASRModelVariant? {
        switch source.id {
        case SupportedLanguage.japanese.id:
            return .japaneseModel
        case SupportedLanguage.korean.id:
            #if os(iOS)
            return nil
            #else
            return .koreanModel
            #endif
        default:
            return nil
        }
    }
}

/// 单个离线模型包的状态
public enum OfflineModelStatus: Sendable, Equatable {
    case checking
    case installed
    case needsDownload
    case downloading(Double)
    case unsupported

    public var isReady: Bool {
        if case .installed = self { return true }
        return false
    }

    public var statusLabel: String {
        switch self {
        case .checking:
            return "检测中"
        case .installed:
            return "已离线就绪"
        case .needsDownload:
            return "需首次下载"
        case .downloading(let progress):
            return "下载中 \(Int(progress * 100))%"
        case .unsupported:
            return "暂不支持"
        }
    }
}

/// 语音识别与翻译双侧离线包就绪状态
public struct OfflineAssetReadiness: Sendable, Equatable {
    public var speech: OfflineModelStatus
    public var translation: OfflineModelStatus

    public static let initial = OfflineAssetReadiness(
        speech: .checking,
        translation: .checking
    )

    public var isFullyOfflineReady: Bool {
        speech.isReady && translation.isReady
    }

    public init(speech: OfflineModelStatus, translation: OfflineModelStatus) {
        self.speech = speech
        self.translation = translation
    }
}
