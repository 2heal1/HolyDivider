import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import HolyDividerCore
import Observation
import SwiftUI
import UIKit

/// 基于 iOS 原生画中画 (AVPictureInPictureController + AVSampleBufferDisplayLayer) 的跨 App 悬浮字幕引擎
/// 切到 YouTube / B站 / Twitch / Safari 看视频时，实时双语字幕以画中画形式悬浮在视频画面上方
@MainActor
@Observable
final class SubtitlePiPController: NSObject {
    var isPiPActive: Bool = false
    var isPiPSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    /// 用户在画中画悬浮窗上点击暂停/终止（⏸）或左上角关闭（×）时回调，联动停止录屏并结束翻译
    var onUserRequestedStopFromPiP: (() -> Void)?

    let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var frameTimer: Timer?
    private var isRestoringUserInterface = false
    private var isProgrammaticStop = false
    private var lastRenderedSource: String = ""
    private var lastRenderedTranslated: String = ""
    private var lastDisplayMode: SubtitleDisplayMode = .bilingual
    private var lastStatusHint: String = ""

    private let frameSize = CGSize(width: 680, height: 176)

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        configurePiPIfSupported()
    }

    private func configurePiPIfSupported() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        // 隐藏快进/快退按钮，只保留干净的字幕视窗
        controller.requiresLinearPlayback = true
        self.pipController = controller
    }

    func togglePiP(coordinator: SubtitleSessionCoordinator) {
        guard let pipController else { return }
        if pipController.isPictureInPictureActive {
            stopPiPIfActive()
        } else {
            isRestoringUserInterface = false
            isProgrammaticStop = false
            renderAndEnqueueFrame(coordinator: coordinator, force: true)
            startHeartbeat(coordinator: coordinator)
            pipController.startPictureInPicture()
        }
    }

    func stopPiPIfActive() {
        guard let pipController, pipController.isPictureInPictureActive else { return }
        isProgrammaticStop = true
        pipController.stopPictureInPicture()
    }

    func updateSubtitle(coordinator: SubtitleSessionCoordinator) {
        renderAndEnqueueFrame(coordinator: coordinator, force: false)
    }

    func stopHeartbeat() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    private func startHeartbeat(coordinator: SubtitleSessionCoordinator) {
        frameTimer?.invalidate()
        // PiP 活跃时每秒保底推 1 帧维持时钟活跃，字幕变化时实时即时重绘
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self, weak coordinator] _ in
            Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                self.renderAndEnqueueFrame(coordinator: coordinator, force: true)
            }
        }
    }

    private func renderAndEnqueueFrame(coordinator: SubtitleSessionCoordinator, force: Bool) {
        let active = coordinator.activeSubtitle
        let mode = coordinator.appearance.displayMode
        let hint: String
        switch coordinator.phase {
        case .listening:
            hint = "等待音频输入…"
        case .preparingModels(_, let message):
            hint = message
        case .error(let msg):
            hint = msg
        case .idle:
            hint = "HolyDivider · \(coordinator.languagePair.badgeText)"
        }

        if !force
            && active.sourceText == lastRenderedSource
            && active.translatedText == lastRenderedTranslated
            && mode == lastDisplayMode
            && hint == lastStatusHint {
            return
        }

        lastRenderedSource = active.sourceText
        lastRenderedTranslated = active.translatedText
        lastDisplayMode = mode
        lastStatusHint = hint

        guard let sampleBuffer = makeSubtitleSampleBuffer(
            source: active.sourceText,
            translated: active.translatedText,
            mode: mode,
            hint: hint
        ) else {
            return
        }

        if displayLayer.sampleBufferRenderer.status == .failed {
            displayLayer.sampleBufferRenderer.flush()
        }
        displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
    }

    // MARK: - CoreGraphics -> CVPixelBuffer -> CMSampleBuffer

    private func makeSubtitleSampleBuffer(
        source: String,
        translated: String,
        mode: SubtitleDisplayMode,
        hint: String
    ) -> CMSampleBuffer? {
        let width = Int(frameSize.width)
        let height = Int(frameSize.height)

        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Jo Design 零色度深炭黑背景 (#0f0f12)，严禁纯黑 #000000
        ctx.setFillColor(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 18.0 / 255.0, alpha: 1.0)
        ctx.fill(CGRect(origin: .zero, size: frameSize))

        // 翻转坐标系用于 UIKit 文本绘制
        ctx.translateBy(x: 0, y: frameSize.height)
        ctx.scaleBy(x: 1, y: -1)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        let contentRect = CGRect(x: 28, y: 18, width: frameSize.width - 56, height: frameSize.height - 36)
        let hasText = !source.isEmpty || !translated.isEmpty

        if !hasText {
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 22, weight: .medium),
                .foregroundColor: UIColor(white: 0.72, alpha: 1.0),
                .paragraphStyle: paragraph
            ]
            let attrHint = NSAttributedString(string: hint, attributes: hintAttrs)
            let size = attrHint.boundingRect(with: contentRect.size, options: .usesLineFragmentOrigin, context: nil)
            let drawRect = CGRect(
                x: contentRect.minX,
                y: contentRect.midY - size.height / 2,
                width: contentRect.width,
                height: size.height + 4
            )
            attrHint.draw(in: drawRect)
        } else {
            var blocks: [NSAttributedString] = []
            if (mode == .bilingual || mode == .sourceOnly) && !source.isEmpty {
                let fontSize: CGFloat = (mode == .sourceOnly) ? 28 : 20
                let color = (mode == .sourceOnly)
                    ? UIColor(red: 244 / 255, green: 244 / 255, blue: 246 / 255, alpha: 1)
                    : UIColor(red: 161 / 255, green: 161 / 255, blue: 170 / 255, alpha: 1)
                blocks.append(NSAttributedString(string: source, attributes: [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: mode == .sourceOnly ? .semibold : .regular),
                    .foregroundColor: color,
                    .paragraphStyle: paragraph
                ]))
            }
            if (mode == .bilingual || mode == .translatedOnly) && !translated.isEmpty {
                blocks.append(NSAttributedString(string: translated, attributes: [
                    .font: UIFont.systemFont(ofSize: 29, weight: .semibold),
                    .foregroundColor: UIColor(red: 244 / 255, green: 244 / 255, blue: 246 / 255, alpha: 1),
                    .paragraphStyle: paragraph
                ]))
            }

            let combined = NSMutableAttributedString()
            for (idx, block) in blocks.enumerated() {
                if idx > 0 { combined.append(NSAttributedString(string: "\n")) }
                combined.append(block)
            }
            let bounds = combined.boundingRect(with: contentRect.size, options: .usesLineFragmentOrigin, context: nil)
            let clampedHeight = min(contentRect.height, bounds.height + 6)
            let drawRect = CGRect(
                x: contentRect.minX,
                y: contentRect.midY - clampedHeight / 2,
                width: contentRect.width,
                height: clampedHeight
            )
            combined.draw(in: drawRect)
        }

        var formatDesc: CMVideoFormatDescription?
        let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &formatDesc
        )
        guard descStatus == noErr, let videoFormat = formatDesc else { return nil }

        let nowPTS = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 15),
            presentationTimeStamp: nowPTS,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: videoFormat,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sb
    }
}

