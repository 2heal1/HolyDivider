import SwiftUI

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// 遵循 Jo Design System 的跨平台语义色、圆角、材质与弹簧交互规范
/// - Light: Zinc 近纯中性（干净高对比）
/// - Dark: 零色度深炭黑（Chroma = 0，严禁纯黑 #000000）
/// - 同向抬升（Closer = Lighter）：浮层 > 选中卡 > 侧栏 > 主画布
public enum JoTokens {
    // MARK: - Surfaces (Light / Dark 完整语义双模式)

    public static let surfaceApp = adaptive(light: 0xFAFAFA, dark: 0x0F0F12)
    public static let surfaceCanvas = adaptive(light: 0xFFFFFF, dark: 0x0A0A0C)
    public static let surfaceSubtle = adaptive(light: 0xF4F4F5, dark: 0x18181C)
    public static let surfaceElevated = adaptive(light: 0xFFFFFF, dark: 0x1E1E23)
    public static let surfaceSelected = adaptive(light: 0xFFFFFF, dark: 0x27272D)
    public static let surfacePill = adaptive(light: 0x09090B, lightAlpha: 0.048, dark: 0x1F1F24, darkAlpha: 1.0)
    public static let surfaceHover = adaptive(light: 0x09090B, lightAlpha: 0.052, dark: 0x27272C, darkAlpha: 0.60)
    public static let surfaceClear = adaptive(light: 0xFFFFFF, lightAlpha: 0.0, dark: 0x000000, darkAlpha: 0.0)

    // MARK: - Actions

    public static let actionPrimary = adaptive(light: 0x18181B, dark: 0xF4F4F6)
    public static let actionOnPrimary = adaptive(light: 0xFFFFFF, dark: 0x09090B)

    // MARK: - Hairline Borders (Draw Each Border Once)

    public static let borderHairline = adaptive(light: 0x09090B, lightAlpha: 0.08, dark: 0xFFFFFF, darkAlpha: 0.08)
    public static let borderControl = adaptive(light: 0x09090B, lightAlpha: 0.12, dark: 0xFFFFFF, darkAlpha: 0.12)
    public static let borderStrong = adaptive(light: 0x09090B, lightAlpha: 0.22, dark: 0xFFFFFF, darkAlpha: 0.22)

    // MARK: - Typography

    public static let textPrimary = adaptive(light: 0x18181B, dark: 0xF4F4F6)
    public static let textSecondary = adaptive(light: 0x52525B, dark: 0xA1A1AA)
    public static let textMuted = adaptive(light: 0x71717A, dark: 0x71717A)

    // MARK: - Low-Saturation Semantic Status Colors

    public static let statusRunning = adaptive(light: 0x2563EB, dark: 0x60A5FA)
    public static let statusSuccess = adaptive(light: 0x16A34A, dark: 0x4ADE80)
    public static let statusWarning = adaptive(light: 0xD97706, dark: 0xFBBF24)
    public static let statusDanger = adaptive(light: 0xDC2626, dark: 0xF87171)

    // MARK: - Concentric Radii (outerRadius = innerRadius + padding)

    public static let radiusBadge: CGFloat = 6
    public static let radiusControl: CGFloat = 9
    public static let radiusCard: CGFloat = 13
    public static let radiusOverlay: CGFloat = 20
    public static let radiusCapsule: CGFloat = 999

    // MARK: - Spring Micro-Motion

    public static let springControl = Animation.spring(response: 0.28, dampingFraction: 0.80)
    public static let springPanel = Animation.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.26)

    // MARK: - Dynamic Color Helper

    private static func adaptive(
        light: UInt32,
        lightAlpha: Double = 1.0,
        dark: UInt32,
        darkAlpha: Double = 1.0
    ) -> Color {
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return nsColor(hex: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
        #elseif canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            return uiColor(hex: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
        #else
        return Color.primary
        #endif
    }

    #if os(macOS)
    private static func nsColor(hex: UInt32, alpha: Double) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: CGFloat(alpha))
    }
    #elseif canImport(UIKit)
    private static func uiColor(hex: UInt32, alpha: Double) -> UIColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return UIColor(red: r, green: g, blue: b, alpha: CGFloat(alpha))
    }
    #endif
}

/// Jo Design 弹簧按压微缩交互（尊重系统 Reduce Motion）
public enum JoPressScale: Sendable {
    case icon      // 0.92
    case capsule   // 0.96
    case card      // 0.985

    public var factor: CGFloat {
        switch self {
        case .icon: return 0.92
        case .capsule: return 0.96
        case .card: return 0.985
        }
    }
}

public struct JoSpringButtonStyle: ButtonStyle {
    private let scale: JoPressScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(_ scale: JoPressScale = .capsule) {
        self.scale = scale
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale.factor : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(reduceMotion ? nil : JoTokens.springControl, value: configuration.isPressed)
    }
}

/// 图标优先工具按钮：默认通透无边框，Hover 轻浮 `surfaceHover`，按压弹簧微缩 `0.92`
public struct JoIconButton: View {
    private let systemName: String
    private let help: String
    private let size: CGFloat
    private let iconSize: CGFloat
    private let isActive: Bool
    private let tint: Color?
    private let action: () -> Void

    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    public init(
        systemName: String,
        help: String,
        size: CGFloat = 28,
        iconSize: CGFloat = 12,
        isActive: Bool = false,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.help = help
        self.size = size
        self.iconSize = iconSize
        self.isActive = isActive
        self.tint = tint
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(foregroundColor)
                .frame(width: size, height: size)
                .background(
                    backgroundColor,
                    in: RoundedRectangle(cornerRadius: JoTokens.radiusControl, style: .continuous)
                )
        }
        .buttonStyle(JoSpringButtonStyle(.icon))
        .focusEffectDisabled()
        .onHover { hovering in
            isHovering = hovering
        }
        .help(help)
        .accessibilityLabel(help)
    }

    private var foregroundColor: Color {
        if !isEnabled { return JoTokens.textMuted.opacity(0.45) }
        if let tint { return tint }
        return isActive ? JoTokens.actionOnPrimary : (isHovering ? JoTokens.textPrimary : JoTokens.textSecondary)
    }

    private var backgroundColor: Color {
        if !isEnabled { return JoTokens.surfaceClear }
        if isActive { return JoTokens.actionPrimary }
        return isHovering ? JoTokens.surfaceHover : JoTokens.surfaceClear
    }
}
