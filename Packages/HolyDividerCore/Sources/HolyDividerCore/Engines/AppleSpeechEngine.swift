import AVFoundation
import CoreMedia
import Foundation
import Speech

/// 基于 macOS 26 / iOS 26 原生 SpeechAnalyzer + SpeechTranscriber + SpeechDetector 的纯离线流式识别引擎
/// - 针对连续视频/直播场景增加 VAD 停顿主动定稿，避免几十秒长段不切句导致滞后堆积
public actor AppleSpeechEngine: SpeechTranscriberEngine {
    private var activeAnalyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var feedTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var vadTask: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?
    private var latestResultEndTime: CMTime = .zero
    private var silenceFinalizeTask: Task<Void, Never>?
    private var fedSamplesCount: Int64 = 0
    private var targetSampleRate: Double = 16_000
    private var lastFinalizedAudioSeconds: Double = 0
    private var rollingSpeechRMS: Float = 0.08

    public init() {}

    public func checkAssetStatus(for locale: Locale) async -> OfflineModelStatus {
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return .unsupported
        }

        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            preset: .progressiveTranscription
        )
        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            return .installed
        case .supported:
            return .needsDownload
        case .downloading:
            return .downloading(0.5)
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    public func installAsset(
        for locale: Locale,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw HolyDividerError.unsupportedSpeechLocale(locale.identifier)
        }

        _ = try? await AssetInventory.reserve(locale: supportedLocale)
        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            preset: .progressiveTranscription
        )

        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            let progressWatcher = Task {
                while !Task.isCancelled {
                    onProgress(request.progress.fractionCompleted)
                    if request.progress.isFinished { break }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            defer { progressWatcher.cancel() }
            try await request.downloadAndInstall()
            onProgress(1.0)
        } else {
            onProgress(1.0)
        }
    }

    public func startStreaming(
        locale: Locale,
        audioStream: AsyncThrowingStream<CapturedAudioChunk, Error>
    ) async throws -> AsyncThrowingStream<SpeechEngineEvent, Error> {
        await stopStreaming()

        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw HolyDividerError.unsupportedSpeechLocale(locale.identifier)
        }

        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        let detector = SpeechDetector(
            detectionOptions: .init(sensitivityLevel: .medium),
            reportResults: true
        )
        let modules: [any SpeechModule] = [transcriber, detector]

        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        if assetStatus == .unsupported {
            throw HolyDividerError.unsupportedSpeechLocale(locale.identifier)
        }
        if assetStatus != .installed {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            } else {
                throw HolyDividerError.speechAssetNotInstalled(locale.identifier)
            }
        }

        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw HolyDividerError.audioFormatNegotiationFailed
        }

        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: .init(priority: .userInitiated, modelRetention: .lingering)
        )
        try await analyzer.prepareToAnalyze(in: targetFormat)
        DiagnosticLogger.shared.log(
            "APPLE_ASR_START locale=\(supportedLocale.identifier) sr=\(targetFormat.sampleRate) ch=\(targetFormat.channelCount)"
        )

        let (analyzerInputStream, inputCont) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        self.activeAnalyzer = analyzer
        self.inputContinuation = inputCont
        self.latestResultEndTime = .zero
        self.fedSamplesCount = 0
        self.targetSampleRate = max(1, targetFormat.sampleRate)
        self.lastFinalizedAudioSeconds = 0
        self.rollingSpeechRMS = 0.08

        let (eventStream, eventCont) = AsyncThrowingStream<SpeechEngineEvent, Error>.makeStream()

        // 1. 消费音频流并实时重采样送入 SpeechAnalyzer；在连续 BGM 场景下按 3.6s-5.0s 窗口主动触发 finalize，彻底杜绝 11 秒批处理滞后
        feedTask = Task { [weak self] in
            do {
                for try await chunk in audioStream {
                    if Task.isCancelled { break }
                    guard let self else { break }
                    if let (input, frameCount) = await self.convertToAnalyzerInput(chunk, targetFormat: targetFormat) {
                        inputCont.yield(input)
                        await self.advanceFedAudioAndAutoFinalizeIfNeeded(
                            frameCount: frameCount,
                            rmsLevel: chunk.rmsLevel
                        )
                    }
                }
                inputCont.finish()
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                inputCont.finish()
                eventCont.finish(throwing: error)
            }
        }

        // 2. 启动离线分析器
        try await analyzer.start(inputSequence: analyzerInputStream)

        // 3. 消费 VAD 语音活动检测结果：短暂停顿时主动触发 finalize 切句，防止堆积
        vadTask = Task { [weak self] in
            do {
                for try await vadResult in detector.results {
                    if Task.isCancelled { break }
                    eventCont.yield(.speechActivity(isSpeaking: vadResult.speechDetected))
                    await self?.handleVADUpdate(
                        isSpeaking: vadResult.speechDetected,
                        endTime: vadResult.range.end
                    )
                }
            } catch {
                // VAD 停止时不中断主识别流
            }
        }

        // 4. 消费流式字幕转写结果
        resultsTask = Task { [weak self] in
            var lastVolatileLogTime = Date.distantPast
            do {
                for try await result in transcriber.results {
                    if Task.isCancelled { break }
                    await self?.recordResultEndTime(result.range.end, isFinal: result.isFinal)
                    let plainText = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !plainText.isEmpty {
                        if result.isFinal {
                            DiagnosticLogger.shared.log("APPLE_ASR final=true text=\"\(plainText)\"")
                        } else if Date().timeIntervalSince(lastVolatileLogTime) >= 1.2 {
                            lastVolatileLogTime = Date()
                            DiagnosticLogger.shared.log("APPLE_ASR final=false text=\"\(plainText)\"")
                        }
                        eventCont.yield(.transcription(text: plainText, isFinal: result.isFinal))
                    }
                }
                eventCont.finish()
            } catch is CancellationError {
                eventCont.finish()
            } catch {
                DiagnosticLogger.shared.log("APPLE_ASR_ERR \(error.localizedDescription)")
                eventCont.finish(throwing: error)
            }
        }

        eventCont.onTermination = { [weak self] _ in
            Task {
                await self?.stopStreaming()
            }
        }

        return eventStream
    }

    public func stopStreaming() async {
        silenceFinalizeTask?.cancel()
        silenceFinalizeTask = nil
        feedTask?.cancel()
        resultsTask?.cancel()
        vadTask?.cancel()
        feedTask = nil
        resultsTask = nil
        vadTask = nil

        inputContinuation?.finish()
        inputContinuation = nil

        if let analyzer = activeAnalyzer {
            await analyzer.cancelAndFinishNow()
            activeAnalyzer = nil
        }

        converter = nil
        converterSourceFormat = nil
        latestResultEndTime = .zero
        fedSamplesCount = 0
        lastFinalizedAudioSeconds = 0
    }

    private func recordResultEndTime(_ time: CMTime, isFinal: Bool) {
        if time.isNumeric && time > latestResultEndTime {
            latestResultEndTime = time
        }
        if isFinal && time.isNumeric {
            let secs = CMTimeGetSeconds(time)
            if secs > lastFinalizedAudioSeconds {
                lastFinalizedAudioSeconds = secs
            }
        }
    }

    private func advanceFedAudioAndAutoFinalizeIfNeeded(frameCount: Int64, rmsLevel: Float) async {
        fedSamplesCount += frameCount
        if rmsLevel >= 0.008 {
            rollingSpeechRMS = rollingSpeechRMS * 0.92 + rmsLevel * 0.08
        }
        let fedSeconds = Double(fedSamplesCount) / targetSampleRate
        let elapsedSinceFinalize = fedSeconds - lastFinalizedAudioSeconds

        // 综艺/视频持续 BGM 导致 SpeechDetector 不触发静音时，在 3.6s 后的换气波谷或 5.0s 上限主动 finalize
        let isValleyDip = rmsLevel < max(0.010, rollingSpeechRMS * 0.45)
        let shouldAutoFinalize = (elapsedSinceFinalize >= 3.6 && isValleyDip) || elapsedSinceFinalize >= 5.0
        guard shouldAutoFinalize else { return }

        lastFinalizedAudioSeconds = fedSeconds
        let cutTime = CMTime(value: fedSamplesCount, timescale: Int32(targetSampleRate))
        await finalizeAnalyzer(through: cutTime)
    }

    private func handleVADUpdate(isSpeaking: Bool, endTime: CMTime) {
        if isSpeaking {
            silenceFinalizeTask?.cancel()
            silenceFinalizeTask = nil
        } else {
            let cutTime = endTime.isNumeric ? endTime : latestResultEndTime
            guard cutTime.isNumeric, CMTimeGetSeconds(cutTime) > 0 else { return }
            silenceFinalizeTask?.cancel()
            silenceFinalizeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                if Task.isCancelled { return }
                await self?.finalizeAnalyzer(through: cutTime)
            }
        }
    }

    private func finalizeAnalyzer(through time: CMTime) async {
        guard let analyzer = activeAnalyzer else { return }
        let secs = CMTimeGetSeconds(time)
        if secs.isFinite && secs > lastFinalizedAudioSeconds {
            lastFinalizedAudioSeconds = secs
        }
        try? await analyzer.finalize(through: time)
    }

    // MARK: - 音频格式自适应重采样

    private func convertToAnalyzerInput(
        _ chunk: CapturedAudioChunk,
        targetFormat: AVAudioFormat
    ) -> (AnalyzerInput, Int64)? {
        let sourceFormat = chunk.buffer.format
        if sourceFormat == targetFormat {
            return (AnalyzerInput(buffer: chunk.buffer), Int64(chunk.buffer.frameLength))
        }

        if converter == nil || converterSourceFormat != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
            converterSourceFormat = sourceFormat
        }
        guard let converter else { return nil }

        let sampleRateRatio = targetFormat.sampleRate / sourceFormat.sampleRate
        let estimatedFrameCapacity = AVAudioFrameCount(
            ceil(Double(chunk.buffer.frameLength) * sampleRateRatio)
        ) + 64
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: max(estimatedFrameCapacity, 256)
        ) else {
            return nil
        }

        var error: NSError?
        final class InputBox: @unchecked Sendable {
            var didProvide = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(chunk.buffer)

        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if box.didProvide {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.didProvide = true
            outStatus.pointee = .haveData
            return box.buffer
        }

        guard status != .error, error == nil, outputBuffer.frameLength > 0 else {
            return nil
        }
        return (AnalyzerInput(buffer: outputBuffer), Int64(outputBuffer.frameLength))
    }
}