extension SubtitlePiPController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isRestoringUserInterface = false
            self.isProgrammaticStop = false
            self.isPiPActive = true
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor in
            // 用户点的是右上角「返回主 App」而非左上角「× 关闭」，此时仅恢复界面不终止翻译会话
            self.isRestoringUserInterface = true
        }
        completionHandler(true)
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            let userClosedDirectly = !self.isRestoringUserInterface && !self.isProgrammaticStop
            self.isPiPActive = false
            self.isRestoringUserInterface = false
            self.isProgrammaticStop = false
            self.stopHeartbeat()
            if userClosedDirectly {
                self.onUserRequestedStopFromPiP?()
            }
        }
    }
}

extension SubtitlePiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        guard !playing else { return }
        Task { @MainActor in
            // 用户点击悬浮字幕窗上的暂停/终止按钮时，同步终止屏幕共享与翻译会话
            if self.isPiPActive {
                self.onUserRequestedStopFromPiP?()
            }
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

/// 将 AVSampleBufferDisplayLayer 嵌入 SwiftUI 视图树以支持画中画拉起
struct PiPLayerHostView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> LayerContainerView {
        let view = LayerContainerView()
        view.backgroundColor = .clear
        view.attach(displayLayer)
        return view
    }

    func updateUIView(_ uiView: LayerContainerView, context: Context) {
        uiView.setNeedsLayout()
    }

    final class LayerContainerView: UIView {
        private weak var hostedLayer: AVSampleBufferDisplayLayer?

        func attach(_ layer: AVSampleBufferDisplayLayer) {
            if hostedLayer !== layer {
                layer.removeFromSuperlayer()
                self.layer.addSublayer(layer)
                hostedLayer = layer
            }
            layer.frame = bounds
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            hostedLayer?.frame = bounds
        }
    }
}
