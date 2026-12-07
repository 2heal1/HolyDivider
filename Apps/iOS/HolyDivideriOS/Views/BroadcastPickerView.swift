import HolyDividerCore
import ReplayKit
import SwiftUI
import UIKit

/// 持有隐藏的 RPSystemBroadcastPickerView，允许主界面「开始」进入监听态时自动拉起系统屏幕直播确认弹窗
@MainActor
final class BroadcastPickerTrigger {
    fileprivate weak var pickerView: RPSystemBroadcastPickerView?

    @discardableResult
    func presentSystemBroadcastSheet() -> Bool {
        guard let pickerView else {
            DiagnosticLogger.shared.log("PICKER_TRIGGER_FAIL pickerView=nil")
            return false
        }
        if let button = Self.findButton(in: pickerView) {
            DiagnosticLogger.shared.log("PICKER_TRIGGER_OK button=\(type(of: button))")
            button.sendActions(for: .touchUpInside)
            return true
        }
        DiagnosticLogger.shared.log(
            "PICKER_TRIGGER_FAIL no UIButton subviews=\(pickerView.subviews.map { String(describing: type(of: $0)) })"
        )
        return false
    }

    private static func findButton(in view: UIView) -> UIButton? {
        for subview in view.subviews {
            if let button = subview as? UIButton {
                return button
            }
            if let nested = findButton(in: subview) {
                return nested
            }
        }
        return nil
    }
}

/// 隐藏宿主视图：挂载 RPSystemBroadcastPickerView 供「开始」自动触发
struct HiddenBroadcastPickerHost: UIViewRepresentable {
    let trigger: BroadcastPickerTrigger

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = HolyDividerIOSIPC.broadcastExtensionBundleID
        picker.showsMicrophoneButton = false
        trigger.pickerView = picker
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = HolyDividerIOSIPC.broadcastExtensionBundleID
        trigger.pickerView = uiView
    }
}

/// 透明原生热区容器：覆盖在自定义胶囊按钮之上，确保用户手动点击也能 100% 触发原生 ReplayKit 弹窗
final class TransparentBroadcastPickerContainer: UIView {
    let picker = RPSystemBroadcastPickerView(frame: .zero)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        picker.preferredExtension = HolyDividerIOSIPC.broadcastExtensionBundleID
        picker.showsMicrophoneButton = false
        picker.alpha = 0.02 // UIKit 保持 >= 0.01 以正常响应触摸
        addSubview(picker)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        picker.frame = bounds
        for subview in picker.subviews {
            subview.frame = picker.bounds
        }
    }
}

struct TransparentBroadcastPickerOverlay: UIViewRepresentable {
    func makeUIView(context: Context) -> TransparentBroadcastPickerContainer {
        TransparentBroadcastPickerContainer()
    }

    func updateUIView(_ uiView: TransparentBroadcastPickerContainer, context: Context) {
        uiView.picker.preferredExtension = HolyDividerIOSIPC.broadcastExtensionBundleID
    }
}
