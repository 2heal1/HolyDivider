import Foundation

/// 本机已下载离线模型的条目描述（包含当前使用中与历史过期模型）
public struct LocalModelEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let folderName: String
    public let category: String
    public let url: URL
    public let sizeMB: Int
    public let isObsolete: Bool

    public init(
        displayName: String,
        folderName: String,
        category: String,
        url: URL,
        sizeMB: Int,
        isObsolete: Bool
    ) {
        self.id = url.path
        self.displayName = displayName
        self.folderName = folderName
        self.category = category
        self.url = url
        self.sizeMB = sizeMB
        self.isObsolete = isObsolete
    }
}

/// 跨端本地离线模型存储管理器：扫描、展示、手动清除以及启动自动清理已过期模型缓存
public enum LocalModelStorageManager {
    private static let managedCategories = [
        "HYMTModels",
        "CohereModels",
        "ReazonSpeechModels",
        "SenseVoiceModels",
        "QwenASRModels",
        "WhisperModels",
        "MLXModels"
    ]

    public static func holyDividerSupportRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("HolyDivider", isDirectory: true)
    }

    /// 扫描当前设备上所有已下载的模型目录（含历史遗留与已过期模型）
    public static func scanAllModels() -> [LocalModelEntry] {
        let root = holyDividerSupportRoot()
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }

        var entries: [LocalModelEntry] = []

        for category in managedCategories {
            let categoryURL = root.appendingPathComponent(category, isDirectory: true)
            guard fm.fileExists(atPath: categoryURL.path) else { continue }

            // WhisperModels 嵌套在 models/argmaxinc/whisperkit-coreml/ 下，直接把整个废弃分类当作一条展示/清理
            if category == "WhisperModels" || category == "MLXModels" {
                let sizeMB = directorySizeMB(at: categoryURL)
                if sizeMB > 0 {
                    let title = category == "WhisperModels" ? "WhisperKit 旧模型" : "MLX 本地翻译旧模型"
                    entries.append(
                        LocalModelEntry(
                            displayName: title,
                            folderName: category,
                            category: category,
                            url: categoryURL,
                            sizeMB: sizeMB,
                            isObsolete: true
                        )
                    )
                }
                continue
            }

            guard let children = try? fm.contentsOfDirectory(
                at: categoryURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for childURL in children {
                let isDir = (try? childURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }

                let folderName = childURL.lastPathComponent
                let sizeMB = directorySizeMB(at: childURL)
                let obsolete = isFolderObsolete(category: category, folderName: folderName)
                let title = friendlyName(category: category, folderName: folderName)

                entries.append(
                    LocalModelEntry(
                        displayName: title,
                        folderName: folderName,
                        category: category,
                        url: childURL,
                        sizeMB: sizeMB,
                        isObsolete: obsolete
                    )
                )
            }
        }

        return entries.sorted { lhs, rhs in
            if lhs.isObsolete != rhs.isObsolete {
                return !lhs.isObsolete // 当前使用中的排在前面，过期的排后面
            }
            return lhs.sizeMB > rhs.sizeMB
        }
    }

    /// 自动清理所有已过期/当前平台不再使用的旧模型，返回释放的总 MB 数
    @discardableResult
    public static func cleanObsoleteModels() -> Int {
        let obsoleteEntries = scanAllModels().filter(\.isObsolete)
        var freedMB = 0
        for entry in obsoleteEntries {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                freedMB += entry.sizeMB
            }
        }
        cleanupEmptyCategoryFolders()
        return freedMB
    }

    public static func deleteEntry(_ entry: LocalModelEntry) throws {
        if FileManager.default.fileExists(atPath: entry.url.path) {
            try FileManager.default.removeItem(at: entry.url)
        }
        cleanupEmptyCategoryFolders()
    }

    // MARK: - 判定逻辑

    private static func isFolderObsolete(category: String, folderName: String) -> Bool {
        #if os(iOS)
        // iOS 端当前唯一活跃本地模型：ReazonSpeech-k2-v2 INT8（旧 SenseVoice 等自动标记过期并回收）
        return !(category == "ReazonSpeechModels" && folderName == ReazonSpeechEngine.modelFolderName)
        #else
        // macOS 端当前活跃本地模型：日语 Qwen3-ASR 0.6B、韩语 Cohere 2.0 Nano 与可选意译引擎 HY-MT1.5 1.8B
        let isActiveJapanese = (category == "QwenASRModels" && folderName == "mlx-community__Qwen3-ASR-0.6B-8bit")
        let isActiveKorean = (category == "CohereModels" && folderName == CohereTranscribe2SpeechEngine.modelFolderName)
        let isActiveHYMT = (category == "HYMTModels" && folderName == HunyuanMTTranslationEngine.modelFolderName)
        return !(isActiveJapanese || isActiveKorean || isActiveHYMT)
        #endif
    }

    private static func friendlyName(category: String, folderName: String) -> String {
        switch folderName {
        case HunyuanMTTranslationEngine.modelFolderName:
            return "意译增强 · HY-MT1.5 1.8B (4-bit)"
        case CohereTranscribe2SpeechEngine.modelFolderName:
            return "韩语高精语音包 · Cohere 2.0 Nano (8-bit)"
        case ReazonSpeechEngine.modelFolderName:
            return "日语高精语音包 · Parakeet 0.6B (INT8)"
        case "DeL-TaiseiOzaki__sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01":
            return "日语旧语音包 · ReazonSpeech 98M"
        case "mlx-community__SenseVoiceSmall":
            return "日语旧语音包 · SenseVoiceSmall"
        case "mlx-community__Qwen3-ASR-0.6B-8bit":
            return "日语语音包 · Qwen3-ASR 0.6B"
        case "mlx-community__Qwen3-ASR-0.6B-4bit":
            return "Qwen3-ASR 0.6B (4-bit)"
        case "mlx-community__Qwen3-ASR-1.7B-6bit":
            return "韩语旧语音包 · Qwen3-ASR 1.7B (6-bit)"
        case "mlx-community__Qwen3-ASR-1.7B-4bit":
            return "韩语旧语音包 · Qwen3-ASR 1.7B (4-bit)"
        default:
            return folderName.replacingOccurrences(of: "__", with: "/")
        }
    }

    private static func cleanupEmptyCategoryFolders() {
        let root = holyDividerSupportRoot()
        let fm = FileManager.default
        for category in managedCategories {
            let dir = root.appendingPathComponent(category, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(atPath: dir.path), items.isEmpty else { continue }
            try? fm.removeItem(at: dir)
        }
    }

    private static func directorySizeMB(at url: URL) -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                totalBytes += Int64(size)
            }
        }
        return totalBytes > 0 ? max(1, Int(totalBytes / (1024 * 1024))) : 0
    }
}
