# Changelog

## timespan-readonly.probe v0.3.0 — R-self / star-carry / buff / energy (2026-12-20)

- Added `selfCdChecks` in parser: R's own CD (may start during action; before=0 never filtered as "new CD").
- `--kind star-carry|all` for Q/entry star-carry CD checks (existing CLK SUB spans).
- Added `CLK ELEM`: existElements + injectedElements at 0.5s; raw `endTime/duration/totalTime/beginLocalTime/layers/skillId/isLasting/forever/elementType`.
- Added `CLK EN`: AliveProperty sp/maxSp/luaSp/luaMaxSp at 0.5s for natural SP recharge.
- Added `tools/parse_clock_state.js` for EN/ELEM summary; `tools/parse_timespan_probe.js` keeps selfCdChecks + CD checks.
- Installed locally only; no GitHub commit yet.

## timespan-readonly.probe v0.2.3 — dual CD getter (2026-12-20)

- Real run (pid 34960, azlua-18728) showed `get_coolDown()` stays at total 24.000 for E; UI code uses `get_coolTime()` for displayed remaining CD.
- Log BOTH: `list=` = `get_coolTime()` (primary remaining), `raw=` = `get_coolDown()` (comparison); all skills, 10Hz, zeros included, missing explicit.
- Parser `--cd-source raw` can reparse the same log with `raw` if `list` does not decrease; no rerun needed.
- No GitHub commit yet (waiting for user prompt).

## timespan-readonly.probe v0.2.2 — redundant CD capture (2026-12-20)

- `CLK CD` now logs **every** 10Hz sample for **all** skills (zeros included, no change-dedupe). `missing` remains only for read failures; `id:0.000` means a successful read of finished CD.
- `get_coolDown()` getter stays first; `m_coolDown` only fallback.
- Parser adds `expired`: if the checked CD hits zero before the R span ends (e.g. E=10s under R 12.9s), it is flagged and not used as clock evidence. Use a longer-CD target (e.g. 107002 E=24s) for R tests.
- No GitHub commit yet (waiting for user's explicit prompt).

## timespan-readonly.probe v0.2.1 — real-run fixes (2026-12-20)

- Real run (pid 37988, azlua-25272) with hasU=true exposed two issues:
  - `CoolDown.m_coolDown` backing field stayed at initial 10.000 (no CD updates); read `get_coolDown()` getter first (same getter configprobe's cdNow used), field only fallback.
  - Parser closed open spans when an inactive row for a DIFFERENT skill sharing skillIdx was logged; now only same-skill inactive rows close a span. Real log now yields proper spans (E ~1.856s, R ~12.94s, etc).
- Version 0.2.1; still need one clean rerun for CD checks after getter fix.

## v0.4.0 — timespan / CD probe (2026-12-20, experimental, not smoke-tested)

- Added `probes/timespan-readonly.probe/` (v0.1.0): high-rate read-only logger for
  `CLK SUB` (active SubSkillPlayer's `freeze` / `move` / `n` / durations by wall time),
  `CLK CD` (runtime `Skill.coolDown.coolDown`), heartbeat, and `UnityEngine.Time.unscaledTime`
  when available.
- Added `tools/parse_timespan_probe.js`: action-span extraction plus heuristics for
  whether another skill's CD drops by wall time or by non-freeze time during R / entry Q.
- Original root `main.lua`, `probes/timing-readonly.probe/`, configprobe, and original
  Python parser left unchanged. The new probe needs an in-game smoke test.

## v0.3.0 — timing/config archive (2026-12-18)

- Added `characters.json` + README heroId↔name table, including new **104001 源千代**.
- Added `probes/timing-readonly.probe/` (v13 timing-only: RT/RT-CUR/freeze/canMove/N) — used for effective action durations.
- Added `probes/config-readonly.configprobe/` (v0.3.0 experimental config enumeration: CFG2/ANIM/BULLET/ELEM; not timing).
- No logs included; original game dir probe removed and enabled.ini restored.

## 0.2.0 — open-source cleanup (2026-12-17)

Structural refactor for reuse / future hero mechanics. **Needs one in-game smoke test before replacing the validated v13 install.**

- Renamed project to **AzurLua Readonly Probe**; documented in README.
- Added `OPTIONS` block (poll interval, config dump, clip logging, error cap).
- **New `CFG` static dump** from `SkillConfigManager.m_skillControlConfigDic`: unit/skill/fps/players per-player `frameCountDict`.
- Runtime `RT` now includes `map=idx|id` to distinguish the two `SubSkillPlayer` maps and avoid dedupe collisions.
- `RT-CUR` includes `cur=` and `map=cur` (v13 did not).
- Per-world reset: clear dedupe state / re-dump config on a new `world_ready`; `RT-INFO` resets per-hero dedupe.
- Bounded `RT-ERR` diagnostics (`OPTIONS.maxErrors`, no duplicate keys).
- Cleaned lifecycle / API fallback code; removed v11 debug strings.
- Added offline parser `tools/parse_probe_log.py` (supports v13 and v0.2.0; RT/RT-CUR/CFG).
- Added README, LICENSE (MIT), legacy v13 archive.
- No hardcoded hero IDs / skill IDs; new characters and derived skill ids are discovered dynamically.

### Known limitations in 0.2.0

- `CFG` static dump and new `map=` field have not yet been verified in-game by the author; v13 was validated.
- `CFG` can be large (hundreds of skills); set `OPTIONS.dumpConfig=false` if only runtime is needed.
- No stateName (`m_ClipNames` is empty in current game build), no hit counts, 0.75 s polling.

## v13 — runtime-first probe (2026-12-16)

- Working production probe used for the 22-character runtime dataset.
- `RT` logs all sub-player snapshots with `sub`, `cur`, `cnt`, frame fields; `RT-CUR` logs active subplayer.
- Known issue: old `firstBoth` scripts picked arbitrary sub rows; use `sub == cur`.
- Archived at `legacy/readonly.probe-v13.lua`.
## timespan-readonly.probe v0.2.0 — review fixes (2026-12-20)

- Real-time scheduling uses `u=Time.unscaledTime` relative to world; `wall` is dt-accumulated comparison/fallback. Parser uses `u` when present.
- CD read failures are explicit (`missing=` + `CLK ERR cdread:`), not silently 0.
- Parser defaults to `--kind R`; excludes R self, requires `before>0.05`, skips new/increasing CD and missing reads; interpolates CD at span boundaries.
- Added `blockedWallS` / `nonBlockedS`; `active` requires N>0 for `move=false` (idle guard).
- `CoolDown.m_coolDown` (getter `get_coolDown`) documented; README/test instructions updated. Not smoke-tested yet.

### Mod ID fix (2026-12-20)

- `readonly.timespanprobe` (22 chars) was rejected by AzurLua registry (`Expected api=azlua1 and a valid mod ID`); renamed mod ID + directory to **`readonly.timespan`** (17 chars), matching the accepted 19-char `readonly.configprobe` pattern.
- enabled.ini: `readonly.timespan=1`.
