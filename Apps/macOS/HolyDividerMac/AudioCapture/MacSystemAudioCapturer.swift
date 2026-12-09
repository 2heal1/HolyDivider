import AppKit
import AVFoundation
import CoreAudio
import Foundation
import HolyDividerCore

/// macOS 纯音频采集器：基于 CoreAudio Process Tap (`AudioHardwareCreateProcessTap`) 实现系统全局 / 指定 App 纯音频内录
/// - 完全脱离 ScreenCaptureKit，无需「屏幕录制」权限，仅需 macOS「仅系统音频录制」权限
/// - 支持全局单声道混音采集、按进程/BundleID（自动覆盖浏览器音频子进程）定向采集，以及麦克风输入
public final class MacSystemAudioCapturer: NSObject, AudioCaptureProvider, @unchecked Sendable {
    private let stateLock = NSLock()
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var audioEngine: AVAudioEngine?
    private var continuation: AsyncThrowingStream<CapturedAudioChunk, Error>.Continuation?
    private let sampleQueue = DispatchQueue(label: "com.holydivider.audio.processtap", qos: .userInteractive)
    // CoreAudio IOProc 单次回调仅 ~10ms（512 帧），合并为 ~48ms 块再计算 RMS 与投递，
    // 防止单音节清辅音 10ms 能量凹陷误触发 VAD 切句，同时将跨 Actor 调度开销降低 5 倍
    private var tapAccumulatedSamples: [Float] = []
    private var tapAccumulatedFormat: AVAudioFormat?

    public override init() {
        super.init()
    }

    deinit {
        tearDownProcessTapSync()
    }

    public func availableSources() async throws -> [AudioSourceDescriptor] {
        var result: [AudioSourceDescriptor] = [
            .systemWideDefault,
            .microphoneDefault
        ]

        let selfBundleId = Bundle.main.bundleIdentifier
        let runningApps = await MainActor.run {
            NSWorkspace.shared.runningApplications
                .filter { app in
                    guard app.activationPolicy == .regular else { return false }
                    guard let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !name.isEmpty else { return false }
                    if let selfBundleId, app.bundleIdentifier == selfBundleId { return false }
                    return true
                }
                .map { app in
                    (
                        pid: app.processIdentifier,
                        name: app.localizedName ?? "",
                        bundleID: app.bundleIdentifier ?? ""
                    )
                }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }

        var seenKeys = Set<String>()
        for app in runningApps {
            let uniqueKey = app.bundleID.isEmpty ? "pid-\(app.pid)" : app.bundleID
            guard seenKeys.insert(uniqueKey).inserted else { continue }
            result.append(
                AudioSourceDescriptor(
                    id: "app-\(app.pid)-\(uniqueKey)",
                    title: app.name,
                    subtitle: "仅采集该应用声音（无需录屏权限）",
                    kind: .application,
                    bundleIdentifier: app.bundleID,
                    processID: app.pid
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

        do {
            switch source.kind {
            case .microphone:
                try startMicrophoneCapture()
            case .systemWide, .application:
                try startCoreAudioProcessTap(for: source)
            case .iosBroadcastExtension:
                throw HolyDividerError.audioCaptureFailed("macOS 端不支持 iOS ReplayKit 音源。")
            }
        } catch {
            await stopCapture()
            throw error
        }

        return stream
    }

    public func stopCapture() async {
        let (engineToStop, contToFinish) = withLock { () -> (
            AVAudioEngine?,
            AsyncThrowingStream<CapturedAudioChunk, Error>.Continuation?
        ) in
            let e = self.audioEngine
            let c = self.continuation
            self.audioEngine = nil
            self.continuation = nil
            return (e, c)
        }

        if let engineToStop {
            engineToStop.inputNode.removeTap(onBus: 0)
            engineToStop.stop()
        }

        tearDownProcessTapSync()
        contToFinish?.finish()
    }

    // MARK: - CoreAudio Process Tap 纯音频内录（零录屏权限）

    private func startCoreAudioProcessTap(for source: AudioSourceDescriptor) throws {
        let tapDesc: CATapDescription

        switch source.kind {
        case .application:
            let matchedProcessIDs = Self.resolveAudioProcessObjectIDs(
                targetPID: source.processID,
                targetBundleID: source.bundleIdentifier
            )
            tapDesc = CATapDescription(monoMixdownOfProcesses: matchedProcessIDs)
            tapDesc.name = "HolyDivider App Audio Tap (\(source.title))"
            // macOS 26 原生支持按 BundleID 绑定与自动恢复，即使目标浏览器尚未出声或子进程重启也能无缝接管
            if let bundleID = source.bundleIdentifier, !bundleID.isEmpty {
                var bundleList = [bundleID]
                if bundleID == "com.apple.Safari" {
                    bundleList.append("com.apple.WebKit.GPU")
                    bundleList.append("com.apple.WebKit.WebContent")
                } else {
                    bundleList.append("\(bundleID).helper")
                    bundleList.append("\(bundleID).helper.renderer")
                }
                tapDesc.bundleIDs = bundleList
                tapDesc.isProcessRestoreEnabled = true
            }

        default:
            let excludedSelf = Self.selfAudioProcessObjectIDs()
            tapDesc = CATapDescription(monoGlobalTapButExcludeProcesses: excludedSelf)
            tapDesc.name = "HolyDivider System Audio Tap"
        }

        let tapUUID = UUID()
        tapDesc.uuid = tapUUID
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
        guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            throw HolyDividerError.audioPermissionDenied
        }

        // 读取 Tap 原生 PCM 流格式
        var tapASBD = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(createdTapID, &formatAddr, 0, nil, &formatSize, &tapASBD)
        guard fmtStatus == noErr,
              let tapFormat = AVAudioFormat(streamDescription: &tapASBD) else {
            AudioHardwareDestroyProcessTap(createdTapID)
            throw HolyDividerError.audioFormatNegotiationFailed
        }

        // 创建仅包含该 Tap 的私有 Aggregate Device（不挂载输出子设备，切耳机/改音量零干扰）
        let subTapDict: [String: Any] = [
            kAudioSubTapUIDKey: tapUUID.uuidString,
            kAudioSubTapDriftCompensationKey: true
        ]
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "HolyDivider Process Tap Device",
            kAudioAggregateDeviceUIDKey: "com.holydivider.agg.\(UUID().uuidString)",
            kAudioAggregateDeviceTapListKey: [subTapDict],
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceIsPrivateKey: true
        ]

        var createdAggID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(createdTapID)
            throw HolyDividerError.audioCaptureFailed("无法创建系统音频聚合设备（错误码 \(aggStatus)）。")
        }

        // 挂载 IOProc 实时读取 PCM 回调，并在 sampleQueue 上合并至 ~48ms 块后输出平滑 RMS
        let targetBatchFrames = max(1_024, Int(tapFormat.sampleRate * 0.048))
        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
            &createdIOProcID,
            createdAggID,
            sampleQueue
        ) { [weak self] _, inInputData, _, _, _ in
            guard let self else { return }
            self.ingestTapAudioData(inInputData, format: tapFormat, targetBatchFrames: targetBatchFrames)
        }

