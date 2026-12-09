<div align="center">

# HolyDivider

**纯端侧离线 · 实时双语悬浮字幕（macOS & iOS）**  
*On-Device Offline Real-Time Bilingual Subtitle Overlay for Apple Silicon Mac & iPhone / iPad*

[![Platform](https://img.shields.io/badge/Platform-macOS%2026%2B%20%7C%20iOS%2026%2B-111113?style=flat-square&logo=apple)](https://github.com/2heal1/HolyDivider/releases)
[![Offline](https://img.shields.io/badge/100%25%20On--Device-Zero%20Cloud%20%2F%20Zero%20API%20Key-16a34a?style=flat-square)](#核心架构与引擎路由)
[![Release](https://img.shields.io/badge/Download-macOS%20.dmg%20%7C%20iOS%20.ipa-2563eb?style=flat-square)](https://github.com/2heal1/HolyDivider/releases/latest)
[![License](https://img.shields.io/badge/License-MIT%20(Attribution%20Required)-eab308?style=flat-square)](./LICENSE)

[核心特性](#核心特性) · [实机效果演示](#实机效果演示) · [下载与安装](#下载与安装) · [技术架构](#核心架构与引擎路由) · [English Overview](#english-overview) · [开源协议与署名](#开源协议与-fork-署名要求)

</div>

---

**HolyDivider** 是一款专为看外语视频、访谈与技术直播打造的 **100% 纯本地离线实时双语字幕工具**，原生支持 **macOS（桌面穿透悬浮字幕）** 与 **iOS / iPadOS（跨 App 画中画悬浮字幕）**。

所有语音识别（ASR）与机器翻译（NMT）**全程在设备端侧本地完成**——无需联网服务端、无需配置任何 API Key、零按量计费、音频数据绝不出设备。

---

## 核心特性

- **100% 纯端侧离线运行**：针对 Apple Silicon Mac 与 iPhone 硬件边界深度调优，断网可用、零隐私泄露。
- **跨平台最优离线引擎自动路由**（macOS 支持 **`EN → 中`** / **`JA → 中`** / **`KO → 中`**，iOS 聚焦 **`EN → 中`** 与 **`JA → 中`**）：
  - **英语 → 中文（macOS & iOS）**：基于 Apple 原生 `SpeechAnalyzer` + `TranslationSession`（预览低延迟 + 定稿高精双通道混排），**0 额外模型下载**，毫秒级出字。
  - **日语 → 中文（macOS）**：基于 **MLX `Qwen3-ASR 0.6B (8-bit)`** Metal GPU 异步流水线（`~650 MB`）+ 前文关键词上下文联动翻译。
  - **韩语 → 中文（macOS）**：基于 **MLX `Cohere Transcribe 2.0 Nano (8-bit)`** Metal GPU 流水线（`~540 MB`，FLEURS 韩语 CER `2.67%`，自带 `.clean` 清洗与原生标点）+ 端侧离线翻译。
  - **日语 → 中文（iOS）**：基于 **NVIDIA `Parakeet 0.6B JA (INT8)`**（`sherpa-onnx` ARM64 NEON 纯 CPU 推理，`~625 MB`，35,000 小时日语口语专训 + 原生标点），**彻底规避 iOS 后台禁用 Metal GPU 导致的崩溃以及系统后台语音 11s 批处理限流**。
- **macOS 全局/单应用纯音频内录 + 穿透悬浮字幕**：基于 `CoreAudio Process Tap` 直接抓取系统或指定浏览器/播放器声音（**完全无需「屏幕录制」权限**，仅需「仅系统音频录制」权限，支持静音/戴耳机看片），鼠标穿透不挡操作。
- **iOS 免付费开发者账号跨 App 画中画字幕**：
  - 基于 `ReplayKit Broadcast Extension` + **双向本机回环 UDP (`127.0.0.1:49321`)**，**无需 \$99/年付费账号的 App Groups 权限**，免费个人 Apple ID 即可真机直装，切去 YouTube / B站 / Twitch / Safari 看视频实时悬浮显示双语字幕。
  - **内录视频一键同步保存至系统相册**：解决 iOS 同一时间只能开一路录屏的限制，可在设置中开启「保存录屏视频到相册」，看片结束停止字幕时自动将 720p H.264/AAC 有声 MP4 存入系统「照片」App。
- **反闪烁流式稳定器与双语 SRT 导出**：内置 `StreamStabilizer` 自动剥离已定稿前缀、保护片假名/英文外来词不被劈断、联动前文语境翻译，并支持一键复制全文或导出标准 `.srt` 双语时间轴字幕文件。

---

## 实机效果演示

> **演示素材版权与合理使用声明（Fair-Use & Copyright Notice）**：以下短片仅用于非商业开源软件 **HolyDivider** 的端侧离线实时双语字幕功能演示（默认静音/暂停，点击播放器即可播放有声实测），画面与原声著作权均归原视频频道、演讲者及媒体机构所有；如有任何版权或肖像顾虑，欢迎通过 Issue 联系原作者移除。

### 1. macOS · 日语 → 中文（人物深度访谈）
- **测试场景**：Vitest / Vite / Vue 核心团队作者 Anthony Fu 日语长访谈（口语快节奏 + 大量 `OSS` / `CLI` / 技术外来词）
- **运行引擎**：`Qwen3-ASR 0.6B (8-bit)` Metal GPU + `Apple TranslationSession` 上下文联动

https://github.com/user-attachments/assets/a33cb15f-e26e-42fa-893e-8c49907997df

---

### 2. iOS 真机 · 日语 → 中文（跨 App 画中画悬浮字幕 + 同步录屏导出）
- **测试场景**：iPhone 真机打开 YouTube 全屏看日语访谈，右上角画中画（PiP）实时悬浮双语字幕（本视频本身即由 HolyDivider 内置「保存录屏视频到相册」功能直接导出）
- **运行引擎**：`NVIDIA Parakeet 0.6B JA (INT8)` 纯 CPU 后台实时推理（5 秒长句仅 ~170–300ms）+ 原生标点与上下文联动翻译

https://github.com/user-attachments/assets/34dbebe7-76e0-420e-81ce-1cf829891d3b

---

### 3. macOS · 英语 → 中文（技术大会演讲）
- **测试场景**：AI Engineer Code Summit 技术演讲（Lauren Tan — *All Code Is Slop*）
- **运行引擎**：`Apple SpeechAnalyzer` + `TranslationSession`（0 额外模型下载）

https://github.com/user-attachments/assets/62a70cc1-5118-4a66-ac6f-d985684bef55

---

### 4. macOS · 英语 → 中文（新闻听证会直播）
- **测试场景**：CNN 新闻直播（NVIDIA CEO 黄仁勋听证会问答）
- **运行引擎**：`Apple SpeechAnalyzer` + `TranslationSession`

https://github.com/user-attachments/assets/28d270a9-3afa-4123-96ba-55f0329d6ea0

---

## 核心架构与引擎路由

| 平台 | 语种方向 | 离线语音识别 (ASR) | 硬件后端 | 按需语音包体积 | 离线机器翻译 (MT) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **macOS** | `EN → 中` | Apple `SpeechAnalyzer` | Apple Neural Engine | **0 MB**（系统内置） | `TranslationSession`（极速预览 + 高精定稿） |
| **macOS** | `JA → 中` | `Qwen3-ASR 0.6B (8-bit)` (`mlx-audio-swift`) | Metal GPU 异步流水线 | **~650 MB**（支持 HF 国内镜像） | `TranslationSession` + 前文锚点上下文联动 |
| **macOS** | `KO → 中` | `Cohere Transcribe 2.0 Nano (8-bit)` (`mlx-audio-swift`) | Metal GPU 极速流水线 | **~540 MB**（支持 HF 国内镜像） | `TranslationSession` + 前文锚点上下文联动 |
| **iOS** | `EN → 中` | Apple `SpeechAnalyzer` | Apple Neural Engine | **0 MB**（系统内置） | `TranslationSession` + 画中画悬浮渲染 |
| **iOS** | `JA → 中` | `NVIDIA Parakeet 0.6B JA (INT8)` (`sherpa-onnx`) | ARM64 NEON 纯 CPU（后台永不崩） | **~625 MB**（支持 HF 国内镜像） | `TranslationSession` + 前文锚点上下文联动 |

### 工程目录结构

```text
HolyDivider/
├── HolyDivider.xcworkspace          # 统一双端工作区（macOS + iOS + Core）
├── Packages/HolyDividerCore/        # 跨端共享离线流水线、引擎路由、防抖稳定器、模型存储管理与 Jo Design Token
├── Apps/macOS/                      # macOS 原生客户端（CoreAudio Process Tap 纯音频内录 + 穿透悬浮窗 + MenuBarExtra）
├── Apps/iOS/                        # iOS 双 Target 客户端（主 App + ReplayKit Broadcast 扩展 + 画中画字幕 + 录屏入库）
├── scripts/package_release.sh       # 一键构建打包 macOS (.dmg/.zip) 与 iOS (.ipa)
└── .github/workflows/release.yml    # GitHub Actions 自动构建与 Release 发布工作流
```

---

## 下载与安装

### 方式一：直接下载预编译安装包（推荐）

前往 [**GitHub Releases**](https://github.com/2heal1/HolyDivider/releases/latest) 下载最新版本：

1. **macOS（Apple Silicon，`macOS 26.0+`）**
   - 下载 `HolyDivider-macOS-arm64.dmg`，拖入 `/Applications` 即可。
   - *注：开源未公证构建首次打开若提示「无法验证开发者」，在终端执行一次 `xattr -cr /Applications/HolyDivider.app` 即可正常启动，随后按提示授予「仅系统音频录制」权限（完全不申请屏幕录制权限）。*
2. **iOS / iPadOS（`iOS 26.0+`，建议 6 GB RAM 及以上机型，如 iPhone 13 Pro 及更新机型）**
   - 下载 `HolyDivider-iOS-unsigned.ipa`，使用 **AltStore / SideStore / Sideloadly / Feather** 配合你自己的**免费个人 Apple ID** 自签安装（因本工程采用本机回环 UDP 替代 App Groups，免费个人号自签后跨 App 视频内录功能可完整使用）。

### 方式二：从源码编译运行

**环境要求**：Apple Silicon Mac、`macOS 26.0+`、`Xcode 26.0+`（首次编译 MLX 需确保安装 Metal Toolchain：`xcodebuild -downloadComponent MetalToolchain`）。

```bash
git clone https://github.com/2heal1/HolyDivider.git
cd HolyDivider
open HolyDivider.xcworkspace
```

- **运行 macOS 版**：在顶部 Scheme 选择 **`HolyDividerMac`**，按 `⌘R` 运行。
- **运行 iOS 真机版**：在顶部 Scheme 选择 **`HolyDivideriOS`**，在 `HolyDivideriOS` 与 `HolyDividerBroadcastExtension` 两个 Target 的 **Signing & Capabilities** 中选择你自己的个人 Apple ID Team（无需勾选 App Groups），连接 iPhone 按 `⌘R` 即可安装。

### 本地一键打包 `.dmg` 与 `.ipa`

```bash
./scripts/package_release.sh
# 产物输出至 dist/：
# - dist/HolyDivider-macOS-arm64.dmg
# - dist/HolyDivider-macOS-arm64.zip
# - dist/HolyDivider-iOS-unsigned.ipa
```

仓库已内置 [`.github/workflows/release.yml`](.github/workflows/release.yml)：推送 `v*` 标签（如 `git tag v0.2.0 && git push origin v0.2.0`）或在 GitHub Actions 页面手动触发时，可在具备 Xcode 26+ 的 Runner（GitHub Hosted `macos-26` 或自托管 Apple Silicon Mac Runner）上自动完成双端打包并上传至 GitHub Releases。

---

## English Overview

**HolyDivider** is an **offline-first, 100% on-device real-time bilingual subtitle overlay** built natively in Swift 6 for **macOS** and **iOS / iPadOS**.

### Key Highlights
- **Zero Cloud, Zero API Keys**: Every speech recognition and neural translation step runs locally on Apple Silicon. Your system/video audio never leaves your device.
- **Hardware-Aware Engine Routing (`EN → ZH` & `JA → ZH`)**:
  - **English → Chinese (macOS & iOS)**: Apple native `SpeechAnalyzer` + `TranslationSession` (hybrid low-latency preview + high-fidelity commit) with zero extra downloads.
  - **Japanese → Chinese (macOS)**: `Qwen3-ASR 0.6B (8-bit)` via `mlx-audio-swift` with async Metal GPU pipelining (`~650 MB`) + context-linked neural translation.
  - **Japanese → Chinese (iOS)**: `NVIDIA Parakeet 0.6B JA (INT8)` via `sherpa-onnx` ARM64 NEON pure CPU (`~625 MB`, trained on 35,000 hours of Japanese speech with native punctuation) — engineered specifically to run fast (`~170–300ms` per 5s utterance) in the iOS background without triggering iOS's background Metal GPU termination or system daemon batch throttling.
- **macOS Click-Through Overlay**: System-wide or per-app audio capture via `CoreAudio Process Tap` (**zero Screen Recording permission required**, works with headphones) + click-through floating bilingual caption panel + `.srt` subtitle export.
- **iOS Cross-App Picture-in-Picture (PiP) Subtitles & Optional Screen Video Export**:
  - Captures internal app audio from YouTube, Bilibili, Twitch, or Safari via `ReplayKit Broadcast Upload Extension` over **bidirectional localhost UDP (`127.0.0.1:49321`)** — **no paid \$99/yr Apple Developer App Groups entitlement required**.
  - Optional **"Save Screen Recording to Photos"** toggle multiplexes hardware H.264 (720p) + AAC audio directly inside `< 20 MB` extension memory and saves the MP4 video to the iOS Photos library upon stopping.

---

## 开源协议与 Fork 署名要求

本项目基于 **[MIT License (with Attribution Requirement)](./LICENSE)** 开源：

- **允许自由使用、Fork、修改与二次分发**；
- **必须保留署名与来源标注**：任何 Fork 仓库、衍生修改版、安装包分发、文章或视频引用，**必须在显著位置保留原作者名称与原仓库链接**：
  - **原作者 (Author)**：**Hanric ([@2heal1](https://github.com/2heal1))**
  - **项目来源 (Source)**：**https://github.com/2heal1/HolyDivider**
- **Demo Media Disclaimer**: Short demo clips in this README are included solely for non-commercial fair-use technical demonstration of HolyDivider's on-device subtitle capabilities. All underlying video/audio copyrights belong to their respective creators, speakers, and broadcasters; please open an issue if you would like any demo clip removed.
