# Quick Charge v3.1.31-c (Native C)

同步上游 `XiaohaoQvQ/QuickCharge-C` `3.3.18-c`–`3.3.22-c` 关键修复至 `qcmon` 原生守护进程与共享配置脚本，修复 120Hz 帧率表适配、公有 UFCS/PPS 接管末端电压过冲及诊断日志细节（`versionCode: 3013100`）。

## 主要变更

- **帧率表改写恢复统一 `144`（源自 `v3.2.45`）**：
  - 共享脚本 `sd_xf_fps` 恢复将 `thermallevel_to_fps.xml` 中的 `fps` 属性统一写入 `144`，避免部分 120Hz 机型因显式写 `120` 而回落锁 60fps。
- **UFCS / PPS 闭环控制律与高电量/红线前温和交还（源自 `3.3.18-c` / `3.3.19-c`）**：
  - `qcmon.c` `uf_next` 死区收窄至 `±50mV`，超压降流 `-10 mA/mV`（单拍最多 `-3000mA`），升流 `+0.25 mA/mV`（单拍上限 `+200mA`），下限 `800mA`。
  - `uf_engage` 在电量 `≥70%` 时不接管，顺应原厂末段收流；`uf_tick` 在端电压 `≥ ufcs_mv + 120mV` 时直接压票至 `1500mA`，逼近 `ovp_mv - 35mV` 时主动撤票并进入 60 秒冷却（不写 `ovp.hold` 锁死至拔线）。
  - 继续保留 `ufcs_t` 有界安全熔断（`36–55℃`，默认 `42℃`）与对原厂私有协议阶梯的兼容性。
- **只读诊断日志同步（源自 `3.3.22-c`）**：
  - `qcmon.c` `cool_tick` 与共享脚本 `sd_cool_tick` 同步 `odd` 节点日志文案，并在 Shell 侧补齐 `thermal` 归因实时电池温度读取。
- **测试覆盖**：更新 `tests/cool-unit.sh`、`tests/ufcs-unit.sh` 与 `tests/c-test.sh`（新增 `[35]` C 侧回归用例），经 ARM64 交叉编译与完整 CI 验证。

## 发布产物

- `QuickCharge-v3.1.31-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
