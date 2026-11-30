# Quick Charge v3.1.20-c (Native C)

完整合入上游 `v3.2.4` / `v3.2.5` 覆盖层自愈、NoMount 安全防护与守护自动补挂能力至双仓库脚本及原生 C 守护进程 `qcmon`，保留单文件 `lib/qc.sh`、旧版 `state.conf` 兼容性及本分支全部优化（`versionCode: 3012000`）。

## 主要变更

- **覆盖层零挂载自愈（Shell 启动链 + `qcmon` 热路径）**：
  - `post-fs-data.sh`、`service.sh`、`sd_build_overrides()` 与 `sd_mount_overrides()` 统一通过 `sd_ovr_file_count()` 按文件数判空，彻底解决空目录残骸与 NoMount 清空 `mounts.list` 导致不触发重建的问题；新增 `sd_nm_adopt()` 与 20s 重建节流。
  - `qcmon.c` 新增 `mount_watch_hook()`，在主循环定期调用 `sd_mount_watch()`（支持 `mw.hold` 快速熔断及 `SD_SYROOT` 测试隔离）。
- **NoMount 健康校验与防卡死保护**：
  - `sd_nm_bin()` / `sd_nm_health()` 统一为 `nm ver` 增加超时保护；`sd_nm_reload()` 增加 `$SD_RUN/nm.lock` 并发锁与 10s 命令超时，异常时不发 `nm del` 且不调用私有 `metamount.sh`。
  - `sd_mount_watch()` 遵循 `safe-mode` / `overrides_off`，按 `60s → 180s → 600s` 退避补挂，超过 180s NoMount 无响应则写 `run/mw.hold` 熔断本次开机重试。
- **启动防重与诊断细节优化**：
  - `service.sh` 与 `sd_daemon_launch()` 新增 `run/launch.pid` 存活识别并将启动窗口延至 `30s`（`120 × 0.25s`）；`sd_dump_env()` 新增 `sd_mount_mode()` 与 `产物=<N>` 字段。
- **保留 3.1.19-c 全部特性**：ColorOS `bcc_current` 扩展与 `scr.bad` 容错、`charge` 模式自动电池温区伪装、`hot_cutoff`（`42–55℃`）高温保护、PMS110 修复及精简 WebUI/README。

## 发布产物

- `QuickCharge-v3.1.20-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
