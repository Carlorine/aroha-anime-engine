# 工具 2：免管理员密码（无需 `sudo`）的苹果显卡实时耗电测量仪

单文件 Objective-C 命令行小工具，**不需要管理员密码、不用跑 `sudo powermetrics`**，在普通用户权限下直接读取 macOS `libIOReport` 硬件能量计数器与 `GPUPH` 频率驻留表，每秒输出真实的 **GPU 瓦特功耗（W）、显卡繁忙百分比、活跃主频（MHz）、整机负载代理功耗与温控状态**。

## 一行命令编译与运行（macOS Apple Silicon）

```bash
cd tools/apple-gpu-wattmeter
clang -fobjc-arc -O2 -Wall -Wextra -framework Foundation -framework QuartzCore -framework IOKit -lIOReport sample.m -o sample

# 采样 5 秒，每秒打印一行 CSV 实时瓦特数据
./sample 5

# 查看当前苹果芯片支持的所有底层能量与性能通道
./sample --channels
```

## 输出字段说明

`./sample 5` 会输出标准 CSV 表头与每秒增量算出的真实瓦特值，非常适合拿脚本管道接住做 A/B 性能对比：

- `gpu_w`：**最核心指标**——该秒内苹果显卡（GPU Energy）真实平均功耗（单位：瓦特 `W`）。
- `gpu_busy_pct` / `gpu_active_mhz`：显卡处于活跃性能状态的占比（`%`）与加权平均工作频率（`MHz`）。
- `system_w`：来自 `AppleSmartBattery` 的整机负载功耗代理值（含屏幕与后台；注意电池注册表可能数秒刷新一次，长窗口建议用 `Δsystem_accum_mw / Δsystem_count / 1000` 计算稳态均值）。
- `thermal`：系统当前温控等级（`nominal` / `fair` / `serious` / `critical`）。

> **安全说明**：本工具仅用于本地开发与性能评测，使用 macOS 内部 `IOReport` 遥测符号，请勿直接静态链接进上架 Mac App Store 的正式包中。
