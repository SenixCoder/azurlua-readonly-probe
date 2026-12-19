--[[
  AzurLua Readonly Time-span Probe (experimental, 2026-12-20; state v0.3.0)
  -----------------------------------------------------------
  Companion to azurlua-readonly-probe; it does NOT replace the original.

  Purpose: measure the missing real-time side of time-stop questions:
    * when a hero action (R / intro star-carry / anything) is active;
    * m_nonFixedUpdateFrameCount (N), freeze driver, canUpdateMove over wall time;
    * Skill.coolDown.coolDown (cdNow, seconds) over wall time.

  Real time: u is UnityEngine.Time.unscaledTime relative to world start.
  wall is still the dt-accumulated value for comparison/fallback. The
  scheduler advances on u when available, so time-stop must not stop sampling.

  Log lines (all via ctx.log, "PROBE " prefix):
    CLK START ... / CLK WORLD ... / CLK TIMEAPI ...
    CLK HERO  hero=<guid> heroId=<id> skills=<n> wall=<s>
    CLK SUB   wall=<s> [u=<s>] hero=<guid> heroId=<id> slot=<i> skillIdx=<i>
              skillId=<id> cur=<i> freeze=<bool> move=<bool> n=<frames>
              anim=<n> line=<n> fsm=<n> speed=<n>
    CLK CD    wall=<s> [u=<s>] hero=<guid> heroId=<id> cd=<sid:seconds,...>
    CLK HB    wall=<s> [u=<s>] heartbeat
    CLK ERR   <key> <message>

  READ-ONLY: only g.get / g.invoke getters and enumerators, plus g.find.
  No g.set, no gameplay calls, no file IO. It is NOT yet smoke-tested in game.
  Original probe root/timing probe remain unchanged.
]]

local mod = {}
local VERSION = "0.3.0"

local OPTIONS = {
  pollInterval = 0.05,      -- active-subplayer sampling target (20 Hz)
  cdInterval = 0.10,        -- cooldown sampling target (10 Hz)
  heartbeatInterval = 1.0,  -- proves capture is alive when idle
  stateInterval = 0.5,      -- energy + active element/buff sampling
  maxSkillsPerHero = 64,
  maxElementsPerHero = 64,
  maxErrors = 96,
}

local S = {
  elapsed = 0, ready = false, epoch = 0,
  nextPoll = 0, nextCd = 0, nextBeat = 0, nextState = 0,
  world = nil, worldType = nil,
  lastSub = {}, lastActive = {},
  lastHeroSig = {}, errLogged = {}, errCount = 0,
  timeType = nil, timeChecked = false,
  hasU = false, lastU = nil, realElapsed = 0,
}

local function log(ctx, msg) pcall(ctx.log, "PROBE CLK " .. tostring(msg)) end

local function onceErr(ctx, key, msg)
  if S.errLogged[key] or S.errCount >= OPTIONS.maxErrors then return end
  S.errLogged[key] = true
  S.errCount = S.errCount + 1
  log(ctx, "ERR " .. tostring(key) .. " " .. tostring(msg))
end

local function pick(g, obj, names)
  if obj == nil then return nil end
  for _, n in ipairs(names) do
    local ok, v = pcall(g.get, obj, n)
    if ok and v ~= nil then return v end
  end
  for _, n in ipairs(names) do
    local ok, v = pcall(g.invoke, obj, "get_" .. n, {})
    if ok and v ~= nil then return v end
  end
  return nil
end

