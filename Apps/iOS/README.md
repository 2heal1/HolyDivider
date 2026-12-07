# HolyDivider iOS / iPadOS 客户端

已完成可编译运行的 iOS 双 Target 工程（[HolyDivideriOS.xcodeproj](HolyDivideriOS.xcodeproj)），已加入根目录工作区 `HolyDivider.xcworkspace`，100% 复用 `Packages/HolyDividerCore` 离线识别与翻译流水线。

## 工程组成

1. **`HolyDivideriOS`（主 App Target，`com.holydivider.ios`）**
   - **`AudioCapture/iOSAudioCaptureProvider.swift`**：支持「视频/直播内录（本机回环 UDP 接收 ReplayKit 音频流）」与「麦克风实时收音」双音源，开启 `UIBackgroundModes = audio` 后台保活。
   - **`PiP/SubtitlePiPController.swift`**：基于 `AVPictureInPictureController` + `AVSampleBufferDisplayLayer` 实时将双语字幕渲染为画中画视频帧，切至 YouTube / B站 / Twitch / Safari 看视频时跨 App 悬浮显示。
   - **`Views/iOSConsoleView.swift` & `iOSSettingsSheetView.swift`**：遵循 Jo Design 的 L0 实底阅读流 + L2 顶部玻璃胶囊 + L3 底部实时字幕控制舱（内置 `RPSystemBroadcastPickerView` 一键开启系统音频内录）。
2. **`HolyDividerBroadcastExtension`（ReplayKit 扩展 Target，`com.holydivider.ios.broadcast`）**
   - **`BroadcastExtension/SampleHandler.swift`**：仅拦截 `.audioApp` 系统音频、正确处理 iOS 大端序 Int16 PCM、丢弃视频帧，轻量降采样为 16kHz Mono Float32 后通过本机回环 UDP 发送至主 App（`< 10MB` 内存占用，严守 iOS 50MB 扩展红线）。
3. **`SharedIPC/AudioRingBufferIPC.swift`**
   - 当前采用 **本机回环 UDP（`127.0.0.1:49321`）**，**无需付费开发者账号的 App Groups 权限**，免费个人 Apple ID 即可在真机跑通完整内录。
   - **TODO (App Groups 后续支持)**：后续开通 \$99/年付费 Apple Developer 账号准备上架 App Store 时，在 `HolyDivideriOS.entitlements` 与 `BroadcastExtension.entitlements` 恢复 `group.com.holydivider.shared` 即可扩展支持 App Groups 共享配置与术语词典。

## 免费个人号真机运行步骤

1. 在 Xcode 打开根目录的 `HolyDivider.xcworkspace`，选择 Scheme **`HolyDivideriOS`**。
2. 分别为 `HolyDivideriOS` 与 `HolyDividerBroadcastExtension` 两个 Target 在 **Signing & Capabilities** 选择你的个人 Apple ID Team（无需配置 App Groups）。
3. 连接真机（iOS 26.0+），按 `⌘R` 安装运行。
4. 跨 App 看视频/直播字幕：点主界面 **「开始」** → 点底部 **屏幕直播按钮** 选 `HolyDivider 字幕音频` 开始直播 → 点右上角 **画中画图标** → 切到视频 App 即可悬浮看双语字幕。
   - *注：受硬件级 DRM 保护的流媒体（如 Netflix / Apple TV+）会被系统 ReplayKit 自动静音。*
