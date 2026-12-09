import AVFoundation
import Foundation

/// 语音识别引擎（Apple 离线 / macOS Qwen3-ASR & Cohere 2 Nano GPU / iOS Parakeet INT8 纯 CPU）
public enum ASREngineKind: String, CaseIterable, Identifiable, Sendable, Codable {
    case appleSpeechAnalyzer
    case qwen3ASR
    case cohereTranscribe2
    case senseVoiceCPU
    case reazonSpeechCPU

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleSpeechAnalyzer: return "Apple 离线"
        case .qwen3ASR: return "Qwen3-ASR"
        case .cohereTranscribe2: return "Cohere 2 Nano"
        case .senseVoiceCPU: return "SenseVoice"
        case .reazonSpeechCPU: return "Parakeet"
        }
    }

    public var shortTag: String {
        switch self {
        case .appleSpeechAnalyzer: return "Apple"
        case .qwen3ASR: return "Qwen3"
        case .cohereTranscribe2: return "Cohere2"
        case .senseVoiceCPU: return "SenseVoice"
        case .reazonSpeechCPU: return "Parakeet"
        }
    }
}

/// 按需离线语音包描述（macOS：日语 Qwen3-ASR 0.6B GPU / 韩语 Cohere Transcribe 2.0 Nano GPU；iOS：日语 Parakeet 0.6B INT8 纯 CPU）
public enum Qwen3ASRModelVariant: String, CaseIterable, Identifiable, Sendable, Codable {
    case japaneseModel = "mlx-community/Qwen3-ASR-0.6B-8bit"
    case koreanModel = "mlx-community/cohere-transcribe-2.0-nano-8bit"

    public var id: String { rawValue }

    public var repositoryID: String {
        switch self {
        case .japaneseModel:
            #if os(iOS)
            return ReazonSpeechEngine.repoIDString
            #else
            return rawValue
            #endif
        case .koreanModel:
            return CohereTranscribe2SpeechEngine.repoIDString
        }
    }

    public var displayName: String {
        switch self {
        case .japaneseModel: return "日语语音包"
        case .koreanModel: return "韩语语音包"
        }
    }

    public var sizeHint: String {
        switch self {
        case .japaneseModel:
            #if os(iOS)
            return "~625 MB"
            #else
            return "~650 MB"
            #endif
        case .koreanModel:
            return "~540 MB"
        }
    }

    public var isLargeModel: Bool {
        false
    }
}

/// 模型按需下载源（支持官方与国内镜像）
public enum ModelDownloadEndpoint: String, CaseIterable, Identifiable, Sendable, Codable {
    case huggingFace = "https://huggingface.co"
    case hfMirror = "https://hf-mirror.com"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .huggingFace: return "HuggingFace 官方"
        case .hfMirror: return "HF 国内镜像"
        }
    }
}

/// 翻译引擎类型（Apple 原生毫秒级离线翻译）
public enum MTEngineKind: String, CaseIterable, Identifiable, Sendable, Codable {
    case appleHighFidelity
    case appleLowLatency

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleHighFidelity: return "Apple 离线高精"
        case .appleLowLatency: return "Apple 离线极速"
        }
    }
}

/// 语音识别增量事件
public enum SpeechEngineEvent: Sendable, Equatable {
    case transcription(text: String, isFinal: Bool)
    case speechActivity(isSpeaking: Bool)
}

/// 跨端音频采集器协议
public protocol AudioCaptureProvider: AnyObject, Sendable {
    func availableSources() async throws -> [AudioSourceDescriptor]
    func startCapture(source: AudioSourceDescriptor) async throws -> AsyncThrowingStream<CapturedAudioChunk, Error>
    func stopCapture() async
}

/// 跨端离线语音识别引擎协议
public protocol SpeechTranscriberEngine: AnyObject, Sendable {
    func checkAssetStatus(for locale: Locale) async -> OfflineModelStatus
    func installAsset(
        for locale: Locale,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws
    func startStreaming(
        locale: Locale,
        audioStream: AsyncThrowingStream<CapturedAudioChunk, Error>
    ) async throws -> AsyncThrowingStream<SpeechEngineEvent, Error>
    func stopStreaming() async
}

/// 跨端离线翻译引擎协议
public protocol TranslationEngine: AnyObject, Sendable {
    func checkAvailability(for pair: LanguagePair) async -> OfflineModelStatus
    func translate(
        text: String,
        pair: LanguagePair,
        contextHistory: [SubtitleSegment],
        mode: MTEngineKind
    ) async throws -> String
    func warmUp(pair: LanguagePair, mode: MTEngineKind) async
    func resetCache() async
}

public extension TranslationEngine {
    func warmUp(pair: LanguagePair, mode: MTEngineKind) async {}
}

/// 统一错误模型
public enum HolyDividerError: LocalizedError, Sendable {
    case unsupportedSpeechLocale(String)
    case speechAssetNotInstalled(String)
    case qwenASRModelNotDownloaded(String)
    case voicePackNotDownloaded(String)
    case unsupportedTranslationPair(String)
    case translationPackNotInstalled(String)
    case audioPermissionDenied
    case audioCaptureFailed(String)
    case audioFormatNegotiationFailed

    public var errorDescription: String? {
        switch self {
        case .unsupportedSpeechLocale(let name):
            return "系统暂不支持「\(name)」的离线语音识别。"
        case .speechAssetNotInstalled(let name):
            return "「\(name)」离线语音识别模型尚未下载，请先点击下载离线包。"
        case .qwenASRModelNotDownloaded(let name):
            return "「\(name)」尚未下载，请先点击下载后即可离线听写。"
        case .voicePackNotDownloaded(let name):
            return "「\(name)」尚未下载，请先点击下载后即可离线听写。"
        case .unsupportedTranslationPair(let pair):
            return "系统暂不支持「\(pair)」的离线翻译组合。"
        case .translationPackNotInstalled(let pair):
            return "「\(pair)」离线翻译语言包尚未安装，请先点击下载翻译包。"
        case .audioPermissionDenied:
            return "未获得系统音频录制权限，请在「系统设置 → 隐私与安全性 → 仅系统音频录制」中允许 HolyDivider。"
        case .audioCaptureFailed(let detail):
            return "音频采集失败：\(detail)"
        case .audioFormatNegotiationFailed:
            return "无法协商与离线语音引擎兼容的 PCM 音频格式。"
        }
    }
}
