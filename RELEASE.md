# Quick Charge v3.1.21-c (Native C)

完整合入上游 `v3.2.6` UFCS / PPS 协议电流投票接管并原生移植至 C 守护进程 `qcmon`，同时同步 Shell / WebUI / CLI 与双电芯 / `Full` / `hot_cutoff` 联动优化，保留单文件 `lib/qc.sh` 及旧版 `state.conf` 兼容（`versionCode: 3012100`）。

## 主要变更

- **原生 `qcmon` UFCS / PPS 投票状态机**：
  - `src/qcmon.c` 新增 `vote_proto()`、`vote_online()`、`vote_apply()`、`vote_release()`、`vote_recover()`、`vote_adjust()` 与 `vote_tick()`，实现与 Shell 版 1:1 对齐的电压闭环调节、租约持久化与启动残局恢复。
  - 完整复刻安全护栏：电芯 `≥42℃` 撤销与 5 分钟冷却（`vote.cool`）、先关 `force_active=0` 再复原 `force_val`、系统收回或不可写写 `vote.hold`、进程退出及 `hot_cutoff` 联动释放、双电芯串联电压自动折半及 `Full` 满电交还。
- **Shell / CLI / WebUI 全同步**：
  - 支持 `sh action.sh vote [status|on|always|off|mv|init|max|step]`、`action.sh json` 新增 `vote` 字段及 WebUI「协议投票接管」交互控制。
- **测试覆盖**：新增 `tests/vote-unit.sh` 与 `tests/c-test.sh` 第 `[28]` 组原生投票集成校验（经 `aarch64-linux-gnu-gcc` + QEMU ARM64 验证）。

## 发布产物

- `QuickCharge-v3.1.21-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
