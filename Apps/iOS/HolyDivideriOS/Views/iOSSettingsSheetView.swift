import HolyDividerCore
import SwiftUI

/// iOS 极简设置与离线模型管理面板（语种离线包、录屏保存至相册开关、画中画样式与本地模型存储管理）
struct iOSSettingsSheetView: View {
    @Bindable var appModel: iOSAppViewModel
    @Bindable var coordinator: SubtitleSessionCoordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("语种与离线包") {
                    Picker("语种", selection: Binding(
                        get: { coordinator.languagePair },
                        set: { newPair in
                            Task { await coordinator.selectLanguagePair(newPair) }
                        }
                    )) {
                        ForEach(LanguagePair.quickPresets, id: \.self) { preset in
                            Text(preset.badgeText).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)

                    if let variant = coordinator.requiredQwenVariant {
                        qwenPackRow(variant: variant)
                    } else {
                        systemPackRow(
                            title: "离线语音识别 (\(coordinator.languagePair.source.shortCode))",
                            status: coordinator.assetReadiness.speech,
                            isPolling: false
                        ) {
                            Task { await coordinator.downloadSpeechAssetIfNeeded() }
                        }
                    }

                    systemPackRow(
                        title: "离线翻译 (\(coordinator.languagePair.badgeText))",
                        status: coordinator.assetReadiness.translation,
                        isPolling: coordinator.isPollingTranslationDownload && !coordinator.assetReadiness.translation.isReady
                    ) {
                        coordinator.requestSystemTranslationDownload()
                    }
                }

                Section {
                    Toggle(
                        "保存录屏视频到相册",
                        isOn: Binding(
                            get: { appModel.saveRecordingToPhotos },
                            set: { newValue in
                                Task { await appModel.setSaveRecordingToPhotos(newValue) }
                            }
                        )
                    )

                    if let err = appModel.photoPermissionError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(JoTokens.statusDanger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("内录视频导出")
                } footer: {
                    Text("开启后，内录看视频时会同步将画面与原声编码为 MP4，并在点击「停止」或结束屏幕直播时自动存入系统「照片」App（下次开启直播起生效）。")
                }

                Section("画中画字幕显示") {
                    Picker("显示内容", selection: $coordinator.appearance.displayMode) {
                        ForEach(SubtitleDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                localModelStorageSection

                Section {
                    Label("看视频/直播时：点主界面「开始」并在弹窗中点「开始直播」→ 点右上角画中画图标，切到其他 App 即可悬浮看双语字幕。", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(JoTokens.textSecondary)
                }
            }
            .onAppear {
                coordinator.refreshLocalModels()
            }
            .navigationTitle("设置与离线包")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private var localModelStorageSection: some View {
        let totalMB = coordinator.localModels.reduce(0) { $0 + $1.sizeMB }
        let hasObsolete = coordinator.localModels.contains(where: \.isObsolete)

        return Section {
            if coordinator.localModels.isEmpty {
                Text("暂无已下载的本地语音模型")
                    .font(.subheadline)
                    .foregroundStyle(JoTokens.textMuted)
            } else {
                ForEach(coordinator.localModels) { entry in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.displayName)
                                    .font(.subheadline.weight(.medium))
                                if entry.isObsolete {
                                    Text("已过期")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(JoTokens.statusWarning)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(JoTokens.surfacePill, in: Capsule())
                                }
                            }
                            Text("\(entry.sizeMB) MB")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(JoTokens.textMuted)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            Task { await coordinator.deleteLocalModel(entry) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if hasObsolete {
                Button(role: .destructive) {
                    coordinator.cleanObsoleteLocalModels()
                } label: {
                    Label("一键清除全部过期模型", systemImage: "trash.slash")
                }
            }
        } header: {
            HStack {
                Text("本地模型存储")
                Spacer()
                if totalMB > 0 {
                    Text("共 \(totalMB) MB")
                        .font(.caption.monospacedDigit())
                }
            }
        } footer: {
            if coordinator.lastAutoCleanedMB > 0 {
                Text("本次启动已自动清理 \(coordinator.lastAutoCleanedMB) MB 过期旧模型。App 启动时会自动回收废弃镜像。")
            } else {
                Text("App 每次启动都会自动清理不再使用的过期旧模型，你也可以随时在此手动清除。")
            }
        }
    }

    @ViewBuilder
    private func qwenPackRow(variant: Qwen3ASRModelVariant) -> some View {
        switch coordinator.qwenASRModelStatus {
        case .installed:
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(variant.displayName)
                        .font(.subheadline.weight(.medium))
                    if let sizeMB = coordinator.qwenASRInstalledSizeMB {
                        Text("已离线就绪 · \(sizeMB) MB")
                            .font(.caption)
                            .foregroundStyle(JoTokens.statusSuccess)
                    } else {
                        Text("已离线就绪")
                            .font(.caption)
                            .foregroundStyle(JoTokens.statusSuccess)
                    }
                }
                Spacer()
                Button(role: .destructive) {
                    Task { await coordinator.deleteCurrentQwenASRModel() }
                } label: {
                    Image(systemName: "trash")
                }
            }

        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(progress >= 0.91 ? "正在预热\(variant.displayName)…" : "下载\(variant.displayName)…")
                        .font(.subheadline)
                    Spacer()
                    Text("\(Int(progress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(JoTokens.textSecondary)
                    Button {
                        coordinator.cancelQwenASRDownload()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(JoTokens.textMuted)
                    }
                }
                ProgressView(value: progress, total: 1.0)
            }

        default:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(variant.displayName) (\(variant.sizeHint))")
                        .font(.subheadline)
                    Spacer()
                    Picker("下载源", selection: $coordinator.downloadEndpoint) {
                        ForEach(ModelDownloadEndpoint.allCases) { endpoint in
                            Text(endpoint == .hfMirror ? "HF 镜像" : "官方源").tag(endpoint)
                        }
                    }
                    .labelsHidden()
                }

                Button {
                    Task { await coordinator.downloadQwenASRModel() }
                } label: {
                    Label("下载\(variant.displayName)", systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                if case .error(let errMsg) = coordinator.phase {
                    Text(errMsg)
                        .font(.caption)
                        .foregroundStyle(JoTokens.statusDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func systemPackRow(
        title: String,
        status: OfflineModelStatus,
        isPolling: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
            Spacer()
            if isPolling {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("下载中")
                        .font(.caption)
                        .foregroundStyle(JoTokens.statusRunning)
                }
            } else if case .downloading = status {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(status.statusLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(JoTokens.statusRunning)
                }
            } else if status == .needsDownload {
                Button("下载", action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Text(status.statusLabel)
                    .font(.caption)
                    .foregroundStyle(status.isReady ? JoTokens.statusSuccess : JoTokens.textSecondary)
            }
        }
    }
}
