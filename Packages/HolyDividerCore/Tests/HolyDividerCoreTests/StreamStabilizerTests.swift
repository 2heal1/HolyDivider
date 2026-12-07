import Foundation
import Testing
@testable import HolyDividerCore

@Suite("StreamStabilizer 防堆积切句、Qwen3-ASR 清洗与字幕导出")
struct StreamStabilizerTests {
    @Test("首次非空短句立即触发快翻，紧随的细微增量被节流避免闪烁")
    func throttlesTinyVolatileGrowth() {
        var stabilizer = StreamStabilizer(
            configuration: .init(
                minTranslationInterval: 0.65,
                minCharacterDelta: 6,
                duplicateFinalWindow: 2.0,
                maxContextSegments: 5
            )
        )
        let t0 = Date(timeIntervalSince1970: 1_000)

        let first = stabilizer.ingest(text: "Hello", isFinal: false, now: t0)
        #expect(first.displaySourceText == "Hello")
        #expect(first.action == .translateVolatile("Hello"))

        let second = stabilizer.ingest(text: "Hello my", isFinal: false, now: t0.addingTimeInterval(0.2))
        #expect(second.displaySourceText == "Hello my")
        #expect(second.action == .none)

        let third = stabilizer.ingest(text: "Hello my friends", isFinal: false, now: t0.addingTimeInterval(0.3))
        #expect(third.displaySourceText == "Hello my friends")
        #expect(third.action == .translateVolatile("Hello my friends"))
    }

