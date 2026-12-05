# Quick Charge v3.1.28-c (Native C)

采用稳健合入策略（方案 A），同步上游 `XiaohaoQvQ/QuickCharge` / `QuickCharge-C` `v3.2.24`–`v3.2.26` 中的原生 `qcmon` 电压红线 OVP 保护、`SIGHUP` 重载、动态配置写入、慢开机容错及 WebUI 体验修复，继续保持 `cool_down` 只读与 Fork 全部闭环特性（`versionCode: 3012800`）。

## 主要变更

- **原生 `qcmon` 电池电压红线 OVP 保护（源自 `v3.2.24`）**：
  - 新增 `usb_present()`、`ovp_mv()`、`ovp_fire()` 与 `ovp_tick()`，在主循环与 2 秒切片持续运行（支持 `ovp_guard` 与 `ovp_mv` 配置加载/夹紧）。
  - 单芯软线 `4575mV`（`4300–4650mV`）连续两拍或硬线 `4610mV` 单拍触发（双电芯 `≥6000mV` 按芯数折算），立即 `uf_release` 撤票并写 `run/ovp.hold` 锁存至拔线（`uf_tick()` 在锁存期跳过接管）；不写 `CHG_DISABLE`、不强改 `cool_down`。
- **原生守护信号与配置可靠性修复（源自 `v3.2.25`）**：
  - 修复 `qcmon.c` 将 `SIGHUP` 错误绑定到 `on_term` 的缺陷，改为与 `SIGUSR1` 同绑 `on_usr1`，彻底解决设置改写触发 `SIGHUP` 后误杀守护并走 `restore_all()` 还原的问题。
  - `state_set()` 改为按 `state.conf` 文件大小动态分配缓冲区（`8KB–256KB`），消除配置超 `8KB` 截断风险。
  - `conf_load()` 改为每次读取前无条件恢复默认值，确保 `state.conf` 被删除时不再沿用内存旧配置。
  - 新增 `hz_boot()`，真机守护启动时校验并补写被系统重置的刷新率（在测试模式下安全跳过）。
- **慢开机容错、卸载与 WebUI 修复（源自 `v3.2.25`–`v3.2.26`）**：
  - 同步 `service.sh` `boot_completed` 超时不退出与 `_sd_temp_fail` 递增、`uninstall.sh` `grep -qaE` 与清理 `ovp.hold`、`action.sh ovp` 命令行及 WebUI 6 项修复。
- **测试覆盖**：新增 `tests/ovp-unit.sh` 并在 `tests/c-test.sh` 新增第 `[33]` 组原生测试（OVP 触发/折算/拔线解锁、`SIGHUP` 重载存活、删除 `state.conf` 回默认值），全部接入 GitHub Actions CI（QEMU + ARM64 实编译）。

## 发布产物

- `QuickCharge-v3.1.28-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
