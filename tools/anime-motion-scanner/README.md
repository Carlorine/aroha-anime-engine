# 工具 3：动漫静止画面与眨眼动嘴微动比例快速扫描器

利用 FFmpeg（`libavcodec`）解码 + Apple Silicon **ARM NEON 向量指令集**加速，几分钟内就能扫完十几集完整动漫，精准统计出：
- 有多少画面是**完全逐字节相同**的？
- 有多少画面是**一拍二 / 一拍三静止画面**（可以跳过补帧并直接复用上一张 4K 超分图省电）？
- 有多少画面只有 **不到 5% 的小区域在动**（比如角色全身不动只在说话动嘴、眨眼——绝不能偷懒跳过补帧！）？
- 有多少画面是**镜头平移候选**或**切换分镜**？

我们仓库 [`../../research/data/anime-11-episodes-motion.csv`](../../research/data/anime-11-episodes-motion.csv) 里 11 部番剧（377,715 对画面）的真实行业画像就是用它扫出来的。

## 编译与使用（macOS Apple Silicon + Homebrew FFmpeg）

```bash
# 1. 安装依赖（如已安装 ffmpeg / pkg-config 可跳过）
brew install ffmpeg pkg-config

# 2. 编译高速扫描器
cd tools/anime-motion-scanner
clang++ -std=c++17 -O3 -Wall -Wextra survey.cpp $(pkg-config --cflags --libs libavformat libavcodec libavutil) -o survey

# 3. 扫描任意本地 8-bit / 10-bit YUV420 动漫视频，生成逐帧对特征 CSV
./survey /path/to/episode.mkv > episode_pairs.csv

# 4. 用汇总脚本一键算出整集静止率、微动率、一拍二/一拍三段数与切镜比例
uv run --no-project --python 3.12 --with numpy python metrics.py episode_pairs.csv
```
