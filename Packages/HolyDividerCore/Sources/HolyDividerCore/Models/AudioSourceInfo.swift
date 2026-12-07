import AVFoundation
import Foundation

/// 跨端音频来源类型
public enum AudioSourceKind: String, Sendable, Equatable, Codable {
    case systemWide
    case application
    case microphone
    case iosBroadcastExtension
}

/// 音源描述符（macOS 支持全局/指定 App/麦克风，iOS 支持麦克风与 ReplayKit 广播扩展）
public struct AudioSourceDescriptor: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let kind: AudioSourceKind
    public let bundleIdentifier: String?
    public let processID: Int32?

    public init(
        id: String,
        title: String,
        subtitle: String,
        kind: AudioSourceKind,
        bundleIdentifier: String? = nil,
        processID: Int32? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.kind = kind
        self.bundleIdentifier = bundleIdentifier
        self.processID = processID
    }

    public static let systemWideDefault = AudioSourceDescriptor(
        id: "system-wide",
        title: "系统全部声音",
        subtitle: "捕获当前 Mac 播放的所有视频与直播音频",
        kind: .systemWide
    )

    public static let microphoneDefault = AudioSourceDescriptor(
        id: "microphone-default",
        title: "麦克风输入",
        subtitle: "直接收音测试或线下外语会议同传",
        kind: .microphone
    )

    public static let iosBroadcastDefault = AudioSourceDescriptor(
        id: "ios-broadcast-audio",
        title: "视频 / 直播内录",
        subtitle: "通过系统屏幕直播采集其他 App 声音",
        kind: .iosBroadcastExtension
    )
}

/// PCM 音频分片容器（供跨 Actor / AsyncStream 传递）
public struct CapturedAudioChunk: @unchecked Sendable {
    public let buffer: AVAudioPCMBuffer
    public let rmsLevel: Float
    public let timestamp: TimeInterval

    public init(buffer: AVAudioPCMBuffer, rmsLevel: Float, timestamp: TimeInterval) {
        self.buffer = buffer
        self.rmsLevel = rmsLevel
        self.timestamp = timestamp
    }
}
