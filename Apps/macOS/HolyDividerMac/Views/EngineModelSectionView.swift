import HolyDividerCore
import SwiftUI

/// 收敛后的精简翻译策略行（识别引擎已按 EN/JA/KO 自动锁定最优方案，无需手动切换）
struct EngineModelSectionView: View {
    @Bindable var coordinator: SubtitleSessionCoordinator

    var body: some View {
        HStack {
            Text("翻译策略")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(JoTokens.textMuted)
            Spacer()
            Picker("翻译策略", selection: $coordinator.mtEngineKind) {
                ForEach(MTEngineKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
        }
    }
}