    @Test("长句堆积时自动剥离已完成前句并仅保留最新尾句，消除滞后堆积")
    func splitsPilingSentencesAndStripsCommittedPrefix() {
        var stabilizer = StreamStabilizer()
        let t0 = Date(timeIntervalSince1970: 1_200)

        _ = stabilizer.ingest(text: "昨日はとても楽しかった。", isFinal: false, now: t0)

        // 当识别流把第二句拼在第一句后面时，应立即归档第一句、只展示第二句
        let split = stabilizer.ingest(
            text: "昨日はとても楽しかった。今日は何をしようか",
            isFinal: false,
            now: t0.addingTimeInterval(0.3)
        )
        #expect(split.displaySourceText == "今日は何をしようか")
        #expect(split.action == .commitPrefixAndTranslateTail(
            committed: "昨日はとても楽しかった。",
            tail: "今日は何をしようか"
        ))

        // 后续增量继续带旧前缀时，自动剥离，绝不重复堆回悬浮窗
        let next = stabilizer.ingest(
            text: "昨日はとても楽しかった。今日は何をしようかな",
            isFinal: false,
            now: t0.addingTimeInterval(0.9)
        )
        #expect(next.displaySourceText == "今日は何をしようかな")
    }

    @Test("超长无标点日语句保底切分时绝不把片假名外来词从中间劈开")
    func neverSplitsInsideKatakanaLoanword() {
        var stabilizer = StreamStabilizer(
            configuration: .init(
                minTranslationInterval: 0.60,
                minCharacterDelta: 6,
                duplicateFinalWindow: 2.0,
                maxContextSegments: 5,
                maxActiveCJKLength: 36,
                maxActiveLatinLength: 96
            )
        )
        let t0 = Date(timeIntervalSince1970: 1_800)
        // 第 23 字符附近恰好落在「プロジェクター」内部，应退回到「プロジェクター」词首切分
        let longText = "フェスの主催者kazuさんから自分のプロジェクターいいねってスターがくれて"
        let decision = stabilizer.ingest(text: longText, isFinal: false, now: t0)
        if case .commitPrefixAndTranslateTail(let committed, let tail) = decision.action {
            #expect(!committed.hasSuffix("プロジ"))
            #expect(tail.hasPrefix("プロジェクター"))
        } else {
            Issue.record("Expected commitPrefixAndTranslateTail")
        }
    }

    @Test("日/韩文采用更灵敏的 3 字符增量阈值")
    func cjkAndHangulUsesCompactThreshold() {
        var stabilizer = StreamStabilizer()
        let t0 = Date(timeIntervalSince1970: 1_500)

        let ja1 = stabilizer.ingest(text: "今日", isFinal: false, now: t0)
        #expect(ja1.action == .translateVolatile("今日"))

        let ja2 = stabilizer.ingest(text: "今日は寒い", isFinal: false, now: t0.addingTimeInterval(0.15))
        #expect(ja2.action == .translateVolatile("今日は寒い"))

        var koStabilizer = StreamStabilizer()
        let ko1 = koStabilizer.ingest(text: "안녕", isFinal: false, now: t0)
        #expect(ko1.action == .translateVolatile("안녕"))

        let ko2 = koStabilizer.ingest(text: "안녕하세요", isFinal: false, now: t0.addingTimeInterval(0.15))
        #expect(ko2.action == .translateVolatile("안녕하세요"))
    }

    @Test("句末定稿后抑制短时间内的重复终态事件，并维护上下文窗口上限")
    func deduplicatesFinalAndMaintainsContextWindow() {
        var stabilizer = StreamStabilizer(
            configuration: .init(
                minTranslationInterval: 0.65,
                minCharacterDelta: 6,
                duplicateFinalWindow: 2.0,
                maxContextSegments: 3
            )
        )
        let t0 = Date(timeIntervalSince1970: 3_000)

        let final1 = stabilizer.ingest(text: "Welcome to the stream!", isFinal: true, now: t0)
        #expect(final1.action == .finalize("Welcome to the stream!"))

        let duplicate = stabilizer.ingest(text: "Welcome to the stream!", isFinal: true, now: t0.addingTimeInterval(1.0))
        #expect(duplicate.action == .none)

        for idx in 1...5 {
            stabilizer.recordFinalizedSegment(
                SubtitleSegment(
                    sourceText: "Line \(idx)",
                    translatedText: "第 \(idx) 句",
                    sourceLocaleIdentifier: "en_US",
                    targetLocaleIdentifier: "zh-Hans"
                )
            )
        }
        #expect(stabilizer.contextHistory.count == 3)
        #expect(stabilizer.contextHistory.first?.sourceText == "Line 3")
        #expect(stabilizer.contextHistory.last?.sourceText == "Line 5")
    }

    @Test("Qwen3-ASR 输出清洗移除元数据前缀与特殊标签")
    func cleansQwenASROutput() {
        #expect(Qwen3ASRSpeechEngine.cleanOutput("language Japanese<asr_text>今日はいい天気ですね") == "今日はいい天気ですね")
        #expect(Qwen3ASRSpeechEngine.cleanOutput("language Korean<asr_text>오늘 방송 시작합니다") == "오늘 방송 시작합니다")
        #expect(Qwen3ASRSpeechEngine.cleanOutput("♪  ") == nil)
    }

    @Test("首尾死静音自动裁切并保留 50ms 气口，纯静音片段直接返回空")
    func trimsLeadingAndTrailingSilence() {
        let silent = Array(repeating: Float(0.0), count: 16_000)
        #expect(Qwen3ASRSpeechEngine.trimSilence(silent).isEmpty)

        // 0.5s 静音 + 0.5s 语音 + 0.5s 静音
        var audio = Array(repeating: Float(0.0), count: 8_000)
        audio.append(contentsOf: Array(repeating: Float(0.25), count: 8_000))
        audio.append(contentsOf: Array(repeating: Float(0.0), count: 8_000))

        let trimmed = Qwen3ASRSpeechEngine.trimSilence(audio)
        // 预期保留 8000 语音 + 前后各 800 样本 (50ms) = 9600，大幅小于原始 24000
        #expect(trimmed.count == 9_600)
    }

    @Test("SenseVoice 富文本控制标签清洗")
    func cleansSenseVoiceRichTags() {
        #expect(SenseVoiceSpeechEngine.cleanOutput("<|ja|><|NEUTRAL|><|Speech|><|withitn|>今日はいい天気ですね。") == "今日はいい天気ですね。")
        #expect(SenseVoiceSpeechEngine.cleanOutput("<|ja|><|BGM|><|woitn|> ♪ ") == nil)
    }

    @Test("双语 SRT 导出时间轴与内容格式正确")
    func formatsBilingualSRT() {
        let base = Date(timeIntervalSince1970: 10_000)
        let segments = [
            SubtitleSegment(
                sourceText: "Good evening everyone",
                translatedText: "大家晚上好",
                timestamp: base,
                sourceLocaleIdentifier: "en_US",
                targetLocaleIdentifier: "zh-Hans"
            ),
            SubtitleSegment(
                sourceText: "Let's dive right in",
                translatedText: "我们直接开始吧",
                timestamp: base.addingTimeInterval(2.5),
                sourceLocaleIdentifier: "en_US",
                targetLocaleIdentifier: "zh-Hans"
            )
        ]

        let srt = SubtitleSessionCoordinator.formatSRT(segments)
        #expect(srt.contains("00:00:00,000 --> 00:00:02,500"))
        #expect(srt.contains("大家晚上好\nGood evening everyone"))
        #expect(srt.contains("00:00:02,500 --> 00:00:05,500"))
        #expect(srt.contains("我们直接开始吧\nLet's dive right in"))
    }
}
