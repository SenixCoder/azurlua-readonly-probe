#!/usr/bin/env python3
"""Normalize AzurLua Readonly Probe logs into CSV/JSON-friendly tables.

Supports both v13 logs and v0.2.0 logs:
  * v13 RT lines have no map= field
  * v0.2.0 RT lines include map=idx|id|cur
  * RT-CUR may or may not include cur=/map=cur

Usage:
    python tools/parse_probe_log.py azlua-12345.log --out probe

Outputs:
    probe.rt.csv       RT rows (one row per subplayer snapshot)
    probe.rt_cur.csv   RT-CUR rows (current subplayer snapshots)
    probe.cfg.csv      CFG static player/frame rows (flattened)
    probe.summary.json counts and coverage

No third-party dependencies. Python 3.8+.
"""
from __future__ import annotations

import argparse
import csv
import json
import re
from collections import Counter, defaultdict
from pathlib import Path

TS_RE = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})")
RT_RE = re.compile(
    r"^RT hero=(?P<hero>\S+) heroId=(?P<heroId>\S+) skillIdx=(?P<skillIdx>\S+) "
    r"skillId=(?P<skillId>\S+) sub=(?P<sub>\S+) cur=(?P<cur>\S+) cnt=(?P<cnt>\S+) (?P<rest>.*)$"
)
RT_CUR_RE = re.compile(
    r"^RT-CUR hero=(?P<hero>\S+) heroId=(?P<heroId>\S+) skillIdx=(?P<skillIdx>\S+) "
    r"skillId=(?P<skillId>\S+) sub=(?P<sub>\S+) (?P<rest>.*)$"
)
RT_INFO_RE = re.compile(
    r"^RT-INFO hero=(?P<hero>\S+) heroId=(?P<heroId>\S+) src=(?P<src>\S+) skills=(?P<skills>\S+)"
)
CFG_RE = re.compile(
    r"^CFG unit=(?P<unit>\S+) skill=(?P<skill>\S+) fps=(?P<fps>\S+) "
    r"players=(?P<players>\S+) ?(?P<rest>.*)$"
)
PLAYER_RE = re.compile(r"^p(\d+)=(?P<pid>[^|]*)\|(?P<frames>.*)$")
FIELD_RE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)=([^\s]+)")

RT_COLUMNS = [
    "timestamp", "hero", "heroId", "skillIdx", "skillId", "sub", "cur", "cnt",
    "map", "freeze", "move", "N", "animatedDuration", "lineDuration",
    "fsmDuration", "animaSpeed", "raw",
]
RT_CUR_COLUMNS = [
    "timestamp", "hero", "heroId", "skillIdx", "skillId", "sub", "cur", "map",
    "freeze", "move", "N", "animatedDuration", "lineDuration", "fsmDuration",
    "animaSpeed", "raw",
]
CFG_COLUMNS = [
    "timestamp", "unit", "skillId", "fps", "players", "playerIndex",
    "playerSkillId", "key", "frameCount",
]


def parse_fields(rest: str) -> dict[str, str]:
    return {m.group(1): m.group(2) for m in FIELD_RE.finditer(rest or "")}


