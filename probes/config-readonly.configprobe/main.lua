--[[
  AzurLua Read-only Skill Config Probe (experimental, route B)
  ------------------------------------------------------------
  Companion to azurlua-readonly-probe v0.2.0. It does NOT replace it.
  It enumerates the config dictionaries of SkillConfigManager and the
  config tables reachable from already-loaded runtime hero/skill objects.

  Output (every line starts with "PROBE "):
    CFGPROBE start-v0.1.0 / CFGPROBE WORLD epoch=N
    CFG-DICT   dict name / count / declared key+value type
    CFG2       ConfigSkillControlConfig (unit, skill, fps, players/frameCounts)
    CFG-ANIM   ConfigSkillAnimation (skillId, subSkillId, stateName) per resource map
    CFG-RES    per-skill resource-map summary (timeline/effect/bullet/graph counts)
    CFG-BULLET ConfigBulletConfig selected getters
    CFG-ELEM   element configs read through ConfigInterfaceHelper.ReadAsInterface
    CFG-SKILL  runtime Skill -> TDSkill / TDSkillsubLogic (cooldowns, SP, tags, ...)
    CFG-SUB    a SubSkillPlayer was discovered
    CFG-BEH    ISkillBehavior instances (start/end frames, behavior type, typed m_data)
    CFG-BEHDATA IConfigSkillBehaviorData entries (elementList, behavior frame data)
    RT-ELEM    active BaseElement list on a hero (realConfig / m_buffConfig values)
    CFG-ERR    deduplicated diagnostics (key + message)

  READ-ONLY: only g.get / g.invoke getters, enumerators and g.find are used.
  No g.set, no gameplay calls, no game files touched. Never install this
  folder into the game directory automatically; the lead / user deploys it.

  Safety: AzurLuaHost aborts a Lua callback after a 100 ms budget. Work is
  therefore sliced into small steps (one control config / bullet / element /
  behavior per step) and bounded by OPTIONS.tickBudget (or a fallback step
  count when os.clock is unavailable). Cursors and the work queue survive
  across ticks.

  License: MIT (same as azurlua-readonly-probe)
  Version: 0.3.0 (experimental; 2026-12-18, after the true v0.2.0 run)

  v0.3.0 changes after the pid-30544 run:
    * rescan-on-growth: control / bullets / elements are re-scanned when the
      dict count grows after the first pass (v0.2 stopped at 297/304, 187/196,
      70/152). Rescan restarts the enumerator; content dedupe keeps it idempotent.
    * CFG-ELEM: ReadAsInterface / ParseToElement fail with
      "Method signature unavailable: <name>" (overloaded methods taking structs).
      Diagnostics now use ConfigObject.get_runtimeType() (lowercase!), report the
      concrete Azur.Core.MMap.ConfigT* class, try a pointer-backed MMap view
      (g.find + .ctor + set_pointerOffset) on a few entries, and try the
      UObjectId overloads of ReadAsInterface/ParseToElement using UObjectIds
      collected from ConfigResourceMap.get_elements(). A g.methods() dump is
      added to see whether an overload descriptor is callable.
    * diagIface is reset per world; empty formation slots no longer log
      fhnoentity noise; CFG-DONE adds viaView/viaUid.

  v0.2.0 changes after the first real run (23:38-23:40, log
  azlua-11384-configprobe.log):
    * Config cursors are created lazily and re-created on enumeration
      failure. Reason: the v0.1.0 enumerators were starved by the CFG-BEH
      priority queue for ~29-59 s; meanwhile the game loaded more configs
      (m_skillControlConfigDic 598->605, m_bullets 290->291, ...), which
      invalidates a .NET Dictionary enumerator. Result was CFG2=0,
      CFG-ANIM=0, CFG-BULLET=0 and (epoch 2) CFG-ELEM=0.
    * Config scans run BEFORE the runtime/behavior queue, so CFG2 / CFG-ANIM /
      CFG-BULLET / CFG-ELEM are emitted in the first seconds.
    * process_control/process_bullet/process_element dedupe by content key so
      a re-created cursor can safely restart from index 0.
    * m_skillBehaviorData was all-zero in the real run (11,923 rows, every
      field 0/empty); CFG-BEHDATA is now off by default (scanBehaviorData=false).
    * CFG-BEH is deduped by (heroId, skillId, type, track, start, end, idx):
      the idx-map and id-map both point at the same subplayer, so v0.1.0
      emitted the same behavior twice; real run 11,923 rows -> ~6k unique.
    * `cdTime` was garbage (-1797521792 / -1797521920, uninitialized MyFloat
      read); removed. `cdNow` works (seconds; lg.coolDown is ms).
    * CFG-ELEM diagnostics: log whether ConfigInterfaceHelper was found and the
      real ReadAsInterface error; try ElementRuntimeTypeMap.ParseToElement as a
      fallback source of typed MMap config; print ConfigObject runtime type.
]]

local mod = {}

local VERSION = "0.3.0"

-- All tuning lives here. Keep tickBudget well below the 100 ms hard limit.
local OPTIONS = {
  pollInterval = 1.0,           -- seconds between runtime discovery scans
  tickBudget = 0.030,           -- CPU seconds of config work per on_tick (os.clock)
  fallbackStepsPerTick = 4,     -- used when os.clock is unavailable
  rescanInterval = 4.0,         -- seconds between rescan-on-growth checks
  maxElemUids = 64,             -- UObjectIds collected from get_elements() for the UID-overload probe
  maxControls = 1200,           -- cap for CFG2 dump (0 = unlimited)
  maxBullets = 300,             -- cap for m_bullets dump (0 = unlimited)
  maxElements = 600,            -- cap for m_elementParamDic dump (0 = unlimited)
  scanControl = true,
  scanBullets = true,
  scanElements = true,
  scanAnimations = true,
  scanSkills = true,
  scanBehaviors = true,
  scanBehaviorData = false,     -- v0.1.0 real run: m_skillBehaviorData values were all zero
  dedupeBehavior = true,        -- skip idx/id map duplicates of the same behavior
  scanRuntimeElements = true,
  maxActiveElementsPerHero = 16,
  maxListItems = 12,
  maxErrors = 80,
  verbose = false,
}

-- Declared value types from azurSDK 1.0.2 (see SDK-FIELD-MAP in README/report).
local DICTS = {
  { name = "m_skillControlConfigDic", key = "int",  value = "ConfigSkillControlConfig" },
  { name = "m_bullets",               key = "uint", value = "ConfigBulletConfig" },
  { name = "m_elementParamDic",       key = "int",  value = "ConfigObject" },
  { name = "m_storedSkillList",       key = "long", value = "ConfigSkillControlConfig" },
  { name = "m_storedBulletList",      key = "long", value = "ConfigBulletConfig" },
  { name = "m_storedElementList",     key = "long", value = "ConfigObject" },
}

-- EElementType declaration order (azurSDK 1.0.2). Used only as a fallback
-- when the runtime type name is not available; raw enum value is always logged
-- separately as etype. Order can change between game builds.
local ELEMENT_TYPE_ORDER = {
  "None", "DamageElement", "ChangePropertyElement", "EffectElement",
  "ControlElement", "TriggerElement", "ImmuneElement", "ShieldElement",
  "BuffElement", "SpElement", "FreezeFrameElement", "FxElement",
  "SummonElement", "SpecialElement", "LayerControlElement", "StackElement",
  "ConsumePackElement", "DisplacementElement", "SwitchSkillIndexElement",
  "LockHpElement", "ChangeLockTargetElement", "ChangeKiBoVersusCostElement",
  "ChangeBreak", "ConditionalSelectionElement", "PetHensin",
  "ForceChangeHeroElement", "ChangeMonsterThreat", "AccumulatedHit",
  "Stealth", "Revive", "Area", "TrackGroupSelectElement", "DotDamageElement",
  "PartyState", "ArenaControlElement", "AccumulatedConsume", "ShieldBarElement",
  "LocalStaggerElement", "AccumulatedBloodChange", "ClearBloodDecayCount",
  "BoardCastElement", "WeatherControlElement", "GuideMoveElement",
  "LinkElement", "ChangeMaterialParams", "PauseSkillCD",
}
local ETYPE_NAME = {}
for i, n in ipairs(ELEMENT_TYPE_ORDER) do ETYPE_NAME[i - 1] = n end

local ELEMENT_COMMON = {
  "elementConfigId", "elementName", "describe", "elementIndex", "elementType",
  "stateType", "areaType", "maxCount", "isLasting", "combineType",
  "combineNumber", "mutuallyExclusiveId", "exitBattleClear", "autoGenerateTags",
  "snapshot", "clearType", "executeTargetType", "inheritType", "kiBoApplyType",
  "groupGuid",
}
local ELEMENT_EXTRA = {
  damage = {
    "damageType", "damageElementalType", "physicalRatio", "magicRatio",
    "armerPenetration", "magicPenetration", "elementCalFactor",
    "weakBreakDamageRate", "hitType", "rebound", "leech", "mercy",
    "ignoreDamageEvent", "burstId", "healUp", "recoverSP", "petRecoverSP",
    "recoverInterval", "interruptPriority", "knockBackId", "knockBackForce",
    "damageEffectHeight", "fxRandomID", "minimunHpValue", "limitHeight",
    "displacementRotation", "rotateType", "rotateOffset", "isModifyKnockBackConfig",
    "useOneBreak", "useCountermeasures", "collectionDamage", "setAttackerToSelf",
    "isLimitHeight", "entityRotateType", "damageMinimunValueType",
  },
  dot = {
    "dotType", "dotTimeType", "time", "timeInterval", "executeCount",
    "endDamageFunctionId", "damageType", "damageElementalType",
    "physicalRatio", "magicRatio", "elementCalFactor", "weakBreakDamageRate",
    "healUp", "recoverSP", "burstId", "minimunHpValue",
  },
  buff = {
    "inherit", "time", "frequencyType", "frequency", "pauseWhenExecutorLeave",
    "injectElementList", "notDelElementList",
  },
  control = {
    "eControlPreset", "eControlType", "animationType", "frequency", "frozenHit",
    "frozenShake", "noFrozenShader", "frozenCd", "frozenFadeEnable",
    "useDefaultFrozen",
  },
  sp = {
    "cdRecoveryType", "recoverTagType", "petShareType", "shareType",
    "mainPetShareType", "switchEnergyPointType", "recoverType", "slot",
    "stopSharing", "enhanceable",
  },
  effect = {
    "effectElementType", "outPut_1", "outPut_2", "outPut_3", "outPut_4",
    "outPut_5", "outPut_6", "outPut_7",
  },
  stack = {
    "stackTextCount", "additionalHitRefreshTime", "hasAdditionalHit", "inherit",
  },
  freeze = {
    "freezeFrameCount", "interpolateFrameCount", "freezeBullet", "freezeEffect",
    "freezeSourceffect", "freezeTarget", "freezeHitEffect", "freezeSource",
    "freezeSourceIgnoreGlobalScale", "freezeTargetIgnoreGlobalScale",
    "freezeHitRotateType",
  },
  pause = { "duration" },
  area = {
    "ShapeType", "Radius", "Height", "Duration", "CheckInterval", "TargetType",
    "InjectOnEnter", "OnGround", "FollowWithY", "FollowWithXZ",
  },
  trigger = {
    "triggerType", "triggerFrequency", "triggerIntervalTimes", "triggerParam1",
    "triggerParam2", "triggerTargetParam1", "triggerTargetParam2", "duration",
    "timeExeFirstFrame", "triggerInv", "sustainElement",
  },
  shield = {
    "calculateType", "combineMaxShieldFuncId", "interruptionLevel", "teamShield",
    "showShield",
  },
}

