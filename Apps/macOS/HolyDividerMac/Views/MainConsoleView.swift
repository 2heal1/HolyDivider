import HolyDividerCore
import SwiftUI
@preconcurrency import Translation

/// HolyDivider 主控制台（严格遵循 Jo Design 五层通透分层规范）
/// - L1 可折叠通透侧栏 (NSVisualEffectView.sidebar，内部定宽防重排)
/// - 单侧 1px Hairline 分隔线 (Draw Each Border Once)
/// - L0 100% 实底高对比字幕阅读画布 (surface.canvas)
/// - L2 悬浮 Liquid Glass 顶部存在感栏与图标工具胶囊
/// - L3 悬浮 Liquid Glass 底部实时字幕控制舱（字幕流从玻璃背后优雅穿过）
struct MainConsoleView: View {
    @Bindable var appModel: MacAppViewModel

    @State private var isSidebarOpen = true
    @State private var translationDownloadConfig: TranslationSession.Configuration?
    @State private var copiedFeedback = false
    @State private var hoveredSegmentID: UUID?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var coordinator: SubtitleSessionCoordinator {
        appModel.coordinator
    }

    private let sidebarWidth: CGFloat = 276

    var body: some View {
        HStack(spacing: 0) {
            // L1 侧边控制栏：平滑收展，内部包裹定宽容器防止文字挤压重排
            if isSidebarOpen {
                sidebar
                    .frame(width: sidebarWidth)
                    .background(
                        VisualEffectBackground(material: .sidebar, blendingMode: .behindWindow)
                            .ignoresSafeArea()
                    )
                    .transition(.move(edge: .leading).combined(with: .opacity))

                // Draw Each Border Once
                Rectangle()
                    .fill(JoTokens.borderHairline)
                    .frame(width: 1)
                    .ignoresSafeArea()
            }

            // L0 实底主阅读区 + L2 悬浮顶栏 + L3 悬浮实时字幕舱
            mainCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(JoTokens.surfaceCanvas)
        }
        .frame(minWidth: 780, minHeight: 540)
        .animation(reduceMotion ? nil : JoTokens.springPanel, value: isSidebarOpen)
        .task {
            await appModel.bootstrap()
        }
        .onChange(of: coordinator.appearance) { _, _ in
            appModel.syncOverlay()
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
                // 用户取消系统弹窗或后台继续下载，交由轮询追踪
            }
            await coordinator.refreshAssetReadiness()
            translationDownloadConfig = nil
        }
    }

    // MARK: - L1 通透侧栏

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 极简品牌头
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: JoTokens.radiusControl, style: .continuous)
                            .fill(JoTokens.actionPrimary)
                            .frame(width: 28, height: 28)
                        Image(systemName: "captions.bubble.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(JoTokens.actionOnPrimary)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text("HolyDivider")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(JoTokens.textPrimary)
                        Text("离线实时双语字幕")
                            .font(.system(size: 10.5))
                            .foregroundStyle(JoTokens.textMuted)
                    }

                    Spacer()
                }
                .padding(.top, 4)

                AudioSourcePickerView(
                    coordinator: coordinator,
                    onOpenPermissions: { appModel.openScreenRecordingSettings() }
                )

                Rectangle()
                    .fill(JoTokens.borderHairline)
                    .frame(height: 1)

                LanguagePackStatusView(coordinator: coordinator)

                Rectangle()
                    .fill(JoTokens.borderHairline)
                    .frame(height: 1)

                overlayAppearanceSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 34)
            .padding(.bottom, 16)
            .frame(width: sidebarWidth, alignment: .leading)
        }
        .scrollIndicators(.hidden)
    }

    private var overlayAppearanceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("悬浮字幕外观")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(JoTokens.textMuted)

            // 同心显示模式切换
            HStack(spacing: 3) {
                ForEach(SubtitleDisplayMode.allCases) { mode in
                    let isSelected = coordinator.appearance.displayMode == mode
                    Button {
                        coordinator.appearance.displayMode = mode
                    } label: {
                        Text(mode.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isSelected ? JoTokens.actionOnPrimary : JoTokens.textSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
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

            // 紧凑字号与底衬浓度滑块（去冗余边框卡片）
            VStack(spacing: 10) {
                VStack(spacing: 4) {
                    HStack {
                        Text("字幕字号")
                            .font(.system(size: 11))
                            .foregroundStyle(JoTokens.textSecondary)
                        Spacer()
                        Text("\(Int(coordinator.appearance.fontSize)) pt")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(JoTokens.textMuted)
                    }
                    Slider(value: $appModel.coordinator.appearance.fontSize, in: 15...34, step: 1)
                        .controlSize(.small)
                }

                VStack(spacing: 4) {
                    HStack {
                        Text("底衬浓度")
                            .font(.system(size: 11))
                            .foregroundStyle(JoTokens.textSecondary)
                        Spacer()
                        Text("\(Int(coordinator.appearance.backgroundOpacity * 100))%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(JoTokens.textMuted)
                    }
                    Slider(value: $appModel.coordinator.appearance.backgroundOpacity, in: 0.25...0.95, step: 0.05)
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: - L0 主阅读区 + L2 悬浮顶栏 + L3 悬浮实时字幕舱

    private var mainCanvas: some View {
        ZStack {
            // L0 实底字幕历史滚动区（上下留出对应内边距，列表滚动时优雅穿过玻璃层）
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if case .error(let message) = coordinator.phase {
                            errorNoticeRow(message: message)
                                .padding(.bottom, 8)
                        }

                        if coordinator.history.isEmpty {
                            minimalEmptyState
                                .frame(maxWidth: .infinity)
                                .padding(.top, 96)
                        } else {
                            ForEach(coordinator.history) { segment in
                                transcriptRow(segment)
                                    .id(segment.id)
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 68)
                    .padding(.bottom, 136)
                }
                .mask(
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: 18)
                        Rectangle().fill(.black)
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 28)
                    }
                )
                .onChange(of: coordinator.history.count) { _, _ in
                    if let lastID = coordinator.history.last?.id {
                        withAnimation(reduceMotion ? nil : JoTokens.springPanel) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            // L2 悬浮顶部存在感栏与玻璃图标胶囊
            VStack {
                floatingTopBar
                    .padding(.leading, isSidebarOpen ? 0 : 68)
                Spacer()
                // L3 悬浮底部实时字幕控制舱
                floatingLiveDock
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
    }

    // MARK: - L2 悬浮顶部 Liquid Glass 状态栏

    private var floatingTopBar: some View {
        HStack(spacing: 8) {
            // 左侧：折叠侧栏 + 当前会话存在感胶囊
            HStack(spacing: 6) {
                JoIconButton(
                    systemName: "sidebar.left",
                    help: isSidebarOpen ? "折叠侧边栏" : "展开侧边栏",
                    size: 28,
                    iconSize: 13
                ) {
                    isSidebarOpen.toggle()
                }

                HStack(spacing: 6) {
                    if isShowingWarmupSpinner {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Circle()
                            .fill(phaseDotColor)
                            .frame(width: 6.5, height: 6.5)
                    }

                    Text(presenceTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(JoTokens.textPrimary)
                        .lineLimit(1)

                    Text("·")
                        .foregroundStyle(JoTokens.textMuted)

                    Text(coordinator.languagePair.badgeText)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(JoTokens.textSecondary)
                }
                .padding(.trailing, 8)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .glassEffect(.regular, in: Capsule())

            Spacer()

            // 右侧：共享玻璃胶囊图标操作栏（图标优先去文字噪音）
            HStack(spacing: 2) {
                JoIconButton(
                    systemName: coordinator.appearance.isOverlayVisible ? "captions.bubble.fill" : "captions.bubble",
                    help: coordinator.appearance.isOverlayVisible ? "隐藏悬浮字幕条 (⌘⇧H)" : "显示悬浮字幕条 (⌘⇧H)",
                    isActive: coordinator.appearance.isOverlayVisible
                ) {
                    coordinator.appearance.isOverlayVisible.toggle()
                }

                JoIconButton(
                    systemName: coordinator.appearance.isClickThroughLocked ? "lock.fill" : "lock.open",
                    help: coordinator.appearance.isClickThroughLocked ? "解锁悬浮窗拖拽 (⌘⇧L)" : "锁定鼠标点击穿透 (⌘⇧L)",
                    isActive: coordinator.appearance.isClickThroughLocked
                ) {
                    coordinator.appearance.isClickThroughLocked.toggle()
                }

                Rectangle()
                    .fill(JoTokens.borderHairline)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 4)

                JoIconButton(
                    systemName: copiedFeedback ? "checkmark" : "doc.on.doc",
                    help: "复制全部双语字幕",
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
                    systemName: "square.and.arrow.up",
                    help: "导出双语 .srt 字幕文件"
                ) {
                    appModel.exportSRT()
                }
                .disabled(coordinator.history.isEmpty)

                JoIconButton(
                    systemName: "trash",
                    help: "清空字幕历史 (⌘K)"
                ) {
                    coordinator.clearTranscript()
                }
                .disabled(coordinator.history.isEmpty && coordinator.activeSubtitle.isEmpty)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .glassEffect(.regular.interactive(), in: Capsule())
        }
    }

    // MARK: - L3 悬浮核心实时字幕舱（Liquid Glass，不叠加不透明底色与生硬外边框）

    private var floatingLiveDock: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                if coordinator.activeSubtitle.isEmpty {
                    HStack(spacing: 6) {
                        if case .preparingModels = coordinator.phase {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: coordinator.phase.isActive ? "waveform" : "sparkles")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(coordinator.phase.isActive ? JoTokens.statusRunning : JoTokens.textMuted)
                                .symbolEffect(.variableColor.iterative, isActive: coordinator.phase.isActive && !reduceMotion)
                        }
                        Text(liveDockPlaceholder)
                            .font(.system(size: 13))
                            .foregroundStyle(JoTokens.textSecondary)
                            .lineLimit(1)
                    }
                } else {
                    Text(coordinator.activeSubtitle.sourceText)
                        .font(.system(size: 12.5))
                        .foregroundStyle(JoTokens.textSecondary)
                        .lineLimit(2)
                        .textSelection(.enabled)

                    if !coordinator.activeSubtitle.translatedText.isEmpty {
                        Text(coordinator.activeSubtitle.translatedText)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(JoTokens.textPrimary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    } else if coordinator.activeSubtitle.isTranslating {
                        Text("翻译中…")
                            .font(.system(size: 13))
                            .foregroundStyle(JoTokens.textMuted)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // 主操作圆形/胶囊高反差按钮（预热中按 Jo Design 规范禁用：中性底 surface.pill + text.muted）
            let isPreparing = isShowingWarmupSpinner
            Button {
                Task {
                    await coordinator.toggleSession()
                }
            } label: {
                HStack(spacing: 6) {
                    if isPreparing {
                        ProgressView()
                            .controlSize(.mini)
                        Text("预热中")
                            .font(.system(size: 12.5, weight: .semibold))
                    } else {
                        Image(systemName: coordinator.phase.isActive ? "stop.fill" : "play.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text(coordinator.phase.isActive ? "停止" : "开始")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                }
                .foregroundStyle(
                    isPreparing
                        ? JoTokens.textMuted
                        : (coordinator.phase.isActive ? Color.white : JoTokens.actionOnPrimary)
                )
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(
                    isPreparing
                        ? JoTokens.surfacePill
                        : (coordinator.phase.isActive ? JoTokens.statusDanger : JoTokens.actionPrimary),
                    in: Capsule()
                )
            }
            .buttonStyle(JoSpringButtonStyle(.capsule))
            .focusEffectDisabled()
            .disabled(isPreparing)
            .help(isPreparing ? "正在预热离线模型，请稍候" : (coordinator.phase.isActive ? "停止实时字幕 (⌘⇧S)" : "开始离线实时字幕 (⌘⇧S)"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassEffect(
            .regular.interactive(),
            in: RoundedRectangle(cornerRadius: JoTokens.radiusOverlay, style: .continuous)
        )
        .animation(reduceMotion ? nil : JoTokens.springControl, value: coordinator.activeSubtitle)
    }

    // MARK: - L0 实底字幕行与极简空态

    private func transcriptRow(_ segment: SubtitleSegment) -> some View {
        let isHovered = hoveredSegmentID == segment.id
        return HStack(alignment: .top, spacing: 14) {
            Text(segment.timestamp, format: .dateTime.hour().minute().second())
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(JoTokens.textMuted)
                .frame(width: 56, alignment: .leading)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(segment.sourceText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(JoTokens.textSecondary)
                    .textSelection(.enabled)

                Text(segment.translatedText)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(JoTokens.textPrimary)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            JoIconButton(
                systemName: "doc.on.doc",
                help: "复制此句双语字幕",
                size: 24,
                iconSize: 11
            ) {
                appModel.copyToPasteboard("\(segment.sourceText)\n\(segment.translatedText)")
            }
            .opacity(isHovered ? 1 : 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            isHovered ? JoTokens.surfaceSubtle : JoTokens.surfaceClear,
            in: RoundedRectangle(cornerRadius: JoTokens.radiusCard, style: .continuous)
        )
        .onHover { hovering in
            hoveredSegmentID = hovering ? segment.id : (hoveredSegmentID == segment.id ? nil : hoveredSegmentID)
        }
    }

    private var minimalEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "captions.bubble")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(JoTokens.textMuted)

            Text("暂无字幕记录")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(JoTokens.textPrimary)

            Text("选定视频播放器或系统音频，点击底部「开始」即可纯离线生成双语悬浮字幕")
                .font(.system(size: 12))
                .foregroundStyle(JoTokens.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
    }

    private func errorNoticeRow(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(JoTokens.statusWarning)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(JoTokens.textPrimary)
            Spacer()
            if message.contains("权限") {
                Button("系统设置") {
                    appModel.openScreenRecordingSettings()
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(JoTokens.actionOnPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(JoTokens.actionPrimary, in: Capsule())
                .buttonStyle(JoSpringButtonStyle(.capsule))
                .focusEffectDisabled()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            JoTokens.surfaceSubtle,
            in: RoundedRectangle(cornerRadius: JoTokens.radiusCard, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: JoTokens.radiusCard, style: .continuous)
                .strokeBorder(JoTokens.borderControl, lineWidth: 1)
        }
    }

    // MARK: - 状态文案计算

    private var phaseDotColor: Color {
        switch coordinator.phase {
        case .listening:
            return coordinator.activeSubtitle.isSpeechDetected ? JoTokens.statusSuccess : JoTokens.statusRunning
        case .preparingModels:
            return JoTokens.statusWarning
        case .error:
            return JoTokens.statusDanger
        case .idle:
            return coordinator.assetReadiness.isFullyOfflineReady ? JoTokens.statusSuccess : JoTokens.textMuted
        }
    }

    private var isShowingWarmupSpinner: Bool {
        if case .preparingModels = coordinator.phase { return true }
        return !coordinator.phase.isActive && coordinator.isPrewarmingInBackground
    }

    private var presenceTitle: String {
        switch coordinator.phase {
        case .listening:
            return "监听中 · \(coordinator.selectedSource.title)"
        case .preparingModels(_, let message):
            return message
        case .error:
            return "需要处理"
        case .idle:
            if coordinator.isPrewarmingInBackground {
                return "正在预热模型…"
            }
            if !coordinator.history.isEmpty {
                return "\(coordinator.history.count) 条字幕"
            }
            return coordinator.isEngineWarmedUp ? "已就绪" : "待机"
        }
    }

    private var liveDockPlaceholder: String {
        switch coordinator.phase {
        case .listening:
            return "等待音频输入…"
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
