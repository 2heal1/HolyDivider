import HolyDividerCore
import SwiftUI

/// 音频源选择与实时电平指示（Jo Design：低噪音单层描边 + 图标优先）
struct AudioSourcePickerView: View {
    @Bindable var coordinator: SubtitleSessionCoordinator
    let onOpenPermissions: () -> Void

    @State private var isRefreshing = false
    @State private var isHoveringPicker = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("音频源")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(JoTokens.textMuted)

                Spacer()

                if coordinator.availableSources.count <= 2 {
                    Button {
                        onOpenPermissions()
                    } label: {
                        Text("授权内录")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(JoTokens.statusRunning)
                    }
                    .buttonStyle(JoSpringButtonStyle(.capsule))
                    .focusEffectDisabled()
                }

                JoIconButton(
                    systemName: "arrow.clockwise",
                    help: "刷新应用列表",
                    size: 24,
                    iconSize: 11
                ) {
                    Task {
                        isRefreshing = true
                        await coordinator.refreshAudioSources()
                        isRefreshing = false
                    }
                }
                .rotationEffect(.degrees(isRefreshing ? 360 : 0))
                .animation(.linear(duration: 0.5), value: isRefreshing)
            }

            Menu {
                ForEach(coordinator.availableSources) { source in
                    Button {
                        Task {
                            await coordinator.selectAudioSource(source)
                        }
                    } label: {
                        Label(source.title, systemImage: iconName(for: source.kind))
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: iconName(for: coordinator.selectedSource.kind))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(JoTokens.textPrimary)
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(coordinator.selectedSource.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(JoTokens.textPrimary)
                            .lineLimit(1)
                        Text(coordinator.selectedSource.subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(JoTokens.textMuted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(JoTokens.textMuted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    JoTokens.surfaceSelected,
                    in: RoundedRectangle(cornerRadius: JoTokens.radiusControl, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: JoTokens.radiusControl, style: .continuous)
                        .strokeBorder(
                            isHoveringPicker ? JoTokens.borderStrong : JoTokens.borderControl,
                            lineWidth: 1
                        )
                }
            }
            .menuStyle(.borderlessButton)
            .focusEffectDisabled()
            .onHover { hovering in
                isHoveringPicker = hovering
            }

            // 极简 3pt 音频电平条
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(JoTokens.surfacePill)
                    Capsule()
                        .fill(coordinator.activeSubtitle.isSpeechDetected ? JoTokens.statusSuccess : JoTokens.statusRunning)
                        .frame(width: max(0, proxy.size.width * CGFloat(coordinator.audioLevel)))
                        .animation(.linear(duration: 0.08), value: coordinator.audioLevel)
                }
            }
            .frame(height: 3)
            .padding(.top, 2)
        }
    }

    private func iconName(for kind: AudioSourceKind) -> String {
        switch kind {
        case .systemWide: return "speaker.wave.2"
        case .application: return "macwindow"
        case .microphone: return "mic"
        case .iosBroadcastExtension: return "iphone.radiowaves.left.and.right"
        }
    }
}
