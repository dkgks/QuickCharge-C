# Quick Charge v4.0.1-c (Native C)

优化新版 WebUI「电池电压」遥测显示：双电芯机型分别显示两块电芯电压，并修复未充电时 USB 口待机底噪误显示为输入电压的问题（`versionCode: 4000100`）。

## 主要变更

- **双电芯电压分开显示**：
  - `sd_power_json()` 新增 `v1`、`v2` 两节电芯电压输出（低电流放电下亦可读取 `bcc_parms` 中的两节电芯数值），WebUI 在双电芯设备「电池电压」栏直接显示 `4.22 / 4.21V` 格式的两块电芯电压。
- **输入充电电压仅在充电时显示**：
  - `sd_power_json()` 与 WebUI 仅在 `Charging` / `Full` 充电态且输入 ≥ `3.5V` 时上报并展示 `vusb` 充电电压，彻底消除未插电时 `usb/voltage_now` 待机底噪（`3000µV`）被误显示为 `3.00V` 的问题；未充电时副行仅显示放电/待机电流。
- **测试覆盖**：`tests/cool-unit.sh` 新增 `[24]` 组回归断言，经 ARM64 交叉编译与完整 CI 验证。

## 发布产物

- `QuickCharge-v4.0.1-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
