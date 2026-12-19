# AzurLua Readonly Probe

一个**只读**的 AzurLua / AzurLua_SafeRadar 技能探针：把游戏的技能静态帧表（`ConfigSkillControlConfig`）和运行时子技能状态（`SkillPlayer` / `SubSkillPlayer`）写到日志，方便离线分析角色动作、特殊机制和有效/可操作时长。

- **不写游戏对象**
- **不调用战斗操作**
- **不读写游戏文件**
- 只通过 AzurLua 已暴露的 `ctx.game` 读取对象
- **没有硬编码角色 ID / 技能 ID**：新角色、新派生技能、新 `cur/sub` 状态会随日志自然出现

> 本项目是社区研究工具，与游戏官方无关。日志里可能包含角色 GUID、时间戳等本地数据；公开发布分析结果前请自行脱敏。不要分发游戏资源文件。

## 仓库结构

```text
azurlua-readonly-probe/
├─ main.lua                  # AzurLua 探针本体
├─ mod.ini                   # AzurLua mod 清单
├─ README.md
├─ LICENSE                   # MIT
├─ CHANGELOG.md
├─ tools/
│  └─ parse_probe_log.py     # 通用日志归一化：RT/RT-CUR/CFG -> CSV
└─ legacy/
   └─ readonly.probe-v13.lua # 原始 v13（已在游戏内验证过的版本）
```

## 安装（AzurLua_SafeRadar / AzurLua）

1. 把本文件夹复制到 mod 目录，**目录名用 `readonly.probe`**（或任意名称，保持 `mod.ini` 与 `enabled.ini` 的 key 一致）：

   ```text
   AzurLua_SafeRadar/mods/readonly.probe/
     mod.ini
     main.lua
   ```

2. 在 `AzurLua_SafeRadar/enabled.ini` 的 `[mods]` 段加入：

   ```ini
   readonly.probe=1
   ```

3. 重启游戏，进入训练场/战斗。日志通常在：

   ```text
   AzurLua_SafeRadar/logs/azlua-<pid>.log
   ```

4. 用日志里的 `PROBE ` 前缀查找输出。建议每次测试前记录日志大小/时间，只取新增段。

> v0.2.0 是 v13 的结构化重构（新增 CFG 静态表、`map=` 标记、会话重置、错误上限）；**上线前请先用一局训练场验证输出**。已跑通过的 v13 保存在 `legacy/`。

## 输出格式

每个 `PROBE` 行都是 `key=value` 的自描述文本，离线脚本只需按前缀解析。

### 1) 静态技能表：`CFG`

`SkillConfigManager.m_skillControlConfigDic` 中的每个 `ConfigSkillControlConfig` 一行：

```text
PROBE CFG unit=101010 skill=10101010 fps=60 players=3 p0=10101010|0:215,1:10 p1=10101010|0:125,1:84 p2=10101010|0:49,1:24
```

- `unit`: `get_unitId()`（通常为英雄/单位 ID）
- `skill`: `ConfigSkillControlData.get_skillId()`
- `fps`: `get_framePerSecond()`
- `players`: `get_skillPlayers()` 数量
- `pN`: 第 N 个 player 的 `skillId|key:frameCount,key:frameCount...`（来自 `frameCountDict`）

`CFG-INFO count=<n> emitted=<n>` 在表末尾输出一次。同一局内 `count` 不变时不会重复打印；切换地图/重进战斗会重置并重新打印。若不需要静态表，把 `main.lua` 的 `OPTIONS.dumpConfig` 设为 `false`。

> `CFG` 是**完整技能时间线**（配置帧数/fps），**不是**游戏内有效/可操作时长。有效时长必须看 `RT` 中的 `m_nonFixedUpdateFrameCount`。

### 2) 运行时子技能快照：`RT`

