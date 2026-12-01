# Quick Charge v3.1.22-c (Native C)

完整合入上游 `XiaohaoQvQ/QuickCharge` 重写版 `v3.2.6`（`ufcs` 公有快充自动提流引擎 + MMS 优先协议识别 + 2 秒切片闭环）与 `v3.2.7`（GPLv3 协议合规清理），并原生移植至 C 守护进程 `qcmon`，采用方案 A（默认开启并保留 WebUI 开关），同时保留 2S 折半、回读回滚及全套 Fork 特性（`versionCode: 3012200`）。

## 主要变更

- **原生 `qcmon` UFCS / PPS 自动提流引擎**：
  - `src/qcmon.c` 新增 `uf_mms_scan()`、`uf_proto()`、`uf_locate()`、`uf_read()`、`uf_put()`、`uf_batt_mv()`、`uf_next()`、`uf_engage()`、`uf_release()`、`uf_recover()` 与 `uf_tick()`，实现 MMS 在线位优先识别（单线采信/多线判未知/全离线回退）、模糊目录扫描、`µA`/`mA` 自动单位适配、以及 2 秒切片（`nanosleep` 分片）比例控制（死区 `±80mV`，单步 `[-800, +400]mA`，范围 `1000–6000mA`）。
  - 完整保留安全增强：接管写入回读校验与失败自动回滚 `force_val`、先 `force_active=0` 再写回原值、2S 串联电压自动折半、接管期间 `scr_tick()` 自动让位、`Full`/息屏/拔线/超温（默认 `42℃`，可调 `36–60℃`）及 `hot_cutoff` 联动交还。
- **WebUI / CLI / GPLv3 全同步**：
  - 支持 `sh action.sh ufcs <on|off|mv N|t N>`、`action.sh json` 新增 `proto`/`uf`/`uf_auto`/`uf_ma`/`uf_mv`/`uf_t`/`uf_tgt` 字段，WebUI「核心参数」提供方案 A 状态展示与一键开关；同步移除 `v3.2.7` 非 GPLv3 附加声明。
- **测试覆盖**：新增 `tests/ufcs-unit.sh` 与 `tests/c-test.sh` 第 `[28]` 组原生测试（覆盖 MMS 优先/多线避让、`µA` 节点、2S 折半 2s 切片步进、`Full` 交还恢复原值与 `ufcs_auto=0` 动态重载），经 `aarch64-linux-gnu-gcc` + QEMU ARM64 验证。

## 发布产物

- `QuickCharge-v3.1.22-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
