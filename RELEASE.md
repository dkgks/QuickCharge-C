# Quick Charge v4.0.3-c (Native C)

修复新版 WebUI 深色模式下水平直线（温度/功率恒定时）不可见的问题，并优化 5V 涓流及普通充电阶段的快充协议显示准确性（`versionCode: 4000300`）。

## 主要变更

- **修复深色模式电池温度曲线消失问题**：
  - 将实时曲线的 SVG 发光滤镜（`qcGlowE` / `qcGlowA`）与渐变（`qcPwrStroke` / `qcPwrArea`）从默认的 `objectBoundingBox` 改为显式 `userSpaceOnUse` 坐标系，彻底消除电池温度或充电功率保持恒定（水平零高度包围盒）时整条折线在深色模式下消失、只剩右侧圆点的问题。
- **修复快充协议偶发显示错误**：
  - 优先采用实时采样 `power` 返回的 `proto_why` 依据，避免沿用旧轮询缓存导致显示偏差；
  - 当系统仅依据静态 `charge_technology` 兜底（如 `tech=14/15/16`）且实测处于 5V 低压小功率阶段（输入 `<6V`、功率 `<12W`）时，高电量（`≥95%`）显示「涓流充电」、其余显示「普通充电」，不再误报为 `SuperVOOC 超级快充`。

## 发布产物

- `QuickCharge-v4.0.3-c.zip`：内置 ARM64 `bin/qcmon` 的完整可刷入模块包
- `update.json`：模块在线更新元数据
- `RELEASE.md`：本版本更新说明
