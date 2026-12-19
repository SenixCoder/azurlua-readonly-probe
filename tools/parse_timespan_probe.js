#!/usr/bin/env node
"use strict";

/*
 * Offline analyzer for the experimental timespan-readonly.probe log.
 *
 * Input: lines containing `PROBE CLK ...` written by
 *   probes/timespan-readonly.probe/main.lua
 *
 * Output:
 *   - candidate action spans per hero/skill (start->end wall, freeze wall, N)
 *   - CD before/after for candidate R / star-carry spans
 *   - JSON with the raw parsed spans/CD checks for reprocessing
 *
 * This parses the NEW probe only. It does not modify the original parser.
 */

const fs = require("fs");
const path = require("path");

function usage() {
  console.error("usage: node tools/parse_timespan_probe.js <azlua-*.log> [--json <out.json>] [--kind R|star-carry|all] [--cd-source list|raw]");
  process.exit(2);
}

const file = process.argv[2];
if (!file) usage();
let jsonOut = null;
let kindFilter = "R"; // default: user asks about R; Q/star-carry is opt-in.
let cdSource = "list"; // list=coolTime (display remaining); raw=coolDown (total/backing comparison)
for (let i = 3; i < process.argv.length; i++) {
  if (process.argv[i] === "--json") jsonOut = process.argv[++i];
  else if (process.argv[i] === "--kind") kindFilter = process.argv[++i] || "R";
  else if (process.argv[i] === "--cd-source") cdSource = process.argv[++i] || "list";
}
if (!["R", "star-carry", "all"].includes(kindFilter)) {
  console.error("--kind must be R, star-carry or all");
  process.exit(2);
}
if (!["list", "raw"].includes(cdSource)) {
  console.error("--cd-source must be list or raw");
  process.exit(2);
}

const text = fs.readFileSync(file, "utf8");
const lines = text.split(/\r?\n/);
const subEvents = [];
const cdEvents = [];
let unmatched = 0;
let firstWall = null, lastWall = null;
let maxU = null;

function tokens(s) {
  const out = {};
  for (const m of s.matchAll(/([A-Za-z0-9_]+)=([^\s]+)/g)) out[m[1]] = m[2];
  return out;
}
function num(v) {
  if (v == null || v === "?" || v === "") return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}
function arr(v) {
  if (v == null || v === "?") return [];
  return String(v).split(",").filter(Boolean).map(x => {
    const [id, value] = x.split(":");
    return { id, cd: num(value) };
  });
}

for (let i = 0; i < lines.length; i++) {
  const m = lines[i].match(/PROBE CLK (.*)$/);
  if (!m) continue;
  const s = m[1];
  const cmdMatch = s.match(/\b(SUB|CD|HB|ERR|START|WORLD|TIMEAPI|HERO)\b/);
  const cmd = cmdMatch ? cmdMatch[1] : null;
  let t = null;
  if (cmd === "SUB") {
    t = tokens(s);
    if (t.wall == null || t.heroId == null) continue;
    const wall = num(t.wall);
    if (wall == null) continue;
    subEvents.push({
      order: subEvents.length + 1, epoch: Number(t.epoch || 0), wall,
      u: num(t.u), hero: t.hero || "", heroId: String(t.heroId),
      slot: t.slot || "?", skillIdx: t.skillIdx == null ? "?" : String(t.skillIdx),
      skillId: t.skillId || "?", cur: t.cur || "?", active: t.active === "1",
      freeze: t.freeze === "true", move: t.move == null ? null : t.move === "true",
      n: num(t.n), anim: num(t.anim), line: num(t.line), fsm: num(t.fsm), speed: num(t.speed)
    });
    if (firstWall == null) firstWall = wall;
    lastWall = wall;
    if (t.u != null) maxU = Math.max(maxU == null ? -Infinity : maxU, num(t.u));
  } else if (cmd === "CD") {
    t = tokens(s);
    if (t.wall == null || t.heroId == null) continue;
    cdEvents.push({
      order: cdEvents.length + 1, epoch: Number(t.epoch || 0), wall: num(t.wall),
      u: num(t.u), hero: t.hero || "", heroId: String(t.heroId),
      list: arr(t.list),
      raw: arr(t.raw),
      missing: t.missing ? String(t.missing).split(",").filter(Boolean) : []
    });
  } else if (cmd === "HB") {
    t = tokens(s);
    if (t.wall != null) {
      const w = num(t.wall); if (firstWall == null || w < firstWall) firstWall = w; if (lastWall == null || w > lastWall) lastWall = w;
    }
  } else if (cmd === "ERR") unmatched++;
}

