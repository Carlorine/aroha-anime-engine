# Aroha 动画视频增强引擎 (Aroha Anime Engine)

<p>
  <img src="https://img.shields.io/badge/Apple_Silicon-M1--M5_%C2%B7_A17_Pro%2B-111111?style=flat-square&logo=apple" alt="Apple Silicon" />
  <img src="https://img.shields.io/badge/Platform-macOS_14%2B_%C2%B7_iOS_%2F_iPadOS_18%2B-007AFF?style=flat-square" alt="Platforms" />
  <img src="https://img.shields.io/badge/Hardware-Core_ML_ANE_%C2%B7_Metal_%C2%B7_VideoToolbox-34C759?style=flat-square" alt="Hardware" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-F59E0B?style=flat-square" alt="MIT License" /></a>
</p>

**[▶ 观看画质对比 · 12 秒](https://aroha.win/videos/engine.mp4)**　·　[下载 4K 120 fps 横版演示（HEVC，81 MiB）](https://github.com/asashiki/aroha-anime-engine/releases/download/demo-4k120/Aroha-4K120.mp4)　·　[观看播放器宣传片](https://aroha.win/videos/aroha.mp4)

同一段动画，先看原速，再放大慢放。4K 120 fps 版本为离线导出，实际播放效果取决于设备和屏幕刷新率。

> 看动漫时想同时打开**「画面变清晰（超分）」**和**「动作变丝滑（补帧）」**，以前轻薄本和移动设备根本扛不住（发烫、掉电快、换镜头还乱闪残影）。
> 我们结合**日本二维动漫的作画规律**和**苹果芯片里平时看视频闲置的 AI 硬件（神经网络引擎 ANE）**，把整套底层重新打磨了一遍——让哪怕没有风扇的轻薄设备，也能冷静、省电、不闪残影地跑满高清补帧。

本项目是原生播放器 **[Aroha](https://github.com/asashiki/aroha)** 的热插拔视频增强模块独立仓库，同时也把研究过程中沉淀的 **现成苹果 AI 芯片动漫超分模型（兼容 macOS 与 iOS/iPadOS）**、**3 把独立开发工具** 以及 **11 部番剧（37.7 万帧）实测研究报告与避坑记录** 全部整理开源。

**Aroha 2.0.2 对应的 [Swift 画质插件](plugin/README.md)** 优先保持音画同步。“跟随屏幕”会根据片源、倍速和负载调整补帧目标。例如在 60 Hz 屏幕上常速播放 24 fps 动画时，优先使用低延迟的 48 fps 档。切到 1.5× 时直接播放原帧，避免每秒处理 90 帧。持续丢帧时插件还会临时降低增强强度，播放稳定后逐级恢复。

> [!NOTE]
> **🌐 硬件通用性与防误解说明**
> - **全系设备通用，不绑定任何单一机型或屏幕尺寸**：超分分辨率、任意长宽比（16:9 / 剧场版宽银幕 / 4:3 老番）与屏幕刷新率（60Hz / 120Hz ProMotion / 外接 4K·5K 显示器）均为动态适配；智能路由器会在首次加载时**自动测量当前设备的真实 AI 芯片耗时**并与帧时间预算对比分流，从 **M1～M5 全系 Mac** 到 **iPhone / iPad** 均可自适应运行。
> - **移动端就绪**：[`models/prebuilt/`](models/prebuilt/) 现成模型与 [`aroha_neural.h`](plugin/mpv-apple-engine/aroha_neural.h) / [`aroha_sr.h`](plugin/mpv-apple-engine/aroha_sr.h) 原生支持 **iOS / iPadOS / tvOS** 独立编译（零 `mpv` 依赖）；动画静帧复用与 `ARM NEON` 微动检测算法同样可无缝迁移至 **Android** 移动端播放器，详见 **[《跨设备与移动端迁移指南 PORTING.md》](PORTING.md)**。
> - **命名提示**：模型与配方代号中的 `M5`（如 `M5_1080.mlmodelc`）指 **`Anime4K Medium` 第五版锐利拉线配方**，与苹果 `M5` 芯片无关；下文功耗表选用**无风扇 M5 MacBook Air** 作为测试样机，是为了展示被动散热轻薄设备在高压下的真实实测表现。

---

## 🧭 快速导航：按你的需求直接拿走

不管是想直接拿现成模型/工具进自己项目，还是想学习背后的优化思路和实测数据，都按用途分好类了：

### 🎁 我想直接拿来用（伸手党 / 开发者专区）
| 你想要什么 | 直达目录 | 一句话说明 |
|---|---|---|
| **现成的苹果 AI 芯片动漫高清模型** | [`models/prebuilt/`](models/prebuilt/) | 4 个编译好的 Core ML 模型（总计仅 **240 KB**，原生支持 **macOS + iOS/iPadOS/tvOS**），拖进 Xcode 即用 |
| **把 `.glsl` 滤镜转成任意分辨率 AI 模型** | [`tools/glsl-to-coreml/`](tools/glsl-to-coreml/) | 支持 1080p/720p 及剧场版宽银幕（`1920×800`）、4:3、手机 `540p` 等任意尺寸一键导出至苹果 ANE |
| **免输密码测苹果显卡耗了多少瓦电** | [`tools/apple-gpu-wattmeter/`](tools/apple-gpu-wattmeter/) | 单文件小工具，不用 `sudo` 管理员权限就能每秒读出苹果显卡真实功耗（瓦特） |
| **统计一集动漫有多少静止画面** | [`tools/anime-motion-scanner/`](tools/anime-motion-scanner/) | `ARM NEON` 加速，几分钟扫完十几集番剧，算出静止率、眨眼动嘴微动率与切镜分布 |
| **给 Mac / iOS 播放器接入超分与补帧优化** | [`plugin/`](plugin/) · [`PORTING.md`](PORTING.md) | Aroha 热插拔 Swift 插件、零依赖跨平台 ANE 推理头文件与 `libmpv` 底层补丁 |

### 📖 我想看研究过程、实测数据与避坑经验（学习专区）
- **[`research/01-plain-guide.md`](research/01-plain-guide.md)**：**零基础大白话导读**（没有任何难懂缩写，3 分钟看懂整套优化思路）
- **[`research/02-technical-report.md`](research/02-technical-report.md)**：**完整工程技术报告**（硬件调度架构、帧时间预算自标定路由、逐阶段耗时账本）
- **[`research/03-pitfalls-and-myths.md`](research/03-pitfalls-and-myths.md)**：**6 个被真机数据推翻的“伪优化”**（为什么抠动嘴小框补帧会算歪头发？为什么平移代替补帧是假省电？）
- **[`research/04-milestone-roadmap.md`](research/04-milestone-roadmap.md)**：**五阶段攻坚路线与防灌水审计规范**（如何防止测试数据自欺欺人）
- **[`research/data/`](research/data/)**：**真实实测 CSV 数据集**（11 部番剧 377,715 对画面统计表 + 实机硬件瓦特账本）

---

## ✨ 我们具体做成了哪几件事？（大白话清单）

### 一、5 个看番核心优化

1. **换镜头不再闪残影、不闪黑屏**
   以前动画一切换分镜，补帧经常把上个镜头的人影错贴到新画面上。我们加了“换镜头立刻清空旧记忆 + 暗场前后 5 帧比对 + 黑屏废帧自动拦截”三道锁，30 秒测试片段里的闪回从 **13 处降到 0 处**。
2. **修好了“假省电补帧”的隐蔽 Bug，拉进度条也秒响应**
   苹果芯片自带“快速省电”和“慢速费电”两档补帧。以前因为网上 `.mkv` 动漫文件的时间记录只精确到整数毫秒，播放器 100% 误开了慢档；我们修好了时间网格锁定，并跳过了拉进度条时的隐藏凑数画面——**让实时双倍补帧直接快了 3.1 倍（显卡补帧耗电仅 `0.07 W`），拉进度条从卡 4 秒缩短到 `0.36 秒`（快了 10.9 倍）**。
3. **静止画面直接“抄作业”，白省近一半显卡电量**
   实测 11 部日本动漫，平均有 **44.1%** 的相邻画面几乎静止。现在每帧先花不到 1 毫秒分小格扫一眼：**只要角色没眨眼、没动嘴，就不重复做高清放大，直接复用上一张算好的 4K 高清图，画质逐像素零差别，显卡耗电直降 46.6%（`7.78 W → 4.16 W`）**。
4. **叫醒苹果芯片里“闲着睡觉的 AI 芯片”来分担高清化**
   苹果 M 系与 A 系芯片里都有一块专门算 AI 的独立硬件（神经网络引擎 ANE），平时看视频几乎完全闲置；而系统自带的视频超分接口在固件层又锁死了低分辨率上限（不让 1080p 用 2 倍放大）。**我们把开源动漫高清滤镜转换搬到了这块 AI 芯片上跑，在纯净放大模式下帮显卡卸掉了 99.6% 的负担（显卡从 `10.74 W` 降到 `0.04 W`），720p 老番整机功耗直降 58%**。
5. **按设备实测速度自适应的“智能调度员” + 清爽菜单**
   不同苹果设备（老款 M1、轻薄 Air、顶配 Max 或 iPhone/iPad）的 AI 芯片速度不同。引擎会在后台自动实测当前设备的 AI 芯片单帧耗时，并与当前帧率的时间预算对比：**算得过来的场景自动走 AI 芯片省电；重度双层锐化叠加高帧率超出预算时，自动切回显卡+静帧复用保住 100% 锐利线条**，并把设置面板精简成了直觉的中文风格选项。

```mermaid
---
title: Aroha 动画视频增强引擎自适应工作流
---
flowchart LR
    A["动漫片源\n任意分辨率 / 位深"] --> B["1. 硬件解码\n跳过拉进度条隐藏废帧"]
    B --> C["2. 0.67ms 快速分块侦探\n换镜头三道锁 + 眨眼动嘴保护"]
    C -->|"静止画面 (约占 44%)"| D["零重算快车道\n跳过补帧 + 直接复用上一张高清图"]
    C -->|"运动画面"| E["3. 苹果原生低延迟补帧\n命中率 0% -> 100% (仅 0.07W)"]
    E --> F["4. 设备自标定智能调度员\n实测当前芯片耗时 vs 帧时间预算"]
    F -->|"耗时 <= 帧预算 (省电优先)"| G["苹果 AI 芯片 (ANE)\n最高释放 99% 显卡负担"]
    F -->|"重度双层锐化超预算"| H["显卡着色器加速 + 静帧复用\n满血保住全部锐利墨线"]
    D --> I["5. 原生高清画面输出"]
    G --> I
    H --> I
```

### 二、基准样机实测成绩单（被动散热轻薄本压力测试）

> **测试样机说明**：以下数据采集自无风扇 **Apple M5 MacBook Air** + 真实 10-bit 1080p / 720p 番剧片源（无主动散热风扇，最能检验长时功耗与发热稳态；在 Pro/Max 机型上余量更大，在 M1～M4 或 iPad/iPhone 上由自标定调度器按实测耗时自动分配硬件）。

| 体验维度 | 优化前 | 优化后 | 提升幅度 |
|---|---|---|---|
| **换镜头残影闪回 / 黑闪** | 30 秒内疑似闪回 **13 处**，偶发黑帧 | **0 处闪回**，黑帧自动拦截 | 彻底解决跨镜头串画 |
| **实时「双倍流畅 2×」速度** | 0% 命中低延迟硬件（耗时 `8.03 s`） | **100% 命中**低延迟硬件（仅 `2.57 s`） | **提速 3.1 倍** |
| **拉进度条跳转响应** | 卡顿 **`3,980 ms`**（近 4 秒） | 仅需 **`365 ms`** | **快 10.9 倍** |
| **1080p「2× 补帧 + 锐利拉线」显卡功耗** | 每帧傻算，显卡 **`7.78 W`** | 静帧零重算复用，显卡 **`4.16 W`** | **显卡省电 46.6%** |
| **1080p「2× 补帧 + 纯净放大」显卡功耗** | 显卡 **`10.74 W`**（频繁掉帧） | 搬上苹果 AI 芯片，显卡 **`0.04~0.09 W`**（10 分钟稳态 0 掉帧） | **释放 99.6% 显卡** |
| **720p「2× 补帧 + 锐利拉线」整机功耗** | 整机 **`24.21 W`** | 全走苹果 AI 芯片，整机 **`10.07 W`** | **整机省电 58.4%** |
| **播放中途自动切档最慢单帧** | 现场编译滤镜卡死 **`999 ms`**（近 1 秒） | 取消中途阻塞编译，降至 **`31 ~ 76 ms`** | **消除播放中途死机感** |

### 三、真机画面与界面实拍

| 清爽大白话画质面板（右上角实时显示当前工作的硬件） | 4K 1:1 放大线条对比（显卡原版 vs 苹果 AI 芯片版） |
|---|---|
| ![Aroha 画质与流畅度面板](research/assets/ui-panel-auto.png) | ![4K 线条对比](research/assets/compare-4k-hair-lines.png) |

---

## 📂 仓库目录结构一览

```text
.
├── models/                     # 现成的苹果 AI 芯片 (Core ML ANE) 动漫高清模型与原版 MIT 滤镜
│   ├── prebuilt/               # 免编译直接用的 4 个 .mlmodelc 模型（总计 240 KB，支持 macOS + iOS 18+）
│   └── shaders/                # 上游 Anime4K 与 ArtCNN 原版 .glsl 着色器
├── tools/                      # 3 把独立的 Apple Silicon 开发与评测小工具
│   ├── glsl-to-coreml/         # 工具 1：动漫 .glsl 滤镜 -> 任意分辨率苹果 AI 芯片模型转换器与精度校验
│   ├── apple-gpu-wattmeter/    # 工具 2：免 sudo 管理员密码的苹果显卡实时耗电测量仪
│   └── anime-motion-scanner/   # 工具 3：ARM NEON 动漫静止画面与微动比例快速扫描器
├── plugin/                     # 播放器集成代码
│   ├── aroha-video-plugin/     # Aroha 热插拔画质、滤镜与预补帧 Swift 插件源码
│   └── mpv-apple-engine/       # 跨 Apple 平台 ANE 推理头 (aroha_neural.h/aroha_sr.h) 与 libmpv 补丁
├── research/                   # 完整研究成果、大白话科普、避坑实录与真实 CSV 数据集
├── PORTING.md                  # 跨设备（M1~M5）、移动端（iOS / iPadOS / Android）与非 16:9 扩展指南
├── LICENSE                     # MIT 开源许可证
└── THIRD_PARTY_NOTICES.md      # 上游开源项目致谢与协议说明
```

---

## 📜 开源协议与致谢

- 本仓库原创工具链、插件代码与研究文档采用 **[MIT License](LICENSE)** 开源。
- 转换所用动漫超分着色器源自 **[Anime4K](https://github.com/bloc97/Anime4K)**（`MIT`, bloc97）与 **[ArtCNN](https://github.com/Artoriuz/ArtCNN)**（`MIT`, Joao Chrisostomo & Kacper Michajłow）；`libmpv` 补丁遵循上游 `LGPL-2.1-or-later` 协议，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
