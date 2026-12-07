import Darwin
import Foundation
import notify

/// iOS 主 App 与 ReplayKit Broadcast Extension 之间的双向本机回环通信协议
/// - 当前模式：双向本机回环 UDP (`127.0.0.1:49321`) + 常驻 Darwin 内核状态，零磁盘读写、低延迟、无需付费开发者账号的 App Groups 权限。
/// - TODO(AppGroups): 后续开通付费 Apple Developer 账号（$99/年）并准备上架 App Store 时，可按需在两个 Target 的 `.entitlements` 恢复 `group.com.holydivider.shared`。
public enum HolyDividerIOSIPC {
    public static let futureAppGroupIdentifier = "group.com.holydivider.shared"
    public static let broadcastExtensionBundleID = "com.holydivider.ios.broadcast"

    /// 跨进程 Darwin 通知名：主 App 请求终止录制
    public static let stopBroadcastNotificationName = "com.holydivider.ios.stopBroadcast"

    /// 跨进程 Darwin 内核状态名（主 App 保持 token 常驻不释放，避免 notifyd 引用归零重置状态）
    public static let saveRecordingStateKey = "com.holydivider.ios.saveRecordingToPhotos"

    public static let loopbackHost = "127.0.0.1"
    public static let loopbackPort: UInt16 = 49_321

    public static let transportSampleRate: Double = 16_000
    public static let transportChannelCount: UInt32 = 1
    public static let maxSamplesPerPacket: Int = 320

    fileprivate static let packetMagic: UInt32 = 0x4844_4956 // "HDIV"
    fileprivate static let headerSize: Int = 12

    public enum PacketType: UInt8 {
        case broadcastStarted = 1
        case audioPCMFloat32 = 2
        case broadcastFinished = 3
        case diagnosticText = 4
        /// 主 App -> 扩展反向控制包（payload byte 5: bit0 = saveRecordingToPhotos, bit1 = stopBroadcast）
        case hostCommand = 5
    }

    public struct HostCommand: Sendable, Equatable {
        public let saveRecordingToPhotos: Bool
        public let shouldStopBroadcast: Bool

        public init(saveRecordingToPhotos: Bool, shouldStopBroadcast: Bool) {
            self.saveRecordingToPhotos = saveRecordingToPhotos
            self.shouldStopBroadcast = shouldStopBroadcast
        }

        fileprivate var rawFlags: UInt8 {
            var flags: UInt8 = 0
            if saveRecordingToPhotos { flags |= 0x01 }
            if shouldStopBroadcast { flags |= 0x02 }
            return flags
        }

        fileprivate init(rawFlags: UInt8) {
            self.saveRecordingToPhotos = (rawFlags & 0x01) != 0
            self.shouldStopBroadcast = (rawFlags & 0x02) != 0
        }
    }

    // 主 App 侧持久化持有 notify token，防止 notify_cancel 导致内核回收状态值
    private nonisolated(unsafe) static var persistentSaveStateToken: Int32 = -1
    private static let tokenLock = NSLock()

    public static func postStopBroadcastNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let name = CFNotificationName(stopBroadcastNotificationName as CFString)
        CFNotificationCenterPostNotification(center, name, nil, nil, true)
    }

    public static func setSaveRecordingToPhotosEnabled(_ enabled: Bool) {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        if persistentSaveStateToken == -1 {
            var newToken: Int32 = 0
            if notify_register_check(saveRecordingStateKey, &newToken) == NOTIFY_STATUS_OK {
                persistentSaveStateToken = newToken
            }
        }
        if persistentSaveStateToken != -1 {
            _ = notify_set_state(persistentSaveStateToken, enabled ? 1 : 0)
            _ = notify_post(saveRecordingStateKey)
        }
    }

    public static func isSaveRecordingToPhotosEnabled() -> Bool {
        var token: Int32 = 0
        guard notify_register_check(saveRecordingStateKey, &token) == NOTIFY_STATUS_OK else {
            return false
        }
        defer { notify_cancel(token) }
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == NOTIFY_STATUS_OK else { return false }
        return state == 1
    }
}

/// 扩展进程侧：向本机回环 `127.0.0.1:49321` 发送实时 16kHz 音频，并非阻塞轮询主 App 发回的配置/停止指令包
public final class LocalLoopbackAudioSender: @unchecked Sendable {
    private let socketFD: Int32
    private var destinationAddr: sockaddr_in