function kindOf(skillId) {
  if (/(?:21|22)$/.test(skillId)) return "star-carry";
  if (/13$/.test(skillId)) return "R";
  return "other";
}

function evTime(e) {
  // New probe logs u = unscaledTime relative to world start. Old/fallback
  // logs have no u, so wall is the only available time base.
  return Number.isFinite(e.u) ? e.u : e.wall;
}
function cdMapOf(e) {
  return cdSource === "raw" ? (e.raw || []) : (e.list || []);
}
function sampleAt(events, time) {
  // events are sorted. Return the last *map* at or before time.
  let val = null;
  for (const e of events) {
    if (evTime(e) <= time + 1e-9) val = e; else break;
  }
  if (!val) return { map: {}, missing: new Set(), sample: null, t: null };
  return {
    map: Object.fromEntries(cdMapOf(val).map(x => [x.id, x.cd])),
    missing: new Set(val.missing || []),
    sample: val,
    t: evTime(val)
  };
}
function cdAt(events, id, time) {
  // Estimate the CD at the exact span boundary. The last sample before the
  // boundary can be ~0.1s old (CD is 10Hz), so linearly interpolate to the
  // next sample when both exist. If the next sample is a NEW/increased CD,
  // flag it and let the caller skip rather than interpolate across a reset.
  let prev = null, next = null;
  for (const e of events) {
    if ((e.missing || []).includes(id)) return { missing: true };
    const m = Object.fromEntries(cdMapOf(e).map(x => [x.id, x.cd]));
    if (m[id] == null || m[id] < 0) continue;
    const t = evTime(e);
    if (t <= time + 1e-9) prev = { t, v: m[id] };
    else { next = { t, v: m[id] }; break; }
  }
  if (!prev && !next) return { value: 0 };
  if (!prev) return { value: next.v, newCd: true };
  if (!next) return { value: prev.v };
  if (next.v > prev.v + 0.05) return { value: next.v, newCd: true };
  const dt = next.t - prev.t;
  if (dt <= 0) return { value: prev.v };
  return { value: prev.v + (next.v - prev.v) * (time - prev.t) / dt };
}
function finishSpan(open, rows, closeWall, complete, closeWallRaw) {
  const last = rows[rows.length - 1];
  const end = closeWall == null ? evTime(last) : closeWall;
  const endRaw = closeWallRaw == null ? last.wall : closeWallRaw;
  let freezeStart = null, freezeTotal = 0;
  let blockStart = null, blockTotal = 0;
  for (const r of rows) {
    // At evTime(r), state is r.freeze / r.move; interval extends to next row or close.
    const t = evTime(r);
    if (freezeStart == null && r.freeze) freezeStart = t;
    if (freezeStart != null && !r.freeze) { freezeTotal += t - freezeStart; freezeStart = null; }
    const blocked = !!(r.freeze || r.move === false);
    if (blockStart == null && blocked) blockStart = t;
    if (blockStart != null && !blocked) { blockTotal += t - blockStart; blockStart = null; }
  }
  if (freezeStart != null) freezeTotal += end - freezeStart;
  if (blockStart != null) blockTotal += end - blockStart;
  const ns = rows.map(r => r.n).filter(Number.isFinite);
  const nFirst = ns.length ? ns[0] : null;
  const nLast = ns.length ? ns[ns.length - 1] : null;
  const nMax = ns.length ? Math.max(...ns) : null;
  const startT = open.startT;
  return {
    epoch: open.epoch, hero: open.hero, heroId: open.heroId, slot: open.slot, skillIdx: open.skillIdx,
    skillId: open.skillId, kind: open.kind,
    startWall: startT, endWall: end, wallS: +(end - startT).toFixed(3),
    startWallRaw: open.startWallRaw, endWallRaw: endRaw,
    rawWallS: +(endRaw - open.startWallRaw).toFixed(3), timeSource: open.timeSource,
    freezeWallS: +freezeTotal.toFixed(3), blockedWallS: +blockTotal.toFixed(3),
    nonFreezeS: +(end - startT - freezeTotal).toFixed(3),
    nonBlockedS: +(end - startT - blockTotal).toFixed(3),
    nFirst, nLast, nMax, nDelta: nFirst != null && nLast != null ? nLast - nFirst : null,
    complete: complete, sampleCount: rows.length,
    rows: rows.map(r => ({ wall: r.wall, t: evTime(r), n: r.n, freeze: r.freeze, move: r.move, cur: r.cur, active: r.active }))
  };
}