```text
PROBE RT hero=<hero-guid> heroId=101010 skillIdx=2 skillId=10101010 sub=2 cur=2 cnt=3 map=idx m_animatedDuration=... m_lineDuration=... m_fsmDuration=... m_animaSpeed=1.0 m_freezeDriverActive=true m_nonFixedUpdateFrameCount=63 m_canUpdateMove=false
```

字段：

| 字段 | 含义 |
|---|---|
| `hero` | 英雄实体 GUID（每次战斗/换队可能变化） |
| `heroId` | 英雄配置 ID（如 101010） |
| `skillIdx` | `SkillPlayer` 在技能列表中的下标 |
| `skillId` | 技能配置 ID（如 10101010） |
| `sub` | 子 player 的 key（`m_Index2SubSkillPlayerMap` / `m_ID2SubSkillPlayerMap` 的 key；兜底为 `CURRENT`） |
| `cur` | `SkillPlayer.m_currentSubSkillIndex` |
| `cnt` | `m_subSkillCount` |
| `map` | `idx` = index-map；`id` = ID-map；`cur` = active 兜底 |
| `m_freezeDriverActive` | 动作冻结/阻塞标记 |
| `m_nonFixedUpdateFrameCount` | **动作帧进度**（60 fps 时 ÷60 = 秒） |
| `m_canUpdateMove` | 当前是否可移动/可操作 |
| `m_animatedDuration` / `m_lineDuration` / `m_fsmDuration` / `m_animaSpeed` | 原生时长/速度字段；这些不是动作总时长，保留供研究 |

**关键：`sub == cur` 才是当前活跃子行。** 同一个 `SkillPlayer` 的所有 sub 行都会打印；非当前行是陈旧快照，不能直接当动作时间轴。很多历史误值就是取了非当前 sub 行。

### 3) 当前子技能：`RT-CUR`

```text
PROBE RT-CUR hero=... heroId=101010 skillIdx=2 skillId=10101010 sub=2 cur=2 map=cur m_animatedDuration=... m_freezeDriverActive=true m_nonFixedUpdateFrameCount=63 m_canUpdateMove=false
```

这是 `m_currentSubSkillPlayer` 的直接快照，用于核对 `RT` 中哪一行是当前活跃行（尤其是同一 key 同时出现在 `idx` 和 `id` map 时）。

### 4) 其他

```text
PROBE WORLD ready epoch=1
PROBE WATCH count=718
PROBE RT-INFO hero=... heroId=101010 src=formation#0 skills=30
PROBE RTCLIP hero=... skillId=10101001 clips=
PROBE CFG-INFO count=718 emitted=718
PROBE RT-ERR <key> <message>
PROBE start-v0.2.0
PROBE stop-v0.2.0
```

- `RT-INFO`：每个英雄/来源首次发现及技能列表数量变化时打印。英雄 GUID 在换队后可能变化。
- `RTCLIP`：`m_ClipNames` / `clipNames`，目前游戏内通常为空；为空不代表没有动作，只能说明 stateName 不可用。
- `RT-ERR`：关键 API 路径失败时的去重诊断；每个 key 只打印一次（上限 `OPTIONS.maxErrors`）。
- 主读取路径：`PlayerManager -> myPlayerData -> formationHeroes -> GetHeroEntity`；旧版 `HeroManager` 与 `BattleManager` 只在主路径失败时兜底。
- `OPTIONS.emitDiagnostics` 保留作未来诊断扩展开关；当前版本不额外输出 `RT-DIAG`。

## 怎么读有效/可操作时长（推荐口径）

对于 `RT` 行，按 `(hero, skillId, skillIdx, map, sub)` 排序后：

1. 只保留 **`sub == cur`** 的行（或 `RT-CUR` 对应的行）；
2. 找 **`m_freezeDriverActive=true`**（或 `m_canUpdateMove=false` 且 N>0）的阻塞段；
3. 阻塞结束后的**首个** `m_canUpdateMove=true & m_freezeDriverActive=false` 行；
4. 该行 `m_nonFixedUpdateFrameCount / 60` 即该段候选有效秒；
5. 同一 skill 多次释放会出现多个阻塞段，需要按动作窗口拆开；
6. `maxN`、`firstBoth`（任意 sub 行）都不能单独当有效时长；
7. 切换队伍后无 freeze 的固定值多为初始残留，应丢弃。

