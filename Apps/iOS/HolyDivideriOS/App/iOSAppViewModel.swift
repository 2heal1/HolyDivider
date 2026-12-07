import Foundation
import HolyDividerCore
import Observation
import Photos
import UIKit

/// iOS 应用级状态宿主：持有共享 SubtitleSessionCoordinator、画中画控制器、ReplayKit 内录连接状态与录屏导出相册开关
@MainActor
@Observable
final class iOSAppViewModel {
    private final class WeakBox: @unchecked Sendable {
        weak var value: iOSAppViewModel?
    }

    private static let saveRecordingPrefKey = "HolyDivider.Pref.SaveRecordingToPhotos"

    var coordinator: SubtitleSessionCoordinator
    let pipController = SubtitlePiPController()
    private let audioCaptureProvider: iOSAudioCaptureProvider
    var isBroadcastConnected: Bool = false
    var saveRecordingToPhotos: Bool = false
    var photoPermissionError: String?
    var recordingExportToast: String?
    private var isStoppingSession = false

    init() {
        let box = WeakBox()
        let capturer = iOSAudioCaptureProvider(
            onBroadcastStateChange: { active in
                Task { @MainActor in
                    guard let vm = box.value else { return }
                    let wasConnected = vm.isBroadcastConnected
                    vm.isBroadcastConnected = active
                    // 当用户在系统顶部红条/灵动岛点击「停止直播」结束屏幕共享时，自动联动结束翻译并收起画中画
                    if wasConnected && !active && !vm.isStoppingSession && vm.coordinator.phase.isActive {
                        await vm.handleExternalBroadcastEnded()
                    }
                }
            },
            onExtensionDiagnostic: { msg in
                guard msg.hasPrefix("EXT_VIDEO_SAVED") else { return }
                Task { @MainActor in
                    if msg.contains("ok=true") {
                        box.value?.showExportToast("录屏视频已保存至系统相册")
                    } else if !msg.contains("no_frames") {
                        box.value?.showExportToast("录屏保存失败，请检查相册权限或剩余空间")
                    }
                }
            }
        )
        self.audioCaptureProvider = capturer
        self.coordinator = SubtitleSessionCoordinator(audioCapturer: capturer)
        self.coordinator.selectedSource = .iosBroadcastDefault

        let savedToggle = UserDefaults.standard.bool(forKey: Self.saveRecordingPrefKey)
        if savedToggle {
            let auth = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            let allowed = (auth == .authorized || auth == .limited)
            self.saveRecordingToPhotos = allowed
            HolyDividerIOSIPC.setSaveRecordingToPhotosEnabled(allowed)
            capturer.updateSaveRecordingPreference(allowed)
        } else {
            self.saveRecordingToPhotos = false
            HolyDividerIOSIPC.setSaveRecordingToPhotosEnabled(false)
            capturer.updateSaveRecordingPreference(false)
        }

        box.value = self

        // 用户在悬浮画中画字幕窗点击暂停/终止（⏸）或关闭（×）时，一键联动停止共享屏幕与实时翻译
        self.pipController.onUserRequestedStopFromPiP = {
            Task { @MainActor in
                guard let vm = box.value, vm.coordinator.phase.isActive else { return }
                await vm.stopSessionAndBroadcast()
            }
        }
    }

    func bootstrap() async {
        HolyDividerIOSIPC.setSaveRecordingToPhotosEnabled(saveRecordingToPhotos)
        audioCaptureProvider.updateSaveRecordingPreference(saveRecordingToPhotos)
        await coordinator.performStartupStorageMaintenance()
        await coordinator.refreshAudioSources()
        await coordinator.refreshAssetReadiness()
        coordinator.prewarmEnginesInBackground()
    }

    /// 切换「保存录屏视频到系统相册」，首次开启时自动请求系统相册仅添加权限（`.addOnly`）
    func setSaveRecordingToPhotos(_ enabled: Bool) async {
        photoPermissionError = nil
        if !enabled {
            saveRecordingToPhotos = false
            UserDefaults.standard.set(false, forKey: Self.saveRecordingPrefKey)
            HolyDividerIOSIPC.setSaveRecordingToPhotosEnabled(false)
            audioCaptureProvider.updateSaveRecordingPreference(false)
            return
        }

        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }

        if status == .authorized || status == .limited {
            saveRecordingToPhotos = true
            UserDefaults.standard.set(true, forKey: Self.saveRecordingPrefKey)
            HolyDividerIOSIPC.setSaveRecordingToPhotosEnabled(true)
            audioCaptureProvider.updateSaveRecordingPreference(true)
        } else {
            saveRecordingToPhotos = false
            UserDefaults.standard.set(false, forKey: Self.saveRecordingPrefKey)
            HolyDividerIOSIPC.setSaveRecordingToPhotosEnabled(false)
            audioCaptureProvider.updateSaveRecordingPreference(false)
            photoPermissionError = "未获得相册写入权限，请在系统「设置 → 隐私与安全性 → 照片」中允许 HolyDivider 添加照片。"
        }
    }

    /// 主界面「停止」或画中画悬浮窗「终止/关闭」触发：同步结束屏幕共享、保存 MP4 至相册、停止翻译并收起画中画
    func stopSessionAndBroadcast() async {
        guard !isStoppingSession else { return }
        isStoppingSession = true
        defer { isStoppingSession = false }

        let expectsPhotoSave = saveRecordingToPhotos
            && coordinator.selectedSource.kind == .iosBroadcastExtension
            && isBroadcastConnected

        pipController.stopPiPIfActive()

        if coordinator.selectedSource.kind == .iosBroadcastExtension {
            audioCaptureProvider.sendStopBroadcastToExtension()
        }

        if expectsPhotoSave {
            showExportToast("正在合成并保存录屏至相册…")
            try? await Task.sleep(for: .milliseconds(900))
        }

        await coordinator.stop()

        if expectsPhotoSave && recordingExportToast == "正在合成并保存录屏至相册…" {
            showExportToast("录屏视频已保存至系统相册")
        }
    }

    /// 用户从系统顶部红条/灵动岛停止了屏幕直播：扩展已完成视频落盘入库，主 App 自动收起画中画并停止翻译
    private func handleExternalBroadcastEnded() async {
        guard !isStoppingSession else { return }
        isStoppingSession = true
        defer { isStoppingSession = false }

        pipController.stopPiPIfActive()
        try? await Task.sleep(for: .milliseconds(250))
        await coordinator.stop()
    }

    func showExportToast(_ text: String) {
        recordingExportToast = text
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.0))
            if self.recordingExportToast == text {
                self.recordingExportToast = nil
            }
        }
    }

    func syncPiP() {
        pipController.updateSubtitle(coordinator: coordinator)
    }

    func togglePiP() {
        pipController.togglePiP(coordinator: coordinator)
    }

    func copyToPasteboard(_ text: String) {
        UIPasteboard.general.string = text
    }
}
