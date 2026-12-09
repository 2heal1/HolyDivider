import Foundation
import Hub
import MLX
import MLXFast
import MLXNN
import Tokenizers

// MARK: - HunYuanDenseV1 (HY-MT1.5-1.8B) 纯 Swift MLX 实现（严格对齐 mlx-lm hunyuan_v1_dense）

private struct HunYuanMTConfig: Decodable, Sendable {
    struct RopeScaling: Decodable, Sendable {
        let alpha: Float?
    }
    struct QuantConfig: Decodable, Sendable {
        let groupSize: Int
        let bits: Int
        enum CodingKeys: String, CodingKey {
            case groupSize = "group_size"
            case bits
        }
    }

    let hiddenSize: Int
    let intermediateSize: Int
    let numHiddenLayers: Int
    let numAttentionHeads: Int
    let numKeyValueHeads: Int
    let headDim: Int?
    let vocabSize: Int
    let rmsNormEps: Float
    let ropeTheta: Float
    let ropeScaling: RopeScaling?
    let useQkNorm: Bool?
    let tieWordEmbeddings: Bool?
    let quantization: QuantConfig?

    enum CodingKeys: String, CodingKey {
        case hiddenSize = "hidden_size"
        case intermediateSize = "intermediate_size"
        case numHiddenLayers = "num_hidden_layers"
        case numAttentionHeads = "num_attention_heads"
        case numKeyValueHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case vocabSize = "vocab_size"
        case rmsNormEps = "rms_norm_eps"
        case ropeTheta = "rope_theta"
        case ropeScaling = "rope_scaling"
        case useQkNorm = "use_qk_norm"
        case tieWordEmbeddings = "tie_word_embeddings"
        case quantization
    }
}

private final class HYKVCache {
    var keys: MLXArray?
    var values: MLXArray?
    var offset: Int = 0

    func update(keys newKeys: MLXArray, values newValues: MLXArray) -> (MLXArray, MLXArray) {
        if let existingK = keys, let existingV = values {
            keys = MLX.concatenated([existingK, newKeys], axis: 2)
            values = MLX.concatenated([existingV, newValues], axis: 2)
        } else {
            keys = newKeys
            values = newValues
        }
        offset += newKeys.shape[2]
        return (keys!, values!)
    }
}

private final class HYAttention: Module {
    let nHeads: Int
    let nKVHeads: Int
    let headDim: Int
    let scale: Float
    let useQKNorm: Bool
    let ropeFreqs: MLXArray

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "query_layernorm") var queryLayerNorm: RMSNorm?
    @ModuleInfo(key: "key_layernorm") var keyLayerNorm: RMSNorm?

    init(_ cfg: HunYuanMTConfig) {
        let dim = cfg.hiddenSize
        self.nHeads = cfg.numAttentionHeads
        self.nKVHeads = cfg.numKeyValueHeads
        self.headDim = cfg.headDim ?? (dim / cfg.numAttentionHeads)
        self.scale = 1.0 / sqrt(Float(self.headDim))
        self.useQKNorm = cfg.useQkNorm ?? true

        self._qProj.wrappedValue = Linear(dim, nHeads * headDim, bias: false)
        self._kProj.wrappedValue = Linear(dim, nKVHeads * headDim, bias: false)
        self._vProj.wrappedValue = Linear(dim, nKVHeads * headDim, bias: false)
        self._oProj.wrappedValue = Linear(nHeads * headDim, dim, bias: false)

        if self.useQKNorm {
            self._queryLayerNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: cfg.rmsNormEps)
            self._keyLayerNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: cfg.rmsNormEps)
        } else {
            self._queryLayerNorm.wrappedValue = nil
            self._keyLayerNorm.wrappedValue = nil
        }

        // DynamicNTKAlphaRoPE: base = rope_theta * alpha^(dims / (dims - 2))
        let alpha = Double(cfg.ropeScaling?.alpha ?? 1.0)
        let hd = self.headDim
        let dims = Double(hd)
        let effectiveBase = Double(cfg.ropeTheta) * pow(alpha, dims / (dims - 2.0))
        let exponents = (0..<(hd / 2)).map { Float(2 * $0) / Float(hd) }
        let freqValues = exponents.map { Float(pow(effectiveBase, Double($0))) }
        self.ropeFreqs = MLXArray(freqValues)
    }

    func callAsFunction(_ x: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode, cache: HYKVCache) -> MLXArray {
        let b = x.shape[0]
        let l = x.shape[1]

        var queries = qProj(x).reshaped([b, l, nHeads, headDim]).transposed(0, 2, 1, 3)
        var keys = kProj(x).reshaped([b, l, nKVHeads, headDim]).transposed(0, 2, 1, 3)
        var values = vProj(x).reshaped([b, l, nKVHeads, headDim]).transposed(0, 2, 1, 3)

        // 严格对齐 mlx-lm hunyuan_v1_dense：先 RoPE，再 QK RMSNorm
        queries = MLXFast.RoPE(
            queries,
            dimensions: headDim,
            traditional: false,
            base: nil,
            scale: 1.0,
            offset: cache.offset,
            freqs: ropeFreqs
        )
        keys = MLXFast.RoPE(
            keys,
            dimensions: headDim,
            traditional: false,
            base: nil,
            scale: 1.0,
            offset: cache.offset,
            freqs: ropeFreqs
        )

        if useQKNorm, let qNorm = queryLayerNorm, let kNorm = keyLayerNorm {
            queries = qNorm(queries)
            keys = kNorm(keys)
        }

        (keys, values) = cache.update(keys: keys, values: values)

        let attnOut = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: scale,
            mask: mask
        )
        let merged = attnOut.transposed(0, 2, 1, 3).reshaped([b, l, nHeads * headDim])
        return oProj(merged)
    }
}

