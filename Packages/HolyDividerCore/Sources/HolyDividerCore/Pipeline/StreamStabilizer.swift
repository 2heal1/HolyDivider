import Foundation

/// 流式防抖状态机的单步决策输出
public enum StabilizerAction: Sendable, Equatable {
    case none
    case translateVolatile(String)
    /// 识别流堆积出完整前句时：立即归档已完成前句，并只对最新尾句做实时翻译，彻底消除字幕堆积与滞后
    case commitPrefixAndTranslateTail(committed: String, tail: String)
    case finalize(String)
}

public struct StabilizerDecision: Sendable, Equatable {
    public let displaySourceText: String
    public let action: StabilizerAction

    public init(displaySourceText: String, action: StabilizerAction) {
        self.displaySourceText = displaySourceText
        self.action = action
    }
}

/// 面向视频/直播场景的双行流式字幕防抖与自动切句状态机
/// - 自动剥离 ASR 累积流中已经归档的前句前缀，防止悬浮窗被旧句子占满而把最新口语截断
/// - 原文行即时更新，译文行按 CJK/拉丁自适应步长节流刷新
public struct StreamStabilizer: Sendable {
    public struct Configuration: Sendable, Equatable {
        public let minTranslationInterval: TimeInterval
        public let minCharacterDelta: Int
        public let duplicateFinalWindow: TimeInterval
        public let maxContextSegments: Int
        public let maxActiveCJKLength: Int
        public let maxActiveLatinLength: Int

        public static let liveVideoDefault = Configuration(
            minTranslationInterval: 0.60,
            minCharacterDelta: 6,
            duplicateFinalWindow: 2.0,
            maxContextSegments: 5,
            maxActiveCJKLength: 62,
            maxActiveLatinLength: 110
        )

        public init(
            minTranslationInterval: TimeInterval,
            minCharacterDelta: Int,
            duplicateFinalWindow: TimeInterval,
            maxContextSegments: Int,
            maxActiveCJKLength: Int = 38,
            maxActiveLatinLength: Int = 96
        ) {
            self.minTranslationInterval = minTranslationInterval
            self.minCharacterDelta = minCharacterDelta
            self.duplicateFinalWindow = duplicateFinalWindow
            self.maxContextSegments = maxContextSegments
            self.maxActiveCJKLength = maxActiveCJKLength
            self.maxActiveLatinLength = maxActiveLatinLength
        }
    }

    private let config: Configuration
    private var committedPrefixInCurrentUtterance: String = ""
    private var lastVolatileSource: String = ""
    private var lastTranslatedVolatileSource: String = ""
    private var lastTranslationTriggerDate: Date?
    private var lastFinalizedSource: String = ""
    private var lastFinalizedDate: Date?
    private var recentSegments: [SubtitleSegment] = []

    private static let sentenceEnders: Set<Character> = [
        ".", "?", "!", "。", "？", "！"
    ]

    private static let clausePunctuation: Set<Character> = [
        ".", "?", "!", ",", ";", ":",
        "。", "？", "！", "，", "、", "；"
    ]

    public init(configuration: Configuration = .liveVideoDefault) {
        self.config = configuration
    }

    public var contextHistory: [SubtitleSegment] {
        recentSegments
    }