const groups = new Map();
for (const e of subEvents) {
  const k = [e.epoch, e.hero, e.skillIdx].join("|");
  if (!groups.has(k)) groups.set(k, []);
  groups.get(k).push(e);
}
const spans = [];
for (const rows of groups.values()) {
  rows.sort((a, b) => evTime(a) - evTime(b) || a.order - b.order);
  let open = null, spanRows = [];
  const close = (wall, complete, rawWall) => {
    if (!open) return;
    spans.push(finishSpan(open, spanRows, wall, complete, rawWall));
    open = null; spanRows = [];
  };
  for (const r of rows) {
    if (r.active) {
      if (open && open.skillId !== r.skillId) close(evTime(r), true, r.wall);
      if (!open) open = {
        epoch: r.epoch, hero: r.hero, heroId: r.heroId, slot: r.slot, skillIdx: r.skillIdx,
        skillId: r.skillId, kind: kindOf(r.skillId), startT: evTime(r),
        startWallRaw: r.wall, timeSource: Number.isFinite(r.u) ? "u" : "wall"
      };
      spanRows.push(r);
    } else if (open && r.skillId === open.skillId) {
      // Only the active skill's own inactive row closes its span. The probe
      // logs active=0 rows for OTHER skills sharing the same skillIdx; those
      // must not close (or create 0-second spans in) this skill's span.
      close(evTime(r), true, r.wall);
    }
  }
  if (open) close(null, false);
}
for (const s of spans) s.kind = kindOf(s.skillId);

const cdByHero = new Map();
for (const c of cdEvents) {
  const k = [c.epoch, c.hero].join("|");
  if (!cdByHero.has(k)) cdByHero.set(k, []);
  cdByHero.get(k).push(c);
}
for (const a of cdByHero.values()) a.sort((x, y) => evTime(x) - evTime(y) || x.order - y.order);