局限：

- 0.75 s 轮询 + 秒级时间戳：短 freeze 可能漏采；同一秒可能有多条记录。
- 没有**命中次数**、伤害、冷却或 stateName；`m_ClipNames` 目前为空。
- `cur` 不是动作名；`cur` 的变化只能结合技能描述 + 按键序列 + 时间推断。
- 同一 skillId 可能对应多个 `skillIdx`，或多个 `cur/sub` 形态（例如重击第二型/第三型、强化重击、派生重击）；请保留 `skillIdx/cur/sub/map`，不要只按 skillId 聚合。
- 多相位/蓄力技能的“整段时长”需要把起手 + 后续段相加，这属于分析层推断，不是探针直接给出的官方值。

## 新角色/新机制复用流程

1. 进入训练场/战斗，把新角色放入当前队伍；探针会自动发现 `formationHeroes`。
2. 先看 `RT-INFO` 是否出现新 `heroId` / 技能列表。
3. 触发普攻、重击、星鸣技、星决技，以及结缘、蓄力、派生、追击、强化状态等；每次动作间隔 2–3 秒。
4. 日志中会出现：
   - 新的 `skillId`（额外配置/派生技能）；
   - 同一 `skillId` 的新 `cur`（第二型/第三型/强化状态）；
   - 新的 `sub` 行（注意只取 `sub == cur`）。
5. 用 `tools/parse_probe_log.py` 归一化后，按 `heroId + skillId + cur + 时间窗` 分析。

不需要改探针代码；**只改 `OPTIONS` 或新增离线分析脚本即可**。

## 离线解析

```bash
python tools/parse_probe_log.py path/to/azlua-12345.log --out probe
```

输出：

- `probe.rt.csv`：所有 `RT` 记录（保留全部字段，含 `map`、`cur`、`freeze`、`N`）
- `probe.cfg.csv`：所有 `CFG` 静态表（按 player/frameCount 平铺）
- `probe.summary.json`：日志计数、英雄/技能覆盖、首个/末个时间戳、CFG 统计

也支持旧 v13 日志（没有 `map=` 的 `RT` 行默认 `map=""`）；`RT-CUR` 的 `sub` 与 `cur` 也会被解析。

Python 3.8+，无第三方依赖。

## 新：时停 / 播片 / CD 时间探测（timespan-readonly.probe，**v0.3.0 状态采集版：R自身CD/星携/Buff/能量**）

原探针的 0.75s 轮询与 `RT` 行只能给出有效帧，不能回答“R 播片多久、时停多久、时停期间其他技能 CD 是否在走”。新增一个与旧探针并存的只读高采样探针：

> **v0.2.0 修复（2026-12-20）**：调度改用 `u=UnityEngine.Time.unscaledTime`（相对 world），`wall` 仅作 dt 对照/回退；CD 读取失败写 `missing`/`CLK ERR` 不再当 0；`cdChecks` 默认只查 R、排除 R 自身、要求 `before>0.05`、跳过新 CD/缺失；新增 `blockedWallS`/`nonBlockedS`；`active` 不再用 `move=false,N=0` 打开假 span。审查见 `sim/analysis/TIMESPAN-PROBE-REVIEW.md`。仍未实机冒烟。

```text
probes/timespan-readonly.probe/main.lua
tools/parse_timespan_probe.js
```

### 安装与操作