private final class HYMLP: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(_ cfg: HunYuanMTConfig) {
        self._gateProj.wrappedValue = Linear(cfg.hiddenSize, cfg.intermediateSize, bias: false)
        self._upProj.wrappedValue = Linear(cfg.hiddenSize, cfg.intermediateSize, bias: false)
        self._downProj.wrappedValue = Linear(cfg.intermediateSize, cfg.hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

private final class HYTransformerBlock: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: HYAttention
    @ModuleInfo(key: "mlp") var mlp: HYMLP
    @ModuleInfo(key: "input_layernorm") var inputLayerNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayerNorm: RMSNorm

    init(_ cfg: HunYuanMTConfig) {
        self._selfAttn.wrappedValue = HYAttention(cfg)
        self._mlp.wrappedValue = HYMLP(cfg)
        self._inputLayerNorm.wrappedValue = RMSNorm(dimensions: cfg.hiddenSize, eps: cfg.rmsNormEps)
        self._postAttentionLayerNorm.wrappedValue = RMSNorm(dimensions: cfg.hiddenSize, eps: cfg.rmsNormEps)
    }

    func callAsFunction(_ x: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode, cache: HYKVCache) -> MLXArray {
        let h = x + selfAttn(inputLayerNorm(x), mask: mask, cache: cache)
        return h + mlp(postAttentionLayerNorm(h))
    }
}

private final class HYBackbone: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [HYTransformerBlock]
    @ModuleInfo(key: "norm") var norm: RMSNorm

    init(_ cfg: HunYuanMTConfig) {
        self._embedTokens.wrappedValue = Embedding(embeddingCount: cfg.vocabSize, dimensions: cfg.hiddenSize)
        self._layers.wrappedValue = (0..<cfg.numHiddenLayers).map { _ in HYTransformerBlock(cfg) }
        self._norm.wrappedValue = RMSNorm(dimensions: cfg.hiddenSize, eps: cfg.rmsNormEps)
    }

    func callAsFunction(_ tokens: MLXArray, caches: [HYKVCache]) -> MLXArray {
        var h = embedTokens(tokens)
        let mask: MLXFast.ScaledDotProductAttentionMaskMode = h.shape[1] > 1 ? .causal : .none
        for (idx, layer) in layers.enumerated() {
            h = layer(h, mask: mask, cache: caches[idx])
        }
        return norm(h)
    }
}

private final class HunYuanMTModel: Module {
    let config: HunYuanMTConfig
    @ModuleInfo(key: "model") var model: HYBackbone

    init(_ cfg: HunYuanMTConfig) {
        self.config = cfg
        self._model.wrappedValue = HYBackbone(cfg)
    }

    func callAsFunction(_ tokens: MLXArray, caches: [HYKVCache]) -> MLXArray {
        let hidden = model(tokens, caches: caches)
        return model.embedTokens.asLinear(hidden)
    }

    static func load(from directory: URL) throws -> HunYuanMTModel {
        let cfgData = try Data(contentsOf: directory.appendingPathComponent("config.json"))
        let cfg = try JSONDecoder().decode(HunYuanMTConfig.self, from: cfgData)
        let instance = HunYuanMTModel(cfg)

        let weights = try MLX.loadArrays(url: directory.appendingPathComponent("model.safetensors"))
        if let q = cfg.quantization {
            quantize(model: instance, groupSize: q.groupSize, bits: q.bits) { path, _ in
                weights["\(path).scales"] != nil
            }
        }
        try instance.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
        instance.train(false)
        eval(instance)
        return instance
    }
}