const cdChecks = [];
let cdSkippedNew = 0, cdSkippedMissing = 0, cdSkippedNoBefore = 0;
for (const s of spans) {
  if (kindFilter !== "all" && s.kind !== kindFilter) continue;
  const list = cdByHero.get([s.epoch, s.hero].join("|")) || [];
  const beforeS = sampleAt(list, s.startWall);
  const afterS = sampleAt(list, s.endWall);
  const ids = new Set([...Object.keys(beforeS.map), ...Object.keys(afterS.map)]);
  for (const id of [...ids].sort()) {
    // R's own cooldown is not "another skill", and a missing read is unknown.
    if (id === s.skillId) continue;
    if (beforeS.missing.has(id) || afterS.missing.has(id)) { cdSkippedMissing++; continue; }
    const bInfo = cdAt(list, id, s.startWall);
    const aInfo = cdAt(list, id, s.endWall);
    if (bInfo.missing || aInfo.missing) { cdSkippedMissing++; continue; }
    if (bInfo.newCd || aInfo.newCd) { cdSkippedNew++; continue; }
    const b = bInfo.value, a = aInfo.value;
    // Require an existing non-zero CD before the action. This skips new CDs
    // started during R (before=0), and avoids negative drops.
    if (b <= 0.05) { cdSkippedNoBefore++; continue; }
    if (a > b + 0.05) { cdSkippedNew++; continue; }
    // Detect a new/increased cooldown in the middle of the span: comparing only
    // start/end would then produce a meaningless negative/partial drop.
    let prev = b, newCd = false, midMissing = false;
    for (const e of list) {
      const et = evTime(e);
      if (et <= s.startWall + 1e-9 || et >= s.endWall - 1e-9) continue;
      if ((e.missing || []).includes(id)) { midMissing = true; break; }
      const m = Object.fromEntries(cdMapOf(e).map(x => [x.id, x.cd]));
      if (m[id] == null || m[id] < 0) continue;
      if (m[id] > prev + 0.05) { newCd = true; break; }
      prev = m[id];
    }
    if (midMissing) { cdSkippedMissing++; continue; }
    if (newCd) { cdSkippedNew++; continue; }
    const drop = +(b - a).toFixed(3);
    if (drop <= 0.05) continue;
    const tol = Math.max(0.30, Math.min(0.80, s.wallS * 0.10));
    const hypotheses = [
      { name: "CD ran through wall time", value: s.wallS },
      { name: "CD tracked non-freeze time", value: s.nonFreezeS },
      { name: "CD tracked non-blocked time", value: s.nonBlockedS }
    ];
    let best = { name: "unclear", diff: Infinity };
    for (const h of hypotheses) {
      const diff = Math.abs(drop - h.value);
      if (diff < best.diff) best = { name: h.name, diff };
    }
    // A short-CDP target (e.g. E=10s under an R span of ~12.9s) can hit zero
    // before the action ends. That is NOT evidence for either clock; flag it
    // explicitly and ask for a longer-CD target.
    // a≈0 means the target finished early. This is ambiguous for clock
    // inference when its starting CD was shorter than the span, or when it
    // started longer than the span but somehow ended early (a new CD/reset).
    const expired = a <= 0.05 && b > 0.05 &&
      (drop < s.wallS - tol || b > s.wallS + tol);
    const guess = expired
      ? "expired during span: CD target too short; use a longer CD"
      : (best.diff <= tol ? best.name : "unclear");
    // Evidence samples inside [start,end], for checking trajectory rather than
    // relying only on the two endpoints.
    const cdSamples = [];
    for (const e of list) {
      const et = evTime(e);
      if (et < s.startWall - 0.15 || et > s.endWall + 0.15) continue;
      const m = Object.fromEntries(cdMapOf(e).map(x => [x.id, x.cd]));
      if (m[id] != null && m[id] >= 0) cdSamples.push({ t: +et.toFixed(3), cd: m[id] });
    }
    cdChecks.push({
      epoch: s.epoch, heroId: s.heroId, skillIdx: s.skillIdx, actionSkillId: s.skillId, kind: s.kind,
      startWall: s.startWall, endWall: s.endWall, wallS: s.wallS,
      freezeWallS: s.freezeWallS, blockedWallS: s.blockedWallS,
      nonFreezeS: s.nonFreezeS, nonBlockedS: s.nonBlockedS,
      checkedSkillId: id, cdBefore: b, cdAfter: a, cdDropS: drop, expired, guess, cdSamples
    });
  }
}

// R's OWN cooldown is not "another skill", so it is reported separately.
// It may start during the action (before=0 -> after>0), so the normal
// cdChecks filters (skip new CD / require before>0.05) do not apply here.
const selfCdChecks = [];
for (const s of spans) {
  if (kindFilter !== "all" && s.kind !== kindFilter) continue;
  const list = cdByHero.get([s.epoch, s.hero].join("|")) || [];
  const bInfo = cdAt(list, s.skillId, s.startWall);
  const aInfo = cdAt(list, s.skillId, s.endWall);
  if (bInfo.missing || aInfo.missing) {
    selfCdChecks.push({
      epoch: s.epoch, heroId: s.heroId, skillId: s.skillId, kind: s.kind,
      startWall: s.startWall, endWall: s.endWall, wallS: s.wallS,
      cdBefore: null, cdAfter: null, cdDropS: null, startedDuring: null,
      note: "CD read missing"
    });
    continue;
  }
  const b = bInfo.value, a = aInfo.value;
  selfCdChecks.push({
    epoch: s.epoch, heroId: s.heroId, skillId: s.skillId, kind: s.kind,
    startWall: s.startWall, endWall: s.endWall, wallS: s.wallS,
    freezeWallS: s.freezeWallS, blockedWallS: s.blockedWallS,
    cdBefore: b, cdAfter: a, cdDropS: +(b - a).toFixed(3),
    startedDuring: b <= 0.05 && a > 0.05,
    note: b <= 0.05 && a <= 0.05 ? "no self CD before or after (likely energy-gated / no CD)"
      : (b <= 0.05 && a > 0.05 ? "self CD starts during/at action"
        : (a <= 0.05 ? "self CD ends during action" : "self CD exists before/after")),
  });
}

