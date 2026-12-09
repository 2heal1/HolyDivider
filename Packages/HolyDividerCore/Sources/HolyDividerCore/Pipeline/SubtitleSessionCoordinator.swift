import Foundation
import Observation

/// 跨端实时字幕会话总控：按语种自动路由最优离线引擎（EN 用 Apple 原生，JA 用 Qwen3 0.6B，KO 用 Qwen3 1.7B）
@MainActor
@Observable
public final class SubtitleSessionCoordinator {
    public var phase: SessionPhase = .idle
    public var languagePair: LanguagePair {
        didSet { persistPreferences() }
    }
    public var selectedSource: AudioSourceDescriptor = .systemWideDefault
    public var availableSources: [AudioSourceDescriptor] = [
        .systemWideDefault,
        .microphoneDefault
    ]

    public var downloadEndpoint: ModelDownloadEndpoint {
        didSet { persistPreferences() }
    }
    public var qwenASRModelStatus: OfflineModelStatus = .needsDownload
    public var qwenASRInstalledSizeMB: Int?
    public var hyMTModelStatus: OfflineModelStatus = .needsDownload
    public var hyMTInstalledSizeMB: Int?

    /// 翻译引擎：Apple 原生毫秒级离线翻译（高精 / 极速）
    public var mtEngineKind: MTEngineKind {
        didSet { persistPreferences() }
    }

    public var assetReadiness: OfflineAssetReadiness = .initial
    public var localModels: [LocalModelEntry] = []
    public var lastAutoCleanedMB: Int = 0
    public var isPollingTranslationDownload: Bool = false
    public var isPrewarmingInBackground: Bool = false
    public var isEngineWarmedUp: Bool = false
    public var activeSubtitle: ActiveSubtitleState = .empty
    public var history: [SubtitleSegment] = []
    public var audioLevel: Float = 0
    public var appearance: OverlayAppearanceConfig {
        didSet { persistPreferences() }
    }
    public var translationDownloadTriggerCount: Int = 0

    /// 当前语种自动匹配的语音引擎（无需用户手动挑选）
    public var asrEngineKind: ASREngineKind {
        languagePair.optimalASREngine
    }

    /// 日/韩语唯一对应的按需语音包；英语为 nil
    public var requiredQwenVariant: Qwen3ASRModelVariant? {
        languagePair.requiredQwenVariant
    }

    private let audioCapturer: any AudioCaptureProvider
    private let appleSpeechEngine: any SpeechTranscriberEngine
    private let qwenASREngine: Qwen3ASRSpeechEngine
    private let cohereEngine: CohereTranscribe2SpeechEngine
    private let senseVoiceEngine: SenseVoiceSpeechEngine
    private let reazonSpeechEngine: ReazonSpeechEngine
    private let translationEngine: any TranslationEngine
    private let hunyuanMTEngine: HunyuanMTTranslationEngine
    private let defaults: UserDefaults
    private var stabilizer = StreamStabilizer()

    private var pipelineTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var volatileTranslationTask: Task<Void, Never>?
    private var translationPollTask: Task<Void, Never>?
    private var qwenDownloadTask: Task<Void, Never>?
    private var hyMTDownloadTask: Task<Void, Never>?
    private var finalizationTasks: [Task<Void, Never>] = []

    private var lastTranslatedVolatileKey: (source: String, pair: LanguagePair, mode: MTEngineKind)?
    private var lastTranslatedVolatileResult: String?

    private let maxHistoryCount = 400

    private enum PrefKeys {
        static let languagePair = "HolyDivider.Pref.LanguagePair"
        static let appearance = "HolyDivider.Pref.OverlayAppearance"
        static let downloadEndpoint = "HolyDivider.Pref.DownloadEndpoint"
        static let mtEngine = "HolyDivider.Pref.MTEngineV2"
    }

