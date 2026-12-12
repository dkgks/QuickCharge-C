# Quick Charge v3.1.32-c (Native C)

修复真机启动脚本阶段由异常 sysfs 节点触发的 `tr` 满核卡死问题，同步完善同次开机日志保护、软链配置目录去重及 `qcmon` 满电快照标签（`versionCode: 3013200`）。

## 主要变更

- **根治共享脚本 `sd_read1` 触发 `tr` 满核死循环**：
  - 移除 `sd_read1` 中在 `[ -s "$1" ]` 为真时直接 `tr -d ' \t\r\n' <"$1"` 读取 sysfs 节点的兜底分支，改用纯 shell 有界 `while IFS= read -r` 读取，避免 `normal_current_now` 等读取报错的 sysfs 节点把 `tr` 拉入 100% CPU 空转并阻塞 `service.sh`。
- **同次开机重跑 `post-fs-data.sh` 保留已有日志**：
  - `post-fs-data.sh` 增加 `sd_log_is_current` 判定，同次开机（`boot_id` 未变）重跑启动阶段不再误清空 `log.txt` 与 `log.old.txt`。
- **配置扫描软链目录去重**：
  - `sd_build_overrides` 通过 `pwd -P` 解析真实目录并跳过重复路径，避免 `/system/vendor/etc` 与 `/vendor/etc` 同指向同一目录导致重复生成与「部分挂载」误报。
- **满电状态日志标签修正**：
  - `qcmon.c` `chg_snapshot` 与共享脚本 `sd_chg_snapshot` 在状态切至 `Full` 时统一输出「充满」标签，不再显示为「插电」。
- **测试覆盖**：`tests/cool-unit.sh` 新增 `[21]` 组回归断言，`tests/c-test.sh` 新增 `[36]` 组 C 侧回归断言，经 ARM64 交叉编译与完整 CI 验证。

## 发布产物

- `QuickCharge-v3.1.32-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
