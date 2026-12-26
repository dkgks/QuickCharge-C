# Quick Charge v4.0.5-c (Native C)

同步合入上游 `v3.3.73`–`v3.3.76` 的稳健性改进到原生 `qcmon` 守护与 WebUI：为系统命令增加 8 秒超时与非零退出码校验，并加固 WebUI 心跳停滞检测、读数防覆盖、同功能 FIFO 排队与滑块代次保护，继续保持 ColorOS 17 光场液态玻璃界面与全部安全底线（`versionCode: 4000500`）。

## 主要变更

- **原生 `qcmon` 与辅助脚本外部命令超时保护**：
  - `src/qcmon.c` 新增 `tmo_bin()` 与 `cmd_run_tmo()`，`cmd_capture()` 及刷新率写入调用统一加上 8 秒超时，并在 `pclose()` 返回非零（含超时 `124`）时清空输出并返回失败，确保 `hz_lowpower()` 异常时安全保守回退；
  - Shell 侧 `lib/qc.sh` 同步新增 `sd_tmo()` 包装所有 `cmd display` / `dumpsys display` / `settings` 调用。
- **WebUI 心跳停滞检测、读数防覆盖与队列加固**：
  - 新增按 `tick` 计算的心跳检测 `hbState()`，心跳过期时明确提示「心跳停滞」，异常状态显示「状态未知」；
  - `load()` 与 `samplePower()` 严格校验退出码与有效字段，瞬时失败不覆盖旧状态、不清空历史曲线；
  - 同功能设置操作改为 FIFO 顺序队列（`_laneQueue` / `cmdLane`），滑块增加 `reqSeq` / `doneSeq` 代次保护避免旧请求解除新请求锁定。
- **测试覆盖**：`tests/cool-unit.sh` 新增 `[26]` 组回归断言，经 ARM64 交叉编译与完整 CI 验证。

## 发布产物

- `QuickCharge-v4.0.5-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
