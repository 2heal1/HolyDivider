import AVFoundation
import Foundation
import HolyDividerCore

/// iOS 跨音源采集器：
/// 1. 视频/直播内录：通过本机回环 UDP (`127.0.0.1:49321`) 接收 ReplayKit 音频流 + 静音 AVAudioEngine 后台保活（防止切到视频 App 后被 iOS 挂起）
/// 2. 麦克风收音：基于 AVAudioEngine 实时采集
final class iOSAudioCaptureProvider: AudioCaptureProvider, @unchecked Sendable {
    private let stateLock = NSLock()
    private var audioEngine: AVAudioEngine?
    private var keepAliveEngine: AVAudioEngine?
    private var udpReceiverTask: Task<Void, Never>?
    private var udpReceiver: LocalLoopbackAudioReceiver?
    private var continuation: AsyncThrowingStream<CapturedAudioChunk, Error>.Continuation?
    private var saveRecordingToPhotosEnabled: Bool = false
    private let onBroadcastStateChange: (@Sendable (Bool) -> Void)?
    private let onExtensionDiagnostic: (@Sendable (String) -> Void)?

    private let broadcastFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: HolyDividerIOSIPC.transportSampleRate,
        channels: HolyDividerIOSIPC.transportChannelCount,
        interleaved: false
    )!

    init(
        onBroadcastStateChange: (@Sendable (Bool) -> Void)? = nil,
        onExtensionDiagnostic: (@Sendable (String) -> Void)? = nil
    ) {
        self.onBroadcastStateChange = onBroadcastStateChange
        self.onExtensionDiagnostic = onExtensionDiagnostic
    }

    func availableSources() async throws -> [AudioSourceDescriptor] {
        [
            .iosBroadcastDefault,
            .microphoneDefault
        ]
    }

    func updateSaveRecordingPreference(_ enabled: Bool) {
        let receiver = withLock { () -> LocalLoopbackAudioReceiver? in
            self.saveRecordingToPhotosEnabled = enabled
            return self.udpReceiver
        }
        receiver?.sendHostCommand(.init(saveRecordingToPhotos: enabled, shouldStopBroadcast: false))
    }

    func sendStopBroadcastToExtension() {
        let (receiver, savePref) = withLock {
            (self.udpReceiver, self.saveRecordingToPhotosEnabled)
        }
        // 双通道投递停止指令（双向 UDP + Darwin 通知），确保扩展立即收尾保存视频并关停屏幕共享
        receiver?.sendHostCommand(.init(saveRecordingToPhotos: savePref, shouldStopBroadcast: true))
        HolyDividerIOSIPC.postStopBroadcastNotification()
    }

    func startCapture(source: AudioSourceDescriptor) async throws -> AsyncThrowingStream<CapturedAudioChunk, Error> {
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
        case .iosBroadcastExtension:
            try startBroadcastLoopbackReceiver()
        case .microphone:
            try await startMicrophoneCapture()
        case .systemWide, .application:
            try startBroadcastLoopbackReceiver()
        }

        return stream
    }

    func stopCapture() async {
        let (engineToStop, keepAliveToStop, receiverToClose, taskToCancel, contToFinish) = withLock { () -> (
            AVAudioEngine?,
            AVAudioEngine?,
            LocalLoopbackAudioReceiver?,
            Task<Void, Never>?,
            AsyncThrowingStream<CapturedAudioChunk, Error>.Continuation?
        ) in
            let e = self.audioEngine
            let k = self.keepAliveEngine
            let r = self.udpReceiver
            let t = self.udpReceiverTask
            let c = self.continuation
            self.audioEngine = nil
            self.keepAliveEngine = nil
            self.udpReceiver = nil
            self.udpReceiverTask = nil
            self.continuation = nil
            return (e, k, r, t, c)
        }

        taskToCancel?.cancel()
        receiverToClose?.closeSocket()

        if let engineToStop {
            engineToStop.inputNode.removeTap(onBus: 0)
            engineToStop.stop()
        }
        if let keepAliveToStop {
            keepAliveToStop.stop()
        }

        onBroadcastStateChange?(false)
        contToFinish?.finish()
    }

    // MARK: - 模式 A：本机回环 UDP 接收 ReplayKit 扩展内录音频 + 静音音频后台保活

    private func startBroadcastLoopbackReceiver() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            throw HolyDividerError.audioCaptureFailed("音频会话激活失败：\(error.localizedDescription)")
        }

        // 启动零音量 AVAudioSourceNode 保活引擎：
        // iOS 要求处于后台的音频模式 App 必须有实际渲染中的音频输出，否则切去刷视频 ~5 秒后会被系统挂起导致 UDP 停收
        let silentEngine = startSilentBackgroundKeepAlive()

        let receiver: LocalLoopbackAudioReceiver
        do {
            receiver = try LocalLoopbackAudioReceiver()
            DiagnosticLogger.shared.log("UDP_BOUND port=\(HolyDividerIOSIPC.loopbackPort)")
        } catch {
            silentEngine?.stop()
            DiagnosticLogger.shared.log("UDP_BIND_FAIL err=\(error.localizedDescription)")
            throw HolyDividerError.audioCaptureFailed(error.localizedDescription)
        }

        let format = broadcastFormat
        let stateCallback = onBroadcastStateChange
        let diagCallback = onExtensionDiagnostic
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            var isConnected = false
            var lastPacketDate = Date.distantPast
            var pendingSamples: [Float] = []
            pendingSamples.reserveCapacity(1_600)

            while !Task.isCancelled {
                if let event = receiver.receiveNextPacket() {
                    lastPacketDate = Date()
                    switch event {
                    case .broadcastStateChanged(let active):
                        if active {
                            let savePref = self?.withLock { self?.saveRecordingToPhotosEnabled } ?? false
                            receiver.sendHostCommand(.init(saveRecordingToPhotos: savePref, shouldStopBroadcast: false))
                        }
                        if active != isConnected {
                            isConnected = active
                            stateCallback?(active)
                            DiagnosticLogger.shared.log("UDP_BROADCAST_STATE active=\(active)")
                        }
                        if !active {
                            pendingSamples.removeAll(keepingCapacity: true)
                        }

                    case .diagnosticText(let msg):
                        DiagnosticLogger.shared.log(msg)
                        diagCallback?(msg)

                    case .audioSamples(let samples):
                        if !isConnected {
                            isConnected = true
                            let savePref = self?.withLock { self?.saveRecordingToPhotosEnabled } ?? false
                            receiver.sendHostCommand(.init(saveRecordingToPhotos: savePref, shouldStopBroadcast: false))
                            stateCallback?(true)
                            DiagnosticLogger.shared.log("UDP_AUDIO_CONNECTED")
                        }
                        pendingSamples.append(contentsOf: samples)
                        if pendingSamples.count >= 960 {
                            guard let self else { break }
                            let batch = pendingSamples
                            pendingSamples.removeAll(keepingCapacity: true)
                            if let pcm = Self.makeFloatPCMBuffer(from: batch, format: format) {
                                let rms = Self.computeRMS(batch)
                                DiagnosticLogger.shared.appendAudioForDiagnosticWAV(batch, rms: rms)
                                self.yieldChunk(CapturedAudioChunk(
                                    buffer: pcm,
                                    rmsLevel: rms,
                                    timestamp: Date().timeIntervalSince1970
                                ))
                            }
                        }
                    }
                } else {
                    if isConnected && Date().timeIntervalSince(lastPacketDate) > 5.0 {
                        isConnected = false
                        stateCallback?(false)
                    }
                }
            }
        }

        withLock {
            self.keepAliveEngine = silentEngine
            self.udpReceiver = receiver
            self.udpReceiverTask = task
        }
    }

    private func startSilentBackgroundKeepAlive() -> AVAudioEngine? {
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let silenceNode = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for buf in abl {
                if let ptr = buf.mData {
                    memset(ptr, 0, Int(frameCount) * MemoryLayout<Float>.stride)
                }
            }
            return noErr
        }
        engine.attach(silenceNode)
        engine.connect(silenceNode, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.0
        engine.prepare()
        do {
            try engine.start()
            return engine
        } catch {
            return nil
        }
    }

    // MARK: - 模式 B：麦克风实时收音

    private func startMicrophoneCapture() async throws {
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            throw HolyDividerError.audioCaptureFailed("未获得麦克风权限，请在「设置 → HolyDivider」中允许访问麦克风。")
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]
            )
            try session.setActive(true)
        } catch {
            throw HolyDividerError.audioCaptureFailed("麦克风会话初始化失败：\(error.localizedDescription)")
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw HolyDividerError.audioCaptureFailed("当前设备无可用麦克风输入。")
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, when in
            guard let self else { return }
            guard let copied = Self.copyPCMBuffer(buffer) else { return }
            let rms = Self.computeRMS(copied)
            let ts = when.sampleTime > 0 ? Double(when.sampleTime) / format.sampleRate : Date().timeIntervalSince1970
            self.yieldChunk(CapturedAudioChunk(buffer: copied, rmsLevel: rms, timestamp: ts))
        }

        engine.prepare()
        try engine.start()

        withLock {
            self.audioEngine = engine
        }
    }

    // MARK: - 辅助方法

    private func yieldChunk(_ chunk: CapturedAudioChunk) {
        let cont = withLock { self.continuation }
        cont?.yield(chunk)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private static func makeFloatPCMBuffer(from samples: [Float], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let dst = buffer.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            dst.update(from: base, count: samples.count)
        }
        return buffer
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
        for idx in 0..<min(srcList.count, dstList.count) {
            guard let srcData = srcList[idx].mData, let dstData = dstList[idx].mData else { continue }
            memcpy(dstData, srcData, Int(min(srcList[idx].mDataByteSize, dstList[idx].mDataByteSize)))
        }
        return copy
    }

    private static func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        let step = max(1, samples.count / 128)
        var count = 0
        var i = 0
        while i < samples.count {
            let v = samples[i]
            sum += v * v
            count += 1
            i += step
        }
        return count > 0 ? sqrt(sum / Float(count)) : 0
    }

    private static func computeRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channel = buffer.floatChannelData?[0] else { return 0 }
        var sum: Float = 0
        let step = max(1, frameLength / 128)
        var count = 0
        var i = 0
        while i < frameLength {
            let v = channel[i]
            sum += v * v
            count += 1
            i += step
        }
        return count > 0 ? sqrt(sum / Float(count)) : 0
    }
}
