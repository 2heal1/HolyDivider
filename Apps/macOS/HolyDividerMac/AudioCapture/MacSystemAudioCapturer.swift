import AVFoundation
import CoreMedia
import Foundation
import HolyDividerCore
import ScreenCaptureKit

/// macOS 音频采集器：基于 ScreenCaptureKit 实现系统全局 / 指定 App 内录，并支持麦克风测试源
public final class MacSystemAudioCapturer: NSObject, AudioCaptureProvider, @unchecked Sendable {
    private let stateLock = NSLock()
    private var scStream: SCStream?
    private var audioEngine: AVAudioEngine?
    private var continuation: AsyncThrowingStream<CapturedAudioChunk, Error>.Continuation?
    private let sampleQueue = DispatchQueue(label: "com.holydivider.audio.capture", qos: .userInteractive)

    public override init() {
        super.init()
    }

    public func availableSources() async throws -> [AudioSourceDescriptor] {
        var result: [AudioSourceDescriptor] = [
            .systemWideDefault,
            .microphoneDefault
        ]

        let shareable = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )

        let selfBundleId = Bundle.main.bundleIdentifier
        let ignoredBundlePrefixes = [
            "com.apple.WindowManager",
            "com.apple.controlcenter",
            "com.apple.notificationcenterui",
            "com.apple.dock",
            "com.apple.Spotlight",
            "com.apple.loginwindow"
        ]