1. 把 `probes/timespan-readonly.probe/` 复制到 `AzurLua_SafeRadar/mods/readonly.timespan/`，在 `enabled.ini` 的 `[mods]` 加入 `readonly.timespan=1`（与旧 `readonly.probe` 的 mod id 不同，可并存；为了日志清晰，建议一次只启用一个）。
2. 进训练场/战斗，先用一个还有冷却的技能（例如 E），等日志出现 `PROBE CLK WORLD ready` 和 `HB`。
3. 重击/技能保持出一个非零冷却后，**原地释放 R，等完整演出结束再继续**；然后让另一个英雄处于冷却中再切人，测入场星携；要测离场星携则在他人冷却中切出。
4. 解析：

```powershell
node tools/parse_timespan_probe.js path/to/azlua-xxxx.log --json clock-report.json
```

### 新探针日志

- `PROBE CLK SUB epoch=.. wall=.. u=.. hero=.. heroId=.. slot=.. skillIdx=.. skillId=.. cur=.. cnt=.. active=1 freeze=true move=false n=.. anim=.. line=.. fsm=.. speed=..`
  - `wall` 是探针 `on_tick(ctx, dt)` 的 dt 累计（秒）；`u` 是能读到时 `UnityEngine.Time.unscaledTime`；两者都保留便于交叉核对。
  - `skillId` 来自 `SkillPlayer.m_skillControlData.skillId`；`freeze`/`move`/`n` 分别是 `m_freezeDriverActive` / `m_canUpdateMove` / `m_nonFixedUpdateFrameCount`。
  - 只在活跃状态变化时写；`active=1` 开始（`freeze=true` 或 `move=false`）、`active=0` 结束（两者都回到 idle）；不用残留的 `N>0` 单独判活跃；同 skillIdx 的 skillId 变化也会切段。
- `PROBE CLK CD epoch=.. wall=.. hero=.. heroId=.. list=10101012:5.000,10101013:2.000`
  - 来自运行时 `Skill.coolDown.coolDown`（`cdNow`，秒；configprobe 已证明可读），只列出 >0.001 的技能；列表无某技能 = 当前 0（读不出时不会写，查看 `CLK ERR`）。
- `PROBE CLK HB`/`TIMEAPI`/`WORLD`/`START`/`STOP` 是心跳与诊断。
- 采样约 20Hz（`OPTIONS.pollInterval=0.05`），CD 约 10Hz；受 AzurLua 100ms 回调预算限制，若卡顿会丢样本，不用把它当逐帧真值。
- 只读：只调用 `g.get`/`g.invoke` 的 getter 和枚举器、`g.find`，没有 `g.set`，不调用技能/输入/存档，不读写游戏资源文件。**尚未实机冒烟；先把日志发回再判断字段可用性。**

### 怎么判读

- 解析器输出 `spans`：每个候选动作的 `startWall` → `endWall`（`wallS`）、观察到的 `freezeWallS`、`blockedWallS`、`nFirst/nLast/nMax`；`kind` 按 SkillControl 末两位粗分：`*13` → R，`*21/*22` → 星携技（入场/离场需对照技能/技能 ID）。
- `cdChecks` 对每个 R / 星携技 span 比较同一英雄的 `cdBefore` / `cdAfter` / `cdDrop` 与 `wallS` / `nonFreezeS`：若 drop≈wall 则提示“CD 走的是 real-time”，若 drop≈nonFreeze 则提示“CD 冻结/按游戏有效时间”，两者都不近或没有非零 CD 时为 `unclear`。这是启发式提示，不是自动定论。
- 任何 CD 若在 span 开始前已为 0，不会产生检查；做 R 测试前请先让 E 等技能进入冷却并确认 `CLK CD` 已记录。
- 时停帧数的工作台口径只用于核对：Workbench `timestop_frames`（入场 Q 9–65f，部分 R 75–189f）不是本探针的 `freezeWallS` 真值；用两者交叉验证采样误差和 `freeze` 标志是否覆盖整个时停。

## 配置

编辑 `main.lua` 顶部 `OPTIONS`：