    public init(
        audioCapturer: any AudioCaptureProvider,
        appleSpeechEngine: any SpeechTranscriberEngine = AppleSpeechEngine(),
        qwenASREngine: Qwen3ASRSpeechEngine = Qwen3ASRSpeechEngine(),
        cohereEngine: CohereTranscribe2SpeechEngine = CohereTranscribe2SpeechEngine(),
        senseVoiceEngine: SenseVoiceSpeechEngine = SenseVoiceSpeechEngine(),
        reazonSpeechEngine: ReazonSpeechEngine = ReazonSpeechEngine(),
        translationEngine: any TranslationEngine = AppleTranslationEngine(),
        hunyuanMTEngine: HunyuanMTTranslationEngine = HunyuanMTTranslationEngine(),
        defaults: UserDefaults = .standard
    ) {
        self.audioCapturer = audioCapturer
        self.appleSpeechEngine = appleSpeechEngine
        self.qwenASREngine = qwenASREngine
        self.cohereEngine = cohereEngine
        self.senseVoiceEngine = senseVoiceEngine
        self.reazonSpeechEngine = reazonSpeechEngine
        self.translationEngine = translationEngine
        self.hunyuanMTEngine = hunyuanMTEngine
        self.defaults = defaults

        let savedPair = Self.load(LanguagePair.self, key: PrefKeys.languagePair, from: defaults)
        if let savedPair, LanguagePair.quickPresets.contains(savedPair) {
            self.languagePair = savedPair
        } else {
            self.languagePair = .englishToChinese
        }

        self.appearance = Self.load(OverlayAppearanceConfig.self, key: PrefKeys.appearance, from: defaults) ?? .default
        self.downloadEndpoint = Self.load(ModelDownloadEndpoint.self, key: PrefKeys.downloadEndpoint, from: defaults) ?? .hfMirror
        // 统一采用「预览极速 + 定稿高精」自动混排策略，不再暴露多余手动选项
        self.mtEngineKind = .appleHighFidelity
    }

    private var activeSpeechEngine: any SpeechTranscriberEngine {
        switch asrEngineKind {
        case .appleSpeechAnalyzer: return appleSpeechEngine
        case .qwen3ASR: return qwenASREngine
        case .cohereTranscribe2: return cohereEngine
        case .senseVoiceCPU: return senseVoiceEngine
        case .reazonSpeechCPU: return reazonSpeechEngine
        }
    }

    // MARK: - 本地模型存储扫描与过期自动清理

    /// 启动时自动清理当前平台已过期/不再使用的旧模型，并刷新本地模型清单
    public func performStartupStorageMaintenance() async {
        let freed = LocalModelStorageManager.cleanObsoleteModels()
        if freed > 0 {
            lastAutoCleanedMB = freed
        }
        refreshLocalModels()
    }

    public func refreshLocalModels() {
        localModels = LocalModelStorageManager.scanAllModels()
    }

    public func deleteLocalModel(_ entry: LocalModelEntry) async {
        if !entry.isObsolete && phase.isActive {
            await stop()
        }
        do {
            if entry.category == "HYMTModels" {
                try await hunyuanMTEngine.deleteModel()
                refreshHYMTModelStatus()
            } else if entry.category == "CohereModels" {
                try await cohereEngine.deleteModel()
            } else if entry.category == "ReazonSpeechModels" {
                try await reazonSpeechEngine.deleteModel()
            } else if entry.category == "SenseVoiceModels" {
                try await senseVoiceEngine.deleteModel()
            } else if entry.category == "QwenASRModels", !entry.isObsolete, let variant = requiredQwenVariant {
                try await qwenASREngine.deleteModel(variant)
            } else {
                try LocalModelStorageManager.deleteEntry(entry)
            }
            isEngineWarmedUp = false
            refreshLocalModels()
            await refreshAssetReadiness()
        } catch {
            phase = .error("清除本地模型失败：\(error.localizedDescription)")
        }
    }

    public func cleanObsoleteLocalModels() {
        let freed = LocalModelStorageManager.cleanObsoleteModels()
        if freed > 0 {
            lastAutoCleanedMB = freed
        }
        refreshLocalModels()
    }

    // MARK: - 音源与离线模型状态检测

    public func refreshAudioSources() async {
        do {
            let sources = try await audioCapturer.availableSources()
            if !sources.isEmpty {
                availableSources = sources
                if !sources.contains(where: { $0.id == selectedSource.id }) {
                    selectedSource = sources.first ?? .systemWideDefault
                }
            }
        } catch {
            // 未授权录屏/系统录音权限前仍保留默认选项
        }
    }

