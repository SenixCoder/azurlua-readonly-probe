#!/usr/bin/env node
"use strict";

/*
 * Parser for the v0.3.0 timespan probe's extra state lines:
 *   PROBE CLK ... EN ... sp=... maxSp=... luaSp=... luaMaxSp=...
 *   PROBE CLK ... ELEM ... E=n I=n list=E1|eid|end|dur|total|begin|layers|skill|lasting|forever|etype,...
 *
 * Read-only offline analysis. It reports raw energy SP and element/buff
 * endTime/duration/totalTime/beginLocalTime. "remaining" shown as
 * (endTime - t) and (endTime - u) is a diagnostic only; the probe logs all
 * candidates so we can verify which field is the real remaining time without
 * another in-game run.
 */
const fs = require("fs");

function usage() {
  console.error("usage: node tools/parse_clock_state.js <azlua-*.log> [--json <out.json>]");
  process.exit(2);
}
const file = process.argv[2];
if (!file) usage();
let jsonOut = null;
for (let i = 3; i < process.argv.length; i++) {
  if (process.argv[i] === "--json") jsonOut = process.argv[++i];
}
const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);
function tokens(s) {
  const out = {};
  for (const m of s.matchAll(/([A-Za-z0-9_]+)=([^\s]+)/g)) out[m[1]] = m[2];
  return out;
}
const energy = [];
const elems = [];
for (const line of lines) {
  const m = line.match(/PROBE CLK (.*)$/);
  if (!m) continue;
  const s = m[1];
  if (/\bEN\b/.test(s) && /heroId=/.test(s)) {
    const t = tokens(s);
    energy.push({
      epoch: Number(t.epoch || 0), wall: Number(t.wall), u: t.u == null ? null : Number(t.u),
      t: t.t == null ? null : Number(t.t), hero: t.hero || "", heroId: String(t.heroId),
      sp: t.sp === "?" || t.sp == null ? null : Number(t.sp),
      maxSp: t.maxSp === "?" || t.maxSp == null ? null : Number(t.maxSp),
      luaSp: t.luaSp == null ? null : Number(t.luaSp),
      luaMaxSp: t.luaMaxSp == null ? null : Number(t.luaMaxSp),
    });
  } else if (/\bELEM\b/.test(s) && /heroId=/.test(s)) {
    const t = tokens(s);
    const parts = String(t.list || "").split(",").filter(Boolean);
    const rows = [];
    for (const p of parts) {
      const [srcIdx, eid, end, dur, total, begin, layers, skill, lasting, forever, etype] = p.split("|");
      rows.push({
        srcIdx, eid: eid === "?" ? null : Number(eid),
        endTime: end === "?" ? null : Number(end),
        duration: dur === "?" ? null : Number(dur),
        totalTime: total === "?" ? null : Number(total),
        beginLocalTime: begin === "?" ? null : Number(begin),
        layers: layers === "?" ? null : Number(layers),
        skillId: skill === "?" ? null : Number(skill),
        isLasting: lasting, forever: forever, elementType: etype === "?" ? null : Number(etype),
      });
    }
    elems.push({
      epoch: Number(t.epoch || 0), wall: Number(t.wall), u: t.u == null ? null : Number(t.u),
      t: t.t == null ? null : Number(t.t), hero: t.hero || "", heroId: String(t.heroId),
      existCount: t.E == null ? null : Number(t.E), injectedCount: t.I == null ? null : Number(t.I),
      rows,
    });
  }
}

const enByHero = new Map();
for (const e of energy) {
  const k = [e.epoch, e.heroId].join("|");
  if (!enByHero.has(k)) enByHero.set(k, []);
  enByHero.get(k).push(e);
}
const energySummary = [];
for (const rows of enByHero.values()) {
  rows.sort((a, b) => a.wall - b.wall);
  const first = rows[0], last = rows[rows.length - 1];
  energySummary.push({
    epoch: first.epoch, heroId: first.heroId, samples: rows.length,
    spFirst: first.sp, spLast: last.sp, maxSp: first.maxSp ?? last.maxSp,
    luaSpFirst: first.luaSp, luaSpLast: last.luaSp,
    wallFirst: first.wall, wallLast: last.wall,
    spDelta: first.sp != null && last.sp != null ? +(last.sp - first.sp).toFixed(3) : null,
  });
}