// MARK: - 腾讯混元 HY-MT1.5-1.8B (4-bit MLX) 端侧专业上下文意译引擎（macOS 专属）

/// 基于腾讯开源 HY-MT1.5-1.8B-4bit (~970 MB) 的端侧专业字幕意译引擎
/// - 专为 macOS 高精定稿打造：支持官方原生上下文翻译模板（携带前 2-3 句语境），把韩/日/英口语意译为自然流畅的字幕组级中文
/// - 预览阶段继续由 Apple TranslationSession 30ms 秒出，定稿由本引擎在 ~120-250ms 内完成自然意译
public actor HunyuanMTTranslationEngine {
    private final class LoadedBundle: @unchecked Sendable {
        let model: HunYuanMTModel
        let tokenizer: any Tokenizer
        init(model: HunYuanMTModel, tokenizer: any Tokenizer) {
            self.model = model
            self.tokenizer = tokenizer
        }
    }

    public static let repoIDString = "mlx-community/HY-MT1.5-1.8B-4bit"
    public static let modelFolderName = "mlx-community__HY-MT1.5-1.8B-4bit"

    private static let bosTokenID: Int32 = 120_000
    private static let userTokenID: Int32 = 120_006
    private static let assistantTokenID: Int32 = 120_007
    private static let eosTokenIDs: Set<Int> = [120_020, 120_001]

    private static let requiredFiles: [(name: String, weight: Double)] = [
        ("model.safetensors", 0.985),
        ("tokenizer.json", 0.010),
        ("tokenizer_config.json", 0.002),
        ("config.json", 0.001),
        ("special_tokens_map.json", 0.001),
        ("generation_config.json", 0.001)
    ]

    private var downloadEndpoint: ModelDownloadEndpoint = .hfMirror
    private var loadedBundle: LoadedBundle?
    private var isWarmedUp: Bool = false

    public init() {}

    public func configure(endpoint: ModelDownloadEndpoint) {
        self.downloadEndpoint = endpoint
    }

    public nonisolated static func modelDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("HolyDivider", isDirectory: true)
            .appendingPathComponent("HYMTModels", isDirectory: true)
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

    public func downloadAndPrepare(
        endpoint: ModelDownloadEndpoint,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        self.downloadEndpoint = endpoint
        let targetDir = Self.modelDirectory()
        let fm = FileManager.default

        if Self.isInstalled() {
            onProgress(0.92)
            _ = try await ensureLoaded(priority: .userInitiated)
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
                    throw NSError(domain: "HunyuanMTTranslationEngine", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "无效的模型下载地址：\(urlString)"
                    ])
                }

                let dstURL = targetDir.appendingPathComponent(item.name)
                let baseWeight = completedWeight
                let itemWeight = item.weight
                try await downloadFile(from: url, to: dstURL, session: session) { fileFraction in
                    let total = 0.02 + (baseWeight + itemWeight * fileFraction) * 0.90
                    onProgress(min(0.92, max(0.02, total)))
                }
                completedWeight += item.weight
            }

            try Data("ok".utf8).write(to: targetDir.appendingPathComponent(".download_complete"), options: .atomic)
        } catch {
            try? fm.removeItem(at: targetDir)
            throw error
        }

        onProgress(0.93)
        _ = try await ensureLoaded(priority: .userInitiated)
        onProgress(1.0)
    }

    public func deleteModel() async throws {
        loadedBundle = nil
        isWarmedUp = false
        let dir = Self.modelDirectory()
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    public func prewarmIfInstalled(priority: TaskPriority = .utility) async {
        guard Self.isInstalled() else { return }
        _ = try? await ensureLoaded(priority: priority)
    }

    /// 基于官方上下文提示词执行自然意译（Metal GPU 异步流水线，单句 ~120-250ms）
    public func translate(
        text: String,
        pair: LanguagePair,
        contextHistory: [SubtitleSegment]
    ) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let bundle = try await ensureLoaded(priority: .userInitiated)
        let promptText = Self.buildOfficialPrompt(
            sourceText: trimmed,
            pair: pair,
            contextHistory: contextHistory
        )

        return try await Task.detached(priority: .userInitiated) {
            Self.runGreedyGenerate(promptText: promptText, bundle: bundle, maxNewTokens: 96)
        }.value
    }

    // MARK: - 内部加载与 Metal GPU 异步流水线推理

    private func ensureLoaded(priority: TaskPriority) async throws -> LoadedBundle {
        if let loadedBundle, isWarmedUp {
            return loadedBundle
        }
        let dir = Self.modelDirectory()
        let bundle = try await Task.detached(priority: priority) {
            Memory.cacheLimit = 512 * 1024 * 1024
            let model = try HunYuanMTModel.load(from: dir)
            let configLoader = LanguageModelConfigurationFromHub(modelFolder: dir)
            guard let tokCfg = try await configLoader.tokenizerConfig else {
                throw NSError(domain: "HunyuanMTTranslationEngine", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "缺少 tokenizer_config.json"
                ])
            }
            let tokData = try await configLoader.tokenizerData
            let tokenizer = try AutoTokenizer.from(tokenizerConfig: tokCfg, tokenizerData: tokData)
            let loaded = LoadedBundle(model: model, tokenizer: tokenizer)
            // 轻量预热 Metal Shader，避免首句冷启动
            _ = Self.runGreedyGenerate(
                promptText: "将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释：\n\n안녕하세요.",
                bundle: loaded,
                maxNewTokens: 8
            )
            return loaded
        }.value
        self.loadedBundle = bundle
        self.isWarmedUp = true
        return bundle
    }

    private nonisolated static func runGreedyGenerate(
        promptText: String,
        bundle: LoadedBundle,
        maxNewTokens: Int
    ) -> String {
        let bodyTokens = bundle.tokenizer.encode(text: promptText, addSpecialTokens: false).map(Int32.init)
        var inputIDs: [Int32] = [bosTokenID, userTokenID]
        inputIDs.append(contentsOf: bodyTokens)
        inputIDs.append(assistantTokenID)

        let caches = (0..<bundle.model.config.numHiddenLayers).map { _ in HYKVCache() }
        let promptArray = MLXArray(inputIDs).expandedDimensions(axis: 0)

        // Prefill
        let firstLogits = bundle.model(promptArray, caches: caches)[0, -1, 0...]
        var nextTokenArray = argMax(firstLogits, axis: -1)
        asyncEval(nextTokenArray)

        var generated: [Int] = []
        generated.reserveCapacity(maxNewTokens)

        for _ in 0..<maxNewTokens {
            let tokenID = Int(nextTokenArray.item(Int32.self))
            if eosTokenIDs.contains(tokenID) {
                break
            }
            generated.append(tokenID)

            // 提前启动下一步 GPU 前向与当前 CPU token 收集并行
            let stepInput = MLXArray([Int32(tokenID)]).reshaped([1, 1])
            let stepLogits = bundle.model(stepInput, caches: caches)[0, -1, 0...]
            nextTokenArray = argMax(stepLogits, axis: -1)
            asyncEval(nextTokenArray)
        }

        let decoded = bundle.tokenizer.decode(tokens: generated, skipSpecialTokens: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 若偶发多行输出，仅保留首行有效译文
        if let firstLine = decoded.split(whereSeparator: \.isNewline).first {
            return String(firstLine).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return decoded
    }

    /// 腾讯 HY-MT1.5 官方上下文翻译提示词模板（携带最近 25 秒内前 2-3 句原文）
    public nonisolated static func buildOfficialPrompt(
        sourceText: String,
        pair: LanguagePair,
        contextHistory: [SubtitleSegment],
        now: Date = Date()
    ) -> String {
        let targetLangName = pair.target.id == SupportedLanguage.chineseTraditional.id ? "繁体中文" : "中文"
        let recentContexts = contextHistory
            .suffix(3)
            .filter {
                $0.sourceLocaleIdentifier == pair.source.speechLocaleIdentifier
                    && now.timeIntervalSince($0.timestamp) <= 25.0
                    && !$0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .map { $0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines) }

        if recentContexts.isEmpty {
            return "将以下文本翻译为\(targetLangName)，注意只需要输出翻译后的结果，不要额外解释：\n\n\(sourceText)"
        } else {
            let contextBlock = recentContexts.joined(separator: "\n")
            return "\(contextBlock)\n参考上面的信息，把下面的文本翻译成\(targetLangName)，注意不需要翻译上文，也不要额外解释：\n\(sourceText)"
        }
    }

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
            throw NSError(domain: "HunyuanMTTranslationEngine", code: code, userInfo: [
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
            throw NSError(domain: "HunyuanMTTranslationEngine", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "下载的文件为空：\(destinationURL.lastPathComponent)"
            ])
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tmpURL, to: destinationURL)
        onProgress(1.0)
    }
}