local function array_items(g, v)
  if v == nil then return {} end
  if type(v) == "table" then
    local out = {}
    for _, x in ipairs(v) do out[#out + 1] = x end
    if #out > 0 then return out end
  end
  local n = nil
  for _, m in ipairs({ "get_Count", "get_Length" }) do
    local ok, x = pcall(g.invoke, v, m, {})
    if ok and type(x) == "number" then n = x; break end
  end
  if not n then return {} end
  local out = {}
  local ok, en = pcall(g.invoke, v, "GetEnumerator", {})
  if ok and en then
    for _ = 1, n + 5 do
      local okm, more = pcall(g.invoke, en, "MoveNext", {})
      if not (okm and more) then break end
      local okc, x = pcall(g.invoke, en, "get_Current", {})
      if okc and x ~= nil then out[#out + 1] = x end
    end
  end
  return out
end

local function dict_items(g, d)
  local out = {}
  if d == nil then return out end
  local okk, keys = pcall(g.invoke, d, "get_Keys", {})
  local okv, vals = pcall(g.invoke, d, "get_Values", {})
  if okk and okv then
    local ka = array_items(g, keys)
    local va = array_items(g, vals)
    for i = 1, math.min(#ka, #va) do out[#out + 1] = { key = ka[i], value = va[i] } end
    if #out > 0 then return out end
  end
  if okv then
    for _, v in ipairs(array_items(g, vals)) do out[#out + 1] = { value = v } end
  end
  return out
end

local function myfloat(g, v)
  if v == nil then return nil end
  if type(v) == "number" then return v end
  local ok, r = pcall(g.invoke, v, "ToFloat", {})
  if ok and type(r) == "number" then return r end
  ok, r = pcall(g.invoke, v, "ToDouble", {})
  if ok and type(r) == "number" then return r end
  return nil
end

local function read_unscaled(g)
  if not S.timeType then return nil end
  local ok, v = pcall(g.invoke, S.timeType, "get_unscaledTime", {})
  if ok and type(v) == "number" then return v end
  return nil
end

local function timed(ctx, g, msg)
  local wall = string.format("%.3f", S.elapsed)
  local u = S.hasU and string.format("%.3f", S.realElapsed) or nil
  local gameT = nil
  if S.timeType then
    local ok, v = pcall(g.invoke, S.timeType, "get_time", {})
    if ok and type(v) == "number" then gameT = string.format("%.3f", v) end
  end
  log(ctx, "epoch=" .. tostring(S.epoch) .. " wall=" .. wall .. (u and (" u=" .. u) or "") ..
    (gameT and (" t=" .. gameT) or "") .. " " .. msg)
end

local function check_time_api(ctx, g)
  if S.timeChecked then return end
  S.timeChecked = true
  local okT, t = pcall(g.find, "UnityEngine", "Time")
  if okT and t ~= nil then
    S.timeType = t
    local uNow = read_unscaled(g)
    S.hasU = type(uNow) == "number"
    S.lastU = S.hasU and uNow or nil
    S.realElapsed = 0
    local bits = {}
    for _, m in ipairs({ "get_time", "get_unscaledTime", "get_deltaTime", "get_unscaledDeltaTime", "get_timeScale" }) do
      local ok, v = pcall(g.invoke, t, m, {})
      if ok and type(v) == "number" then bits[#bits + 1] = m:gsub("get_", "") .. "=" .. string.format("%.6f", v) end
    end
    log(ctx, "TIMEAPI " .. (#bits > 0 and table.concat(bits, " ") or "type-found-but-getters-failed") ..
      " hasU=" .. tostring(S.hasU))
  else
    log(ctx, "TIMEAPI unavailable; wall=dt-accumulated only")
  end
end

local function formation_heroes(ctx, g, world, wt)
  local names = {
    "playerMgr", "<playerMgr>k__BackingField", "m_playerMgr",
    "playerManager", "<playerManager>k__BackingField", "m_playerManager",
    "PlayerManager", "PlayerMgr", "<PlayerManager>k__BackingField",
    "<PlayerMgr>k__BackingField", "_playerMgr", "_playerManager",
  }
  local pm = pick(g, world, names)
  if pm == nil then pm = pick(g, wt, names) end
  if pm == nil then onceErr(ctx, "noplayermgr", "playerMgr nil on world and type"); return {} end
  local md = pick(g, pm, { "myPlayerData", "<myPlayerData>k__BackingField" })
  if md == nil then
    local pdc = pick(g, pm, { "m_PlayerDataCenter", "<m_PlayerDataCenter>k__BackingField", "playerDataCenter" })
    if pdc ~= nil then md = pick(g, pdc, { "myPlayerData", "<myPlayerData>k__BackingField" }) end
  end
  if md == nil then
    local ok, v = pcall(g.invoke, pm, "get_myPlayerData", {})
    if ok then md = v end
  end
  if md == nil then onceErr(ctx, "nomyplayerdata", "myPlayerData nil"); return {} end
  local fhDict = pick(g, md, { "formationHeroes", "<formationHeroes>k__BackingField" })
  local fhs = dict_items(g, fhDict)
  if #fhs == 0 then
    for _, v in ipairs(array_items(g, fhDict)) do fhs[#fhs + 1] = { key = #fhs, value = v } end
  end
  local out = {}
  for _, kv in ipairs(fhs) do
    local fh = kv.value
    if fh ~= nil then
      local cd = pick(g, fh, { "createData", "<createData>k__BackingField" })
      local guid = cd and pick(g, cd, { "heroGuid", "<heroGuid>k__BackingField" }) or nil
      local heroId = cd and pick(g, cd, { "heroConfigId", "<heroConfigId>k__BackingField" }) or nil
      local idx = pick(g, fh, { "index", "<index>k__BackingField" }) or kv.key
      local handle = nil
      local okv, v = pcall(g.invoke, fh, "GetHeroEntity", {})
      if okv and v ~= nil then handle = v end
      if handle == nil then handle = pick(g, fh, { "heroEntity", "<heroEntity>k__BackingField", "m_entity" }) end
      if handle ~= nil then
        local ent = pick(g, handle, { "entity", "<entity>k__BackingField" })
        local data = ent and pick(g, ent, { "data", "<data>k__BackingField" }) or nil
        if data ~= nil then
          out[#out + 1] = { guid = guid or ("formation:" .. tostring(idx)), heroId = heroId, data = data, idx = idx }
        end
      end
    end
  end
  return out
end

local function skill_id(g, skill)
  local sid = pick(g, skill, { "id", "<id>k__BackingField" })
  if sid == nil then
    local ok, v = pcall(g.invoke, skill, "get_id", {})
    if ok then sid = v end
  end
  return sid
end

local function num3(v)
  if type(v) == "number" then return string.format("%.3f", v) end
  return "?"
end

local function log_state(ctx, g, h, heroId, guid)
  -- Energy / natural SP recharge: AliveProperty get_sp/get_maxSp and luaSp.
  local ap = pick(g, h.data, { "aliveProperty", "<aliveProperty>k__BackingField" })
  if ap ~= nil then
    local sp = pick(g, ap, { "sp", "m_sp", "<sp>k__BackingField" })
    local maxSp = pick(g, ap, { "maxSp", "m_maxSp" })
    local luaSp = pick(g, ap, { "luaSp" })
    local luaMaxSp = pick(g, ap, { "luaMaxSp" })
    timed(ctx, g, "EN hero=" .. guid .. " heroId=" .. heroId ..
      " sp=" .. num3(sp) .. " maxSp=" .. num3(maxSp) ..
      " luaSp=" .. tostring(luaSp) .. " luaMaxSp=" .. tostring(luaMaxSp))
  end

  -- Buff/element remaining-time candidates. endTime/beginLocalTime/totalTime/
  -- duration are all logged raw so we can infer which one is remaining without
  -- another code change after the run.
  local ep = pick(g, h.data, { "elementProperty", "<elementProperty>k__BackingField" })
  if ep == nil then return end
  local sources = {
    { "existElements", "<existElements>k__BackingField", "E" },
    { "injectedElements", "<injectedElements>k__BackingField", "I" },
  }
  local allParts, counts = {}, {}
  for _, src in ipairs(sources) do
    local els = array_items(g, pick(g, ep, { src[1], src[2] }))
    counts[#counts + 1] = src[3] .. "=" .. tostring(#els)
    for i = 1, math.min(#els, OPTIONS.maxElementsPerHero) do
      local e = els[i]
      local eid = pick(g, e, { "elementConfigId", "<elementConfigId>k__BackingField" })
      local endT = pick(g, e, { "endTime" })
      local dur = pick(g, e, { "duration" })
      local total = pick(g, e, { "totalTime" })
      local beginT = pick(g, e, { "beginLocalTime" })
      local layers = pick(g, e, { "numberLayers" })
      local skill = pick(g, e, { "skillId" })
      local lasting = pick(g, e, { "isLasting" })
      local forever = pick(g, e, { "forever" })
      local etype = pick(g, e, { "elementType" })
      allParts[#allParts + 1] = table.concat({
        src[3] .. tostring(i), tostring(eid or "?"), num3(endT), num3(dur), num3(total),
        num3(beginT), tostring(layers or "?"), tostring(skill or "?"),
        tostring(lasting), tostring(forever), tostring(etype)
      }, "|")
    end
  end
  timed(ctx, g, "ELEM hero=" .. guid .. " heroId=" .. heroId ..
    " " .. table.concat(counts, " ") .. " list=" .. table.concat(allParts, ","))
end

local function sample_hero(ctx, g, h, doCd, doState)
  local heroId = tostring(h.heroId or "?")
  local guid = tostring(h.guid or "?")
  local sp = pick(g, h.data, { "skillProperty", "<skillProperty>k__BackingField" })
  if sp == nil then onceErr(ctx, "nosp:" .. guid, "data.skillProperty nil"); return end
  local skills = array_items(g, pick(g, sp, { "skills", "<skills>k__BackingField" }))
  local sig = tostring(#skills) .. "/" .. heroId
  if S.lastHeroSig[guid] ~= sig then
    S.lastHeroSig[guid] = sig
    timed(ctx, g, "HERO hero=" .. guid .. " heroId=" .. heroId .. " skills=" .. #skills)
  end
  local nskills = math.min(#skills, OPTIONS.maxSkillsPerHero)
  local cdParts = {}
  local cdRawParts = {}
  local cdMissing = {}
  for i = 1, nskills do
    local skill = skills[i]
    local sid = skill_id(g, skill)
    if doCd then
      local sidKey = sid ~= nil and tostring(sid) or ("idx" .. tostring(i))
      local cdObj = pick(g, skill, { "coolDown", "<coolDown>k__BackingField" })
      -- v0.2.3: read BOTH getters. The UI uses get_coolTime() for the displayed
      -- remaining CD; get_coolDown()/m_coolDown stayed at the total in the
      -- 2026-12-20 real run. list= is coolTime (primary); raw= is coolDown
      -- (comparison / --cd-source raw reparse). One run captures both.
      local cdTimeNow, cdDownNow = nil, nil
      if cdObj ~= nil then
        local okT, vT = pcall(g.invoke, cdObj, "get_coolTime", {})
        if okT then cdTimeNow = myfloat(g, vT) end
        local okC, vC = pcall(g.invoke, cdObj, "get_coolDown", {})
        if okC then cdDownNow = myfloat(g, vC) end
      end
      local cdNow = nil
      if type(cdTimeNow) == "number" and cdTimeNow >= 0 then
        cdNow = cdTimeNow
      elseif type(cdDownNow) == "number" and cdDownNow >= 0 then
        cdNow = cdDownNow
      end
      if type(cdNow) == "number" and cdNow >= 0 then
        -- v0.2.2: include zeros too. A zero in `list` is a successful read of
        -- "CD finished"; only `missing` means unreadable. This also lets the
        -- parser detect E expiring during a long R instead of guessing.
        cdParts[#cdParts + 1] = { key = sidKey, value = string.format("%s:%.3f", sidKey, cdNow) }
        cdRawParts[#cdRawParts + 1] = {
          key = sidKey,
          value = string.format("%s:%.3f", sidKey, (type(cdDownNow) == "number" and cdDownNow >= 0) and cdDownNow or -1)
        }
      else
        cdMissing[#cdMissing + 1] = sidKey
        onceErr(ctx, "cdread:" .. tostring(S.epoch) .. ":" .. guid .. ":" .. sidKey,
          "cdNow nil/bad for skill " .. sidKey .. " (coolDown=" .. tostring(cdObj) .. ")")
      end
    end
    local spl = pick(g, skill, { "skillPlayer", "<skillPlayer>k__BackingField" })
    if spl ~= nil then
      local sidx = pick(g, spl, { "skillIndex", "m_skillIndex" }) or i
      local cur = pick(g, spl, { "currentSubSkillIndex", "m_currentSubSkillIndex" })
      local cnt = pick(g, spl, { "subSkillCount", "m_subSkillCount" })
      local scd = pick(g, spl, { "m_skillControlData", "skillControlData", "<m_skillControlData>k__BackingField" })
      local ctrlSkill = scd and pick(g, scd, { "skillId" }) or nil
      local curSub = pick(g, spl, { "m_currentSubSkillPlayer", "currentSubSkillPlayer", "subSkillPlayer" })
      local key = guid .. "/" .. tostring(sidx)
      if curSub ~= nil then
        local freeze = pick(g, curSub, { "m_freezeDriverActive" })
        local canMove = pick(g, curSub, { "m_canUpdateMove" })
        local n = pick(g, curSub, { "m_nonFixedUpdateFrameCount" })
        local anim = myfloat(g, pick(g, curSub, { "m_animatedDuration" }))
        local line = myfloat(g, pick(g, curSub, { "m_lineDuration" }))
        local fsm = myfloat(g, pick(g, curSub, { "m_fsmDuration" }))
        local speed = myfloat(g, pick(g, curSub, { "m_animaSpeed" }))
        -- N can stay at its final value after an action ends; it must not keep
        -- a span open by itself. Require N>0 for the move=false case so idle
        -- rows (freeze=false, move=false, n=0) do not open a fake action span.
        local active = freeze == true or (canMove == false and (tonumber(n) or 0) > 0)
        local sig2 = table.concat({
          tostring(ctrlSkill or "?"), tostring(cur or "?"), tostring(freeze), tostring(canMove),
          tostring(n), tostring(anim), tostring(line), tostring(fsm), tostring(speed)
        }, "|")
        if S.lastSub[key] ~= sig2 then
          if active or S.lastActive[key] then
            timed(ctx, g, "SUB hero=" .. guid .. " heroId=" .. heroId ..
              " slot=" .. tostring(h.idx or "?") .. " skillIdx=" .. tostring(sidx) ..
              " skillId=" .. tostring(ctrlSkill or "?") ..
              " cur=" .. tostring(cur or "?") .. " cnt=" .. tostring(cnt or "?") ..
              " active=" .. (active and "1" or "0") ..
              " freeze=" .. tostring(freeze) .. " move=" .. tostring(canMove) ..
              " n=" .. tostring(n) .. " anim=" .. num3(anim) ..
              " line=" .. num3(line) .. " fsm=" .. num3(fsm) .. " speed=" .. num3(speed))
          end
          S.lastSub[key] = sig2
          S.lastActive[key] = active
        end
      elseif S.lastActive[key] then
        S.lastActive[key] = false
        S.lastSub[key] = "nil"
        timed(ctx, g, "SUB hero=" .. guid .. " heroId=" .. heroId ..
          " slot=" .. tostring(h.idx or "?") .. " skillIdx=" .. tostring(sidx) ..
          " skillId=" .. tostring(ctrlSkill or "?") .. " active=0")
      end
    end
  end
  if doCd then
    table.sort(cdParts, function(a, b) return a.key < b.key end)
    table.sort(cdRawParts, function(a, b) return a.key < b.key end)
    table.sort(cdMissing)
    local vals = {}
    for _, p in ipairs(cdParts) do vals[#vals + 1] = p.value end
    local rawVals = {}
    for _, p in ipairs(cdRawParts) do rawVals[#rawVals + 1] = p.value end
    local cdList = table.concat(vals, ",")
    local cdRawList = table.concat(rawVals, ",")
    local cdMissingSig = table.concat(cdMissing, ",")
    -- v0.2.2: log EVERY CD sample (no change-dedupe). Missing a whole CD
    -- trajectory because of a dedupe/signature bug is worse than a larger log.
    timed(ctx, g, "CD hero=" .. guid .. " heroId=" .. heroId ..
      " list=" .. cdList .. " raw=" .. cdRawList .. " missing=" .. cdMissingSig)
  end
  if doState then
    local okState, errState = pcall(log_state, ctx, g, h, heroId, guid)
    if not okState then onceErr(ctx, "state:" .. guid, tostring(errState)) end
  end
end

local function sample(ctx, g, doCd, doState)
  local okT, wt = pcall(g.find, "Lens.Gameplay.Modules.Azur", "AzurWorld")
  if not (okT and wt) then onceErr(ctx, "noworldtype", "AzurWorld type not found"); return end
  if S.world == nil then
    local okI, world = pcall(g.invoke, wt, "get_Instance", {})
    if not (okI and world) then onceErr(ctx, "noworldinst", "AzurWorld get_Instance failed"); return end
    S.world = world
  end
  local heroes = formation_heroes(ctx, g, S.world, wt)
  if #heroes == 0 then return end
  for _, h in ipairs(heroes) do
    local ok, err = pcall(sample_hero, ctx, g, h, doCd, doState)
    if not ok then onceErr(ctx, "sample:" .. tostring(h.heroId or "?"), tostring(err)) end
  end
end

local function reset_world()
  S.ready = true
  S.epoch = S.epoch + 1
  S.elapsed = 0
  S.nextPoll = 0
  S.nextCd = 0
  S.nextBeat = 0
  S.nextState = 0
  S.world = nil
  S.lastSub = {}
  S.lastActive = {}
  S.lastHeroSig = {}
  S.errLogged = {}
  S.errCount = 0
  S.timeType = nil
  S.timeChecked = false
  S.hasU = false
  S.lastU = nil
  S.realElapsed = 0
end

function mod.on_start(ctx)
  log(ctx, "START v" .. VERSION .. " poll=" .. OPTIONS.pollInterval .. " cdPoll=" .. OPTIONS.cdInterval .. " heartbeat=" .. OPTIONS.heartbeatInterval)
end

function mod.on_tick(ctx, dt)
  local d = tonumber(dt) or 0
  if d < 0 then d = 0 end
  S.elapsed = S.elapsed + d
  local ok, ready = pcall(ctx.world_ready)
  if not (ok and ready) then
    if S.ready then log(ctx, "WORLD ended"); S.ready = false; S.world = nil end
    return
  end
  local g = ctx.game
  if not S.ready then
    reset_world()
    log(ctx, "WORLD ready epoch=" .. tostring(S.epoch))
    check_time_api(ctx, g)
    return
  end
  -- Prefer unscaled wall time for both the clock and the scheduler. If
  -- unscaledTime is unavailable, fall back to dt-accumulated wall (and say so
  -- through the absence of u= on log lines).
  if S.hasU then
    local uNow = read_unscaled(g)
    if uNow ~= nil then
      local du = uNow - S.lastU
      if du >= 0 then S.realElapsed = S.realElapsed + du end
      S.lastU = uNow
    else
      S.hasU = false
      S.realElapsed = S.elapsed
    end
  else
    S.realElapsed = S.elapsed
  end
  local now = S.hasU and S.realElapsed or S.elapsed
  if now >= S.nextPoll then
    S.nextPoll = now + OPTIONS.pollInterval
    local doCd = now >= S.nextCd
    if doCd then S.nextCd = now + OPTIONS.cdInterval end
    local doState = now >= S.nextState
    if doState then S.nextState = now + OPTIONS.stateInterval end
    local okS, err = pcall(sample, ctx, g, doCd, doState)
    if not okS then onceErr(ctx, "sample", tostring(err)) end
  end
  if now >= S.nextBeat then
    S.nextBeat = now + OPTIONS.heartbeatInterval
    timed(ctx, g, "HB")
  end
end

function mod.on_stop(ctx)
  log(ctx, "STOP v" .. VERSION)
end

return mod
