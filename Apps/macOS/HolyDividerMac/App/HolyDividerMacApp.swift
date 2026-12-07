import HolyDividerCore
import SwiftUI

@main
struct HolyDividerMacApp: App {
    @State private var appModel = MacAppViewModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("HolyDivider", id: "main-console") {
            MainConsoleView(appModel: appModel)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 940, height: 620)
        .commands {
            CommandMenu("字幕控制") {
                Button(appModel.coordinator.phase.isActive ? "停止实时字幕" : "开始离线字幕") {
                    Task {
                        await appModel.coordinator.toggleSession()
                    }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button(appModel.coordinator.appearance.isOverlayVisible ? "隐藏悬浮字幕条" : "显示悬浮字幕条") {
                    appModel.coordinator.appearance.isOverlayVisible.toggle()
                    appModel.syncOverlay()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])

                Button(appModel.coordinator.appearance.isClickThroughLocked ? "解锁悬浮窗拖拽" : "锁定鼠标点击穿透") {
                    appModel.coordinator.appearance.isClickThroughLocked.toggle()
                    appModel.syncOverlay()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                Divider()

                Button("导出双语 .srt 字幕…") {
                    appModel.exportSRT()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(appModel.coordinator.history.isEmpty)

                Button("清空当前字幕历史") {
                    appModel.coordinator.clearTranscript()
                }
                .keyboardShortcut("k", modifiers: [.command])
                .disabled(appModel.coordinator.history.isEmpty && appModel.coordinator.activeSubtitle.isEmpty)
            }
        }

        MenuBarExtra {
            menuBarContent
        } label: {
            Image(systemName: appModel.coordinator.phase.isActive ? "captions.bubble.fill" : "captions.bubble")
        }
    }

    @ViewBuilder
    private var menuBarContent: some View {
        Button(appModel.coordinator.phase.isActive ? "停止实时字幕" : "开始离线字幕") {
            Task {
                await appModel.coordinator.toggleSession()
            }
        }
        .keyboardShortcut("s", modifiers: [.command, .shift])

        Divider()

        Toggle("显示悬浮字幕条", isOn: $appModel.coordinator.appearance.isOverlayVisible)
            .onChange(of: appModel.coordinator.appearance.isOverlayVisible) { _, _ in
                appModel.syncOverlay()
            }

        Toggle("锁定鼠标点击穿透", isOn: $appModel.coordinator.appearance.isClickThroughLocked)
            .onChange(of: appModel.coordinator.appearance.isClickThroughLocked) { _, _ in
                appModel.syncOverlay()
            }

        Button("重置悬浮窗位置") {
            appModel.overlayController.resetPosition()
        }

        Divider()

        Menu("快速切换语种 (\(appModel.coordinator.languagePair.badgeText))") {
            ForEach(LanguagePair.quickPresets, id: \.self) { preset in
                Button(preset.badgeText) {
                    Task {
                        await appModel.coordinator.selectLanguagePair(preset)
                    }
                }
            }
        }

        Divider()

        Button("打开主控制台") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main-console")
        }

        Button("退出 HolyDivider") {
            Task {
                await appModel.coordinator.stop()
                NSApplication.shared.terminate(nil)
            }
        }
        .keyboardShortcut("q")
    }
}
