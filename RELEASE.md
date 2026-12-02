# Quick Charge v3.1.24-c (Native C)

完整同步上游 `XiaohaoQvQ/QuickCharge` `v3.2.10` (`e9f2dd28`)、`v3.2.11` (`e3c045e0`) 与 `141b0336` 全部改进，并修复原生 `qcmon` 缺失 `state.conf` 空转缺陷与多项日志、`tiers` 诊断隐藏问题，保持原生 C 守护进程与 Shell 版语义 1:1 对齐（`versionCode: 3012400`）。

## 主要变更

- **原生 `qcmon` 关键修复与日志两态对齐（修复 C1 + L2）**：
  - **修复缺失 `state.conf` 导致全零空转（C1）**：`conf_load()` 在 `fopen` 失败（`ENOENT` 或 `g_c.tick == 0`）时先调用 `conf_defaults()` 再返回，彻底消除重置配置或首次运行缺少 `state.conf` 时 `tick=0` 引发 100% CPU 忙等以及 `log_level=0` / `ufcs_auto=0` 失效的严重隐患。
  - **默认 `log_level=2` 与两态归一化（L2）**：`conf_defaults()` 默认启用 `log_level=2`；`conf_load()` 解析缺省值改为 `2` 并执行 `(g_c.log_level == 0) ? 0 : 2` 归一化，防止旧配置 `log_level=3/4` 持续刷调试日志且在 WebUI/状态输出中被隐藏。
- **诊断日志两态化与升级迁移（合入 `e9f2dd28` + 修复 L1/L2/L4）**：
  - 同步更新 `customize.sh` 新装默认 `log_level=2` 及 `defrev < 7` 升级迁移（`1/3/4 -> 2`，保留 `0`）；CLI（`action.sh level on|off`）、菜单与 WebUI 统一为两态开关（`开启` / `关闭`），修正 `off` 仅留错误的帮助文案并移除失效分支。
- **`tiers` 温控档位与限流点诊断重构（合入 `e3c045e0` + `141b0336` + 修复 T1–T7）**：
  - 采用紧凑双行布局并同时探测 `$SD_PS/battery` 与 `$SD_OPLUS_CHG`（标注 `[oplus]`，无桩节点遮蔽）；补充 `chg_current_max`、`$SD_OPLUS_USB/current_max` 与 `oplus_cool_down` / `charger/cool_down` 探测，并更新 `sd_probe` votable 文案。
  - 精确区分 mA / µA 单位及 `charge_control_limit` 档位索引（不再误报 `4mA`/`0mA`）；独立校验归一化 mA 的 `fcc` / `cmax`（修复单侧空值报错、混单位误判与 32 位溢出）；区分 `cool_down=1`（10W 限流）与 `>=2`（温控降档）；离线状态跳过无效判定并在查询前刷新协议缓存；加固 `dash`/`mksh`/BusyBox 引号与前导零八进制安全。
- **测试覆盖**：扩展 `tests/c-test.sh` 第 `[29]` 组原生测试（验证缺失 `state.conf` 默认参数与无空转、`log_level=4 -> 2` 屏蔽 `D` 级日志同时保留 `I` 级日志、`log_level=0` 静默），并新增 `tests/tiers-log-unit.sh` 接入 CI 全量验证。

## 发布产物

- `QuickCharge-v3.1.24-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