def fields_for_csv(fields: dict[str, str]) -> dict[str, str]:
    return {
        "map": fields.get("map", ""),
        "freeze": fields.get("m_freezeDriverActive", ""),
        "move": fields.get("m_canUpdateMove", ""),
        "N": fields.get("m_nonFixedUpdateFrameCount", ""),
        "animatedDuration": fields.get("m_animatedDuration", ""),
        "lineDuration": fields.get("m_lineDuration", ""),
        "fsmDuration": fields.get("m_fsmDuration", ""),
        "animaSpeed": fields.get("m_animaSpeed", ""),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("log", help="AzurLua log file (azlua-*.log)")
    ap.add_argument("--out", default="probe", help="output prefix (default: probe)")
    args = ap.parse_args()

    log_path = Path(args.log)
    out_prefix = Path(args.out)
    out_prefix.parent.mkdir(parents=True, exist_ok=True)

    rt_path = out_prefix.with_suffix(".rt.csv")
    cur_path = out_prefix.with_suffix(".rt_cur.csv")
    cfg_path = out_prefix.with_suffix(".cfg.csv")
    summary_path = out_prefix.with_suffix(".summary.json")

    counts = Counter()
    hero_ids = set()
    skill_ids = set()
    first_ts = None
    last_ts = None
    cfg_units = set()
    cfg_skills = set()
    cfg_rows = 0
    hero_rows = defaultdict(int)

    with (
        log_path.open("r", encoding="utf-8", errors="replace") as src,
        rt_path.open("w", newline="", encoding="utf-8") as rt_f,
        cur_path.open("w", newline="", encoding="utf-8") as cur_f,
        cfg_path.open("w", newline="", encoding="utf-8") as cfg_f,
    ):
        rt_w = csv.DictWriter(rt_f, fieldnames=RT_COLUMNS, extrasaction="ignore")
        cur_w = csv.DictWriter(cur_f, fieldnames=RT_CUR_COLUMNS, extrasaction="ignore")
        cfg_w = csv.DictWriter(cfg_f, fieldnames=CFG_COLUMNS, extrasaction="ignore")
        rt_w.writeheader()
        cur_w.writeheader()
        cfg_w.writeheader()

        for line in src:
            line = line.lstrip("\ufeff")
            if "PROBE " not in line:
                continue
            ts_m = TS_RE.match(line)
            ts = ts_m.group(1) if ts_m else ""
            if ts:
                if first_ts is None:
                    first_ts = ts
                last_ts = ts
            payload = line.split("PROBE ", 1)[1].strip()

            if payload.startswith("RT "):
                m = RT_RE.match(payload)
                if not m:
                    counts["rt_unparsed"] += 1
                    continue
                f = parse_fields(m.group("rest"))
                row = {
                    "timestamp": ts,
                    "hero": m.group("hero"),
                    "heroId": m.group("heroId"),
                    "skillIdx": m.group("skillIdx"),
                    "skillId": m.group("skillId"),
                    "sub": m.group("sub"),
                    "cur": m.group("cur"),
                    "cnt": m.group("cnt"),
                    "raw": payload,
                }
                row.update(fields_for_csv(f))
                rt_w.writerow(row)
                counts["rt"] += 1
                hero_ids.add(m.group("heroId"))
                skill_ids.add(m.group("skillId"))
                hero_rows[m.group("heroId")] += 1
            elif payload.startswith("RT-CUR "):
                m = RT_CUR_RE.match(payload)
                if not m:
                    counts["rt_cur_unparsed"] += 1
                    continue
                f = parse_fields(m.group("rest"))
                row = {
                    "timestamp": ts,
                    "hero": m.group("hero"),
                    "heroId": m.group("heroId"),
                    "skillIdx": m.group("skillIdx"),
                    "skillId": m.group("skillId"),
                    "sub": m.group("sub"),
                    "cur": f.get("cur", m.group("sub")),
                    "raw": payload,
                }
                row.update(fields_for_csv(f))
                cur_w.writerow(row)
                counts["rt_cur"] += 1
            elif payload.startswith("RT-INFO "):
                m = RT_INFO_RE.match(payload)
                if m:
                    counts["rt_info"] += 1
                    hero_ids.add(m.group("heroId"))
            elif payload.startswith("CFG "):
                m = CFG_RE.match(payload)
                if not m:
                    counts["cfg_unparsed"] += 1
                    continue
                counts["cfg"] += 1
                unit = m.group("unit")
                skill = m.group("skill")
                fps = m.group("fps")
                players = m.group("players")
                cfg_units.add(unit)
                cfg_skills.add(skill)
                for token in (m.group("rest") or "").split():
                    pm = PLAYER_RE.match(token)
                    if not pm:
                        continue
                    pidx = pm.group(1)
                    pid = pm.group("pid")
                    for pair in (pm.group("frames") or "").split(","):
                        pair = pair.strip()
                        if not pair:
                            continue
                        if ":" in pair:
                            key, frame = pair.split(":", 1)
                        else:
                            key, frame = pair, ""
                        cfg_w.writerow({
                            "timestamp": ts, "unit": unit, "skillId": skill,
                            "fps": fps, "players": players, "playerIndex": pidx,
                            "playerSkillId": pid, "key": key, "frameCount": frame,
                        })
                        cfg_rows += 1
            elif payload.startswith("RTCLIP "):
                counts["rtclip"] += 1
            elif payload.startswith("WATCH "):
                counts["watch"] += 1
            elif payload.startswith("RT-ERR "):
                counts["rt_err"] += 1
            elif payload.startswith("RT-DIAG "):
                counts["rt_diag"] += 1
            elif payload.startswith("WORLD "):
                counts["world"] += 1
            elif payload.startswith("CFG-INFO "):
                counts["cfg_info"] += 1
            else:
                counts["other"] += 1

    summary = {
        "log": str(log_path),
        "counts": dict(counts),
        "first_timestamp": first_ts,
        "last_timestamp": last_ts,
        "heroes": sorted(hero_ids),
        "skills": sorted(skill_ids),
        "rt_rows_by_hero": dict(sorted(hero_rows.items())),
        "cfg_units": sorted(cfg_units),
        "cfg_skills_count": len(cfg_skills),
        "cfg_frame_rows": cfg_rows,
        "outputs": {
            "rt": str(rt_path), "rt_cur": str(cur_path),
            "cfg": str(cfg_path), "summary": str(summary_path),
        },
    }
    summary_path.write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"RT={counts['rt']} RT-CUR={counts['rt_cur']} CFG={counts['cfg']} "
          f"heroes={len(hero_ids)} cfg_frames={cfg_rows}")
    print(f"wrote {rt_path}, {cur_path}, {cfg_path}, {summary_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
