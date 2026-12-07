import Foundation

/// 轻量级端侧诊断日志与首段音频波形采样器（写入 App Documents 目录，便于 devicectl 直接拉取排查）
public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared = DiagnosticLogger()
    /// 默认关闭落盘诊断日志与音频采样以保护用户隐私与存储空间；本地联调排查时可临时设为 true
    public nonisolated(unsafe) static var isEnabled: Bool = false

    private let queue = DispatchQueue(label: "com.holydivider.diag.logger", qos: .utility)
    private var wavBuffer: [Float] = []
    private var wavCaptured = false
    private let wavTargetSamples = 16_000 * 5 // 录制前 5 秒有声音的 16kHz Mono 样本供波形校验

    private init() {}

    public static func logFileURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("holydivider_diag.log")
    }

    public static func sampleWavURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("diag_sample.wav")
    }

    public func resetForNewSession(header: String) {
        guard Self.isEnabled else { return }
        queue.async {
            self.wavBuffer.removeAll(keepingCapacity: true)
            self.wavCaptured = false
            let url = Self.logFileURL()
            let initial = "=== HolyDivider Diagnostic Session \(Self.timestamp()) ===\n\(header)\n"
            try? initial.write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: Self.sampleWavURL())
        }
    }

    public func log(_ message: String) {
        guard Self.isEnabled else { return }
        let line = "[\(Self.timestamp())] \(message)\n"
        queue.async {
            let url = Self.logFileURL()
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    public func appendAudioForDiagnosticWAV(_ samples: [Float], rms: Float) {
        guard Self.isEnabled else { return }
        queue.async {
            guard !self.wavCaptured else { return }
            // 等到有明显声音再开始录 5 秒，避免全录成静音
            if self.wavBuffer.isEmpty && rms < 0.005 { return }
            self.wavBuffer.append(contentsOf: samples)
            if self.wavBuffer.count >= self.wavTargetSamples {
                let clip = Array(self.wavBuffer.prefix(self.wavTargetSamples))
                self.wavBuffer.removeAll()
                self.wavCaptured = true
                Self.writePCM16Wav(samples: clip, sampleRate: 16_000, to: Self.sampleWavURL())
                self.logInternal("WAV_SAVED samples=\(clip.count) path=\(Self.sampleWavURL().lastPathComponent)")
            }
        }
    }

    private func logInternal(_ message: String) {
        let line = "[\(Self.timestamp())] \(message)\n"
        let url = Self.logFileURL()
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }

    private static func writePCM16Wav(samples: [Float], sampleRate: UInt32, to url: URL) {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * 2)
        let chunkSize = 36 + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let int16Val = Int16(clamped * 32767.0)
            appendLE(int16Val)
        }
        try? data.write(to: url, options: .atomic)
    }
}
