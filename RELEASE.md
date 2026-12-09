# Quick Charge v3.1.29-c (Native C)

与 Shell 版保持 1:1 同步，将上游 `XiaohaoQvQ/QuickCharge` / `QuickCharge-C` `v3.2.27`–`v3.2.40`（`3.3.0-c`–`3.3.14-c`）中的 9 项核心安全/可靠性修复与 WebUI 响应重构合入原生 `qcmon` 守护与共享脚本，并新增有界 UFCS 提流熔断温度滑块（`36–55℃`，默认 `42℃`），保持 `cool_down` 严格只读与精简双仓架构（`versionCode: 3012900`）。

## 主要变更

- **原生 `qcmon` OVP 红线联动释放亮屏 FCC（源自 `v3.2.35`/`v3.2.37`）**：
  - `ovp_fire()` 触发时在撤回 UFCS/PPS 票的同时调用 `scr_release()` 还原亮屏快充 FCC；`scr_tick()` 开头检查 `run/ovp.hold`，红线锁存期不再覆写 FCC。
- **原生 `charge_technology` 协议精准映射（源自 `v3.2.40` / `3.3.14-c`）**：
  - `uf_proto` 细分 `tech == 14 -> "vooc"`（SVOOC）、`15 -> "ufcs"`、`>= 16 -> "pd"`，解决 ColorOS 16 / realme UI 7 下 65W SVOOC 误判为 PD 的问题。
- **原生守护保活与 cgroup 脱离（源自 `v3.2.34` / `3.3.8-c`）**：
  - `qcmon` 真机启动时尽力写入 `/proc/self/oom_score_adj = -1000` 并退出 WebUI cgroup v2 子组（测试模式下跳过）；`service.sh` 同步补齐 `setsid` 绝对路径查找。
- **`mountinfo` `/data` 剥离前缀修复（源自 `v3.2.36`+`v3.2.37` / `3.3.11-c`）**：
  - 修复 `qcmon.c` 中 `count_mounts_under()` 及共享脚本的挂载归属匹配，同时识别完整路径与去 `/data` 形态（`/adb/...`），防止误卸其它模块的 bind mount。
- **电流防抖、FCC 排序与阶梯解锁门控（源自 `v3.2.35`–`v3.2.37` / `3.3.10-c`）**：
  - `cur_small_charging_ma` 在守护循环中增加 3 秒持续 `Charging` 防抖，避免刚插电瞬时 µA 读数误锁 mA；`scr_fcc_node` 将 `normal_current_now` 降至末位兜底。
  - `unlock_tick` 增加 `Charging|Full` 门控、写后回读校验及 20 秒功率观测日志（64 位安全双电芯电压折算与 `up_ticks()` 单调时间）。
- **只读诊断 `odd` 归因与跨重启保护（源自 `v3.2.28`/`v3.2.35`/`v3.2.37`）**：
  - `cool_down` 继续保持**严格只读**；`pwr_cause` 在壳温伪装正常且 `|ibat| > 2.5A` 时归类为 `odd` 并仅记只读提示。
  - 共享脚本补齐 `mw.state`/`ovr.try`/`nm.lock` 的 `now < last` 跨开机重置、`sd_dump_env` 真温读取及 `sd_xf_hightemp` 翻转属性日志。
- **WebUI 响应重构与有界 UFCS 提流安全滑块（源自 `v3.2.32`+`v3.2.33` + Fork 安全定制）**：
  - 同步单飞 `load()`、`_inflight` 去重、滑块命令返回即解锁（8 秒兜底）+ 900ms 合并刷新、`rebuild` 60 秒 / `restart` 30 秒超时与禁用态、`:disabled` 旋转动画、同步通道 30ms 让帧重绘，以及刷新按钮区分「已在刷新中」与真实错误提示。
  - 核心参数区新增**有界 UFCS/PPS 提流熔断温度滑块**（`36–55℃`，默认 `42℃`），**严格保留安全上限且不提供 `0`/无上限选项**。
- **主动排除的上游不安全/不兼容变更**：
  - 拒绝 `3.3.0-c` 19 文件拆分与纯 C trampoline 重写、拒绝安装期 QQ 弹窗与非 GPLv3 限制声明、拒绝取消电池温区真值熔断、拒绝默认开启无温控上限的 `boost=1`、拒绝 `ufcs_t=0`（取消温度墙）及卸载写 `0` 到 `/proc/shell-temp`。
- **测试覆盖**：`tests/c-test.sh` 新增第 `[34]` 组回归测试，连同 `ovp-unit`、`cool-unit` `[19]` 组全部接入 GitHub Actions CI（QEMU + ARM64 交叉编译）。

## 发布产物

- `QuickCharge-v3.1.29-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