```lua
local OPTIONS = {
  pollInterval = 0.75,
  dumpConfig = true,
  emitClips = true,
  emitDiagnostics = true,
  maxErrors = 64,
}
```

- 抓短动作/更细帧：把 `pollInterval` 降到 0.5 或 0.25（日志量增加）。
- 只抓运行时：`dumpConfig=false`。
- 以后 API 变化时 `emitDiagnostics=true` 会给出第一次错误线索。

## 安全与边界

- 探针是**只读**的：只调用 `g.get` / `g.invoke` 的 getter 与枚举器，不调用任何 setter、技能释放、输入模拟或存档修改。
- 不读取/写入游戏资源文件，不注入内存补丁。
- 仅用于本地测试/研究；请在训练场或自己的账号环境使用，遵守游戏条款。
- 探针本身不包含任何游戏静态资源；`CFG` 是从已加载游戏配置读出的数值元数据。

## 隐私 / 脱敏说明

本仓库（以及 `azurlua-readonly-probe-v0.2.0.zip`）只包含**探针代码、文档、解析器和示例占位符**：

- **不包含**任何实际 `azlua-*.log` 日志；
- **不包含**账号名、用户名、邮箱、存档、截图或本地绝对路径；
- README 中的 `hero=<hero-guid>` 是占位符；`heroId=101010` 等是公开的游戏配置 ID，不是个人标识；
- 日志是玩家本地运行时生成的：其中会有英雄实体 GUID、时间戳、进程号等会话数据。**请勿把原始日志直接提交到仓库或公开附件**；需要分享数据时先删掉 GUID/时间戳/进程号。

如果发现仓库里仍有真实 GUID 或本地路径，请直接提 issue / PR。

## 许可

MIT，见 [LICENSE](LICENSE)。如果你希望使用其他开源许可，可在发布前自行替换。

---

## 角色 ID ↔ 名称（2026-12-18）

完整机器可读映射：[`characters.json`](characters.json)。新角色 **104001 源千代** 已加入。

| heroId | 角色名 |
|---|---|
| 101003 | 寒悠悠 |
| 101007 | 芃芃 |
| 101008 | 佩佩 |
| 101010 | 涂山小玉 |
| 101014 | 兰香子 |
| 102001 | 莉莉 |
| 103002 | 红宝石（小红帽） |
| **104001** | **源千代** |
| 107001 | 西芙莉雅 |
| 107002 | 米砂 |
| 107003 | 阿比 |
| 108001 | 忒拉拉 |
| 108002 | 璐璐卡 |
| 108003 | 米蒂 |
| 108005 | 卡塔露 |
| 109001 | 末音 |
| 109002 | 夏儿 |
| 111001 | 法兰塔 |
| 112001 | 姬瑟贝露 |
| 112002 | 艾妮丝 |
| 199001 | 星临者（女） |
| 199002 | 星临者（男） |
| 199003 | 诺诺 |
| 199008 | 枫糖 |

## 最新探针归档（2026-12-18）

`probes/` 下是本次实际使用的探针版本：

| 目录 | 用途 | 说明 |
|---|---|---|
| [`probes/timing-readonly.probe/`](probes/timing-readonly.probe/) | **有效/可操作时长** | v13 timing-only：`RT` / `RT-CUR` / freeze / canMove / N；用于动作时序；不采 CFG/active buff |
| [`probes/config-readonly.configprobe/`](probes/config-readonly.configprobe/) | 技能配置枚举 | v0.3.0 实验版：CFG2/ANIM/BULLET/ELEM；**不提供有效时长**；仅诊断/配置对照 |

> 当前游戏目录已移除探针、`enabled.ini` 已恢复为仅 `kibo.hudrange=1`。  
> 根目录 `main.lua` 是 v0.2.0 通用只读探针（CFG+RT）；`legacy/readonly.probe-v13.lua` 是 timing v13 的历史归档。  
> `characters.json` 用于日志/报告里的 heroId→中文名映射；探针本身仍不硬编码角色 ID。
