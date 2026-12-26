# Quick Charge C (Native Daemon)

适用于 OPPO / 一加 / realme（ColorOS / RealmeUI）的轻量级温控伪装与快充解锁模块（原生 ARM64 C 语言守护进程 `qcmon`），支持 **Magisk / KernelSU / APatch**。

> 本仓库 Fork 自 [XiaohaoQvQ/QuickCharge-C](https://github.com/XiaohaoQvQ/QuickCharge-C)，提供纯 C 原生守护进程以降低唤醒与内存开销，并新增高温断开兜底与 ARM64 交叉编译 CI/Release 流水线。Shell 脚本版见 [dkgks/QuickCharge](https://github.com/dkgks/QuickCharge)。

## 核心特性

- **原生 `qcmon` ARM64 守护进程**：由 C 实现主循环与传感器读取，显著降低 Shell 子进程频繁 `fork` 带来的能耗与延迟。
- **壳温伪装与闭环回读校验**：默认 `charge` 模式（基准 `30℃`，可调 `20–33℃`）；自动识别 `/proc/shell-temp` 格式（`idx` / `name` / `plain` 并缓存至 `run/shell.fmt`），支持三传感器（`shell_front` / `shell_frame` / `shell_back` 含连字符）回读校验（`<=2℃` 容差）与 `cool_down` 严格只读归因（含 `odd` 节点反相识别），异常时记录告警至 `run/shell.state`。
- **电压红线 OVP 与亮屏快充联动保护（Shell/C 双仓同步）**：`qcmon` 2 秒主循环切片监控单芯电压（`≥6000mV` 自动按芯数折算），软线 `ovp_mv`（默认 `4575mV`）连两拍或硬线 `4610mV` 单拍触发时撤掉 UFCS/PPS 电流票并调用 `scr_release()` 释放亮屏 FCC，写 `run/ovp.hold` 锁存至拔线（锁存期跳过 `uf_tick` 与 `scr_tick`）；不写 `CHG_DISABLE`，停充交还原厂。
- **有界 UFCS / PPS 提流与协议识别**：支持 `charge_technology` 14=SVOOC / 15=UFCS / ≥16=PD 精准判定；默认 `42℃` 提流熔断保护，前后端统一有界 `36–55℃`，严禁设为 `0`。
- **电池伪装真值高温熔断与失读保护（Shell/C 双仓同步）**：`qcmon` 新增有界 `batt_stop`（手动模式默认 `44℃`，`36–50℃`）与 `batt_stop_chg`（充电自动伪装默认 `40℃`，`36–50℃`）真值熔断与 `3℃` 滞回恢复，严禁设为 `0`；真实电池温度不可读时立即撤回 `SC_BATT` 伪装（fail-closed）；`batt_temp_ps()` 同步支持 `POWER_SUPPLY_TEMP=` 与 `TEMP=` 双字段解析。
- **物理高温断开（Fork 新增）**：支持 `hot_cutoff`（`off` 或 `42–55℃`），超温恢复真实温控并在降温 `3℃` 后自动重接。
- **全套温控与快充解锁**：支持核温（`core` / `noncore` `20–100℃`）、电池温度（`batt` `20–45℃`，支持 `batt stop` / `batt stop_chg`）及快充电流限制解除（`unlock`，充电状态门控 + 回读校验 + 20s 功率观测）。
- **高刷锁定与守护**：支持 `90–185Hz`（`soft` / `hard`）锁定与 `hzguard` 掉刷监控。
- **全新 ColorOS 17 光场液态玻璃 WebUI 与守护保活**：单文件零外部依赖升级为「监控 / 保护 / 设置」三标签悬浮液态玻璃界面，支持「跟随系统 / 浅色光场 / 深色光场」无闪烁主题切换、顶部流体云状态胶囊、实时快充协议标识、发光双曲线 SVG 实时功率/电池温度监控（温度失读留白断线、`1s / 3s / 5s` 刷新间隔、`sampleEpoch` 防旧回调覆盖、切后台暂停）、四重安全保护与运行日志/环境自检内置查看器；保留单飞 `load()`、`_laneQueue` FIFO 回调队列与写失败 300ms 回纠；`qcmon` 真机启动自动设置 `oom_score_adj=-1000` 并脱离 WebUI cgroup 子组防误杀。

## 快速上手

1. 前往 [Releases](https://github.com/dkgks/QuickCharge-C/releases/latest) 下载 `QuickCharge-v4.0.5-c.zip`。
2. 在 Magisk / KernelSU / APatch 中刷入模块并重启（模块内已内置经 CI 静态/交叉编译验证的 ARM64 `bin/qcmon`）。
3. 通过 **WebUI** 或 `action.sh` / `qcmon` 命令行管理。

### 默认配置

| 配置项 | 默认值 | 可调范围 / 说明 |
| --- | --- | --- |
| 壳温模式 (`temp_mode`) | `charge` | `off` / `static` / `charge` |
| 基准壳温 (`shell_temp`) | `30℃` | `20–33℃`（动态曲线偏移 `+12℃`） |
| 物理高温断开 (`hot_cutoff`) | `off` | `off` / `42–55℃`（滞回 `3℃`） |
| 电池/核温伪装 | `off` | 电池 `20–45℃`，核心/非核心 `20–100℃` |
| 电池伪装熔断 (`batt_stop`/`batt_stop_chg`) | `44℃` / `40℃` | 真实电池温度有界熔断（`36–50℃`，降温 `3℃` 恢复，失读立即撤回，严禁设 `0`） |
| 电压红线 (`ovp_guard`/`ovp_mv`) | `1` / `4575` | 单芯过压撤票并释放亮屏 FCC 交还原厂（软线 `4300–4650mV` 连两拍 / 硬线 `4610mV` 单拍） |
| UFCS 提流熔断 (`ufcs_auto`/`ufcs_t`) | `1` / `42℃` | 自动接管 UFCS/PPS，WebUI 滑块有界 `36–55℃`（严禁设 `0`） |
| 快充解锁 (`chg_unlock`) | `0`（关） | `on` / `off` |
| 诊断日志 (`log_level`) | `2`（开） | `on`（默认开启详细级）/ `off`（仅留错误） |
| 轮询周期 (`tick`) | `15s` | 守护进程巡检间隔 |

## 命令行参考

### 模块控制 (`action.sh`)

```sh
sh action.sh temp [off|static|charge [T]]   # 切换温控模式
sh action.sh base <20-33>                   # 设置基准壳温
sh action.sh cutoff <off|42-55>             # 设置物理高温断开阈值
sh action.sh batt <off|20-45>               # 电池温度伪装
sh action.sh batt stop <36-50>              # 手动电池伪装真值熔断阈值（默认 44℃，严禁设 0）
sh action.sh batt stop_chg <36-50>          # 充电自动电池伪装熔断阈值（默认 40℃，严禁设 0）
sh action.sh core <off|20-100>              # 核心温度伪装
sh action.sh noncore <off|20-100>           # 非核心温度伪装
sh action.sh unlock <on|off>                # 快充限制解锁
sh action.sh ufcs <on|off|mv N|t N>         # UFCS/PPS 自动提流（默认开，mv 4000-4600 / t 36-55）
sh action.sh ovp <on|off|4300-4650>        # 电压红线（默认开 4575mV，超阈值撤票锁存到拔线）
sh action.sh hz <off|90..185> [soft|hard]   # 刷新率锁定
sh action.sh hzguard <on|off>               # 刷新率守护
sh action.sh overrides <on|off>             # 覆盖层开关
sh action.sh status | chg | tiers | zones   # 状态与节点诊断
sh action.sh logs [i|w|e|boot|daemon] [N]   # 查看日志
sh action.sh level <on|off>                 # 诊断日志开关（默认开，off 仅留错误）
sh action.sh rebuild | restart | reset      # 重建映射 / 重启 / 重置
```

### 原生守护进程工具 (`bin/qcmon`)

```sh
qcmon zones       # 列出识别到的 thermal_zone 及权重排序
qcmon once        # 执行单次巡检并输出决策结果
qcmon chg         # 读取当前充电状态与电流/电压
qcmon sensor      # 采集并打印核心温度传感器读数
qcmon bench [N]   # 运行 N 轮轮询性能基准测试
qcmon -v          # 查看 qcmon 版本信息
```

## CI 与上游致谢

- GitHub Actions 在 `aarch64-linux-gnu` 工具链下自动编译 `bin/qcmon`，并通过 QEMU user-mode 运行 `tests/c-test.sh` 及全部 Shell 单元测试（含 `ovp-unit`、`tiers-log-unit`）验证。
- 上游致谢：[XiaohaoQvQ/QuickCharge-C](https://github.com/XiaohaoQvQ/QuickCharge-C)