    public mutating func ingest(
        text rawText: String,
        isFinal: Bool,
        now: Date = Date()
    ) -> StabilizerDecision {
        let normalized = Self.normalize(rawText)
        guard !normalized.isEmpty else {
            return StabilizerDecision(displaySourceText: lastVolatileSource, action: .none)
        }

        // 剥离本轮连续语流中已经提前归档过的前缀，只处理最新活跃尾段
        let activeRemainder = stripCommittedPrefix(from: normalized)

        if isFinal {
            committedPrefixInCurrentUtterance = ""
            guard !activeRemainder.isEmpty else {
                resetVolatile()
                return StabilizerDecision(displaySourceText: "", action: .none)
            }

            if activeRemainder == lastFinalizedSource,
               let lastDate = lastFinalizedDate,
               now.timeIntervalSince(lastDate) <= config.duplicateFinalWindow {
                resetVolatile()
                return StabilizerDecision(displaySourceText: "", action: .none)
            }

            lastFinalizedSource = activeRemainder
            lastFinalizedDate = now
            resetVolatile()
            return StabilizerDecision(displaySourceText: activeRemainder, action: .finalize(activeRemainder))
        }

        guard !activeRemainder.isEmpty else {
            return StabilizerDecision(displaySourceText: lastVolatileSource, action: .none)
        }

        // 若未定稿长句内部已经包含完整句尾标点（或超长无标点连续口语），立即切出前句归档、只展示最新尾句
        if let (completedChunk, freshTail) = splitCompletedPrefixIfNeeded(activeRemainder) {
            committedPrefixInCurrentUtterance = appendCommittedPrefix(completedChunk)
            lastFinalizedSource = completedChunk
            lastFinalizedDate = now
            lastVolatileSource = freshTail
            lastTranslatedVolatileSource = freshTail
            lastTranslationTriggerDate = now
            return StabilizerDecision(
                displaySourceText: freshTail,
                action: .commitPrefixAndTranslateTail(committed: completedChunk, tail: freshTail)
            )
        }

        lastVolatileSource = activeRemainder

        if activeRemainder == lastTranslatedVolatileSource {
            return StabilizerDecision(displaySourceText: activeRemainder, action: .none)
        }

        let shouldTrigger: Bool
        if lastTranslatedVolatileSource.isEmpty {
            shouldTrigger = activeRemainder.count >= 2
        } else {
            let elapsed = lastTranslationTriggerDate.map { now.timeIntervalSince($0) } ?? .infinity
            let charDelta = abs(activeRemainder.count - lastTranslatedVolatileSource.count)
            let endsWithPunctuation = activeRemainder.last.map { Self.clausePunctuation.contains($0) } ?? false
            let isCompactScript = Self.containsCJKOrHangul(activeRemainder)
            let effectiveCharDelta = isCompactScript ? min(config.minCharacterDelta, 3) : config.minCharacterDelta
            let effectiveInterval = isCompactScript ? min(config.minTranslationInterval, 0.48) : config.minTranslationInterval

            shouldTrigger = endsWithPunctuation
                || charDelta >= effectiveCharDelta
                || elapsed >= effectiveInterval
        }

        if shouldTrigger {
            lastTranslatedVolatileSource = activeRemainder
            lastTranslationTriggerDate = now
            return StabilizerDecision(
                displaySourceText: activeRemainder,
                action: .translateVolatile(activeRemainder)
            )
        }

        return StabilizerDecision(displaySourceText: activeRemainder, action: .none)
    }

    public mutating func recordFinalizedSegment(_ segment: SubtitleSegment) {
        recentSegments.append(segment)
        if recentSegments.count > config.maxContextSegments {
            recentSegments.removeFirst(recentSegments.count - config.maxContextSegments)
        }
    }

    public mutating func resetAll() {
        committedPrefixInCurrentUtterance = ""
        resetVolatile()
        lastFinalizedSource = ""
        lastFinalizedDate = nil
        recentSegments.removeAll()
    }

    private mutating func resetVolatile() {
        lastVolatileSource = ""
        lastTranslatedVolatileSource = ""
        lastTranslationTriggerDate = nil
    }

    // MARK: - 防堆积自动切句辅助