    public init?() {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }

        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = HolyDividerIOSIPC.loopbackPort.bigEndian
        inet_pton(AF_INET, HolyDividerIOSIPC.loopbackHost, &addr.sin_addr)

        self.socketFD = fd
        self.destinationAddr = addr
    }

    deinit {
        close(socketFD)
    }

    public func sendBroadcastStarted() {
        sendControlPacket(type: .broadcastStarted)
    }

    public func sendBroadcastFinished() {
        sendControlPacket(type: .broadcastFinished)
    }

    public func sendDiagnosticText(_ text: String) {
        let utf8 = Array(text.utf8.prefix(1_200))
        var packet = [UInt8](repeating: 0, count: HolyDividerIOSIPC.headerSize + utf8.count)
        writeHeader(into: &packet, type: .diagnosticText, sampleCount: UInt32(utf8.count))
        for i in 0..<utf8.count {
            packet[HolyDividerIOSIPC.headerSize + i] = utf8[i]
        }
        sendRaw(packet)
    }

    public func sendAudio(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let chunkLimit = HolyDividerIOSIPC.maxSamplesPerPacket
        var offset = 0
        while offset < samples.count {
            let count = min(chunkLimit, samples.count - offset)
            sendAudioChunk(samples, offset: offset, count: count)
            offset += count
        }
    }

    /// 非阻塞读取主 App 通过同一 UDP 通道回传的最新控制命令（耗时 < 2 微秒）
    public func pollHostCommand() -> HolyDividerIOSIPC.HostCommand? {
        var latest: HolyDividerIOSIPC.HostCommand?
        var buffer = [UInt8](repeating: 0, count: 64)
        while true {
            let received = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return recv(socketFD, base, raw.count, MSG_DONTWAIT)
            }
            guard received >= HolyDividerIOSIPC.headerSize else { break }
            let magic = buffer.withUnsafeBytes { raw -> UInt32 in
                raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
            }
            guard magic == HolyDividerIOSIPC.packetMagic,
                  HolyDividerIOSIPC.PacketType(rawValue: buffer[4]) == .hostCommand else {
                continue
            }
            let cmd = HolyDividerIOSIPC.HostCommand(rawFlags: buffer[5])
            if cmd.shouldStopBroadcast {
                return cmd // 停止指令最高优先级，立即返回
            }
            latest = cmd
        }
        return latest
    }

    private func sendControlPacket(type: HolyDividerIOSIPC.PacketType) {
        var packet = [UInt8](repeating: 0, count: HolyDividerIOSIPC.headerSize)
        writeHeader(into: &packet, type: type, sampleCount: 0)
        sendRaw(packet)
    }

    private func sendAudioChunk(_ samples: [Float], offset: Int, count: Int) {
        let payloadBytes = count * MemoryLayout<Float>.stride
        var packet = [UInt8](repeating: 0, count: HolyDividerIOSIPC.headerSize + payloadBytes)
        writeHeader(into: &packet, type: .audioPCMFloat32, sampleCount: UInt32(count))

        packet.withUnsafeMutableBytes { dstRaw in
            samples.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                memcpy(
                    dstBase.advanced(by: HolyDividerIOSIPC.headerSize),
                    srcBase.advanced(by: offset),
                    payloadBytes
                )
            }
        }
        sendRaw(packet)
    }

    private func writeHeader(
        into packet: inout [UInt8],
        type: HolyDividerIOSIPC.PacketType,
        sampleCount: UInt32
    ) {
        var magicLE = HolyDividerIOSIPC.packetMagic.littleEndian
        var countLE = sampleCount.littleEndian
        withUnsafeBytes(of: &magicLE) { src in
            for i in 0..<4 { packet[i] = src[i] }
        }
        packet[4] = type.rawValue
        withUnsafeBytes(of: &countLE) { src in
            for i in 0..<4 { packet[8 + i] = src[i] }
        }
    }

    private func sendRaw(_ packet: [UInt8]) {
        var addr = destinationAddr
        let addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        packet.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    _ = sendto(socketFD, base, packet.count, 0, sockPtr, addrLen)
                }
            }
        }
    }
}