    public func refreshQwenASRModelStatus() {
        guard let variant = requiredQwenVariant else {
            qwenASRModelStatus = .installed
            qwenASRInstalledSizeMB = nil
            return
        }
        if case .downloading = qwenASRModelStatus { return }
        if asrEngineKind == .cohereTranscribe2 {
            if CohereTranscribe2SpeechEngine.isInstalled() {
                qwenASRModelStatus = .installed
                qwenASRInstalledSizeMB = CohereTranscribe2SpeechEngine.installedDiskSizeMB()
            } else {
                qwenASRModelStatus = .needsDownload
                qwenASRInstalledSizeMB = nil
            }
        } else if asrEngineKind == .reazonSpeechCPU {
            if ReazonSpeechEngine.isInstalled() {
                qwenASRModelStatus = .installed
                qwenASRInstalledSizeMB = ReazonSpeechEngine.installedDiskSizeMB()
            } else {
                qwenASRModelStatus = .needsDownload
                qwenASRInstalledSizeMB = nil
            }
        } else if asrEngineKind == .senseVoiceCPU {
            if SenseVoiceSpeechEngine.isInstalled() {
                qwenASRModelStatus = .installed
                qwenASRInstalledSizeMB = SenseVoiceSpeechEngine.installedDiskSizeMB()
            } else {
                qwenASRModelStatus = .needsDownload
                qwenASRInstalledSizeMB = nil
            }
        } else {
            if Qwen3ASRSpeechEngine.isVariantInstalled(variant) {
                qwenASRModelStatus = .installed
                qwenASRInstalledSizeMB = Qwen3ASRSpeechEngine.installedDiskSizeMB(for: variant)
            } else {
                qwenASRModelStatus = .needsDownload
                qwenASRInstalledSizeMB = nil
            }
        }
    }

    public func refreshHYMTModelStatus() {
        if case .downloading = hyMTModelStatus { return }
        if HunyuanMTTranslationEngine.isInstalled() {
            hyMTModelStatus = .installed
            hyMTInstalledSizeMB = HunyuanMTTranslationEngine.installedDiskSizeMB()
        } else {
            hyMTModelStatus = .needsDownload
            hyMTInstalledSizeMB = nil
        }
    }

