import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import Photos
import ReplayKit

/// ReplayKit Broadcast Upload Extension 真实音频采集入口
/// - 正确处理 iOS 大端序 (Big-Endian) Int16 PCM 后，通过原生 AVAudioConverter 抗混叠多相滤波重采样至 16kHz Mono Float32
/// - 通过本机回环 UDP (`127.0.0.1:49321`) 实时推送至主 App，免 App Groups
final class SampleHandler: RPBroadcastSampleHandler {
    private var sender: LocalLoopbackAudioSender?
    private var lastHeartbeatTime: TimeInterval = 0
    private var didSendFormatDiag = false
    private var isObservingStopNotification = false
    private var isStoppingBroadcast = false
    private var videoRecorder: BroadcastVideoRecorder?

    // 持久化 AVAudioConverter 保持跨包抗混叠低通滤波连续状态，消除 23ms 边界杂音与高频混叠失真
    private var resampler: AVAudioConverter?
    private var resamplerSourceRate: Double = 0
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: HolyDividerIOSIPC.transportSampleRate,
        channels: 1,
        interleaved: false
    )!

    deinit {
        unregisterStopNotification()
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let udpSender = LocalLoopbackAudioSender()
        let shouldRecordVideo = HolyDividerIOSIPC.isSaveRecordingToPhotosEnabled()
        udpSender?.sendBroadcastStarted()
        udpSender?.sendDiagnosticText("EXT_STARTED recordToPhotos=\(shouldRecordVideo)")
        self.sender = udpSender
        self.lastHeartbeatTime = Date().timeIntervalSince1970
        self.didSendFormatDiag = false
        self.isStoppingBroadcast = false
        self.videoRecorder = shouldRecordVideo ? BroadcastVideoRecorder() : nil
        registerStopNotification()
    }

    override func processSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        with sampleBufferType: RPSampleBufferType
    ) {
        autoreleasepool {
            guard !isStoppingBroadcast else { return }

            // 非阻塞读取主 App 通过双向 UDP 发来的配置同步与终止录屏指令（100% 穿透沙盒）
            if let cmd = sender?.pollHostCommand() {
                if cmd.shouldStopBroadcast {
                    stopBroadcastByMainAppRequest()
                    return
                }
                if cmd.saveRecordingToPhotos && videoRecorder == nil {
                    videoRecorder = BroadcastVideoRecorder()
                    sender?.sendDiagnosticText("EXT_RECORDER_ENABLED_BY_UDP")
                } else if !cmd.saveRecordingToPhotos && videoRecorder != nil {
                    videoRecorder = nil
                }
            }

            let now = Date().timeIntervalSince1970
            if now - lastHeartbeatTime >= 1.5 {
                lastHeartbeatTime = now
                sender?.sendBroadcastStarted()
            }

            switch sampleBufferType {
            case .audioApp:
                if !didSendFormatDiag, let desc = Self.describeAudioFormat(sampleBuffer) {
                    didSendFormatDiag = true
                    sender?.sendDiagnosticText(desc)
                }
                videoRecorder?.appendAudio(sampleBuffer)
                if let (monoRaw, srcRate) = Self.extractNativeMonoFloat(from: sampleBuffer), !monoRaw.isEmpty {
                    if let mono16k = resampleCleanly(monoRaw, from: srcRate), !mono16k.isEmpty {
                        sender?.sendAudio(mono16k)
                    }
                }
            case .video:
                videoRecorder?.appendVideo(sampleBuffer)
            case .audioMic:
                break
            @unknown default:
                break
            }
        }
    }

    override func broadcastFinished() {
        unregisterStopNotification()
        finalizeVideoRecordingIfNeeded()
        sender?.sendBroadcastFinished()
        sender = nil
        resampler = nil
        resamplerSourceRate = 0
    }

    // MARK: - 接收主 App「停止」指令并主动结束屏幕直播

    private func registerStopNotification() {
        guard !isObservingStopNotification else { return }
        isObservingStopNotification = true
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        let name = HolyDividerIOSIPC.stopBroadcastNotificationName as CFString
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observerPtr, _, _, _ in
                guard let observerPtr else { return }
                let handler = Unmanaged<SampleHandler>.fromOpaque(observerPtr).takeUnretainedValue()
                handler.stopBroadcastByMainAppRequest()
            },
            name,
            nil,
            .deliverImmediately
        )
    }

    private func unregisterStopNotification() {
        guard isObservingStopNotification else { return }
        isObservingStopNotification = false
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        let name = CFNotificationName(HolyDividerIOSIPC.stopBroadcastNotificationName as CFString)
        CFNotificationCenterRemoveObserver(center, observer, name, nil)
    }

    private func stopBroadcastByMainAppRequest() {
        guard !isStoppingBroadcast else { return }
        isStoppingBroadcast = true
        unregisterStopNotification()
        finalizeVideoRecordingIfNeeded()
        sender?.sendBroadcastFinished()
        sender = nil
        resampler = nil
        resamplerSourceRate = 0
        finishBroadcastWithError(NSError(
            domain: HolyDividerIOSIPC.broadcastExtensionBundleID,
            code: 0,
            userInfo: [NSLocalizedFailureReasonErrorKey: "字幕已停止。"]
        ))
    }

    private func finalizeVideoRecordingIfNeeded() {
        guard let recorder = videoRecorder else { return }
        videoRecorder = nil
        let statusMsg = recorder.finishAndSaveToPhotos()
        sender?.sendDiagnosticText(statusMsg)
    }

    // MARK: - 抗混叠多相重采样 (44.1kHz/48kHz Mono Float32 -> 16kHz Mono Float32)

    private func resampleCleanly(_ samples: [Float], from srcRate: Double) -> [Float]? {
        if abs(srcRate - HolyDividerIOSIPC.transportSampleRate) < 1.0 {
            return samples
        }

        guard let srcFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: srcRate,
            channels: 1,
            interleaved: false
        ) else {
            return nil
        }

        if resampler == nil || abs(resamplerSourceRate - srcRate) > 1.0 {
            resampler = AVAudioConverter(from: srcFormat, to: targetFormat)
            resampler?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            resamplerSourceRate = srcRate
        }
        guard let resampler else { return nil }

        let frameCount = AVAudioFrameCount(samples.count)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else {
            return nil
        }
        inBuffer.frameLength = frameCount
        if let dst = inBuffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    dst.update(from: base, count: samples.count)
                }
            }
        }

        let ratio = HolyDividerIOSIPC.transportSampleRate / srcRate
        let outCapacity = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(outCapacity, 128)) else {
            return nil
        }

        var provided = false
        var error: NSError?
        let status = resampler.convert(to: outBuffer, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inBuffer
        }

        guard status != .error, error == nil, outBuffer.frameLength > 0,
              let outPtr = outBuffer.floatChannelData?[0] else {
            return nil
        }
        return Array(UnsafeBufferPointer(start: outPtr, count: Int(outBuffer.frameLength)))
    }

    // MARK: - 兼容所有 ReplayKit AudioBufferList 布局与大端/小端 PCM 提取

    private static func extractNativeMonoFloat(from sampleBuffer: CMSampleBuffer) -> ([Float], Double)? {
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }

        let asbd = asbdPtr.pointee
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        let srcSampleRate = asbd.mSampleRate
        guard frameCount > 0, srcSampleRate > 0 else { return nil }

        var bufferListSizeNeeded = 0
        let probeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: nil
        )
        guard (probeStatus == noErr || probeStatus == kCMSampleBufferError_BufferHasNoSampleSizes),
              bufferListSizeNeeded > 0 else {
            return nil
        }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }
        let ablPointer = rawABL.assumingMemoryBound(to: AudioBufferList.self)

        var retainedBlockBuffer: CMBlockBuffer?
        let getStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPointer,
            bufferListSize: bufferListSizeNeeded,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retainedBlockBuffer
        )
        guard getStatus == noErr else { return nil }
        _ = retainedBlockBuffer

        let buffers = UnsafeMutableAudioBufferListPointer(ablPointer)
        guard !buffers.isEmpty else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)

        var mono = [Float](repeating: 0, count: frameCount)

        if buffers.count > 1 {
            var validBuffers = 0
            for buf in buffers {
                guard let data = buf.mData, buf.mDataByteSize > 0 else { continue }
                validBuffers += 1
                if isFloat && bitsPerChannel == 32 {
                    let count = min(frameCount, Int(buf.mDataByteSize) / MemoryLayout<UInt32>.stride)
                    let ptr = data.assumingMemoryBound(to: UInt32.self)
                    for i in 0..<count {
                        let bits = isBigEndian ? UInt32(bigEndian: ptr[i]) : UInt32(littleEndian: ptr[i])
                        mono[i] += Float(bitPattern: bits)
                    }
                } else if bitsPerChannel == 16 {
                    let count = min(frameCount, Int(buf.mDataByteSize) / MemoryLayout<Int16>.stride)
                    let ptr = data.assumingMemoryBound(to: Int16.self)
                    let invScale: Float = 1.0 / 32768.0
                    for i in 0..<count {
                        let v = isBigEndian ? Int16(bigEndian: ptr[i]) : Int16(littleEndian: ptr[i])
                        mono[i] += Float(v) * invScale
                    }
                }
            }
            if validBuffers > 1 {
                let inv = 1.0 / Float(validBuffers)
                for i in 0..<frameCount { mono[i] *= inv }
            }
        } else {
            let buf = buffers[0]
            guard let data = buf.mData, buf.mDataByteSize > 0 else { return nil }
            let channels = max(1, Int(buf.mNumberChannels))

            if isFloat && bitsPerChannel == 32 {
                let totalValues = Int(buf.mDataByteSize) / MemoryLayout<UInt32>.stride
                let ptr = data.assumingMemoryBound(to: UInt32.self)
                let frames = min(frameCount, totalValues / channels)
                let invCh = 1.0 / Float(channels)
                for f in 0..<frames {
                    var sum: Float = 0
                    let base = f * channels
                    for ch in 0..<channels {
                        let bits = isBigEndian ? UInt32(bigEndian: ptr[base + ch]) : UInt32(littleEndian: ptr[base + ch])
                        sum += Float(bitPattern: bits)
                    }
                    mono[f] = sum * invCh
                }
            } else if bitsPerChannel == 16 {
                let totalValues = Int(buf.mDataByteSize) / MemoryLayout<Int16>.stride
                let ptr = data.assumingMemoryBound(to: Int16.self)
                let frames = min(frameCount, totalValues / channels)
                let scale: Float = (1.0 / 32768.0) / Float(channels)
                for f in 0..<frames {
                    var sum: Float = 0
                    let base = f * channels
                    for ch in 0..<channels {
                        let v = isBigEndian ? Int16(bigEndian: ptr[base + ch]) : Int16(littleEndian: ptr[base + ch])
                        sum += Float(v)
                    }
                    mono[f] = sum * scale
                }
            } else {
                return nil
            }
        }

        return (mono, srcSampleRate)
    }

    private static func describeAudioFormat(_ sampleBuffer: CMSampleBuffer) -> String? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let a = asbdPtr.pointee
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let isFloat = (a.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isBE = (a.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isNonInterleaved = (a.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isSignedInt = (a.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        return "EXT_ASBD sr=\(a.mSampleRate) ch=\(a.mChannelsPerFrame) bits=\(a.mBitsPerChannel) bytesPerFrame=\(a.mBytesPerFrame) flags=\(a.mFormatFlags) float=\(isFloat) signedInt=\(isSignedInt) BE=\(isBE) nonInterleaved=\(isNonInterleaved) frames=\(frames)"
    }
}

// MARK: - 低内存（< 20MB）硬件 H.264/AAC 录屏合成器（停止时自动写入系统相册）

private final class BroadcastVideoRecorder {
    private let writerQueue = DispatchQueue(label: "com.holydivider.broadcast.recorder", qos: .utility)
    private let outputURL: URL
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var sessionStartPTS: CMTime = .invalid
    private var writtenVideoFrames: Int = 0
    private var isFinishing = false

    init() {
        let tmpDir = FileManager.default.temporaryDirectory
        if let files = try? FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix("holydivider_rec_") {
                try? FileManager.default.removeItem(at: f)
            }
        }
        self.outputURL = tmpDir.appendingPathComponent("holydivider_rec_\(UUID().uuidString.prefix(8)).mp4")
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.sync {
            guard !self.isFinishing,
                  CMSampleBufferIsValid(sampleBuffer),
                  CMSampleBufferDataIsReady(sampleBuffer),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isNumeric else { return }

            if self.assetWriter == nil {
                guard self.setupWriter(firstPixelBuffer: pixelBuffer, firstSampleBuffer: sampleBuffer, startPTS: pts) else {
                    return
                }
            }

            guard let writer = self.assetWriter,
                  writer.status == .writing,
                  let vIn = self.videoInput,
                  vIn.isReadyForMoreMediaData,
                  pts >= self.sessionStartPTS else {
                return
            }

            if vIn.append(sampleBuffer) {
                self.writtenVideoFrames += 1
            }
        }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.sync {
            guard !self.isFinishing,
                  let writer = self.assetWriter,
                  writer.status == .writing,
                  let aIn = self.audioInput,
                  aIn.isReadyForMoreMediaData,
                  CMSampleBufferIsValid(sampleBuffer),
                  CMSampleBufferDataIsReady(sampleBuffer) else {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isNumeric, pts >= self.sessionStartPTS else { return }

            if let safeBuffer = Self.makeNativeEndianAudioSampleBuffer(from: sampleBuffer) {
                _ = aIn.append(safeBuffer)
            }
        }
    }

    func finishAndSaveToPhotos() -> String {
        var writerToFinish: AVAssetWriter?
        var framesCount = 0
        writerQueue.sync {
            guard !self.isFinishing else { return }
            self.isFinishing = true
            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            writerToFinish = self.assetWriter
            framesCount = self.writtenVideoFrames
        }

        let fileURL = self.outputURL
        defer {
            try? FileManager.default.removeItem(at: fileURL)
        }

        guard let writer = writerToFinish, framesCount > 0 else {
            return "EXT_VIDEO_SAVED ok=false reason=no_frames"
        }

        let finishSem = DispatchSemaphore(value: 0)
        writer.finishWriting {
            finishSem.signal()
        }
        _ = finishSem.wait(timeout: .now() + 5.0)

        guard writer.status == .completed,
              FileManager.default.fileExists(atPath: fileURL.path) else {
            let errText = writer.error?.localizedDescription ?? "status_\(writer.status.rawValue)"
            return "EXT_VIDEO_SAVED ok=false reason=writer_\(errText)"
        }

        final class ResultBox: @unchecked Sendable {
            var success = false
            var errorMessage = ""
        }
        let box = ResultBox()
        let photoSem = DispatchSemaphore(value: 0)
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
        }, completionHandler: { ok, err in
            box.success = ok
            box.errorMessage = err?.localizedDescription ?? ""
            photoSem.signal()
        })
        _ = photoSem.wait(timeout: .now() + 6.0)

        if box.success {
            return "EXT_VIDEO_SAVED ok=true frames=\(framesCount)"
        } else {
            return "EXT_VIDEO_SAVED ok=false reason=photos_\(box.errorMessage)"
        }
    }

    private func setupWriter(
        firstPixelBuffer: CVPixelBuffer,
        firstSampleBuffer: CMSampleBuffer,
        startPTS: CMTime
    ) -> Bool {
        let rawW = CVPixelBufferGetWidth(firstPixelBuffer)
        let rawH = CVPixelBufferGetHeight(firstPixelBuffer)
        guard rawW > 0, rawH > 0 else { return false }

        // 等比限制长边 <= 1280（720p HD，兼顾清晰度与 Broadcast Extension 50MB 内存红线）并对齐偶数像素
        let maxLongEdge: Double = 1_280
        let longEdge = Double(max(rawW, rawH))
        let scale = longEdge > maxLongEdge ? (maxLongEdge / longEdge) : 1.0
        let outW = max(16, Int(Double(rawW) * scale) & ~1)
        let outH = max(16, Int(Double(rawH) * scale) & ~1)

        guard let writer = try? AVAssetWriter(outputURL: outputURL, fileType: .mp4) else {
            return false
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_500_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 30
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        vInput.transform = Self.videoTransform(from: firstSampleBuffer)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(vInput), writer.canAdd(aInput) else { return false }
        writer.add(vInput)
        writer.add(aInput)

        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: startPTS)

        self.assetWriter = writer
        self.videoInput = vInput
        self.audioInput = aInput
        self.sessionStartPTS = startPTS
        return true
    }

    private static func videoTransform(from sampleBuffer: CMSampleBuffer) -> CGAffineTransform {
        guard let rawNum = CMGetAttachment(
            sampleBuffer,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber,
              let orientation = CGImagePropertyOrientation(rawValue: rawNum.uint32Value) else {
            return .identity
        }
        switch orientation {
        case .left, .leftMirrored:
            return CGAffineTransform(rotationAngle: .pi / 2)
        case .right, .rightMirrored:
            return CGAffineTransform(rotationAngle: -.pi / 2)
        case .down, .downMirrored:
            return CGAffineTransform(rotationAngle: .pi)
        default:
            return .identity
        }
    }

    /// ReplayKit `.audioApp` 默认是大端序 (Big-Endian) Int16 PCM，iOS 硬件 AAC 编码器只接受小端序 LPCM；
    /// 此处在微秒级内翻转字节序并保留原始 PTS，避免硬件编码报错或静音
    private static func makeNativeEndianAudioSampleBuffer(from sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        if !isBigEndian {
            return sampleBuffer
        }

        guard asbd.mBitsPerChannel == 16,
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }

        let byteLen = CMBlockBufferGetDataLength(dataBuffer)
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard byteLen > 0, numFrames > 0 else { return nil }

        var rawData = Data(count: byteLen)
        let copyStatus = rawData.withUnsafeMutableBytes { dst -> OSStatus in
            guard let base = dst.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: byteLen, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        rawData.withUnsafeMutableBytes { buf in
            let u16 = buf.bindMemory(to: UInt16.self)
            for i in 0..<u16.count {
                u16[i] = u16[i].byteSwapped
            }
        }

        var leASBD = asbd
        leASBD.mFormatFlags = (asbd.mFormatFlags & ~kAudioFormatFlagIsBigEndian) | kAudioFormatFlagIsPacked

        var leFormatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &leASBD,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &leFormatDesc
        ) == noErr, let leFormatDesc else {
            return nil
        }

        var newBlock: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLen,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &newBlock
        ) == kCMBlockBufferNoErr, let newBlock else {
            return nil
        }

        let replaceStatus = rawData.withUnsafeBytes { src -> OSStatus in
            guard let base = src.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: newBlock, offsetIntoDestination: 0, dataLength: byteLen)
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        var outSampleBuffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: newBlock,
            formatDescription: leFormatDesc,
            sampleCount: numFrames,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &outSampleBuffer
        ) == noErr else {
            return nil
        }
        return outSampleBuffer
    }
}
