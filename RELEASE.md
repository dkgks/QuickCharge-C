# Quick Charge v3.1.25-c (Native C)

基于实机抓包诊断同时修复两项影响 ColorOS 17 / SM8850 / KernelSU 用户体验的隐藏问题：（1）`/proc/shell-temp` 读写格式不对称导致亮屏 SuperVOOC 仅约 10W；（2）Android Toybox `tr -d '\000'` 误判健康 UTF-8 `module.prop` 触发 UTF-16 误转码，导致 KernelSU 不显示模块名称、版本号与作者，保持与 Shell 版 `v3.1.25` 1:1 对齐（`versionCode: 3012500`）。

## 主要变更

- **修复原生 `qcmon` `/proc/shell-temp` 写入格式不匹配与回读盲区（实机根因修复）**：
  - **写后即验与自动回退（`plain -> idx -> name`）**：`shell_proc_write()` 在按 `shell.fmt` 写入后立即调用 `shell_proc_temp()` 回读 `/proc/shell-temp`；若遇到「读出为无换行单值 `39329`、却只认 `idx` 格式 `0 25000` 写入」的内核，回读仍偏离目标 `>2℃` 时自动尝试 `idx` / `name` / `plain`，确认生效后立即更新 `g_shell_fmt` 与 `run/shell.fmt` 并记录日志。
  - **壳温校验闭环纳管 `/proc/shell-temp`**：`shell_verify()` 同步检验三路 `thermal_zone` 与 `/proc/shell-temp` 回读温度，避免 `emul_temp` 生效后守护走缓存快路径、`g_sh_last_ok=1` 导致 `/proc/shell-temp` 真实高温持续触发系统 `horae` 降流（`cool_down=3`）。
- **修复 KernelSU 中模块名称 / 版本 / 作者消失（Toybox `tr -d '\000'` 误杀 `module.prop`）**：
  - `sd_prop_has_nul()` 改用 `od -tx1` 检测真实 `0x00` 字节，彻底消除 Android Toybox `tr -d '\000'` 误删 `versionCode` 里的 `'0'` 后把 UTF-8 `module.prop` 转成 UTF-16 乱码的问题。
  - 加固 `sd_prop_fix()`、`sd_sync_desc()` 与原生 `qcmon` `sync_desc()`：校验 `id=` / `name=` / `version=` 键完整性并显式恢复 `0644` 文件权限。
- **开机清理陈旧格式缓存**：`post-fs-data.sh` 与 `service.sh` 启动清理阶段一并移除旧 `run/shell.fmt`，确保升级后重新探测生效。
- **测试覆盖**：`tests/c-test.sh` 新增第 `[30]` 组原生测试（无换行 `/proc/shell-temp` 读回与漂移重抓），`tests/cool-unit.sh` 新增 `[6b]` 与 `[13]` 组测试，全部接入 GitHub Actions CI。

## 发布产物

- `QuickCharge-v3.1.25-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
