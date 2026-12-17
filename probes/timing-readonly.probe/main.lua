local mod = {}
local elapsed = 0
local init = false
local lastCount = -1
local nextPoll = 0
local lastRt = {}
local lastInfo = {}
local errLogged = {}
local function log(ctx, s) pcall(ctx.log, 'PROBE ' .. tostring(s)) end
local function onceErr(ctx, key, msg) if not errLogged[key] then errLogged[key]=true; log(ctx, 'RT-ERR '..key..' '..tostring(msg)) end end
local function pick(g, obj, names)
  if obj == nil then return nil end
  for _, n in ipairs(names) do local ok, v = pcall(g.get, obj, n); if ok and v ~= nil then return v end end
  for _, n in ipairs(names) do local ok, v = pcall(g.invoke, obj, 'get_' .. n, {}); if ok and v ~= nil then return v end end
  return nil
end
local function array_items(g, v)
  if v == nil then return {} end
  if type(v) == 'table' then local out={} for _,x in ipairs(v) do out[#out+1]=x end return out end
  local n
  for _, m in ipairs({'get_Count','get_Length'}) do local ok,x=pcall(g.invoke,v,m,{}); if ok and type(x)=='number' then n=x; break end end
  if not n then return {} end
  local out={}; local oke,en=pcall(g.invoke,v,'GetEnumerator',{})
  if oke and en then for i=1,n+5 do local okm,more=pcall(g.invoke,en,'MoveNext',{}); if not(okm and more) then break end; local okc,x=pcall(g.invoke,en,'get_Current',{}); if okc and x~=nil then out[#out+1]=x end end end
  return out
end
local function dict_kv(g, d)
  local out={}
  if d == nil then return out end
  local okk, keys = pcall(g.invoke, d, 'get_Keys', {})
  local okv, vals = pcall(g.invoke, d, 'get_Values', {})
  if okk and okv then
    local ka=array_items(g,keys); local va=array_items(g,vals)
    for i=1,math.min(#ka,#va) do out[#out+1]={key=ka[i], value=va[i]} end
    if #out>0 then return out end
  end
  if okv then for _,v in ipairs(array_items(g,vals)) do out[#out+1]={value=v} end end
  return out
end
local function read_sub(g, sub)
  local vals={}
  for _, f in ipairs({'m_animatedDuration','m_lineDuration','m_fsmDuration','m_animaSpeed','m_freezeDriverActive','m_nonFixedUpdateFrameCount','m_canUpdateMove'}) do
    local ok, v = pcall(g.get, sub, f)
    if ok then vals[#vals+1]=f..'='..tostring(v) else vals[#vals+1]=f..'=ERR' end
  end
  return table.concat(vals,' ')
end
local function read_handle(ctx, g, handle, guid, heroId, src)
  if handle == nil then onceErr(ctx,'noentity:'..tostring(guid),'entity handle nil'); return false end
  local ent = pick(g, handle, {'entity','<entity>k__BackingField'})
  if ent == nil then onceErr(ctx,'noent:'..tostring(guid),'EntityHandle.entity nil'); return false end
  local data = pick(g, ent, {'data','<data>k__BackingField'})
  if data == nil then onceErr(ctx,'nodata:'..tostring(guid),'entity.data nil'); return false end
  local sp = pick(g, data, {'skillProperty','<skillProperty>k__BackingField'})
  if sp == nil then onceErr(ctx,'nosp:'..tostring(guid),'data.skillProperty nil'); return false end
  local skills = array_items(g, pick(g, sp, {'skills','<skills>k__BackingField'}))
  local infoKey='info:'..tostring(guid)..':'..tostring(src)
  local infoSig=tostring(#skills)..'/'..tostring(heroId)
  if lastInfo[infoKey] ~= infoSig then lastInfo[infoKey]=infoSig; log(ctx,'RT-INFO hero='..tostring(guid)..' heroId='..tostring(heroId)..' src='..tostring(src)..' skills='..#skills) end
  for si, skill in ipairs(skills) do
    local spl = pick(g, skill, {'skillPlayer','<skillPlayer>k__BackingField'})
    if spl ~= nil then
      local sidx = pick(g, spl, {'skillIndex','m_skillIndex'})
      local cur = pick(g, spl, {'currentSubSkillIndex','m_currentSubSkillIndex'})
      local cnt = pick(g, spl, {'subSkillCount','m_subSkillCount'})
      local scd = pick(g, spl, {'m_skillControlData'})
      local skillId = nil
      if scd ~= nil then skillId = pick(g, scd, {'skillId'}) end
      local clips = array_items(g, pick(g, spl, {'m_ClipNames','clipNames'}))
      local ck = tostring(guid)..'/'..tostring(sidx)..'/clips'
      local csig = table.concat(clips, ',')
      if lastRt[ck] ~= csig then lastRt[ck]=csig; log(ctx,'RTCLIP hero='..tostring(guid)..' heroId='..tostring(heroId)..' skillIdx='..tostring(sidx)..' skillId='..tostring(skillId)..' clips='..csig) end
      local mp = pick(g, spl, {'m_Index2SubSkillPlayerMap','index2SubSkillPlayerMap'})
      local mp2 = pick(g, spl, {'m_ID2SubSkillPlayerMap','id2SubSkillPlayerMap'})
      local subs = dict_kv(g, mp)
      local subs2 = dict_kv(g, mp2)
      for _, s2 in ipairs(subs2) do subs[#subs+1]=s2 end
      local curSub = pick(g, spl, {'m_currentSubSkillPlayer','currentSubSkillPlayer','subSkillPlayer'})
      if #subs == 0 and curSub ~= nil then subs = {{key='CURRENT', value=curSub}} end
      for _, skv in ipairs(subs) do
        local sub=skv.value
        local sig=read_sub(g,sub)
        local k=tostring(guid)..'/'..tostring(sidx)..'/'..tostring(skv.key)
        if lastRt[k] ~= sig then
          lastRt[k]=sig
          log(ctx,'RT hero='..tostring(guid)..' heroId='..tostring(heroId)..' skillIdx='..tostring(sidx)..' skillId='..tostring(skillId)..' sub='..tostring(skv.key)..' cur='..tostring(cur)..' cnt='..tostring(cnt)..' '..sig)
        end
      end
      if curSub ~= nil then
        local sig=read_sub(g,curSub)
        local k=tostring(guid)..'/'..tostring(sidx)..'/CURRENT'
        if lastRt[k] ~= sig then lastRt[k]=sig; log(ctx,'RT-CUR hero='..tostring(guid)..' heroId='..tostring(heroId)..' skillIdx='..tostring(sidx)..' skillId='..tostring(skillId)..' sub='..tostring(cur)..' '..sig) end
      end
    end
  end
  return true
end
local function read_hero(ctx, g, hd, guid)
  local heroCfg = pick(g, hd, {'heroConfig','<heroConfig>k__BackingField'})
  local heroId = nil
  if heroCfg ~= nil then heroId = pick(g, heroCfg, {'heroId','id','heroConfigId','ID'}) end
  local pidx = pick(g, hd, {'playerIndex','<playerIndex>k__BackingField'})
  local handle = pick(g, hd, {'m_entity','<m_entity>k__BackingField','entity'})
  if handle == nil then onceErr(ctx,'noentity:'..tostring(guid),'hero entity handle nil (HeroManager route)'); return false end
  return read_handle(ctx,g,handle,guid,heroId,'HeroManager#'..tostring(pidx))
end
local function player_formation_snapshot(ctx, g, world, wt)
  local names={'playerMgr','<playerMgr>k__BackingField','m_playerMgr','playerManager','<playerManager>k__BackingField','m_playerManager','PlayerManager','PlayerMgr','<PlayerManager>k__BackingField','<PlayerMgr>k__BackingField','_playerMgr','_playerManager'}
  local pm = pick(g, world, names)
  if pm == nil then pm = pick(g, wt, names) end
  if pm == nil then
    for _,m in ipairs({'get_playerMgr','get_PlayerMgr','get_playerManager','get_PlayerManager'}) do
      local ok,v=pcall(g.invoke, world, m, {}); if ok and v~=nil then pm=v; break end
      ok,v=pcall(g.invoke, wt, m, {}); if ok and v~=nil then pm=v; break end
    end
  end
  if not lastInfo['pmdiag'] then
    lastInfo['pmdiag']=true
    for _,m in ipairs({'get_playerMgr','get_PlayerMgr','get_playerManager','get_PlayerManager'}) do
      local ok,v=pcall(g.invoke, world, m, {}); log(ctx,'RT-DIAG world.'..m..' => '..tostring(ok)..' '..tostring(v))
    end
    local okT,pmt=pcall(g.find,'Azur.Gameplay.PlayerModule','PlayerManager'); log(ctx,'RT-DIAG PlayerManager type => '..tostring(okT)..' '..tostring(pmt))
    if okT and pmt then local okI,v=pcall(g.invoke,pmt,'get_Instance',{}); log(ctx,'RT-DIAG PlayerManager.get_Instance => '..tostring(okI)..' '..tostring(v)) end
  end
  if pm == nil then onceErr(ctx,'noplayermgr','playerMgr nil'); return 0 end
  local md = pick(g, pm, {'myPlayerData','<myPlayerData>k__BackingField'})
  if md == nil then
    local pdc = pick(g, pm, {'m_PlayerDataCenter','<m_PlayerDataCenter>k__BackingField','playerDataCenter'})
    if pdc ~= nil then md = pick(g, pdc, {'myPlayerData','<myPlayerData>k__BackingField'}) end
  end
  if md == nil then local ok, v = pcall(g.invoke, pm, 'get_myPlayerData', {}); if ok and v ~= nil then md=v end end
  if md == nil then onceErr(ctx,'nomyplayerdata','myPlayerData nil'); return 0 end
  local fhDict = pick(g, md, {'formationHeroes','<formationHeroes>k__BackingField'})
  local fhs = dict_kv(g, fhDict)
  if #fhs == 0 then local ok,v=pcall(g.invoke, md, 'GetFormationHero', {}); if ok and v ~= nil then fhs={{key=0,value=v}} end end
  if #fhs == 0 then local ok,v=pcall(g.invoke, md, 'GetHeroEntity', {}); if ok and v ~= nil then if read_handle(ctx,g,v,'myPlayerData','?', 'GetHeroEntity') then return 1 end end end
  onceErr(ctx,'formationcount','formationHeroes='..#fhs)
  local n=0
  for _, kv in ipairs(fhs) do
    local fh=kv.value
    local cd=pick(g, fh, {'createData','<createData>k__BackingField'})
    local hguid=cd and pick(g, cd, {'heroGuid'}) or nil
    local hcfg=cd and pick(g, cd, {'heroConfigId'}) or nil
    local idx=pick(g, fh, {'index','<index>k__BackingField'}) or kv.key
    local handle=nil
    local ok,v=pcall(g.invoke, fh, 'GetHeroEntity', {}); if ok and v ~= nil then handle=v end
    if handle == nil then handle=pick(g, fh, {'heroEntity','<heroEntity>k__BackingField','m_entity'}) end
    if handle ~= nil then
      if read_handle(ctx,g,handle,hguid or ('formation:'..tostring(idx)),hcfg,'formation#'..tostring(idx)) then n=n+1 end
    else
      onceErr(ctx,'fhnoentity:'..tostring(idx),'FormationHero.GetHeroEntity nil heroGuid='..tostring(hguid)..' heroConfigId='..tostring(hcfg))
    end
  end
  return n
end
local function runtime_snapshot(ctx, g)
  local okA, wt = pcall(g.find, 'Lens.Gameplay.Modules.Azur', 'AzurWorld')
  if not (okA and wt) then onceErr(ctx,'noworldtype','AzurWorld type not found'); return end
  local okI, world = pcall(g.invoke, wt, 'get_Instance', {})
  if not (okI and world) then onceErr(ctx,'noworldinst','AzurWorld get_Instance failed: '..tostring(world)); return end
  local formed = 0
  local okP, res = pcall(player_formation_snapshot, ctx, g, world, wt)
  if okP then formed = tonumber(res) or 0 else onceErr(ctx,'playerroute',tostring(res)) end
  if formed > 0 then return end
  local hm = pick(g, world, {'heroMgr','<heroMgr>k__BackingField','m_heroMgr'})
  if hm == nil then hm = pick(g, wt, {'heroMgr','<heroMgr>k__BackingField','m_heroMgr'}) end
  if hm == nil then onceErr(ctx,'noheromgr','heroMgr nil on world and type'); return end
  local heroSources={}
  for _, m in ipairs({'GetHero','GetNormalHero','GetNormalHeroNOGC'}) do
    local okH, v = pcall(g.invoke, hm, m, {})
    if okH and v ~= nil then heroSources[#heroSources+1]=v; onceErr(ctx,'gethero-ok',m..' ok'); break end
  end
  for _, f in ipairs({'m_tmpHeros','<m_tmpHeros>k__BackingField','m_previewHeroList'}) do local v=pick(g,hm,{f}); if v~=nil then heroSources[#heroSources+1]=v end end
  local heroes={}; local seenH={}
  for _,src in ipairs(heroSources) do for _,kv in ipairs(dict_kv(g,src)) do local hd=kv.value; local guid=pick(g,hd,{'guid','<guid>k__BackingField','playerIndex'}) or kv.key; local k= tostring(guid)..':'..tostring(hd); if not seenH[k] then seenH[k]=true; heroes[#heroes+1]={value=hd,key=guid} end end end
  onceErr(ctx,'herocount','heroSources='..#heroSources..' heroEntries='..#heroes)
  for _, kv in ipairs(heroes) do
    local hd=kv.value
    local guid=kv.key
    local okR, err = pcall(read_hero, ctx, g, hd, guid)
    if not okR then onceErr(ctx,'heroerr:'..tostring(guid),tostring(err)) end
  end
  -- last resort: BattleManager known entity dictionaries
  local okBT, bt = pcall(g.find, 'Lens.Gameplay.Modules.BigWorld', 'BattleManager')
  if okBT and bt then
    local okBI, bm = pcall(g.invoke, bt, 'get_Instance', {})
    if okBI and bm then
      local any=0
      for _,f in ipairs({'battleFieldEntityDic','kiBoFieldEntityDic'}) do
        local d=pick(g,bm,{f}); local hd=dict_kv(g,d)
        for _,kv in ipairs(hd) do if kv.value~=nil then local okR=pcall(read_handle,ctx,g,kv.value,'battle:'..tostring(kv.key),'?','BattleManager:'..f); if okR then any=any+1 end end end
      end
      onceErr(ctx,'battlemanager','BattleManager entities read='..any)
    end
  end
end
function mod.on_start(ctx) log(ctx,'start-v11-runtime-first') end
function mod.on_tick(ctx, dt)
  elapsed = elapsed + (dt or 0)
  local ok, ready = pcall(ctx.world_ready)
  if not (ok and ready) then return end
  local g = ctx.game
  if not init then
    init = true; log(ctx,'world_ready at '..string.format('%.1f',elapsed))
    local okT,mgrType=pcall(g.find,'Lens.Gameplay.Modules.BigWorld','SkillConfigManager')
    local oki,inst=pcall(g.invoke,mgrType,'get_Instance',{})
    if oki and inst then mod.inst=inst end
    return
  end
  if elapsed < nextPoll then return end
  nextPoll = elapsed + 0.75
  if mod.inst then
    local okd,dict=pcall(g.get,mod.inst,'m_skillControlConfigDic')
    if okd and dict then
      local okc,cnt=pcall(g.invoke,dict,'get_Count',{})
      if okc and type(cnt)=='number' and cnt ~= lastCount then lastCount=cnt; log(ctx,'WATCH count='..cnt) end
    end
  end
  local okr, err = pcall(runtime_snapshot, ctx, g)
  if not okr then onceErr(ctx,'snapshot',tostring(err)) end
end
function mod.on_stop(ctx) log(ctx,'stop') end
return mod
