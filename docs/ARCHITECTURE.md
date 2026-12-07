# HolyDivider 工程架构文档

## 1. 仓库结构

- `HolyDivider.xcworkspace`：统一工作区，同时管理 `Apps/macOS/HolyDividerMac.xcodeproj` 与共享 Swift Package `Packages/HolyDividerCore`。
- `Packages/HolyDividerCore`：跨 macOS 26+ / iOS 26+ 共享核心库：
  - `Models/`：字幕段落、实时双语状态、常用语种对、音源抽象模型。
  - `Engines/`：统一 `AudioCaptureProvider` / `SpeechTranscriberEngine` / `TranslationEngine` 协议；一期实现基于 Apple 原生离线 `SpeechAnalyzer` + `TranslationSession`；同时预留二期 `WhisperKit` 与 `MLX` 本地大模型适配器桩位。
  - `Pipeline/`：`StreamStabilizer` 双行防抖状态机与 `SubtitleSessionCoordinator` 会话编排。
  - `DesignSystem/`：遵循 Jo Design System 的 Light/Dark 语义色、同心圆角与物理弹簧参数。
- `Apps/macOS/`：完整可运行的 macOS 原生应用（ScreenCaptureKit 应用级/全局内录 + NSPanel 全屏穿透悬浮双语字幕条 + 控制台 + 菜单栏常驻控制）。
- `Apps/iOS/`：预留的 iOS 客户端、ReplayKit `BroadcastExtension` 与 `SharedIPC` 跨进程音频转发骨架。

## 2. 离线能力说明

- **默认开箱档（0 额外体积）**：
  - 语音识别：Apple 原生 `SpeechAnalyzer` + `SpeechTranscriber` + `SpeechDetector`（支持 VAD 短暂停顿主动 `finalize` + `StreamStabilizer` 自动前句剥离，彻底解决长段堆积滞后）。
  - 实时翻译：Apple 原生 `TranslationSession` 毫秒级离线翻译（`.highFidelity` 高精档 / `.lowLatency` 极速档）。
- **按需东亚强化档（默认不预装，一键下载 / 一键删除）**：
  - **`Qwen3-ASR`（MLX Metal GPU）**：基于 `mlx-audio-swift` 离线运行 `Qwen3-ASR-0.6B-8bit (~650 MB)` / `0.6B-4bit (~420 MB)` / `1.7B-4bit (~1.1 GB)`，针对日/韩/中东亚语种与带 BGM 视频优化，搭配 Apple 原生毫秒级离线翻译实现低延迟双语字幕。

## 3. macOS 权限说明

- **录屏与系统录音权限（Screen & System Audio Recording）**：用于通过 `ScreenCaptureKit` 抓取浏览器/视频播放器音频，不保存任何屏幕画面（视频配置已压缩至最小开销并直接丢弃）。
- **麦克风权限（可选）**：仅在切换音源为「麦克风输入」时申请。

## 4. 二期演进路线

1. **抗高噪 BGM 生肉识别**：在 `Packages/HolyDividerCore/Package.swift` 引入 `WhisperKit`，实现 `WhisperKitEngineStub`（推荐 `whisper-large-v3-turbo` CoreML 量化版）。
2. **上下文熟肉精翻**：引入 `mlx-swift`，实现 `MLXLocalLLMTranslationStub`，消费 `StreamStabilizer.contextHistory` 滑动窗口提升直播口语与术语一致性。
3. **iOS 客户端落地**：在 `Apps/iOS/` 新建 Xcode 工程，联通 `BroadcastExtension` -> `SharedIPC` -> 主 App 后台保活 + 画中画（PiP）悬浮字幕。
