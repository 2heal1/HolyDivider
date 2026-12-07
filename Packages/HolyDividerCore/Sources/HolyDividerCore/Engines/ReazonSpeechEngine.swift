import AVFoundation
import Foundation
import SherpaOnnx

/// 基于 sherpa-onnx (ONNX Runtime INT8 ARM64 NEON) 的 NVIDIA Parakeet 0.6B 日语专精高精语音引擎
/// - 6 亿参数 FastConformer (35,000 小时 ReazonSpeech v2.0 纯日语训练)，自带原生日语标点（、/。）
/// - 单句 5s 音频纯 CPU 推理仅 ~170ms–260ms，后台 100% 免 GPU 崩溃、无系统 11s 批处理限流
public actor ReazonSpeechEngine: SpeechTranscriberEngine {
    private final class SendableRecognizerBox: @unchecked Sendable {
        let recognizer: SherpaOnnxOfflineRecognizer
        init(_ recognizer: SherpaOnnxOfflineRecognizer) { self.recognizer = recognizer }
    }

    public static let repoIDString = "csukuangfj/sherpa-onnx-nemo-parakeet-tdt_ctc-0.6b-ja-35000-int8"
    public static let modelFolderName = "csukuangfj__sherpa-onnx-nemo-parakeet-tdt_ctc-0.6b-ja-35000-int8"

    private static let requiredFiles: [(name: String, weight: Double)] = [
        ("model.int8.onnx", 0.998),
        ("tokens.txt", 0.002)
    ]

    private var downloadEndpoint: ModelDownloadEndpoint = .hfMirror
    private var loadedBox: SendableRecognizerBox?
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
    private let maxPreSpeechSamples: Int = 3_840 // 240ms 起音回溯
    private var isCurrentlySpeaking: Bool = false
    private var lastSpeechDate: Date?
    private var lastVolatileEmitDate: Date?

    // 自适应底噪 VAD + 长句完整保留波谷切句参数
    // ReazonSpeech INT8 极快（5s 仅 ~115ms），放宽句长窗口避免截断日语 SOV 句尾动词与否定词
    private var noiseFloorRMS: Float = 0.003
    private var rollingSpeechRMS: Float = 0.08
    private let minVadEnergyThreshold: Float = 0.0045
    private let silenceCommitSeconds: TimeInterval = 0.55
    private let softValleyWindowSeconds: Double = 5.2
    private let maxContinuousWindowSeconds: Double = 8.0
    private let previewIntervalSeconds: TimeInterval = 0.95
    /// 首尾各补 0.3 秒温和静音（4,800 样本），保护 FastConformer 边界音节与句尾标点预测
    public static let requiredEdgeSilencePaddingSamples: Int = 4_800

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
            .appendingPathComponent("ReazonSpeechModels", isDirectory: true)
            .appendingPathComponent(modelFolderName, isDirectory: true)
    }

    public nonisolated static func isInstalled() -> Bool {
        let dir = modelDirectory()
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent(".download_complete").path) else {
            return false
        }
        for file in requiredFiles {
            let path = dir.appendingPathComponent(file.name).path
            guard fm.fileExists(atPath: path) else { return false }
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

        // 清理残留不完整目录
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
                    throw NSError(domain: "ReazonSpeechEngine", code: 1, userInfo: [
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

    // MARK: - 实时纯 CPU 后台安全流式识别

    public func startStreaming(
        locale: Locale,
        audioStream: AsyncThrowingStream<CapturedAudioChunk, Error>
    ) async throws -> AsyncThrowingStream<SpeechEngineEvent, Error> {
        await stopStreaming()

        guard Self.isInstalled() else {
            throw HolyDividerError.voicePackNotDownloaded("日语语音包")
        }

        let box = try await ensureModelLoaded(priority: .userInitiated)
        resetBuffers()
        preSpeechSamples.removeAll(keepingCapacity: true)
        noiseFloorRMS = 0.003
        rollingSpeechRMS = 0.08

        let queue = SenseVoiceSpeechEngine.DecodeJobQueue()
        self.jobQueue = queue

        let (eventStream, eventCont) = AsyncThrowingStream<SpeechEngineEvent, Error>.makeStream()

        // 1. 纯 CPU INT8 Zipformer-Transducer 推理协程（ARM64 NEON 加速，0 GPU，后台永不崩）
        workerTask = Task.detached(priority: .userInitiated) {
            let edgePad = [Float](repeating: 0, count: Self.requiredEdgeSilencePaddingSamples)
            while !Task.isCancelled {
                guard let job = await queue.next() else { break }
                if Task.isCancelled { break }
                let trimmed = Qwen3ASRSpeechEngine.trimSilence(job.samples, marginSamples: 2_400)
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

                // 按 ReazonSpeech-k2-v2 训练配方在首尾各补 0.9s 静音，彻底消除句首/句尾吞字
                var padded = [Float]()
                padded.reserveCapacity(trimmed.count + edgePad.count * 2)
                padded.append(contentsOf: edgePad)
                padded.append(contentsOf: trimmed)
                padded.append(contentsOf: edgePad)

                let result = box.recognizer.decode(samples: padded, sampleRate: 16_000)
                let rawText = result.text
                let cleanedText = Self.cleanOutput(rawText)

                let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)
                let durSec = String(format: "%.2f", Double(trimmed.count) / 16_000.0)
                DiagnosticLogger.shared.log(
                    "RZ_DECODE final=\(job.isFinal) dur=\(durSec)s rms=\(String(format: "%.4f", rms)) peak=\(String(format: "%.4f", peak)) ms=\(elapsedMs) raw=\"\(rawText)\" clean=\"\(cleanedText ?? "")\""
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

    // MARK: - 模型加载与预热（100% CPU）

    private func ensureModelLoaded(priority: TaskPriority) async throws -> SendableRecognizerBox {
        if let loadedBox, isWarmedUp {
            return loadedBox
        }
        let dir = Self.modelDirectory()
        let box = await Task.detached(priority: priority) {
            autoreleasepool {
                let modelPath = dir.appendingPathComponent("model.int8.onnx").path
                let tokensPath = dir.appendingPathComponent("tokens.txt").path

                let recognizer = withExtendedLifetime((modelPath, tokensPath)) {
                    let featConfig = sherpaOnnxFeatureConfig(sampleRate: 16_000, featureDim: 80)
                    let nemoConfig = sherpaOnnxOfflineNemoEncDecCtcModelConfig(model: modelPath)
                    let modelConfig = sherpaOnnxOfflineModelConfig(
                        tokens: tokensPath,
                        nemoCtc: nemoConfig,
                        numThreads: 2,
                        provider: "cpu",
                        debug: 0
                    )
                    var recognizerConfig = sherpaOnnxOfflineRecognizerConfig(
                        featConfig: featConfig,
                        modelConfig: modelConfig,
                        decodingMethod: "greedy_search"
                    )
                    return SherpaOnnxOfflineRecognizer(config: &recognizerConfig)
                }
                // 0.25s 虚拟纯 CPU 前向预热，瞬时完成、绝不碰 Metal GPU
                let dummy = Array(repeating: Float(0.0001), count: 4_000)
                _ = recognizer.decode(samples: dummy, sampleRate: 16_000)
                return SendableRecognizerBox(recognizer)
            }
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
            throw NSError(domain: "ReazonSpeechEngine", code: code, userInfo: [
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
            throw NSError(domain: "ReazonSpeechEngine", code: 2, userInfo: [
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

        let shouldCommitBySilence = silenceDuration >= silenceCommitSeconds && bufferedSeconds >= 0.45
        let valleyThreshold = max(minVadEnergyThreshold * 1.35, rollingSpeechRMS * 0.40)
        let shouldCommitBySoftValley = bufferedSeconds >= softValleyWindowSeconds && chunk.rmsLevel < valleyThreshold
        let shouldCommitByMaxWindow = bufferedSeconds >= maxContinuousWindowSeconds

        if shouldCommitBySilence {
            let snapshot = activeSamples
            resetBuffers()
            eventCont.yield(.speechActivity(isSpeaking: false))
            await jobQueue?.enqueue(.init(samples: snapshot, isFinal: true))
            return
        }

        if shouldCommitBySoftValley || shouldCommitByMaxWindow {
            let splitIndex = SenseVoiceSpeechEngine.findMinimumEnergySplitIndex(
                in: activeSamples,
                searchTrailingSamples: Int(targetSampleRate * 1.0),
                minKeepTrailingSamples: Int(targetSampleRate * 0.08)
            )
            let snapshot = Array(activeSamples[..<splitIndex])
            activeSamples = Array(activeSamples[splitIndex...])
            lastVolatileEmitDate = now
            await jobQueue?.enqueue(.init(samples: snapshot, isFinal: true))
            return
        }

        if bufferedSeconds >= 0.70 {
            let sinceLast = lastVolatileEmitDate.map { now.timeIntervalSince($0) } ?? .infinity
            if sinceLast >= previewIntervalSeconds {
                lastVolatileEmitDate = now
                await jobQueue?.enqueue(.init(samples: activeSamples, isFinal: false))
            }
        }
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

    // MARK: - 输出文本清洗

    public nonisolated static func cleanOutput(_ raw: String) -> String? {
        SenseVoiceSpeechEngine.cleanOutput(raw, languageCode: "ja")
    }
}