// Group element rows by epoch/hero/eid+skill and list first/last observed values.
const elemByKey = new Map();
for (const e of elems) {
  for (const r of e.rows) {
    const k = [e.epoch, e.heroId, r.srcIdx, r.eid, r.skillId].join("|");
    if (!elemByKey.has(k)) elemByKey.set(k, []);
    elemByKey.get(k).push({ ...r, epoch: e.epoch, heroId: e.heroId, u: e.u, t: e.t, wall: e.wall });
  }
}
const elemSummary = [];
for (const [k, rows] of elemByKey.entries()) {
  rows.sort((a, b) => (a.u ?? a.wall) - (b.u ?? b.wall));
  const first = rows[0], last = rows[rows.length - 1];
  const remT = last.endTime != null && last.t != null ? +(last.endTime - last.t).toFixed(3) : null;
  const remU = last.endTime != null && last.u != null ? +(last.endTime - last.u).toFixed(3) : null;
  const remTotal = last.totalTime != null && last.duration != null ? +(last.totalTime - last.duration).toFixed(3) : null;
  elemSummary.push({
    key: k, epoch: first.epoch, heroId: first.heroId, srcIdx: first.srcIdx, eid: first.eid,
    skillId: first.skillId, rows: rows.length,
    firstU: first.u, lastU: last.u, endTime: last.endTime, duration: last.duration,
    totalTime: last.totalTime, beginLocalTime: last.beginLocalTime, layers: last.layers,
    isLasting: last.isLasting, forever: last.forever, elementType: last.elementType,
    lastT: last.t, remainingIfEndMinusT: remT, remainingIfEndMinusU: remU,
    remainingIfTotalMinusDuration: remTotal,
  });
}

const result = {
  file,
  generatedAt: new Date().toISOString(),
  energySummary,
  energySamples: energy,
  elemSummary,
  elemSamples: elems,
  caveat: [
    "SP via AliveProperty.get_sp/maxSp (and luaSp/luaMaxSp); natural recharge is observable as sp trend while idle.",
    "Element rows are raw BaseElement candidates: endTime/duration/totalTime/beginLocalTime/layers/skillId/isLasting/forever/elementType.",
    "endTime - t and endTime - u are diagnostics only. In the 2026-12-20 run endTime is local (beginLocalTime+totalTime), t is global, so they are negative/not comparable. duration GROWS as elapsed; remainingIfTotalMinusDuration is the working candidate for forever=false elements.",
    "E=existElements, I=injectedElements. Buff identity should be resolved via elementConfigId offline.",
  ],
};
if (jsonOut) fs.writeFileSync(jsonOut, JSON.stringify(result, null, 2) + "\n", "utf8");

console.log(`file: ${result.file}`);
console.log(`energy samples=${energy.length} groups=${energySummary.length}; elem samples=${elems.length} groups=${elemSummary.length}`);
console.log("\nEnergy (AliveProperty):");
console.log("epoch heroId samples spFirst spLast maxSp luaSpFirst luaSpLast wallFirst wallLast spDelta");
for (const e of energySummary) console.log([e.epoch, e.heroId, e.samples, e.spFirst, e.spLast, e.maxSp, e.luaSpFirst, e.luaSpLast, e.wallFirst, e.wallLast, e.spDelta].join(" "));
console.log("\nElements/Buffs (unique by epoch/hero/src/eid/skill):");
console.log("epoch heroId src eid skillId rows firstU lastU endTime dur total begin layers lasting forever etype rem(end-t) rem(end-u) rem(total-dur)");
for (const e of elemSummary) console.log([
  e.epoch, e.heroId, e.srcIdx, e.eid, e.skillId, e.rows, e.firstU, e.lastU, e.endTime,
  e.duration, e.totalTime, e.beginLocalTime, e.layers, e.isLasting, e.forever, e.elementType,
  e.remainingIfEndMinusT, e.remainingIfEndMinusU, e.remainingIfTotalMinusDuration,
].join(" "));
console.log("");
console.log(jsonOut ? `JSON written: ${jsonOut}` : "(use --json <path> for machine-readable output)");