/// 主 App 侧：监听 `127.0.0.1:49321` 接收扩展音频流，并可通过扩展来源端口反向投递录屏配置与停止命令
public final class LocalLoopbackAudioReceiver: @unchecked Sendable {
    public enum Event: Sendable {
        case broadcastStateChanged(Bool)
        case audioSamples([Float])
        case diagnosticText(String)
    }

    private let socketFD: Int32
    private let peerLock = NSLock()
    private var lastPeerAddr: sockaddr_in?

    public init() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw NSError(domain: "HolyDividerIPC", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "无法创建本机音频接收 Socket。"
            ])
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = HolyDividerIOSIPC.loopbackPort.bigEndian
        inet_pton(AF_INET, HolyDividerIOSIPC.loopbackHost, &addr.sin_addr)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw NSError(domain: "HolyDividerIPC", code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "本机音频端口 \(HolyDividerIOSIPC.loopbackPort) 绑定失败（错误码 \(err)）。"
            ])
        }

        self.socketFD = fd
    }

    deinit {
        close(socketFD)
    }

    public func closeSocket() {
        shutdown(socketFD, SHUT_RDWR)
    }

    /// 向已连接的 Broadcast 扩展进程反向发送配置同步或停止指令
    public func sendHostCommand(_ command: HolyDividerIOSIPC.HostCommand) {
        peerLock.lock()
        let peer = lastPeerAddr
        peerLock.unlock()
        guard var addr = peer else { return }

        var packet = [UInt8](repeating: 0, count: HolyDividerIOSIPC.headerSize)
        var magicLE = HolyDividerIOSIPC.packetMagic.littleEndian
        withUnsafeBytes(of: &magicLE) { src in
            for i in 0..<4 { packet[i] = src[i] }
        }
        packet[4] = HolyDividerIOSIPC.PacketType.hostCommand.rawValue
        packet[5] = command.rawFlags

        let addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        packet.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    _ = sendto(socketFD, base, packet.count, 0, sockPtr, addrLen)
                }
            }
        }
    }

    public func receiveNextPacket() -> Event? {
        var buffer = [UInt8](repeating: 0, count: 4_096)
        var srcAddr = sockaddr_in()
        var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        let received = buffer.withUnsafeMutableBytes { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return withUnsafeMutablePointer(to: &srcAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(socketFD, base, raw.count, 0, sockPtr, &srcLen)
                }
            }
        }
        guard received >= HolyDividerIOSIPC.headerSize else { return nil }

        let magic = buffer.withUnsafeBytes { raw -> UInt32 in
            raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
        }
        guard magic == HolyDividerIOSIPC.packetMagic else { return nil }

        if srcAddr.sin_port != 0 {
            peerLock.lock()
            lastPeerAddr = srcAddr
            peerLock.unlock()
        }

        guard let packetType = HolyDividerIOSIPC.PacketType(rawValue: buffer[4]) else { return nil }

        switch packetType {
        case .broadcastStarted:
            return .broadcastStateChanged(true)
        case .broadcastFinished:
            return .broadcastStateChanged(false)
        case .hostCommand:
            return nil
        case .diagnosticText:
            let byteCount = Int(buffer.withUnsafeBytes { raw -> UInt32 in
                raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
            })
            let expectedBytes = HolyDividerIOSIPC.headerSize + byteCount
            guard byteCount > 0, byteCount <= 1_400, received >= expectedBytes else { return nil }
            let slice = buffer[HolyDividerIOSIPC.headerSize..<expectedBytes]
            return .diagnosticText(String(decoding: slice, as: UTF8.self))
        case .audioPCMFloat32:
            let sampleCount = Int(buffer.withUnsafeBytes { raw -> UInt32 in
                raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
            })
            let expectedBytes = HolyDividerIOSIPC.headerSize + sampleCount * MemoryLayout<Float>.stride
            guard sampleCount > 0, sampleCount <= 1_024, received >= expectedBytes else { return nil }

            var samples = [Float](repeating: 0, count: sampleCount)
            samples.withUnsafeMutableBytes { dstRaw in
                buffer.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                    memcpy(
                        dstBase,
                        srcBase.advanced(by: HolyDividerIOSIPC.headerSize),
                        sampleCount * MemoryLayout<Float>.stride
                    )
                }
            }
            return .audioSamples(samples)
        }
    }
}
