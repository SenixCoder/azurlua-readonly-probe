--[[
  AzurLua Readonly Probe
  ----------------------
  A read-only instrumentation mod for AzurLua / AzurLua SafeRadar.

  It logs:
    * CFG    static skill timeline data from SkillConfigManager
    * RT     every SubSkillPlayer snapshot (runtime state)
    * RT-CUR the active SubSkillPlayer (m_currentSubSkillPlayer)
    * RT-INFO / RTCLIP / WATCH / RT-ERR diagnostics

  The probe never writes to game objects, never calls gameplay actions, and
  never reads or modifies game files. It only uses the AzurLua Lua API to
  read objects that the game already exposes.

  Designed to stay useful when new heroes / special mechanics are added:
    * no hero ids or skill ids are hardcoded
    * all runtime subplayers, including extra/derived skill ids, are logged
    * the same code path works for normal, charged, follow-up and special states
    * log lines are self-describing so offline scripts can filter by hero,
      skill, time window, cur/sub, or map source

  License: MIT (see LICENSE)
  Version: 0.2.0
  Tested API: AzurLua 1 / AzurLuaHost 0.2.x, AzurLua_SafeRadar mod loader
]]

local mod = {}

local VERSION = "0.2.0"

-- All user-facing tuning lives here. There are no local paths or machine
-- specific settings in this file.
local OPTIONS = {
  pollInterval = 0.75,    -- seconds between runtime snapshots
  dumpConfig = true,      -- log CFG static tables when config count changes
  emitClips = true,       -- log RTCLIP (usually empty; kept for future API changes)
  emitDiagnostics = true, -- log RT-DIAG once per world for unknown API paths
  maxErrors = 64,         -- cap distinct RT-ERR messages
}

local state = {
  elapsed = 0,
  ready = false,
  initialized = false,
  nextPoll = 0,
  lastConfigCount = -1,
  lastRuntimeCount = -1,
  lastRt = {},
  lastInfo = {},
  errLogged = {},
  errCount = 0,
  epoch = 0,
  inst = nil,
  world = nil,
}

local function log(ctx, msg)
  pcall(ctx.log, "PROBE " .. tostring(msg))
end

local function onceErr(ctx, key, msg)
  if state.errLogged[key] then return end
  if state.errCount >= OPTIONS.maxErrors then return end
  state.errLogged[key] = true
  state.errCount = state.errCount + 1
  log(ctx, "RT-ERR " .. tostring(key) .. " " .. tostring(msg))
end

local function pick(g, obj, names)
  if obj == nil then return nil end
  -- First try fields. In AzurLua, `g.get` works on backing fields and
  -- properties that the runtime binder exposes.
  for _, n in ipairs(names) do
    local ok, v = pcall(g.get, obj, n)
    if ok and v ~= nil then return v end
  end
  -- Then try Java/IL2CPP-style getters (get_xxx).
  for _, n in ipairs(names) do
    local ok, v = pcall(g.invoke, obj, "get_" .. n, {})
    if ok and v ~= nil then return v end
  end
  return nil
end

