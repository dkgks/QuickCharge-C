# Quick Charge v4.0.4-c (Native C)

同步合入上游 `v3.2.88`–`v3.2.89` 后端修复到原生守护与辅助脚本：增强高刷刷新率浮点校验与 60 秒退避冷却、修正 `dumpsys` 活跃刷新率读取与开机早期快照计时，并保留 ColorOS 17 光场液态玻璃 WebUI 与全部安全底线（`versionCode: 4000400`）。

## 主要变更

- **原生 `qcmon` 与辅助脚本高刷守护增强**：
  - `qcmon.c` 中的 `hz_read_pair()` 改为浮点四舍五入避免 `119.99Hz` 被截断成 `119Hz`；`hz_lowpower()` 读取失败默认保守交回系统策略；`hz_guard()` 同步校验 `peak` 与 `min` 且连续失败 3 次后按单调时钟进入 60 秒冷却后重试；
  - Shell 侧 `sd_hz_readpair()` / `_sd_hz_matches()` / `sd_hz_now()` / `sd_hz_guard()` 同步对齐修复，`dumpsys display` 先排除 `supportedModes` 干扰精准读取当前活跃刷新率。
- **日志与快照细节优化**：
  - 修复 `sd_chg_snapshot()` 开机早期 `_sd_chg_scan=0` 误节流，补充 `-0.0W` 规整、`sd_dump_env()` 关闭日志早退，并降噪重载日志。
- **测试覆盖**：`tests/cool-unit.sh` 新增 `[25]` 组高刷与快照回归测试，经 ARM64 交叉编译与完整 CI 验证。

## 发布产物

- `QuickCharge-v4.0.4-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
