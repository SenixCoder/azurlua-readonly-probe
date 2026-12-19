# timespan-readonly.probe v0.3.0

鍙瀹為獙鎺㈤拡锛氭祴 R / 鍏ュ満鏄熸惡鎶€绛夊姩浣滅殑 **real-time** 娈点€乣freezeDriverActive`銆?`canUpdateMove`銆乣m_nonFixedUpdateFrameCount`锛屽苟鍦?`CLK CD` 涓噰鏍疯繍琛屾椂
`Skill.coolDown` 鐨勫綋鍓嶅墿浣?CD锛堢锛夈€?
> v0.2.0 鏄鏌ヤ慨澶嶇増銆?*浠嶆湭瀹炴満鍐掔儫**锛涢娆¤繍琛岃鍏堢‘璁?`TIMEAPI hasU=true`銆?
瀹夎锛氭妸鏈洰褰曞鍒朵负 `AzurLua_SafeRadar/mods/readonly.timespan/`锛屽湪
`enabled.ini` 鐨?`[mods]` 鍔犲叆 `readonly.timespan=1`銆備竴娆″彧寮€杩欎竴涓帰閽堛€?
## 淇鐐?
- **鐪熷疄鏃堕棿**锛歚u` 鏄?`UnityEngine.Time.unscaledTime` 鐩稿 world 寮€濮嬬殑绉掓暟锛?  璋冨害锛?0Hz/10Hz/蹇冭烦锛変紭鍏堢敤 `u`锛屾椂鍋滀腑浠嶇户缁噰鏍枫€?  `wall` 浠嶄繚鐣?`on_tick(dt)` 鐨勭疮璁★紝鍋氬鐓?鍥為€€锛沺arser 浼樺厛鐢?`u`銆?  - 濡傛灉 `TIMEAPI` 鏄剧ず `hasU=false`锛岃鏄?`get_unscaledTime` 涓嶅彲鐢細姝ゆ椂鍙湁
    `wall`锛岃€?`wall` 鏄惁鍙?timeScale 褰卞搷鏈‘璁わ紝**涓嶈涓嬫椂鍋滄湡闂寸殑缁撹**銆?  - `R` 鏃跺仠涓?`HB` 浠嶅簲缁х画锛涜嫢 `HB` 鍋滀綇锛屽厛妫€鏌?`u`/`TIMEAPI`銆?- **CD 璇诲彇澶辫触涓嶅啀褰?0**锛歚CLK CD ... list=... missing=...`銆?  `missing` 涓殑鎶€鑳借В鏋愬櫒璺宠繃锛涘悓鏃跺啓 `CLK ERR cdread:...`銆?  `CoolDown` 鐨勭湡瀹炲瓧娈垫槸 `m_coolDown`锛涗繚鐣?`get_coolDown()` getter fallback銆?- **CD 鍒ゅ畾杩囨护**锛歱arser 榛樿鍙煡 `kind=R`锛涙帓闄?R 鑷繁锛涜姹?`before>0.05`锛?  璺宠繃 R 鏈熼棿鏂板紑濮?澧炲ぇ鐨?CD銆佺己澶辫鏁板拰鏃犱笅闄嶉」锛涚敤杈圭晫鍓嶅悗閲囨牱
  鍋氱嚎鎬ф彃鍊硷紝閬垮厤 10Hz CD 閲囨牱涓?20Hz SUB 杈圭晫閿欎綅銆?- **`nonBlockedS`**锛氭柊澧?`blockedWallS`锛坒reeze 鎴?move=false锛夊拰
  `nonBlockedS = wall - blocked`锛涗繚鐣?`nonFreezeS`銆?  `guess` 浼氭瘮杈?`wallS` / `nonFreezeS` / `nonBlockedS` 涓夎€呫€?- **active 鍒ゅ畾**锛歚freeze=true` 鎴?(`move=false and N>0`)锛涢伩鍏?idle 鐨?  `move=false, N=0` 琛屾墦寮€鍋?span銆?
## 娴嬭瘯娴佺▼

1. 杩涜缁冨満锛岃涓€涓?*闈炵洰鏍囨妧鑳?*锛堝 E锛夋湁鍙鐨勯潪闆跺喎鍗淬€?2. 閲婃斁 R锛岀瓑婕斿嚭缁撴潫骞跺啀绛?2 绉掞紱鍒囦汉瑙﹀彂鍏ュ満鏄熸惡鎶€涔熺収姝ゅ仛銆?3. 鍋滄璁板綍锛岃繍琛岋細

```powershell
node ../../tools/parse_timespan_probe.js path/to/azlua-xxxx.log --json report.json
# 榛樿鍙粰 R 鐨?cdChecks锛涜鏄熸惡鎶€鐢?--kind star-carry锛涘叏閮ㄧ敤 --kind all
```

## 杈撳嚭

- `CLK SUB`锛?0Hz 宸﹀彸鐨勫綋鍓?active sub 鐘舵€侊紱`u` 涓虹湡瀹炴椂闂达紝`wall` 涓?dt 绱銆?- `CLK CD`锛氱害 10Hz锛宍list=skillId:seconds,...`锛堜粎 >0锛夛紝`missing=...`锛堣澶辫触锛夈€?- `CLK HB`锛?s 蹇冭烦锛沗CLK TIMEAPI`锛歚hasU`銆乼ime/unscaledTime/timeScale銆?- parser `spans`锛歚wallS`銆乣freezeWallS`銆乣blockedWallS`銆乣nonFreezeS`銆乣nonBlockedS`銆?  `startWallRaw`/`endWallRaw`銆乣timeSource`銆乣nFirst/nLast/nMax`銆?- parser `cdChecks`锛氫粎 R锛堥粯璁わ級+ 闈炶嚜韬?CD + `before>0.05` + 闈炴柊澧烇紱
  `cdBefore/cdAfter/cdDropS`銆乣cdSamples`銆乣guess`銆?
## 闄愬埗

- 20Hz/10Hz 鏄疆璇㈢洰鏍囷紝涓嶆槸閫愬抚鐪熷€硷紱鐭?freeze 鍙兘婕忛噰銆?- `freezeWallS` 鏄?`m_freezeDriverActive` 瑙傛祴鍊硷紝涓嶇瓑浜?CullEntityTimeScale
  鐨勫畼鏂规椂鍋滃抚锛沗blockedWallS` 鍖呭惈 `move=false`銆?- `guess` 鏄惎鍙戝紡锛屽彧鑳藉垵绛涳紱璇峰悓鏃剁湅 `cdSamples` 涓庡師濮?evidence銆?- 鑻?`hasU=false`锛宍wall` 鍙兘鍙?timeScale 褰卞搷锛屼笉鑳戒綔涓虹湡瀹炴椂闂淬€?- 鏃ュ織鍚?GUID/鏃堕棿鎴筹紱鍏紑鍓嶈鑷鑴辨晱銆?


**米莎 E 回能球注意**：E 掉落 MiShaRecoverBall，吃到会回能；自然回充基线必须在 E 前 idle 段单独测；E 后的 SP 跳变按球/回能处理。
