import AVFoundation
import Foundation
import HuggingFace
import MLX
import MLXAudioCore
import MLXAudioSTT

/// 基于 MLX (`mlx-audio-swift`) 的 Qwen3-ASR 0.6B/1.7B 纯离线端侧听写引擎
/// 零冗余极速流水线设计：
/// 1. 事件驱动即时切句（零 polling sleep，GPU 推理期间持续无阻塞采音与切句）
/// 2. 推理前自动裁切首尾死静音，减少无效 Audio Encoder 计算
/// 3. 直连 Qwen3ASRModel 底层前向 + MLX `asyncEval` GPU/CPU 异步流水线（消除每 token 双重同步屏障）
/// 4. 保持 Metal GPU 缓冲池常热（消除官方 `generateStream` 每句 `Memory.clearCache()` 导致的内核重分配卡顿）
public actor Qwen3ASRSpeechEngine: SpeechTranscriberEngine {
    private final class SendableModelBox: @unchecked Sendable {
        let model: Qwen3ASRModel
        init(_ model: Qwen3ASRModel) { self.model = model }
    }

    private struct DecodeJob: Sendable {
        let samples: [Float]
        let isFinal: Bool
    }

    private var activeVariant: Qwen3ASRModelVariant = .japaneseModel
    private var downloadEndpoint: ModelDownloadEndpoint = .hfMirror

    private var loadedVariant: Qwen3ASRModelVariant?
    private var loadedModelBox: SendableModelBox?
    private var isMetalWarmedUp: Bool = false
    private var hasDispatchedFirstJob: Bool = false

    private var captureTask: Task<Void, Never>?
    private var workerTask: Task<Void, Never>?
    private var jobContinuation: AsyncStream<DecodeJob>.Continuation?
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?

    // 16kHz Mono Float32 流式缓冲
    private let targetSampleRate: Double = 16_000
    private let targetAudioFormat: AVAudioFormat
    private var activeSamples: [Float] = []
    private var isCurrentlySpeaking: Bool = false
    private var lastSpeechDate: Date?
    private var lastVolatileEmitDate: Date?
    private var lastCommittedContext: String = ""

    // 自适应底噪 VAD 参数（初始阈值调低，避免低音量视频前几秒漏触发）
    private var noiseFloorRMS: Float = 0.003
    private let minVadEnergyThreshold: Float = 0.0045

    private var isLargeVariant: Bool {
        activeVariant.isLargeModel
    }

    private var silenceCommitSeconds: TimeInterval {
        isLargeVariant ? 0.28 : 0.35
    }

    private var maxContinuousWindowSeconds: Double {
        isLargeVariant ? 2.4 : 3.2
    }

    public init() {
        self.targetAudioFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
    }

    // MARK: - 配置与按需模型目录管理

    public func configure(
        variant: Qwen3ASRModelVariant,
        endpoint: ModelDownloadEndpoint
    ) {
        self.activeVariant = variant
        self.downloadEndpoint = endpoint
    }

    public nonisolated static func modelsRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("HolyDivider", isDirectory: true)
            .appendingPathComponent("QwenASRModels", isDirectory: true)
    }

    public nonisolated static func modelDirectory(for variant: Qwen3ASRModelVariant) -> URL {
        let folderName = variant.repositoryID.replacingOccurrences(of: "/", with: "__")
        return modelsRootDirectory().appendingPathComponent(folderName, isDirectory: true)
    }

    public nonisolated static func isVariantInstalled(_ variant: Qwen3ASRModelVariant) -> Bool {
        let dir = modelDirectory(for: variant)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            return false
        }
        guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else {
            return false
        }
        return files.contains { $0.hasSuffix(".safetensors") }
    }

    public nonisolated static func installedDiskSizeMB(for variant: Qwen3ASRModelVariant) -> Int? {
        guard isVariantInstalled(variant) else { return nil }
        let dir = modelDirectory(for: variant)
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
        Self.isVariantInstalled(activeVariant) ? .installed : .needsDownload
    }

    public func installAsset(
        for locale: Locale,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await downloadAndPrepare(
            variant: activeVariant,
            endpoint: downloadEndpoint,
            onProgress: onProgress
        )
    }

    public func downloadAndPrepare(
        variant: Qwen3ASRModelVariant,
        endpoint: ModelDownloadEndpoint,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let targetDir = Self.modelDirectory(for: variant)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        guard let hostURL = URL(string: endpoint.rawValue),
              let repoID = Repo.ID(rawValue: variant.repositoryID) else {
            throw HolyDividerError.audioCaptureFailed("无效的模型仓库地址：\(variant.repositoryID)")
        }

        onProgress(0.02)
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = 300
        sessionConfig.timeoutIntervalForResource = 1800
        sessionConfig.waitsForConnectivity = true
        let session = URLSession(configuration: sessionConfig)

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
                matching: ["*.safetensors", "*.json", "*.txt", "*.jinja"],
                progressHandler: { progress in
                    let mapped = 0.02 + min(1.0, max(0.0, progress.fractionCompleted)) * 0.88
                    onProgress(mapped)
                }
            )
        } catch {
            try? FileManager.default.removeItem(at: targetDir)
            throw error
        }

        onProgress(0.92)
        Memory.cacheLimit = Self.recommendedMetalCacheLimit
        let model = try await Qwen3ASRModel.fromModelDirectory(targetDir)
        self.loadedModelBox = SendableModelBox(model)
        self.loadedVariant = variant
        await runWarmupPass(modelBox: self.loadedModelBox!)
        self.isMetalWarmedUp = true
        onProgress(1.0)
    }

    public func deleteModel(_ variant: Qwen3ASRModelVariant) async throws {
        if loadedVariant == variant {
            await stopStreaming()
            loadedModelBox = nil
            loadedVariant = nil
            isMetalWarmedUp = false
            Memory.clearCache()
        }
        let dir = Self.modelDirectory(for: variant)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - 实时离线流式听写

    public func startStreaming(
        locale: Locale,
        audioStream: AsyncThrowingStream<CapturedAudioChunk, Error>
    ) async throws -> AsyncThrowingStream<SpeechEngineEvent, Error> {
        await stopStreaming()

        let variant = activeVariant
        guard Self.isVariantInstalled(variant) else {
            throw HolyDividerError.qwenASRModelNotDownloaded(variant.displayName)
        }

        let modelBox = try await ensureModelLoaded(
            variant: variant,
            language: Self.qwenLanguageName(for: locale),
            priority: .userInitiated
        )
        let languageName = Self.qwenLanguageName(for: locale)
        resetBuffers()
        noiseFloorRMS = 0.003
        hasDispatchedFirstJob = false
        lastCommittedContext = ""

        // 仅保留最新 1 份待推理任务：GPU 忙时自动丢弃过期旧片段，永不落后一整句
        let (jobStream, jobCont) = AsyncStream<DecodeJob>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        self.jobContinuation = jobCont

        let (eventStream, eventCont) = AsyncThrowingStream<SpeechEngineEvent, Error>.makeStream()

        // 1. 独立 GPU 消费协程：零轮询、零缓存清空、MLX asyncEval 异步流水线逐字吐出
        workerTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await job in jobStream {
                if Task.isCancelled { break }
                let trimmed = Self.trimSilence(job.samples)
                guard trimmed.count >= 4_000 else { continue } // < 0.25s 静音直接跳过

                let context: String
                if languageName == "Korean" {
                    context = ""
                } else {
                    context = await self?.currentContext() ?? ""
                }

                let finalText = Self.fastDecodePipelined(
                    samples: trimmed,
                    modelBox: modelBox,
                    language: languageName,
                    context: context,
                    onPartial: { partial in
                        eventCont.yield(.transcription(text: partial, isFinal: false))
                    }
                )

                if let finalText {
                    if job.isFinal {
                        await self?.updateContext(finalText)
                    }
                    eventCont.yield(.transcription(text: finalText, isFinal: job.isFinal))
                }
            }
            eventCont.finish()
        }

        // 2. 事件驱动音频采集 + 即时切句（每 20ms 音频帧立即判定，零 120ms 轮询等待）
        captureTask = Task { [weak self] in
            do {
                for try await chunk in audioStream {
                    if Task.isCancelled { break }
                    guard let self else { break }
                    await self.ingestAudioChunkAndSliceIfNeeded(chunk, eventCont: eventCont)
                }
                await self?.flushPendingOnEnd()
            } catch is CancellationError {
                jobCont.finish()
            } catch {
                jobCont.finish()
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
        jobContinuation?.finish()
        jobContinuation = nil
        workerTask?.cancel()
        workerTask = nil
        resetBuffers()
        converter = nil
        converterSourceFormat = nil
        // 仅在会话完全结束时释放闲置 Metal 缓存，推理过程中保持缓冲池常热
        Memory.clearCache()
    }

    // MARK: - 内部状态与事件驱动切句

    /// 显式预热已安装的模型权重与 Metal GPU 着色器（确保预热彻底完成后才进入监听态）
    public func prewarmIfInstalled(
        locale: Locale? = nil,
        priority: TaskPriority = .utility
    ) async {
        let variant = activeVariant
        guard Self.isVariantInstalled(variant) else { return }
        let lang = locale.flatMap { Self.qwenLanguageName(for: $0) }
        _ = try? await ensureModelLoaded(variant: variant, language: lang, priority: priority)
    }

    private static var recommendedMetalCacheLimit: Int {
        #if os(iOS)
        // Apple MLX 官方 iOS 推荐值（20MB）：防止 6GB 内存机型（如 iPhone 13 Pro Max）GPU 缓存挤占系统渲染导致手机卡死
        return 20 * 1024 * 1024
        #else
        return 512 * 1024 * 1024
        #endif
    }

    private func ensureModelLoaded(
        variant: Qwen3ASRModelVariant,
        language: String? = nil,
        priority: TaskPriority = .userInitiated
    ) async throws -> SendableModelBox {
        if let loadedModelBox, loadedVariant == variant {
            if !isMetalWarmedUp {
                await runWarmupPass(modelBox: loadedModelBox, language: language, priority: priority)
                isMetalWarmedUp = true
            }
            return loadedModelBox
        }
        Memory.cacheLimit = Self.recommendedMetalCacheLimit
        let dir = Self.modelDirectory(for: variant)
        let box = try await Task.detached(priority: priority) {
            let model = try await Qwen3ASRModel.fromModelDirectory(dir)
            return SendableModelBox(model)
        }.value
        self.loadedModelBox = box
        self.loadedVariant = variant
        await runWarmupPass(modelBox: box, language: language, priority: priority)
        self.isMetalWarmedUp = true
        return box
    }

    /// 执行一次轻量虚拟前向推理，编译 Metal Shader 后在 iOS 上立刻归还临时显存缓冲，避免界面卡顿
    private func runWarmupPass(
        modelBox: SendableModelBox,
        language: String? = nil,
        priority: TaskPriority = .userInitiated
    ) async {
        let resolvedLang = language ?? "Japanese"
        await Task.detached(priority: priority) {
            #if os(iOS)
            let dummyAudio = Array(repeating: Float(0.0001), count: 3_200)
            _ = Self.fastDecodePipelined(
                samples: dummyAudio,
                modelBox: modelBox,
                language: resolvedLang,
                context: "",
                maxTokensOverride: 1,
                onPartial: nil
            )
            Memory.clearCache()
            #else
            let dummyAudio = Array(repeating: Float(0.0001), count: 8_000)
            _ = Self.fastDecodePipelined(
                samples: dummyAudio,
                modelBox: modelBox,
                language: resolvedLang,
                context: "",
                maxTokensOverride: 3,
                onPartial: nil
            )
            #endif
        }.value
    }

    private func currentContext() -> String {
        lastCommittedContext
    }

    private func updateContext(_ text: String) {
        lastCommittedContext = String(text.suffix(36))
    }

    private func ingestAudioChunkAndSliceIfNeeded(
        _ chunk: CapturedAudioChunk,
        eventCont: AsyncThrowingStream<SpeechEngineEvent, Error>.Continuation
    ) {
        guard let mono16k = resampleToFloatArray(chunk) else { return }
        let now = Date()

        // 自适应背景底噪追踪：带 BGM 也能捕获人声自然停顿
        if chunk.rmsLevel < noiseFloorRMS {
            noiseFloorRMS = noiseFloorRMS * 0.82 + chunk.rmsLevel * 0.18
        } else {
            noiseFloorRMS = min(0.055, noiseFloorRMS * 0.994 + chunk.rmsLevel * 0.006)
        }
        let dynamicThreshold = max(minVadEnergyThreshold, noiseFloorRMS * 1.55)
        let isSpeechFrame = chunk.rmsLevel >= dynamicThreshold

        if isSpeechFrame {
            if !isCurrentlySpeaking {
                isCurrentlySpeaking = true
                eventCont.yield(.speechActivity(isSpeaking: true))
            }
            lastSpeechDate = now
            activeSamples.append(contentsOf: mono16k)
        } else if isCurrentlySpeaking {
            activeSamples.append(contentsOf: mono16k)
        }

        guard isCurrentlySpeaking, !activeSamples.isEmpty else { return }

        let bufferedSeconds = Double(activeSamples.count) / targetSampleRate
        let silenceDuration = lastSpeechDate.map { now.timeIntervalSince($0) } ?? 0

        // 会话首句采用更积极的 1.4s 切句，点击开始后第一时间确认出字
        let effectiveMaxWindow = hasDispatchedFirstJob ? maxContinuousWindowSeconds : min(1.4, maxContinuousWindowSeconds)
        let shouldCommitBySilence = silenceDuration >= silenceCommitSeconds && bufferedSeconds >= 0.35
        let shouldCommitByMaxWindow = bufferedSeconds >= effectiveMaxWindow

        if shouldCommitBySilence || shouldCommitByMaxWindow {
            hasDispatchedFirstJob = true
            let snapshot = activeSamples
            if shouldCommitByMaxWindow {
                // 不再拷贝大段重叠音频反复重算，只留 80ms 边缘防截断爆音
                let tailCount = min(snapshot.count, Int(targetSampleRate * 0.08))
                activeSamples = Array(snapshot.suffix(tailCount))
                lastVolatileEmitDate = now
            } else {
                resetBuffers()
                eventCont.yield(.speechActivity(isSpeaking: false))
            }
            jobContinuation?.yield(DecodeJob(samples: snapshot, isFinal: true))
            return
        }

        // 0.6B 极轻模型保留 0.72s 中间预览；1.7B 严格单次解码不做任何冗余重算
        if !isLargeVariant && bufferedSeconds >= 0.65 {
            let sinceLast = lastVolatileEmitDate.map { now.timeIntervalSince($0) } ?? .infinity
            if sinceLast >= 0.72 {
                lastVolatileEmitDate = now
                jobContinuation?.yield(DecodeJob(samples: activeSamples, isFinal: false))
            }
        }
    }

    private func flushPendingOnEnd() {
        if Double(activeSamples.count) / targetSampleRate >= 0.35 {
            jobContinuation?.yield(DecodeJob(samples: activeSamples, isFinal: true))
        }
        resetBuffers()
        jobContinuation?.finish()
    }

    private func resetBuffers() {
        activeSamples.removeAll(keepingCapacity: true)
        isCurrentlySpeaking = false
        lastSpeechDate = nil
        lastVolatileEmitDate = nil
    }

    // MARK: - 零冗余 MLX asyncEval 异步流水线解码（保 100% 6-bit 精度，大幅压低 GPU 同步气泡）

    private nonisolated static func fastDecodePipelined(
        samples: [Float],
        modelBox: SendableModelBox,
        language: String?,
        context: String,
        maxTokensOverride: Int? = nil,
        onPartial: (@Sendable (String) -> Void)?
    ) -> String? {
        let model = modelBox.model
        guard let tokenizer = model.tokenizer else { return nil }

        let durationSeconds = Double(samples.count) / 16_000.0
        let maxTokens = maxTokensOverride ?? min(84, max(24, Int(ceil(durationSeconds * 15.0))))
        let eosTokenIds: Set<Int> = [151645, 151643]

        // 1. 直接构建音频特征与 Prompt（跳过官方 splitAudioIntoChunks CPU 扫描）
        let audioArray = MLXArray(samples)
        let (inputFeatures, featureAttentionMask, numAudioTokens) = model.preprocessAudio(audioArray)
        let inputIds = model.buildPrompt(
            numAudioTokens: numAudioTokens,
            context: context,
            language: language
        )

        // 2. 一次性 Prefill + 首 token 异步预调度
        let cache = model.makeCache()
        let prefillLogits = model(
            inputIds: inputIds,
            inputFeatures: inputFeatures,
            featureAttentionMask: featureAttentionMask,
            cache: cache
        )
        var pendingToken = prefillLogits[0..., -1, 0...].argMax(axis: -1).asType(.int32)
        asyncEval(pendingToken)

        var chunkTokens: [Int] = []
        chunkTokens.reserveCapacity(maxTokens)

        // 3. 真正 GPU/CPU 重叠流水线：在 CPU 读取 token[t] 与更新字幕时，GPU 已在并行算 token[t+1]
        for step in 0..<maxTokens {
            if Task.isCancelled { break }

            let currentTokenArray = pendingToken
            let nextInput = currentTokenArray.expandedDimensions(axis: 0)

            // 提前把下一步前向排入 Metal GPU 命令队列
            var nextPending: MLXArray?
            if step + 1 < maxTokens {
                let stepLogits = model(inputIds: nextInput, cache: cache)
                let upcoming = stepLogits[0..., -1, 0...].argMax(axis: -1).asType(.int32)
                asyncEval(upcoming)
                nextPending = upcoming
            }

            // 此时才读取当前步标量值，GPU 几乎无空等气泡
            let tokenId = Int(currentTokenArray.item(Int32.self))
            if eosTokenIds.contains(tokenId) {
                break
            }

            chunkTokens.append(tokenId)

            // 贪心死循环兜底保护
            if chunkTokens.count >= 24 {
                let tail = chunkTokens.suffix(24)
                if Set(tail).count <= 3 {
                    break
                }
            }

            // 每 3 个 token 解码一次完整序列（避免韩语 UTF-8 多字节拆开产生乱码，且分词开销降为 1/3）
            if let onPartial, chunkTokens.count % 3 == 0 {
                let decoded = tokenizer.decode(tokens: chunkTokens)
                if !decoded.contains("\u{FFFD}"), let cleaned = cleanOutput(decoded) {
                    onPartial(cleaned)
                }
            }

            if let nextPending {
                pendingToken = nextPending
            } else {
                break
            }
        }

        guard !chunkTokens.isEmpty else { return nil }
        let fullText = tokenizer.decode(tokens: chunkTokens)
        return cleanOutput(fullText)
    }

    // MARK: - 16kHz Mono Float32 重采样与首尾死静音裁切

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

    /// 裁切首尾无声段（各保留 50ms 自然气口），减少 Audio Encoder 无效算力与静音幻觉
    public nonisolated static func trimSilence(
        _ samples: [Float],
        frameSize: Int = 160,
        marginSamples: Int = 800,
        threshold: Float = 0.006
    ) -> [Float] {
        guard samples.count > frameSize * 2 else { return samples }

        func framePeak(at offset: Int) -> Float {
            let end = min(samples.count, offset + frameSize)
            var peak: Float = 0
            for i in offset..<end {
                let v = abs(samples[i])
                if v > peak { peak = v }
            }
            return peak
        }

        var firstVoice = 0
        var foundVoice = false
        var idx = 0
        while idx < samples.count {
            if framePeak(at: idx) >= threshold {
                firstVoice = idx
                foundVoice = true
                break
            }
            idx += frameSize
        }
        guard foundVoice else { return [] }

        var lastVoice = samples.count
        var rev = ((samples.count - 1) / frameSize) * frameSize
        while rev >= firstVoice {
            if framePeak(at: rev) >= threshold {
                lastVoice = min(samples.count, rev + frameSize)
                break
            }
            rev -= frameSize
        }

        let start = max(0, firstVoice - marginSamples)
        let end = min(samples.count, lastVoice + marginSamples)
        guard end > start else { return [] }
        return Array(samples[start..<end])
    }

    // MARK: - 语种映射与输出清洗

    public nonisolated static func qwenLanguageName(for locale: Locale) -> String? {
        let id = locale.identifier.lowercased()
        if id.hasPrefix("ja") { return "Japanese" }
        if id.hasPrefix("ko") { return "Korean" }
        if id.hasPrefix("en") { return "English" }
        if id.hasPrefix("zh") || id.hasPrefix("yue") { return "Chinese" }
        if id.hasPrefix("es") { return "Spanish" }
        if id.hasPrefix("fr") { return "French" }
        if id.hasPrefix("de") { return "German" }
        return nil
    }

    public nonisolated static func cleanOutput(_ raw: String) -> String? {
        var text = raw.replacingOccurrences(
            of: #"<\|[^|]+\|>"#,
            with: "",
            options: .regularExpression
        )
        if let tagRange = text.range(of: "<asr_text>") {
            text = String(text[tagRange.upperBound...])
        }
        text = text.replacingOccurrences(of: "♪", with: "")
        text = StreamStabilizer.normalize(text)

        guard !text.isEmpty else { return nil }
        let stripped = text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !stripped.isEmpty else { return nil }
        return text
    }
}
