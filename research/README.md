# 研究成果、实测数据与避坑总目录 (`research/`)

如果你不仅想拿现成模型和代码，还想看懂**「为什么这样设计」、「真实日本动漫的画面比例长什么样」、「哪些看似聪明的优化点子其实全是坑」**，按顺序读下面 4 篇就够了：

## 📚 四篇核心文档（由浅入深）

1. **[`01-plain-guide.md`](01-plain-guide.md) · 零基础大白话导读（强烈推荐先看这篇！）**
   不拽任何英文缩写和代码术语，用人话讲清楚 5 个核心优化、3 把工具的来龙去脉。
2. **[`02-technical-report.md`](02-technical-report.md) · 完整工程技术白皮书**
   面向播放器与图形/AI 工程师：包含硬件分工架构图、ANE/GPU 帧时间预算路由表、单帧 6 阶段毫秒账本与同区间 80 秒对照数据。
3. **[`03-pitfalls-and-myths.md`](03-pitfalls-and-myths.md) · 避坑实录：被真机数据推翻的 6 个“伪优化”**
   记录了我们在探索中亲手证伪并果断砍掉的 6 条死胡同（局部小窗补帧、整画平移 22% 假省电、跨缓冲逐字节去重、GPU 单框局部超分、自建异步队列、苹果原生超分固件分辨率锁死）。
4. **[`04-milestone-roadmap.md`](04-milestone-roadmap.md) · 五阶段科研路线图与“防自欺欺人”审计军规**
   记录了整场研究如何立下 5 条硬核审计铁律（禁漏补人物动作、禁牺牲音画同步、先建瓦特账本再动刀、不满 10% 净收益立即淘汰），完成 M1～M5 收敛。

---

## 📊 原始实测 CSV 数据集（[`data/`](data/)）

所有 CSV 均在无风扇 **M5 MacBook Air** 上实测生成，不含任何私密路径，可直接用于复算或绘图：

| 数据文件 | 样本规模 | 记录内容 |
|---|---|---|
| [`data/anime-11-episodes-motion.csv`](data/anime-11-episodes-motion.csv) | 11 集完整番剧（**377,715 对连续画面**，共 4 小时 23 分钟） | 每集番剧的逐字节全同比例（`exact`）、几乎静止比例（`near`，全库均值 **44.12%**）、`<5%` 面积眨眼动嘴微动比例（`local`，均值 **19.64%**）、镜头平移候选（`pan`）、常规运动（`other`）与切镜保护（`protected`）。<br>代号对照：`kon` 轻音少女、`camp` 摇曳露营、`tanya` 幼女战记、`wise` 贤者之孙、`rock` 孤独摇滚、`rent` 租借女友、`elf` 葬送的芙莉莲、`hori` 堀与宫村、`moon` 月色真美、`phone` 带着智能手机闯荡异世界、`blue` 蓝色监狱 |
| [`data/cut-lookahead-additions.csv`](data/cut-lookahead-additions.csv) | 11 集暗场切镜复核 | 引入前后 5 帧滑动窗口后，相比单帧阈值额外抓出的暗场/同色调切镜统计 |
| [`data/m2-gpu-power-modes.csv`](data/m2-gpu-power-modes.csv) | 多组 65~600 秒稳态播放 | `libIOReport` 实测各模式下的 GPU 瓦特数（`gpu_W`）、每分钟焦耳数、显卡活跃主频（`active_MHz`）、静帧复用命中数与掉帧数 |
| [`data/m2-frame-6stages-ms.csv`](data/m2-frame-6stages-ms.csv) | 数万帧逐阶段计时 | 单帧流水线 6 阶段平均毫秒耗时：硬件解码（`hwdec`）→ CPU 分块扫帧（`scan`）→ 缓冲搬运（`transfer`）→ 苹果补帧模型（`model`）→ 超分着色与等待（`shader`）→ 图层送显（`enqueue`） |
| [`data/m3-ane-vs-gpu-power.csv`](data/m3-ane-vs-gpu-power.csv) | 68 秒与 10 分钟长稳对比 | 传统 GPU 着色器超分 vs 苹果 ANE 神经引擎超分 vs 单框局部超分（`tile_on`）的真实功耗与掉帧对照 |
