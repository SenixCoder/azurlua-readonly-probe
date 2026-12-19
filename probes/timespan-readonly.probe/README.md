# timespan-readonly.probe v0.2.0

只读实验探针：测 R / 入场星携技等动作的 **real-time** 段、`freezeDriverActive`、
`canUpdateMove`、`m_nonFixedUpdateFrameCount`，并在 `CLK CD` 中采样运行时
`Skill.coolDown` 的当前剩余 CD（秒）。

> v0.2.0 是审查修复版。**仍未实机冒烟**；首次运行请先确认 `TIMEAPI hasU=true`。

安装：把本目录复制为 `AzurLua_SafeRadar/mods/readonly.timespanprobe/`，在
`enabled.ini` 的 `[mods]` 加入 `readonly.timespanprobe=1`。一次只开这一个探针。

## 修复点

- **真实时间**：`u` 是 `UnityEngine.Time.unscaledTime` 相对 world 开始的秒数；
  调度（20Hz/10Hz/心跳）优先用 `u`，时停中仍继续采样。
  `wall` 仍保留 `on_tick(dt)` 的累计，做对照/回退；parser 优先用 `u`。
  - 如果 `TIMEAPI` 显示 `hasU=false`，说明 `get_unscaledTime` 不可用：此时只有
    `wall`，而 `wall` 是否受 timeScale 影响未确认，**不要下时停期间的结论**。
  - `R` 时停中 `HB` 仍应继续；若 `HB` 停住，先检查 `u`/`TIMEAPI`。
- **CD 读取失败不再当 0**：`CLK CD ... list=... missing=...`。
  `missing` 中的技能解析器跳过；同时写 `CLK ERR cdread:...`。
  `CoolDown` 的真实字段是 `m_coolDown`；保留 `get_coolDown()` getter fallback。
- **CD 判定过滤**：parser 默认只查 `kind=R`；排除 R 自己；要求 `before>0.05`；
  跳过 R 期间新开始/增大的 CD、缺失读数和无下降项；用边界前后采样
  做线性插值，避免 10Hz CD 采样与 20Hz SUB 边界错位。
- **`nonBlockedS`**：新增 `blockedWallS`（freeze 或 move=false）和
  `nonBlockedS = wall - blocked`；保留 `nonFreezeS`。
  `guess` 会比较 `wallS` / `nonFreezeS` / `nonBlockedS` 三者。
- **active 判定**：`freeze=true` 或 (`move=false and N>0`)；避免 idle 的
  `move=false, N=0` 行打开假 span。

## 测试流程

1. 进训练场，让一个**非目标技能**（如 E）有可见的非零冷却。
2. 释放 R，等演出结束并再等 2 秒；切人触发入场星携技也照此做。
3. 停止记录，运行：

```powershell
node ../../tools/parse_timespan_probe.js path/to/azlua-xxxx.log --json report.json
# 默认只给 R 的 cdChecks；要星携技用 --kind star-carry；全部用 --kind all
```

## 输出

- `CLK SUB`：20Hz 左右的当前 active sub 状态；`u` 为真实时间，`wall` 为 dt 累计。
- `CLK CD`：约 10Hz，`list=skillId:seconds,...`（仅 >0），`missing=...`（读失败）。
- `CLK HB`：1s 心跳；`CLK TIMEAPI`：`hasU`、time/unscaledTime/timeScale。
- parser `spans`：`wallS`、`freezeWallS`、`blockedWallS`、`nonFreezeS`、`nonBlockedS`、
  `startWallRaw`/`endWallRaw`、`timeSource`、`nFirst/nLast/nMax`。
- parser `cdChecks`：仅 R（默认）+ 非自身 CD + `before>0.05` + 非新增；
  `cdBefore/cdAfter/cdDropS`、`cdSamples`、`guess`。

## 限制

- 20Hz/10Hz 是轮询目标，不是逐帧真值；短 freeze 可能漏采。
- `freezeWallS` 是 `m_freezeDriverActive` 观测值，不等于 CullEntityTimeScale
  的官方时停帧；`blockedWallS` 包含 `move=false`。
- `guess` 是启发式，只能初筛；请同时看 `cdSamples` 与原始 evidence。
- 若 `hasU=false`，`wall` 可能受 timeScale 影响，不能作为真实时间。
- 日志含 GUID/时间戳；公开前请自行脱敏。
