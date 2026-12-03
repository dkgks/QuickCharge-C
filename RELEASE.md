# Quick Charge v3.1.27-c (Native C)

选择性合入上游 `XiaohaoQvQ/QuickCharge` `v3.2.19`–`v3.2.21`（`88cd0e70`..`b67286bc`）中的 8 项高价值稳定性与精确度修复并 1:1 移植至原生 ARM64 守护进程 `qcmon`，同时移除 `customize.sh` 刷入期冲突模块关键词误报扫描（零跳转弹窗），继续保留全部 Fork 特性与 `/proc/shell-temp` 闭环校验（`versionCode: 3012700`）。

## 主要变更

- **原生 `qcmon` 壳温状态与挂前真值缓存**：
  - `shell_emul` 改为仅当 `shell_apply(celsius) == 0 && g_sh_ok == 1` 时置 `g_emul_ok = 1`；同步更新 WebUI `rewritten()`，确保 `emul_ok` 准确反映壳温传感器实际回读压制状态。
  - `spoof_one` 卸载/挂载前缓存挂前真实温度到 `run/<zone>.real`（`spoof_unlink_zone` 同步清理），`sentinel_temp` 统一优先读取 `.real` 真值（电池同时走电量计优先），使 `shell_target`、遥测与 `hot_cutoff` 均不受已挂载假温度干扰。
- **原生电流单位锁定与精确判别**：
  - `chg_current` 升级为 `cur_norm_batt`：`>50000` 样本自动持久化 `data/cur.unit=ua`（保留 1S 80–100W+ 快充裕量），`≤50000` 且未锁定时需 `Charging/Full` + `bcc_current` 同量级或 `capacity < 85%` 旁证才按 mA 放大，彻底消除待机/满电 `8000µA` 误报 `8A`。
  - `scr_read_ma` 引入 `scr_is_ma_node` 白名单，区分标准 `/power_supply/`（µA）与 `bcc_*`/`chg_current_max`（mA），避免 `50000` µA 被当成 `50000mA`。
- **原生 UFCS / PPS 单位锁定与立即让位**：
  - `uf_read_pinned` 阈值收紧至 `>12000` 并持久化 `data/ufcs.unit=ua`（`action.sh reset` 同步清理 `ufcs.unit` 与 `cur.unit`）。
  - `uf_engage` 接管成功时立即调用 `scr_release()` 释放亮屏 FCC 节点占用。
- **相对折半掉功率诊断与覆盖层重构**：
  - `pwr_drop_watch` 改为 `prev >= 12 && pb <= prev / 2` 相对折半触发，并在「掉功率」与「输入降档」日志中附带 `vote=<fv>/<fa> fcc=<val> lease=<on|->`。
  - 同步 `action.sh batt` 开关重建覆盖层、`action.sh check` 电流原始读数诊断及 `customize.sh` 无误报精简。
- **测试覆盖**：`tests/c-test.sh` 新增第 `[32]` 组 C 原生回归测试，连同 Shell 单元测试全部接入 GitHub Actions CI。

## 发布产物

- `QuickCharge-v3.1.27-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
