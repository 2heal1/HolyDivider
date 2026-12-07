import HolyDividerCore
import SwiftUI

/// 全屏视频/直播悬浮双语字幕舱（Jo Design L3 悬浮玻璃 + 零色度深炭底衬 + 图标优先微交互）
struct SubtitleOverlayView: View {
    @Bindable var coordinator: SubtitleSessionCoordinator
    let onResetPosition: () -> Void

    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var appearance: OverlayAppearanceConfig {
        coordinator.appearance
    }

    var body: some View {
        VStack(spacing: 8) {
            if isHovering && !appearance.isClickThroughLocked {
                floatingToolbar
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            subtitleContent
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .background {
            ZStack {
                VisualEffectBackground(material: .hudWindow, blendingMode: .behindWindow)
                // 零色度深炭黑（#0f0f12），严禁纯黑 #000000
                Color(nsColor: NSColor(
                    srgbRed: 15.0 / 255.0,
                    green: 15.0 / 255.0,
                    blue: 18.0 / 255.0,
                    alpha: CGFloat(appearance.backgroundOpacity)
                ))
            }
            .clipShape(RoundedRectangle(cornerRadius: JoTokens.radiusOverlay, style: .continuous))
        }
        .overlay {
            // 1px 细腻玻璃描边 + 顶部微弱镜面高光
            RoundedRectangle(cornerRadius: JoTokens.radiusOverlay, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(isHovering && !appearance.isClickThroughLocked ? 0.24 : 0.14),
                            Color.white.opacity(0.06)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        }
        .animation(reduceMotion ? nil : JoTokens.springControl, value: isHovering)
        .animation(reduceMotion ? nil : JoTokens.springControl, value: coordinator.activeSubtitle)
        .onHover { hovering in
            isHovering = hovering
        }
    }

    private var floatingToolbar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)
                Text(coordinator.languagePair.badgeText)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.86))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.09), in: Capsule())

            Spacer()

            // 同心胶囊：显示模式快切
            HStack(spacing: 2) {
                ForEach(SubtitleDisplayMode.allCases) { mode in
                    let isSelected = appearance.displayMode == mode
                    Button {
                        coordinator.appearance.displayMode = mode
                    } label: {
                        Text(shortLabel(for: mode))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(isSelected ? Color(nsColor: NSColor(srgbRed: 0.04, green: 0.04, blue: 0.05, alpha: 1)) : .white.opacity(0.76))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(isSelected ? Color.white : Color.clear, in: Capsule())
                    }
                    .buttonStyle(JoSpringButtonStyle(.capsule))
                    .focusEffectDisabled()
                }
            }
            .padding(2)
            .background(Color.white.opacity(0.09), in: Capsule())

            // 字号微调
            overlayIconButton(systemName: "textformat.size.smaller", help: "缩小字号") {
                coordinator.appearance.fontSize = max(15, coordinator.appearance.fontSize - 2)
            }
            overlayIconButton(systemName: "textformat.size.larger", help: "放大字号") {
                coordinator.appearance.fontSize = min(34, coordinator.appearance.fontSize + 2)
            }

            overlayIconButton(systemName: "arrow.counterclockwise", help: "重置位置", action: onResetPosition)
            overlayIconButton(systemName: "lock.fill", help: "锁定鼠标穿透（可在菜单栏解锁）") {
                coordinator.appearance.isClickThroughLocked = true
            }
            overlayIconButton(systemName: "eye.slash", help: "隐藏悬浮字幕") {
                coordinator.appearance.isOverlayVisible = false
            }
        }
    }

    @ViewBuilder
    private var subtitleContent: some View {
        let active = coordinator.activeSubtitle
        if active.isEmpty {
            HStack(spacing: 8) {
                if case .preparingModels = coordinator.phase {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: coordinator.phase.isActive ? "waveform" : "captions.bubble")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .symbolEffect(.variableColor.iterative, isActive: coordinator.phase.isActive && !reduceMotion)
                }

                Text(idleHintText)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.70))
                    .lineLimit(1)
            }
        } else {
            VStack(spacing: 6) {
                if appearance.displayMode == .bilingual || appearance.displayMode == .sourceOnly {
                    Text(active.sourceText)
                        .font(.system(
                            size: appearance.displayMode == .sourceOnly
                                ? appearance.fontSize
                                : max(13, appearance.fontSize * 0.70),
                            weight: appearance.displayMode == .sourceOnly ? .semibold : .regular
                        ))
                        .foregroundStyle(
                            appearance.displayMode == .sourceOnly
                                ? Color.white
                                : Color.white.opacity(0.70)
                        )
                        .multilineTextAlignment(.center)
                        .lineLimit(appearance.maxLinesPerTrack)
                        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                }

                if appearance.displayMode == .bilingual || appearance.displayMode == .translatedOnly {
                    let translatedDisplay = active.translatedText.isEmpty
                        ? (active.isTranslating ? "…" : "")
                        : active.translatedText

                    if !translatedDisplay.isEmpty {
                        Text(translatedDisplay)
                            .font(.system(size: appearance.fontSize, weight: .semibold))
                            .foregroundStyle(Color(nsColor: NSColor(srgbRed: 244.0 / 255.0, green: 244.0 / 255.0, blue: 246.0 / 255.0, alpha: 1)))
                            .multilineTextAlignment(.center)
                            .lineLimit(appearance.maxLinesPerTrack)
                            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                    }
                }
            }
        }
    }

    private func shortLabel(for mode: SubtitleDisplayMode) -> String {
        switch mode {
        case .bilingual: return "双语"
        case .translatedOnly: return "译"
        case .sourceOnly: return "原"
        }
    }

    private var idleHintText: String {
        switch coordinator.phase {
        case .listening:
            return "等待音频输入…"
        case .preparingModels(_, let message):
            return message
        case .error(let message):
            return message
        case .idle:
            return coordinator.isPrewarmingInBackground
                ? "正在预热模型…"
                : "拖拽定位 · 点击开始"
        }
    }

    private var statusDotColor: Color {
        switch coordinator.phase {
        case .listening:
            return coordinator.activeSubtitle.isSpeechDetected ? JoTokens.statusSuccess : JoTokens.statusRunning
        case .preparingModels:
            return JoTokens.statusWarning
        case .error:
            return JoTokens.statusDanger
        case .idle:
            return .white.opacity(0.42)
        }
    }

    private func overlayIconButton(
        systemName: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.84))
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(0.10), in: Circle())
        }
        .buttonStyle(JoSpringButtonStyle(.icon))
        .focusEffectDisabled()
        .help(help)
        .accessibilityLabel(help)
    }
}