        let apps = shareable.applications
            .filter { app in
                let name = app.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return false }
                if let selfBundleId, app.bundleIdentifier == selfBundleId { return false }
                if ignoredBundlePrefixes.contains(where: { app.bundleIdentifier.hasPrefix($0) }) {
                    return false
                }
                return true
            }
            .sorted { $0.applicationName.localizedCaseInsensitiveCompare($1.applicationName) == .orderedAscending }

        var seenBundleIDs = Set<String>()
        for app in apps {
            let uniqueKey = app.bundleIdentifier.isEmpty ? "pid-\(app.processID)" : app.bundleIdentifier
            guard seenBundleIDs.insert(uniqueKey).inserted else { continue }
            result.append(
                AudioSourceDescriptor(
                    id: "app-\(app.processID)-\(uniqueKey)",
                    title: app.applicationName,
                    subtitle: "仅采集该应用声音（隔离其他通知音）",
                    kind: .application,
                    bundleIdentifier: app.bundleIdentifier,
                    processID: app.processID
                )
            )
        }

        return result
    }

    public func startCapture(source: AudioSourceDescriptor) async throws -> AsyncThrowingStream<CapturedAudioChunk, Error> {
        await stopCapture()

        let (stream, cont) = AsyncThrowingStream<CapturedAudioChunk, Error>.makeStream(
            bufferingPolicy: .bufferingNewest(32)
        )
        withLock {
            self.continuation = cont
        }

        cont.onTermination = { [weak self] _ in
            Task {
                await self?.stopCapture()
            }
        }

        switch source.kind {
        case .microphone:
            try startMicrophoneCapture()
        case .systemWide, .application:
            try await startScreenCaptureAudio(for: source)
        case .iosBroadcastExtension:
            throw HolyDividerError.audioCaptureFailed("macOS 端不支持 iOS ReplayKit 音源。")
        }

        return stream
    }

    public func stopCapture() async {
        let (streamToStop, engineToStop, contToFinish) = withLock { () -> (
            SCStream?,
            AVAudioEngine?,
            AsyncThrowingStream<CapturedAudioChunk, Error>.Continuation?
        ) in
            let s = self.scStream
            let e = self.audioEngine
            let c = self.continuation
            self.scStream = nil
            self.audioEngine = nil
            self.continuation = nil
            return (s, e, c)
        }

        if let engineToStop {
            engineToStop.inputNode.removeTap(onBus: 0)
            engineToStop.stop()
        }

        if let streamToStop {
            try? await streamToStop.stopCapture()
        }

        contToFinish?.finish()
    }

    // MARK: - ScreenCaptureKit 系统/应用音频内录

    private func startScreenCaptureAudio(for source: AudioSourceDescriptor) async throws {
        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
        } catch {
            throw HolyDividerError.audioPermissionDenied
        }

        guard let display = shareable.displays.first else {
            throw HolyDividerError.audioCaptureFailed("未检测到可用显示器上下文。")
        }

        let selfBundleId = Bundle.main.bundleIdentifier
        let filter: SCContentFilter

        switch source.kind {
        case .application:
            let matchedApp = shareable.applications.first { app in
                if let pid = source.processID, app.processID == pid { return true }
                if let bundle = source.bundleIdentifier, !bundle.isEmpty, app.bundleIdentifier == bundle {
                    return true
                }
                return false
            }
            guard let targetApp = matchedApp else {
                throw HolyDividerError.audioCaptureFailed("未找到正在运行的「\(source.title)」，请确认该应用已打开后刷新音源。")
            }
            filter = SCContentFilter(
                display: display,
                including: [targetApp],
                exceptingWindows: []
            )

        default:
            let excludedApps = shareable.applications.filter { app in
                guard let selfBundleId else { return false }
                return app.bundleIdentifier == selfBundleId
            }
            filter = SCContentFilter(
                display: display,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
        }

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        // 将画面采集压至最低开销且不挂载视频输出回调
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)

        do {
            try await stream.startCapture()
        } catch {
            throw HolyDividerError.audioPermissionDenied
        }

        withLock {
            self.scStream = stream
        }
    }

    // MARK: - 麦克风测试源

    private func startMicrophoneCapture() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw HolyDividerError.audioCaptureFailed("未检测到可用麦克风输入设备。")
        }

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, when in
            guard let self else { return }
            guard let copied = Self.copyPCMBuffer(buffer) else { return }
            let rms = Self.computeRMS(copied)
            let chunk = CapturedAudioChunk(
                buffer: copied,
                rmsLevel: rms,
                timestamp: when.sampleTime > 0 ? Double(when.sampleTime) / format.sampleRate : Date().timeIntervalSince1970
            )
            self.yieldChunk(chunk)
        }

        engine.prepare()
        try engine.start()

        withLock {
            self.audioEngine = engine
        }
    }

    // MARK: - 线程安全辅助

    private func yieldChunk(_ chunk: CapturedAudioChunk) {
        let cont = withLock { self.continuation }
        cont?.yield(chunk)
    }

    private func finishWithError(_ error: Error) {
        let cont = withLock { () -> AsyncThrowingStream<CapturedAudioChunk, Error>.Continuation? in
            let c = self.continuation
            self.continuation = nil
            return c
        }
        cont?.finish(throwing: error)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    // MARK: - CMSampleBuffer -> AVAudioPCMBuffer

    private static func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return nil
        }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        var asbd = asbdPointer.pointee
        guard let audioFormat = AVAudioFormat(streamDescription: &asbd),
              let pcmBuffer = AVAudioPCMBuffer(
                  pcmFormat: audioFormat,
                  frameCapacity: AVAudioFrameCount(frameCount)
              ) else {
            return nil
        }

        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: pcmBuffer.mutableAudioBufferList
        )
        guard status == noErr else { return nil }
        return pcmBuffer
    }

    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: source.frameLength
        ) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<min(srcList.count, dstList.count) {
            guard let srcData = srcList[index].mData, let dstData = dstList[index].mData else { continue }
            memcpy(dstData, srcData, Int(min(srcList[index].mDataByteSize, dstList[index].mDataByteSize)))
        }
        return copy
    }

    private static func computeRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }

        if let channelData = buffer.floatChannelData {
            let samples = channelData[0]
            var sum: Float = 0
            let strideStep = max(1, frameLength / 256)
            var count = 0
            var idx = 0
            while idx < frameLength {
                let sample = samples[idx]
                sum += sample * sample
                count += 1
                idx += strideStep
            }
            return count > 0 ? sqrt(sum / Float(count)) : 0
        }

        if let int16Data = buffer.int16ChannelData {
            let samples = int16Data[0]
            var sum: Float = 0
            let strideStep = max(1, frameLength / 256)
            var count = 0
            var idx = 0
            while idx < frameLength {
                let normalized = Float(samples[idx]) / Float(Int16.max)
                sum += normalized * normalized
                count += 1
                idx += strideStep
            }
            return count > 0 ? sqrt(sum / Float(count)) : 0
        }

        return 0
    }
}

extension MacSystemAudioCapturer: SCStreamOutput, SCStreamDelegate {
    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .audio else { return }
        guard let pcmBuffer = Self.makePCMBuffer(from: sampleBuffer) else { return }
        let rms = Self.computeRMS(pcmBuffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timestamp = pts.isNumeric ? CMTimeGetSeconds(pts) : Date().timeIntervalSince1970
        yieldChunk(CapturedAudioChunk(buffer: pcmBuffer, rmsLevel: rms, timestamp: timestamp))
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        finishWithError(HolyDividerError.audioCaptureFailed(error.localizedDescription))
    }
}
