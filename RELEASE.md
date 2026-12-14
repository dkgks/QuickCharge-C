# Quick Charge v3.1.33-c (Native C)

原生守护进程 `qcmon` 与控制脚本同步引入电池伪装真值高温熔断及失读自动撤回保护，升级 WebUI 双曲线实时功耗监控与回调队列健壮性，并优化脚本采样热点与状态原子写入（`versionCode: 3013300`）。

## 主要变更

- **原生 `qcmon` 与控制脚本电池伪装真值熔断（双仓同步）**：
  - `qcmon` 配置与守护循环新增有界 `batt_stop`（手动模式默认 `44℃`，有效范围 `36–50℃`）与 `batt_stop_chg`（充电自动伪装默认 `40℃`，有效范围 `36–50℃`），均带 `3℃` 滞回恢复并严格拒绝 `0`（无上限）；`ufcs_t` 统一收紧至 `36–55℃`（默认 `42℃`）。
  - 真实电池温度不可读时，`charge_batt_spoof()` 与 `batt_sp_guard()` 均立即撤回 `SC_BATT` 伪装（fail-closed）并记录告警日志；保留 `hot_cutoff`（`42–55℃`）作为整机物理高温兜底。
  - `batt_temp_ps()` 与共享脚本同步支持 `uevent` 中 `POWER_SUPPLY_TEMP=` 与 `TEMP=` 双字段解析；`action.sh` 新增 `batt stop <36-50>` 与 `batt stop_chg <36-50>` 控制子命令。
- **状态原子写入、热点去 fork 与卸载清理加固**：
  - `state.conf` 升级为单趟原子替换写入并兼容无尾随换行/CRLF；功耗中值计算、刷新率查询与 `action.sh json` 大幅减少子进程 fork；`uninstall.sh` 增加路径限定守护进程清理兜底。
- **WebUI 实时监控与交互健壮性升级**：
  - 新增 `metricNumber()` 防止缺失或非数字遥测被静默转换为 `0`。
  - 实时功耗升级为功率（W）+ 电池温度（℃）双曲线图表（温度缺读自动断线不假补值），新增电池电量百分比、采样时间戳与读数异常 `.stale` 视觉态。
  - 新增 `sampleEpoch` 防过期回调覆盖新采样、切后台自动停采以及 `1s / 3s / 5s` 采样周期切换（持久化保存）。
  - `_inflight` 升级为回调队列确保并发触发均能正常回调；命令写失败后 300ms 自动重新拉取状态回纠控件显示。
- **测试覆盖**：`tests/cool-unit.sh` 新增 `[22]` 组回归断言，`tests/c-test.sh` 新增 `[37]` 组 C 侧回归断言，经 ARM64 交叉编译与完整 CI 验证。

## 发布产物

- `QuickCharge-v3.1.33-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
