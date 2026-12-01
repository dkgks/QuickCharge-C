# Quick Charge v3.1.23-c (Native C)

完整同步上游 `XiaohaoQvQ/QuickCharge` `v3.2.8` / `v3.2.9` 关键改进及 `v3.1.23` UFCS/PPS 自动提流稳定性加固，原生 C 守护进程 `qcmon` 与 Shell 版保持 1:1 语义对齐，保留方案 A（默认开启 `ufcs_auto=1` + WebUI 一键开关）与全套 Fork 特性（`versionCode: 3012300`）。

## 主要变更

- **原生 `qcmon` UFCS / PPS 稳定性与安全加固**：
  - **安全节点定位与缓冲区对齐**：`uf_locate()` 模糊扫描仅匹配含协议名及电流关键字（`curr`/`ibat`/`icl`/`fcc`）的节点，显式排除 `disable`/`vol`/`vbus`/`exit`/`temp`；统一 `uf_read` / `uf_put` / `uf_active_bit` 路径缓冲至 `MAXPATH + 320`，消除 `-Wformat-truncation` 风险。
  - **单位锁定与三段式租约**：新增 `uf_read_pinned()`、`uf_lease_write()` 与 `uf_lease_read()`，以 `<proto> <orig> <unit>` 格式持久化租约；读到 `0` 时不降级已锁定的 `µA` 单位，释放与回滚严格按原单位恢复，并在写 `force_active=0` 前校验文件存在性。
  - **安全接管与 120s 软退避（`run/ufcs.soft`）**：移除 `1200mA` 猜测初值；接管前强制电池电压与温度可读（fail-closed）；`force_val` 不可读或超出 `[800, 12000]mA` 时进入 120s `ufcs.soft` 退避（拔线立即清除）而不置位永久 `ufcs.hold`；写入后校验 `[90%, 110%]` 回读并支持失败自动回滚；`uf_cool_ok()` / `uf_soft_ok()` 统一处理 `now < t` 时钟回绕，`uf_recover()` 启动一并清理 `hold`/`soft`/`cool`。
  - **2S 折半、3 拍防抖、恒流护航与安全 votable 识别**：2S 电压折半扩展至 `5200–10000mV`；持租期间读不到电池温度立即 fail-closed 交还；`force_active` 掉线执行 3 拍防抖；恒流区（`mv < target - 80`）在步长不变且电流被压低时执行限次（最多 3 次）护航补写；`uf_proto()` 新增安全 votable 兜底（仅采信 `val > 0` 或非自持租约下的 `force_active=1 && force_val > 0`）；`next_tick()` 持租期间收敛休眠上限至 `10s`。
- **CLI / WebUI 同步**：
  - `action.sh ufcs on` 同步清除 `ufcs.soft`，`action.sh json` 新增 `uf_hold` / `uf_soft` / `uf_cool` 字段，WebUI 精细展示节点不可写 / 冷却中 / 退避重试状态。
- **测试覆盖**：扩展 `tests/ufcs-unit.sh` 与 `tests/c-test.sh` 第 `[28]` 组原生测试（覆盖 `force_val=0` 软退避、`UFCS_DISABLE` 排除、3 拍 `force_active` 防抖、恒流护航补写、µA/2S/MMS 及 `Full` 交还），经 `aarch64-linux-gnu-gcc` + QEMU ARM64 验证。

## 发布产物

- `QuickCharge-v3.1.23-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
