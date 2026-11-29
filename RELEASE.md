# Quick Charge v3.1.18-c (Native C)

完整移植上游 `v3.2.1` 壳温闭环校验与降流归因能力至原生 C 守护进程 `qcmon`，保留旧版 `state.conf` 兼容性、`hot_cutoff` 高温安全断开及本分支全部 PMS110 优化（`versionCode: 3011800`）。

## 主要变更

- **壳温三传感器识别与闭环回读校验**：
  - `is_shell_type()` / `shell_scan()` 统一按不区分大小写 `"shell"` 识别 `shell_front` / `shell_frame` / `shell_back`（含连字符 `shell-back` 等），并在 `zones_scan()` 重扫时刷新缓存。
  - `shell_reads()` / `shell_verify()` 采集全部壳温节点，以最高热点与目标值差值 `<= 2℃` 作为有效判据，状态持久化至 `run/shell.state`（`ok` / `why` / `fmt` / `up` / `max`）；当目标未变化但外部服务重置温度时自动重抓重打。
- **`/proc/shell-temp` 多格式自动探测**：
  - `shell_fmt_detect()` 自动识别 `idx`（`0 38000`）、`name`（`shell_back:38000`）、`plain`（`38000`）与 `none` 并缓存至 `run/shell.fmt`；`shell_proc_write()` 按格式写入，且关闭模拟时绝不写入 `0`。
  - 支持可选 `SD_SHELL_BIND=1` bind-mount 兜底回退（`bind_only`）。
- **`cool_down` 只读五态归因**：
  - 新增 `pwr_cause()` 精确归因 `spoof_off` / `unknown` / `ok` / `low_power` / `spoof_failed` / `thermal`；`cool_tick()` 按 `(cur, cause)` 双字段去重并在切入 `spoof_failed` / `low_power` 时立即告警。
  - `log_env()` 同步输出 `shell-zone=` 与 `cool_down` 的 `cause=` / `shell=` / `why=` 字段。
- **保留 3.1.17-c Fork 优化**：`hot_cutoff`（`42–55℃`）高温保护、向后兼容 `state.conf`（`dyn`→`static`）、全部 5 项 PMS110 修复及精简 WebUI/README。

## 发布产物

- `QuickCharge-v3.1.18-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