    private mutating func stripCommittedPrefix(from text: String) -> String {
        guard !committedPrefixInCurrentUtterance.isEmpty else { return text }
        if text.hasPrefix(committedPrefixInCurrentUtterance) {
            return String(text.dropFirst(committedPrefixInCurrentUtterance.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // ASR 偶尔微调前几个字符：用已提交前缀的尾部锚点匹配，避免整段回弹
        let anchorLength = min(10, committedPrefixInCurrentUtterance.count)
        let anchor = String(committedPrefixInCurrentUtterance.suffix(anchorLength))
        if anchorLength >= 4, let range = text.range(of: anchor) {
            return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // 识别流已开启全新句子，清空旧前缀
        committedPrefixInCurrentUtterance = ""
        return text
    }

    private func appendCommittedPrefix(_ chunk: String) -> String {
        if committedPrefixInCurrentUtterance.isEmpty {
            return chunk
        }
        let separator = Self.containsCJKOrHangul(chunk) ? "" : " "
        return committedPrefixInCurrentUtterance + separator + chunk
    }

    private func splitCompletedPrefixIfNeeded(_ text: String) -> (completed: String, tail: String)? {
        // 1. 优先按句尾标点切分（例如「第一句。第二句正在说…」）
        if let lastBoundary = text.lastIndex(where: { Self.sentenceEnders.contains($0) }) {
            let afterBoundary = text.index(after: lastBoundary)
            if afterBoundary < text.endIndex {
                let prefix = String(text[...lastBoundary]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = String(text[afterBoundary...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if prefix.count >= 2 && tail.count >= 2 {
                    return (prefix, tail)
                }
            }
        }

        // 2. 无标点超长连续语流保底切分：避免两行悬浮窗被旧词占满
        let isCompact = Self.containsCJKOrHangul(text)
        let maxLen = isCompact ? config.maxActiveCJKLength : config.maxActiveLatinLength
        guard text.count > maxLen else { return nil }

        let splitOffset = isCompact ? Int(Double(maxLen) * 0.65) : Int(Double(maxLen) * 0.68)
        let rawIndex = text.index(text.startIndex, offsetBy: min(splitOffset, text.count - 1))

        // 优先在逗号/空格处自然落刀；若为日/中文且落点恰好在片假名外来词或英文单词内部，退回到该词词首避免劈开（如 プロジ|ェクター）
        var cutIndex = rawIndex
        if let commaIdx = text[..<rawIndex].lastIndex(where: { Self.clausePunctuation.contains($0) }),
           text.distance(from: text.startIndex, to: commaIdx) >= maxLen / 3 {
            cutIndex = text.index(after: commaIdx)
        } else if !isCompact,
                  let spaceIdx = text[..<rawIndex].lastIndex(of: " "),
                  text.distance(from: text.startIndex, to: spaceIdx) >= maxLen / 3 {
            cutIndex = spaceIdx
        } else if isCompact {
            cutIndex = Self.adjustCutIndexAvoidingAtomicWordSplit(in: text, proposed: rawIndex, minOffset: maxLen / 3)
        }

        let prefix = String(text[..<cutIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = String(text[cutIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !tail.isEmpty else { return nil }
        return (prefix, tail)
    }

    private static func isAtomicKatakanaOrASCII(_ ch: Character) -> Bool {
        for s in ch.unicodeScalars {
            let v = s.value
            let isKatakana = (v >= 0x30A0 && v <= 0x30FF) || v == 0x31F0
            let isASCIIWord = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D || v == 0x2212 || v == 0x5F
            if isKatakana || isASCIIWord {
                return true
            }
        }
        return false
    }

    private static func adjustCutIndexAvoidingAtomicWordSplit(
        in text: String,
        proposed: String.Index,
        minOffset: Int
    ) -> String.Index {
        guard proposed > text.startIndex, proposed < text.endIndex else { return proposed }
        let prevIdx = text.index(before: proposed)
        guard isAtomicKatakanaOrASCII(text[prevIdx]) && isAtomicKatakanaOrASCII(text[proposed]) else {
            return proposed
        }
        // 先尝试回退到该片假名/英文词的词首
        var back = prevIdx
        while back > text.startIndex {
            let beforeBack = text.index(before: back)
            if !isAtomicKatakanaOrASCII(text[beforeBack]) {
                break
            }
            back = beforeBack
        }
        if text.distance(from: text.startIndex, to: back) >= minOffset {
            return back
        }
        // 若词首太靠前，则顺延到该词词尾
        var forward = proposed
        while forward < text.endIndex && isAtomicKatakanaOrASCII(text[forward]) {
            forward = text.index(after: forward)
        }
        return forward < text.endIndex ? forward : proposed
    }

    public static func containsCJKOrHangul(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, // Hiragana & Katakana
                 0x3400...0x4DBF, // CJK Extension A
                 0x4E00...0x9FFF, // CJK Unified Ideographs
                 0xAC00...0xD7AF, // Hangul Syllables
                 0x1100...0x11FF, // Hangul Jamo
                 0x3130...0x318F: // Hangul Compatibility Jamo
                return true
            default:
                continue
            }
        }
        return false
    }

    public static func normalize(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\n", with: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
