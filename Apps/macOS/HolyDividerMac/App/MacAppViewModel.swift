import AppKit
import Foundation
import HolyDividerCore
import Observation
import UniformTypeIdentifiers

/// macOS 应用级状态宿主：持有跨端 Coordinator、悬浮窗控制器与文件导出能力
@MainActor
@Observable
final class MacAppViewModel {
    var coordinator: SubtitleSessionCoordinator
    let overlayController = SubtitleOverlayController()

    init() {
        let capturer = MacSystemAudioCapturer()
        self.coordinator = SubtitleSessionCoordinator(audioCapturer: capturer)
    }

    func bootstrap() async {
        overlayController.attach(coordinator: coordinator)
        await coordinator.performStartupStorageMaintenance()
        await coordinator.refreshAudioSources()
        await coordinator.refreshAssetReadiness()
        coordinator.prewarmEnginesInBackground()
    }

    func syncOverlay() {
        overlayController.attach(coordinator: coordinator)
        overlayController.syncAppearance(coordinator.appearance)
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func exportSRT() {
        let content = coordinator.formattedSRTText()
        guard !content.isEmpty else { return }

        let panel = NSSavePanel()
        panel.title = "导出双语字幕"
        panel.nameFieldStringValue = defaultExportFilename(ext: "srt")
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText, .plainText]

        if panel.runModal() == .OK, let url = panel.url {
            try? content.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func defaultExportFilename(ext: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "HolyDivider-\(formatter.string(from: Date())).\(ext)"
    }
}