        guard ioStatus == noErr, let validIOProc = createdIOProcID else {
            AudioHardwareDestroyAggregateDevice(createdAggID)
            AudioHardwareDestroyProcessTap(createdTapID)
            throw HolyDividerError.audioCaptureFailed("无法挂载系统音频读取回调（错误码 \(ioStatus)）。")
        }

        let startStatus = AudioDeviceStart(createdAggID, validIOProc)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(createdAggID, validIOProc)
            AudioHardwareDestroyAggregateDevice(createdAggID)
            AudioHardwareDestroyProcessTap(createdTapID)
            throw HolyDividerError.audioPermissionDenied
        }

        withLock {
            self.tapID = createdTapID
            self.aggregateDeviceID = createdAggID
            self.ioProcID = validIOProc
        }
    }

    private func tearDownProcessTapSync() {
        let (oldTapID, oldAggID, oldIOProcID) = withLock { () -> (
            AudioObjectID,
            AudioObjectID,
            AudioDeviceIOProcID?
        ) in
            let t = self.tapID
            let a = self.aggregateDeviceID
            let p = self.ioProcID
            self.tapID = AudioObjectID(kAudioObjectUnknown)
            self.aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
            self.ioProcID = nil
            return (t, a, p)
        }

        if oldAggID != AudioObjectID(kAudioObjectUnknown) {
            if let oldIOProcID {
                _ = AudioDeviceStop(oldAggID, oldIOProcID)
                _ = AudioDeviceDestroyIOProcID(oldAggID, oldIOProcID)
            }
            _ = AudioHardwareDestroyAggregateDevice(oldAggID)
        }
        if oldTapID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyProcessTap(oldTapID)
        }
        sampleQueue.async { [weak self] in
            self?.tapAccumulatedSamples.removeAll(keepingCapacity: false)
            self?.tapAccumulatedFormat = nil
        }
    }

    // MARK: - CoreAudio 音频进程映射辅助

    private static func selfAudioProcessObjectIDs() -> [AudioObjectID] {
        var pid = getpid()
        var processObj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &processObj
        )
        if status == noErr && processObj != AudioObjectID(kAudioObjectUnknown) {
            return [processObj]
        }
        return []
    }

    private static func resolveAudioProcessObjectIDs(
        targetPID: Int32?,
        targetBundleID: String?
    ) -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var processObjects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &dataSize,
            &processObjects
        ) == noErr else {
            return []
        }

        let normalizedTargetBundle = targetBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var matched: [AudioObjectID] = []

        for obj in processObjects {
            if let targetPID, pidOfAudioProcess(obj) == targetPID {
                matched.append(obj)
                continue
            }
            guard !normalizedTargetBundle.isEmpty,
                  let procBundle = bundleIDOfAudioProcess(obj),
                  !procBundle.isEmpty else {
                continue
            }
            if procBundle == normalizedTargetBundle
                || procBundle.hasPrefix(normalizedTargetBundle + ".")
                || (normalizedTargetBundle == "com.apple.Safari" && procBundle.hasPrefix("com.apple.WebKit")) {
                matched.append(obj)
            }
        }
        return matched
    }

    private static func pidOfAudioProcess(_ objectID: AudioObjectID) -> pid_t? {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &pid) == noErr else {
            return nil
        }
        return pid
    }

    private static func bundleIDOfAudioProcess(_ objectID: AudioObjectID) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue() else {
            return nil
        }
        return value as String
    }

    // MARK: - 麦克风输入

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

    // MARK: - 线程安全与 PCM 转换辅助

    private func yieldChunk(_ chunk: CapturedAudioChunk) {
        let cont = withLock { self.continuation }
        cont?.yield(chunk)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func ingestTapAudioData(
        _ inputData: UnsafePointer<AudioBufferList>,
        format: AVAudioFormat,
        targetBatchFrames: Int
    ) {
        guard let rawPCM = Self.makePCMBuffer(from: inputData, format: format) else { return }
        // 若为 Float32 单声道（CoreAudio Mono Tap 标准格式），在 sampleQueue 攒满 ~48ms 再投递
        if format.commonFormat == .pcmFormatFloat32,
           format.channelCount == 1,
           let ptr = rawPCM.floatChannelData?[0] {
            let count = Int(rawPCM.frameLength)
            if tapAccumulatedFormat != format {
                tapAccumulatedFormat = format
                tapAccumulatedSamples.removeAll(keepingCapacity: true)
            }
            tapAccumulatedSamples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
            if tapAccumulatedSamples.count >= targetBatchFrames {
                let batch = tapAccumulatedSamples
                tapAccumulatedSamples.removeAll(keepingCapacity: true)
                if let outBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(batch.count)),
                   let dst = outBuf.floatChannelData?[0] {
                    outBuf.frameLength = AVAudioFrameCount(batch.count)
                    batch.withUnsafeBufferPointer { src in
                        if let base = src.baseAddress {
                            dst.update(from: base, count: batch.count)
                        }
                    }
                    let rms = Self.computeRMS(outBuf)
                    yieldChunk(CapturedAudioChunk(
                        buffer: outBuf,
                        rmsLevel: rms,
                        timestamp: Date().timeIntervalSince1970
                    ))
                }
            }
            return
        }

        let rms = Self.computeRMS(rawPCM)
        yieldChunk(CapturedAudioChunk(
            buffer: rawPCM,
            rmsLevel: rms,
            timestamp: Date().timeIntervalSince1970
        ))
    }

    private static func makePCMBuffer(
        from inputData: UnsafePointer<AudioBufferList>,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let firstBuf = srcList.first, firstBuf.mData != nil, firstBuf.mDataByteSize > 0 else {
            return nil
        }

        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return nil }
        let frameCount = Int(firstBuf.mDataByteSize) / bytesPerFrame
        guard frameCount > 0 else { return nil }

        guard let pcmBuffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            return nil
        }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

        let dstList = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
        let copyCount = min(srcList.count, dstList.count)
        for i in 0..<copyCount {
            guard let srcData = srcList[i].mData, let dstData = dstList[i].mData else { continue }
            let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            if bytes > 0 {
                memcpy(dstData, srcData, bytes)
            }
        }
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