local BULLET_GETTERS = {
  "bulletId", "bulletType", "bulletMoveType", "bulletTargetType",
  "bulletFilterType", "bulletRotateTargetType", "bulletTransformTargetType",
  "bulletCollisionState", "bulletCollisionType", "speedType", "angularSpeedType",
  "speed", "angularSpeed", "radius", "innerRadius", "height", "angle",
  "effectDuration", "damageEffectId", "repeatCount", "repeatTime",
  "repeatObstacleTime", "collision", "preCollision", "followMainControl",
  "baseShooter", "canBeRebound", "reboundSkillId", "reboundSubSkillId",
  "prefabPath", "effectPlaySpeed", "visualLerpTime", "maxTransformDistance",
  "captureDistance", "parabolaHeight", "minParabolaHeight", "g",
}

-- Config.*BehaviorData getters that are useful for mechanics/timings. A
-- getter that does not exist on the concrete type simply returns nil and is
-- skipped. Names are kept verbatim so the log is self-describing.
local BEHAVIOR_GETTERS = {
  -- base SkillBehaviorData
  "behaviorIndexStr", "elementList", "targetExecutionEnvironment",
  "behaviorGroupId", "timelineGroupIndex", "behaviorIndex", "startFrame",
  "frameCount", "independentSkillGroup", "isMainControlBehavior",
  "isFormationControlBehavior", "independentUse", "runOnRemote",
  -- animation (ConfigAnimationBehaviorData)
  "selectedStateName", "aniStartFrame", "aniEndFrame", "aniLength",
  "aniPlaySpeed", "layerIndex", "loop", "segmentedAnimation", "useBlendTree",
  "isPartsAnimation", "lastLayerIndex", "fadeTime", "defaultAniLength",
  -- timeline
  "timelinePath", "showUI", "crossFadeTime", "resetWhenEnd", "cameraSmooth",
  "followParent", "defaultDistance", "defaultX", "defaultY",
  -- effect / fx
  "effect", "effectType", "effectBindTarget", "effectStartFrame",
  "playSpeedRatio", "preloadCnt", "timelineEffect", "onGround", "useRaycast",
  "exitEffect", "ignoreEntityFade", "setTarget", "useBindBone", "autoUpdate",
  -- bullets
  "shootTemplateIds", "damageEffectId",
  -- special state / charging / move
  "specialState", "specialStateType", "exitBlendTime", "increaseSpeed",
  "delayTime", "decreaseSpeed", "minChargeProcess", "moveSpeed",
  "moveSpeedSharpness", "canMove", "canRotate", "forwardMove", "autoMove",
  "rotationAngleSpeed",
  -- boardcast / summon / buff-like
  "boardCastType", "eventType", "eventID", "value", "boolValue", "stringValue",
  "summonUnitId", "summonCount", "summonLifeTime", "dieStateName", "effectPath",
  "mediaPackName", "frequency", "time", "frequencyType", "injectElementList",
  "notDelElementList", "frozenCd", "eControlType", "eControlPreset",
  "animationType", "dodgeHitRecoverTime", "injectType", "lockType", "size",
  "keyFrameDatas",
}
local BEHAVIOR_LIST_GETTERS = {
  elementList = true, injectElementList = true, notDelElementList = true,
  shootTemplateIds = true,
}

local ELEMENT_EFFECT_GETTERS = {
  "path", "bindPoint", "audioPackName", "mediaPackName", "unitId", "layer",
  "duration", "playSpeedRatio", "isBindBones", "effectBindType",
  "effectScaleType", "rotateType", "hideFadeType", "retrigger",
  "ownDeadRemove", "freezeRotX", "freezeRotY", "freezeRotZ",
}

local state = {}

local function reset_state()
  state.elapsed = 0
  state.ready = false
  state.epoch = 0
  state.nextPoll = 0
  state.inst = nil
  state.world = nil
  state.worldType = nil
  state.errLogged = {}
  state.errCount = 0
  state.lastDict = {}
  state.mgrErrLogged = false
  state.cfgHelper = nil
  state.scansStarted = false
  state.control = nil
  state.bullets = nil
  state.elements = nil
  state.controlN = 0
  state.bulletN = 0
  state.elementN = 0
  state.animN = 0
  state.skillN = 0
  state.subDone = 0
  state.doneEmitted = false
  state.pri = {}
  state.seenAnim = {}
  state.seenSkill = {}
  state.seenSub = {}
  state.queuedSub = {}
  state.seenCtrl = {}
  state.seenBullet = {}
  state.seenElem = {}
  state.seenBeh = {}
  state.elemVia = { iface = 0, erm = 0, raw = 0, view = 0, uid = 0 }
  state.ermType = nil
  state.diagLogged = {}
  state.diagIface = nil
  state.elemUids = {}
  state.uidTried = false
  state.viewTries = 0
  state.viewWorks = nil
  state.viewErrLogged = nil
  state.methodsLogged = false
  state.lastScanDict = nil
  state.nextRescan = 0
  state.heroSig = {}
  state.heroes = {}
  state.seenActive = {}
  state.refElem = {}
  state.animsByUnit = {}
end

-- ---------------------------------------------------------------------------
-- Logging / tiny helpers
-- ---------------------------------------------------------------------------
local function sanitize(v)
  local s = tostring(v)
  s = s:gsub("[%s%c]+", "_")
  s = s:gsub("=", "~")
  if #s > 200 then s = s:sub(1, 200) end
  return s
end

local function log(ctx, msg)
  pcall(ctx.log, "PROBE " .. tostring(msg))
end

local function onceErr(ctx, key, msg)
  if state.errLogged[key] then return end
  if state.errCount >= OPTIONS.maxErrors then return end
  state.errLogged[key] = true
  state.errCount = state.errCount + 1
  log(ctx, "CFG-ERR " .. key .. " " .. sanitize(msg))
end

local function fmt(g, v)
  if v == nil then return nil end
  local t = type(v)
  if t == "boolean" then return v and "true" or "false" end
  if t == "number" then
    if v == math.floor(v) and math.abs(v) < 1e15 then
      return string.format("%d", v)
    end
    return tostring(v)
  end
  if t == "string" then return sanitize(v) end
  return nil
end

local function any_text(g, v)
  if v == nil then return nil end
  local t = type(v)
  if t == "string" then return v end
  if t == "number" or t == "boolean" then return tostring(v) end
  local ok, s = pcall(g.invoke, v, "ToString", {})
  if ok and type(s) == "string" then return s end
  local s2 = tostring(v)
  if type(s2) == "string" and s2 ~= "" and not s2:find("userdata") and not s2:find("managed object") then
    return s2
  end
  return nil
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

local function count_of(g, v)
  if v == nil then return nil end
  local ok, n = pcall(g.invoke, v, "get_Count", {})
  if ok and type(n) == "number" then return n end
  ok, n = pcall(g.invoke, v, "get_Length", {})
  if ok and type(n) == "number" then return n end
  return nil
end

