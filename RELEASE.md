# Quick Charge v3.1.26-c (Native C)

选择性同步上游 `XiaohaoQvQ/QuickCharge` `v3.2.12`–`v3.2.18`（`3b0bd3fb`..`441fcdba`）高价值修复并 1:1 移植至原生 ARM64 守护进程 `qcmon`，继续保留 RMX5200 `/proc/shell-temp` 闭环校验、`module.prop` UTF-16 防护及全部 Fork 特性（`versionCode: 3012600`）。

## 主要变更

- **原生 `qcmon` 温区清单撤销与热源隔离（P0）**：
  - `spoof_apply` 维护 `run/spoof.<scope>.list` 挂载清单，`spoof_clear_scope` 按清单与作用域去重卸载，修复 `core` 兜底温区残留；区分单组关闭重挂与 `hot_cutoff` / 关闭 / 拔线整组撤回；`SC_NONCORE` 排除 `is_hot_load` 热源温区。
- **原生 UFCS / PPS 稳定性与安全保护（P0/P1）**：
  - `uf_release` 先读 `force_val` 再写 `force_active=0`；`uninstall.sh` 统一 GPLv3 开源头并在卸载时基于 `run/ufcs.lease` 安全释放残留 `force_active=1`（不归零 `/proc/shell-temp`）。
  - 新增双路径 `uf_vusb_ok`（仅可读电压 `<4V` 时静默跳过，不阻断缺节点机型）、`uf_soft(20/120)` 分层退避与 `600s` 日志节流、`uf_cool(60/300)` 分层冷却，以及在安全/在位/电池温度校验之后的 2 拍 `unknown` 协议抖动容忍（兼容 `Unknown Unknown` 与多节点互斥提示）。
- **锁兼容、读数修复与缓存恢复（P0/P1）**：
  - `state_set` 升级为基于 `g_data/.state.lock/pid` 的 PID 存活 + TOCTOU 宽限锁，与 Shell 侧 `sd_state_set` 完全共用锁协议。
  - 修复 `chg_input` 小电流涓流（`14000µA`）误判；`scr_apply` 补充 `step_charging_current` 识别与上界回读校验还原；`cool_node` 改用 `300s` `up_ticks()` 负缓存 TTL。
- **原生 2 秒掉功率与输入降档事件监控（P2）**：
  - `qcmon` 2 秒主循环切片内置支持双电芯 `volt_pack` 与 64 位整除防溢出的 `pwr_drop_watch()`，零子进程开销记录「掉功率」「功率恢复」与「输入降档」；同步 `check` 输入三元组与 Shell 侧全部并发/安全修复。
- **测试覆盖**：`tests/c-test.sh` 新增第 `[31]` 组原生测试，连同 `cool-unit`、`ufcs-unit`、`state-unit`、`mount-unit`、`tiers-log-unit` 全部接入 GitHub Actions CI。

## 发布产物

- `QuickCharge-v3.1.26-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
