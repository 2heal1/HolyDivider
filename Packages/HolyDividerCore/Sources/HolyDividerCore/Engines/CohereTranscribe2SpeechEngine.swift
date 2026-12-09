import AVFoundation
import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT

/// 基于 MLX (`mlx-audio-swift` v0.2.2+) 的 Cohere Transcribe 2.0 Nano (450M, 8-bit) Metal GPU 实时离线语音引擎
/// - 专为 macOS 韩语 (`KO → 中`) 打造：体积仅 ~540 MB，FLEURS 韩语 CER 2.67%（超越 Whisper Large-v3）
/// - Apple Silicon Metal GPU 实测 >100x 实时速度（单句仅 ~50-120ms），内置 `.clean` 模式自动去除口语重复与输出原生标点
public actor CohereTranscribe2SpeechEngine: SpeechTranscriberEngine {
    private final class SendableModelBox: @unchecked Sendable {
        let model: CohereTranscribe2Model
        init(_ model: CohereTranscribe2Model) { self.model = model }
    }

    public static let repoIDString = "mlx-community/cohere-transcribe-2.0-nano-8bit"
    public static let modelFolderName = "mlx-community__cohere-transcribe-2.0-nano-8bit"

    private static let requiredFiles: [(name: String, weight: Double)] = [
        ("model.safetensors", 0.985),
        ("tokenizer.json", 0.006),
        ("config.json", 0.002),
        ("tokenizer_config.json", 0.002),
        ("special_tokens_map.json", 0.002),
        ("processor_config.json", 0.0015),
        ("generation_config.json", 0.0015)
    ]

    private var downloadEndpoint: ModelDownloadEndpoint = .hfMirror
    private var loadedBox: SendableModelBox?
    private var isWarmedUp: Bool = false

    private var captureTask: Task<Void, Never>?
    private var workerTask: Task<Void, Never>?
    private var jobQueue: SenseVoiceSpeechEngine.DecodeJobQueue?
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?

    private let targetSampleRate: Double = 16_000
    private let targetAudioFormat: AVAudioFormat
    private var activeSamples: [Float] = []
    private var preSpeechSamples: [Float] = []
    private let maxPreSpeechSamples: Int = 3_840 // 240ms 起音回溯，保护韩语弱辅音起音
    private var isCurrentlySpeaking: Bool = false
    private var lastSpeechDate: Date?
    private var lastVolatileEmitDate: Date?
    private var hasDispatchedFirstJob: Bool = false
    private var isWorkerDecoding: Bool = false

    // 平衡韩语长句完整度与低延迟：
    // - 0.42s 停顿 + 3.5s~4.8s 能量波谷切句（避免把韩语句子切碎成 1-2s 短片段）
    // - 仅在 GPU 解码器空闲时才发预览，彻底杜绝推理队列积压导致的 3-4s 滞后漂移
    private var noiseFloorRMS: Float = 0.003
    private var rollingSpeechRMS: Float = 0.08
    private let minVadEnergyThreshold: Float = 0.0045
    private let silenceCommitSeconds: TimeInterval = 0.42
    private let softValleyWindowSeconds: Double = 3.5
    private let maxContinuousWindowSeconds: Double = 4.8
    private let previewIntervalSeconds: TimeInterval = 0.65

    public init() {
        self.targetAudioFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
    }

    // MARK: - 模型目录与生命周期管理

    public func configure(endpoint: ModelDownloadEndpoint) {
        self.downloadEndpoint = endpoint
    }

    public nonisolated static func modelDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("HolyDivider", isDirectory: true)
            .appendingPathComponent("CohereModels", isDirectory: true)
            .appendingPathComponent(modelFolderName, isDirectory: true)
    }

    public nonisolated static func isInstalled() -> Bool {
        let dir = modelDirectory()
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent(".download_complete").path) else {
            return false
        }
        for file in requiredFiles {
            guard fm.fileExists(atPath: dir.appendingPathComponent(file.name).path) else {
                return false
            }
        }
        return true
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
        self.downloadEndpoint = endpoint
        let targetDir = Self.modelDirectory()
        let fm = FileManager.default

        if Self.isInstalled() {
            onProgress(0.92)
            _ = try await ensureModelLoaded(priority: .userInitiated)
            onProgress(1.0)
            return
        }

        if fm.fileExists(atPath: targetDir.path) {
            try? fm.removeItem(at: targetDir)
        }
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        onProgress(0.02)

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = 300
        sessionConfig.timeoutIntervalForResource = 1800
        sessionConfig.waitsForConnectivity = true
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        do {
            var completedWeight = 0.0
            for item in Self.requiredFiles {
                try Task.checkCancellation()
                let urlString = "\(endpoint.rawValue)/\(Self.repoIDString)/resolve/main/\(item.name)"
                guard let url = URL(string: urlString) else {
                    throw NSError(domain: "CohereTranscribe2SpeechEngine", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "无效的模型下载地址：\(urlString)"
                    ])
                }

                let dstURL = targetDir.appendingPathComponent(item.name)
                let baseWeight = completedWeight
                let itemWeight = item.weight
                try await downloadFile(
                    from: url,
                    to: dstURL,
                    session: session
                ) { fileFraction in
                    let total = 0.02 + (baseWeight + itemWeight * fileFraction) * 0.90
                    onProgress(min(0.92, max(0.02, total)))
                }
                completedWeight += item.weight
            }

            let marker = targetDir.appendingPathComponent(".download_complete")
            try Data("ok".utf8).write(to: marker, options: .atomic)
        } catch {
            try? fm.removeItem(at: targetDir)
            throw error
        }

        onProgress(0.93)
        _ = try await ensureModelLoaded(priority: .userInitiated)
        onProgress(1.0)
    }

    public func deleteModel() async throws {
        await stopStreaming()
        loadedBox = nil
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

    // MARK: - 实时 Metal GPU 流式听写

    public func startStreaming(
        locale: Locale,
        audioStream: AsyncThrowingStream<CapturedAudioChunk, Error>
    ) async throws -> AsyncThrowingStream<SpeechEngineEvent, Error> {
        await stopStreaming()

        guard Self.isInstalled() else {
            throw HolyDividerError.voicePackNotDownloaded("韩语语音包")
        }

        let box = try await ensureModelLoaded(priority: .userInitiated)
        let langCode = Self.cohereLanguageCode(for: locale)
        resetBuffers()
        preSpeechSamples.removeAll(keepingCapacity: true)
        noiseFloorRMS = 0.003
        rollingSpeechRMS = 0.08
        hasDispatchedFirstJob = false
        isWorkerDecoding = false

        let queue = SenseVoiceSpeechEngine.DecodeJobQueue()
        self.jobQueue = queue

        let (eventStream, eventCont) = AsyncThrowingStream<SpeechEngineEvent, Error>.makeStream()

        // 1. Metal GPU 极速解码协程（保持 Metal 缓存常热，配合空闲门控杜绝队列积压）
        workerTask = Task.detached(priority: .userInitiated) { [weak self] in
            Memory.cacheLimit = 512 * 1024 * 1024
            let options = CohereTranscribe2Options(
                transcriptMode: .clean,
                wordTimestamps: false,
                inputSampleRate: 16_000
            )
            let params = STTGenerateParameters(
                maxTokens: 160,
                temperature: 0.0,
                language: langCode
            )

            while !Task.isCancelled {
                guard let job = await queue.next() else { break }
                if Task.isCancelled { break }
                let trimmed = Qwen3ASRSpeechEngine.trimSilence(job.samples, marginSamples: 1_600)
                guard trimmed.count >= 4_000 else { continue }

                await self?.setWorkerDecoding(true)
                let t0 = Date()
                let rawText: String
                do {
                    let audioArray = MLXArray(trimmed)
                    let output = try box.model.generate(
                        audio: audioArray,
                        generationParameters: params,
                        options: options
                    )
                    rawText = output.text
                } catch is CancellationError {
                    await self?.setWorkerDecoding(false)
                    break
                } catch {
                    await self?.setWorkerDecoding(false)
                    DiagnosticLogger.shared.log("COHERE2_ERR \(error.localizedDescription)")
                    continue
                }
                await self?.setWorkerDecoding(false)

                let cleaned = Self.cleanOutput(rawText)
                let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)
                let durSec = String(format: "%.2f", Double(trimmed.count) / 16_000.0)
                DiagnosticLogger.shared.log(
                    "COHERE2_DECODE final=\(job.isFinal) dur=\(durSec)s ms=\(elapsedMs) lang=\(langCode) text=\"\(cleaned ?? "")\""
                )

                if let text = cleaned {
                    eventCont.yield(.transcription(text: text, isFinal: job.isFinal))
                }
            }
            eventCont.finish()
        }

        // 2. 事件驱动采音与波谷切句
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

    // MARK: - Metal GPU 加载与着色器预热

    private func ensureModelLoaded(priority: TaskPriority) async throws -> SendableModelBox {
        if let loadedBox, isWarmedUp {
            return loadedBox
        }
        let dir = Self.modelDirectory()
        let box = try await Task.detached(priority: priority) {
            Memory.cacheLimit = 512 * 1024 * 1024
            let model = try await CohereTranscribe2Model.fromModelDirectory(dir)
            // 0.3s 虚拟前向推理预热 Metal Shader，避免首句冷启动延迟
            let dummy = MLXArray(Array(repeating: Float(0.0001), count: 4_800))
            let params = STTGenerateParameters(maxTokens: 8, temperature: 0.0, language: "ko")
            let options = CohereTranscribe2Options(transcriptMode: .clean, wordTimestamps: false, inputSampleRate: 16_000)
            _ = try? model.generate(audio: dummy, generationParameters: params, options: options)
            return SendableModelBox(model)
        }.value
        self.loadedBox = box
        self.isWarmedUp = true
        return box
    }

    // MARK: - 流式下载工具

    private func downloadFile(
        from url: URL,
        to destinationURL: URL,
        session: URLSession,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.setValue("HolyDivider/0.1", forHTTPHeaderField: "User-Agent")

        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "CohereTranscribe2SpeechEngine", code: code, userInfo: [
                NSLocalizedDescriptionKey: "下载 \(destinationURL.lastPathComponent) 失败（HTTP \(code)）"
            ])
        }

        let expectedLength = http.expectedContentLength
        let tmpURL = destinationURL.appendingPathExtension("part")
        FileManager.default.createFile(atPath: tmpURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tmpURL)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var receivedBytes: Int64 = 0
        var lastReportedBytes: Int64 = 0

        for try await byte in asyncBytes {
            buffer.append(byte)
            if buffer.count >= 65_536 {
                try Task.checkCancellation()
                try handle.write(contentsOf: buffer)
                receivedBytes += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)

                if expectedLength > 0, receivedBytes - lastReportedBytes >= 262_144 {
                    lastReportedBytes = receivedBytes
                    onProgress(min(1.0, Double(receivedBytes) / Double(expectedLength)))
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            receivedBytes += Int64(buffer.count)
        }
        try handle.close()

        guard receivedBytes > 0 else {
            try? FileManager.default.removeItem(at: tmpURL)
            throw NSError(domain: "CohereTranscribe2SpeechEngine", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "下载的文件为空：\(destinationURL.lastPathComponent)"
            ])
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tmpURL, to: destinationURL)
        onProgress(1.0)
    }

    // MARK: - 事件驱动 VAD 与波谷切句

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
            preSpeechSamples.append(contentsOf: mono16k)
            if preSpeechSamples.count > maxPreSpeechSamples {
                preSpeechSamples.removeFirst(preSpeechSamples.count - maxPreSpeechSamples)
            }
        }

        guard isCurrentlySpeaking, !activeSamples.isEmpty else { return }

        let bufferedSeconds = Double(activeSamples.count) / targetSampleRate
        let silenceDuration = lastSpeechDate.map { now.timeIntervalSince($0) } ?? 0

        let effectiveMaxWindow = hasDispatchedFirstJob ? maxContinuousWindowSeconds : 1.6
        let shouldCommitBySilence = silenceDuration >= silenceCommitSeconds && bufferedSeconds >= 0.38
        let valleyThreshold = max(minVadEnergyThreshold * 1.35, rollingSpeechRMS * 0.42)
        let shouldCommitBySoftValley = hasDispatchedFirstJob && bufferedSeconds >= softValleyWindowSeconds && chunk.rmsLevel < valleyThreshold
        let shouldCommitByMaxWindow = bufferedSeconds >= effectiveMaxWindow

        if shouldCommitBySilence {
            hasDispatchedFirstJob = true
            let snapshot = activeSamples
            resetBuffers()
            eventCont.yield(.speechActivity(isSpeaking: false))
            await jobQueue?.enqueue(.init(samples: snapshot, isFinal: true))
            return
        }

        if shouldCommitBySoftValley || shouldCommitByMaxWindow {
            hasDispatchedFirstJob = true
            let splitIndex = SenseVoiceSpeechEngine.findMinimumEnergySplitIndex(
                in: activeSamples,
                searchTrailingSamples: Int(targetSampleRate * 0.65),
                minKeepTrailingSamples: Int(targetSampleRate * 0.08)
            )
            let snapshot = Array(activeSamples[..<splitIndex])
            activeSamples = Array(activeSamples[splitIndex...])
            lastVolatileEmitDate = now
            await jobQueue?.enqueue(.init(samples: snapshot, isFinal: true))
            return
        }

        if !isWorkerDecoding && bufferedSeconds >= 0.55 {
            let sinceLast = lastVolatileEmitDate.map { now.timeIntervalSince($0) } ?? .infinity
            if sinceLast >= previewIntervalSeconds {
                lastVolatileEmitDate = now
                await jobQueue?.enqueue(.init(samples: activeSamples, isFinal: false))
            }
        }
    }

    private func setWorkerDecoding(_ busy: Bool) {
        self.isWorkerDecoding = busy
    }

    private func flushPendingOnEnd() async {
        if Double(activeSamples.count) / targetSampleRate >= 0.40 {
            await jobQueue?.enqueue(.init(samples: activeSamples, isFinal: true))
        }
        resetBuffers()
        await jobQueue?.finish()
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

    // MARK: - 语种与文本清洗

    public nonisolated static func cohereLanguageCode(for locale: Locale) -> String {
        let id = locale.identifier.lowercased()
        if id.hasPrefix("ko") { return "ko" }
        if id.hasPrefix("ja") { return "ja" }
        if id.hasPrefix("en") { return "en" }
        if id.hasPrefix("zh") { return "zh" }
        return "auto"
    }

    public nonisolated static func cleanOutput(_ raw: String) -> String? {
        var text = raw.replacingOccurrences(
            of: #"<\|[^|]+\|>"#,
            with: "",
            options: .regularExpression
        )
        text = text.replacingOccurrences(of: "♪", with: "")
        text = StreamStabilizer.normalize(text)
        guard !text.isEmpty else { return nil }
        let stripped = text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !stripped.isEmpty else { return nil }
        return text
    }
}