local function array_items(g, v)
  local out = {}
  if v == nil then return out end
  if type(v) == "table" then
    for _, x in ipairs(v) do out[#out + 1] = x end
    if #out > 0 then return out end
  end
  local n = count_of(g, v)
  if n == nil then return out end
  local oke, en = pcall(g.invoke, v, "GetEnumerator", {})
  if oke and en ~= nil then
    for _ = 1, n + 3 do
      local okm, more = pcall(g.invoke, en, "MoveNext", {})
      if not (okm and more) then break end
      local okc, x = pcall(g.invoke, en, "get_Current", {})
      if okc and x ~= nil then out[#out + 1] = x end
    end
    return out
  end
  -- Last resort: 0-based indexer (reported unavailable for ConfigArray).
  if n > 0 and n <= 2000 then
    for i = 0, n - 1 do
      local oki, x = pcall(g.invoke, v, "get_Item", { i })
      if not oki then break end
      out[#out + 1] = x
    end
  end
  return out
end

local function list_str(g, arr, maxN)
  local parts = {}
  local cap = maxN or OPTIONS.maxListItems
  for i = 1, math.min(#arr, cap) do
    local s = any_text(g, arr[i])
    if s then parts[#parts + 1] = sanitize(s) end
  end
  if #arr > cap then parts[#parts + 1] = "..." end
  return table.concat(parts, ",")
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

-- Values-only cursor for Dictionary<,>: the previously verified read path is
-- dict.get_Values() -> ValueCollection.GetEnumerator() -> MoveNext/get_Current.
-- (Dictionary.get_Item / manager GetXxx(int) were reported "Method signature
-- unavailable" in AzurLua, so we never rely on them here.)
local function new_values_cursor(g, dict)
  if dict == nil then return nil end
  local ok, vals = pcall(g.invoke, dict, "get_Values", {})
  if not (ok and vals ~= nil) then return nil end
  local oke, en = pcall(g.invoke, vals, "GetEnumerator", {})
  if not (oke and en ~= nil) then return nil end
  return { en = en, n = 0, done = false }
end

local function cursor_next(g, cur)
  if cur == nil or cur.done then return nil end
  local ok, more = pcall(g.invoke, cur.en, "MoveNext", {})
  if not (ok and more) then cur.done = true; return nil end
  local okc, v = pcall(g.invoke, cur.en, "get_Current", {})
  if not (okc and v ~= nil) then cur.done = true; return nil end
  cur.n = cur.n + 1
  return v
end

-- v0.2.0: dictionary values cursor for the *config* scans. The game may load
-- more entries while a cursor is parked; a .NET Dictionary enumerator then
-- throws on MoveNext ("collection was modified"). Handled here: log the real
-- error once, re-create the enumerator from the dictionary and restart; the
-- process_control / process_bullet / process_element functions dedupe by
-- content key so restarted entries are not emitted twice.
local function make_scan_cursor(name, dict)
  return { name = name, dict = dict, en = nil, n = 0, restarts = 0, done = false, errLogged = false }
end

local function scan_cursor_next(ctx, g, cur)
  if cur == nil or cur.done then return nil end
  if cur.dict == nil then cur.done = true; return nil end
  for _ = 1, 4 do
    if cur.en == nil then
      local c = new_values_cursor(g, cur.dict)
      if c == nil then cur.done = true; return nil end
      cur.en = c.en
    end
    local ok, more = pcall(g.invoke, cur.en, "MoveNext", {})
    if not ok then
      if not cur.errLogged then
        cur.errLogged = true
        onceErr(ctx, "cursor:" .. cur.name, "MoveNext failed (dictionary changed?), restart: " .. tostring(more))
      end
      if cur.restarts >= 4 then
        cur.done = true
        onceErr(ctx, "cursor:" .. cur.name .. ":giveup", tostring(more))
        return nil
      end
      cur.restarts = cur.restarts + 1
      cur.en = nil
    elseif not more then
      cur.done = true
      return nil
    else
      local okc, v = pcall(g.invoke, cur.en, "get_Current", {})
      if okc and v ~= nil then
        cur.n = cur.n + 1
        return v
      end
      onceErr(ctx, "cursor:" .. cur.name .. ":cur", "get_Current failed: " .. tostring(v))
      cur.restarts = cur.restarts + 1
      cur.en = nil
      if cur.restarts > 4 then cur.done = true; return nil end
    end
  end
  cur.done = true
  return nil
end

local function sys_type_name(g, t)
  if t == nil then return nil end
  for _, n in ipairs({ "FullName", "Name" }) do
    local ok, v = pcall(g.get, t, n)
    if ok and type(v) == "string" and v ~= "" then return v end
    ok, v = pcall(g.invoke, t, "get_" .. n, {})
    if ok and type(v) == "string" and v ~= "" then return v end
  end
  local s = tostring(t)
  if type(s) == "string" and s ~= "" and not s:find("userdata") and not s:find("managed object") then
    return s
  end
  return nil
end

local function obj_type_name(g, o)
  if o == nil then return nil end
  -- ConfigObject.get_runtimeType() (lowercase r) returns the concrete
  -- Azur.Core.MMap.ConfigT* type. v0.2 tried get_RuntimeType (capital R) and
  -- g.typeof, so a raw ConfigObject only ever reported "ConfigObject".
  local ok0, t0 = pcall(g.invoke, o, "get_runtimeType", {})
  if ok0 and t0 ~= nil then
    local n0 = sys_type_name(g, t0)
    if n0 then return n0 end
  end
  local ok, t = pcall(g.typeof, o)
  if ok and t ~= nil then
    local n = sys_type_name(g, t)
    if n then return n end
  end
  local ok2, t2 = pcall(g.invoke, o, "get_RuntimeType", {})
  if ok2 and t2 ~= nil then
    local n = sys_type_name(g, t2)
    if n then return n end
  end
  return nil
end

local function short_type(name)
  if name == nil then return nil end
  return name:match("([^%.]+)$") or name
end

local function dump_getters(g, obj, names)
  local parts = {}
  if obj == nil then return parts end
  for _, n in ipairs(names) do
    local ok, v = pcall(g.invoke, obj, "get_" .. n, {})
    if ok and v ~= nil then
      local fv = fmt(g, v)
      if fv then parts[#parts + 1] = n .. "=" .. fv end
    end
  end
  return parts
end

-- Try public field first, then getter (runtime Config.T* classes mostly expose
-- public fields; the MMap structs expose getters only).
local function dump_any(g, obj, names)
  local parts = {}
  local seen = {}
  if obj == nil then return parts end
  for _, n in ipairs(names) do
    local ok, v = pcall(g.get, obj, n)
    if ok and v ~= nil then
      local fv = fmt(g, v)
      if fv then parts[#parts + 1] = n .. "=" .. fv; seen[n] = true end
    end
  end
  for _, n in ipairs(names) do
    if not seen[n] then
      local ok, v = pcall(g.invoke, obj, "get_" .. n, {})
      if ok and v ~= nil then
        local fv = fmt(g, v)
        if fv then parts[#parts + 1] = n .. "=" .. fv end
      end
    end
  end
  return parts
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

-- ---------------------------------------------------------------------------
-- Static config: SkillConfigManager dictionaries
-- ---------------------------------------------------------------------------
local function get_manager(g, world, wt)
  local mgrType = nil
  local okT, t = pcall(g.find, "Lens.Gameplay.Modules.BigWorld", "SkillConfigManager")
  if okT and t ~= nil then mgrType = t end
  if mgrType ~= nil then
    for _, m in ipairs({ "get_Instance", "get_instance" }) do
      local ok, inst = pcall(g.invoke, mgrType, m, {})
      if ok and inst ~= nil then return inst, "singleton" end
    end
    local inst = pick(g, mgrType, { "m_Instance", "Instance", "<Instance>k__BackingField" })
    if inst ~= nil then return inst, "singleton-field" end
  end
  -- Fallback: WorldManager.m_skillConfigManager (azurSDK: WorldManager field).
  local okW, wmt = pcall(g.find, "Lens.Gameplay.Modules.BigWorld", "WorldManager")
  local wm = nil
  if okW and wmt ~= nil then
    for _, m in ipairs({ "get_Instance", "get_instance" }) do
      local ok, inst = pcall(g.invoke, wmt, m, {})
      if ok and inst ~= nil then wm = inst; break end
    end
    if wm == nil then wm = pick(g, wmt, { "m_Instance", "Instance" }) end
  end
  if wm == nil and world ~= nil then
    wm = pick(g, world, { "worldManager", "WorldManager", "m_worldManager" })
  end
  if wm ~= nil then
    local inst = pick(g, wm, { "m_skillConfigManager", "<m_skillConfigManager>k__BackingField" })
    if inst ~= nil then return inst, "worldmanager-field" end
  end
  return nil, tostring(okT and "find-ok" or "find-fail")
end

local function dict_count(g, inst, name)
  local okd, d = pcall(g.get, inst, name)
  if not (okd and d ~= nil) then return nil end
  local okc, c = pcall(g.invoke, d, "get_Count", {})
  if okc and type(c) == "number" then return c end
  return nil
end

local function emit_dicts(ctx, g, force)
  for _, def in ipairs(DICTS) do
    local cnt = dict_count(g, state.inst, def.name)
    if force or cnt ~= state.lastDict[def.name] then
      state.lastDict[def.name] = cnt
      if cnt ~= nil then
        log(ctx, "CFG-DICT dict=" .. def.name .. " count=" .. tostring(cnt)
          .. " keyType=" .. def.key .. " valueType=" .. def.value)
      else
        log(ctx, "CFG-DICT dict=" .. def.name .. " count=ERR keyType=" .. def.key
          .. " valueType=" .. def.value)
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- CFG2 / CFG-ANIM / CFG-RES: one ConfigSkillControlConfig
-- ---------------------------------------------------------------------------
local function process_control(ctx, g, cfg)
  local unit = pick(g, cfg, { "unitId", "<unitId>k__BackingField" })
  local data = pick(g, cfg, { "skillControlData", "<skillControlData>k__BackingField" })
  if data == nil then
    local ok, v = pcall(g.invoke, cfg, "get_skillControlData", {})
    if ok then data = v end
  end
  local resMaps = array_items(g, pick(g, cfg, { "skillResourceMaps" }))
  if #resMaps == 0 then
    local one = pick(g, cfg, { "skillResourceMap" })
    if one ~= nil then resMaps = { one } end
  end
  if data == nil then
    local k0 = tostring(unit) .. "|?"
    if state.seenCtrl[k0] then return end
    state.seenCtrl[k0] = true
    state.controlN = state.controlN + 1
    log(ctx, "CFG2 unit=" .. tostring(unit or "?") .. " skill=? ERR=no_skillControlData"
      .. " resMaps=" .. tostring(#resMaps))
    return
  end
  local skillId = pick(g, data, { "skillId", "<skillId>k__BackingField" })
  local ctrlKey = tostring(unit) .. "|" .. tostring(skillId)
  if state.seenCtrl[ctrlKey] then return end
  state.seenCtrl[ctrlKey] = true
  state.controlN = state.controlN + 1
  -- Collect a few UObjectIds from ConfigResourceMap.get_elements(). The
  -- ReadAsInterface / ParseToElement overloads taking UObjectId may be
  -- callable even though the ConfigObject overloads report
  -- "Method signature unavailable". (UObjectId.ToString() is known to work:
  -- CFG2's |td= values use it.) Only on first sight of this control config,
  -- so cursor restarts do not duplicate the UID list.
  if #resMaps > 0 and #state.elemUids < OPTIONS.maxElemUids then
    for _, rm in ipairs(resMaps) do
      local uids = array_items(g, pick(g, rm, { "elements" }))
      for _, uid in ipairs(uids) do
        if uid ~= nil and #state.elemUids < OPTIONS.maxElemUids then
          state.elemUids[#state.elemUids + 1] = {
            uid = uid, unit = tostring(unit or "?"), skill = tostring(skillId or "?"),
          }
        end
      end
      if #state.elemUids >= OPTIONS.maxElemUids then break end
    end
  end
  local fps = pick(g, data, { "framePerSecond", "<framePerSecond>k__BackingField" })
  local players = array_items(g, pick(g, data, { "skillPlayers", "<skillPlayers>k__BackingField" }))
  local ps = {}
  for pi, p in ipairs(players) do
    local pid = pick(g, p, { "skillId", "<skillId>k__BackingField" })
    local fds = array_items(g, pick(g, p, { "frameCountDict", "<frameCountDict>k__BackingField" }))
    local tds = array_items(g, pick(g, p, { "skillTrackDatas", "<skillTrackDatas>k__BackingField" }))
    local tdps = array_items(g, pick(g, p, { "skillTrackDataPaths", "<skillTrackDataPaths>k__BackingField" }))
    local fs = {}
    for _, fd in ipairs(fds) do
      fs[#fs + 1] = tostring(pick(g, fd, { "key" }) or "?") .. ":" .. tostring(pick(g, fd, { "frameCount" }) or "?")
    end
    local tpk = {}
    for _, td in ipairs(tds) do
      local t = any_text(g, td)
      if t ~= nil and t ~= "" then tpk[#tpk + 1] = sanitize(t) end
    end
    local tpp = {}
    for _, td in ipairs(tdps) do
      local t = any_text(g, td)
      if t ~= nil and t ~= "" then tpp[#tpp + 1] = sanitize(t) end
    end
    local line = "p" .. tostring(pi - 1) .. "=" .. tostring(pid or "?") .. "|" .. table.concat(fs, ",")
    if #tds > 0 then line = line .. "|td=" .. table.concat(tpk, ",") end
    if #tdps > 0 then line = line .. "|tdp=" .. table.concat(tpp, ",") end
    ps[#ps + 1] = line
  end

  -- ConfigSkillAnimation comes from ConfigResourceMap.allSkillAnimations().
  if OPTIONS.scanAnimations and #resMaps > 0 then
    for ri, rm in ipairs(resMaps) do
      local anims = array_items(g, pick(g, rm, { "allSkillAnimations" }))
      for _, a in ipairs(anims) do
        local aid = pick(g, a, { "skillId", "<skillId>k__BackingField" })
        local asub = pick(g, a, { "subSkillId", "<subSkillId>k__BackingField" })
        local sn = any_text(g, pick(g, a, { "stateName", "<stateName>k__BackingField" }))
        state.animN = state.animN + 1
        local key = tostring(unit) .. "|" .. tostring(skillId) .. "|" .. tostring(aid)
          .. "|" .. tostring(asub) .. "|" .. tostring(sn)
        if not state.seenAnim[key] then
          state.seenAnim[key] = true
          log(ctx, "CFG-ANIM unit=" .. tostring(unit or "?") .. " skill=" .. tostring(skillId or "?")
            .. " rm=" .. tostring(ri - 1) .. " animSkill=" .. tostring(aid or "?")
            .. " animSub=" .. tostring(asub or "?") .. " state=" .. sanitize(sn or "?"))
        end
      end
    end
  end

  if #resMaps > 0 then
    local rparts = {}
    for ri, rm in ipairs(resMaps) do
      local tl = count_of(g, pick(g, rm, { "timelines" }))
      local ef = count_of(g, pick(g, rm, { "effects" }))
      local bl = count_of(g, pick(g, rm, { "bullets" }))
      local gr = count_of(g, pick(g, rm, { "graphs" }))
      local el = count_of(g, pick(g, rm, { "elements" }))
      local xs = count_of(g, pick(g, rm, { "extraSkills" }))
      local be = count_of(g, pick(g, rm, { "bulletElements" }))
      local su = count_of(g, pick(g, rm, { "summonUnitID" }))
      local sum = count_of(g, pick(g, rm, { "allSummonInfos" }))
      local line = "rm" .. tostring(ri - 1)
        .. "=tl" .. tostring(tl or "?") .. ",eff" .. tostring(ef or "?")
        .. ",bul" .. tostring(bl or "?") .. ",gph" .. tostring(gr or "?")
        .. ",el" .. tostring(el or "?") .. ",xsk" .. tostring(xs or "?")
        .. ",bel" .. tostring(be or "?") .. ",sum" .. tostring(sum or "?")
      -- A few timeline/effect path samples help with stateName -> timeline
      -- mapping; only added when VString.ToString works in this build.
      local tls = array_items(g, pick(g, rm, { "timelines" }))
      if #tls > 0 then
        local ts = list_str(g, tls, 3)
        if ts ~= "" then line = line .. ",tls=" .. ts end
      end
      local efs = array_items(g, pick(g, rm, { "effects" }))
      if #efs > 0 then
        local es = list_str(g, efs, 2)
        if es ~= "" then line = line .. ",effs=" .. es end
      end
      rparts[#rparts + 1] = line
    end
    log(ctx, "CFG-RES unit=" .. tostring(unit or "?") .. " skill=" .. tostring(skillId or "?")
      .. " maps=" .. tostring(#resMaps) .. " " .. table.concat(rparts, " "))
  end

  log(ctx, "CFG2 unit=" .. tostring(unit or "?") .. " skill=" .. tostring(skillId or "?")
    .. " fps=" .. tostring(fps or "?") .. " players=" .. tostring(#players)
    .. " resMaps=" .. tostring(#resMaps) .. " " .. table.concat(ps, " "))
end

-- ---------------------------------------------------------------------------
-- CFG-BULLET: one ConfigBulletConfig value
-- ---------------------------------------------------------------------------
local function process_bullet(ctx, g, b)
  local bid = pick(g, b, { "bulletId" })
  local key
  if bid ~= nil then key = tostring(bid)
  else key = "p:" .. tostring(pick(g, b, { "pointerOffset" }) or "?") end
  if state.seenBullet[key] then return end
  state.seenBullet[key] = true
  state.bulletN = state.bulletN + 1
  local parts = dump_getters(g, b, BULLET_GETTERS)
  log(ctx, "CFG-BULLET n=" .. tostring(state.bulletN) .. " " .. table.concat(parts, " "))
end

-- ---------------------------------------------------------------------------
-- CFG-ELEM: one element config (raw ConfigObject -> typed interface object)
-- ---------------------------------------------------------------------------
-- Returns (typedObject, nil) or (nil, errorString). v0.2.0 logs the real error
-- so the next run can tell "helper not found" from "ambiguous overload"/etc.
local function as_interface(g, cfg)
  local helper = state.cfgHelper
  if helper == nil then return nil, "helper=nil" end
  local ok, h = pcall(g.invoke, helper, "ReadAsInterface", { cfg })
  if not ok then return nil, "ReadAsInterface:" .. tostring(h) end
  if h == nil then return nil, "handle=nil" end
  local okv, val = pcall(g.get, h, "_value")
  if okv and val ~= nil then return val, nil end
  local e1 = tostring(val)
  okv, val = pcall(g.invoke, h, "get__value", {})
  if okv and val ~= nil then return val, nil end
  return nil, "handle._value:" .. e1 .. " / " .. tostring(val)
end

-- Runtime element classes field names that hold a typed config (MMap struct).
-- Used by the ElementRuntimeTypeMap.ParseToElement(ConfigObject) fallback:
-- the returned IElement subclass (DamageElement, BuffElement, ...) has the
-- fully typed config in one of these fields.
local ELEM_TYPED_FIELDS = {
  "realConfig", "<realConfig>k__BackingField",
  "m_buffConfig", "<m_buffConfig>k__BackingField",
  "m_elementParams", "m_specialConfig", "m_stackConfig",
  "m_pauseSkillCDConfig", "m_ArenaControlConfig", "m_stealthConfig",
  "m_bloodChangeConfig", "m_changeLockTargetConfig",
  "m_changePropertyElementParams", "m_displacementConfig",
  "m_forceChangeHeroElementParams", "m_linkElementParams",
  "m_lockHpElementParams", "m_params",
}

local function classify_element(g, v, rawObj)
  local tn = nil
  local ok, t = pcall(g.invoke, v, "get_RuntimeType", {})
  if ok and t ~= nil then tn = sys_type_name(g, t) end
  if not tn then tn = obj_type_name(g, v) end
  if not tn then tn = obj_type_name(g, rawObj) end
  local st = short_type(tn)
  local etype = nil
  local ok1, ev = pcall(g.invoke, v, "get_EElementType", {})
  if ok1 and ev ~= nil then etype = ev end
  if etype == nil then
    local ok2, ev2 = pcall(g.invoke, v, "get_elementType", {})
    if ok2 and ev2 ~= nil then etype = ev2 end
  end
  local etypeName = nil
  if type(etype) == "number" then etypeName = ETYPE_NAME[etype] end
  if etypeName == nil and etype ~= nil then
    local s = any_text(g, etype)
    if s and s ~= "" and not s:find("userdata") then etypeName = s end
  end
  local cat = "common"
  local probe = (st or "") .. "|" .. (etypeName or "")
  local function has(s) return probe:find(s, 1, true) ~= nil end
  local function isName(x) return st == x or etypeName == x end
  if has("TDotDamageElementParams") or isName("DotDamageElement") then cat = "dot"
  elseif has("TDamageElementParams") or isName("DamageElement") then cat = "damage"
  elseif has("TBuffElementParams") or isName("BuffElement") then cat = "buff"
  elseif has("TControlElementParams") or isName("ControlElement") then cat = "control"
  elseif has("TSpElementParams") or isName("SpElement") then cat = "sp"
  elseif has("TEffectElementParams") or isName("EffectElement") then cat = "effect"
  elseif has("TStackElementParams") or isName("StackElement") then cat = "stack"
  elseif has("TFreezeFrameElementParams") or isName("FreezeFrameElement") then cat = "freeze"
  elseif has("TPauseSkillCDElementParams") or isName("PauseSkillCD") then cat = "pause"
  elseif has("TAreaElementParams") or isName("Area") then cat = "area"
  elseif has("TTriggerElementParams") or isName("TriggerElement") then cat = "trigger"
  elseif has("TShieldElementParams") or isName("ShieldElement") then cat = "shield"
  end
  return cat, st, etype, etypeName
end

-- v0.3.0 experiment: build a pointer-backed MMap view from ConfigObject's
-- pointerOffset. ConfigT* structs have no .ctor in the SDK; AzurLuaHost may or
-- may not allocate a boxed value type via g.invoke(cls, ".ctor", {}). If it
-- does, set_pointerOffset(ptr) lets the normal get_* readers work.
-- Only the temporary view is written; no game object is touched.
local function try_mmap_view(g, rtName, ptr)
  if rtName == nil or ptr == nil then return nil, "no-type-or-ptr" end
  local ns, short = rtName:match("^(.*)%.([^%.]+)$")
  if short == nil then ns, short = "Azur.Core.MMap", rtName end
  if state.viewCls == nil or state.viewClsName ~= short then
    local okc, c = pcall(g.find, ns, short)
    if not (okc and c ~= nil) then
      return nil, "g.find:" .. tostring(short) .. ":" .. tostring(c)
    end
    state.viewCls = c
    state.viewClsName = short
  end
  local ok, view = pcall(g.invoke, state.viewCls, ".ctor", {})
  if not (ok and view ~= nil) then
    local ok2, view2 = pcall(g.invoke, state.viewCls, ".ctor", { ptr })
    if ok2 and view2 ~= nil then
      view = view2
    else
      return nil, "ctor:" .. tostring(view) .. " / " .. tostring(view2)
    end
  end
  local okset, sr = pcall(g.invoke, view, "set_pointerOffset", { ptr })
  if not okset then
    local oks2, sr2 = pcall(g.set, view, "_pointerOffset", ptr)
    if not oks2 then
      return nil, "setptr:" .. tostring(sr) .. " / " .. tostring(sr2)
    end
  end
  return view, nil
end

local function process_element(ctx, g, cfg)
  local ptr = pick(g, cfg, { "pointerOffset", "pointerOffset" })
  local rtName = obj_type_name(g, cfg)
  local v, ifaceErr = as_interface(g, cfg)
  local via = "iface"
  local el, ermErr, viewErr = nil, nil, nil
  if v == nil and rtName ~= nil and ptr ~= nil and rtName:find("ConfigT", 1, true) then
    if state.viewWorks ~= false and (state.viewWorks == true or (state.viewTries or 0) < 3) then
      local vv, ve = try_mmap_view(g, rtName, ptr)
      if vv ~= nil then
        local probe = pick(g, vv, { "elementConfigId" })
        if probe ~= nil then
          v = vv; via = "view"; state.viewWorks = true
        else
          viewErr = "view-no-fields"
          state.viewTries = (state.viewTries or 0) + 1
          if state.viewTries >= 3 then state.viewWorks = false end
        end
      else
        viewErr = ve or "view-nil"
        if not state.viewErrLogged then
          state.viewErrLogged = true
          onceErr(ctx, "view", tostring(viewErr))
          log(ctx, "CFG-DIAG view " .. sanitize(tostring(viewErr)) .. " rt=" .. tostring(rtName) .. " ptr=" .. tostring(ptr))
        end
        state.viewTries = (state.viewTries or 0) + 1
        if state.viewTries >= 3 then state.viewWorks = false end
      end
    end
  end
  if v == nil then
    -- Fallback A: ElementRuntimeTypeMap.ParseToElement(ConfigObject) gives an
    -- IElement (or nil); its typed config field (realConfig / m_buffConfig /
    -- ...) is a MMap struct whose getters work exactly like CFG-ELEM fields.
    if state.ermType ~= nil then
      local ok, r = pcall(g.invoke, state.ermType, "ParseToElement", { cfg })
      if ok and r ~= nil then el = r else ermErr = tostring(r) end
    else
      ermErr = "erm=nil"
    end
    if el ~= nil then
      local typed = pick(g, el, ELEM_TYPED_FIELDS)
      if typed ~= nil then v = typed; via = "erm" end
    end
    if v == nil then v = cfg; via = "raw" end
  end

  -- Dedupe by pointerOffset: survives cursor restarts even when no typed
  -- object (and therefore no elementConfigId) could be read.
  local ekey
  if ptr ~= nil then ekey = "p:" .. tostring(ptr)
  else ekey = "n:" .. tostring(state.elementN + 1) .. ":" .. tostring(rtName) end
  if state.seenElem[ekey] then return end
  state.seenElem[ekey] = true
  state.elementN = state.elementN + 1
  local ordinal = state.elementN
  state.elemVia[via] = (state.elemVia[via] or 0) + 1
  if via == "raw" and not state.diagIface then
    state.diagIface = true
    local msg = "ReadAsInterface failed: " .. tostring(ifaceErr)
      .. " | erm: " .. tostring(ermErr) .. " | view: " .. tostring(viewErr)
      .. " | cfgRt=" .. tostring(rtName)
    onceErr(ctx, "iface", msg)
    log(ctx, "CFG-DIAG iface " .. sanitize(msg))
  end

  local cat, cls, etype, etypeName = classify_element(g, v, cfg)
  if el ~= nil and (cls == nil or etype == nil or cat == "common") then
    local c2, s2, e2, n2 = classify_element(g, el, cfg)
    if cls == nil then cls = s2 end
    if etype == nil then etype = e2 end
    if etypeName == nil then etypeName = n2 end
    if cat == "common" and c2 ~= "common" then cat = c2 end
  end
  local parts = {}
  parts[#parts + 1] = "n=" .. tostring(ordinal)
  if cls then parts[#parts + 1] = "cls=" .. sanitize(cls) end
  if etype ~= nil then parts[#parts + 1] = "etype=" .. sanitize(fmt(g, etype) or any_text(g, etype) or "?") end
  if etypeName and etypeName ~= cls then parts[#parts + 1] = "etypeName=" .. sanitize(etypeName) end
  parts[#parts + 1] = "via=" .. via

  local common = dump_any(g, v, ELEMENT_COMMON)
  for _, s in ipairs(common) do parts[#parts + 1] = s end
  for _, ln in ipairs({ "types", "baseIntParams", "functionParams", "cancelWithTags" }) do
    local raw = pick(g, v, { ln })
    if raw ~= nil then
      local arr = array_items(g, raw)
      parts[#parts + 1] = ln .. "=" .. list_str(g, arr, OPTIONS.maxListItems)
    end
  end
  -- formulaParams: function_1/function_2/formulaParamValues
  local fp = pick(g, v, { "formulaParams", "formulaParams" })
  if fp ~= nil then
    local fparts = dump_getters(g, fp, { "function_1", "function_2", "formulaParamValues" })
    if #fparts > 0 then parts[#parts + 1] = "formula=" .. sanitize(table.concat(fparts, ",")) end
  end
  local bep = pick(g, v, { "baseEffectParams" })
  if bep ~= nil then parts[#parts + 1] = "baseEffectParams.n=" .. tostring(count_of(g, bep) or "?") end

  local extra = ELEMENT_EXTRA[cat]
  if extra ~= nil then
    local ep = dump_any(g, v, extra)
    for _, s in ipairs(ep) do parts[#parts + 1] = s end
  end
  if cat == "buff" then
    for _, ln in ipairs({ "injectElementDataList", "notDelElementDataList", "elementEffectsList", "conditionElements" }) do
      local raw = pick(g, v, { ln })
      if raw ~= nil then parts[#parts + 1] = ln .. ".n=" .. tostring(count_of(g, raw) or "?") end
    end
  elseif cat == "control" then
    local raw = pick(g, v, { "injectElementAfterFrozen" })
    if raw ~= nil then parts[#parts + 1] = "injectElementAfterFrozen.n=" .. tostring(count_of(g, raw) or "?") end
  elseif cat == "stack" then
    for _, ln in ipairs({ "layerInfoList", "additionalHitElementDataList" }) do
      local raw = pick(g, v, { ln })
      if raw ~= nil then parts[#parts + 1] = ln .. ".n=" .. tostring(count_of(g, raw) or "?") end
    end
  elseif cat == "damage" or cat == "dot" then
    -- Explicit interface getters return the float ratios used by damage code;
    -- the public int fields may be raw/percent. Log both so we can compare.
    for _, m in ipairs({
      "Lens.Framework.Utility.IDamageElementParams.get_physicalRatio",
      "Lens.Framework.Utility.IDamageElementParams.get_magicRatio",
      "Lens.Framework.Utility.IDamageElementParams.get_weakBreakDamageRate",
      "Lens.Framework.Utility.IDamageElementParams.get_minimunHpValue",
    }) do
      local ok, rv = pcall(g.invoke, v, m, {})
      if ok and rv ~= nil then
        local fv = fmt(g, rv)
        if fv then
          local short = m:match("get_([%w_]+)$") or m
          parts[#parts + 1] = "if_" .. short .. "=" .. fv
        end
      end
    end
    local amp = pick(g, v, { "amp" })
    if amp ~= nil then
      local af = myfloat(g, amp)
      if af ~= nil then parts[#parts + 1] = "amp=" .. tostring(af) end
    end
  end
  if via == "raw" then
    if rtName ~= nil then parts[#parts + 1] = "cfgRt=" .. sanitize(short_type(rtName) or rtName) end
    if ptr ~= nil then parts[#parts + 1] = "ptr=" .. tostring(ptr) end
  end
  log(ctx, "CFG-ELEM " .. table.concat(parts, " "))
end

-- v0.3.0: CFG-ELEM-UID — try the UObjectId overloads of ReadAsInterface and
-- ParseToElement with UObjectIds collected from ConfigResourceMap.get_elements().
-- The ConfigObject overloads fail with "Method signature unavailable"; whether
-- the UObjectId overload is resolvable is unknown and is exactly what this
-- probe measures. Success lines reuse the CFG-ELEM field set.
local function emit_uid_typed(ctx, g, uidstr, rec, v, el)
  local cat, cls, etype, etypeName = classify_element(g, v, el or v)
  local parts = {
    "uid=" .. sanitize(uidstr), "unit=" .. tostring(rec.unit or "?"),
    "skill=" .. tostring(rec.skill or "?"), "via=uid",
  }
  if cls then parts[#parts + 1] = "cls=" .. sanitize(cls) end
  if etype ~= nil then parts[#parts + 1] = "etype=" .. sanitize(fmt(g, etype) or any_text(g, etype) or "?") end
  if etypeName and etypeName ~= cls then parts[#parts + 1] = "etypeName=" .. sanitize(etypeName) end
  for _, s in ipairs(dump_any(g, v, ELEMENT_COMMON)) do parts[#parts + 1] = s end
  for _, ln in ipairs({ "types", "baseIntParams", "functionParams", "cancelWithTags" }) do
    local raw = pick(g, v, { ln })
    if raw ~= nil then parts[#parts + 1] = ln .. "=" .. list_str(g, array_items(g, raw), OPTIONS.maxListItems) end
  end
  local extra = ELEMENT_EXTRA[cat]
  if extra ~= nil then
    for _, s in ipairs(dump_any(g, v, extra)) do parts[#parts + 1] = s end
  end
  state.elemVia.uid = (state.elemVia.uid or 0) + 1
  log(ctx, "CFG-ELEM-UID " .. table.concat(parts, " "))
end

local function try_uid_elements(ctx, g)
  local n = math.min(#state.elemUids, 8)
  if n == 0 then return end
  local seen = {}
  local tried = 0
  for i = 1, n do
    local rec = state.elemUids[i]
    local uid = rec and rec.uid
    local uidstr = uid ~= nil and (any_text(g, uid) or "?") or "?"
    if uid ~= nil and not seen[uidstr] then
      seen[uidstr] = true
      tried = tried + 1
      -- Overload 1: ReadAsInterface(UObjectId)
      if state.cfgHelper ~= nil then
        local ok, h = pcall(g.invoke, state.cfgHelper, "ReadAsInterface", { uid })
        if ok and h ~= nil then
          local v = pick(g, h, { "_value" })
          if v == nil then
            local okv, vv = pcall(g.invoke, h, "get__value", {})
            if okv then v = vv end
          end
          if v ~= nil then
            local nm = obj_type_name(g, v) or "?"
            log(ctx, "CFG-DIAG uid i=" .. tostring(i) .. " uid=" .. sanitize(uidstr)
              .. " read=ok type=" .. sanitize(short_type(nm) or nm))
            emit_uid_typed(ctx, g, uidstr, rec, v, nil)
          else
            log(ctx, "CFG-DIAG uid i=" .. tostring(i) .. " uid=" .. sanitize(uidstr) .. " read=handle-no-value")
          end
        else
          log(ctx, "CFG-DIAG uid i=" .. tostring(i) .. " uid=" .. sanitize(uidstr)
            .. " read=err " .. sanitize(tostring(h)))
        end
      end
      -- Overload 2: ParseToElement(UObjectId)
      if state.ermType ~= nil then
        local ok2, el = pcall(g.invoke, state.ermType, "ParseToElement", { uid })
        if ok2 and el ~= nil then
          local typed = pick(g, el, ELEM_TYPED_FIELDS)
          local nm = obj_type_name(g, typed or el) or "?"
          log(ctx, "CFG-DIAG uid i=" .. tostring(i) .. " uid=" .. sanitize(uidstr)
            .. " parse=ok type=" .. sanitize(short_type(nm) or nm) .. " typed=" .. tostring(typed ~= nil))
          if typed ~= nil then emit_uid_typed(ctx, g, uidstr, rec, typed, el) end
        else
          log(ctx, "CFG-DIAG uid i=" .. tostring(i) .. " uid=" .. sanitize(uidstr)
            .. " parse=err " .. sanitize(tostring(el)))
        end
      end
    end
  end
  log(ctx, "CFG-DIAG uid tried=" .. tostring(tried) .. " uids=" .. tostring(#state.elemUids))
end

-- ---------------------------------------------------------------------------
-- Runtime: formation heroes + SubSkillPlayer discovery
-- ---------------------------------------------------------------------------
local function formation_heroes(ctx, g, world, wt)
  local names = {
    "playerMgr", "<playerMgr>k__BackingField", "m_playerMgr",
    "playerManager", "<playerManager>k__BackingField", "m_playerManager",
    "PlayerManager", "PlayerMgr", "<PlayerManager>k__BackingField",
    "<PlayerMgr>k__BackingField", "_playerMgr", "_playerManager",
  }
  local pm = pick(g, world, names)
  if pm == nil then pm = pick(g, wt, names) end
  if pm == nil then
    onceErr(ctx, "noplayermgr", "playerMgr nil on world and type")
    return {}
  end
  local md = pick(g, pm, { "myPlayerData", "<myPlayerData>k__BackingField" })
  if md == nil then
    local pdc = pick(g, pm, { "m_PlayerDataCenter", "<m_PlayerDataCenter>k__BackingField", "playerDataCenter" })
    if pdc ~= nil then md = pick(g, pdc, { "myPlayerData", "<myPlayerData>k__BackingField" }) end
  end
  if md == nil then
    local ok, v = pcall(g.invoke, pm, "get_myPlayerData", {})
    if ok then md = v end
  end
  if md == nil then
    onceErr(ctx, "nomyplayerdata", "myPlayerData nil")
    return {}
  end
  local fhDict = pick(g, md, { "formationHeroes", "<formationHeroes>k__BackingField" })
  local fhs = dict_items(g, fhDict)
  if #fhs == 0 then
    for _, v in ipairs(array_items(g, fhDict)) do
      fhs[#fhs + 1] = { key = #fhs, value = v }
    end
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
          out[#out + 1] = {
            guid = guid or ("formation:" .. tostring(idx)),
            heroId = heroId, data = data, idx = idx,
          }
        else
          onceErr(ctx, "nodata:" .. tostring(idx), "entity.data nil")
        end
      else
        local emptySlot = (guid == nil or guid == 0 or tostring(guid) == "0")
          and (heroId == nil or heroId == 0 or tostring(heroId) == "0")
        if not emptySlot then
          onceErr(ctx, "fhnoentity:" .. tostring(idx),
            "FormationHero.GetHeroEntity nil heroGuid=" .. tostring(guid) .. " heroConfigId=" .. tostring(heroId))
        end
      end
    end
  end
  return out
end

local BEH_META_NAMES = {
  "m_skillBehaviors", "m_skillBehaviorData",
}

-- Forward declarations: step_beh is defined before these functions but is
-- only called from the scheduler after the whole file has been loaded.
local process_behavior
local process_behavior_data

local function step_beh(ctx, g, t)
  if not t.started then
    t.started = true
    -- v0.2.0: create the behavior enumerators lazily when the task starts,
    -- not at poll time; config scans now run before this queue, so holding an
    -- enumerator for many seconds would risk the same invalidation problem.
    t.enB = new_values_cursor(g, pick(g, t.sub, { "m_skillBehaviors" }))
    if OPTIONS.scanBehaviorData then
      t.enD = new_values_cursor(g, pick(g, t.sub, { "m_skillBehaviorData" }))
    end
  end
  if t.enB ~= nil and not t.doneB then
    local b = cursor_next(g, t.enB)
    if b ~= nil then
      t.nB = (t.nB or 0) + 1
      process_behavior(ctx, g, t.meta, b)
      return true
    end
    t.doneB = true
  end
  if t.enD ~= nil and not t.doneD then
    local d = cursor_next(g, t.enD)
    if d ~= nil then
      t.nD = (t.nD or 0) + 1
      process_behavior_data(ctx, g, t.meta, d)
      return true
    end
    t.doneD = true
  end
  return false
end

local function finish_beh(ctx, t, err)
  local key = t.meta.key
  state.queuedSub[key] = nil
  state.seenSub[key] = true
  state.subDone = (state.subDone or 0) + 1
  if err then
    log(ctx, "CFG-SUB-ERR key=" .. sanitize(key) .. " nB=" .. tostring(t.nB or 0) .. " nD=" .. tostring(t.nD or 0))
  else
    log(ctx, "CFG-SUB-DONE key=" .. sanitize(key) .. " beh=" .. tostring(t.nB or 0) .. " data=" .. tostring(t.nD or 0))
  end
end

local function poll_active_elements(ctx, g, h)
  local ep = pick(g, h.data, { "elementProperty", "<elementProperty>k__BackingField" })
  if ep == nil then return end
  local els = array_items(g, pick(g, ep, { "existElements", "<existElements>k__BackingField" }))
  local items = {}
  local sigParts = {}
  for i, el in ipairs(els) do
    if i > OPTIONS.maxActiveElementsPerHero then break end
    local eid = pick(g, el, { "elementConfigId", "<elementConfigId>k__BackingField" })
    local etv = pick(g, el, { "elementType", "<elementType>k__BackingField" })
    local dur = pick(g, el, { "duration", "<duration>k__BackingField" })
    local sk = pick(g, el, { "skillId", "<skillId>k__BackingField" })
    local lvl = pick(g, el, { "m_skillLevel" })
    local extra = {}
    local rc = pick(g, el, { "realConfig", "<realConfig>k__BackingField" })
    if rc ~= nil then
      local rp = dump_getters(g, rc, {
        "damageType", "damageElementalType", "physicalRatio", "magicRatio",
        "elementCalFactor", "weakBreakDamageRate", "recoverSP", "healUp",
        "burstId", "minimunHpValue", "interruptPriority", "timeInterval",
        "time", "executeCount", "dotType", "dotTimeType", "healUp",
      })
      for _, s in ipairs(rp) do extra[#extra + 1] = "rc." .. s end
    end
    local bc = pick(g, el, { "m_buffConfig", "<m_buffConfig>k__BackingField" })
    if bc ~= nil then
      local bp = dump_any(g, bc, { "time", "frequency", "frequencyType", "inherit", "pauseWhenExecutorLeave" })
      for _, s in ipairs(bp) do extra[#extra + 1] = "bc." .. s end
    end
    local one = { eid = eid, etv = etv, dur = dur, sk = sk, lvl = lvl, extra = extra }
    items[#items + 1] = one
    sigParts[#sigParts + 1] = tostring(eid) .. ":" .. tostring(etv) .. ":" .. tostring(dur)
      .. ":" .. tostring(sk) .. ":" .. tostring(lvl) .. ":" .. table.concat(extra, ";")
  end
  local sig = table.concat(sigParts, "|")
  local hkey = tostring(h.guid)
  if state.seenActive[hkey] == sig then return end
  state.seenActive[hkey] = sig
  local hid = tostring(h.heroId or "?")
  for _, it in ipairs(items) do
    local parts = {
      "hero=" .. tostring(h.guid),
      "heroId=" .. hid,
      "elem=" .. tostring(it.eid or "?"),
      "etype=" .. sanitize(any_text(g, it.etv) or "?"),
      "dur=" .. tostring(it.dur or "?"),
      "skill=" .. tostring(it.sk or "?"),
      "lvl=" .. tostring(it.lvl or "?"),
    }
    for _, s in ipairs(it.extra) do parts[#parts + 1] = s end
    log(ctx, "RT-ELEM " .. table.concat(parts, " "))
  end
end

local function poll_runtime(ctx, g)
  local world = state.world
  local wt = state.worldType
  if world == nil or wt == nil then return end
  local hs = formation_heroes(ctx, g, world, wt)
  for _, h in ipairs(hs) do
    local hkey = tostring(h.guid)
    local sp = pick(g, h.data, { "skillProperty", "<skillProperty>k__BackingField" })
    local skills = {}
    if sp ~= nil then
      skills = array_items(g, pick(g, sp, { "skills", "<skills>k__BackingField" }))
    else
      onceErr(ctx, "nosp:" .. hkey, "data.skillProperty nil")
    end
    local sig = tostring(h.heroId) .. ":" .. tostring(#skills)
    if state.heroSig[hkey] ~= sig then
      state.heroSig[hkey] = sig
      state.heroes[hkey] = h
      log(ctx, "RT-HERO hero=" .. hkey .. " heroId=" .. tostring(h.heroId or "?")
        .. " skills=" .. tostring(#skills))
      for si, skill in ipairs(skills) do
        local sid = pick(g, skill, { "id", "<id>k__BackingField" })
        if sid == nil then
          local ok, v = pcall(g.invoke, skill, "get_id", {})
          if ok then sid = v end
        end
        local skey = tostring(h.heroId) .. ":" .. tostring(sid)
        if OPTIONS.scanSkills and sid ~= nil and not state.seenSkill[skey] then
          state.seenSkill[skey] = true
          state.pri[#state.pri + 1] = {
            kind = "skill", skill = skill,
            meta = { heroId = h.heroId, hero = h.guid, idx = si - 1, key = skey },
          }
        end
        -- SubSkillPlayers behind this SkillPlayer.
        local spl = pick(g, skill, { "skillPlayer", "<skillPlayer>k__BackingField" })
        if spl ~= nil and OPTIONS.scanBehaviors then
          local scd = pick(g, spl, { "m_skillControlData", "skillControlData", "<m_skillControlData>k__BackingField" })
          local sId = sid
          if scd ~= nil then
            local v = pick(g, scd, { "skillId" })
            if v ~= nil then sId = v end
          end
          local mp = pick(g, spl, { "m_Index2SubSkillPlayerMap", "index2SubSkillPlayerMap" })
          local mp2 = pick(g, spl, { "m_ID2SubSkillPlayerMap", "id2SubSkillPlayerMap" })
          local entries = {}
          for _, kv in ipairs(dict_items(g, mp)) do
            if kv.value ~= nil then entries[#entries + 1] = { key = kv.key, value = kv.value, map = "idx" } end
          end
          for _, kv in ipairs(dict_items(g, mp2)) do
            if kv.value ~= nil then entries[#entries + 1] = { key = kv.key, value = kv.value, map = "id" } end
          end
          local cur = pick(g, spl, { "m_currentSubSkillPlayer", "currentSubSkillPlayer", "subSkillPlayer" })
          if #entries == 0 and cur ~= nil then
            entries[1] = { key = "CURRENT", value = cur, map = "cur" }
          end
          for _, e in ipairs(entries) do
            local dedupe = tostring(h.heroId) .. "|" .. tostring(sId) .. "|" .. e.map .. "|" .. tostring(e.key)
            if not state.seenSub[dedupe] and not state.queuedSub[dedupe] then
              state.queuedSub[dedupe] = true
              local meta = {
                key = dedupe, heroId = h.heroId, hero = h.guid,
                skillId = sId, skillIdx = si - 1,
                sub = tostring(e.key), map = e.map,
              }
              log(ctx, "CFG-SUB heroId=" .. tostring(h.heroId or "?") .. " skill=" .. tostring(sId or "?")
                .. " skillIdx=" .. tostring(si - 1) .. " map=" .. e.map .. " sub=" .. tostring(e.key))
              state.pri[#state.pri + 1] = {
                kind = "beh", meta = meta, sub = e.value,
                nB = 0, nD = 0,
              }
            end
          end
        end
      end
    end
    if OPTIONS.scanRuntimeElements then
      local ok, err = pcall(poll_active_elements, ctx, g, h)
      if not ok then onceErr(ctx, "rtelem", tostring(err)) end
    end
  end
end

-- ---------------------------------------------------------------------------
-- CFG-SKILL: one runtime Skill (SkillProperty.skills[i])
-- ---------------------------------------------------------------------------
local function process_skill(ctx, g, t)
  local skill = t.skill
  local meta = t.meta
  state.skillN = (state.skillN or 0) + 1
  local parts = {
    "heroId=" .. tostring(meta.heroId or "?"),
    "hero=" .. tostring(meta.hero or "?"),
    "idx=" .. tostring(meta.idx or "?"),
  }
  local function add(k, v)
    if v == nil then return end
    local fv = fmt(g, v)
    if fv == nil then fv = any_text(g, v) end
    if fv ~= nil then parts[#parts + 1] = k .. "=" .. sanitize(fv) end
  end
  add("id", pick(g, skill, { "id", "<id>k__BackingField" }))
  add("passive", pick(g, skill, { "isPassive", "<isPassive>k__BackingField" }))
  add("level", pick(g, skill, { "skillLevel", "<skillLevel>k__BackingField" }))
  add("priority", pick(g, skill, { "priority", "<priority>k__BackingField" }))
  add("condType", pick(g, skill, { "conditionType", "<conditionType>k__BackingField" }))
  add("distance", myfloat(g, pick(g, skill, { "skillDistance", "<skillDistance>k__BackingField" })))
  add("petResponseSp", pick(g, skill, { "petResponseSp", "<petResponseSp>k__BackingField" }))
  add("aiCastPriority", pick(g, skill, { "aiCastPriority", "<aiCastPriority>k__BackingField" }))
  add("selfCDGroup", pick(g, skill, { "selfCDGroup", "<selfCDGroup>k__BackingField" }))
  add("selfCD", myfloat(g, pick(g, skill, { "selfCD", "<selfCD>k__BackingField" })))
  add("publicCDGroup", pick(g, skill, { "publicCDGroup", "<publicCDGroup>k__BackingField" }))
  add("publicCD", myfloat(g, pick(g, skill, { "publicCD", "<publicCD>k__BackingField" })))
  add("GCD", myfloat(g, pick(g, skill, { "GCD", "<GCD>k__BackingField" })))
  add("attackTokenNeeded", myfloat(g, pick(g, skill, { "attackTokenNeeded", "<attackTokenNeeded>k__BackingField" })))

  local cd = pick(g, skill, { "coolDown", "<coolDown>k__BackingField" })
  if cd ~= nil then
    add("cdType", pick(g, cd, { "coolDownType" }))
    add("cdChargeMax", pick(g, cd, { "chargeMaxCount" }))
    add("cdCharge", pick(g, cd, { "m_currentChargeCount", "currentChargeCount" }))
    add("cdInfinite", pick(g, cd, { "isInfiniteCooldown" }))
    -- cdTime (CoolDown.coolTime) read as -1797521792 / -1797521920 in the
    -- v0.1.0 real run (bad MyFloat read); removed. cdNow below is reliable.
    add("cdNow", myfloat(g, pick(g, cd, { "coolDown", "<coolDown>k__BackingField" })))
    add("cdLastCast", pick(g, cd, { "lastCastTime" }))
    add("cdHintTime", pick(g, cd, { "coolDownHintTime" }))
  end

  local sc = pick(g, skill, { "skillConfig", "<skillConfig>k__BackingField" })
  if sc ~= nil then
    local nm = any_text(g, pick(g, sc, { "name", "<name>k__BackingField" }))
    if nm ~= nil then parts[#parts + 1] = "name=" .. sanitize(nm) end
    local sp = dump_getters(g, sc, { "id", "skillType", "skillDisplayType", "parentSkill", "skillShowResponse", "skillModuleTag" })
    for _, s in ipairs(sp) do parts[#parts + 1] = "ts." .. s end
    local el = pick(g, sc, { "skillElement" })
    if el ~= nil then parts[#parts + 1] = "ts.skillElement=" .. list_str(g, array_items(g, el), OPTIONS.maxListItems) end
  end

  local logic = pick(g, skill, { "config", "<config>k__BackingField" })
  if logic ~= nil then
    local lp = dump_getters(g, logic, {
      "skillId", "skillLogicType", "coolDown", "coolDownDefault", "coolDownCount",
      "coolDownCountDefault", "coolDownHint", "rndCoolDownMax", "rndCoolDownDefaultMax",
      "spCost", "selfCD", "selfCDGroup", "publicCD", "publicCDGroup", "gCD",
      "holdTriggerTime", "inputTriggerType", "priority", "castPriority",
      "castPriorityWeight", "targetType", "allowSprint", "kiBoAttackSp",
      "kiBoInitialSp", "kiBoSpMax", "kiBoCoolDownDefault", "kiBoVersusCoolDown",
      "streamLoadPriority", "aiToken", "aiTokenResetCD", "aiTokenType",
      "mountCoolDown", "emotionIndex",
    })
    for _, s in ipairs(lp) do parts[#parts + 1] = "lg." .. s end
    for _, ln in ipairs({ "skillTag", "conditionValue", "indicatorValue", "cleanupElementsOnSkillEnd", "skillValidityCondition" }) do
      local raw = pick(g, logic, { ln })
      if raw ~= nil then parts[#parts + 1] = "lg." .. ln .. "=" .. list_str(g, array_items(g, raw), OPTIONS.maxListItems) end
    end
  end
  log(ctx, "CFG-SKILL " .. table.concat(parts, " "))
end

-- ---------------------------------------------------------------------------
-- CFG-BEH / CFG-BEHDATA
-- ---------------------------------------------------------------------------
local function collect_element_ids(g, data)
  local raw = pick(g, data, { "elementList" })
  if raw == nil then return end
  for _, x in ipairs(array_items(g, raw)) do
    if type(x) == "number" then
      state.refElem[x] = (state.refElem[x] or 0) + 1
    end
  end
end

local function dump_behavior_data_fields(g, data)
  local parts = {}
  local seen = {}
  for _, n in ipairs(BEHAVIOR_GETTERS) do
    if not seen[n] then
      seen[n] = true
      local ok, v = pcall(g.invoke, data, "get_" .. n, {})
      if ok and v ~= nil then
        if BEHAVIOR_LIST_GETTERS[n] then
          local arr = array_items(g, v)
          if #arr > 0 then parts[#parts + 1] = n .. "=" .. list_str(g, arr, OPTIONS.maxListItems) end
        else
          local fv = fmt(g, v)
          if fv then parts[#parts + 1] = n .. "=" .. fv end
        end
      end
    end
  end
  return parts
end

process_behavior = function(ctx, g, meta, b)
  local parts = {
    "heroId=" .. tostring(meta.heroId or "?"),
    "skillIdx=" .. tostring(meta.skillIdx or "?"),
    "skillId=" .. tostring(meta.skillId or "?"),
    "sub=" .. tostring(meta.sub or "?"),
    "map=" .. tostring(meta.map or "?"),
  }
  local tn = obj_type_name(g, b)
  if tn ~= nil then parts[#parts + 1] = "type=" .. sanitize(short_type(tn)) end
  if OPTIONS.dedupeBehavior then
    -- The idx-map and id-map usually point at the same SubSkillPlayer; v0.1.0
    -- emitted every behavior twice. Dedupe by skill + type + track + frames.
    local bkey = tostring(meta.heroId) .. "|" .. tostring(meta.skillId) .. "|"
      .. tostring(tn) .. "|" .. tostring(pick(g, b, { "skillTrackId" })) .. "|"
      .. tostring(pick(g, b, { "behaviorIndex" })) .. "|"
      .. tostring(pick(g, b, { "startFrame" })) .. "|"
      .. tostring(pick(g, b, { "endFrame" }))
    if state.seenBeh[bkey] then return end
    state.seenBeh[bkey] = true
  end
  local bn = any_text(g, pick(g, b, { "behaviorName", "<behaviorName>k__BackingField" }))
  if bn ~= nil and bn ~= "" then parts[#parts + 1] = "name=" .. sanitize(bn) end
  local bp = dump_any(g, b, {
    "skillId", "skillTrackId", "skillIndex", "behaviorIndex", "timelineGroupIndex",
    "isMainControlBehavior", "targetExecutionEnvironment", "startFrame", "endFrame",
    "tempIndex", "activeListIndex",
  })
  for _, s in ipairs(bp) do parts[#parts + 1] = s end

  local an = any_text(g, pick(g, b, { "m_animationName", "<m_animationName>k__BackingField" }))
  if an ~= nil and an ~= "" then parts[#parts + 1] = "animName=" .. sanitize(an) end

  local data = pick(g, b, { "m_data", "m_behaviorData", "m_Data", "<m_data>k__BackingField", "<m_behaviorData>k__BackingField" })
  if data ~= nil then
    local dp = dump_behavior_data_fields(g, data)
    for _, s in ipairs(dp) do parts[#parts + 1] = s end
    collect_element_ids(g, data)
  end

  local eff = pick(g, b, { "m_effectConfig", "<m_effectConfig>k__BackingField" })
  if eff ~= nil then
    local ep = dump_any(g, eff, ELEMENT_EFFECT_GETTERS)
    for _, s in ipairs(ep) do parts[#parts + 1] = "eff." .. s end
  end
  log(ctx, "CFG-BEH " .. table.concat(parts, " "))
end

process_behavior_data = function(ctx, g, meta, d)
  local parts = {
    "heroId=" .. tostring(meta.heroId or "?"),
    "skillIdx=" .. tostring(meta.skillIdx or "?"),
    "skillId=" .. tostring(meta.skillId or "?"),
    "sub=" .. tostring(meta.sub or "?"),
    "map=" .. tostring(meta.map or "?"),
  }
  local tn = obj_type_name(g, d)
  if tn ~= nil then parts[#parts + 1] = "type=" .. sanitize(short_type(tn)) end
  local dp = dump_any(g, d, {
    "behaviorGroupId", "timelineGroupIndex", "behaviorIndex", "behaviorIndexStr",
    "startFrame", "frameCount", "isMainControlBehavior",
    "targetExecutionEnvironment", "isFormationControlBehavior",
    "independentUse", "independentSkillGroup",
  })
  for _, s in ipairs(dp) do parts[#parts + 1] = s end
  local raw = pick(g, d, { "elementList" })
  if raw ~= nil then
    local arr = array_items(g, raw)
    parts[#parts + 1] = "elementList=" .. list_str(g, arr, OPTIONS.maxListItems)
    for _, x in ipairs(arr) do
      if type(x) == "number" then state.refElem[x] = (state.refElem[x] or 0) + 1 end
    end
  end
  log(ctx, "CFG-BEHDATA " .. table.concat(parts, " "))
end

-- ---------------------------------------------------------------------------
-- Work scheduler
-- ---------------------------------------------------------------------------
local clock = nil
do
  local ok, f = pcall(function() return os and os.clock end)
  if ok and type(f) == "function" then clock = f end
end

local function start_scans(ctx, g)
  state.scansStarted = true
  if OPTIONS.scanControl then
    local d = pick(g, state.inst, { "m_skillControlConfigDic" })
    state.control = make_scan_cursor("control", d)
    if d == nil then onceErr(ctx, "ctrlcursor", "m_skillControlConfigDic nil") end
    log(ctx, "CFG-SCAN start=control ok=" .. tostring(d ~= nil))
  end
  if OPTIONS.scanBullets then
    local d = pick(g, state.inst, { "m_bullets" })
    state.bullets = make_scan_cursor("bullets", d)
    if d == nil then onceErr(ctx, "bulletcursor", "m_bullets nil") end
    log(ctx, "CFG-SCAN start=bullets ok=" .. tostring(d ~= nil))
  end
  if OPTIONS.scanElements then
    local d = pick(g, state.inst, { "m_elementParamDic" })
    state.elements = make_scan_cursor("elements", d)
    if d == nil then onceErr(ctx, "elemcursor", "m_elementParamDic nil") end
    log(ctx, "CFG-SCAN start=elements ok=" .. tostring(d ~= nil))
  end
  state.lastScanDict = {
    control = OPTIONS.scanControl and dict_count(g, state.inst, "m_skillControlConfigDic") or nil,
    bullets = OPTIONS.scanBullets and dict_count(g, state.inst, "m_bullets") or nil,
    elements = OPTIONS.scanElements and dict_count(g, state.inst, "m_elementParamDic") or nil,
  }
end

-- v0.3.0: rescan-on-growth. The dicts keep growing after the first pass
-- (v0.2.0 stopped at control 297/304, bullets 187/196, elements 70/152).
-- When a pass is idle and the dict count has grown, start a new cursor from
-- the beginning; content dedupe (seenCtrl/seenBullet/seenElem) makes this
-- idempotent (only new entries are emitted). Throttled by rescanInterval.
local function maybe_rescan(ctx, g)
  if state.inst == nil or not state.scansStarted or state.lastScanDict == nil then return end
  local now = state.elapsed or 0
  if now < (state.nextRescan or 0) then return end
  local triggered = false
  if state.control == nil and OPTIONS.scanControl then
    local c = dict_count(g, state.inst, "m_skillControlConfigDic")
    if c ~= nil and (state.lastScanDict.control == nil or c > state.lastScanDict.control) then
      state.lastScanDict.control = c
      state.control = make_scan_cursor("control", pick(g, state.inst, { "m_skillControlConfigDic" }))
      log(ctx, "CFG-RESCAN phase=control dict=" .. tostring(c) .. " have=" .. tostring(state.controlN))
      triggered = true
    end
  end
  if state.bullets == nil and OPTIONS.scanBullets then
    local c = dict_count(g, state.inst, "m_bullets")
    if c ~= nil and (state.lastScanDict.bullets == nil or c > state.lastScanDict.bullets) then
      state.lastScanDict.bullets = c
      state.bullets = make_scan_cursor("bullets", pick(g, state.inst, { "m_bullets" }))
      log(ctx, "CFG-RESCAN phase=bullets dict=" .. tostring(c) .. " have=" .. tostring(state.bulletN))
      triggered = true
    end
  end
  if state.elements == nil and OPTIONS.scanElements then
    local c = dict_count(g, state.inst, "m_elementParamDic")
    if c ~= nil and (state.lastScanDict.elements == nil or c > state.lastScanDict.elements) then
      state.lastScanDict.elements = c
      state.elements = make_scan_cursor("elements", pick(g, state.inst, { "m_elementParamDic" }))
      log(ctx, "CFG-RESCAN phase=elements dict=" .. tostring(c) .. " have=" .. tostring(state.elementN))
      triggered = true
    end
  end
  if triggered then
    state.doneEmitted = false
    state.nextRescan = now + OPTIONS.rescanInterval
  end
end

local function next_work(ctx, g)
  -- v0.2.0: config scans run BEFORE the runtime/behavior queue. In v0.1.0 the
  -- CFG-BEH/CFG-SKILL queue starved control/bullets for 29-59 s; the game
  -- loaded new configs meanwhile and invalidated the parked enumerators.
  if state.control ~= nil then
    if OPTIONS.maxControls > 0 and state.controlN >= OPTIONS.maxControls then
      state.control = nil
      log(ctx, "CFG-SCAN done=control n=" .. tostring(state.controlN) .. " capped=true")
      return true
    end
    local cfg = scan_cursor_next(ctx, g, state.control)
    if cfg ~= nil then
      local ok, err = pcall(process_control, ctx, g, cfg)
      if not ok then onceErr(ctx, "control", tostring(err)) end
      return true
    end
    local rs = state.control.restarts or 0
    state.control = nil
    log(ctx, "CFG-SCAN done=control n=" .. tostring(state.controlN) .. " restarts=" .. tostring(rs))
    return true
  end

  if state.bullets ~= nil then
    if OPTIONS.maxBullets > 0 and state.bulletN >= OPTIONS.maxBullets then
      state.bullets = nil
      log(ctx, "CFG-SCAN done=bullets n=" .. tostring(state.bulletN) .. " capped=true")
      return true
    end
    local b = scan_cursor_next(ctx, g, state.bullets)
    if b ~= nil then
      local ok, err = pcall(process_bullet, ctx, g, b)
      if not ok then onceErr(ctx, "bullet", tostring(err)) end
      return true
    end
    local rs = state.bullets.restarts or 0
    state.bullets = nil
    log(ctx, "CFG-SCAN done=bullets n=" .. tostring(state.bulletN) .. " restarts=" .. tostring(rs))
    return true
  end

  if state.elements ~= nil then
    if OPTIONS.maxElements > 0 and state.elementN >= OPTIONS.maxElements then
      state.elements = nil
      log(ctx, "CFG-SCAN done=elements n=" .. tostring(state.elementN) .. " capped=true")
      return true
    end
    local e = scan_cursor_next(ctx, g, state.elements)
    if e ~= nil then
      local ok, err = pcall(process_element, ctx, g, e)
      if not ok then onceErr(ctx, "element", tostring(err)) end
      return true
    end
    local rs = state.elements.restarts or 0
    state.elements = nil
    log(ctx, "CFG-SCAN done=elements n=" .. tostring(state.elementN) .. " restarts=" .. tostring(rs))
    return true
  end

  -- v0.3.0: one-shot UObjectId-overload probe (after the first control pass
  -- has collected UIDs from ConfigResourceMap.get_elements()).
  if state.scansStarted and not state.uidTried and #state.elemUids > 0 then
    state.uidTried = true
    local ok, err = pcall(try_uid_elements, ctx, g)
    if not ok then onceErr(ctx, "uid", tostring(err)) end
    return true
  end

  local t = state.pri[1]
  if t ~= nil then
    if t.kind == "skill" then
      table.remove(state.pri, 1)
      local ok, err = pcall(process_skill, ctx, g, t)
      if not ok then onceErr(ctx, "skill:" .. tostring(t.meta.key), tostring(err)) end
      return true
    elseif t.kind == "beh" then
      local ok, more = pcall(step_beh, ctx, g, t)
      if not ok then
        onceErr(ctx, "beh:" .. tostring(t.meta.key), tostring(more))
        table.remove(state.pri, 1)
        finish_beh(ctx, t, true)
        return true
      end
      if more then return true end
      table.remove(state.pri, 1)
      finish_beh(ctx, t, false)
      return true
    else
      table.remove(state.pri, 1)
      return true
    end
  end

  if state.scansStarted and not state.doneEmitted and #state.pri == 0 then
    state.doneEmitted = true
    local refs = {}
    for id, cnt in pairs(state.refElem) do refs[#refs + 1] = tostring(id) .. ":" .. tostring(cnt) end
    table.sort(refs)
    log(ctx, "CFG-DONE control=" .. tostring(state.controlN) .. " bullets=" .. tostring(state.bulletN)
      .. " elements=" .. tostring(state.elementN) .. " anims=" .. tostring(state.animN)
      .. " skills=" .. tostring(state.skillN) .. " subDone=" .. tostring(state.subDone)
      .. " viaIface=" .. tostring(state.elemVia.iface or 0)
      .. " viaErm=" .. tostring(state.elemVia.erm or 0)
      .. " viaRaw=" .. tostring(state.elemVia.raw or 0)
      .. " viaView=" .. tostring(state.elemVia.view or 0)
      .. " viaUid=" .. tostring(state.elemVia.uid or 0))
    if #refs > 0 then
      log(ctx, "CFG-ELEM-REF n=" .. tostring(#refs) .. " ids=" .. sanitize(table.concat(refs, ",")))
    end
  end
  return false
end

local function work_tick(ctx, g)
  local started = nil
  if clock ~= nil then
    local ok, t = pcall(clock)
    if ok and type(t) == "number" then started = t end
  end
  local steps = 0
  while true do
    if started ~= nil then
      local ok, t = pcall(clock)
      if ok and type(t) == "number" and (t - started) >= OPTIONS.tickBudget then break end
    elseif steps >= OPTIONS.fallbackStepsPerTick then
      break
    end
    local did = next_work(ctx, g)
    if not did then break end
    steps = steps + 1
    if steps >= 400 then break end
  end
end

-- ---------------------------------------------------------------------------
-- Mod lifecycle
-- ---------------------------------------------------------------------------
function mod.on_start(ctx)
  reset_state()
  log(ctx, "CFGPROBE start-v" .. VERSION)
end

function mod.on_tick(ctx, dt)
  state.elapsed = (state.elapsed or 0) + (dt or 0)
  local ok, ready = pcall(ctx.world_ready)
  if not (ok and ready) then
    state.ready = false
    return
  end
  local g = ctx.game
  if not state.ready then
    state.ready = true
    state.epoch = (state.epoch or 0) + 1
    state.inst = nil
    state.world = nil
    state.worldType = nil
    state.lastDict = {}
    state.errLogged = {}
    state.errCount = 0
    state.mgrErrLogged = false
    state.scansStarted = false
    state.control = nil
    state.bullets = nil
    state.elements = nil
    state.controlN = 0
    state.bulletN = 0
    state.elementN = 0
    state.animN = 0
    state.skillN = 0
    state.subDone = 0
    state.doneEmitted = false
    state.pri = {}
    state.seenAnim = {}
    state.seenSkill = {}
    state.seenSub = {}
    state.queuedSub = {}
    state.seenCtrl = {}
    state.seenBullet = {}
    state.seenElem = {}
    state.seenBeh = {}
    state.elemVia = { iface = 0, erm = 0, raw = 0, view = 0, uid = 0 }
    state.ermType = nil
    state.diagLogged = {}
    state.diagIface = nil
    state.elemUids = {}
    state.uidTried = false
    state.viewTries = 0
    state.viewWorks = nil
    state.viewErrLogged = nil
    state.methodsLogged = false
    state.lastScanDict = nil
    state.nextRescan = 0
    state.heroSig = {}
    state.heroes = {}
    state.seenActive = {}
    state.refElem = {}
    state.nextPoll = state.elapsed -- poll immediately
    log(ctx, "CFGPROBE WORLD epoch=" .. tostring(state.epoch))
    local okA, wt = pcall(g.find, "Lens.Gameplay.Modules.Azur", "AzurWorld")
    if okA and wt ~= nil then state.worldType = wt end
    local okH, helper = pcall(g.find, "Azur.Core.MMap", "ConfigInterfaceHelper")
    if okH and helper ~= nil then state.cfgHelper = helper end
    local okE, erm = pcall(g.find, "Lens.Gameplay.Modules.BigWorld", "ElementRuntimeTypeMap")
    if okE and erm ~= nil then state.ermType = erm end
    log(ctx, "CFG-DIAG helper=" .. tostring(state.cfgHelper ~= nil)
      .. " erm=" .. tostring(state.ermType ~= nil))
  end

  if state.world == nil and state.worldType ~= nil then
    local okI, world = pcall(g.invoke, state.worldType, "get_Instance", {})
    if okI and world ~= nil then state.world = world end
  end
  if state.inst == nil then
    local inst, how = get_manager(g, state.world, state.worldType)
    if inst ~= nil then
      state.inst = inst
      log(ctx, "CFGPROBE manager via=" .. tostring(how))
      emit_dicts(ctx, g, true)
      start_scans(ctx, g)
    elseif not state.mgrErrLogged then
      state.mgrErrLogged = true
      log(ctx, "CFG-ERR mgr SkillConfigManager instance not found yet (" .. tostring(how) .. ")")
    end
  end

  if state.inst ~= nil then
    -- Counts are cheap and reveal when the game loads more configs.
    if state.elapsed >= state.nextPoll then
      state.nextPoll = state.elapsed + OPTIONS.pollInterval
      emit_dicts(ctx, g, false)
      maybe_rescan(ctx, g)
      -- one-shot diagnostic: is a g.methods() descriptor usable to select an
      -- overload? (ReadAsInterface/ParseToElement are overloaded; g.invoke by
      -- name reports Method signature unavailable.) Diagnostic only.
      if not state.methodsLogged and state.cfgHelper ~= nil then
        state.methodsLogged = true
        local okm, list = pcall(g.methods, state.cfgHelper)
        if okm and type(list) == "table" then
          log(ctx, "CFG-DIAG methods helper n=" .. tostring(#list))
          for i = 1, math.min(#list, 8) do
            local m = list[i]
            local parts = {}
            if type(m) == "table" then
              for _, k in ipairs({ "name", "params", "ret", "static", "signature", "id", "declaringType" }) do
                local v = m[k]
                if v ~= nil then parts[#parts + 1] = k .. "=" .. sanitize(tostring(v)) end
              end
            else
              parts[#parts + 1] = tostring(m)
            end
            log(ctx, "CFG-DIAG method n=" .. tostring(i) .. " " .. table.concat(parts, " "))
          end
        else
          log(ctx, "CFG-DIAG methods helper err=" .. sanitize(tostring(list)))
        end
      end
      local okR, err = pcall(poll_runtime, ctx, g)
      if not okR then onceErr(ctx, "runtime", tostring(err)) end
      return
    end
  end

  if state.inst ~= nil and state.scansStarted then
    local okW, err = pcall(work_tick, ctx, g)
    if not okW then onceErr(ctx, "work", tostring(err)) end
  end
end

function mod.on_stop(ctx)
  log(ctx, "CFGPROBE stop-v" .. VERSION)
end

return mod
