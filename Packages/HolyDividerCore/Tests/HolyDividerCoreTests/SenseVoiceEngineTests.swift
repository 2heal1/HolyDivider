import Foundation
import Testing
@testable import HolyDividerCore

@Suite("SenseVoiceEngine 调度与文本清洗测试")
struct SenseVoiceEngineTests {
    @Test("CJK 文本清洗：清除 SentencePiece 子词空格并保留英文词间空格")
    func cleanOutputCompactsJapaneseSpaces() {
        let raw = "<|ja|><|NEUTRAL|><|Speech|><|withitn|>で、ちょっと なんかそう いう 責任 感 も 持っ てる ちょっといろんな不安が 。"
        let cleaned = SenseVoiceSpeechEngine.cleanOutput(raw, languageCode: "ja")
        #expect(cleaned == "で、ちょっとなんかそういう責任感も持ってるちょっといろんな不安が。")

        let mixed = "Apple Watch を 買う つもり です。"
        let cleanedMixed = SenseVoiceSpeechEngine.cleanOutput(mixed, languageCode: "ja")
        #expect(cleanedMixed == "Apple Watchを買うつもりです。")
    }

    @Test("优先级队列：final 任务严格保序绝不被 preview 覆盖")
    func decodeJobQueueNeverDropsFinal() async {
        let queue = SenseVoiceSpeechEngine.DecodeJobQueue()
        await queue.enqueue(.init(samples: [0.1], isFinal: false))
        await queue.enqueue(.init(samples: [0.2], isFinal: true))
        await queue.enqueue(.init(samples: [0.3], isFinal: false))
        await queue.enqueue(.init(samples: [0.4], isFinal: true))
        await queue.enqueue(.init(samples: [0.5], isFinal: false))
        await queue.enqueue(.init(samples: [0.6], isFinal: false))
        await queue.finish()

        let first = await queue.next()
        let second = await queue.next()
        let third = await queue.next()

        #expect(first?.isFinal == true && first?.samples == [0.2])
        #expect(second?.isFinal == true && second?.samples == [0.4])
        #expect(third == nil)
    }

    @Test("优先级队列：无 final 时仅保留最新 preview")
    func decodeJobQueueKeepsLatestPreview() async {
        let queue = SenseVoiceSpeechEngine.DecodeJobQueue()
        await queue.enqueue(.init(samples: [0.1], isFinal: false))
        await queue.enqueue(.init(samples: [0.2], isFinal: false))
        let item = await queue.next()
        #expect(item?.isFinal == false && item?.samples == [0.2])
    }

    @Test("波谷切分：在末尾 1 秒内准确定位最低能量换气点")
    func minimumEnergySplitFindsQuietValley() {
        var samples = [Float](repeating: 0.25, count: 48_000)
        // 在 [40_000, 41_200) 构造一段 75ms 静音换气波谷
        for i in 40_000..<41_200 {
            samples[i] = 0.001
        }
        let split = SenseVoiceSpeechEngine.findMinimumEnergySplitIndex(
            in: samples,
            searchTrailingSamples: 16_000,
            minKeepTrailingSamples: 1_280,
            windowSize: 640,
            stepSize: 320
        )
        #expect(split >= 40_000 && split <= 41_200)
    }

    @Test("上下文联动翻译：锚点引号包裹与精准提取")
    func contextualTranslationAnchorExtraction() {
        let wrapped = AppleTranslationEngine.wrapWithContext(
            prefix: "中国は結構学歴が求められてて",
            current: "でもやっぱり自分の実力を証明したいなって",
            sourceLanguage: .japanese
        )
        #expect(wrapped == "中国は結構学歴が求められてて。「でもやっぱり自分の実力を証明したいなって」")

        let extracted = AppleTranslationEngine.extractQuotedTranslation(
            from: "中国要求很高的学历。“ 但是还是想证明自己的实力”"
        )
        #expect(extracted == "但是还是想证明自己的实力")
    }
}
