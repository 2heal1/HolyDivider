import AppKit
import HolyDividerCore
import SwiftUI

/// 全屏穿透置顶悬浮字幕窗口控制器（支持 macOS 原生全屏视频空间叠加与鼠标点击穿透）
@MainActor
final class SubtitleOverlayController {
    private var panel: OverlayPanel?
    private let frameDefaultsKey = "HolyDivider.OverlayPanelFrame"

    private final class OverlayPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    func attach(coordinator: SubtitleSessionCoordinator) {
        if panel == nil {
            let initialFrame = loadSavedFrame() ?? defaultFrame()
            let newPanel = OverlayPanel(
                contentRect: initialFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.level = .statusBar
            newPanel.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
                .stationary,
                .ignoresCycle
            ]
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = true
            newPanel.hidesOnDeactivate = false
            newPanel.isFloatingPanel = true
            newPanel.isMovableByWindowBackground = true

            let hostingView = NSHostingView(
                rootView: SubtitleOverlayView(
                    coordinator: coordinator,
                    onResetPosition: { [weak self] in
                        self?.resetPosition()
                    }
                )
            )
            hostingView.wantsLayer = true
            hostingView.layer?.backgroundColor = NSColor.clear.cgColor
            newPanel.contentView = hostingView

            NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification,
                object: newPanel,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.saveCurrentFrame()
                }
            }

            self.panel = newPanel
        }

        syncAppearance(coordinator.appearance)
    }

    func syncAppearance(_ appearance: OverlayAppearanceConfig) {
        guard let panel else { return }
        panel.ignoresMouseEvents = appearance.isClickThroughLocked
        panel.isMovableByWindowBackground = !appearance.isClickThroughLocked

        if appearance.isOverlayVisible {
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }

    func resetPosition() {
        guard let panel else { return }
        let target = defaultFrame()
        panel.setFrame(target, display: true, animate: true)
        saveCurrentFrame()
    }

    private func defaultFrame() -> NSRect {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width: CGFloat = min(840, screenFrame.width - 120)
        let height: CGFloat = 148
        let x = screenFrame.midX - width / 2
        let y = screenFrame.minY + 56
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func saveCurrentFrame() {
        guard let panel else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: frameDefaultsKey)
    }

    private func loadSavedFrame() -> NSRect? {
        guard let raw = UserDefaults.standard.string(forKey: frameDefaultsKey) else { return nil }
        let rect = NSRectFromString(raw)
        guard rect.width >= 320, rect.height >= 90 else { return nil }
        // 确保恢复位置仍在当前任一屏幕可见区域内
        let isOnAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(rect) }
        return isOnAnyScreen ? rect : nil
    }
}
