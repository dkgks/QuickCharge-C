# Quick Charge v3.1.30-c (Native C)

同步上游 `XiaohaoQvQ/QuickCharge` `v3.2.42` 共享配置改写修复（`thermallevel_to_fps.xml` 动态最高帧率），并修复启动环境日志 `mounts=` 在真机上的统计偏差（`versionCode: 3013000`）。

## 主要变更

- **温度-帧率表改写按设备原厂最高档自适应（源自 `v3.2.42`）**：
  - 共享脚本 `sd_xf_fps` 改为扫描文件内已有的最大 `fps`（支持小数比较，如 `90.5`）并统一替换，解决 120Hz 机型硬写 `144` 越界回落 90Hz 或 165Hz 机型被反压的问题；无 `fps` 属性时原样复制。
- **环境日志 `mounts=` 挂载条数统计修复**：
  - `sd_dump_env` 在解析 `/proc/self/mountinfo` 时兼容去除 `/data` 前缀后的 `/adb/...` 路径，避免覆盖层实际已生效却打印 `mounts=0`。
- **测试覆盖**：共享单元测试 `tests/cool-unit.sh` 新增第 `[20]` 组验证并接入 ARM64 CI 流水线。

## 发布产物

- `QuickCharge-v3.1.30-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
