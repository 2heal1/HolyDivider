import Foundation
@preconcurrency import Translation

/// 基于 Apple 原生 TranslationSession 的毫秒级纯离线翻译引擎
public actor AppleTranslationEngine: TranslationEngine {
    private struct SessionKey: Hashable {
        let sourceId: String
        let targetId: String
        let mode: MTEngineKind
    }

    private var cachedSessions: [SessionKey: TranslationSession] = [:]
    private let availability = LanguageAvailability()

    public init() {}

    public func checkAvailability(for pair: LanguagePair) async -> OfflineModelStatus {
        let status = await availability.status(
            from: pair.source.translationLanguage,
            to: pair.target.translationLanguage
        )
        switch status {
        case .installed:
            return .installed
        case .supported:
            return .needsDownload
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    public func translate(
        text: String,
        pair: LanguagePair,
        contextHistory: [SubtitleSegment],
        mode: MTEngineKind
    ) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if pair.source.translationLanguageIdentifier == pair.target.translationLanguageIdentifier {
            return trimmed
        }

        let key = SessionKey(
            sourceId: pair.source.translationLanguageIdentifier,
            targetId: pair.target.translationLanguageIdentifier,
            mode: mode
        )
        let session = try await sessionFor(pair: pair, mode: mode, key: key)
        do {
            // 定稿高精模式：携带前 1 句近期原文作为同段上下文（利用引号锚点提取当前句译文），
            // 让离线 NMT 在翻译代词/省略主语/承接从句时能联动前文关键词与语境
            if mode == .appleHighFidelity,
               let contextPrefix = Self.recentContextPrefix(from: contextHistory, for: pair) {
                let wrapped = Self.wrapWithContext(prefix: contextPrefix, current: trimmed, sourceLanguage: pair.source)
                let response = try await session.translate(wrapped)
                if let extracted = Self.extractQuotedTranslation(from: response.targetText), !extracted.isEmpty {
                    return extracted
                }
            }

            let response = try await session.translate(trimmed)
            return response.targetText
        } catch TranslationError.notInstalled {
            cachedSessions.removeValue(forKey: key)
            throw HolyDividerError.translationPackNotInstalled(pair.badgeText)
        } catch TranslationError.unsupportedLanguagePairing {
            throw HolyDividerError.unsupportedTranslationPair(pair.badgeText)
        } catch {
            throw error
        }
    }

    /// 后台预热 translationd XPC 与离线 NMT 会话（低延迟预览 + 所选档位），避免首句翻译冷启动卡顿
    public func warmUp(pair: LanguagePair, mode: MTEngineKind) async {
        guard pair.source.translationLanguageIdentifier != pair.target.translationLanguageIdentifier else {
            return
        }
        let sampleText: String
        switch pair.source.id {
        case SupportedLanguage.korean.id: sampleText = "안녕"
        case SupportedLanguage.japanese.id: sampleText = "こんにちは"
        case SupportedLanguage.chineseSimplified.id, SupportedLanguage.chineseTraditional.id: sampleText = "你好"
        default: sampleText = "Hello"
        }

        let modesToWarm: [MTEngineKind] = (mode == .appleLowLatency)
            ? [.appleLowLatency]
            : [.appleLowLatency, mode]

        for m in modesToWarm {
            let key = SessionKey(
                sourceId: pair.source.translationLanguageIdentifier,
                targetId: pair.target.translationLanguageIdentifier,
                mode: m
            )
            if let session = try? await sessionFor(pair: pair, mode: m, key: key) {
                _ = try? await session.translate(sampleText)
            }
        }
    }

    public func resetCache() async {
        for session in cachedSessions.values {
            session.cancel()
        }
        cachedSessions.removeAll()
    }

    private func sessionFor(
        pair: LanguagePair,
        mode: MTEngineKind,
        key: SessionKey
    ) async throws -> TranslationSession {
        if let existing = cachedSessions[key] {
            return existing
        }

        let status = await availability.status(
            from: pair.source.translationLanguage,
            to: pair.target.translationLanguage
        )
        switch status {
        case .unsupported:
            throw HolyDividerError.unsupportedTranslationPair(pair.badgeText)
        case .supported:
            throw HolyDividerError.translationPackNotInstalled(pair.badgeText)
        case .installed:
            break
        @unknown default:
            throw HolyDividerError.unsupportedTranslationPair(pair.badgeText)
        }

        let session: TranslationSession
        if #available(macOS 26.4, iOS 26.4, *) {
            let strategy: TranslationSession.Strategy = (mode == .appleHighFidelity)
                ? .highFidelity
                : .lowLatency
            session = TranslationSession(
                installedSource: pair.source.translationLanguage,
                target: pair.target.translationLanguage,
                preferredStrategy: strategy
            )
        } else {
            session = TranslationSession(
                installedSource: pair.source.translationLanguage,
                target: pair.target.translationLanguage
            )
        }

        cachedSessions[key] = session
        return session
    }

    // MARK: - 上下文关键词联动辅助（纯离线同段锚点）

    nonisolated static func recentContextPrefix(
        from history: [SubtitleSegment],
        for pair: LanguagePair,
        now: Date = Date()
    ) -> String? {
        guard let last = history.last else { return nil }
        guard last.sourceLocaleIdentifier == pair.source.speechLocaleIdentifier else { return nil }
        guard now.timeIntervalSince(last.timestamp) <= 18.0 else { return nil }
        let cleaned = last.sourceText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
            .replacingOccurrences(of: "\"", with: "")
        guard cleaned.count >= 4 else { return nil }
        return cleaned.count > 90 ? String(cleaned.suffix(90)) : cleaned
    }

    nonisolated static func wrapWithContext(
        prefix: String,
        current: String,
        sourceLanguage: SupportedLanguage
    ) -> String {
        let safeCurrent = current
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
            .replacingOccurrences(of: "\"", with: "")
        if sourceLanguage.id == SupportedLanguage.japanese.id
            || sourceLanguage.id == SupportedLanguage.chineseSimplified.id
            || sourceLanguage.id == SupportedLanguage.chineseTraditional.id {
            let endPunct = prefix.hasSuffix("。") || prefix.hasSuffix("？") || prefix.hasSuffix("！") ? "" : "。"
            return "\(prefix)\(endPunct)「\(safeCurrent)」"
        } else {
            let endPunct = prefix.hasSuffix(".") || prefix.hasSuffix("?") || prefix.hasSuffix("!") ? "" : "."
            return "\(prefix)\(endPunct) \"\(safeCurrent)\""
        }
    }

    nonisolated static func extractQuotedTranslation(from translated: String) -> String? {
        let pairs: [(Character, Character)] = [
            ("“", "”"),
            ("「", "」"),
            ("『", "』"),
            ("\"", "\"")
        ]
        for (open, close) in pairs {
            guard let closeIdx = translated.lastIndex(of: close),
                  let openIdx = translated[..<closeIdx].lastIndex(of: open) else {
                continue
            }
            let innerStart = translated.index(after: openIdx)
            guard innerStart < closeIdx else { continue }
            let extracted = String(translated[innerStart..<closeIdx])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !extracted.isEmpty {
                return extracted
            }
        }
        return nil
    }
}
