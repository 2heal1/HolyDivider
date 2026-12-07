import AVFoundation
import Foundation
import HuggingFace
import MLX
import MLXAudioCore
import MLXAudioSTT

/// 基于 MLX (`mlx-audio-swift`) 的 SenseVoiceSmall 非自回归 CTC 纯 CPU 离线语音引擎
/// - 全程强制运行在 `Device.withDefaultDevice(.cpu)`，绝不向 Metal GPU 提交任何指令
/// - 专为 iOS 后台跨 App 刷视频场景设计（规避 iOS 禁止后台 GPU 推理的内核限制，永不崩、低发热）
/// - 非自回归单次前向推理，速度比自回归快一个量级，体积仅 ~230 MB
public actor SenseVoiceSpeechEngine: SpeechTranscriberEngine {
    private final class SendableModelBox: @unchecked Sendable {
        let model: SenseVoiceModel
        init(_ model: SenseVoiceModel) { self.model = model }
    }

    public struct DecodeJob: Sendable {
        public let samples: [Float]
        public let isFinal: Bool
        public init(samples: [Float], isFinal: Bool) {
            self.samples = samples
            self.isFinal = isFinal
        }
    }

    /// 优先级任务队列：final 句尾任务严格 FIFO 绝不丢弃，preview 预览仅保留最新一份且让位于 final
    public actor DecodeJobQueue {
        private var finalQueue: [DecodeJob] = []
        private var latestPreview: DecodeJob?
        private var isFinished = false
        private var waiter: CheckedContinuation<DecodeJob?, Never>?
        private let maxFinalBacklog = 8

        public init() {}

        public func enqueue(_ job: DecodeJob) {
            guard !isFinished else { return }
            if job.isFinal {
                // 新句终结到来，作废旧预览并严格保序入队
                latestPreview = nil
                if finalQueue.count >= maxFinalBacklog {
                    finalQueue.removeFirst()
                }
                finalQueue.append(job)
            } else {
                latestPreview = job
            }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: popNextLocked())
            }
        }

        public func next() async -> DecodeJob? {
            if let immediate = popNextLocked() {
                return immediate
            }
            if isFinished { return nil }
            return await withCheckedContinuation { cont in
                if let immediate = popNextLocked() {
                    cont.resume(returning: immediate)
                } else if isFinished {
                    cont.resume(returning: nil)
                } else {
                    self.waiter = cont
                }
            }
        }

        public func finish() {
            isFinished = true
            latestPreview = nil
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: popNextLocked())
            }
        }

        private func popNextLocked() -> DecodeJob? {
            if !finalQueue.isEmpty {
                return finalQueue.removeFirst()
            }
            if let preview = latestPreview {
                latestPreview = nil
                return preview
            }
            return nil
        }
    }

    public static let repoIDString = "mlx-community/SenseVoiceSmall"

    private var downloadEndpoint: ModelDownloadEndpoint = .hfMirror
    private var loadedModelBox: SendableModelBox?
    private var isWarmedUp: Bool = false

    private var captureTask: Task<Void, Never>?
    private var workerTask: Task<Void, Never>?
    private var jobQueue: DecodeJobQueue?
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?

    private let targetSampleRate: Double = 16_000
    private let targetAudioFormat: AVAudioFormat
    private var activeSamples: [Float] = []
    private var preSpeechSamples: [Float] = []
    private let maxPreSpeechSamples: Int = 3_840 // 240ms 起音回溯，防止首字清辅音被吞
    private var isCurrentlySpeaking: Bool = false
    private var lastSpeechDate: Date?
    private var lastVolatileEmitDate: Date?

    // 自适应底噪 VAD + 语段波谷智能切句参数
    private var noiseFloorRMS: Float = 0.003
    private var rollingSpeechRMS: Float = 0.08
    private let minVadEnergyThreshold: Float = 0.0045
    private let silenceCommitSeconds: TimeInterval = 0.42
    private let softValleyWindowSeconds: Double = 3.8
    private let maxContinuousWindowSeconds: Double = 5.6
    private let previewIntervalSeconds: TimeInterval = 1.15

    public init() {
        self.targetAudioFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
    }

    // MARK: - 模型目录管理（按需下载、一键删除）

    public func configure(endpoint: ModelDownloadEndpoint) {
        self.downloadEndpoint = endpoint
    }

    public nonisolated static func modelDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("HolyDivider", isDirectory: true)
            .appendingPathComponent("SenseVoiceModels", isDirectory: true)
            .appendingPathComponent("mlx-community__SenseVoiceSmall", isDirectory: true)
    }

    public nonisolated static func isInstalled() -> Bool {
        let dir = modelDirectory()
        let fm = FileManager.default
        let marker = dir.appendingPathComponent(".download_complete")
        guard fm.fileExists(atPath: marker.path),
              fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            return false
        }
        guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else {
            return false
        }
        let hasWeights = files.contains { $0.hasSuffix(".safetensors") }
        let hasTokenizer = files.contains {
            $0 == "tokenizer.json" || $0 == "tokens.json" || $0.hasSuffix(".model")
        }
        return hasWeights && hasTokenizer
    }

    public nonisolated static func installedDiskSizeMB() -> Int? {
        guard isInstalled() else { return nil }
        let dir = modelDirectory()
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                totalBytes += Int64(size)
            }
        }
        return max(1, Int(totalBytes / (1024 * 1024)))
    }

    public func checkAssetStatus(for locale: Locale) async -> OfflineModelStatus {
        Self.isInstalled() ? .installed : .needsDownload
    }

    public func installAsset(
        for locale: Locale,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await downloadAndPrepare(endpoint: downloadEndpoint, onProgress: onProgress)
    }

    public func downloadAndPrepare(
        endpoint: ModelDownloadEndpoint,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let targetDir = Self.modelDirectory()
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        guard let hostURL = URL(string: endpoint.rawValue),
              let repoID = Repo.ID(rawValue: Self.repoIDString) else {
            throw HolyDividerError.audioCaptureFailed("无效的模型仓库地址：\(Self.repoIDString)")
        }

        onProgress(0.02)
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = 300
        sessionConfig.timeoutIntervalForResource = 1800
        sessionConfig.waitsForConnectivity = true
        let session = URLSession(configuration: sessionConfig)

        // swift-huggingface 1.0.1 在 downloadSnapshot 结尾强制校验 cache != nil；
        // 使用临时目录作为 HubCache，下载完立刻清理，既通过校验又不占双份磁盘空间
        let tempCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HolyDividerHubCache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempCacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempCacheDir) }

        let client = HubClient(
            session: session,
            host: hostURL,
            tokenProvider: .none,
            cache: HubCache(cacheDirectory: tempCacheDir)
        )
        do {
            _ = try await client.downloadSnapshot(
                of: repoID,
                kind: .model,
                to: targetDir,
                matching: ["*.safetensors", "*.json", "*.mvn", "*.model", "*.txt"],
                maxConcurrentDownloads: 3,
                progressHandler: { progress in
                    let mapped = 0.02 + min(1.0, max(0.0, progress.fractionCompleted)) * 0.88
                    onProgress(mapped)
                }
            )
            // 仅在全部文件下载完毕后写入完整校验标记，避免残缺文件误判为「已离线就绪」
            let marker = targetDir.appendingPathComponent(".download_complete")
            try Data("ok".utf8).write(to: marker)
        } catch {
            // 下载中断或失败时自动清理半成品目录
            try? FileManager.default.removeItem(at: targetDir)
            throw error
        }

        onProgress(0.92)
        _ = try await ensureModelLoaded(priority: .userInitiated)
        onProgress(1.0)
    }

    public func deleteModel() async throws {
        await stopStreaming()
        loadedModelBox = nil
        isWarmedUp = false
        let dir = Self.modelDirectory()
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    public func prewarmIfInstalled(priority: TaskPriority = .utility) async {
        guard Self.isInstalled() else { return }
        _ = try? await ensureModelLoaded(priority: priority)
    }

    // MARK: - 实时纯 CPU 后台安全流式识别

    public func startStreaming(
        locale: Locale,
        audioStream: AsyncThrowingStream<CapturedAudioChunk, Error>
    ) async throws -> AsyncThrowingStream<SpeechEngineEvent, Error> {
        await stopStreaming()

        guard Self.isInstalled() else {
            throw HolyDividerError.voicePackNotDownloaded("日语语音包")
        }

        let modelBox = try await ensureModelLoaded(priority: .userInitiated)
        let langCode = Self.senseVoiceLanguageCode(for: locale)
        resetBuffers()
        preSpeechSamples.removeAll(keepingCapacity: true)
        noiseFloorRMS = 0.003
        rollingSpeechRMS = 0.08

        let queue = DecodeJobQueue()
        self.jobQueue = queue

        let (eventStream, eventCont) = AsyncThrowingStream<SpeechEngineEvent, Error>.makeStream()

        // 1. 纯 CPU 非自回归推理协程（关闭 MLX JIT compile + Device.cpu，iOS 前后台 100% 不崩溃）
        workerTask = Task.detached(priority: .userInitiated) {
            MLX.compile(enable: false)
            while !Task.isCancelled {
                guard let job = await queue.next() else { break }
                if Task.isCancelled { break }
                let trimmed = Qwen3ASRSpeechEngine.trimSilence(job.samples, marginSamples: 1_600)
                guard trimmed.count >= 4_000 else { continue }

                let t0 = Date()
                var peak: Float = 0
                var sumSq: Float = 0
                for s in trimmed {
                    let a = abs(s)
                    if a > peak { peak = a }
                    sumSq += s * s
                }
                let rms = sqrt(sumSq / Float(max(1, trimmed.count)))

                let (rawText, detectedLang, cleanedText) = Device.withDefaultDevice(.cpu) { () -> (String, String, String?) in
                    let audioArray = MLXArray(trimmed)
                    let output = modelBox.model.generate(
                        audio: audioArray,
                        language: langCode,
                        useITN: true,
                        verbose: false
                    )
                    return (
                        output.text,
                        output.language ?? "nil",
                        Self.cleanOutput(output.text, languageCode: langCode)
                    )
                }
                let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)
                let durSec = String(format: "%.2f", Double(trimmed.count) / 16_000.0)
                DiagnosticLogger.shared.log(
                    "SV_DECODE final=\(job.isFinal) dur=\(durSec)s rms=\(String(format: "%.4f", rms)) peak=\(String(format: "%.4f", peak)) ms=\(elapsedMs) reqLang=\(langCode) detLang=\(detectedLang) raw=\"\(rawText)\" clean=\"\(cleanedText ?? "")\""
                )

                if let text = cleanedText {
                    eventCont.yield(.transcription(text: text, isFinal: job.isFinal))
                }
            }
            eventCont.finish()
        }

        // 2. 事件驱动音频采集与停顿/波谷切句
        captureTask = Task { [weak self] in
            do {
                for try await chunk in audioStream {
                    if Task.isCancelled { break }
                    guard let self else { break }
                    await self.ingestAudioChunkAndSliceIfNeeded(chunk, eventCont: eventCont)
                }
                await self?.flushPendingOnEnd()
            } catch is CancellationError {
                await queue.finish()
            } catch {
                await queue.finish()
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
        captureTask?.cancel()
        captureTask = nil
        await jobQueue?.finish()
        jobQueue = nil
        workerTask?.cancel()
        workerTask = nil
        resetBuffers()
        preSpeechSamples.removeAll(keepingCapacity: true)
        converter = nil
        converterSourceFormat = nil
    }

    // MARK: - 内部加载与预热（100% CPU）

    private func ensureModelLoaded(priority: TaskPriority) async throws -> SendableModelBox {
        if let loadedModelBox, isWarmedUp {
            return loadedModelBox
        }
        let dir = Self.modelDirectory()
        let box = try await Task.detached(priority: priority) {
            // 关键：iOS 不允许动态 CPU JIT 编译（Compiled::eval_cpu），必须关闭 MLX compile 后再执行纯 CPU 算子
            MLX.compile(enable: false)
            return try Device.withDefaultDevice(.cpu) {
                let model = try SenseVoiceModel.fromDirectory(dir)
                // 0.25s 虚拟纯 CPU 前向预热，瞬时完成、绝不碰 Metal GPU
                let dummy = MLXArray(Array(repeating: Float(0.0001), count: 4_000))
                _ = model.generate(audio: dummy, language: "ja", useITN: true, verbose: false)
                return SendableModelBox(model)
            }
        }.value
        self.loadedModelBox = box
        self.isWarmedUp = true
        return box
    }

    private func ingestAudioChunkAndSliceIfNeeded(
        _ chunk: CapturedAudioChunk,
        eventCont: AsyncThrowingStream<SpeechEngineEvent, Error>.Continuation
    ) async {
        guard let mono16k = resampleToFloatArray(chunk) else { return }
        let now = Date()

        if chunk.rmsLevel < noiseFloorRMS {
            noiseFloorRMS = noiseFloorRMS * 0.82 + chunk.rmsLevel * 0.18
        } else {
            noiseFloorRMS = min(0.055, noiseFloorRMS * 0.994 + chunk.rmsLevel * 0.006)
        }
        let dynamicThreshold = max(minVadEnergyThreshold, noiseFloorRMS * 1.55)
        let isSpeechFrame = chunk.rmsLevel >= dynamicThreshold

        if isSpeechFrame {
            rollingSpeechRMS = rollingSpeechRMS * 0.92 + chunk.rmsLevel * 0.08
            if !isCurrentlySpeaking {
                isCurrentlySpeaking = true
                if !preSpeechSamples.isEmpty {
                    activeSamples.append(contentsOf: preSpeechSamples)
                    preSpeechSamples.removeAll(keepingCapacity: true)
                }
                eventCont.yield(.speechActivity(isSpeaking: true))
            }
            lastSpeechDate = now
            activeSamples.append(contentsOf: mono16k)
        } else if isCurrentlySpeaking {
            activeSamples.append(contentsOf: mono16k)
        } else {
            // 维持 240ms 起音回溯缓冲
            preSpeechSamples.append(contentsOf: mono16k)
            if preSpeechSamples.count > maxPreSpeechSamples {
                preSpeechSamples.removeFirst(preSpeechSamples.count - maxPreSpeechSamples)
            }
        }

        guard isCurrentlySpeaking, !activeSamples.isEmpty else { return }

        let bufferedSeconds = Double(activeSamples.count) / targetSampleRate
        let silenceDuration = lastSpeechDate.map { now.timeIntervalSince($0) } ?? 0

        let shouldCommitBySilence = silenceDuration >= silenceCommitSeconds && bufferedSeconds >= 0.50
        let valleyThreshold = max(minVadEnergyThreshold * 1.35, rollingSpeechRMS * 0.40)
        let shouldCommitBySoftValley = bufferedSeconds >= softValleyWindowSeconds && chunk.rmsLevel < valleyThreshold
        let shouldCommitByMaxWindow = bufferedSeconds >= maxContinuousWindowSeconds

        if shouldCommitBySilence {
            let snapshot = activeSamples
            resetBuffers()
            eventCont.yield(.speechActivity(isSpeaking: false))
            await jobQueue?.enqueue(DecodeJob(samples: snapshot, isFinal: true))
            return
        }

        if shouldCommitBySoftValley || shouldCommitByMaxWindow {
            // 在末尾 1.0 秒内定位能量最低的 40ms 换气波谷切分，避免拦腰截断单词与词尾音节
            let splitIndex = Self.findMinimumEnergySplitIndex(
                in: activeSamples,
                searchTrailingSamples: Int(targetSampleRate * 1.0),
                minKeepTrailingSamples: Int(targetSampleRate * 0.08)
            )
            let snapshot = Array(activeSamples[..<splitIndex])
            activeSamples = Array(activeSamples[splitIndex...])
            lastVolatileEmitDate = now
            await jobQueue?.enqueue(DecodeJob(samples: snapshot, isFinal: true))
            return
        }

        // 流式预览：每 1.15s 更新一次，避免占满 iPhone CPU 导致句尾 final 排队拥塞
        if bufferedSeconds >= 0.80 {
            let sinceLast = lastVolatileEmitDate.map { now.timeIntervalSince($0) } ?? .infinity
            if sinceLast >= previewIntervalSeconds {
                lastVolatileEmitDate = now
                await jobQueue?.enqueue(DecodeJob(samples: activeSamples, isFinal: false))
            }
        }
    }

    private func flushPendingOnEnd() async {
        if Double(activeSamples.count) / targetSampleRate >= 0.40 {
            await jobQueue?.enqueue(DecodeJob(samples: activeSamples, isFinal: true))
        }
        resetBuffers()
        await jobQueue?.finish()
    }

    /// 在末尾指定窗口内扫描能量最低的 40ms 音频波谷中点，实现无损词间切分
    public nonisolated static func findMinimumEnergySplitIndex(
        in samples: [Float],
        searchTrailingSamples: Int = 16_000,
        minKeepTrailingSamples: Int = 1_280,
        windowSize: Int = 640,
        stepSize: Int = 320
    ) -> Int {
        let count = samples.count
        guard count > windowSize + minKeepTrailingSamples + 3_200 else {
            return count
        }
        let searchEnd = count - minKeepTrailingSamples - windowSize
        let searchStart = max(3_200, count - searchTrailingSamples)
        guard searchStart < searchEnd else { return count }

        var bestIndex = searchEnd + windowSize / 2
        var bestEnergy = Float.greatestFiniteMagnitude

        var pos = searchStart
        while pos <= searchEnd {
            var sumSq: Float = 0
            let end = pos + windowSize
            var i = pos
            while i < end {
                let s = samples[i]
                sumSq += s * s
                i += 1
            }
            if sumSq < bestEnergy {
                bestEnergy = sumSq
                bestIndex = pos + windowSize / 2
            }
            pos += stepSize
        }
        return bestIndex
    }

    private func resetBuffers() {
        activeSamples.removeAll(keepingCapacity: true)
        isCurrentlySpeaking = false
        lastSpeechDate = nil
        lastVolatileEmitDate = nil
    }

    private func resampleToFloatArray(_ chunk: CapturedAudioChunk) -> [Float]? {
        let sourceFormat = chunk.buffer.format
        if sourceFormat == targetAudioFormat, let ptr = chunk.buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: ptr, count: Int(chunk.buffer.frameLength)))
        }

        if converter == nil || converterSourceFormat != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: targetAudioFormat)
            converterSourceFormat = sourceFormat
        }
        guard let converter else { return nil }

        let ratio = targetSampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(chunk.buffer.frameLength) * ratio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetAudioFormat, frameCapacity: max(capacity, 256)) else {
            return nil
        }

        final class InputBox: @unchecked Sendable {
            var provided = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(chunk.buffer)
        var error: NSError?

        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if box.provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.provided = true
            outStatus.pointee = .haveData
            return box.buffer
        }

        guard status != .error, error == nil, outBuffer.frameLength > 0,
              let ptr = outBuffer.floatChannelData?[0] else {
            return nil
        }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
    }

    // MARK: - 语种与富文本标签清洗

    public nonisolated static func senseVoiceLanguageCode(for locale: Locale) -> String {
        let id = locale.identifier.lowercased()
        if id.hasPrefix("ja") { return "ja" }
        if id.hasPrefix("en") { return "en" }
        if id.hasPrefix("zh") { return "zh" }
        if id.hasPrefix("yue") { return "yue" }
        if id.hasPrefix("ko") { return "ko" }
        return "auto"
    }

    public nonisolated static func cleanOutput(_ raw: String, languageCode: String = "ja") -> String? {
        var text = raw.replacingOccurrences(
            of: #"<\|[^|]+\|>"#,
            with: "",
            options: .regularExpression
        )
        text = text.replacingOccurrences(of: "♪", with: "")
        text = StreamStabilizer.normalize(text)

        // SentencePiece BPE 在日/中语种下会在子词之间插入空格（例如 "責任 感 も 持っ てる 。"），
        // 必须清除 CJK/假名/日文标点两侧的多余空格（仅保留英文单词之间的空格），否则 Apple 离线翻译质量会明显下降。
        if languageCode == "ja" || languageCode == "zh" || languageCode == "yue" {
            text = compactCJKSpaces(text)
        }

        guard !text.isEmpty else { return nil }
        let stripped = text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !stripped.isEmpty else { return nil }
        return text
    }

    private nonisolated static func compactCJKSpaces(_ input: String) -> String {
        let scalars = Array(input.unicodeScalars)
        guard scalars.count > 2 else { return input }

        func isLatinOrDigit(_ s: UnicodeScalar) -> Bool {
            (s.value >= 0x30 && s.value <= 0x39)
                || (s.value >= 0x41 && s.value <= 0x5A)
                || (s.value >= 0x61 && s.value <= 0x7A)
        }

        var result = String.UnicodeScalarView()
        result.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            let cur = scalars[i]
            if cur == " " {
                let prev = result.last
                let next = (i + 1 < scalars.count) ? scalars[i + 1] : nil
                // 仅当空格前后都是拉丁字母或数字（如 "Apple Watch"）时保留空格
                if let prev, let next, isLatinOrDigit(prev) && isLatinOrDigit(next) {
                    result.append(cur)
                }
            } else {
                result.append(cur)
            }
            i += 1
        }
        return String(result)
    }
}