const result = {
  file: path.resolve(file),
  generatedAt: new Date().toISOString(),
  parse: {
    lines: lines.length, subEvents: subEvents.length, cdEvents: cdEvents.length, spans: spans.length,
    errorsIgnored: unmatched, firstWall, lastWall, maxU, kindFilter, cdSource,
    cdSkippedNew, cdSkippedMissing, cdSkippedNoBefore
  },
  caveat: [
    "start/end are first and last probe samples; pollInterval=0.05s means up to ~0.05-0.10s sample error.",
    "New probe: u=unscaledTime relative to world start is the real-time base; wall=on_tick dt accumulation is only fallback/evidence. If u is absent, spans fall back to wall.",
    "freezeWallS is the wall interval where m_freezeDriverActive=true was observed, not an official timestop count.",
    "nonFreezeS is wall minus freeze. nonBlockedS is wall minus (freeze OR move=false); use both when interpreting time-stop/block.",
    "CD checks default to kind=R, exclude R itself, require before>0.05, and skip new/increasing CD or missing reads; still a heuristic - inspect before/after/drop/cdSamples and the capture.",
    "CD source defaults to list=coolTime (UI remaining CD). Use --cd-source raw to reparse the same log with raw=coolDown if list does not decrease; no rerun needed.",
    "Requires the new timespan-readonly.probe log; not present in the old RT logs."
  ],
  spans, cdChecks, selfCdChecks
};

if (jsonOut) fs.writeFileSync(jsonOut, JSON.stringify(result, null, 2) + "\n", "utf8");

console.log(`file: ${result.file}`);
console.log(`parsed: subEvents=${result.parse.subEvents} cdEvents=${result.parse.cdEvents} spans=${spans.length} firstWall=${firstWall} lastWall=${lastWall} kindFilter=${kindFilter} cdSource=${cdSource}`);
console.log("");
console.log("Candidate spans (all actions; R/star-carry classified by SkillControl skillId suffix 13 / 21|22):");
console.log("epoch heroId skillIdx skillId kind start realS startRaw timeSrc freeze blocked nonFreeze nonBlocked nFirst:nLast nMax complete samples");
for (const s of spans) {
  console.log([
    s.epoch, s.heroId, s.skillIdx, s.skillId, s.kind,
    s.startWall.toFixed(3), s.wallS.toFixed(3), s.startWallRaw.toFixed(3), s.timeSource,
    s.freezeWallS.toFixed(3), s.blockedWallS.toFixed(3), s.nonFreezeS.toFixed(3), s.nonBlockedS.toFixed(3),
    `${s.nFirst}:${s.nLast}`, s.nMax, s.complete ? "yes" : "NO", s.sampleCount
  ].join(" "));
}
console.log("");
console.log(`CD checks (kindFilter=${kindFilter}; excluded R-self, new CDs, missing reads):`);
if (!cdChecks.length) console.log(`  (none; skipped newCD=${cdSkippedNew} missing=${cdSkippedMissing} noBefore=${cdSkippedNoBefore})`);
for (const c of cdChecks) {
  console.log(`${c.heroId} ${c.actionSkillId} ${c.kind} cdSkill=${c.checkedSkillId} before=${c.cdBefore} after=${c.cdAfter} drop=${c.cdDropS} wall=${c.wallS} freeze=${c.freezeWallS} blocked=${c.blockedWallS} nonFreeze=${c.nonFreezeS} nonBlocked=${c.nonBlockedS} => ${c.guess}`);
}
console.log("");
console.log("Self CD checks (action's own cooldown; may start during action):");
if (!selfCdChecks.length) console.log("  (none)");
for (const c of selfCdChecks) {
  console.log(`${c.heroId} ${c.skillId} ${c.kind} before=${c.cdBefore} after=${c.cdAfter} drop=${c.cdDropS} wall=${c.wallS} startedDuring=${c.startedDuring} note=${c.note}`);
}
console.log("");
console.log(jsonOut ? `JSON written: ${path.resolve(jsonOut)}` : "(use --json <path> for machine-readable output)");