    public func downloadHYMTModel() async {
        guard hyMTDownloadTask == nil else { return }
        let endpoint = downloadEndpoint
        if case .error = phase { phase = .idle }
        hyMTModelStatus = .downloading(0.02)

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.hunyuanMTEngine.downloadAndPrepare(endpoint: endpoint) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.hyMTModelStatus = .downloading(max(0.02, min(1.0, progress)))
                    }
                }
                self.hyMTDownloadTask = nil
                self.hyMTModelStatus = .installed
                self.hyMTInstalledSizeMB = HunyuanMTTranslationEngine.installedDiskSizeMB()
                self.refreshLocalModels()
            } catch is CancellationError {
                self.hyMTDownloadTask = nil
                self.hyMTModelStatus = .needsDownload
            } catch {
                self.hyMTDownloadTask = nil
                self.hyMTModelStatus = .needsDownload
                self.phase = .error("意译增强模型下载失败（可切换下载源重试）：\(error.localizedDescription)")
            }
        }
        hyMTDownloadTask = task
        await task.value
    }

    public func cancelHYMTDownload() {
        hyMTDownloadTask?.cancel()
        hyMTDownloadTask = nil
        hyMTModelStatus = .needsDownload
    }

    public func deleteHYMTModel() async {
        do {
            try await hunyuanMTEngine.deleteModel()
            hyMTModelStatus = .needsDownload
            hyMTInstalledSizeMB = nil
            refreshLocalModels()
        } catch {
            phase = .error("删除意译增强模型失败：\(error.localizedDescription)")
        }
    }

    public func refreshAssetReadiness() async {
        refreshHYMTModelStatus()
        await hunyuanMTEngine.configure(endpoint: downloadEndpoint)
        if asrEngineKind == .cohereTranscribe2 {
            await cohereEngine.configure(endpoint: downloadEndpoint)
        } else if asrEngineKind == .reazonSpeechCPU {
            await reazonSpeechEngine.configure(endpoint: downloadEndpoint)
        } else if asrEngineKind == .senseVoiceCPU {
            await senseVoiceEngine.configure(endpoint: downloadEndpoint)
        } else if let variant = requiredQwenVariant {
            await qwenASREngine.configure(variant: variant, endpoint: downloadEndpoint)
        }
        refreshQwenASRModelStatus()

        let pair = languagePair
        let speechStatus: OfflineModelStatus
        switch pair.optimalASREngine {
        case .qwen3ASR, .cohereTranscribe2, .senseVoiceCPU, .reazonSpeechCPU:
            speechStatus = qwenASRModelStatus
        case .appleSpeechAnalyzer:
            speechStatus = await appleSpeechEngine.checkAssetStatus(for: pair.source.speechLocale)
        }

        let translationStatus = await translationEngine.checkAvailability(for: pair)
        guard pair == languagePair else { return }

        assetReadiness = OfflineAssetReadiness(
            speech: speechStatus,
            translation: translationStatus
        )
        if translationStatus.isReady {
            stopPollingTranslationDownload()
        }
    }

    public func downloadSpeechAssetIfNeeded() async {
        if requiredQwenVariant != nil {
            await downloadQwenASRModel()
            return
        }

        let locale = languagePair.source.speechLocale
        assetReadiness.speech = .downloading(0.05)
        do {
            try await appleSpeechEngine.installAsset(for: locale) { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.assetReadiness.speech = .downloading(max(0.05, min(1.0, progress)))
                }
            }
            await refreshAssetReadiness()
        } catch {
            phase = .error(error.localizedDescription)
            await refreshAssetReadiness()
        }
    }

    // MARK: - 日/韩语音包按需下载与删除管理

    public func downloadQwenASRModel() async {
        guard qwenDownloadTask == nil, let variant = requiredQwenVariant else { return }
        let endpoint = downloadEndpoint
        let engineKind = asrEngineKind

        if case .error = phase {
            phase = .idle
        }
        qwenASRModelStatus = .downloading(0.02)
        assetReadiness.speech = .downloading(0.02)

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                if engineKind == .cohereTranscribe2 {
                    try await self.cohereEngine.downloadAndPrepare(
                        endpoint: endpoint
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.asrEngineKind == .cohereTranscribe2 else { return }
                            let clamped = max(0.02, min(1.0, progress))
                            self.qwenASRModelStatus = .downloading(clamped)
                            self.assetReadiness.speech = .downloading(clamped)
                        }
                    }
                    self.qwenInstalledCleanupAndRefresh(sizeMB: CohereTranscribe2SpeechEngine.installedDiskSizeMB())
                } else if engineKind == .reazonSpeechCPU {
                    try await self.reazonSpeechEngine.downloadAndPrepare(
                        endpoint: endpoint
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.asrEngineKind == .reazonSpeechCPU else { return }
                            let clamped = max(0.02, min(1.0, progress))
                            self.qwenASRModelStatus = .downloading(clamped)
                            self.assetReadiness.speech = .downloading(clamped)
                        }
                    }
                    self.qwenInstalledCleanupAndRefresh(sizeMB: ReazonSpeechEngine.installedDiskSizeMB())
                } else if engineKind == .senseVoiceCPU {
                    try await self.senseVoiceEngine.downloadAndPrepare(
                        endpoint: endpoint
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.asrEngineKind == .senseVoiceCPU else { return }
                            let clamped = max(0.02, min(1.0, progress))
                            self.qwenASRModelStatus = .downloading(clamped)
                            self.assetReadiness.speech = .downloading(clamped)
                        }
                    }
                    self.qwenInstalledCleanupAndRefresh(sizeMB: SenseVoiceSpeechEngine.installedDiskSizeMB())
                } else {
                    try await self.qwenASREngine.downloadAndPrepare(
                        variant: variant,
                        endpoint: endpoint
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.requiredQwenVariant == variant else { return }
                            let clamped = max(0.02, min(1.0, progress))
                            self.qwenASRModelStatus = .downloading(clamped)
                            self.assetReadiness.speech = .downloading(clamped)
                        }
                    }
                    self.qwenInstalledCleanupAndRefresh(sizeMB: Qwen3ASRSpeechEngine.installedDiskSizeMB(for: variant))
                }
                await self.refreshAssetReadiness()
            } catch is CancellationError {
                self.qwenDownloadTask = nil
                self.qwenASRModelStatus = .needsDownload
                await self.refreshAssetReadiness()
            } catch {
                self.qwenDownloadTask = nil
                self.qwenASRModelStatus = .needsDownload
                self.phase = .error("\(variant.displayName)下载失败（可切换下载源重试）：\(error.localizedDescription)")
                await self.refreshAssetReadiness()
            }
        }
        qwenDownloadTask = task
        await task.value
    }

    private func qwenInstalledCleanupAndRefresh(sizeMB: Int?) {
        qwenDownloadTask = nil
        qwenASRModelStatus = .installed
        qwenASRInstalledSizeMB = sizeMB
        isEngineWarmedUp = true
        refreshLocalModels()
        if case .error = phase {
            phase = .idle
        }
    }

    public func cancelQwenASRDownload() {
        qwenDownloadTask?.cancel()
        qwenDownloadTask = nil
        qwenASRModelStatus = .needsDownload
        if requiredQwenVariant != nil {
            assetReadiness.speech = .needsDownload
        }
    }

    public func deleteCurrentQwenASRModel() async {
        guard let variant = requiredQwenVariant else { return }
        if phase.isActive {
            await stop()
        }
        do {
            if asrEngineKind == .cohereTranscribe2 {
                try await cohereEngine.deleteModel()
            } else if asrEngineKind == .reazonSpeechCPU {
                try await reazonSpeechEngine.deleteModel()
            } else if asrEngineKind == .senseVoiceCPU {
                try await senseVoiceEngine.deleteModel()
            } else {
                try await qwenASREngine.deleteModel(variant)
            }
            qwenASRModelStatus = .needsDownload
            qwenASRInstalledSizeMB = nil
            isEngineWarmedUp = false
            refreshLocalModels()
            await refreshAssetReadiness()
        } catch {
            phase = .error("删除\(variant.displayName)失败：\(error.localizedDescription)")
        }
    }

    public func requestSystemTranslationDownload() {
        translationDownloadTriggerCount += 1
        beginPollingTranslationDownload()
    }

    public func beginPollingTranslationDownload() {
        translationPollTask?.cancel()
        let targetPair = languagePair
        isPollingTranslationDownload = true

        translationPollTask = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    self?.isPollingTranslationDownload = false
                }
            }
            for _ in 0..<120 {
                if Task.isCancelled { return }
                guard let self, self.languagePair == targetPair else { return }

                let status = await self.translationEngine.checkAvailability(for: targetPair)
                if status.isReady {
                    self.assetReadiness.translation = .installed
                    if case .error(let msg) = self.phase, msg.contains("离线翻译包") {
                        self.phase = .idle
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(2500))
            }
        }
    }

    public func stopPollingTranslationDownload() {
        translationPollTask?.cancel()
        translationPollTask = nil
        isPollingTranslationDownload = false
    }

    // MARK: - 后台预热与启动 / 停止

    public func prewarmEnginesInBackground() {
        prewarmTask?.cancel()
        let currentPair = languagePair
        let currentMT = mtEngineKind
        let engineKind = currentPair.optimalASREngine
        let variant = currentPair.requiredQwenVariant
        let currentEndpoint = downloadEndpoint

        isEngineWarmedUp = false
        isPrewarmingInBackground = true

        prewarmTask = Task(priority: .utility) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    self?.isPrewarmingInBackground = false
                }
            }
            guard let self else { return }
            async let mtWarm: Void = self.translationEngine.warmUp(pair: currentPair, mode: currentMT)
            #if os(macOS)
            async let hyWarm: Void = self.hunyuanMTEngine.prewarmIfInstalled(priority: .utility)
            #endif
            if engineKind == .cohereTranscribe2 {
                await self.cohereEngine.configure(endpoint: currentEndpoint)
                await self.cohereEngine.prewarmIfInstalled(priority: .utility)
            } else if engineKind == .reazonSpeechCPU {
                await self.reazonSpeechEngine.configure(endpoint: currentEndpoint)
                await self.reazonSpeechEngine.prewarmIfInstalled(priority: .utility)
            } else if engineKind == .senseVoiceCPU {
                await self.senseVoiceEngine.configure(endpoint: currentEndpoint)
                await self.senseVoiceEngine.prewarmIfInstalled(priority: .utility)
            } else if let variant {
                await self.qwenASREngine.configure(variant: variant, endpoint: currentEndpoint)
                await self.qwenASREngine.prewarmIfInstalled(
                    locale: currentPair.source.speechLocale,
                    priority: .utility
                )
            }
            _ = await mtWarm
            #if os(macOS)
            _ = await hyWarm
            #endif
            if !Task.isCancelled && self.languagePair == currentPair {
                self.isEngineWarmedUp = true
            }
        }
    }

    public func toggleSession() async {
        if phase.isActive {
            await stop()
        } else {
            await start()
        }
    }

    public func start() async {
        await stop()
        prewarmTask?.cancel()
        prewarmTask = nil
        isPrewarmingInBackground = false

        if !assetReadiness.isFullyOfflineReady {
            phase = .preparingModels(progress: nil, message: "正在检查离线包…")
            await refreshAssetReadiness()
        }

        if let variant = requiredQwenVariant {
            if !qwenASRModelStatus.isReady {
                phase = .error("请先在左侧下载「\(variant.displayName)」后再开始。")
                return
            }
        } else {
            if assetReadiness.speech == .unsupported {
                phase = .error(HolyDividerError.unsupportedSpeechLocale(languagePair.source.displayName).localizedDescription)
                return
            }
            if assetReadiness.speech == .needsDownload {
                phase = .preparingModels(progress: 0.05, message: "正在下载离线语音包…")
                await downloadSpeechAssetIfNeeded()
                guard assetReadiness.speech.isReady else { return }
            }
        }

        if assetReadiness.translation == .unsupported {
            phase = .error(HolyDividerError.unsupportedTranslationPair(languagePair.badgeText).localizedDescription)
            return
        }

        if assetReadiness.translation == .needsDownload {
            phase = .error("请先完成「\(languagePair.badgeText)」离线翻译包下载。")
            requestSystemTranslationDownload()
            return
        }

        let currentSource = selectedSource
        let currentPair = languagePair
        let currentMTMode = mtEngineKind
        let variant = currentPair.requiredQwenVariant
        let endpoint = downloadEndpoint
        let speechEngineToRun = activeSpeechEngine

        phase = .preparingModels(progress: nil, message: "正在预热模型…")
        stabilizer.resetAll()
        activeSubtitle = .empty
        DiagnosticLogger.shared.resetForNewSession(
            header: "pair=\(currentPair.badgeText) asr=\(currentPair.optimalASREngine.rawValue) source=\(currentSource.kind.rawValue)"
        )

        pipelineTask = Task { [weak self] in
            guard let self else { return }
            do {
                // 阶段 1：严格先完成模型预热与翻译引擎唤醒
                async let mtWarm: Void = self.translationEngine.warmUp(pair: currentPair, mode: currentMTMode)
                #if os(macOS)
                async let hyWarm: Void = self.hunyuanMTEngine.prewarmIfInstalled(priority: .userInitiated)
                #endif
                if currentPair.optimalASREngine == .cohereTranscribe2 {
                    await self.cohereEngine.configure(endpoint: endpoint)
                    await self.cohereEngine.prewarmIfInstalled(priority: .userInitiated)
                } else if currentPair.optimalASREngine == .reazonSpeechCPU {
                    await self.reazonSpeechEngine.configure(endpoint: endpoint)
                    await self.reazonSpeechEngine.prewarmIfInstalled(priority: .userInitiated)
                } else if currentPair.optimalASREngine == .senseVoiceCPU {
                    await self.senseVoiceEngine.configure(endpoint: endpoint)
                    await self.senseVoiceEngine.prewarmIfInstalled(priority: .userInitiated)
                } else if let variant {
                    await self.qwenASREngine.configure(variant: variant, endpoint: endpoint)
                    await self.qwenASREngine.prewarmIfInstalled(
                        locale: currentPair.source.speechLocale,
                        priority: .userInitiated
                    )
                }
                _ = await mtWarm
                #if os(macOS)
                _ = await hyWarm
                #endif
                if Task.isCancelled { return }
                self.isEngineWarmedUp = true

                // 阶段 2：连接音频流
                self.phase = .preparingModels(progress: nil, message: "正在连接音频…")

                let rawAudioStream = try await self.audioCapturer.startCapture(source: currentSource)
                let (forwardedAudioStream, audioCont) = AsyncThrowingStream<CapturedAudioChunk, Error>.makeStream(
                    bufferingPolicy: .bufferingNewest(32)
                )

                let meterTask = Task {
                    do {
                        for try await chunk in rawAudioStream {
                            if Task.isCancelled { break }
                            let smoothed = min(1.0, max(0.0, chunk.rmsLevel * 3.5))
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                self.audioLevel = self.audioLevel * 0.65 + smoothed * 0.35
                            }
                            audioCont.yield(chunk)
                        }
                        audioCont.finish()
                    } catch {
                        audioCont.finish(throwing: error)
                    }
                }
                defer { meterTask.cancel() }

                let speechEvents = try await speechEngineToRun.startStreaming(
                    locale: currentPair.source.speechLocale,
                    audioStream: forwardedAudioStream
                )

                // 阶段 3：全部就绪，正式进入等待音频态
                self.phase = .listening

                for try await event in speechEvents {
                    if Task.isCancelled { break }
                    self.handleSpeechEvent(event, pair: currentPair, mtMode: currentMTMode)
                }

                if !Task.isCancelled {
                    self.phase = .idle
                }
            } catch is CancellationError {
                // 正常取消
            } catch {
                self.phase = .error(error.localizedDescription)
            }
        }
    }

    public func stop() async {
        pipelineTask?.cancel()
        pipelineTask = nil
        volatileTranslationTask?.cancel()
        volatileTranslationTask = nil
        for task in finalizationTasks {
            task.cancel()
        }
        finalizationTasks.removeAll()

        await appleSpeechEngine.stopStreaming()
        await qwenASREngine.stopStreaming()
        await cohereEngine.stopStreaming()
        await senseVoiceEngine.stopStreaming()
        await reazonSpeechEngine.stopStreaming()
        await audioCapturer.stopCapture()

        audioLevel = 0
        activeSubtitle.isSpeechDetected = false
        activeSubtitle.isTranslating = false
        if case .error = phase {
            // 保留错误提示直到用户再次启动
        } else {
            phase = .idle
        }
    }

    // MARK: - 动态切换配置

    public func selectLanguagePair(_ newPair: LanguagePair) async {
        guard newPair != languagePair else { return }
        let wasActive = phase.isActive
        if wasActive { await stop() }
        stopPollingTranslationDownload()
        languagePair = newPair
        isEngineWarmedUp = false
        await translationEngine.resetCache()
        await refreshAssetReadiness()
        if wasActive && assetReadiness.isFullyOfflineReady {
            await start()
        } else if assetReadiness.isFullyOfflineReady {
            prewarmEnginesInBackground()
        }
    }

    public func selectAudioSource(_ source: AudioSourceDescriptor) async {
        guard source.id != selectedSource.id else { return }
        let wasActive = phase.isActive
        selectedSource = source
        if wasActive {
            await start()
        }
    }

    public func clearTranscript() {
        history.removeAll()
        activeSubtitle = .empty
        stabilizer.resetAll()
    }

    public func formattedTranscriptText() -> String {
        Self.formatPlainTranscript(history)
    }

    public func formattedSRTText() -> String {
        Self.formatSRT(history)
    }

    public nonisolated static func formatPlainTranscript(_ segments: [SubtitleSegment]) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return segments.map { item in
            "[\(formatter.string(from: item.timestamp))]\n\(item.sourceText)\n\(item.translatedText)"
        }.joined(separator: "\n\n")
    }

    public nonisolated static func formatSRT(_ segments: [SubtitleSegment]) -> String {
        guard let origin = segments.first?.timestamp else { return "" }
        return segments.enumerated().map { index, item in
            let startSec = max(0, item.timestamp.timeIntervalSince(origin))
            let nextStart = (index + 1 < segments.count)
                ? max(startSec + 0.8, segments[index + 1].timestamp.timeIntervalSince(origin))
                : startSec + 3.0
            let endSec = min(nextStart, startSec + 6.0)
            return """
            \(index + 1)
            \(srtTimestamp(startSec)) --> \(srtTimestamp(endSec))
            \(item.translatedText)
            \(item.sourceText)
            """
        }.joined(separator: "\n\n")
    }

    private nonisolated static func srtTimestamp(_ seconds: TimeInterval) -> String {
        let totalMillis = max(0, Int((seconds * 1000).rounded()))
        let hours = totalMillis / 3_600_000
        let minutes = (totalMillis % 3_600_000) / 60_000
        let secs = (totalMillis % 60_000) / 1000
        let millis = totalMillis % 1000
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, secs, millis)
    }

    // MARK: - 流式识别与毫秒级离线翻译调度

    private func handleSpeechEvent(
        _ event: SpeechEngineEvent,
        pair: LanguagePair,
        mtMode: MTEngineKind
    ) {
        switch event {
        case .speechActivity(let isSpeaking):
            activeSubtitle.isSpeechDetected = isSpeaking

        case .transcription(let text, let isFinal):
            let decision = stabilizer.ingest(text: text, isFinal: isFinal)

            switch decision.action {
            case .none:
                if !decision.displaySourceText.isEmpty {
                    activeSubtitle.sourceText = decision.displaySourceText
                }

            case .translateVolatile(let volatileSource):
                activeSubtitle.sourceText = decision.displaySourceText
                triggerVolatileTranslation(volatileSource, pair: pair, mtMode: mtMode)

            case .commitPrefixAndTranslateTail(let committedSource, let activeTail):
                enqueueFinalization(committedSource, pair: pair, mtMode: mtMode, updateOverlayIfMatching: false)
                activeSubtitle.sourceText = activeTail
                activeSubtitle.translatedText = ""
                triggerVolatileTranslation(activeTail, pair: pair, mtMode: mtMode)

            case .finalize(let finalizedSource):
                activeSubtitle.sourceText = finalizedSource
                volatileTranslationTask?.cancel()
                volatileTranslationTask = nil
                enqueueFinalization(finalizedSource, pair: pair, mtMode: mtMode, updateOverlayIfMatching: true)
            }
        }
    }

    private func triggerVolatileTranslation(
        _ volatileSource: String,
        pair: LanguagePair,
        mtMode: MTEngineKind
    ) {
        let previewMode: MTEngineKind = .appleLowLatency
        if let cached = lastTranslatedVolatileKey,
           cached.source == volatileSource,
           cached.pair == pair,
           cached.mode == previewMode,
           let cachedResult = lastTranslatedVolatileResult {
            activeSubtitle.translatedText = cachedResult
            activeSubtitle.isTranslating = false
            return
        }

        activeSubtitle.isTranslating = true
        let context = stabilizer.contextHistory

        volatileTranslationTask?.cancel()
        volatileTranslationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let translated = try await self.translationEngine.translate(
                    text: volatileSource,
                    pair: pair,
                    contextHistory: context,
                    mode: previewMode
                )
                guard !Task.isCancelled else { return }
                self.lastTranslatedVolatileKey = (volatileSource, pair, previewMode)
                self.lastTranslatedVolatileResult = translated
                self.activeSubtitle.translatedText = translated
                self.activeSubtitle.isTranslating = false
            } catch is CancellationError {
                return
            } catch {
                self.activeSubtitle.isTranslating = false
            }
        }
    }

    private func enqueueFinalization(
        _ finalizedSource: String,
        pair: LanguagePair,
        mtMode: MTEngineKind,
        updateOverlayIfMatching: Bool
    ) {
        if let cached = lastTranslatedVolatileKey,
           cached.source == finalizedSource,
           cached.pair == pair,
           cached.mode == mtMode,
           let cachedResult = lastTranslatedVolatileResult {
            let segment = SubtitleSegment(
                sourceText: finalizedSource,
                translatedText: cachedResult,
                sourceLocaleIdentifier: pair.source.speechLocaleIdentifier,
                targetLocaleIdentifier: pair.target.translationLanguageIdentifier
            )
            stabilizer.recordFinalizedSegment(segment)
            history.append(segment)
            if history.count > maxHistoryCount {
                history.removeFirst(history.count - maxHistoryCount)
            }
            if updateOverlayIfMatching && activeSubtitle.sourceText == finalizedSource {
                activeSubtitle.translatedText = cachedResult
            }
            activeSubtitle.isTranslating = false
            return
        }

        activeSubtitle.isTranslating = true
        let context = stabilizer.contextHistory

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let translated: String
                #if os(macOS)
                if HunyuanMTTranslationEngine.isInstalled(),
                   let hyResult = try? await self.hunyuanMTEngine.translate(
                       text: finalizedSource,
                       pair: pair,
                       contextHistory: context
                   ),
                   !hyResult.isEmpty {
                    translated = hyResult
                } else {
                    translated = try await self.translationEngine.translate(
                        text: finalizedSource,
                        pair: pair,
                        contextHistory: context,
                        mode: mtMode
                    )
                }
                #else
                translated = try await self.translationEngine.translate(
                    text: finalizedSource,
                    pair: pair,
                    contextHistory: context,
                    mode: mtMode
                )
                #endif
                guard !Task.isCancelled else { return }

                let segment = SubtitleSegment(
                    sourceText: finalizedSource,
                    translatedText: translated,
                    sourceLocaleIdentifier: pair.source.speechLocaleIdentifier,
                    targetLocaleIdentifier: pair.target.translationLanguageIdentifier
                )
                DiagnosticLogger.shared.log("FINAL_MT src=\"\(finalizedSource)\" dst=\"\(translated)\"")
                self.stabilizer.recordFinalizedSegment(segment)
                self.history.append(segment)
                if self.history.count > self.maxHistoryCount {
                    self.history.removeFirst(self.history.count - self.maxHistoryCount)
                }

                if updateOverlayIfMatching && self.activeSubtitle.sourceText == finalizedSource {
                    self.activeSubtitle.translatedText = translated
                }
                self.activeSubtitle.isTranslating = false
            } catch is CancellationError {
                return
            } catch {
                self.activeSubtitle.isTranslating = false
                self.phase = .error(error.localizedDescription)
            }
        }
        finalizationTasks.append(task)
        if finalizationTasks.count > 16 {
            finalizationTasks.removeFirst(finalizationTasks.count - 16)
        }
    }

    // MARK: - 偏好持久化

    private func persistPreferences() {
        Self.save(languagePair, key: PrefKeys.languagePair, to: defaults)
        Self.save(appearance, key: PrefKeys.appearance, to: defaults)
        Self.save(downloadEndpoint, key: PrefKeys.downloadEndpoint, to: defaults)
        Self.save(mtEngineKind, key: PrefKeys.mtEngine, to: defaults)
    }

    private static func save<T: Encodable>(_ value: T, key: String, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
