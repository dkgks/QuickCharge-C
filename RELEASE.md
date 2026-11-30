# Quick Charge v3.1.19-c (Native C)

完整同步上游 `v3.2.2` / `v3.2.3` 关键增强至原生 C 守护进程 `qcmon` 与配套启动/诊断脚本，保留单文件 `lib/qc.sh`、旧版 `state.conf` 兼容性、`hot_cutoff` 高温安全断开及本分支全部优化（`versionCode: 3011900`）。

## 主要变更

- **ColorOS `bcc_current` 扩展与 FCC 自动容错（Shell + C 同步）**：
  - `curr_prepare()` 扩展至基础 17 个 / MTK 22 个候选（新增 `bcc_current`、`bcc_max`、`normal_current_now`、`charge_control_limit`），`MAXCURR` 提升至 `32`。
  - 新增 `scr.bad` 坏节点跳过列表及候选实读报告 `curr_report()`，亮屏 `≥2.5A` 实快充可自动学习基准。
- **`charge` 模式自动电池温区伪装与安全保护**：
  - `charge_batt_spoof()` 在 `charge` 模式且用户未固定 `batt_spoof` 时，充电期按 `min(shell_temp, 34)℃` 自动伪装电池热区；电芯温度达到 `42℃` 立即撤回并滞回至 `39℃` 恢复，拔线自动清理。
  - `cool_tick()` 日志附带 `batt=<real>/<spoof>` 并新增 `thermal` 阶段策略提示。
- **`oplus_chg/usb` 链路、开机 `boot_id` 与 NoMount 修复**：
  - `qcmon`（`chg_input` / `chg_line` / `log_env`）与 Shell 同步优先读取 `/sys/class/oplus_chg/usb/*` 及 3 路 `voocchg_ing`，大电流虚报时展示 `vooc=?`。
  - 集成 `boot_id` 跨开机判新、NoMount `nm add/del` 元数据重注及守护 `8s` 启动存活复检。
- **保留 3.1.18-c Fork 优化**：`hot_cutoff`（`42–55℃`）高温保护、向后兼容 `state.conf`（`dyn`→`static`）、全部 PMS110 修复及精简 WebUI/README。

## 发布产物

- `QuickCharge-v3.1.19-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
