import HolyDividerCore
import SwiftUI
@preconcurrency import Translation

/// iOS 主控制台（遵循 Jo Design：L0 实底字幕流 + L2 顶部悬浮 Liquid Glass 胶囊 + L3 底部悬浮实时字幕控制舱）
struct iOSConsoleView: View {
    @Bindable var appModel: iOSAppViewModel

    @State private var isShowingSettings = false
    @State private var translationDownloadConfig: TranslationSession.Configuration?
    @State private var copiedFeedback = false
    @State private var broadcastTrigger = BroadcastPickerTrigger()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var coordinator: SubtitleSessionCoordinator {
        appModel.coordinator
    }

    var body: some View {
        ZStack {
            // 隐藏在底画布之后的真实尺寸画中画宿主 + 一键录屏触发器（点「开始」直接弹出系统直播确认）
            PiPLayerHostView(displayLayer: appModel.pipController.displayLayer)
                .frame(width: 320, height: 84)
                .allowsHitTesting(false)

            HiddenBroadcastPickerHost(trigger: broadcastTrigger)
                .frame(width: 44, height: 44)
                .opacity(0.02)

            // L0 100% 实底字幕历史阅读画布
            transcriptScrollCanvas
                .background(JoTokens.surfaceCanvas.ignoresSafeArea())

            // L2 顶部悬浮玻璃条 + L3 底部悬浮实时字幕控制舱
            VStack(spacing: 8) {
                floatingTopBar
                if let toast = appModel.recordingExportToast {
                    HStack(spacing: 6) {
                        Image(systemName: "photo.badge.checkmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(JoTokens.statusSuccess)
                        Text(toast)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(JoTokens.textPrimary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .glassEffect(.regular, in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
                Spacer()
                floatingLiveDock
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .animation(reduceMotion ? nil : JoTokens.springControl, value: appModel.recordingExportToast)
        }
        .sheet(isPresented: $isShowingSettings) {
            iOSSettingsSheetView(appModel: appModel, coordinator: coordinator)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .task {
            await appModel.bootstrap()
        }
        .onChange(of: coordinator.activeSubtitle) { _, _ in
            appModel.syncPiP()
        }
        .onChange(of: coordinator.phase) { oldPhase, newPhase in
            appModel.syncPiP()
            // 关键修复：start() 会先异步进入 .preparingModels，等真正就绪切入 .listening 时再自动弹出系统直播确认
            if newPhase == .listening,
               oldPhase != .listening,
               coordinator.selectedSource.kind == .iosBroadcastExtension,
               !appModel.isBroadcastConnected {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    if coordinator.phase == .listening && !appModel.isBroadcastConnected {
                        broadcastTrigger.presentSystemBroadcastSheet()
                    }
                }
            }
        }
        .onChange(of: coordinator.appearance) { _, _ in
            appModel.syncPiP()
        }
        .onChange(of: coordinator.translationDownloadTriggerCount) { _, _ in
            let pair = coordinator.languagePair
            var config = TranslationSession.Configuration(
                source: pair.source.translationLanguage,
                target: pair.target.translationLanguage
            )
            config.invalidate()
            translationDownloadConfig = config
        }
        .translationTask(translationDownloadConfig) { session in
            do {
                try await session.prepareTranslation()
            } catch {
                // 系统后台继续下载或用户取消，由轮询追踪状态
            }
            await coordinator.refreshAssetReadiness()
            translationDownloadConfig = nil
        }
    }

    // MARK: - L0 实底字幕历史流

    private var transcriptScrollCanvas: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if case .error(let message) = coordinator.phase {
                        errorNoticeCard(message: message)
                    }

                    if coordinator.history.isEmpty {
                        minimalEmptyState
                            .frame(maxWidth: .infinity)
                            .padding(.top, 110)
                    } else {
                        ForEach(coordinator.history) { segment in
                            transcriptRow(segment)
                                .id(segment.id)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 68)
                .padding(.bottom, 176)
            }
            .onChange(of: coordinator.history.count) { _, _ in
                if let lastID = coordinator.history.last?.id {
                    withAnimation(reduceMotion ? nil : JoTokens.springPanel) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
    }

    // MARK: - L2 顶部悬浮 Liquid Glass 存在感栏

    private var floatingTopBar: some View {
        HStack(spacing: 8) {
            // 左侧：状态指示 + 语种快切菜单
            Menu {
                ForEach(LanguagePair.quickPresets, id: \.self) { preset in
                    Button {
                        Task { await coordinator.selectLanguagePair(preset) }
                    } label: {
                        HStack {
                            Text(preset.badgeText)
                            if coordinator.languagePair == preset {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    if isShowingWarmupSpinner {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Circle()
                            .fill(phaseDotColor)
                            .frame(width: 6.5, height: 6.5)
                    }

                    Text(coordinator.languagePair.badgeText)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(JoTokens.textPrimary)

                    Text("·")
                        .foregroundStyle(JoTokens.textMuted)

                    Text(presenceShortLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(JoTokens.textSecondary)
                        .lineLimit(1)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(JoTokens.textMuted)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .glassEffect(.regular.interactive(), in: Capsule())
            }

            Spacer()

            // 右侧：共享玻璃图标操作胶囊
            HStack(spacing: 2) {
                if appModel.pipController.isPiPSupported {
                    JoIconButton(
                        systemName: appModel.pipController.isPiPActive ? "pip.exit" : "pip.enter",
                        help: appModel.pipController.isPiPActive ? "退出画中画字幕" : "开启画中画悬浮字幕",
                        size: 32,
                        iconSize: 13.5,
                        isActive: appModel.pipController.isPiPActive
                    ) {
                        appModel.togglePiP()
                    }
                }

                if !coordinator.history.isEmpty {
                    ShareLink(
                        item: coordinator.formattedSRTText(),
                        preview: SharePreview("HolyDivider 双语字幕.srt")
                    ) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(JoTokens.textSecondary)
                            .frame(width: 32, height: 32)
                    }
                    .accessibilityLabel("导出字幕")
                }

                JoIconButton(
                    systemName: copiedFeedback ? "checkmark" : "doc.on.doc",
                    help: "复制全部字幕",
                    size: 32,
                    iconSize: 13,
                    tint: copiedFeedback ? JoTokens.statusSuccess : nil
                ) {
                    appModel.copyToPasteboard(coordinator.formattedTranscriptText())
                    copiedFeedback = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedFeedback = false
                    }
                }
                .disabled(coordinator.history.isEmpty)

                JoIconButton(
                    systemName: "slider.horizontal.3",
                    help: "离线模型与外观设置",
                    size: 32,
                    iconSize: 13.5
                ) {
                    isShowingSettings = true
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .glassEffect(.regular.interactive(), in: Capsule())
        }
    }

    // MARK: - L3 底部悬浮 Liquid Glass 实时字幕与控制舱

    private var floatingLiveDock: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 实时双语字幕预览区
            VStack(alignment: .leading, spacing: 4) {
                if coordinator.activeSubtitle.isEmpty {
                    HStack(spacing: 7) {
                        if case .preparingModels = coordinator.phase {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: coordinator.phase.isActive ? "waveform" : "captions.bubble")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(coordinator.phase.isActive ? JoTokens.statusRunning : JoTokens.textMuted)
                                .symbolEffect(.variableColor.iterative, isActive: coordinator.phase.isActive && !reduceMotion)
                        }
                        Text(liveDockHint)
                            .font(.system(size: 13))
                            .foregroundStyle(JoTokens.textSecondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        // 若自动弹窗被取消或未触发，仅在监听中且未连上内录时展示一键重拉原生共享音频胶囊
                        if coordinator.phase == .listening,
                           coordinator.selectedSource.kind == .iosBroadcastExtension,
                           !appModel.isBroadcastConnected {
                            HStack(spacing: 4) {
                                Image(systemName: "record.circle")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text("共享音频")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(JoTokens.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(JoTokens.surfacePill, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(JoTokens.borderControl, lineWidth: 1)
                            }
                            .overlay {
                                TransparentBroadcastPickerOverlay()
                                    .clipShape(Capsule())
                            }
                        }
                    }
                } else {
                    if coordinator.appearance.displayMode != .translatedOnly {
                        Text(coordinator.activeSubtitle.sourceText)
                            .font(.system(size: 12.5))
                            .foregroundStyle(JoTokens.textSecondary)
                            .lineLimit(2)
                    }
                    if coordinator.appearance.displayMode != .sourceOnly {
                        let translated = coordinator.activeSubtitle.translatedText
                        if !translated.isEmpty {
                            Text(translated)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(JoTokens.textPrimary)
                                .lineLimit(2)
                        } else if coordinator.activeSubtitle.isTranslating {
                            Text("…")
                                .font(.system(size: 14))
                                .foregroundStyle(JoTokens.textMuted)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // 极简 3pt 音频电平条
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(JoTokens.surfacePill)
                    Capsule()
                        .fill(coordinator.activeSubtitle.isSpeechDetected ? JoTokens.statusSuccess : JoTokens.statusRunning)
                        .frame(width: max(0, proxy.size.width * CGFloat(coordinator.audioLevel)))
                        .animation(.linear(duration: 0.08), value: coordinator.audioLevel)
                }
            }
            .frame(height: 3)

            // 底部控制行：音源快切 + 高反差一键开始/停止主按钮（内录模式点「开始」自动弹起系统共享音频弹窗，不再需要额外圆点）
            HStack(spacing: 8) {
                // 音源切换胶囊：视频内录 / 麦克风
                HStack(spacing: 2) {
                    sourceChip(title: "内录", icon: "play.tv", source: .iosBroadcastDefault)
                    sourceChip(title: "麦克风", icon: "mic", source: .microphoneDefault)
                }
                .padding(2)
                .background(JoTokens.surfacePill, in: Capsule())

                Spacer()

                if !coordinator.history.isEmpty {
                    JoIconButton(
                        systemName: "trash",
                        help: "清空记录",
                        size: 32,
                        iconSize: 12.5
                    ) {
                        coordinator.clearTranscript()
                    }
                }

                let isPreparing = isWarmingUpOrPreparing
                Button {
                    Task {
                        if !coordinator.assetReadiness.isFullyOfflineReady {
                            isShowingSettings = true
                        } else if coordinator.phase.isActive {
                            await appModel.stopSessionAndBroadcast()
                        } else {
                            await coordinator.start()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isPreparing {
                            ProgressView()
                                .controlSize(.mini)
                            Text("预热中")
                                .font(.system(size: 13, weight: .semibold))
                        } else {
                            Image(systemName: coordinator.phase.isActive ? "stop.fill" : "play.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text(coordinator.phase.isActive ? "停止" : "开始")
                                .font(.system(size: 13, weight: .semibold))
                        }
                    }
                    .foregroundStyle(
                        isPreparing
                            ? JoTokens.textMuted
                            : (coordinator.phase.isActive ? Color.white : JoTokens.actionOnPrimary)
                    )
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .background(
                        isPreparing
                            ? JoTokens.surfacePill
                            : (coordinator.phase.isActive ? JoTokens.statusDanger : JoTokens.actionPrimary),
                        in: Capsule()
                    )
                }
                .buttonStyle(JoSpringButtonStyle(.capsule))
                .disabled(isPreparing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glassEffect(
            .regular.interactive(),
            in: RoundedRectangle(cornerRadius: JoTokens.radiusOverlay, style: .continuous)
        )
        .animation(reduceMotion ? nil : JoTokens.springControl, value: coordinator.activeSubtitle)
        .animation(reduceMotion ? nil : JoTokens.springControl, value: coordinator.selectedSource)
    }

    // MARK: - 子组件

    private func sourceChip(title: String, icon: String, source: AudioSourceDescriptor) -> some View {
        let isSelected = coordinator.selectedSource.kind == source.kind
        return Button {
            Task { await coordinator.selectAudioSource(source) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(isSelected ? JoTokens.actionOnPrimary : JoTokens.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isSelected ? JoTokens.actionPrimary : JoTokens.surfaceClear, in: Capsule())
        }
        .buttonStyle(JoSpringButtonStyle(.capsule))
    }

    private func transcriptRow(_ segment: SubtitleSegment) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(segment.timestamp, format: .dateTime.hour().minute().second())
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(JoTokens.textMuted)
                Spacer()
                Button {
                    appModel.copyToPasteboard("\(segment.sourceText)\n\(segment.translatedText)")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(JoTokens.textMuted)
                }
                .buttonStyle(.plain)
            }

            Text(segment.sourceText)
                .font(.system(size: 13))
                .foregroundStyle(JoTokens.textSecondary)

            Text(segment.translatedText)
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(JoTokens.textPrimary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            JoTokens.surfaceSubtle,
            in: RoundedRectangle(cornerRadius: JoTokens.radiusCard, style: .continuous)
        )
    }

    private var minimalEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "captions.bubble")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(JoTokens.textMuted)

            Text("暂无字幕记录")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(JoTokens.textPrimary)

            Text(coordinator.selectedSource.kind == .iosBroadcastExtension
                 ? "点击底部「开始」并确认系统录屏，再点右上角画中画即可跨 App 看双语字幕"
                 : "点击底部「开始」即可纯离线实时听写并翻译")
                .font(.system(size: 12))
                .foregroundStyle(JoTokens.textMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
    }

    private func errorNoticeCard(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(JoTokens.statusWarning)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(JoTokens.textPrimary)
            Spacer()
        }
        .padding(12)
        .background(
            JoTokens.surfaceSubtle,
            in: RoundedRectangle(cornerRadius: JoTokens.radiusCard, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: JoTokens.radiusCard, style: .continuous)
                .strokeBorder(JoTokens.borderControl, lineWidth: 1)
        }
    }

    // MARK: - 状态文案

    private var isWarmingUpOrPreparing: Bool {
        if case .preparingModels = coordinator.phase { return true }
        return coordinator.isPrewarmingInBackground
    }

    private var isShowingWarmupSpinner: Bool {
        isWarmingUpOrPreparing
    }

    private var phaseDotColor: Color {
        switch coordinator.phase {
        case .listening:
            return coordinator.activeSubtitle.isSpeechDetected ? JoTokens.statusSuccess : JoTokens.statusRunning
        case .preparingModels:
            return JoTokens.statusWarning
        case .error:
            return JoTokens.statusDanger
        case .idle:
            return coordinator.assetReadiness.isFullyOfflineReady ? JoTokens.statusSuccess : JoTokens.statusWarning
        }
    }

    private var presenceShortLabel: String {
        switch coordinator.phase {
        case .listening: return "监听中"
        case .preparingModels(_, let message): return message
        case .error: return "需处理"
        case .idle:
            if coordinator.isPrewarmingInBackground { return "预热中" }
            return coordinator.assetReadiness.isFullyOfflineReady ? "离线就绪" : "需下载"
        }
    }

    private var liveDockHint: String {
        switch coordinator.phase {
        case .listening:
            if coordinator.selectedSource.kind == .iosBroadcastExtension {
                return appModel.isBroadcastConnected
                    ? "内录已连接 · 等待人声…"
                    : "请在系统弹窗中点击「开始直播」…"
            }
            return "等待人声输入…"
        case .preparingModels(_, let message):
            return message
        case .error:
            return "处理上方提示后重试"
        case .idle:
            return coordinator.isPrewarmingInBackground
                ? "正在预热模型…"
                : "点击开始，实时显示双语字幕"
        }
    }
}
