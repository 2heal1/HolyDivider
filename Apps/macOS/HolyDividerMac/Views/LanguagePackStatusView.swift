import HolyDividerCore
import SwiftUI

/// 收敛后的离线语种与模型状态区：
/// - 仅保留 EN→中 / JA→中 / KO→中
/// - 英语自动用 Apple 原生免下载，日/韩各自仅保留 1 个按需下载/删除项
struct LanguagePackStatusView: View {
    @Bindable var coordinator: SubtitleSessionCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShowingStoragePopover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("语种")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(JoTokens.textMuted)

                Spacer()

                if coordinator.assetReadiness.isFullyOfflineReady {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(JoTokens.statusSuccess)
                            .frame(width: 5.5, height: 5.5)
                        Text("离线就绪")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(JoTokens.statusSuccess)
                    }
                } else {
                    JoIconButton(
                        systemName: "arrow.triangle.2.circlepath",
                        help: "重新检测离线包状态",
                        size: 22,
                        iconSize: 10.5
                    ) {
                        Task { await coordinator.refreshAssetReadiness() }
                    }
                }
            }

            // 三档同心语种切换：EN→中 / JA→中 / KO→中
            HStack(spacing: 3) {
                ForEach(LanguagePair.quickPresets, id: \.self) { preset in
                    let isSelected = coordinator.languagePair == preset
                    Button {
                        Task { await coordinator.selectLanguagePair(preset) }
                    } label: {
                        Text(preset.badgeText)
                            .font(.system(size: 11.5, weight: .medium, design: .rounded))
                            .foregroundStyle(isSelected ? JoTokens.actionOnPrimary : JoTokens.textSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? JoTokens.actionPrimary : JoTokens.surfaceClear,
                                in: RoundedRectangle(cornerRadius: JoTokens.radiusBadge, style: .continuous)
                            )
                    }
                    .buttonStyle(JoSpringButtonStyle(.capsule))
                    .focusEffectDisabled()
                }
            }
            .padding(3)
            .background(
                JoTokens.surfacePill,
                in: RoundedRectangle(cornerRadius: JoTokens.radiusControl, style: .continuous)
            )

            // 精简离线包状态行
            VStack(spacing: 8) {
                if let variant = coordinator.requiredQwenVariant {
                    qwenVoicePackRow(variant: variant)
                } else {
                    systemAssetRow(
                        title: "系统语音识别 (\(coordinator.languagePair.source.shortCode))",
                        status: coordinator.assetReadiness.speech,
                        isBackgroundPolling: false,
                        actionTitle: "下载"
                    ) {
                        Task { await coordinator.downloadSpeechAssetIfNeeded() }
                    }
                }

                systemAssetRow(
                    title: "离线翻译 · \(coordinator.languagePair.badgeText)",
                    status: coordinator.assetReadiness.translation,
                    isBackgroundPolling: coordinator.isPollingTranslationDownload && !coordinator.assetReadiness.translation.isReady,
                    actionTitle: "下载"
                ) {
                    coordinator.requestSystemTranslationDownload()
                }

                // macOS 可选高精字幕意译增强（腾讯混元 HY-MT1.5-1.8B 4-bit，自动在定稿时做上下文自然意译）
                hyMTProRow

                // 本地已下载镜像管理入口（点击弹出完整列表，可查看并主动清理过期模型）
                HStack(spacing: 6) {
                    let totalMB = coordinator.localModels.reduce(0) { $0 + $1.sizeMB }
                    let obsoleteCount = coordinator.localModels.filter(\.isObsolete).count
                    Text("本地镜像")
                        .font(.system(size: 11))
                        .foregroundStyle(JoTokens.textMuted)
                    Spacer()
                    Button {
                        coordinator.refreshLocalModels()
                        isShowingStoragePopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            if obsoleteCount > 0 {
                                Circle()
                                    .fill(JoTokens.statusWarning)
                                    .frame(width: 5, height: 5)
                            }
                            Text(totalMB > 0 ? "\(totalMB) MB · 管理" : "管理")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(JoTokens.textSecondary)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(JoTokens.surfacePill, in: Capsule())
                    }
                    .buttonStyle(JoSpringButtonStyle(.capsule))
                    .focusEffectDisabled()
                    .popover(isPresented: $isShowingStoragePopover, arrowEdge: .trailing) {
                        localModelsPopover
                    }
                }
                .padding(.top, 2)
            }
            .padding(.top, 2)
        }
        .animation(reduceMotion ? nil : JoTokens.springControl, value: coordinator.languagePair)
        .animation(reduceMotion ? nil : JoTokens.springControl, value: coordinator.qwenASRModelStatus)
    }

    // MARK: - 可选字幕意译增强（腾讯 HY-MT1.5-1.8B 4-bit）

    @ViewBuilder
    private var hyMTProRow: some View {
        switch coordinator.hyMTModelStatus {
        case .installed:
            HStack(spacing: 7) {
                Circle()
                    .fill(JoTokens.statusSuccess)
                    .frame(width: 5.5, height: 5.5)

                Text("意译增强 · HY-MT1.5")
                    .font(.system(size: 11.5))
                    .foregroundStyle(JoTokens.textSecondary)

                Spacer()

                if let sizeMB = coordinator.hyMTInstalledSizeMB {
                    Text("\(sizeMB) MB")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(JoTokens.textMuted)
                }

                JoIconButton(
                    systemName: "trash",
                    help: "删除 HY-MT1.5 意译增强模型（回退系统直译）",
                    size: 22,
                    iconSize: 10.5
                ) {
                    Task { await coordinator.deleteHYMTModel() }
                }
            }

        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(progress >= 0.91 ? "正在预热意译模型…" : "下载 HY-MT1.5 意译模型…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(JoTokens.textPrimary)
                    Spacer()
                    Text("\(Int(progress * 100))%")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(JoTokens.textSecondary)
                    JoIconButton(
                        systemName: "xmark",
                        help: "取消下载",
                        size: 20,
                        iconSize: 9.5
                    ) {
                        coordinator.cancelHYMTDownload()
                    }
                }
                ProgressView(value: progress, total: 1.0)
                    .controlSize(.small)
            }
            .padding(10)
            .background(
                JoTokens.surfacePill,
                in: RoundedRectangle(cornerRadius: JoTokens.radiusControl, style: .continuous)
            )

        default:
            HStack(spacing: 7) {
                Circle()
                    .fill(JoTokens.textMuted.opacity(0.45))
                    .frame(width: 5.5, height: 5.5)

                Text("意译增强 (~970 MB)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(JoTokens.textSecondary)
                    .lineLimit(1)

                Spacer()

                Button("启用") {
                    Task { await coordinator.downloadHYMTModel() }
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(JoTokens.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(JoTokens.surfacePill, in: Capsule())
                .buttonStyle(JoSpringButtonStyle(.capsule))
                .focusEffectDisabled()
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 日/韩单一按需语音包行

    @ViewBuilder
    private func qwenVoicePackRow(variant: Qwen3ASRModelVariant) -> some View {
        switch coordinator.qwenASRModelStatus {
        case .installed:
            HStack(spacing: 7) {
                Circle()
                    .fill(JoTokens.statusSuccess)
                    .frame(width: 5.5, height: 5.5)

                Text(variant.displayName)
                    .font(.system(size: 11.5))
                    .foregroundStyle(JoTokens.textSecondary)

                Spacer()

                if let sizeMB = coordinator.qwenASRInstalledSizeMB {
                    Text("\(sizeMB) MB")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(JoTokens.textMuted)
                }

                JoIconButton(
                    systemName: "trash",
                    help: "删除\(variant.displayName)释放空间",
                    size: 22,
                    iconSize: 10.5
                ) {
                    Task { await coordinator.deleteCurrentQwenASRModel() }
                }
            }

        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(progress >= 0.91 ? "正在预热\(variant.displayName)…" : "下载\(variant.displayName)…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(JoTokens.textPrimary)
                    Spacer()
                    Text("\(Int(progress * 100))%")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(JoTokens.textSecondary)
                    JoIconButton(
                        systemName: "xmark",
                        help: "取消下载",
                        size: 20,
                        iconSize: 9.5
                    ) {
                        coordinator.cancelQwenASRDownload()
                    }
                }
                ProgressView(value: progress, total: 1.0)
                    .controlSize(.small)
            }
            .padding(10)
            .background(
                JoTokens.surfacePill,
                in: RoundedRectangle(cornerRadius: JoTokens.radiusControl, style: .continuous)
            )

        default:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(JoTokens.statusWarning)
                        .frame(width: 5.5, height: 5.5)
                    Text("\(variant.displayName) (\(variant.sizeHint))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(JoTokens.textSecondary)
                    Spacer()
                    Picker("下载源", selection: $coordinator.downloadEndpoint) {
                        ForEach(ModelDownloadEndpoint.allCases) { endpoint in
                            Text(endpoint == .hfMirror ? "HF 镜像" : "官方源").tag(endpoint)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.mini)
                }

                Button {
                    Task { await coordinator.downloadQwenASRModel() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11.5))
                        Text("下载\(variant.displayName)")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(JoTokens.actionOnPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        JoTokens.actionPrimary,
                        in: RoundedRectangle(cornerRadius: JoTokens.radiusBadge, style: .continuous)
                    )
                }
                .buttonStyle(JoSpringButtonStyle(.capsule))
                .focusEffectDisabled()
            }
            .padding(10)
            .background(
                JoTokens.surfacePill,
                in: RoundedRectangle(cornerRadius: JoTokens.radiusControl, style: .continuous)
            )
        }
    }

    private func systemAssetRow(
        title: String,
        status: OfflineModelStatus,
        isBackgroundPolling: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(isBackgroundPolling ? JoTokens.statusRunning : color(for: status))
                .frame(width: 5.5, height: 5.5)

            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(JoTokens.textSecondary)
                .lineLimit(1)

            Spacer()

            if isBackgroundPolling {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("下载中")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(JoTokens.statusRunning)
                }
            } else {
                switch status {
                case .needsDownload:
                    Button(actionTitle, action: action)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(JoTokens.actionOnPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(JoTokens.actionPrimary, in: Capsule())
                        .buttonStyle(JoSpringButtonStyle(.capsule))
                        .focusEffectDisabled()
                case .downloading(let progress):
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(JoTokens.textSecondary)
                    }
                default:
                    Text(status.statusLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(status.isReady ? JoTokens.statusSuccess : JoTokens.textMuted)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var localModelsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本地已下载模型")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(JoTokens.textPrimary)
                Spacer()
                if coordinator.localModels.contains(where: \.isObsolete) {
                    Button("清理过期") {
                        coordinator.cleanObsoleteLocalModels()
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(JoTokens.statusDanger)
                    .buttonStyle(.plain)
                }
            }

            if coordinator.localModels.isEmpty {
                Text("暂无已下载的本地语音模型")
                    .font(.system(size: 11.5))
                    .foregroundStyle(JoTokens.textMuted)
                    .padding(.vertical, 6)
            } else {
                ForEach(coordinator.localModels) { entry in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(entry.displayName)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(JoTokens.textPrimary)
                                    .lineLimit(1)
                                if entry.isObsolete {
                                    Text("已过期")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(JoTokens.statusWarning)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(JoTokens.surfacePill, in: Capsule())
                                }
                            }
                            Text("\(entry.sizeMB) MB")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(JoTokens.textMuted)
                        }
                        Spacer()
                        JoIconButton(
                            systemName: "trash",
                            help: "删除 \(entry.displayName)",
                            size: 24,
                            iconSize: 11
                        ) {
                            Task { await coordinator.deleteLocalModel(entry) }
                        }
                    }
                }
            }

            Text(coordinator.lastAutoCleanedMB > 0
                 ? "启动时已自动清理 \(coordinator.lastAutoCleanedMB) MB 过期镜像。"
                 : "每次启动自动清理已过期旧镜像。")
                .font(.system(size: 10.5))
                .foregroundStyle(JoTokens.textMuted)
        }
        .padding(14)
        .frame(width: 280)
    }

    private func color(for status: OfflineModelStatus) -> Color {
        switch status {
        case .installed: return JoTokens.statusSuccess
        case .needsDownload, .downloading: return JoTokens.statusWarning
        case .unsupported: return JoTokens.statusDanger
        case .checking: return JoTokens.textMuted
        }
    }
}