local function array_items(g, v)
  if v == nil then return {} end
  if type(v) == "table" then
    -- Some AzurLua builds expose lists as Lua arrays.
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
  local oke, en = pcall(g.invoke, v, "GetEnumerator", {})
  if oke and en then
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
    for i = 1, math.min(#ka, #va) do
      out[#out + 1] = { key = ka[i], value = va[i] }
    end
    if #out > 0 then return out end
  end
  if okv then
    for _, v in ipairs(array_items(g, vals)) do
      out[#out + 1] = { value = v }
    end
  end
  return out
end

local function read_sub(g, sub)
  local vals = {}
  -- Keep the field names verbatim; downstream parsers expect them.
  for _, f in ipairs({
    "m_animatedDuration",
    "m_lineDuration",
    "m_fsmDuration",
    "m_animaSpeed",
    "m_freezeDriverActive",
    "m_nonFixedUpdateFrameCount",
    "m_canUpdateMove",
  }) do
    local ok, v = pcall(g.get, sub, f)
    if ok then
      vals[#vals + 1] = f .. "=" .. tostring(v)
    else
      vals[#vals + 1] = f .. "=ERR"
    end
  end
  return table.concat(vals, " ")
end

local function reset_for_world()
  state.lastRt = {}
  state.lastInfo = {}
  state.lastConfigCount = -1
  state.lastRuntimeCount = -1
  state.initialized = false
  state.epoch = state.epoch + 1
end

-- ---------------------------------------------------------------------------
-- Static config dump
-- ---------------------------------------------------------------------------
-- API chain (verified against the shipped SDK type definitions):
--   SkillConfigManager.get_Instance()
--     .m_skillControlConfigDic : Dictionary<..., ConfigSkillControlConfig>
--   ConfigSkillControlConfig.get_unitId()
--     .get_skillControlData() : ConfigSkillControlData
--       .get_skillId()
--       .get_framePerSecond()
--       .get_skillPlayers() : ConfigArray<ConfigSkillPlayerData>
--         .get_skillId()
--         .get_frameCountDict() : ConfigArray<ConfigFrameCountData>
--           .get_key(), .get_frameCount()
--
-- One CFG line is emitted per ConfigSkillControlConfig:
--   CFG unit=101010 skill=10101010 fps=60 players=3 p0=10101010|0:215,1:10 p1=...
-- frameCountDict entries are rendered as key:frameCount pairs.
local function dump_config(ctx, g)
  if not OPTIONS.dumpConfig or state.inst == nil then return end
  local okd, dict = pcall(g.get, state.inst, "m_skillControlConfigDic")
  if not (okd and dict) then
    onceErr(ctx, "cfgdict", "m_skillControlConfigDic unavailable")
    return
  end
  local okc, cnt = pcall(g.invoke, dict, "get_Count", {})
  if not (okc and type(cnt) == "number") then cnt = -1 end
  if cnt == state.lastConfigCount then return end
  state.lastConfigCount = cnt

  local configs = array_items(g, dict)
  for _, cfg in ipairs(configs) do
    local unit = pick(g, cfg, { "unitId", "m_unitId", "heroId", "id" })
    local data = pick(g, cfg, { "skillControlData", "m_skillControlData" })
    if data == nil then
      local okv, v = pcall(g.invoke, cfg, "get_skillControlData", {})
      if okv then data = v end
    end
    if data ~= nil then
      local skillId = pick(g, data, { "skillId", "m_skillId" })
      local fps = pick(g, data, { "framePerSecond", "m_framePerSecond" })
      local players = pick(g, data, { "skillPlayers", "m_skillPlayers" })
      local pa = array_items(g, players)
      local ps = {}
      for pi, p in ipairs(pa) do
        local pid = pick(g, p, { "skillId", "m_skillId" })
        local fds = pick(g, p, { "frameCountDict", "m_frameCountDict" })
        local fa = array_items(g, fds)
        local fs = {}
        for _, fd in ipairs(fa) do
          fs[#fs + 1] = tostring(pick(g, fd, { "key", "m_key" }) or "?")
            .. ":" .. tostring(pick(g, fd, { "frameCount", "m_frameCount" }) or "?")
        end
        ps[#ps + 1] = "p" .. tostring(pi - 1) .. "=" .. tostring(pid or "?")
          .. "|" .. table.concat(fs, ",")
      end
      log(ctx, "CFG unit=" .. tostring(unit or "?")
        .. " skill=" .. tostring(skillId or "?")
        .. " fps=" .. tostring(fps or "?")
        .. " players=" .. tostring(#pa)
        .. " " .. table.concat(ps, " "))
    end
  end
  log(ctx, "CFG-INFO count=" .. tostring(cnt) .. " emitted=" .. tostring(#configs))
end

-- ---------------------------------------------------------------------------
-- Runtime snapshot
-- ---------------------------------------------------------------------------
local function read_handle(ctx, g, handle, guid, heroId, src)
  if handle == nil then
    onceErr(ctx, "noentity:" .. tostring(guid), "entity handle nil")
    return false
  end

  -- Both public property and backing-field names are tried. This is the
  -- compatibility glue that makes the probe survive minor game updates.
  local ent = pick(g, handle, { "entity", "<entity>k__BackingField" })
  if ent == nil then
    onceErr(ctx, "noent:" .. tostring(guid), "EntityHandle.entity nil")
    return false
  end
  local data = pick(g, ent, { "data", "<data>k__BackingField" })
  if data == nil then
    onceErr(ctx, "nodata:" .. tostring(guid), "entity.data nil")
    return false
  end
  local sp = pick(g, data, { "skillProperty", "<skillProperty>k__BackingField" })
  if sp == nil then
    onceErr(ctx, "nosp:" .. tostring(guid), "data.skillProperty nil")
    return false
  end

  local skills = array_items(g, pick(g, sp, { "skills", "<skills>k__BackingField" }))
  local infoKey = "info:" .. tostring(guid) .. ":" .. tostring(src)
  local infoSig = tostring(#skills) .. "/" .. tostring(heroId)
  if state.lastInfo[infoKey] ~= infoSig then
    state.lastInfo[infoKey] = infoSig
    -- A new skill list may mean a new battle / same GUID reloaded. Clear
    -- per-hero dedupe so the first state of the new session is emitted.
    local prefix = tostring(guid) .. "/"
    for k in pairs(state.lastRt) do
      if k:sub(1, #prefix) == prefix then state.lastRt[k] = nil end
    end
    log(ctx, "RT-INFO hero=" .. tostring(guid)
      .. " heroId=" .. tostring(heroId)
      .. " src=" .. tostring(src)
      .. " skills=" .. tostring(#skills))
  end

  for _, skill in ipairs(skills) do
    local spl = pick(g, skill, { "skillPlayer", "<skillPlayer>k__BackingField" })
    if spl ~= nil then
      local sidx = pick(g, spl, { "skillIndex", "m_skillIndex" })
      local cur = pick(g, spl, { "currentSubSkillIndex", "m_currentSubSkillIndex" })
      local cnt = pick(g, spl, { "subSkillCount", "m_subSkillCount" })
      local scd = pick(g, spl, { "m_skillControlData" })
      local skillId = nil
      if scd ~= nil then skillId = pick(g, scd, { "skillId" }) end

      if OPTIONS.emitClips then
        local clips = array_items(g, pick(g, spl, { "m_ClipNames", "clipNames" }))
        local ck = tostring(guid) .. "/clip/" .. tostring(sidx)
        local csig = table.concat(clips, ",")
        if state.lastRt[ck] ~= csig then
          state.lastRt[ck] = csig
          log(ctx, "RTCLIP hero=" .. tostring(guid)
            .. " heroId=" .. tostring(heroId)
            .. " skillIdx=" .. tostring(sidx)
            .. " skillId=" .. tostring(skillId)
            .. " clips=" .. csig)
        end
      end

      -- Two maps exist in SkillPlayer. They may contain the same key with
      -- different rows, so keep both and tag the source with map=idx/id.
      local mp = pick(g, spl, { "m_Index2SubSkillPlayerMap", "index2SubSkillPlayerMap" })
      local mp2 = pick(g, spl, { "m_ID2SubSkillPlayerMap", "id2SubSkillPlayerMap" })
      local entries = {}
      for _, kv in ipairs(dict_items(g, mp)) do
        entries[#entries + 1] = { key = kv.key, value = kv.value, map = "idx" }
      end
      for _, kv in ipairs(dict_items(g, mp2)) do
        entries[#entries + 1] = { key = kv.key, value = kv.value, map = "id" }
      end

      local curSub = pick(g, spl, { "m_currentSubSkillPlayer", "currentSubSkillPlayer", "subSkillPlayer" })
      if #entries == 0 and curSub ~= nil then
        entries = { { key = "CURRENT", value = curSub, map = "cur" } }
      end

      for _, e in ipairs(entries) do
        local sig = read_sub(g, e.value)
        local k = tostring(guid) .. "/rt/" .. tostring(sidx) .. "/" .. e.map .. "/" .. tostring(e.key)
        if state.lastRt[k] ~= sig then
          state.lastRt[k] = sig
          log(ctx, "RT hero=" .. tostring(guid)
            .. " heroId=" .. tostring(heroId)
            .. " skillIdx=" .. tostring(sidx)
            .. " skillId=" .. tostring(skillId)
            .. " sub=" .. tostring(e.key)
            .. " cur=" .. tostring(cur)
            .. " cnt=" .. tostring(cnt)
            .. " map=" .. e.map
            .. " " .. sig)
        end
      end

      -- Snapshot of the currently active subplayer. Downstream analysis uses
      -- rows where sub == cur from the RT stream, not map keys alone.
      if curSub ~= nil then
        local sig = read_sub(g, curSub)
        local k = tostring(guid) .. "/cur/" .. tostring(sidx)
        if state.lastRt[k] ~= sig then
          state.lastRt[k] = sig
          log(ctx, "RT-CUR hero=" .. tostring(guid)
            .. " heroId=" .. tostring(heroId)
            .. " skillIdx=" .. tostring(sidx)
            .. " skillId=" .. tostring(skillId)
            .. " sub=" .. tostring(cur)
            .. " cur=" .. tostring(cur)
            .. " map=cur"
            .. " " .. sig)
        end
      end
    end
  end
  return true
end

local function read_hero(ctx, g, hd, guid)
  local heroCfg = pick(g, hd, { "heroConfig", "<heroConfig>k__BackingField" })
  local heroId = nil
  if heroCfg ~= nil then
    heroId = pick(g, heroCfg, { "heroId", "id", "heroConfigId", "ID" })
  end
  local pidx = pick(g, hd, { "playerIndex", "<playerIndex>k__BackingField" })
  local handle = pick(g, hd, { "m_entity", "<m_entity>k__BackingField", "entity" })
  if handle == nil then
    onceErr(ctx, "noentity:" .. tostring(guid), "hero entity handle nil (HeroManager route)")
    return false
  end
  return read_handle(ctx, g, handle, guid, heroId, "HeroManager#" .. tostring(pidx))
end

local function player_formation_snapshot(ctx, g, world, wt)
  local names = {
    "playerMgr", "<playerMgr>k__BackingField", "m_playerMgr",
    "playerManager", "<playerManager>k__BackingField", "m_playerManager",
    "PlayerManager", "PlayerMgr", "<PlayerManager>k__BackingField",
    "<PlayerMgr>k__BackingField", "_playerMgr", "_playerManager",
  }
  local pm = pick(g, world, names)
  if pm == nil then pm = pick(g, wt, names) end
  if pm == nil then
    for _, m in ipairs({ "get_playerMgr", "get_PlayerMgr", "get_playerManager", "get_PlayerManager" }) do
      local ok, v = pcall(g.invoke, world, m, {})
      if ok and v ~= nil then pm = v; break end
      ok, v = pcall(g.invoke, wt, m, {})
      if ok and v ~= nil then pm = v; break end
    end
  end

  if pm == nil then
    if OPTIONS.emitDiagnostics then
      onceErr(ctx, "noplayermgr", "playerMgr nil on world and type")
    end
    return 0
  end

  local md = pick(g, pm, { "myPlayerData", "<myPlayerData>k__BackingField" })
  if md == nil then
    local pdc = pick(g, pm, { "m_PlayerDataCenter", "<m_PlayerDataCenter>k__BackingField", "playerDataCenter" })
    if pdc ~= nil then md = pick(g, pdc, { "myPlayerData", "<myPlayerData>k__BackingField" }) end
  end
  if md == nil then
    local ok, v = pcall(g.invoke, pm, "get_myPlayerData", {})
    if ok and v ~= nil then md = v end
  end
  if md == nil then
    onceErr(ctx, "nomyplayerdata", "myPlayerData nil")
    return 0
  end

  local fhDict = pick(g, md, { "formationHeroes", "<formationHeroes>k__BackingField" })
  local fhs = dict_items(g, fhDict)
  if #fhs == 0 then
    local ok, v = pcall(g.invoke, md, "GetFormationHero", {})
    if ok and v ~= nil then fhs = { { key = 0, value = v } } end
  end
  if #fhs == 0 then
    local ok, v = pcall(g.invoke, md, "GetHeroEntity", {})
    if ok and v ~= nil then
      if read_handle(ctx, g, v, "myPlayerData", "?", "GetHeroEntity") then return 1 end
    end
  end

  local n = 0
  for _, kv in ipairs(fhs) do
    local fh = kv.value
    local cd = pick(g, fh, { "createData", "<createData>k__BackingField" })
    local hguid = cd and pick(g, cd, { "heroGuid" }) or nil
    local hcfg = cd and pick(g, cd, { "heroConfigId" }) or nil
    local idx = pick(g, fh, { "index", "<index>k__BackingField" }) or kv.key
    local handle = nil
    local okv, v = pcall(g.invoke, fh, "GetHeroEntity", {})
    if okv and v ~= nil then handle = v end
    if handle == nil then
      handle = pick(g, fh, { "heroEntity", "<heroEntity>k__BackingField", "m_entity" })
    end
    if handle ~= nil then
      if read_handle(ctx, g, handle, hguid or ("formation:" .. tostring(idx)), hcfg, "formation#" .. tostring(idx)) then
        n = n + 1
      end
    else
      onceErr(ctx, "fhnoentity:" .. tostring(idx),
        "FormationHero.GetHeroEntity nil heroGuid=" .. tostring(hguid) .. " heroConfigId=" .. tostring(hcfg))
    end
  end
  return n
end

local function runtime_snapshot(ctx, g)
  local okA, wt = pcall(g.find, "Lens.Gameplay.Modules.Azur", "AzurWorld")
  if not (okA and wt) then
    onceErr(ctx, "noworldtype", "AzurWorld type not found")
    return
  end
  local okI, world = pcall(g.invoke, wt, "get_Instance", {})
  if not (okI and world) then
    onceErr(ctx, "noworldinst", "AzurWorld get_Instance failed: " .. tostring(world))
    return
  end
  state.world = world

  local formed = 0
  local okP, res = pcall(player_formation_snapshot, ctx, g, world, wt)
  if okP then formed = tonumber(res) or 0 else onceErr(ctx, "playerroute", tostring(res)) end
  if formed > 0 then return end

  -- Fallback for older builds: HeroManager route.
  local hm = pick(g, world, { "heroMgr", "<heroMgr>k__BackingField", "m_heroMgr" })
  if hm == nil then hm = pick(g, wt, { "heroMgr", "<heroMgr>k__BackingField", "m_heroMgr" }) end
  if hm == nil then
    onceErr(ctx, "noheromgr", "heroMgr nil on world and type")
    return
  end
  local heroSources = {}
  for _, m in ipairs({ "GetHero", "GetNormalHero", "GetNormalHeroNOGC" }) do
    local okH, v = pcall(g.invoke, hm, m, {})
    if okH and v ~= nil then heroSources[#heroSources + 1] = v; break end
  end
  for _, f in ipairs({ "m_tmpHeros", "<m_tmpHeros>k__BackingField", "m_previewHeroList" }) do
    local v = pick(g, hm, { f })
    if v ~= nil then heroSources[#heroSources + 1] = v end
  end
  local heroes = {}
  local seen = {}
  for _, src in ipairs(heroSources) do
    for _, kv in ipairs(dict_items(g, src)) do
      local hd = kv.value
      local guid = pick(g, hd, { "guid", "<guid>k__BackingField", "playerIndex" }) or kv.key
      local k = tostring(guid) .. ":" .. tostring(hd)
      if not seen[k] then
        seen[k] = true
        heroes[#heroes + 1] = { value = hd, key = guid }
      end
    end
  end
  for _, kv in ipairs(heroes) do
    local okR, err = pcall(read_hero, ctx, g, kv.value, kv.key)
    if not okR then onceErr(ctx, "heroerr:" .. tostring(kv.key), tostring(err)) end
  end

  -- Last resort: BattleManager entity dictionaries.
  local okBT, bt = pcall(g.find, "Lens.Gameplay.Modules.BigWorld", "BattleManager")
  if okBT and bt then
    local okBI, bm = pcall(g.invoke, bt, "get_Instance", {})
    if okBI and bm then
      for _, f in ipairs({ "battleFieldEntityDic", "kiBoFieldEntityDic" }) do
        local d = pick(g, bm, { f })
        for _, kv in ipairs(dict_items(g, d)) do
          if kv.value ~= nil then
            pcall(read_handle, ctx, g, kv.value, "battle:" .. tostring(kv.key), "?", "BattleManager:" .. f)
          end
        end
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Mod lifecycle
-- ---------------------------------------------------------------------------
function mod.on_start(ctx)
  log(ctx, "start-v" .. VERSION)
end

function mod.on_tick(ctx, dt)
  state.elapsed = state.elapsed + (dt or 0)
  local ok, ready = pcall(ctx.world_ready)
  if not (ok and ready) then
    state.ready = false
    return
  end

  local g = ctx.game
  if not state.ready then
    -- A new battle / world entry. Reset all dedupe state so the first
    -- snapshot and first static table of the new session are emitted.
    state.ready = true
    reset_for_world()
    log(ctx, "WORLD ready epoch=" .. tostring(state.epoch))
    local okT, mgrType = pcall(g.find, "Lens.Gameplay.Modules.BigWorld", "SkillConfigManager")
    if okT and mgrType then
      local oki, inst = pcall(g.invoke, mgrType, "get_Instance", {})
      if oki and inst then state.inst = inst end
    end
    if state.inst ~= nil then dump_config(ctx, g) end
    return
  end

  if state.elapsed < state.nextPoll then return end
  state.nextPoll = state.elapsed + OPTIONS.pollInterval

  if state.inst ~= nil then
    local okd, dict = pcall(g.get, state.inst, "m_skillControlConfigDic")
    if okd and dict then
      local okc, cnt = pcall(g.invoke, dict, "get_Count", {})
      if okc and type(cnt) == "number" then
        if cnt ~= state.lastRuntimeCount then
          state.lastRuntimeCount = cnt
          log(ctx, "WATCH count=" .. tostring(cnt))
        end
        if cnt ~= state.lastConfigCount then dump_config(ctx, g) end
      end
    end
  end

  local okr, err = pcall(runtime_snapshot, ctx, g)
  if not okr then onceErr(ctx, "snapshot", tostring(err)) end
end

function mod.on_stop(ctx)
  log(ctx, "stop-v" .. VERSION)
end

return mod
