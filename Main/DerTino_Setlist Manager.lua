-- @description Setlist Manager
-- @version 0.14
-- @author Der-Tino
-- @license GPL-3.0-or-later
-- @link https://github.com/Der-Tino/Reaper-Scripts
-- @donation
--   https://github.com/sponsors/Der-Tino
--   https://ko-fi.com/dertino
-- @changelog
--   First public release (beta).
-- @about
--   # Setlist Manager
--
--   Turns a REAPER project with one region per song into a live setlist you can
--   reorder by drag & drop. Apply rebuilds the project in the new order: items
--   (audio, MIDI, multichannel stems), markers, regions of other lanes, automation
--   and the tempo map move along, and every song starts on a full bar so a
--   continuous click track never jumps.
--
--   - Setlist: include / not played, pauses (bars or seconds, keep / next / custom
--     tempo), overlaps, groups that always move together, insert placeholder songs,
--     swap, shift song content by beats, bars or ms
--   - Presets for different gigs, shareable as .setlist files or text, with a
--     preview that matches songs safely before anything is loaded
--   - Blocks view of the planned show, start times and set length
--   - Fix tab: items running past or outside their song region, region starts,
--     grid drift – each fix shown before it is applied
--   - Marker manager with lane filter, rename, colour, loop; ruler lane editor
--   - Everything is one undo step; the list has its own undo (Ctrl/Cmd+Z)
--
--   Uses REAPER 7 ruler lanes (gig / song / transition lane). Each region gets one
--   stored role, so reloading never changes your assignments.
--
--   Requires the **ReaImGui** extension (available in ReaPack). No SWS needed.
--   Beta: try it on a copy of your show project first.

local VERSION = "0.14"
local r = reaper
local SCRIPT = "Setlist Manager"
local EXT = "SetlistManager"
local PAUSE_PREFIX = "[PAUSE] "
local OVERLAP_PREFIX = "[OVERLAP] "
local OWNER_KEY = "P_EXT:SLM_owner"
local EPS = 1e-4
local MAX_ITEM_ROWS = 300

if not r.ImGui_GetBuiltinPath then
  r.MB("This script needs ReaImGui 0.9 or newer.\n\nInstall via: Extensions > ReaPack > Browse packages > \"ReaImGui\".", SCRIPT, 0)
  return
end
package.path = r.ImGui_GetBuiltinPath() .. '/?.lua;' .. package.path
local ImGui = require 'imgui' '0.9'

local HAS_LANES = (r.GetNumRegionsOrMarkers ~= nil and r.GetRegionOrMarker ~= nil
  and r.GetRegionOrMarkerInfo_Value ~= nil)

local PAUSE_COLOR = r.ColorToNative(110, 110, 110) | 0x1000000
local OVERLAP_COLOR = r.ColorToNative(200, 140, 40) | 0x1000000

local S = {
  entries = {},   -- {uid, kind="song"|"pause"|"overlap", key (region GUID), active, bars, bpm, label}
  roles = {}, rolesDirty = false, byKey = {},
  sel = {}, anchor = nil, fix = nil, gotoTab = nil, zoom = 3, renaming = nil, renameBuf = "", renameFocus = false, gridIssues = nil,
  uid = 0,
  selE = nil,
  cfg = { gigLane = -1, songLane = -1, transLane = -1, parkGap = 8, prefix = "", autoSelect = true, tailMode = false },
  status = "",
  all = {}, songs = {}, trans = {}, nLanes = 0,
  A = nil, Asc = nil,
  history = {},
  pendingDelete = {},
  editName = "", editFor = nil,
  newLaneName = "", laneEdit = {},
  proj = nil, lastState = nil,
}
local MM = { lane = -1, typ = 0, filter = "", sel = nil, editName = "" }

local function nextUid() S.uid = S.uid + 1; return S.uid end
local pauseBars  -- defined before apply()

---------------------------------------------------------------------------
-- Bar helpers
---------------------------------------------------------------------------
local function measureAt(t)
  local _, meas = r.TimeMap2_timeToBeats(0, t)
  return meas
end
local function barTime(m) return r.TimeMap2_beatsToTime(0, 0, m) end
local function floorBar(t)
  local m = measureAt(t + EPS)
  local bt = barTime(m)
  if bt > t + EPS then m = m - 1; bt = barTime(m) end
  return m, bt
end
local function ceilBar(t)
  local m, bt = floorBar(t)
  if t - bt > EPS then m = m + 1; bt = barTime(m) end
  return m, bt
end
local function fmtTime(sec)
  sec = math.max(0, sec or 0)
  return string.format("%d:%02d", math.floor(sec / 60), math.floor(sec % 60))
end
local function startsWith(s, p) return p ~= "" and s:sub(1, #p) == p end
local function indexOf(t, v)
  for i, x in ipairs(t) do if x == v then return i end end
end
local function plural(n, word) return n .. " " .. word .. (n == 1 and "" or "s") end

---------------------------------------------------------------------------
-- Ruler lanes
---------------------------------------------------------------------------
local function laneCount()
  if not HAS_LANES then return 0 end
  return math.floor(r.GetSetProjectInfo(0, "RULER_LANE_COUNT", 0, false))
end
local function laneName(i)
  if i == nil or i < 0 then return "-" end
  local _, n = r.GetSetProjectInfo_String(0, "RULER_LANE_NAME:" .. i, "", false)
  if not n or n == "" then n = "Lane " .. (i + 1) end
  return n
end
local function setLaneName(i, name) r.GetSetProjectInfo_String(0, "RULER_LANE_NAME:" .. i, name, true) end
local function laneVal(key, i) return r.GetSetProjectInfo(0, key .. ":" .. i, 0, false) end
local function setLaneVal(key, i, v) r.GetSetProjectInfo(0, key .. ":" .. i, v, true) end
local function laneHidden(i) return laneVal("RULER_LANE_HIDDEN", i) ~= 0 end
local function laneSet(guid, lane)
  if not HAS_LANES or not guid or guid == "" or lane == nil or lane < 0 then return end
  pcall(function()
    local mk = r.GetRegionOrMarker(0, -1, guid)
    if mk then r.SetRegionOrMarkerInfo_Value(0, mk, "I_LANENUMBER", lane) end
  end)
end
local function addLane(name)
  local n = laneCount()
  local ok = pcall(function() r.GetSetProjectInfo(0, "RULER_LANE_COUNT", n + 1, true) end)
  if not ok or laneCount() ~= n + 1 then return nil end
  setLaneName(n, name)
  r.UpdateTimeline()
  return n
end
local function lanesActive() return HAS_LANES and (S.nLanes or 0) > 0 end

---------------------------------------------------------------------------
-- Markers / regions
---------------------------------------------------------------------------
local function scanWithLanes()
  local list = {}
  for i = 0, r.GetNumRegionsOrMarkers(0) - 1 do
    local mk = r.GetRegionOrMarker(0, i, "")
    if mk then
      local function V(k) return r.GetRegionOrMarkerInfo_Value(0, mk, k) end
      local _, name = r.GetSetRegionOrMarkerInfo_String(0, mk, "P_NAME", "", false)
      local _, guid = r.GetSetRegionOrMarkerInfo_String(0, mk, "GUID", "", false)
      list[#list + 1] = { isrgn = V("B_ISREGION") ~= 0, pos = V("D_STARTPOS"), rend = V("D_ENDPOS"),
        name = name or "", idx = math.floor(V("I_NUMBER")), color = math.floor(V("I_CUSTOMCOLOR")),
        lane = math.floor(V("I_LANENUMBER")), guid = guid }
    end
  end
  return list
end

local function scanMarkers()
  if HAS_LANES then
    local ok, list = pcall(scanWithLanes)
    if ok then
      table.sort(list, function(a, b) return a.pos < b.pos end)
      return list
    end
    HAS_LANES = false
  end
  local list, i = {}, 0
  while true do
    local rv, isrgn, pos, rend, name, idx, color = r.EnumProjectMarkers3(0, i)
    if rv == 0 then break end
    list[#list + 1] = { isrgn = isrgn, pos = pos, rend = rend, name = name, idx = idx, color = color, lane = -1 }
    i = i + 1
  end
  return list
end

local function keyOf(m)
  if m.guid and m.guid ~= "" then return m.guid end
  return (m.isrgn and "#R" or "#M") .. m.idx
end

local function findMarker(isrgn, num)
  for _, m in ipairs(scanMarkers()) do
    if m.isrgn == isrgn and m.idx == num then return m end
  end
end

local function findByKey(key)
  if not key then return nil end
  for _, m in ipairs(scanMarkers()) do
    if keyOf(m) == key then return m end
  end
end

local function setMarker(m, pos, rend, name, color)
  r.SetProjectMarker4(0, m.idx, m.isrgn, pos, m.isrgn and rend or 0, name, color, name == "" and 1 or 0)
  laneSet(m.guid, m.lane)
end

---------------------------------------------------------------------------
-- Roles: every region gets ONE role. Once detected it is stored in the project
-- and never changed by auto-detect again (change it by hand in the Markers tab).
---------------------------------------------------------------------------
local ROLES = { "song", "pause", "overlap", "gig", "other" }
local ROLE_LABEL = { song = "Song", pause = "Pause", overlap = "Overlap", gig = "Gig", other = "Other" }

local function nameIs(n, word)
  return n:find("^" .. word .. "%f[%A]") ~= nil or n:find("^%[" .. word .. "%]") ~= nil
end

local function detectRole(m)
  if not m.isrgn then return "marker" end
  local n = m.name:lower()
  if nameIs(n, "overlap") or nameIs(n, "crossover") then return "overlap" end
  if nameIs(n, "pause") or nameIs(n, "break") or nameIs(n, "umbau") or nameIs(n, "ansage") then return "pause" end
  if lanesActive() then
    if S.cfg.gigLane >= 0 and m.lane == S.cfg.gigLane then return "gig" end
    if S.cfg.transLane >= 0 and m.lane == S.cfg.transLane then return "pause" end
    if S.cfg.songLane >= 0 and m.lane == S.cfg.songLane then
      if S.cfg.prefix ~= "" and not startsWith(m.name, S.cfg.prefix) then return "other" end
      return "song"
    end
    return "other"
  end
  if S.cfg.prefix ~= "" and not startsWith(m.name, S.cfg.prefix) then return "other" end
  return "song"
end

local function roleOf(m)
  if not m.isrgn then return "marker" end
  return S.roles[keyOf(m)] or detectRole(m)
end
local function isSongRegion(m) return roleOf(m) == "song" end
local function isTransRegion(m) local ro = roleOf(m); return ro == "pause" or ro == "overlap" end
local function isGigRegion(m) return roleOf(m) == "gig" end

local function useTransLane() return lanesActive() and S.cfg.transLane >= 0 end
local function transRegionName(e)
  if e.kind == "overlap" then return useTransLane() and "Overlap" or (OVERLAP_PREFIX .. "Overlap") end
  local label = (e.label and e.label ~= "") and e.label or "Pause"
  return useTransLane() and label or (PAUSE_PREFIX .. label)
end

---------------------------------------------------------------------------
-- Serialize / save / load
---------------------------------------------------------------------------
local function newSong(key) return { uid = nextUid(), kind = "song", key = key, active = true } end
local function newPause()
  return { uid = nextUid(), kind = "pause", bars = 8, bpm = 0, label = "Pause", active = true,
    tempoMode = "keep", unit = "bars", secs = 30 }
end
local function newOverlap() return { uid = nextUid(), kind = "overlap", bars = 1, active = true } end

local function serialize()
  local lines = {}
  for _, e in ipairs(S.entries) do
    if e.kind == "song" then
      lines[#lines + 1] = table.concat({ "song", e.key, e.active and "1" or "0", e.group or "" }, "|")
    elseif e.kind == "pause" then
      lines[#lines + 1] = table.concat({ "pause", e.key or "", tostring(e.bars or 8), tostring(e.bpm or 0),
        ((e.label or "Pause"):gsub("[|\n]", " ")), e.group or "", e.tempoMode or "keep", e.unit or "bars",
        tostring(e.secs or 30) }, "|")
    else
      lines[#lines + 1] = table.concat({ "overlap", e.key or "", tostring(e.bars or 1), e.group or "" }, "|")
    end
  end
  return table.concat(lines, "\n")
end

local function parse(data)
  local out = {}
  for line in (data or ""):gmatch("[^\n]+") do
    local f = {}
    for part in (line .. "|"):gmatch("([^|]*)|") do f[#f + 1] = part end
    local key = (f[2] and f[2] ~= "") and f[2] or nil
    if f[1] == "song" and key then
      local e = newSong(key); e.active = f[3] ~= "0"
      e.group = (f[4] and f[4] ~= "") and f[4] or nil
      out[#out + 1] = e
    elseif f[1] == "pause" then
      local e = newPause(); e.key = key; e.bars = tonumber(f[3]) or 8; e.bpm = tonumber(f[4]) or 0
      e.label = (f[5] and f[5] ~= "") and f[5] or "Pause"
      e.group = (f[6] and f[6] ~= "") and f[6] or nil
      e.tempoMode = (f[7] and f[7] ~= "") and f[7] or (e.bpm > 0 and "custom" or "keep")
      e.unit = (f[8] == "sec") and "sec" or "bars"
      e.secs = tonumber(f[9]) or 30
      out[#out + 1] = e
    elseif f[1] == "overlap" then
      local e = newOverlap(); e.key = key; e.bars = tonumber(f[3]) or 1
      e.group = (f[4] and f[4] ~= "") and f[4] or nil
      out[#out + 1] = e
    end
  end
  return out
end

local function serializeRoles()
  local lines = {}
  for k, v in pairs(S.roles) do lines[#lines + 1] = k .. "=" .. v end
  table.sort(lines)
  return table.concat(lines, "\n")
end

local function save()
  r.SetProjExtState(0, EXT, "entries6", serialize())
  r.SetProjExtState(0, EXT, "roles6", serializeRoles())
  r.SetProjExtState(0, EXT, "cfg6", string.format("%d|%d|%d|%d|%s|%d|%d", S.cfg.gigLane, S.cfg.songLane,
    S.cfg.transLane, S.cfg.parkGap, (S.cfg.prefix:gsub("[|\n]", "")), S.cfg.autoSelect and 1 or 0,
    S.cfg.tailMode and 1 or 0))
  S.rolesDirty = false
end

local function setRole(key, role)
  S.roles[key] = role
  S.rolesDirty = true
end

-- list history (own undo for list edits; project edits go through REAPER undo)
local function pushList()
  S.history[#S.history + 1] = { kind = "list", data = serialize() }
  if #S.history > 100 then table.remove(S.history, 1) end
end
local function pushProject() S.history[#S.history + 1] = { kind = "project" } end

---------------------------------------------------------------------------
-- Sync with project
---------------------------------------------------------------------------
local function tempoMarkerTimes()
  local t = {}
  for i = 0, r.CountTempoTimeSigMarkers(0) - 1 do
    local _, tp = r.GetTempoTimeSigMarker(0, i)
    t[#t + 1] = tp
  end
  return t
end

-- Build a setlist from the timeline: songs, pause/overlap regions, and detected
-- gaps (-> pause) and overlaps between neighbouring songs (-> overlap).
local function timelineEntries(all, keepActive)
  local out = {}
  local prevSong, transSincePrev = nil, false
  for _, m in ipairs(all) do
    local ro = m.isrgn and roleOf(m)
    if ro == "song" then
      if prevSong and not transSincePrev then
        local endBar = ceilBar(prevSong.rend)
        local startBar = floorBar(m.pos)
        if startBar < endBar then
          local e = newOverlap(); e.bars = endBar - startBar; out[#out + 1] = e
        elseif startBar - endBar >= 1 then
          local e = newPause(); e.bars = startBar - endBar; out[#out + 1] = e
        end
      end
      local e = newSong(keyOf(m))
      if keepActive and keepActive[e.key] ~= nil then e.active = keepActive[e.key] end
      out[#out + 1] = e
      prevSong, transSincePrev = m, false
    elseif ro == "pause" or ro == "overlap" then
      local e = (ro == "overlap") and newOverlap() or newPause()
      e.key = keyOf(m)
      e.bars = math.max(1, ceilBar(m.rend) - floorBar(m.pos))
      if ro == "pause" then
        local label = m.name
        if startsWith(label, PAUSE_PREFIX) then label = label:sub(#PAUSE_PREFIX + 1) end
        e.label = label ~= "" and label or "Pause"
      end
      out[#out + 1] = e
      transSincePrev = true
    end
  end
  local a, b = {}, {}
  for _, e in ipairs(out) do if e.active then a[#a + 1] = e else b[#b + 1] = e end end
  for _, e in ipairs(b) do a[#a + 1] = e end
  return a
end

local function sync()
  S.nLanes = laneCount()
  local all = scanMarkers()
  local tms = tempoMarkerTimes()
  local songs, trans, songList, byKey = {}, {}, {}, {}
  for _, m in ipairs(all) do
    local key = keyOf(m)
    byKey[key] = m
    if m.isrgn then
      -- freeze roles once they are detected (only for real roles, not "other")
      if not S.roles[key] then
        local d = detectRole(m)
        if d ~= "other" and d ~= "marker" and (not lanesActive() or S.cfg.songLane >= 0) then setRole(key, d) end
      end
      local ro = roleOf(m)
      if ro == "pause" or ro == "overlap" then
        trans[key] = m
      elseif ro == "song" then
        m.num, m.den, m.bpm = r.TimeMap_GetTimeSigAtTime(0, m.pos)
        m.endNum, m.endDen, m.endBpm = r.TimeMap_GetTimeSigAtTime(0, math.max(m.pos, m.rend - EPS))
        m.changes = 0
        local startBar, startBarT = floorBar(m.pos)
        local endBar = ceilBar(m.rend)
        m.bars = endBar - startBar
        m.ofs = m.pos - startBarT                    -- region start after the bar line
        m.span = barTime(endBar) - startBarT         -- whole bars the song occupies
        m.tempoList = { string.format("bar 1:  %d/%d  ·  %g BPM", m.num, m.den, math.floor(m.bpm * 100 + 0.5) / 100) }
        for _, tp in ipairs(tms) do
          if tp > m.pos + 0.01 and tp < m.rend - 0.01 then
            m.changes = m.changes + 1
            local n, d, b = r.TimeMap_GetTimeSigAtTime(0, tp + EPS)
            m.tempoList[#m.tempoList + 1] = string.format("bar %d:  %d/%d  ·  %g BPM", floorBar(tp) - startBar + 1, n, d,
              math.floor(b * 100 + 0.5) / 100)
          end
        end
        songs[key] = m
        songList[#songList + 1] = m
      end
    end
  end
  S.all, S.songs, S.trans, S.byKey = all, songs, trans, byKey

  local kept, seen, selOk = {}, {}, false
  for _, e in ipairs(S.entries) do
    local keep = true
    if e.kind == "song" then
      keep = songs[e.key] ~= nil and not seen[e.key]
      if keep then seen[e.key] = true end
    elseif e.key and not trans[e.key] then
      e.key = nil
    end
    if keep then
      kept[#kept + 1] = e
      if e == S.selE then selOk = true end
    end
  end
  for _, m in ipairs(songList) do
    if not seen[keyOf(m)] then kept[#kept + 1] = newSong(keyOf(m)) end
  end
  S.entries = kept
  if not selOk then S.selE = nil end
  if S.rolesDirty then save() end
end

local function autoDetectLanes()
  S.cfg.gigLane, S.cfg.songLane, S.cfg.transLane = -1, -1, -1
  for i = 0, laneCount() - 1 do
    local n = laneName(i):lower()
    if S.cfg.gigLane < 0 and (n:find("gig") or n:find("show") or n:find("konzert")) then S.cfg.gigLane = i
    elseif S.cfg.songLane < 0 and n:find("song") then S.cfg.songLane = i
    elseif S.cfg.transLane < 0 and (n:find("pause") or n:find("transition") or n:find("übergang")) then S.cfg.transLane = i end
  end
end

local function load()
  S.entries, S.selE, S.A, S.history, S.pendingDelete, S.roles = {}, nil, nil, {}, {}, {}
  S.sel, S.anchor, S.renaming, S.gridIssues = {}, nil, nil, nil
  S.presets, S.currentPreset, S.preview = {}, nil, nil
  local _, data = r.GetProjExtState(0, EXT, "entries6")
  local _, cfg = r.GetProjExtState(0, EXT, "cfg6")
  local _, roles = r.GetProjExtState(0, EXT, "roles6")
  for line in (roles or ""):gmatch("[^\n]+") do
    local k, v = line:match("^(.-)=(%a+)$")
    if k then S.roles[k] = v end
  end
  if cfg and cfg ~= "" then
    local f = {}
    for part in (cfg .. "|"):gmatch("([^|]*)|") do f[#f + 1] = part end
    S.cfg.gigLane = tonumber(f[1]) or -1
    S.cfg.songLane = tonumber(f[2]) or -1
    S.cfg.transLane = tonumber(f[3]) or -1
    S.cfg.parkGap = tonumber(f[4]) or 8
    S.cfg.prefix = f[5] or ""
    S.cfg.autoSelect = f[6] ~= "0"
    S.cfg.tailMode = f[7] == "1"
  else
    S.cfg.parkGap, S.cfg.prefix, S.cfg.autoSelect = 8, "", true
    autoDetectLanes()
  end
  S.nLanes = laneCount()
  if data and data ~= "" then
    S.entries = parse(data)
  else
    sync()  -- detect + freeze roles first
    S.entries = timelineEntries(scanMarkers())
  end
  sync()
end

local function displayOrder()
  local d = {}
  for _, e in ipairs(S.entries) do if e.active then d[#d + 1] = e end end
  local nA = #d
  for _, e in ipairs(S.entries) do if not e.active then d[#d + 1] = e end end
  return d, nA
end

---------------------------------------------------------------------------
-- Analysis (read only)
---------------------------------------------------------------------------
local function analyze()
  local all = scanMarkers()
  local rgnByKey, rgnByIdx = {}, {}
  for _, m in ipairs(all) do if m.isrgn then rgnByKey[keyOf(m)] = m; rgnByIdx[m.idx] = m end end

  local function mkOwner(e, m)
    local am, at = floorBar(m.pos)
    local num, den, bpm = r.TimeMap_GetTimeSigAtTime(0, at)
    return { entry = e, key = keyOf(m), m = m, start = m.pos, rend = m.rend, name = m.name, color = m.color,
      anchor = at, anchorMeas = am, num = num, den = den, bpm = bpm, startLin = false, tempo = {} }
  end

  local owners, ownerByKey, managed = {}, {}, {}
  for _, e in ipairs(S.entries) do
    e._owner, e._start, e._end = nil, nil, nil
    local m = e.key and rgnByKey[e.key]
    if m then
      if e.kind == "song" and isSongRegion(m) or e.kind == "pause" and isTransRegion(m) then
        local o = mkOwner(e, m)
        e._owner = o
        owners[#owners + 1] = o
        ownerByKey[keyOf(m)] = o
        managed[keyOf(m)] = true
      elseif e.kind == "overlap" and isTransRegion(m) then
        managed[keyOf(m)] = true
      end
    end
  end
  if #owners == 0 then return nil end

  table.sort(owners, function(a, b) return a.anchor < b.anchor end)
  local lastOwner = owners[#owners]
  local function ownerAt(p)
    local found
    for k = 1, #owners do
      if p >= owners[k].anchor - EPS then found = owners[k] else break end
    end
    if found == lastOwner and p > lastOwner.rend + EPS then return nil end
    return found
  end

  local items, byEntry = {}, {}
  for i = 0, r.CountMediaItems(0) - 1 do
    local it = r.GetMediaItem(0, i)
    local pos = r.GetMediaItemInfo_Value(it, "D_POSITION")
    local _, ov = r.GetSetMediaItemInfo_String(it, OWNER_KEY, "", false)
    local auto = ownerAt(pos)
    local owner, state = auto, "auto"
    if ov == "EXCLUDE" then
      owner, state = nil, "excluded"
    elseif ov and ov ~= "" then
      local inc = ownerByKey[ov]
      if not inc and tonumber(ov) then  -- pins from older versions (region number)
        local pm = rgnByIdx[tonumber(ov)]
        inc = pm and ownerByKey[keyOf(pm)]
      end
      if inc then owner, state = inc, "included" end
    end
    local len = r.GetMediaItemInfo_Value(it, "D_LENGTH")
    local x = { it = it, pos = pos, len = len, owner = owner, state = state,
      mode = r.GetMediaItemInfo_Value(it, "C_BEATATTACHMODE") }
    items[#items + 1] = x
    local listOwner = owner or (state == "excluded" and auto) or nil
    if listOwner then
      local l = byEntry[listOwner.entry]
      if not l then l = {}; byEntry[listOwner.entry] = l end
      l[#l + 1] = x
    end
    if owner then owner.itemEnd = math.max(owner.itemEnd or 0, pos + len) end
  end

  local marks, gigs = {}, {}
  for _, m in ipairs(all) do
    if isGigRegion(m) then
      gigs[#gigs + 1] = m
    elseif not (m.isrgn and managed[keyOf(m)]) then
      marks[#marks + 1] = { m = m, owner = ownerAt(m.pos) }
    end
  end

  local delIdx = {}
  for i = 0, r.CountTempoTimeSigMarkers(0) - 1 do
    local _, tpos, _, _, bpm, num, den, lin = r.GetTempoTimeSigMarker(0, i)
    local o = ownerAt(tpos)
    if o then
      delIdx[#delIdx + 1] = i
      if math.abs(tpos - o.anchor) <= EPS then
        o.startLin = lin
      else
        local mm, mt = floorBar(tpos)
        o.tempo[#o.tempo + 1] = { off = tpos - o.anchor, measOff = mm - o.anchorMeas,
          onBar = math.abs(mt - tpos) <= EPS, bpm = bpm, num = num, den = den, lin = lin }
      end
    elseif tpos > lastOwner.rend then
      lastOwner.tempoAfter = true
    end
  end

  local envs = {}
  local master = r.GetMasterTrack(0)
  local tempoEnv = r.GetTrackEnvelopeByChunkName(master, "<TEMPOENVEX")
  local function collectTrack(tr)
    for ei = 0, r.CountTrackEnvelopes(tr) - 1 do
      local env = r.GetTrackEnvelope(tr, ei)
      if env ~= tempoEnv then
        local E = { env = env, pts = {}, ais = {} }
        for pi = 0, r.CountEnvelopePointsEx(env, -1) - 1 do
          local _, t, v, sh, ten, sel = r.GetEnvelopePointEx(env, -1, pi)
          E.pts[#E.pts + 1] = { t = t, v = v, sh = sh, ten = ten, sel = sel, owner = ownerAt(t) }
        end
        for ai = 0, r.CountAutomationItems(env) - 1 do
          local p = r.GetSetAutomationItemInfo(env, ai, "D_POSITION", 0, false)
          E.ais[#E.ais + 1] = { i = ai, pos = p, owner = ownerAt(p) }
        end
        if #E.pts > 0 or #E.ais > 0 then envs[#envs + 1] = E end
      end
    end
  end
  collectTrack(master)
  for ti = 0, r.CountTracks(0) - 1 do collectTrack(r.GetTrack(0, ti)) end

  return { owners = owners, ownerByKey = ownerByKey, lastOwner = lastOwner, items = items, byEntry = byEntry,
    marks = marks, gigs = gigs, delIdx = delIdx, envs = envs }
end

local function getAnalysis()
  local sc = r.GetProjectStateChangeCount(0)
  if S.A == nil or S.Asc ~= sc then
    S.A = analyze() or false
    S.Asc = sc
    S.fix = nil
  end
  return S.A or nil
end

local function selectItems(list)
  r.PreventUIRefresh(1)
  r.SelectAllMediaItems(0, false)
  for _, x in ipairs(list) do
    local it = (type(x) == "table") and x.it or x
    if r.ValidatePtr2(0, it, "MediaItem*") then r.SetMediaItemSelected(it, true) end
  end
  r.PreventUIRefresh(-1)
  r.UpdateArrange()
end

---------------------------------------------------------------------------
-- Apply
---------------------------------------------------------------------------
-- pause length in whole bars (seconds are rounded up to full bars so the click stays on the grid)
pauseBars = function(e, t)
  if e.unit ~= "sec" then return math.max(1, math.floor(e.bars or 8)) end
  local num, den, bpm = r.TimeMap_GetTimeSigAtTime(0, t)
  local barSec = num * (60 / bpm) * (4 / den)
  return math.max(1, math.ceil((e.secs or 30) / barSec - 1e-3))
end

local function apply()
  sync()
  pushProject()
  r.Undo_BeginBlock2(0)
  r.PreventUIRefresh(1)

  for key in pairs(S.pendingDelete) do
    local m = findByKey(key)
    if m and isTransRegion(m) then r.DeleteProjectMarker(0, m.idx, true) end
    S.roles[key] = nil
  end
  S.pendingDelete = {}

  local A = analyze()
  if not A then
    r.PreventUIRefresh(-1)
    r.Undo_EndBlock2(0, "Setlist: apply (nothing to do)", -1)
    S.status = "No songs found."
    return
  end

  for _, x in ipairs(A.items) do r.SetMediaItemInfo_Value(x.it, "C_BEATATTACHMODE", 0) end
  table.sort(A.delIdx, function(a, b) return a > b end)
  for _, i in ipairs(A.delIdx) do r.DeleteTempoTimeSigMarker(0, i) end

  local ours = {}
  local function insMeasure(m, bpm, num, den, lin)
    r.SetTempoTimeSigMarker(0, -1, -1, m, 0, bpm, num or 0, den or 0, lin or false)
    ours[#ours + 1] = barTime(m)
  end
  local function insTime(t, bpm, num, den, lin)
    r.SetTempoTimeSigMarker(0, -1, t, -1, -1, bpm, num or 0, den or 0, lin or false)
    ours[#ours + 1] = t
  end
  local function deleteOursFrom(t)
    for i = r.CountTempoTimeSigMarkers(0) - 1, 0, -1 do
      local _, tp = r.GetTempoTimeSigMarker(0, i)
      if tp >= t - EPS then
        for k = #ours, 1, -1 do
          if math.abs(ours[k] - tp) <= EPS then
            r.DeleteTempoTimeSigMarker(0, i)
            table.remove(ours, k)
            break
          end
        end
      end
    end
  end
  local function insertInner(o, m, t)
    local n = #o.tempo
    for k, tm in ipairs(o.tempo) do
      local lin = tm.lin and k < n
      local hasTS = tm.num and tm.num > 0
      if hasTS and tm.onBar then
        insMeasure(m + tm.measOff, tm.bpm, tm.num, tm.den, lin)
      else
        insTime(t + tm.off, tm.bpm, hasTS and tm.num or 0, hasTS and tm.den or 0, lin)
      end
    end
  end

  local order, nA = displayOrder()
  local cursor = A.owners[1].anchorMeas
  local lastSongStartM
  local pendingOv, ovEntries = 0, {}
  local nSongs, maxEnd = 0, 0
  local gigStart, gigEnd
  local unusedOverlaps = {}

  for k, e in ipairs(order) do
    if k == nA + 1 then
      for _, ov in ipairs(ovEntries) do unusedOverlaps[#unusedOverlaps + 1] = ov end
      pendingOv, ovEntries, lastSongStartM = 0, {}, nil
      if gigEnd then cursor = ceilBar(gigEnd) + math.max(0, S.cfg.parkGap) end
    end
    local blockStart, blockEnd
    if e.kind == "song" and e._owner then
      local o = e._owner
      local startM = cursor
      if pendingOv > 0 and lastSongStartM then startM = math.max(lastSongStartM + 1, cursor - pendingOv) end
      deleteOursFrom(barTime(startM))
      insMeasure(startM, o.bpm, o.num, o.den, o.startLin and #o.tempo > 0)
      local t = barTime(startM)
      insertInner(o, startM, t)
      o.newAnchor = t
      local songEnd = o.rend
      if S.cfg.tailMode and o.itemEnd and o.itemEnd > songEnd then songEnd = o.itemEnd end
      local endT = t + (songEnd - o.anchor)
      e._start, e._end = t + (o.start - o.anchor), t + (o.rend - o.anchor)
      local ovBars = cursor - startM
      for _, ov in ipairs(ovEntries) do
        if ovBars > 0 then ov._start, ov._end = t, barTime(startM + ovBars)
        else unusedOverlaps[#unusedOverlaps + 1] = ov end
      end
      pendingOv, ovEntries = 0, {}
      lastSongStartM = startM
      cursor = math.max(ceilBar(endT), startM + 1)
      blockStart, blockEnd = e._start, endT
      if k <= nA then nSongs = nSongs + 1 end
    elseif e.kind == "pause" then
      for _, ov in ipairs(ovEntries) do unusedOverlaps[#unusedOverlaps + 1] = ov end
      pendingOv, ovEntries = 0, {}
      deleteOursFrom(barTime(cursor))
      local tb, tn, td
      if e.tempoMode == "next" then
        for j = k + 1, #order do
          local x = order[j]
          if (j <= nA) ~= (k <= nA) then break end
          if x.kind == "song" and x._owner then tb, tn, td = x._owner.bpm, x._owner.num, x._owner.den; break end
        end
      elseif e.tempoMode == "custom" and (e.bpm or 0) > 0 then
        tn, td = r.TimeMap_GetTimeSigAtTime(0, barTime(cursor))
        tb = e.bpm
      end
      if tb then insMeasure(cursor, tb, tn, td, false) end
      local ps = barTime(cursor)
      local bars = pauseBars(e, ps)
      if e._owner then insertInner(e._owner, cursor, ps); e._owner.newAnchor = ps end
      e._start, e._end = ps, barTime(cursor + bars)
      cursor = cursor + bars
      blockStart, blockEnd = e._start, e._end
    elseif e.kind == "overlap" then
      if lastSongStartM then
        pendingOv = pendingOv + math.max(1, math.floor(e.bars or 1))
        ovEntries[#ovEntries + 1] = e
      else
        unusedOverlaps[#unusedOverlaps + 1] = e
      end
    end
    if blockEnd then
      if blockEnd > maxEnd then maxEnd = blockEnd end
      if k <= nA then
        gigStart = gigStart or blockStart
        gigEnd = math.max(gigEnd or blockEnd, blockEnd)
      end
    end
  end
  for _, ov in ipairs(ovEntries) do unusedOverlaps[#unusedOverlaps + 1] = ov end

  local function newT(o, t)
    if o and o.newAnchor then return o.newAnchor + (t - o.anchor) end
    return t
  end

  local nMoved, firstLoose = 0, math.huge
  for _, x in ipairs(A.items) do
    local np = newT(x.owner, x.pos)
    if math.abs(np - x.pos) > 1e-9 then nMoved = nMoved + 1 end
    r.SetMediaItemInfo_Value(x.it, "D_POSITION", np)
    if not x.owner and x.pos > A.owners[1].anchor and x.pos < firstLoose then firstLoose = x.pos end
  end
  for _, x in ipairs(A.items) do r.SetMediaItemInfo_Value(x.it, "C_BEATATTACHMODE", x.mode) end

  for _, x in ipairs(A.marks) do
    local mk = x.m
    local np = newT(x.owner, mk.pos)
    setMarker(mk, np, np + (mk.rend - mk.pos), mk.name, mk.color)
  end

  -- songs, pauses, overlaps
  for _, ov in ipairs(unusedOverlaps) do
    local m = findByKey(ov.key)
    if m then r.DeleteProjectMarker(0, m.idx, true); S.roles[ov.key] = nil end
    ov.key = nil
  end
  local function placeTrans(e, color)
    local name = transRegionName(e)
    local m = findByKey(e.key)
    if m then
      setMarker(m, e._start, e._end, name, m.color)
    else
      local idx = r.AddProjectMarker2(0, true, e._start, e._end, name, -1, color)
      local nm = findMarker(true, idx)
      if nm then
        if useTransLane() then laneSet(nm.guid, S.cfg.transLane) end
        e.key = keyOf(nm)
        S.roles[e.key] = e.kind
      end
    end
  end
  for _, e in ipairs(S.entries) do
    if e._start then
      if e.kind == "song" then
        setMarker(e._owner.m, e._start, e._end, e._owner.name, e._owner.color)
      elseif e.kind == "pause" then
        placeTrans(e, PAUSE_COLOR)
      else
        placeTrans(e, OVERLAP_COLOR)
      end
    end
  end
  if lanesActive() and S.cfg.gigLane >= 0 and gigStart and gigEnd then
    local g = A.gigs[1]
    if g then
      setMarker(g, gigStart, gigEnd, g.name, g.color)
    else
      local idx = r.AddProjectMarker2(0, true, gigStart, gigEnd, "Gig", -1, 0)
      local nm = findMarker(true, idx)
      if nm then laneSet(nm.guid, S.cfg.gigLane) end
    end
  end

  for _, E in ipairs(A.envs) do
    if #E.pts > 0 then
      r.DeleteEnvelopePointRangeEx(E.env, -1, -1e9, 1e9)
      for _, p in ipairs(E.pts) do
        r.InsertEnvelopePointEx(E.env, -1, newT(p.owner, p.t), p.v, p.sh, p.ten, p.sel, true)
      end
      r.Envelope_SortPointsEx(E.env, -1)
    end
    for _, a in ipairs(E.ais) do
      r.GetSetAutomationItemInfo(E.env, a.i, "D_POSITION", newT(a.owner, a.pos), true)
    end
  end

  r.PreventUIRefresh(-1)
  r.UpdateTimeline()
  r.UpdateArrange()
  r.Undo_EndBlock2(0, "Setlist: apply", -1)

  local notes = {}
  if firstLoose < math.huge and maxEnd > firstLoose then
    notes[#notes + 1] = "Note: the show now runs into items that were behind the last song."
  end
  if #unusedOverlaps > 0 then
    notes[#notes + 1] = "Overlaps that are not directly between two songs were ignored."
  end
  save()
  S.A = nil
  S.status = string.format("Applied: %s, %s moved, gig length %s.", plural(nSongs, "song"), plural(nMoved, "item"),
    fmtTime((gigEnd or 0) - (gigStart or 0)))
  if #notes > 0 then S.status = S.status .. "\n" .. table.concat(notes, "\n") end
end

---------------------------------------------------------------------------
-- Edit actions
---------------------------------------------------------------------------
local function undo()
  local h = table.remove(S.history)
  if h and h.kind == "list" then
    S.entries = parse(h.data)
    S.selE, S.A, S.sel, S.anchor = nil, nil, {}, nil
    save()
    sync()
    S.status = "Undo: setlist change."
    return
  end
  local name = r.Undo_CanUndo2(0)
  if name then
    r.Undo_DoUndo2(0)
    S.status = "Undo: " .. name
  else
    S.status = "Nothing to undo."
  end
end

local function entryName(e)
  if not e then return "" end
  if e.kind == "song" then return S.songs[e.key] and S.songs[e.key].name or "?" end
  if e.kind == "pause" then return e.label or "Pause" end
  return "Overlap"
end

-- Item override stored on the item: <song/pause key> = include, "EXCLUDE" = exclude, "" = auto
local function setItemsOwnerList(items, value, what)
  if #items == 0 then S.status = "No items selected in the arrange view."; return end
  pushProject()
  r.Undo_BeginBlock2(0)
  for _, it in ipairs(items) do r.GetSetMediaItemInfo_String(it, OWNER_KEY, value, true) end
  r.Undo_EndBlock2(0, "Setlist: " .. what, -1)
  S.A, S.fix = nil, nil
  S.status = string.format("%s: %s.", what, plural(#items, "item"))
end
local function selectedArrangeItems()
  local l = {}
  for i = 0, r.CountSelectedMediaItems(0) - 1 do l[#l + 1] = r.GetSelectedMediaItem(0, i) end
  return l
end
local function includeSel(e)
  if e and e.key then setItemsOwnerList(selectedArrangeItems(), e.key, "Included in \"" .. entryName(e) .. "\"") end
end
local function excludeSel() setItemsOwnerList(selectedArrangeItems(), "EXCLUDE", "Excluded (they stay where they are)") end
local function resetSel() setItemsOwnerList(selectedArrangeItems(), "", "Back to auto") end

-- groups ----------------------------------------------------------------------
local function expandGroups(list)
  local want = {}
  for _, e in ipairs(list) do
    want[e] = true
    if e.group then
      for _, x in ipairs(S.entries) do if x.group == e.group then want[x] = true end end
    end
  end
  local out = {}
  for _, e in ipairs(displayOrder()) do if want[e] then out[#out + 1] = e end end
  return out
end
local function groupColor(g)
  local h = 0
  for i = 1, #g do h = (h * 31 + g:byte(i)) % 360 end
  local rr, gg, bb = ImGui.ColorConvertHSVtoRGB(h / 360, 0.55, 0.95)
  return (math.floor(rr * 255) << 24) | (math.floor(gg * 255) << 16) | (math.floor(bb * 255) << 8) | 0xFF
end

-- selection -------------------------------------------------------------------
local function isSel(e) return S.sel[e.uid] == true end
local function selectedList()
  local out = {}
  for _, e in ipairs(displayOrder()) do if S.sel[e.uid] then out[#out + 1] = e end end
  return out
end
local function setSingle(e)
  S.sel = {}
  if e then S.sel[e.uid] = true end
  S.selE, S.anchor = e, e
end

local function clickEntry(e, cmd, shift)
  if shift and S.anchor then
    local disp = displayOrder()
    local a, b = indexOf(disp, S.anchor), indexOf(disp, e)
    if a and b then
      S.sel = {}
      for i = math.min(a, b), math.max(a, b) do S.sel[disp[i].uid] = true end
    end
    S.selE = e
  elseif cmd then
    S.sel[e.uid] = (not S.sel[e.uid]) or nil
    S.selE, S.anchor = e, e
  else
    setSingle(e)
  end
  -- always select the items of the selected songs in the arrange view
  local A = getAnalysis()
  if A then
    local list = {}
    for _, x in ipairs(selectedList()) do
      for _, it in ipairs(A.byEntry[x] or {}) do
        if it.state ~= "excluded" then list[#list + 1] = it end
      end
    end
    selectItems(list)
  end
end

-- list edits ------------------------------------------------------------------
-- songs (and everything inside a group) go to "Not played"; loose pauses/overlaps are deleted
local function removeEntries(list)
  list = expandGroups(list)
  if #list == 0 then return end
  pushList()
  for _, e in ipairs(list) do
    if e.kind == "song" or e.group then
      if e.active then
        table.remove(S.entries, indexOf(S.entries, e))
        e.active = false
        table.insert(S.entries, e)
      end
    else
      if e.key then S.pendingDelete[e.key] = true end
      table.remove(S.entries, indexOf(S.entries, e))
      S.sel[e.uid] = nil
      if S.selE == e then S.selE = nil end
    end
  end
  save()
end

local function addToSet(list)
  list = expandGroups(list)
  pushList()
  for _, e in ipairs(list) do
    if not e.active then
      table.remove(S.entries, indexOf(S.entries, e))
      e.active = true
      local disp, nA = displayOrder()
      local at = nA > 0 and (indexOf(S.entries, disp[nA]) + 1) or 1
      table.insert(S.entries, at, e)
    end
  end
  save()
end

local function togglePlay(e)
  if e.active then removeEntries({ e }) else addToSet({ e }) end
end

-- index in S.entries right after a song (or its group) incl. its own loose pause/overlap
local function afterBlockIndex(ref)
  if ref.group then
    local members = expandGroups({ ref })
    ref = members[#members]
  end
  local at = indexOf(S.entries, ref) + 1
  if ref.kind == "song" then
    while S.entries[at] and S.entries[at].active and S.entries[at].kind ~= "song" and not S.entries[at].group do
      at = at + 1
    end
  end
  return at
end

local function insertAfterSelection(e)
  pushList()
  local disp, nA = displayOrder()
  local ref = S.selE
  local at
  if ref and ref.active then
    at = ref.group and afterBlockIndex(ref) or (indexOf(S.entries, ref) + 1)
  elseif nA > 0 then
    at = indexOf(S.entries, disp[nA]) + 1
  else
    at = 1
  end
  table.insert(S.entries, at, e)
  setSingle(e)
  save()
end

-- what moves when a row is dragged: the selection (with whole groups), a group,
-- or a song plus the loose pause/overlap rows directly after it
local function dragBlock(src)
  if isSel(src) then return expandGroups(selectedList()) end
  if src.group then return expandGroups({ src }) end
  local block = { src }
  if src.kind == "song" and src.active then
    local disp = displayOrder()
    local i = indexOf(disp, src)
    while disp[i + 1] and disp[i + 1].active and disp[i + 1].kind ~= "song" and not disp[i + 1].group do
      i = i + 1
      block[#block + 1] = disp[i]
    end
  end
  return block
end

local function moveBlock(block, target)
  local inBlock = {}
  for _, b in ipairs(block) do inBlock[b] = true end
  if inBlock[target] then return end
  pushList()
  local disp = displayOrder()
  local before = indexOf(disp, block[1]) > indexOf(disp, target)
  -- never drop into the middle of a group: snap to its edge
  if target.group then
    local members = expandGroups({ target })
    target = before and members[1] or members[#members]
  end
  for _, b in ipairs(block) do table.remove(S.entries, indexOf(S.entries, b)) end
  local at = before and indexOf(S.entries, target) or afterBlockIndex(target)
  for _, b in ipairs(block) do
    if b.kind == "song" or b.group or target.active then
      b.active = target.active
      table.insert(S.entries, at, b)
      at = at + 1
    else
      if b.key then S.pendingDelete[b.key] = true end   -- loose pauses can't be "not played"
      S.sel[b.uid] = nil
    end
  end
  save()
end

local function moveSelectionBy(dir)
  local block = expandGroups(selectedList())
  if #block == 0 and S.selE then block = dragBlock(S.selE) end
  if #block == 0 then return end
  local disp = displayOrder()
  local edge = dir < 0 and indexOf(disp, block[1]) or indexOf(disp, block[#block])
  local n = disp[edge + dir]
  if not n or n.active ~= block[1].active then return end
  moveBlock(block, n)
end

local function stepSelection(dir)
  local disp = displayOrder()
  if not S.selE then setSingle(disp[1]); return end
  local n = disp[indexOf(disp, S.selE) + dir]
  if n then setSingle(n) end
end

-- group = every row from the first to the last selected row
local function groupSelection()
  local l = selectedList()
  if #l < 2 then S.status = "Select at least two rows to group (Shift-click)."; return end
  local disp = displayOrder()
  local a, b = indexOf(disp, l[1]), indexOf(disp, l[#l])
  for i = a, b do
    if disp[i].active ~= disp[a].active then S.status = "A group can't mix the set and Not played."; return end
  end
  pushList()
  local g = string.format("g%x%x", os.time(), nextUid())
  for i = a, b do disp[i].group = g end
  save()
  S.status = string.format("Grouped %s. They now always move and play together.", plural(b - a + 1, "row"))
end

local function ungroupSelection()
  local l = selectedList()
  if #l == 0 and S.selE then l = { S.selE } end
  local gs = {}
  for _, e in ipairs(l) do if e.group then gs[e.group] = true end end
  if not next(gs) then S.status = "Nothing grouped in the selection."; return end
  pushList()
  for _, e in ipairs(S.entries) do if e.group and gs[e.group] then e.group = nil end end
  save()
  S.status = "Group removed."
end

local function commitRename(e, name)
  if e.kind == "song" then
    local m = S.songs[e.key]
    if m and name ~= m.name then
      pushProject()
      r.Undo_BeginBlock2(0)
      setMarker(m, m.pos, m.rend, name, m.color)
      r.Undo_EndBlock2(0, "Setlist: rename song", -1)
    end
  elseif e.kind == "pause" then
    pushList()
    e.label = name ~= "" and name or "Pause"
    save()
  end
end

-- placeholder song: new region with its own tempo/meter behind everything else,
-- then placed after the current selection in the setlist (Apply moves it into place)
local function createPlaceholder(name, bars, bpm, num, den)
  if lanesActive() and S.cfg.songLane < 0 then S.status = "Choose a song lane first (Settings)."; return end
  pushProject()
  r.Undo_BeginBlock2(0)
  r.PreventUIRefresh(1)
  local m = ceilBar(r.GetProjectLength(0)) + math.max(4, S.cfg.parkGap)
  r.SetTempoTimeSigMarker(0, -1, -1, m, 0, bpm, num, den, false)
  local t0, t1 = barTime(m), barTime(m + bars)
  local idx = r.AddProjectMarker2(0, true, t0, t1, name, -1, 0)
  local nm = findMarker(true, idx)
  if nm and lanesActive() then laneSet(nm.guid, S.cfg.songLane) end
  r.PreventUIRefresh(-1)
  r.Undo_EndBlock2(0, "Setlist: new song", -1)
  r.UpdateTimeline()
  if not nm then S.status = "Could not create the region."; return end
  nm = findMarker(true, idx)
  local key = keyOf(nm)
  S.roles[key] = "song"
  local ref = S.selE
  sync()  -- appends the new song at the end
  local e
  for _, x in ipairs(S.entries) do if x.key == key then e = x end end
  if e then
    table.remove(S.entries, indexOf(S.entries, e))
    local disp, nA = displayOrder()
    local at
    if ref and ref.active and indexOf(S.entries, ref) then
      at = afterBlockIndex(ref)
    else
      at = nA > 0 and (indexOf(S.entries, disp[nA]) + 1) or 1
    end
    table.insert(S.entries, at, e)
    setSingle(e)
  end
  save()
  S.status = string.format("\"%s\" added as a placeholder (%s, %g BPM, %d/%d). Press Apply to put it in place.", name, plural(bars, "bar"), bpm, num, den)
end

local function selectedSongs()
  local out = {}
  for _, e in ipairs(selectedList()) do if e.kind == "song" then out[#out + 1] = e end end
  if #out == 0 and S.selE and S.selE.kind == "song" then out[1] = S.selE end
  return out
end

-- exchange two songs; pauses/overlaps stay in their slots
local function swapSongs()
  local l = selectedSongs()
  if #l ~= 2 then S.status = "Select exactly two songs to swap (Cmd/Ctrl-click)."; return end
  if l[1].group or l[2].group then S.status = "Grouped songs can't be swapped – drag the group instead."; return end
  pushList()
  local a, b = indexOf(S.entries, l[1]), indexOf(S.entries, l[2])
  S.entries[a], S.entries[b] = S.entries[b], S.entries[a]
  l[1].active, l[2].active = l[2].active, l[1].active
  save()
  S.status = string.format("Swapped \"%s\" and \"%s\".", entryName(l[1]), entryName(l[2]))
end

-- move the content (items, markers, automation) of songs; tempo map stays
local function shiftSongs(list, amount, unit, withRegion)
  local A = getAnalysis()
  if not A or #list == 0 or amount == 0 then return end
  local shift, n = {}, 0
  for _, e in ipairs(list) do
    local o = e._owner
    if o then
      local sec
      if unit == 2 then
        sec = amount / 1000
      else
        local num, den = r.TimeMap_GetTimeSigAtTime(0, o.start)
        local dq = (unit == 0) and amount * 4 / den or amount * num * 4 / den
        local qn = r.TimeMap2_timeToQN(0, o.start)
        sec = r.TimeMap2_QNToTime(0, qn + dq) - o.start
      end
      shift[o] = sec
      n = n + 1
    end
  end
  pushProject()
  r.Undo_BeginBlock2(0)
  r.PreventUIRefresh(1)
  for _, x in ipairs(A.items) do
    local s = x.owner and shift[x.owner]
    if s then r.SetMediaItemInfo_Value(x.it, "D_POSITION", x.pos + s) end
  end
  for _, x in ipairs(A.marks) do
    local s = x.owner and shift[x.owner]
    if s then setMarker(x.m, x.m.pos + s, x.m.rend + s, x.m.name, x.m.color) end
  end
  for _, E in ipairs(A.envs) do
    local touched = false
    for _, p in ipairs(E.pts) do if p.owner and shift[p.owner] then touched = true end end
    if touched then
      r.DeleteEnvelopePointRangeEx(E.env, -1, -1e9, 1e9)
      for _, p in ipairs(E.pts) do
        r.InsertEnvelopePointEx(E.env, -1, p.t + ((p.owner and shift[p.owner]) or 0), p.v, p.sh, p.ten, p.sel, true)
      end
      r.Envelope_SortPointsEx(E.env, -1)
    end
    for _, a in ipairs(E.ais) do
      local s = a.owner and shift[a.owner]
      if s then r.GetSetAutomationItemInfo(E.env, a.i, "D_POSITION", a.pos + s, true) end
    end
  end
  if withRegion then
    for o, s in pairs(shift) do setMarker(o.m, o.m.pos + s, o.m.rend + s, o.m.name, o.m.color) end
  end
  r.PreventUIRefresh(-1)
  r.UpdateArrange()
  r.UpdateTimeline()
  r.Undo_EndBlock2(0, "Setlist: shift song content", -1)
  S.A = nil
  local unitName = ({ "beat", "bar", "ms" })[unit + 1]
  S.status = string.format("Shifted %s by %g %s%s.", plural(n, "song"), amount,
    unit == 2 and "ms" or (unitName .. (math.abs(amount) == 1 and "" or "s")), withRegion and " (region too)" or "")
end


local function readFromTimeline()
  pushList()
  local keepActive, keepGroup = {}, {}
  for _, e in ipairs(S.entries) do
    if e.key then keepGroup[e.key] = e.group end
    if e.kind == "song" then keepActive[e.key] = e.active end
  end
  S.entries = timelineEntries(scanMarkers(), keepActive)
  -- restore groups; detected pauses/overlaps between two songs of the same group join it
  for i, e in ipairs(S.entries) do
    if e.key and keepGroup[e.key] then e.group = keepGroup[e.key] end
    if not e.key then
      local p, n = S.entries[i - 1], S.entries[i + 1]
      if p and n and p.key and n.key and keepGroup[p.key] and keepGroup[p.key] == keepGroup[n.key] then
        e.group = keepGroup[p.key]
      end
    end
  end
  S.sel, S.selE, S.anchor, S.A = {}, nil, nil, nil
  save()
  S.status = "Order read from the timeline (songs, pauses and overlaps)."
end

---------------------------------------------------------------------------
-- Presets: a preset is a complete setlist (order, included / not played, pauses,
-- overlaps, groups) in a readable text format. Stored in the project and
-- exportable as a .setlist file. Loading always goes through a preview.
---------------------------------------------------------------------------
local PRESET_SEP = "\n=====\n"

local function getProjectId(create)
  local _, id = r.GetProjExtState(0, EXT, "projectId")
  if (not id or id == "") and create then
    id = r.genGuid("")
    r.SetProjExtState(0, EXT, "projectId", id)
  end
  return (id ~= "" and id) or nil
end

local function projectName()
  local ok, n = pcall(r.GetProjectName, 0, "")
  if ok and n and n ~= "" then return (n:gsub("%.[Rr][Pp][Pp]$", "")) end
  return "(unsaved project)"
end

local function q(s) return '"' .. ((s or ""):gsub('"', "'"):gsub("[\r\n]", " ")) .. '"' end

local function presetBody(text) return (text or ""):gsub("\ncreated[^\n]*", "") end

local function buildPresetText(name)
  local lines = {
    "SETLIST 1",
    string.format("project %s id=%s", q(projectName()), getProjectId(true)),
    "preset " .. q(name),
    "created " .. os.date("%Y-%m-%d %H:%M"),
  }
  for _, e in ipairs(displayOrder()) do
    local pre = e.active and "" or "notplayed "
    local grp = e.group and (" group=" .. e.group) or ""
    if e.kind == "song" then
      local m = S.songs[e.key]
      if m then
        lines[#lines + 1] = string.format("%ssong %s guid=%s len=%.2f tempo=%d/%d@%.2f%s", pre, q(m.name), e.key,
          m.rend - m.pos, m.num, m.den, m.bpm, grp)
      end
    elseif e.kind == "pause" then
      lines[#lines + 1] = string.format("%spause %s unit=%s bars=%d secs=%g tempo=%s bpm=%g%s", pre, q(e.label or "Pause"),
        e.unit or "bars", math.floor(e.bars or 8), e.secs or 30, e.tempoMode or "keep", e.bpm or 0, grp)
    else
      lines[#lines + 1] = string.format("%soverlap bars=%d%s", pre, math.floor(e.bars or 1), grp)
    end
  end
  return table.concat(lines, "\n")
end

local function parseSetlist(text)
  local P = { lines = {} }
  local first = true
  for raw in (text or ""):gmatch("[^\r\n]+") do
    local line = raw:match("^%s*(.-)%s*$")
    if line ~= "" and not line:match("^#") then
      if first then
        first = false
        P.version = tonumber(line:match("^SETLIST%s+(%d+)"))
        if not P.version then return nil, "This is not a setlist file (first line must be \"SETLIST 1\")." end
        if P.version > 1 then return nil, "This setlist was made by a newer version of the script." end
      else
        local np = false
        if line:match("^notplayed%s") then np = true; line = line:gsub("^notplayed%s+", "") end
        local kind = line:match("^(%a+)")
        local name = line:match('"(.-)"')
        local rest = (line:gsub('".-"', ""))
        local kv = {}
        for k, v in rest:gmatch("(%w+)=(%S+)") do kv[k] = v end
        if kind == "project" then P.project, P.projectId = name, kv.id
        elseif kind == "preset" then P.name = name
        elseif kind == "created" then P.created = line:match("^created%s+(.*)$")
        elseif kind == "song" or kind == "pause" or kind == "overlap" then
          P.lines[#P.lines + 1] = { kind = kind, name = name, kv = kv, notplayed = np }
        end
      end
    end
  end
  if first then return nil, "The file is empty." end
  return P
end

local function loadPresets()
  S.presets = {}
  local _, data = r.GetProjExtState(0, EXT, "presets1")
  if data and data ~= "" then
    for block in (data .. PRESET_SEP):gmatch("(.-)" .. PRESET_SEP:gsub("%p", "%%%0")) do
      local name = block:match('\npreset%s+"(.-)"')
      if name then S.presets[#S.presets + 1] = { name = name, text = block } end
    end
  end
  local _, cur = r.GetProjExtState(0, EXT, "currentPreset")
  S.currentPreset = (cur ~= "" and cur) or nil
end

local function savePresets()
  local t = {}
  for _, p in ipairs(S.presets) do t[#t + 1] = p.text end
  r.SetProjExtState(0, EXT, "presets1", table.concat(t, PRESET_SEP))
  r.SetProjExtState(0, EXT, "currentPreset", S.currentPreset or "")
end

local function findPreset(name)
  for i, p in ipairs(S.presets) do if p.name == name then return p, i end end
end

local function savePreset(name)
  name = (name or ""):gsub('"', "'")
  if name == "" then S.status = "A preset needs a name."; return end
  local text = buildPresetText(name)
  local p = findPreset(name)
  if p then p.text = text else S.presets[#S.presets + 1] = { name = name, text = text } end
  S.currentPreset = name
  savePresets()
  S.status = string.format("Preset \"%s\" saved.", name)
end

local function deletePreset(name)
  local _, i = findPreset(name)
  if not i then return end
  table.remove(S.presets, i)
  if S.currentPreset == name then S.currentPreset = nil end
  savePresets()
  S.status = string.format("Preset \"%s\" deleted.", name)
end

local function presetModified()
  if not S.currentPreset then return false end
  local p = findPreset(S.currentPreset)
  if not p then return false end
  return presetBody(p.text) ~= presetBody(buildPresetText(S.currentPreset))
end

-- match the lines of a preset against the songs of this project
-- status: ok (same region) / name (found by name, length+tempo fit) / check (name only) / missing
local function matchPreset(P)
  local used, rows, byName = {}, {}, {}
  for _, m in pairs(S.songs) do
    local n = m.name:lower()
    byName[n] = byName[n] or {}
    table.insert(byName[n], m)
  end
  for _, L in ipairs(P.lines) do
    local row = { L = L, kind = L.kind, name = L.name or (L.kind == "overlap" and "Overlap" or "Pause"), status = "ok" }
    if L.kind == "song" then
      local m = L.kv.guid and S.songs[L.kv.guid]
      if m and not used[keyOf(m)] then
        row.key = keyOf(m)
      else
        local len = tonumber(L.kv.len)
        local _, _, bpm = (L.kv.tempo or ""):match("(%d+)/(%d+)@([%d%.]+)")
        bpm = tonumber(bpm)
        local strong, weak
        for _, c in ipairs(byName[(L.name or ""):lower()] or {}) do
          if not used[keyOf(c)] then
            local lenOk = (not len) or math.abs((c.rend - c.pos) - len) < 2
            local bpmOk = (not bpm) or math.abs(c.bpm - bpm) < 0.6
            if lenOk and bpmOk then strong = strong or c else weak = weak or c end
          end
        end
        local c = strong or weak
        if c then
          row.key = keyOf(c)
          row.status = strong and "name" or "check"
          if not strong then
            row.note = string.format("length %s / tempo %g here vs %s / %g in the preset", fmtTime(c.rend - c.pos),
              math.floor(c.bpm * 10 + 0.5) / 10, len and fmtTime(len) or "?", bpm or 0)
          end
        else
          row.status = "missing"
          row.len = len
          local n, d, b = (L.kv.tempo or ""):match("(%d+)/(%d+)@([%d%.]+)")
          row.num, row.den, row.bpm = tonumber(n) or 4, tonumber(d) or 4, tonumber(b) or 120
        end
      end
      if row.key then used[row.key] = true end
    end
    rows[#rows + 1] = row
  end
  local extra = {}
  for key, m in pairs(S.songs) do if not used[key] then extra[#extra + 1] = m end end
  table.sort(extra, function(a, b) return a.pos < b.pos end)
  return rows, extra
end

local function openPreview(text, source)
  local P, err = parseSetlist(text)
  if not P then S.status = "Can't load: " .. err; return end
  local rows, extra = matchPreset(P)
  local pid = getProjectId(false)
  S.preview = { P = P, rows = rows, extra = extra, source = source, missingMode = 1, confirmOther = false,
    otherProject = (P.projectId and pid and P.projectId ~= pid) or false,
    unknownProject = (P.projectId and not pid) or false }
  S.openPreview = true
end

-- new empty song region (used for missing songs of a preset)
local function placeholderRegion(name, lenSec, bpm, num, den, atBar)
  local barSec = num * (60 / bpm) * (4 / den)
  local bars = math.max(1, math.floor((lenSec or 60) / barSec + 0.5))
  r.SetTempoTimeSigMarker(0, -1, -1, atBar, 0, bpm, num, den, false)
  local idx = r.AddProjectMarker2(0, true, barTime(atBar), barTime(atBar + bars), name, -1, 0)
  local nm = findMarker(true, idx)
  if nm and lanesActive() then laneSet(nm.guid, S.cfg.songLane) end
  nm = findMarker(true, idx)
  return nm and keyOf(nm), atBar + bars
end

local function loadPreview()
  local pv = S.preview
  if not pv then return end
  local makePh = pv.missingMode == 2
  local phKeys = {}
  local anyMissing = false
  for _, row in ipairs(pv.rows) do if row.status == "missing" then anyMissing = true end end
  if makePh and anyMissing then
    pushProject()
    r.Undo_BeginBlock2(0)
    r.PreventUIRefresh(1)
    local bar = ceilBar(r.GetProjectLength(0)) + math.max(4, S.cfg.parkGap)
    for i, row in ipairs(pv.rows) do
      if row.status == "missing" then
        local key
        key, bar = placeholderRegion(row.name, row.len, row.bpm, row.num, row.den, bar)
        if key then phKeys[i] = key; S.roles[key] = "song" end
        bar = bar + 2
      end
    end
    r.PreventUIRefresh(-1)
    r.Undo_EndBlock2(0, "Setlist: placeholders for preset", -1)
    r.UpdateTimeline()
  end

  pushList()
  for _, e in ipairs(S.entries) do
    if e.kind ~= "song" and e.key then S.pendingDelete[e.key] = true end
  end
  local list = {}
  for i, row in ipairs(pv.rows) do
    local L = row.L
    local e
    if row.kind == "song" then
      local key = row.key or phKeys[i]
      if key then e = newSong(key) end
    elseif row.kind == "pause" then
      e = newPause()
      e.label = L.name or "Pause"
      e.unit = (L.kv.unit == "sec") and "sec" or "bars"
      e.bars = tonumber(L.kv.bars) or 8
      e.secs = tonumber(L.kv.secs) or 30
      e.tempoMode = (L.kv.tempo == "next" or L.kv.tempo == "custom") and L.kv.tempo or "keep"
      e.bpm = tonumber(L.kv.bpm) or 0
    else
      e = newOverlap()
      e.bars = tonumber(L.kv.bars) or 1
    end
    if e then
      e.active = not L.notplayed
      e.group = L.kv.group
      list[#list + 1] = e
    end
  end
  -- songs of this project that are not in the preset: Not played
  for _, m in ipairs(pv.extra) do
    local e = newSong(keyOf(m))
    e.active = false
    list[#list + 1] = e
  end
  -- order: set first, then Not played (keeps relative order)
  local a, b = {}, {}
  for _, e in ipairs(list) do if e.active then a[#a + 1] = e else b[#b + 1] = e end end
  for _, e in ipairs(b) do a[#a + 1] = e end
  S.entries = a
  S.sel, S.selE, S.anchor, S.A = {}, nil, nil, nil

  local name = pv.P.name or "Imported"
  if pv.source == "file" or pv.source == "clipboard" then
    local base, n = name, 2
    while findPreset(name) and pv.otherProject do name = string.format("%s (%d)", base, n); n = n + 1 end
    S.currentPreset = name
    save()
    sync()
    savePreset(name)
  else
    S.currentPreset = name
    save()
    sync()
    savePresets()
  end
  S.preview = nil
  S.status = string.format("Preset \"%s\" loaded into the list. Press Apply to rebuild the project.", name)
end

-- export ----------------------------------------------------------------------
local function projectDir()
  local _, fn = r.EnumProjects(-1)
  local dir = fn and fn:match("^(.*)[/\\]")
  return dir
end

local function safeFileName(s) return (s:gsub("[^%w%s%._%-]", ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function exportToFile(name)
  local text = buildPresetText(name)
  local file
  if r.JS_Dialog_BrowseForSaveFile then
    local rv, fn = r.JS_Dialog_BrowseForSaveFile("Export setlist", projectDir() or "", safeFileName(name) .. ".setlist",
      "Setlist files (*.setlist)\0*.setlist\0All files\0*.*\0")
    if rv ~= 1 or not fn or fn == "" then return end
    file = fn
    if not file:lower():match("%.setlist$") then file = file .. ".setlist" end
  else
    local dir = (projectDir() or r.GetResourcePath()) .. "/Setlists"
    r.RecursiveCreateDirectory(dir, 0)
    file = dir .. "/" .. safeFileName(name) .. ".setlist"
  end
  local f = io.open(file, "w")
  if not f then S.status = "Could not write " .. file; return end
  f:write(text, "\n")
  f:close()
  S.status = "Exported to " .. file
end

local function importFromFile()
  local ok, fn = r.GetUserFileNameForRead("", "Import setlist", ".setlist")
  if not ok or not fn or fn == "" then return end
  local f = io.open(fn, "r")
  if not f then S.status = "Could not read " .. fn; return end
  local text = f:read("*a")
  f:close()
  openPreview(text, "file")
end

---------------------------------------------------------------------------
-- GUI helpers
---------------------------------------------------------------------------
local ctx = ImGui.CreateContext(SCRIPT)
local okOv, allowOverlap = pcall(function() return ImGui.SelectableFlags_AllowOverlap end)
local SEL_FLAGS = ImGui.SelectableFlags_SpanAllColumns | ImGui.SelectableFlags_AllowDoubleClick
  | ((okOv and allowOverlap) or 0)
local TABLE_FLAGS = ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY | ImGui.TableFlags_Resizable
  | ImGui.TableFlags_BordersInnerH
local okSc, modShortcut = pcall(function() return ImGui.Mod_Shortcut end)
local MOD_CMD = (okSc and modShortcut) or ImGui.Mod_Ctrl

local function K(name)  -- constant lookup that tolerates other ReaImGui versions
  local ok, v = pcall(function() return ImGui[name] end)
  return ok and v or nil
end
local DELAY = K("HoveredFlags_DelayNormal") or 0
local function tip(text)
  if ImGui.IsItemHovered(ctx, DELAY | ImGui.HoveredFlags_AllowWhenDisabled) then ImGui.SetTooltip(ctx, text) end
end

local ACCENT = 0x0A84FFFF
local function accentButton(label, w, h)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, ACCENT)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, 0x409CFFFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, 0x0066CCFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0xFFFFFFFF)
  local pressed = ImGui.Button(ctx, label, w or 0, h or 0)
  ImGui.PopStyleColor(ctx, 4)
  return pressed
end

local FONT = ImGui.CreateFont("sans-serif", 15)
local FONT_BIG = ImGui.CreateFont("sans-serif", 21)
ImGui.Attach(ctx, FONT)
ImGui.Attach(ctx, FONT_BIG)

local STYLE_VARS = {
  { "StyleVar_WindowPadding", 14, 12 }, { "StyleVar_FramePadding", 10, 5 }, { "StyleVar_ItemSpacing", 8, 8 },
  { "StyleVar_CellPadding", 8, 5 }, { "StyleVar_FrameRounding", 6 }, { "StyleVar_WindowRounding", 10 },
  { "StyleVar_PopupRounding", 8 }, { "StyleVar_GrabRounding", 6 }, { "StyleVar_TabRounding", 6 },
  { "StyleVar_ChildRounding", 8 }, { "StyleVar_ScrollbarRounding", 8 }, { "StyleVar_PopupBorderSize", 0 },
}
local STYLE_COLORS = {
  { "Col_WindowBg", 0x1C1C1EFF }, { "Col_ChildBg", 0x1C1C1EFF }, { "Col_PopupBg", 0x2C2C2EFF },
  { "Col_FrameBg", 0x2C2C2EFF }, { "Col_FrameBgHovered", 0x3A3A3CFF }, { "Col_FrameBgActive", 0x48484AFF },
  { "Col_Button", 0x3A3A3CFF }, { "Col_ButtonHovered", 0x48484AFF }, { "Col_ButtonActive", 0x545456FF },
  { "Col_Header", 0x0A84FF55 }, { "Col_HeaderHovered", 0x0A84FF30 }, { "Col_HeaderActive", 0x0A84FF80 },
  { "Col_Tab", 0x2C2C2EFF }, { "Col_TabHovered", 0x48484AFF }, { "Col_TabActive", 0x0A84FFCC },
  { "Col_TitleBg", 0x1C1C1EFF }, { "Col_TitleBgActive", 0x2C2C2EFF }, { "Col_CheckMark", ACCENT },
  { "Col_SliderGrab", ACCENT }, { "Col_Separator", 0x3A3A3CFF }, { "Col_TableRowBgAlt", 0xFFFFFF07 },
  { "Col_TableBorderLight", 0x2C2C2EFF }, { "Col_TableHeaderBg", 0x242426FF }, { "Col_Text", 0xEDEDEDFF },
  { "Col_TextDisabled", 0x8E8E93FF }, { "Col_ModalWindowDimBg", 0x00000080 },
}
local function pushTheme()
  local nv, nc = 0, 0
  for _, v in ipairs(STYLE_VARS) do
    local id = K(v[1])
    if id then ImGui.PushStyleVar(ctx, id, v[2], v[3]); nv = nv + 1 end
  end
  for _, c in ipairs(STYLE_COLORS) do
    local id = K(c[1])
    if id then ImGui.PushStyleColor(ctx, id, c[2]); nc = nc + 1 end
  end
  return nv, nc
end

local function rgba(native)
  if not native or native == 0 then return 0x707070FF end
  local rr, gg, bb = r.ColorFromNative(native & 0xFFFFFF)
  return (rr << 24) | (gg << 16) | (bb << 8) | 0xFF
end

local function laneComboItems(firstLabel)
  local s = firstLabel and (firstLabel .. "\0") or ""
  for i = 0, laneCount() - 1 do s = s .. laneName(i) .. "\0" end
  return s
end

local function tempoText(m)
  return string.format("%d/%d · %g%s", m.num, m.den, math.floor(m.bpm * 10 + 0.5) / 10, m.changes > 0 and " *" or "")
end

-- neighbouring songs of an overlap row (for the tempo warning)
local function overlapNeighbours(disp, i)
  local prev, nxt
  for j = i - 1, 1, -1 do if disp[j].kind == "song" then prev = S.songs[disp[j].key]; break end end
  for j = i + 1, #disp do if disp[j].kind == "song" then nxt = S.songs[disp[j].key]; break end end
  return prev, nxt
end

local function overlapWarning(prev, nxt)
  if not prev or not nxt then return "Overlap needs a song before and after it." end
  if prev.endNum ~= nxt.num or prev.endDen ~= nxt.den or math.abs(prev.endBpm - nxt.bpm) > 0.01 then
    return string.format("Tempo/meter differ (%d/%d %g → %d/%d %g).\nDuring the overlap the grid and MIDI follow \"%s\".",
      prev.endNum, prev.endDen, math.floor(prev.endBpm * 10 + 0.5) / 10, nxt.num, nxt.den,
      math.floor(nxt.bpm * 10 + 0.5) / 10, nxt.name)
  end
end

---------------------------------------------------------------------------
-- Tab: Setlist
---------------------------------------------------------------------------
local function songLanePrompt()
  ImGui.Dummy(ctx, 0, 24)
  ImGui.PushFont(ctx, FONT_BIG)
  ImGui.Text(ctx, "Welcome")
  ImGui.PopFont(ctx)
  ImGui.TextWrapped(ctx, "Pick the marker lane that holds your songs. Pauses, overlaps and the gig region are detected automatically – you can adjust everything later.")
  ImGui.Dummy(ctx, 0, 8)
  ImGui.SetNextItemWidth(ctx, 260)
  local c, v = ImGui.Combo(ctx, "Song lane", 0, laneComboItems("– choose –"))
  if c and v > 0 then
    S.cfg.songLane = v - 1
    save()
    S.entries = timelineEntries(scanMarkers())
    sync()
  end
end

local applySheet, newSongSheet, shiftSheet  -- defined further down
local STATE_COLOR = { auto = 0xAAAAAAFF, included = 0x70D070FF, excluded = 0xFF8070FF }
local drawIcon
local RED, RED_HOVER, RED_ACTIVE = 0xD70015FF, 0xFF3B30FF, 0xA0000FFF

local function redButton(label, w)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, RED)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, RED_HOVER)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, RED_ACTIVE)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0xFFFFFFFF)
  local p = ImGui.Button(ctx, label, w or 0, 0)
  ImGui.PopStyleColor(ctx, 4)
  return p
end

-- small drawn icons (fonts don't have them): trash, help, play, notplayed
-- small drawn icons (fonts don't have them)
drawIcon = function(dl, icon, x1, y1, w, c)
  local x2, y2 = x1 + w, y1 + w
  local cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
  if icon == "trash" then
    ImGui.DrawList_AddLine(dl, x1 + w * 0.2, y1 + w * 0.3, x2 - w * 0.2, y1 + w * 0.3, c, 1.6)
    ImGui.DrawList_AddLine(dl, cx - w * 0.1, y1 + w * 0.2, cx + w * 0.1, y1 + w * 0.2, c, 1.6)
    ImGui.DrawList_AddRect(dl, x1 + w * 0.29, y1 + w * 0.36, x2 - w * 0.29, y2 - w * 0.16, c, 2, 0, 1.5)
    ImGui.DrawList_AddLine(dl, cx, y1 + w * 0.46, cx, y2 - w * 0.27, c, 1.2)
  elseif icon == "help" then
    ImGui.DrawList_AddCircle(dl, cx, cy, w * 0.38, c, 0, 1.5)
    local tw, th = ImGui.CalcTextSize(ctx, "?")
    ImGui.DrawList_AddText(dl, cx - tw / 2, cy - th / 2, c, "?")
  elseif icon == "play" then
    ImGui.DrawList_AddTriangleFilled(dl, x1 + w * 0.3, y1 + w * 0.22, x1 + w * 0.3, y2 - w * 0.22, x2 - w * 0.2, cy, c)
  elseif icon == "notplayed" then
    ImGui.DrawList_AddTriangle(dl, x1 + w * 0.3, y1 + w * 0.22, x1 + w * 0.3, y2 - w * 0.22, x2 - w * 0.2, cy, c, 1.3)
  elseif icon == "pause" then
    ImGui.DrawList_AddRectFilled(dl, x1 + w * 0.22, y1 + w * 0.18, x1 + w * 0.42, y2 - w * 0.18, c, 1.5)
    ImGui.DrawList_AddRectFilled(dl, x2 - w * 0.42, y1 + w * 0.18, x2 - w * 0.22, y2 - w * 0.18, c, 1.5)
  elseif icon == "overlap" then
    ImGui.DrawList_AddRect(dl, x1 + w * 0.05, y1 + w * 0.2, x1 + w * 0.62, y2 - w * 0.32, c, 2, 0, 1.4)
    ImGui.DrawList_AddRectFilled(dl, x1 + w * 0.38, y1 + w * 0.36, x2 - w * 0.05, y2 - w * 0.16, c, 2)
  elseif icon == "link" then
    -- two chain links
    ImGui.DrawList_AddRect(dl, x1 + w * 0.05, y1 + w * 0.3, x1 + w * 0.6, y2 - w * 0.3, c, w * 0.2, 0, 1.8)
    ImGui.DrawList_AddRect(dl, x1 + w * 0.4, y1 + w * 0.3, x2 - w * 0.05, y2 - w * 0.3, c, w * 0.2, 0, 1.8)
  end
end

local function iconButton(id, icon, size, col)
  local pressed = ImGui.InvisibleButton(ctx, id, size, size)
  local hovered = ImGui.IsItemHovered(ctx)
  local x1, y1 = ImGui.GetItemRectMin(ctx)
  local x2, y2 = ImGui.GetItemRectMax(ctx)
  local dl = ImGui.GetWindowDrawList(ctx)
  if hovered then ImGui.DrawList_AddRectFilled(dl, x1, y1, x2, y2, 0xFFFFFF1C, 5) end
  drawIcon(dl, icon, x1, y1, x2 - x1, col or 0xC8C8CCFF)
  return pressed
end

---------------------------------------------------------------------------
-- Simulation of the planned show (for start times, lengths and the block view).
-- Uses the same rules as Apply (whole bars), but only estimates – nothing changes.
---------------------------------------------------------------------------
local function simulate()
  local disp, nA = displayOrder()
  local A = S.cfg.tailMode and getAnalysis() or nil
  local res = { blocks = {}, byEntry = {}, total = 0 }
  local t, prev, pendingOv, ovBars, row = 0, nil, 0, 0, 0
  local function nextSong(i)
    for j = i + 1, nA do if disp[j].kind == "song" then return S.songs[disp[j].key] end end
  end
  for i = 1, nA do
    local e = disp[i]
    if e.kind == "song" then
      local m = S.songs[e.key]
      if m then
        local span = m.span
        local o = A and e._owner
        if o and o.itemEnd and o.itemEnd > m.rend then
          local barSec = m.endNum * 60 / m.endBpm * 4 / m.endDen
          local extra = (m.pos + m.span) < o.itemEnd and (o.itemEnd - (m.pos + m.span)) or 0
          span = span + math.ceil(extra / barSec - 1e-3) * barSec
        end
        local start = t - pendingOv
        if pendingOv > 0 then
          row = 1 - row
          res.blocks[#res.blocks + 1] = { kind = "zone", start = start, len = pendingOv, bars = ovBars }
        else
          row = 0
        end
        local b = { e = e, kind = "song", start = start + m.ofs, len = m.rend - m.pos, name = m.name,
          color = m.color, row = row, bars = m.bars }
        res.blocks[#res.blocks + 1] = b
        res.byEntry[e] = b
        t, prev, pendingOv, ovBars = start + span, m, 0, 0
      end
    elseif e.kind == "pause" then
      pendingOv, ovBars, row = 0, 0, 0
      local bpm, num, den
      if e.tempoMode == "next" then
        local n = nextSong(i)
        if n then bpm, num, den = n.bpm, n.num, n.den end
      elseif e.tempoMode == "custom" and (e.bpm or 0) > 0 then
        bpm = e.bpm
      end
      num = num or (prev and prev.endNum) or 4
      den = den or (prev and prev.endDen) or 4
      bpm = bpm or (prev and prev.endBpm) or 120
      local barSec = num * 60 / bpm * 4 / den
      local bars = (e.unit == "sec") and math.max(1, math.ceil((e.secs or 30) / barSec - 1e-3))
        or math.max(1, math.floor(e.bars or 8))
      local b = { e = e, kind = "pause", start = t, len = bars * barSec, bars = bars, bpm = bpm, row = 0,
        name = entryName(e) }
      res.blocks[#res.blocks + 1] = b
      res.byEntry[e] = b
      t = t + bars * barSec
    else
      if prev then
        local barSec = prev.endNum * 60 / prev.endBpm * 4 / prev.endDen
        local bars = math.max(1, math.floor(e.bars or 1))
        pendingOv, ovBars = pendingOv + bars * barSec, ovBars + bars
        res.byEntry[e] = { kind = "overlap", start = t - pendingOv, len = pendingOv, bars = ovBars }
      end
    end
  end
  res.total = t
  return res
end

---------------------------------------------------------------------------
-- Item list of the selected song
---------------------------------------------------------------------------
local function itemPanel(e)
  local A = getAnalysis()
  local list = (A and e and A.byEntry[e]) or {}
  ImGui.SetNextItemOpen(ctx, S.itemsOpen == true)
  S.itemsOpen = ImGui.CollapsingHeader(ctx, string.format("Items of \"%s\" (%d)###itemsHdr", e and entryName(e) or "–", #list))
  if not S.itemsOpen then return end

  ImGui.BeginDisabled(ctx, not (e and e.key and e.kind ~= "overlap"))
  if ImGui.Button(ctx, "Include selected") then includeSel(e) end
  ImGui.EndDisabled(ctx)
  tip("Items selected in the arrange view always move with this song, wherever they start.")
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Exclude selected") then excludeSel() end
  tip("Items selected in the arrange view never move with any song. They stay exactly where they are.")
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Reset to auto") then resetSel() end
  tip("The start position of the selected items decides again.")

  if ImGui.BeginTable(ctx, "items", 4, TABLE_FLAGS, 0, -1) then
    ImGui.TableSetupScrollFreeze(ctx, 0, 1)
    ImGui.TableSetupColumn(ctx, "Track", ImGui.TableColumnFlags_WidthStretch, 1.2)
    ImGui.TableSetupColumn(ctx, "Item", ImGui.TableColumnFlags_WidthStretch, 2)
    ImGui.TableSetupColumn(ctx, "Start", ImGui.TableColumnFlags_WidthFixed, 70)
    ImGui.TableSetupColumn(ctx, "Status", ImGui.TableColumnFlags_WidthFixed, 64)
    ImGui.TableHeadersRow(ctx)
    for i = 1, math.min(#list, MAX_ITEM_ROWS) do
      local x = list[i]
      if r.ValidatePtr2(0, x.it, "MediaItem*") then
        if not x.label then
          local _, tn = r.GetTrackName(r.GetMediaItem_Track(x.it))
          local take = r.GetActiveTake(x.it)
          x.track = tn
          x.label = take and r.GetTakeName(take) or "(empty item)"
          x.when = r.format_timestr_pos(x.pos, "", 0)
        end
        ImGui.TableNextRow(ctx)
        ImGui.TableNextColumn(ctx)
        if ImGui.Selectable(ctx, x.track .. "##it" .. i, false, ImGui.SelectableFlags_SpanAllColumns) then
          selectItems({ x.it })
          r.SetEditCurPos(x.pos, true, false)
        end
        ImGui.TableNextColumn(ctx); ImGui.Text(ctx, x.label)
        ImGui.TableNextColumn(ctx); ImGui.Text(ctx, x.when)
        ImGui.TableNextColumn(ctx); ImGui.TextColored(ctx, STATE_COLOR[x.state] or 0xAAAAAAFF, x.state)
      end
    end
    if #list > MAX_ITEM_ROWS then
      ImGui.TableNextRow(ctx)
      ImGui.TableNextColumn(ctx)
      ImGui.TextDisabled(ctx, string.format("… and %d more", #list - MAX_ITEM_ROWS))
    end
    ImGui.EndTable(ctx)
  end
end

---------------------------------------------------------------------------
-- Fix: grid drift + items outside / past their song region
---------------------------------------------------------------------------
local function nearestBar(t)
  local m, bt = floorBar(t)
  local nt = barTime(m + 1)
  if nt - t < t - bt then return nt, m + 1 end
  return bt, m
end

local function findGridIssues()
  local A = getAnalysis()
  local out = {}
  if not A then return out end
  for _, o in ipairs(A.owners) do
    if o.entry.kind == "song" then
      local _, den, bpm = r.TimeMap_GetTimeSigAtTime(0, o.start)
      local beat = (60 / bpm) * (4 / den)
      -- content: most items share the same small offset from the bar grid?
      local groups, n = {}, 0
      for _, x in ipairs(A.byEntry[o.entry] or {}) do
        if x.owner == o then
          n = n + 1
          local d = x.pos - nearestBar(x.pos)
          local k = math.floor(d * 1000 + 0.5)
          local g = groups[k]
          if not g then g = { c = 0, sum = 0 }; groups[k] = g end
          g.c, g.sum = g.c + 1, g.sum + d
        end
      end
      local bestK, best
      for k, g in pairs(groups) do if not best or g.c > best.c then bestK, best = k, g end end
      if best and bestK ~= 0 and best.c >= math.max(2, n * 0.5) and math.abs(best.sum / best.c) < beat * 0.25 then
        local d = best.sum / best.c
        out[#out + 1] = { kind = "content", owner = o, d = d, on = true,
          text = string.format("%s: %d of %d items start %.0f ms %s the bar.\n    Fix: move this song's items, markers and automation %.0f ms %s.",
            o.name, best.c, n, math.abs(d) * 1000, d > 0 and "after" or "before", math.abs(d) * 1000, d > 0 and "earlier" or "later") }
      end
      -- region start
      local bt = nearestBar(o.start)
      local rd = o.start - bt
      if math.abs(rd) > 0.001 and math.abs(rd) < beat * 0.5 then
        out[#out + 1] = { kind = "region", owner = o, d = rd, on = true,
          text = string.format("%s: song region starts %.0f ms %s the bar (at %s).\n    Fix: move the region (start and end) %.0f ms %s.",
            o.name, math.abs(rd) * 1000, rd > 0 and "after" or "before", r.format_timestr_pos(bt, "", 0),
            math.abs(rd) * 1000, rd > 0 and "earlier" or "later") }
      end
    end
  end
  return out
end

local function fixGridIssues(list)
  local A = getAnalysis()
  if not A then return end
  local shift = {}   -- owner -> seconds to move content
  local nFix = 0
  pushProject()
  r.Undo_BeginBlock2(0)
  r.PreventUIRefresh(1)
  for _, iss in ipairs(list) do
    if iss.on then
      nFix = nFix + 1
      if iss.kind == "content" then
        shift[iss.owner] = -iss.d
      else
        local m = iss.owner.m
        setMarker(m, m.pos - iss.d, m.rend - iss.d, m.name, m.color)
      end
    end
  end
  for _, x in ipairs(A.items) do
    local s = x.owner and shift[x.owner]
    if s then r.SetMediaItemInfo_Value(x.it, "D_POSITION", x.pos + s) end
  end
  for _, x in ipairs(A.marks) do
    local s = x.owner and shift[x.owner]
    if s then setMarker(x.m, x.m.pos + s, x.m.rend + s, x.m.name, x.m.color) end
  end
  for _, E in ipairs(A.envs) do
    local touched = false
    for _, p in ipairs(E.pts) do if p.owner and shift[p.owner] then touched = true end end
    if touched then
      r.DeleteEnvelopePointRangeEx(E.env, -1, -1e9, 1e9)
      for _, p in ipairs(E.pts) do
        r.InsertEnvelopePointEx(E.env, -1, p.t + ((p.owner and shift[p.owner]) or 0), p.v, p.sh, p.ten, p.sel, true)
      end
      r.Envelope_SortPointsEx(E.env, -1)
    end
    for _, a in ipairs(E.ais) do
      local s = a.owner and shift[a.owner]
      if s then r.GetSetAutomationItemInfo(E.env, a.i, "D_POSITION", a.pos + s, true) end
    end
  end
  r.PreventUIRefresh(-1)
  r.UpdateArrange()
  r.UpdateTimeline()
  r.Undo_EndBlock2(0, "Setlist: grid fix", -1)
  S.A = nil
  S.status = string.format("Grid fix: %s applied. Undo with Ctrl/Cmd+Z.", plural(nFix, "fix"))
end

-- one entry per song with problems: items past/outside the region + grid drift
local function findItemIssues()
  local A = getAnalysis()
  local out = {}
  if not A then return out end
  local songs = {}
  for _, o in ipairs(A.owners) do if o.entry.kind == "song" then songs[#songs + 1] = o end end
  local info = {}
  for _, o in ipairs(songs) do info[o] = { past = {}, outside = {}, before = {}, maxEnd = o.rend, minStart = o.start } end
  for k, o in ipairs(songs) do
    local I, nxt = info[o], songs[k + 1]
    for _, x in ipairs(A.byEntry[o.entry] or {}) do
      if x.owner == o then
        if x.pos > o.rend + 0.01 then
          -- starts in the gap after this song: if it reaches the next song, it belongs to that one's start
          if nxt and x.pos + x.len >= nxt.start - 0.01 then
            local J = info[nxt]
            J.before[#J.before + 1] = x
            J.minStart = math.min(J.minStart, x.pos)
          else
            I.outside[#I.outside + 1] = x
            I.maxEnd = math.max(I.maxEnd, x.pos + x.len)
          end
        elseif x.pos + x.len > o.rend + 0.05 then
          I.past[#I.past + 1] = x
          I.maxEnd = math.max(I.maxEnd, x.pos + x.len)
        end
      end
    end
    local prev = songs[k - 1]
    if prev and prev.rend > o.start + 0.01 then I.overlapPrev = { prev = prev, secs = prev.rend - o.start } end
  end
  for _, o in ipairs(songs) do
    local I = info[o]
    if #I.past > 0 or #I.outside > 0 or #I.before > 0 or I.overlapPrev then
      out[#out + 1] = { owner = o, entry = o.entry, past = I.past, outside = I.outside, before = I.before,
        maxEnd = I.maxEnd, minStart = I.minStart, overlapPrev = I.overlapPrev }
    end
  end
  return out
end

local function buildFix()
  local items, grid = findItemIssues(), findGridIssues()
  local bySong, order = {}, {}
  local function slot(o)
    local s = bySong[o]
    if not s then
      s = { owner = o, past = {}, outside = {}, before = {}, maxEnd = o.rend, minStart = o.start, grid = {} }
      bySong[o] = s
      order[#order + 1] = s
    end
    return s
  end
  for _, iss in ipairs(items) do
    local s = slot(iss.owner)
    s.past, s.outside, s.maxEnd = iss.past, iss.outside, iss.maxEnd
    s.before, s.minStart, s.overlapPrev = iss.before, iss.minStart, iss.overlapPrev
  end
  for _, g in ipairs(grid) do
    local s = slot(g.owner)
    s.grid[#s.grid + 1] = g
  end
  table.sort(order, function(a, b) return a.owner.anchor < b.owner.anchor end)
  return { items = items, grid = grid, songs = order }
end

local function issuesByEntry()
  if not S.fix then S.fix = buildFix() end
  local map = {}
  for _, iss in ipairs(S.fix.items) do map[iss.entry] = iss end
  return map
end

local function refreshFix() S.A, S.fix = nil, nil end

local function itemsOf(list)
  local out = {}
  for _, x in ipairs(list) do out[#out + 1] = x.it end
  return out
end

local function extendRegion(o, endT)
  local m = o.m
  local newEnd = barTime(ceilBar(endT))
  pushProject()
  r.Undo_BeginBlock2(0)
  setMarker(m, m.pos, newEnd, m.name, m.color)
  r.Undo_EndBlock2(0, "Setlist: extend song region", -1)
  r.UpdateTimeline()
  refreshFix()
  S.status = string.format("\"%s\" now ends at %s.", m.name, r.format_timestr_pos(newEnd, "", 0))
end

local function moveRegionStart(o, startT, what)
  local m = o.m
  pushProject()
  r.Undo_BeginBlock2(0)
  setMarker(m, startT, m.rend, m.name, m.color)
  r.Undo_EndBlock2(0, "Setlist: move song region start", -1)
  r.UpdateTimeline()
  refreshFix()
  S.status = string.format("\"%s\" now starts at %s%s.", m.name, r.format_timestr_pos(startT, "", 0), what or "")
end

local FADE = 0.01  -- short fade at a cut so it doesn't click

-- trim: shorten the item so it ends at the region end (nothing is deleted from the source)
local function trimItems(list, endT, what)
  if #list == 0 then return end
  pushProject()
  r.Undo_BeginBlock2(0)
  local n = 0
  for _, x in ipairs(list) do
    local it = x.it
    if r.ValidatePtr2(0, it, "MediaItem*") then
      local pos = r.GetMediaItemInfo_Value(it, "D_POSITION")
      if endT > pos + 0.001 then
        r.SetMediaItemInfo_Value(it, "D_LENGTH", endT - pos)
        if r.GetMediaItemInfo_Value(it, "D_FADEOUTLEN") < FADE then r.SetMediaItemInfo_Value(it, "D_FADEOUTLEN", FADE) end
        n = n + 1
      end
    end
  end
  r.Undo_EndBlock2(0, "Setlist: trim items to region", -1)
  r.UpdateArrange()
  refreshFix()
  S.status = string.format("%s %s trimmed to the region end.", plural(n, "item"), what or "")
end

-- cut: split at the region end; the part behind becomes its own item that stays where it is
local function cutItems(list, endT)
  if #list == 0 then return end
  pushProject()
  r.Undo_BeginBlock2(0)
  local n = 0
  for _, x in ipairs(list) do
    local it = x.it
    if r.ValidatePtr2(0, it, "MediaItem*") then
      local right = r.SplitMediaItem(it, endT)
      if right then
        r.GetSetMediaItemInfo_String(right, OWNER_KEY, "EXCLUDE", true)
        if r.GetMediaItemInfo_Value(it, "D_FADEOUTLEN") < FADE then r.SetMediaItemInfo_Value(it, "D_FADEOUTLEN", FADE) end
        if r.GetMediaItemInfo_Value(right, "D_FADEINLEN") < FADE then r.SetMediaItemInfo_Value(right, "D_FADEINLEN", FADE) end
        n = n + 1
      end
    end
  end
  r.Undo_EndBlock2(0, "Setlist: cut items at region end", -1)
  r.UpdateArrange()
  refreshFix()
  S.status = string.format("%s cut at the region end. The parts behind stay where they are (excluded).", plural(n, "item"))
end

local function deleteItems(list)
  if #list == 0 then return end
  pushProject()
  r.Undo_BeginBlock2(0)
  for _, x in ipairs(list) do
    if r.ValidatePtr2(0, x.it, "MediaItem*") then r.DeleteTrackMediaItem(r.GetMediaItem_Track(x.it), x.it) end
  end
  r.Undo_EndBlock2(0, "Setlist: delete items", -1)
  r.UpdateArrange()
  refreshFix()
  S.status = string.format("%s deleted.", plural(#list, "item"))
end

local function itemRowLabel(x)
  if not x.label then
    local _, tn = r.GetTrackName(r.GetMediaItem_Track(x.it))
    local take = r.GetActiveTake(x.it)
    x.track = tn
    x.label = take and r.GetTakeName(take) or "(empty item)"
  end
end

local function fixItemTable(o, list, kind)
  local flags = TABLE_FLAGS & ~ImGui.TableFlags_ScrollY
  if not ImGui.BeginTable(ctx, "fx" .. kind, 5, flags) then return end
  ImGui.TableSetupColumn(ctx, "Track", ImGui.TableColumnFlags_WidthStretch, 1)
  ImGui.TableSetupColumn(ctx, "Item", ImGui.TableColumnFlags_WidthStretch, 1.6)
  ImGui.TableSetupColumn(ctx, "Problem", ImGui.TableColumnFlags_WidthFixed, 150)
  ImGui.TableSetupColumn(ctx, "Status", ImGui.TableColumnFlags_WidthFixed, 60)
  ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 230)
  ImGui.TableHeadersRow(ctx)
  for i, x in ipairs(list) do
    if r.ValidatePtr2(0, x.it, "MediaItem*") then
      itemRowLabel(x)
      ImGui.PushID(ctx, kind .. i)
      ImGui.TableNextRow(ctx)
      ImGui.TableNextColumn(ctx)
      if ImGui.Selectable(ctx, x.track .. "##sel", false, ImGui.SelectableFlags_SpanAllColumns | (K("SelectableFlags_AllowOverlap") or 0)) then
        selectItems({ x.it })
        r.SetEditCurPos(x.pos, true, false)
      end
      ImGui.TableNextColumn(ctx); ImGui.Text(ctx, x.label)
      ImGui.TableNextColumn(ctx)
      if kind == "past" then
        ImGui.TextColored(ctx, 0xFFB050FF, string.format("%.1f s past the end", x.pos + x.len - o.rend))
      elseif kind == "before" then
        ImGui.TextColored(ctx, 0x64D2FFFF, string.format("starts %.1f s before the start", o.start - x.pos))
      else
        ImGui.TextColored(ctx, 0xFF6B60FF, string.format("starts %.1f s after the end", x.pos - o.rend))
      end
      ImGui.TableNextColumn(ctx); ImGui.TextColored(ctx, STATE_COLOR[x.state] or 0xAAAAAAFF, x.state)
      ImGui.TableNextColumn(ctx)
      if kind == "before" then
        if ImGui.SmallButton(ctx, "Include here") then setItemsOwnerList({ x.it }, o.key, "Included in \"" .. o.name .. "\"") end
        tip("The item moves with this song from now on.")
        ImGui.SameLine(ctx)
      elseif kind == "past" then
        if ImGui.SmallButton(ctx, "Trim") then trimItems({ x }, o.rend) end
        tip("Shortens the item so it ends exactly at the region end (with a short fade).")
        ImGui.SameLine(ctx)
        if ImGui.SmallButton(ctx, "Cut") then cutItems({ x }, o.rend) end
        tip("Splits the item at the region end. The part behind stays where it is.")
        ImGui.SameLine(ctx)
      else
        if ImGui.SmallButton(ctx, "Delete") then deleteItems({ x }) end
        tip("Deletes this item (undo works).")
        ImGui.SameLine(ctx)
      end
      if x.state == "excluded" then
        if ImGui.SmallButton(ctx, "Include") then setItemsOwnerList({ x.it }, o.key, "Included in \"" .. o.name .. "\"") end
      else
        if ImGui.SmallButton(ctx, "Exclude") then setItemsOwnerList({ x.it }, "EXCLUDE", "Excluded") end
        tip("The item no longer moves with this song and stays where it is.")
      end
      ImGui.PopID(ctx)
    end
  end
  ImGui.EndTable(ctx)
end

local function tabFix()
  if not S.fix then S.fix = buildFix() end
  local songs = S.fix.songs
  if ImGui.Button(ctx, "Check again") then refreshFix(); return end
  ImGui.SameLine(ctx)
  if #songs == 0 then
    ImGui.TextColored(ctx, 0x30D158FF, "All good – every song is clean.")
    return
  end
  ImGui.TextDisabled(ctx, string.format("%s need attention. Open one to fix it item by item.", plural(#songs, "song")))

  if ImGui.BeginChild(ctx, "fixlist", 0, 0) then
    for si, s in ipairs(songs) do
      local o = s.owner
      ImGui.PushID(ctx, "song" .. si)
      local parts = {}
      if #s.past > 0 then parts[#parts + 1] = plural(#s.past, "item") .. " past the end" end
      if #s.outside > 0 then parts[#parts + 1] = #s.outside .. " outside" end
      if #s.before > 0 then parts[#parts + 1] = #s.before .. " before the start" end
      if s.overlapPrev then parts[#parts + 1] = "region overlaps previous" end
      if #s.grid > 0 then parts[#parts + 1] = "off grid" end
      local open = ImGui.CollapsingHeader(ctx, string.format("%s     %s###hdr", o.name, table.concat(parts, " · ")))
      if open then
        ImGui.Indent(ctx, 8)
        -- song-wide actions
        if #s.past > 0 or #s.outside > 0 then
          if ImGui.Button(ctx, "Extend region to item length") then extendRegion(o, s.maxEnd) end
          tip("Moves the region end to the bar after the last item.")
        end
        if #s.past > 0 then
          ImGui.SameLine(ctx)
          if redButton("Trim all to region") then trimItems(s.past, o.rend, "of \"" .. o.name .. "\"") end
          ImGui.SameLine(ctx)
          if ImGui.Button(ctx, "Cut all at region end") then cutItems(s.past, o.rend) end
        end
        if #s.outside > 0 then
          ImGui.SameLine(ctx)
          if redButton("Exclude all outside") then setItemsOwnerList(itemsOf(s.outside), "EXCLUDE", "Removed from \"" .. o.name .. "\"") end
        end

        if #s.past > 0 then
          ImGui.SeparatorText(ctx, "Running past the region end")
          fixItemTable(o, s.past, "past")
        end
        if #s.outside > 0 then
          ImGui.SeparatorText(ctx, "Outside the region (after its end)")
          fixItemTable(o, s.outside, "outside")
        end
        if #s.before > 0 then
          ImGui.SeparatorText(ctx, "Starting before the region (in the gap before this song)")
          if redButton("Extend song region to item start") then
            moveRegionStart(o, barTime(floorBar(s.minStart)), " (the bar of the first item)")
          end
          tip("Moves the region start back to the bar where the first of these items begins.")
          ImGui.SameLine(ctx)
          if ImGui.Button(ctx, "Include all here") then setItemsOwnerList(itemsOf(s.before), o.key, "Included in \"" .. o.name .. "\"") end
          fixItemTable(o, s.before, "before")
        end
        if s.overlapPrev then
          ImGui.SeparatorText(ctx, "Region start overlaps the previous song")
          local pv = s.overlapPrev
          ImGui.TextWrapped(ctx, string.format("This region starts %.1f s before \"%s\" ends. REAPER handles overlapping regions badly – the setlist can make the overlap for you instead (Insert Overlap).",
            pv.secs, pv.prev.name))
          if redButton("Start region after the previous song") then
            moveRegionStart(o, barTime(ceilBar(pv.prev.rend)), " (first bar after the previous song)")
          end
          tip("Moves the region start to the first full bar after the previous song's region. Items don't move.")
          ImGui.SameLine(ctx)
          if ImGui.Button(ctx, "End previous song here") then
            local pm = pv.prev.m
            pushProject()
            r.Undo_BeginBlock2(0)
            setMarker(pm, pm.pos, o.start, pm.name, pm.color)
            r.Undo_EndBlock2(0, "Setlist: shorten previous region", -1)
            r.UpdateTimeline()
            refreshFix()
          end
          tip("Shortens the previous song's region so it ends where this one starts.")
        end
        if #s.grid > 0 then
          ImGui.SeparatorText(ctx, "Grid")
          for gi, g in ipairs(s.grid) do
            ImGui.TextWrapped(ctx, g.text)
            if accentButton("Fix##grid" .. gi) then
              for _, other in ipairs(S.fix.grid) do other.on = (other == g) end
              fixGridIssues(S.fix.grid)
              refreshFix()
            end
          end
        end
        ImGui.Unindent(ctx, 8)
        ImGui.Dummy(ctx, 0, 6)
      end
      ImGui.PopID(ctx)
    end
    ImGui.EndChild(ctx)
  end
end

---------------------------------------------------------------------------
-- Sheets (modal dialogs inside the window)
---------------------------------------------------------------------------
applySheet = function()
  ImGui.SetNextWindowSize(ctx, 380, 0)
  if ImGui.BeginPopupModal(ctx, "Apply setlist?", nil, ImGui.WindowFlags_NoResize) then
    local disp, nA = displayOrder()
    local nS, nP, nO = 0, 0, 0
    for i = 1, nA do
      local k = disp[i].kind
      if k == "song" then nS = nS + 1 elseif k == "pause" then nP = nP + 1 else nO = nO + 1 end
    end
    ImGui.PushFont(ctx, FONT_BIG)
    ImGui.Text(ctx, string.format("%s  ·  about %s", plural(nS, "song"), fmtTime(simulate().total)))
    ImGui.PopFont(ctx)
    ImGui.TextDisabled(ctx, string.format("%s, %s, %d not played", plural(nP, "pause"), plural(nO, "overlap"), #disp - nA))
    ImGui.Dummy(ctx, 0, 4)
    ImGui.TextWrapped(ctx, "Songs, items, markers, automation and the tempo map will be rearranged in this order. You can undo it in one step.")
    ImGui.Dummy(ctx, 0, 8)
    local enter = ImGui.IsKeyPressed(ctx, ImGui.Key_Enter) or (K("Key_KeypadEnter") and ImGui.IsKeyPressed(ctx, K("Key_KeypadEnter")))
    if ImGui.Button(ctx, "Cancel", 170, 0) or ImGui.IsKeyPressed(ctx, ImGui.Key_Escape) then ImGui.CloseCurrentPopup(ctx) end
    ImGui.SameLine(ctx)
    if accentButton("Apply", 170) or enter then
      ImGui.CloseCurrentPopup(ctx)
      apply()
      S.fix = nil
    end
    ImGui.EndPopup(ctx)
  end
end

newSongSheet = function()
  ImGui.SetNextWindowSize(ctx, 380, 0)
  if ImGui.BeginPopupModal(ctx, "New song", nil, ImGui.WindowFlags_NoResize) then
    local d = S.newSong
    ImGui.TextWrapped(ctx, "Creates an empty song region with its own tempo. It is placed after the selected song when you press Apply.")
    ImGui.Dummy(ctx, 0, 4)
    ImGui.SetNextItemWidth(ctx, 220)
    if ImGui.IsWindowAppearing(ctx) then ImGui.SetKeyboardFocusHere(ctx) end
    local c1, v1 = ImGui.InputText(ctx, "Name", d.name); if c1 then d.name = v1 end
    ImGui.SetNextItemWidth(ctx, 100)
    local c2, v2 = ImGui.InputInt(ctx, "Bars", d.bars, 0, 0); if c2 then d.bars = math.max(1, v2) end
    ImGui.SetNextItemWidth(ctx, 100)
    local c3, v3 = ImGui.InputDouble(ctx, "BPM", d.bpm, 0, 0, "%.1f"); if c3 then d.bpm = math.max(20, math.min(400, v3)) end
    ImGui.SetNextItemWidth(ctx, 45)
    local c4, v4 = ImGui.InputInt(ctx, "##num", d.num, 0, 0); if c4 then d.num = math.max(1, math.min(32, v4)) end
    ImGui.SameLine(ctx); ImGui.Text(ctx, "/"); ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 45)
    local c5, v5 = ImGui.InputInt(ctx, "Meter##den", d.den, 0, 0); if c5 then d.den = math.max(1, math.min(32, v5)) end
    ImGui.Dummy(ctx, 0, 8)
    if ImGui.Button(ctx, "Cancel", 170, 0) or ImGui.IsKeyPressed(ctx, ImGui.Key_Escape) then ImGui.CloseCurrentPopup(ctx) end
    ImGui.SameLine(ctx)
    if accentButton("Create", 170) then
      ImGui.CloseCurrentPopup(ctx)
      createPlaceholder(d.name ~= "" and d.name or "New song", d.bars, d.bpm, d.num, d.den)
    end
    ImGui.EndPopup(ctx)
  end
end

shiftSheet = function()
  ImGui.SetNextWindowSize(ctx, 400, 0)
  if ImGui.BeginPopupModal(ctx, "Shift songs", nil, ImGui.WindowFlags_NoResize) then
    local d = S.shiftDlg
    local l = selectedSongs()
    local names = {}
    for i = 1, math.min(3, #l) do names[#names + 1] = entryName(l[i]) end
    ImGui.TextWrapped(ctx, string.format("Moves the items, markers and automation of %s%s. The tempo map stays where it is.",
      table.concat(names, ", "), #l > 3 and string.format(" and %d more", #l - 3) or ""))
    ImGui.Dummy(ctx, 0, 4)
    ImGui.SetNextItemWidth(ctx, 100)
    local c1, v1 = ImGui.InputDouble(ctx, "##amt", d.amount, 0, 0, "%g"); if c1 then d.amount = v1 end
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 100)
    local c2, v2 = ImGui.Combo(ctx, "##unit", d.unit, "beats\0bars\0ms\0"); if c2 then d.unit = v2 end
    ImGui.SameLine(ctx)
    ImGui.TextDisabled(ctx, "negative = earlier")
    local c3, v3 = ImGui.Checkbox(ctx, "Move the song region too", d.withRegion); if c3 then d.withRegion = v3 end
    ImGui.Dummy(ctx, 0, 8)
    if ImGui.Button(ctx, "Cancel", 180, 0) or ImGui.IsKeyPressed(ctx, ImGui.Key_Escape) then ImGui.CloseCurrentPopup(ctx) end
    ImGui.SameLine(ctx)
    if accentButton("Shift", 180) then
      ImGui.CloseCurrentPopup(ctx)
      shiftSongs(l, d.amount, d.unit, d.withRegion)
    end
    ImGui.EndPopup(ctx)
  end
end

---------------------------------------------------------------------------
-- Tab: Setlist
---------------------------------------------------------------------------
local function pauseEditor(e, sim)
  ImGui.Indent(ctx, 16)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextDisabled(ctx, "Length")
  ImGui.SameLine(ctx)
  if ImGui.RadioButton(ctx, "bars", e.unit ~= "sec") and e.unit == "sec" then pushList(); e.unit = "bars"; save() end
  ImGui.SameLine(ctx)
  if ImGui.RadioButton(ctx, "seconds", e.unit == "sec") and e.unit ~= "sec" then pushList(); e.unit = "sec"; save() end
  ImGui.SameLine(ctx)
  ImGui.SetNextItemWidth(ctx, 90)
  if e.unit == "sec" then
    local c, v = ImGui.DragDouble(ctx, "##secs", e.secs or 30, 0.5, 1, 3600, "%.0f s")
    if ImGui.IsItemActivated(ctx) then pushList() end
    if c then e.secs = math.max(1, v); save() end
  else
    local c, v = ImGui.DragInt(ctx, "##bars", math.floor(e.bars or 8), 0.1, 1, 512, "%d bars")
    if ImGui.IsItemActivated(ctx) then pushList() end
    if c then e.bars = math.max(1, v); save() end
  end
  local b = sim.byEntry[e]
  if b then
    ImGui.SameLine(ctx)
    ImGui.TextDisabled(ctx, string.format("= %s · %.1f s", plural(b.bars, "bar"), b.len))
  end

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextDisabled(ctx, "Tempo ")
  ImGui.SameLine(ctx)
  local modes = { "keep", "next", "custom" }
  local mi = (indexOf(modes, e.tempoMode or "keep") or 1) - 1
  ImGui.SetNextItemWidth(ctx, 230)
  local cm, vm = ImGui.Combo(ctx, "##tmode", mi, "keep tempo of the song before\0next song's tempo (count-in)\0custom tempo\0")
  if cm then
    pushList()
    e.tempoMode = modes[vm + 1]
    if e.tempoMode == "custom" and (e.bpm or 0) <= 0 then e.bpm = 120 end
    save()
  end
  if e.tempoMode == "custom" then
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 90)
    local cb, vb = ImGui.DragDouble(ctx, "##bpm", e.bpm or 120, 0.2, 20, 400, "%.1f BPM")
    if ImGui.IsItemActivated(ctx) then pushList() end
    if cb then e.bpm = vb; save() end
  end
  ImGui.Unindent(ctx, 16)
end

local function overlapEditor(e, disp, i)
  ImGui.Indent(ctx, 16)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextDisabled(ctx, "The next song starts")
  ImGui.SameLine(ctx)
  ImGui.SetNextItemWidth(ctx, 80)
  local c, v = ImGui.DragInt(ctx, "##ovbars", math.floor(e.bars or 1), 0.1, 1, 64, (e.bars or 1) == 1 and "%d bar" or "%d bars")
  if ImGui.IsItemActivated(ctx) then pushList() end
  if c then e.bars = math.max(1, v); save() end
  ImGui.SameLine(ctx)
  ImGui.TextDisabled(ctx, "early and overlaps the song before.")
  local prev, nxt = overlapNeighbours(disp, i)
  local warn = overlapWarning(prev, nxt)
  if warn then ImGui.TextColored(ctx, 0xFF9F0AFF, warn) end
  ImGui.Unindent(ctx, 16)
end

---------------------------------------------------------------------------
-- Preset bar + sheets
---------------------------------------------------------------------------
local STATUS_STYLE = {
  ok = { 0x30D158FF, "found" },
  name = { 0x64D2FFFF, "found by name" },
  check = { 0xFFD60AFF, "check" },
  missing = { 0xFF453AFF, "missing" },
}

local function presetBar()
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextDisabled(ctx, "Preset")
  ImGui.SameLine(ctx)
  local names, cur = "— none —\0", 0
  for i, p in ipairs(S.presets) do
    names = names .. p.name .. "\0"
    if p.name == S.currentPreset then cur = i end
  end
  ImGui.SetNextItemWidth(ctx, 200)
  local c, v = ImGui.Combo(ctx, "##preset", cur, names)
  if c and v ~= cur then
    if v == 0 then
      S.currentPreset = nil
      savePresets()
    else
      openPreview(S.presets[v].text, "project")
    end
  end
  tip("Choosing a preset shows a preview first – nothing changes until you press Load.")
  if S.currentPreset and presetModified() then
    ImGui.SameLine(ctx)
    ImGui.TextColored(ctx, 0xFF9F0AFF, "edited")
    tip("The list differs from the saved preset. \"Save\" updates it.")
  end
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, not S.currentPreset)
  if ImGui.Button(ctx, "Save") then savePreset(S.currentPreset) end
  ImGui.EndDisabled(ctx)
  tip("Saves the current list into the selected preset.")
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Save as…") then
    S.presetName = S.currentPreset and (S.currentPreset .. " copy") or "New preset"
    S.openSaveAs = true
  end
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, not S.currentPreset)
  if ImGui.Button(ctx, "Delete##preset") then
    if r.MB(string.format("Delete the preset \"%s\"?\n\n(Only the preset – songs and the project stay untouched.)", S.currentPreset),
        SCRIPT, 1) == 1 then deletePreset(S.currentPreset) end
  end
  ImGui.EndDisabled(ctx)
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Export…") then ImGui.OpenPopup(ctx, "exportMenu") end
  tip("Share the current list as a .setlist file or as text.")
  if ImGui.BeginPopup(ctx, "exportMenu") then
    local name = S.currentPreset or "Setlist"
    if ImGui.MenuItem(ctx, "Save as .setlist file…") then exportToFile(name) end
    if ImGui.MenuItem(ctx, "Copy as text (for chat / mail)") then
      ImGui.SetClipboardText(ctx, buildPresetText(name))
      S.status = "Setlist copied to the clipboard."
    end
    ImGui.EndPopup(ctx)
  end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Import…") then ImGui.OpenPopup(ctx, "importMenu") end
  if ImGui.BeginPopup(ctx, "importMenu") then
    if ImGui.MenuItem(ctx, "From .setlist file…") then importFromFile() end
    if ImGui.MenuItem(ctx, "From clipboard text") then openPreview(ImGui.GetClipboardText(ctx) or "", "clipboard") end
    ImGui.EndPopup(ctx)
  end
end

local function saveAsSheet()
  if S.openSaveAs then ImGui.OpenPopup(ctx, "Save preset"); S.openSaveAs = false end
  ImGui.SetNextWindowSize(ctx, 360, 0)
  if ImGui.BeginPopupModal(ctx, "Save preset", nil, ImGui.WindowFlags_NoResize) then
    ImGui.TextWrapped(ctx, "Saves the current order, what is included / not played, pauses, overlaps and groups.")
    ImGui.Dummy(ctx, 0, 4)
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.IsWindowAppearing(ctx) then ImGui.SetKeyboardFocusHere(ctx) end
    local enter, v = ImGui.InputText(ctx, "##pname", S.presetName or "", ImGui.InputTextFlags_EnterReturnsTrue)
    if ImGui.IsItemEdited(ctx) then S.presetName = v end
    local exists = findPreset(S.presetName or "") ~= nil
    if exists then ImGui.TextColored(ctx, 0xFF9F0AFF, "A preset with this name exists – it will be replaced.") end
    ImGui.Dummy(ctx, 0, 6)
    if ImGui.Button(ctx, "Cancel", 165, 0) or ImGui.IsKeyPressed(ctx, ImGui.Key_Escape) then ImGui.CloseCurrentPopup(ctx) end
    ImGui.SameLine(ctx)
    if accentButton("Save", 165) or enter then
      if enter then S.presetName = v end
      ImGui.CloseCurrentPopup(ctx)
      savePreset(S.presetName)
    end
    ImGui.EndPopup(ctx)
  end
end

local function previewSheet()
  if S.openPreview then ImGui.OpenPopup(ctx, "Load preset"); S.openPreview = false end
  ImGui.SetNextWindowSize(ctx, 560, 0)
  if ImGui.BeginPopupModal(ctx, "Load preset", nil, ImGui.WindowFlags_NoResize) then
    local pv = S.preview
    if not pv then ImGui.CloseCurrentPopup(ctx); ImGui.EndPopup(ctx); return end
    local P = pv.P
    ImGui.PushFont(ctx, FONT_BIG)
    ImGui.Text(ctx, P.name or "Unnamed preset")
    ImGui.PopFont(ctx)
    ImGui.TextDisabled(ctx, string.format("from \"%s\"%s", P.project or "?", P.created and ("  ·  " .. P.created) or ""))

    if pv.otherProject then
      ImGui.Dummy(ctx, 0, 4)
      ImGui.PushStyleColor(ctx, ImGui.Col_ChildBg, 0x5A1A1AFF)
      if ImGui.BeginChild(ctx, "warnOther", 0, 64, ImGui.ChildFlags_Border) then
        ImGui.TextColored(ctx, 0xFF8A80FF, "This preset comes from a DIFFERENT project.")
        ImGui.TextWrapped(ctx, string.format("It was made in \"%s\", this is \"%s\". Check the matches below carefully.",
          P.project or "?", projectName()))
        ImGui.EndChild(ctx)
      end
      ImGui.PopStyleColor(ctx)
    elseif pv.unknownProject then
      ImGui.TextColored(ctx, 0xFFD60AFF, "This project has no setlist ID yet, so the origin can't be verified. Check the matches.")
    end

    local cnt = { ok = 0, name = 0, check = 0, missing = 0 }
    for _, row in ipairs(pv.rows) do if row.kind == "song" then cnt[row.status] = cnt[row.status] + 1 end end
    ImGui.Dummy(ctx, 0, 4)
    ImGui.Text(ctx, string.format("%d found  ·  %d by name  ·  %d to check  ·  %d missing", cnt.ok, cnt.name, cnt.check, cnt.missing))
    if #pv.extra > 0 then
      ImGui.TextDisabled(ctx, string.format("%s of this project %s not in the preset – they go to Not played.",
        plural(#pv.extra, "song"), #pv.extra == 1 and "is" or "are"))
    end

    if ImGui.BeginTable(ctx, "pvrows", 4, TABLE_FLAGS, 0, 260) then
      ImGui.TableSetupScrollFreeze(ctx, 0, 1)
      ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 96)
      ImGui.TableSetupColumn(ctx, "In preset", ImGui.TableColumnFlags_WidthStretch, 2)
      ImGui.TableSetupColumn(ctx, "In this project", ImGui.TableColumnFlags_WidthStretch, 2)
      ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 80)
      ImGui.TableHeadersRow(ctx)
      for i, row in ipairs(pv.rows) do
        ImGui.TableNextRow(ctx)
        ImGui.TableNextColumn(ctx)
        if row.kind == "song" then
          local st = STATUS_STYLE[row.status]
          local x, y = ImGui.GetCursorScreenPos(ctx)
          ImGui.DrawList_AddCircleFilled(ImGui.GetWindowDrawList(ctx), x + 6, y + ImGui.GetTextLineHeight(ctx) / 2, 4, st[1])
          ImGui.SetCursorScreenPos(ctx, x + 16, y)
          ImGui.TextColored(ctx, st[1], st[2])
          if row.note and ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, row.note) end
        else
          ImGui.TextDisabled(ctx, row.kind)
        end
        ImGui.TableNextColumn(ctx)
        ImGui.Text(ctx, row.name)
        ImGui.TableNextColumn(ctx)
        if row.kind == "song" then
          local m = row.key and S.songs[row.key]
          if m then ImGui.Text(ctx, m.name)
          elseif pv.missingMode == 2 then ImGui.TextDisabled(ctx, "→ new placeholder")
          else ImGui.TextDisabled(ctx, "→ left out") end
        end
        ImGui.TableNextColumn(ctx)
        if row.L.notplayed then ImGui.TextDisabled(ctx, "not played") end
      end
      ImGui.EndTable(ctx)
    end

    if cnt.missing > 0 then
      ImGui.AlignTextToFramePadding(ctx)
      ImGui.Text(ctx, "Missing songs:")
      ImGui.SameLine(ctx)
      if ImGui.RadioButton(ctx, "leave out", pv.missingMode == 1) then pv.missingMode = 1 end
      ImGui.SameLine(ctx)
      if ImGui.RadioButton(ctx, "create empty placeholders", pv.missingMode == 2) then pv.missingMode = 2 end
    end
    local canLoad = true
    if pv.otherProject then
      local _, v = ImGui.Checkbox(ctx, "I know this preset is from another project", pv.confirmOther)
      pv.confirmOther = v
      canLoad = v
    end
    ImGui.Dummy(ctx, 0, 4)
    ImGui.TextDisabled(ctx, "Loading only changes the list. The project changes when you press Apply.")
    ImGui.Dummy(ctx, 0, 4)
    if ImGui.Button(ctx, "Cancel", 260, 0) or ImGui.IsKeyPressed(ctx, ImGui.Key_Escape) then
      S.preview = nil
      ImGui.CloseCurrentPopup(ctx)
    end
    ImGui.SameLine(ctx)
    ImGui.BeginDisabled(ctx, not canLoad)
    if accentButton("Load", 260) then
      ImGui.CloseCurrentPopup(ctx)
      loadPreview()
    end
    ImGui.EndDisabled(ctx)
    ImGui.EndPopup(ctx)
  end
end


local function tabSetlist()
  if lanesActive() and S.cfg.songLane < 0 then songLanePrompt(); return end

  local sim = simulate()
  local fixMap = issuesByEntry()

  presetBar()
  saveAsSheet()
  previewSheet()
  ImGui.Dummy(ctx, 0, 2)

  -- row 1: insert / read ............................. undo / apply
  if ImGui.Button(ctx, "Insert Song") then
    S.newSong = { name = "New song", bars = 16, bpm = 120, num = 4, den = 4 }
    ImGui.OpenPopup(ctx, "New song")
  end
  tip("Adds an empty placeholder song after the selection – drop the audio in later.")
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Insert Pause") then insertAfterSelection(newPause()) end
  tip("Adds a pause after the selected song.")
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Insert Overlap") then insertAfterSelection(newOverlap()) end
  tip("The next song starts a few bars early and overlaps the one before.")
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Read order from timeline") then readFromTimeline() end
  tip("Rebuilds the list from the current project. Groups are kept.")
  local winW = ImGui.GetWindowWidth(ctx)
  local lastX2 = ImGui.GetItemRectMax(ctx)
  local winX = ImGui.GetWindowPos(ctx)
  if lastX2 - winX + 12 < winW - 190 then ImGui.SameLine(ctx, winW - 190) end
  if ImGui.Button(ctx, "Undo") then undo() end
  tip("Cmd/Ctrl+Z")
  ImGui.SameLine(ctx)
  if accentButton("Apply…", 90) then ImGui.OpenPopup(ctx, "Apply setlist?") end
  applySheet()
  if S.openShift then ImGui.OpenPopup(ctx, "Shift songs"); S.openShift = false end
  newSongSheet()
  shiftSheet()

  -- row 2: selection actions (always visible, greyed out when not possible)
  local selL = selectedList()
  local selSongs = selectedSongs()
  local anyGrouped = false
  for _, e in ipairs(selL) do if e.group then anyGrouped = true end end
  if S.selE and S.selE.group then anyGrouped = true end
  ImGui.BeginDisabled(ctx, #selL < 2)
  if ImGui.Button(ctx, "Group") then groupSelection() end
  ImGui.EndDisabled(ctx)
  tip("Everything from the first to the last selected row moves and plays together – saved in the project.")
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, not anyGrouped)
  if ImGui.Button(ctx, "Ungroup") then ungroupSelection() end
  ImGui.EndDisabled(ctx)
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, #selSongs ~= 2)
  if ImGui.Button(ctx, "Swap") then swapSongs() end
  ImGui.EndDisabled(ctx)
  tip("Exchanges the two selected songs. Pauses and overlaps stay where they are.")
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, #selSongs == 0)
  if ImGui.Button(ctx, "Shift…") then
    S.shiftDlg = S.shiftDlg or { amount = 1, unit = 0, withRegion = false }
    S.openShift = true
  end
  ImGui.EndDisabled(ctx)
  tip("Moves the content of the selected songs by beats, bars or milliseconds.")
  lastX2 = ImGui.GetItemRectMax(ctx)
  if lastX2 - winX + 12 < winW - 190 then ImGui.SameLine(ctx, winW - 190) end
  local disp, nA = displayOrder()
  local nSongsActive = 0
  for i = 1, nA do if disp[i].kind == "song" then nSongsActive = nSongsActive + 1 end end
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextDisabled(ctx, string.format("%s · %s", plural(nSongsActive, "song"), fmtTime(sim.total)))
  ImGui.SameLine(ctx)
  if iconButton("##help", "help", 22) then ImGui.OpenPopup(ctx, "help") end
  tip("Help")
  if ImGui.BeginPopup(ctx, "help") then
    ImGui.Text(ctx, "Click a row to select it. Shift-click selects a range, Cmd/Ctrl-click adds rows.")
    ImGui.Text(ctx, "Drag rows to reorder – a song takes its pause or overlap along, groups move as one.")
    ImGui.Text(ctx, "The Include checkbox switches a song between the set and Not played.")
    ImGui.Text(ctx, "Double-click or F2 renames.  Delete removes.  Cmd/Ctrl/Alt + Up/Down moves.")
    ImGui.Text(ctx, "Cmd/Ctrl+Z undoes.  Apply rebuilds the project in this order (one undo step).")
    ImGui.EndPopup(ctx)
  end

  -- keyboard
  if ImGui.IsWindowFocused(ctx, ImGui.FocusedFlags_RootAndChildWindows) and not ImGui.IsAnyItemActive(ctx)
    and not ImGui.IsPopupOpen(ctx, "", K("PopupFlags_AnyPopupId") or 0) then
    local mods = ImGui.GetKeyMods(ctx)
    local cmd = (mods & MOD_CMD) ~= 0
    local alt = (mods & ImGui.Mod_Alt) ~= 0
    if cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_Z) then undo() end
    if cmd and ImGui.IsKeyPressed(ctx, ImGui.Key_G) then groupSelection() end
    if ImGui.IsKeyPressed(ctx, ImGui.Key_Delete) or ImGui.IsKeyPressed(ctx, ImGui.Key_Backspace) then
      local l = selectedList()
      if #l == 0 and S.selE then l = { S.selE } end
      removeEntries(l)
    end
    if ImGui.IsKeyPressed(ctx, ImGui.Key_F2) and S.selE and S.selE.kind ~= "overlap" then
      S.renaming, S.renameBuf, S.renameFocus = S.selE, entryName(S.selE), true
    end
    if ImGui.IsKeyPressed(ctx, ImGui.Key_UpArrow) then
      if cmd or alt then moveSelectionBy(-1) else stepSelection(-1) end
    end
    if ImGui.IsKeyPressed(ctx, ImGui.Key_DownArrow) then
      if cmd or alt then moveSelectionBy(1) else stepSelection(1) end
    end
  end

  disp, nA = displayOrder()
  local A = getAnalysis()
  local _, availH = ImGui.GetContentRegionAvail(ctx)
  local tableH = math.max(160, availH - (S.itemsOpen and 300 or 40))
  local dropSrc, dropTarget, dropToSeparator, rowAction
  local flags = ImGui.TableFlags_ScrollY | ImGui.TableFlags_RowBg | ImGui.TableFlags_BordersInnerH | (K("TableFlags_PadOuterX") or 0)
  local dl
  local YELLOW, GREEN, GREY, ORANGE = 0xFFD60AFF, 0x30D158FF, 0x8E8E93FF, 0xFF9F0AFF
  if ImGui.BeginTable(ctx, "setlist", 7, flags, 0, tableH) then
    dl = ImGui.GetWindowDrawList(ctx)
    ImGui.TableSetupScrollFreeze(ctx, 0, 1)
    ImGui.TableSetupColumn(ctx, "No.", ImGui.TableColumnFlags_WidthFixed, 32)     -- number / drag handle
    ImGui.TableSetupColumn(ctx, "Group", ImGui.TableColumnFlags_WidthFixed, 46)   -- group link
    ImGui.TableSetupColumn(ctx, "Include", ImGui.TableColumnFlags_WidthFixed, 56) -- checkbox / trash
    ImGui.TableSetupColumn(ctx, "Song", ImGui.TableColumnFlags_WidthStretch, 3)
    ImGui.TableSetupColumn(ctx, "Starts", ImGui.TableColumnFlags_WidthFixed, 50)
    ImGui.TableSetupColumn(ctx, "Length", ImGui.TableColumnFlags_WidthFixed, 70)
    ImGui.TableSetupColumn(ctx, "Start tempo", ImGui.TableColumnFlags_WidthFixed, 104)
    ImGui.TableHeadersRow(ctx)

    -- section header row ("In the set" / "Not played"), also a drop target
    local function sectionRow(title, sub, isNotPlayed)
      ImGui.TableNextRow(ctx, 0, 34)
      ImGui.TableNextColumn(ctx)
      ImGui.PushStyleColor(ctx, ImGui.Col_HeaderHovered, 0)
      ImGui.PushStyleColor(ctx, ImGui.Col_HeaderActive, 0)
      ImGui.Selectable(ctx, "##sec" .. title, false, ImGui.SelectableFlags_SpanAllColumns | (K("SelectableFlags_AllowOverlap") or 0), 0, 30)
      ImGui.PopStyleColor(ctx, 2)
      local x1, y1 = ImGui.GetItemRectMin(ctx)
      local x2, y2 = ImGui.GetItemRectMax(ctx)
      if isNotPlayed and ImGui.BeginDragDropTarget(ctx) then
        local ok, payload = ImGui.AcceptDragDropPayload(ctx, "SLM_ROW")
        if ok then dropSrc, dropToSeparator = tonumber(payload), true end
        ImGui.EndDragDropTarget(ctx)
      end
      ImGui.TableSetColumnIndex(ctx, 3)
      local tx = ImGui.GetCursorScreenPos(ctx)
      ImGui.PushFont(ctx, FONT_BIG)
      local tw, th = ImGui.CalcTextSize(ctx, title)
      ImGui.PopFont(ctx)
      ImGui.DrawList_PushClipRect(dl, x1, y1, x2, y2, false)
      ImGui.DrawList_AddTextEx(dl, FONT_BIG, 21, tx, (y1 + y2) / 2 - th / 2, 0xEDEDEDFF, title)
      local sh = ImGui.GetTextLineHeight(ctx)
      ImGui.DrawList_AddText(dl, tx + tw + 10, (y1 + y2) / 2 - sh / 2 + 2, GREY, sub)
      ImGui.DrawList_PopClipRect(dl)
    end

    if nA > 0 then
      local nS = 0
      for j = 1, nA do if disp[j].kind == "song" then nS = nS + 1 end end
      sectionRow("Set", string.format("%s · %s", plural(nS, "song"), fmtTime(sim.total)), false)
    end
    local function centerY(ry1, ry2, h)
      local x = ImGui.GetCursorScreenPos(ctx)
      ImGui.SetCursorScreenPos(ctx, x, math.floor((ry1 + ry2) / 2 - h / 2))
    end
    local songNo = 0
    for i, e in ipairs(disp) do
      if i == nA + 1 then
        sectionRow("Not played", string.format("%d · drag songs here or press Delete", #disp - nA), true)
      end
      local isSong = e.kind == "song"
      local rowH = isSong and 30 or 22
      local b = sim.byEntry[e]
      ImGui.PushID(ctx, "e" .. e.uid)
      ImGui.TableNextRow(ctx, 0, rowH)

      -- col 1: number + row selectable (whole row clickable, drag handle)
      ImGui.TableNextColumn(ctx)
      local num = ""
      if isSong and e.active then songNo = songNo + 1; num = tostring(songNo) end
      local cy0 = ImGui.GetCursorPosY(ctx)
      if ImGui.Selectable(ctx, "##row", isSel(e), SEL_FLAGS, 0, rowH - 4) then
        local mods = ImGui.GetKeyMods(ctx)
        local cmd = (mods & MOD_CMD) ~= 0
        clickEntry(e, cmd, (mods & ImGui.Mod_Shift) ~= 0)
        if isSong and not cmd and (mods & ImGui.Mod_Shift) == 0 then
          -- playhead to the song: always when stopped, while playing only with Cmd/Ctrl-click
          local m = S.songs[e.key]
          local playing = (r.GetPlayState() & 1) == 1
          if m and not playing then r.SetEditCurPos(m.pos, true, false) end
        elseif isSong and cmd and (r.GetPlayState() & 1) == 1 then
          local m = S.songs[e.key]
          if m then r.SetEditCurPos(m.pos, true, true) end
        end
        if ImGui.IsMouseDoubleClicked(ctx, 0) and e.kind ~= "overlap" then
          S.renaming, S.renameBuf, S.renameFocus = e, entryName(e), true
        end
      end
      local rx1, ry1 = ImGui.GetItemRectMin(ctx)
      local rx2, ry2 = ImGui.GetItemRectMax(ctx)
      if ImGui.BeginDragDropSource(ctx) then
        ImGui.SetDragDropPayload(ctx, "SLM_ROW", tostring(e.uid))
        local block = dragBlock(e)
        ImGui.Text(ctx, #block > 1 and string.format("%s + %d more", entryName(e), #block - 1) or entryName(e))
        ImGui.EndDragDropSource(ctx)
      end
      if ImGui.BeginDragDropTarget(ctx) then
        local ok, payload = ImGui.AcceptDragDropPayload(ctx, "SLM_ROW")
        if ok then dropSrc, dropTarget = tonumber(payload), e end
        ImGui.EndDragDropTarget(ctx)
      end
      if num ~= "" then
        local tw, th = ImGui.CalcTextSize(ctx, num)
        ImGui.DrawList_AddText(dl, rx1 + 4, (ry1 + ry2 - th) / 2, GREY, num)
      end

      -- col 2: group link (yellow chain on the first row, a yellow line through the rest)
      ImGui.TableNextColumn(ctx)
      if e.group then
        local gx1, gy = ImGui.GetCursorScreenPos(ctx)
        local cx = gx1 + 16
        local prevSame = disp[i - 1] and disp[i - 1].group == e.group and disp[i - 1].active == e.active
        local nextSame = disp[i + 1] and disp[i + 1].group == e.group and disp[i + 1].active == e.active
        local top, bot = ry1 - 2, ry2 + 2
        if not prevSame then top = (ry1 + ry2) / 2 end
        if not nextSame then bot = (ry1 + ry2) / 2 end
        ImGui.DrawList_AddLine(dl, cx, top, cx, bot, YELLOW, 2)
        if not prevSame then
          drawIcon(dl, "link", cx - 8, (ry1 + ry2) / 2 - 8, 16, YELLOW)
        end
        ImGui.Dummy(ctx, 16, 1)
        if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, "Grouped – these rows always move and play together") end
      end

      -- col 3: include checkbox (songs) / delete (pauses, overlaps)
      ImGui.TableNextColumn(ctx)
      local cw = ImGui.GetContentRegionAvail(ctx)
      if isSong then
        centerY(ry1, ry2, ImGui.GetFrameHeight(ctx))
        ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + (cw - ImGui.GetFrameHeight(ctx)) / 2)
        local ch = ImGui.Checkbox(ctx, "##inc", e.active)
        if ch then rowAction = { "toggle", e } end
        tip(e.active and "Included in the set – untick to move it to Not played" or "Not played – tick to add it to the set")
      else
        centerY(ry1, ry2, 20)
        ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + (cw - 20) / 2)
        if iconButton("##del", "trash", 20) then rowAction = { "remove", e } end
        tip(e.group and "Remove (it's grouped – the whole group goes to Not played)" or "Delete this " .. e.kind)
      end

      -- col 4: name (songs prominent, transitions as slim connector lines)
      ImGui.TableNextColumn(ctx)
      if S.renaming == e then
        ImGui.SetNextItemWidth(ctx, -1)
        if S.renameFocus then ImGui.SetKeyboardFocusHere(ctx); S.renameFocus = false end
        local done, v = ImGui.InputText(ctx, "##ren", S.renameBuf, ImGui.InputTextFlags_EnterReturnsTrue)
        if ImGui.IsItemEdited(ctx) then S.renameBuf = v end
        if done then
          commitRename(e, v); S.renaming = nil
        elseif ImGui.IsKeyPressed(ctx, ImGui.Key_Escape) or ImGui.IsItemDeactivated(ctx) then
          S.renaming = nil
        end
      elseif isSong then
        local m = S.songs[e.key]
        local x, y = ImGui.GetCursorScreenPos(ctx)
        ImGui.DrawList_AddRectFilled(dl, x, ry1 + 4, x + 4, ry2 - 4, rgba(m.color), 2)
        ImGui.SetCursorScreenPos(ctx, x + 12, math.floor((ry1 + ry2) / 2 - ImGui.GetTextLineHeight(ctx) / 2))
        if e.active then
          ImGui.Text(ctx, m.name ~= "" and m.name or "(unnamed region)")
        else
          ImGui.TextColored(ctx, GREY, m.name ~= "" and m.name or "(unnamed region)")
        end
      else
        local x, y = ImGui.GetCursorScreenPos(ctx)
        local midY = (ry1 + ry2) / 2
        local col = e.kind == "pause" and 0xB0B0B8FF or ORANGE
        ImGui.DrawList_AddLine(dl, x + 2, ry1, x + 2, ry2, 0xFFFFFF22, 1)  -- connector
        drawIcon(dl, e.kind, x + 10, midY - 7, 14, col)
        local txt
        if e.kind == "pause" then
          local label = (e.label and e.label ~= "" and e.label ~= "Pause") and e.label or "Pause"
          local tempo = (e.tempoMode == "next") and "count-in tempo"
            or (e.tempoMode == "custom") and string.format("%g BPM", e.bpm or 120) or "keep tempo"
          txt = b and string.format("%s  ·  %s  ·  %.0f s  ·  %s", label, plural(b.bars, "bar"), b.len, tempo) or label
        else
          local prev, nxt = overlapNeighbours(disp, i)
          local warn = overlapWarning(prev, nxt)
          txt = string.format("Overlap  ·  %s%s", plural(math.floor(e.bars or 1), "bar"), warn and "  ·  tempo differs" or "")
        end
        ImGui.DrawList_PushClipRect(dl, x, ry1, rx2 - 40, ry2, false)
        ImGui.DrawList_AddText(dl, x + 32, midY - ImGui.GetTextLineHeight(ctx) / 2, col, txt)
        ImGui.DrawList_PopClipRect(dl)
        ImGui.Dummy(ctx, 1, 1)
      end

      -- col 5: starts
      ImGui.TableNextColumn(ctx)
      if isSong and b and e.active then
        centerY(ry1, ry2, ImGui.GetTextLineHeight(ctx))
        ImGui.TextDisabled(ctx, fmtTime(b.start))
      end

      -- col 6: length + quiet issue dot
      ImGui.TableNextColumn(ctx)
      if isSong then
        local m = S.songs[e.key]
        centerY(ry1, ry2, ImGui.GetTextLineHeight(ctx))
        ImGui.Text(ctx, fmtTime(m.rend - m.pos))
        local iss = fixMap[e]
        if iss then
          ImGui.SameLine(ctx)
          local x, y = ImGui.GetCursorScreenPos(ctx)
          local dotCol = (#iss.outside > 0 or #(iss.before or {}) > 0) and 0xFF453AFF or ORANGE
          local lh = ImGui.GetTextLineHeight(ctx)
          ImGui.InvisibleButton(ctx, "##iss", 12, lh)
          ImGui.DrawList_AddCircleFilled(dl, x + 6, y + lh / 2, 4, dotCol)
          if ImGui.IsItemHovered(ctx) then
            local t = {}
            if #iss.past > 0 then t[#t + 1] = string.format("%s run %.1f s past the region end", plural(#iss.past, "item"), iss.maxEnd - m.rend) end
            if #iss.outside > 0 then t[#t + 1] = string.format("%s outside the region area", plural(#iss.outside, "item")) end
            if #(iss.before or {}) > 0 then t[#t + 1] = string.format("%s start before the region", plural(#iss.before, "item")) end
            if iss.overlapPrev then t[#t + 1] = string.format("region starts %.1f s before the previous song ends", iss.overlapPrev.secs) end
            ImGui.SetTooltip(ctx, table.concat(t, "\n") .. "\nClick to open Fix.")
          end
          if ImGui.IsItemClicked(ctx) then S.gotoTab = "Fix" end
        end
      end

      -- col 7: start tempo
      ImGui.TableNextColumn(ctx)
      if isSong then
        local m = S.songs[e.key]
        centerY(ry1, ry2, ImGui.GetTextLineHeight(ctx))
        ImGui.Text(ctx, tempoText(m))
        if ImGui.IsItemHovered(ctx) then
          ImGui.SetTooltip(ctx, (m.changes > 0 and "Tempo map of this song:\n" or "No tempo or meter changes:\n")
            .. table.concat(m.tempoList, "\n"))
        end
      elseif e.kind == "overlap" then
        local prev, nxt = overlapNeighbours(disp, i)
        local warn = overlapWarning(prev, nxt)
        if warn then
          centerY(ry1, ry2, ImGui.GetTextLineHeight(ctx))
          ImGui.TextColored(ctx, ORANGE, "(!)")
          if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, warn) end
        end
      end


      -- inline editor under the selected pause / overlap
      if (not isSong) and S.selE == e and e.active then
        ImGui.TableNextRow(ctx)
        ImGui.TableNextColumn(ctx)
        ImGui.TableNextColumn(ctx)
        ImGui.TableNextColumn(ctx)
        ImGui.TableNextColumn(ctx)
        if e.kind == "pause" then pauseEditor(e, sim) else overlapEditor(e, disp, i) end
      end
      ImGui.PopID(ctx)
    end
    if nA == #disp then sectionRow("Not played", "0 · drag songs here or press Delete", true) end
    ImGui.EndTable(ctx)
  end

  if rowAction then
    if rowAction[1] == "toggle" then togglePlay(rowAction[2]) else removeEntries({ rowAction[2] }) end
  end
  if dropSrc then
    local src
    for _, e in ipairs(S.entries) do if e.uid == dropSrc then src = e end end
    if src then
      local block = dragBlock(src)
      if dropToSeparator then
        local anyActive = false
        for _, bb in ipairs(block) do if bb.active then anyActive = true end end
        if anyActive then removeEntries(block) else addToSet(block) end
      elseif dropTarget then
        moveBlock(block, dropTarget)
      end
    end
  end

  itemPanel(S.selE)
end

---------------------------------------------------------------------------
-- Tab: Blocks (planned show as a timeline)
---------------------------------------------------------------------------
local function tabBlocks()
  local sim = simulate()
  S.zoom = S.zoom or 3
  ImGui.SetNextItemWidth(ctx, 180)
  local cz, vz = ImGui.SliderDouble(ctx, "Zoom", S.zoom, 0.5, 40, "%.1f px/s", K("SliderFlags_Logarithmic") or 0)
  if cz then S.zoom = vz end
  ImGui.SameLine(ctx)
  ImGui.TextDisabled(ctx, string.format("Planned show · %s  ·  Cmd/Ctrl+wheel zooms, click a block to select it", fmtTime(sim.total)))

  local winFlags = ImGui.WindowFlags_HorizontalScrollbar
  if ImGui.BeginChild(ctx, "canvas", 0, 0, ImGui.ChildFlags_Border, winFlags) then
    local z = S.zoom
    local dl = ImGui.GetWindowDrawList(ctx)
    local ox, oy = ImGui.GetCursorScreenPos(ctx)
    local pad, rowH, top = 12, 54, 28
    ImGui.Dummy(ctx, sim.total * z + pad * 2 + 200, top + rowH * 2 + 20)

    -- ruler
    local step = 60
    if z * 30 > 80 then step = 30 end
    if z * 10 > 80 then step = 10 end
    if z * 120 < 80 then step = 300 end
    for s = 0, sim.total + step, step do
      local x = ox + pad + s * z
      ImGui.DrawList_AddLine(dl, x, oy + 18, x, oy + top + rowH * 2, 0xFFFFFF14, 1)
      ImGui.DrawList_AddText(dl, x + 3, oy + 2, 0x8E8E93FF, fmtTime(s))
    end

    local mx, my = ImGui.GetMousePos(ctx)
    local hovering = ImGui.IsWindowHovered(ctx)
    for _, b in ipairs(sim.blocks) do
      local x1 = ox + pad + b.start * z
      local x2 = x1 + math.max(2, b.len * z)
      if b.kind == "zone" then
        ImGui.DrawList_AddRectFilled(dl, x1, oy + top - 4, x2, oy + top + rowH * 2 - 6, 0xFF9F0A40, 4)
        ImGui.DrawList_AddRect(dl, x1, oy + top - 4, x2, oy + top + rowH * 2 - 6, 0xFF9F0AFF, 4, 0, 1.5)
        ImGui.DrawList_AddText(dl, x1 + 3, oy + top + rowH * 2 - 4, 0xFF9F0AFF, plural(b.bars, "bar") .. " overlap")
      else
        local y1 = oy + top + b.row * rowH
        local y2 = y1 + rowH - 8
        local fill, text = 0x3A3A3CFF, 0xEDEDEDFF
        if b.kind == "song" then fill = (rgba(b.color) & 0xFFFFFF00) | 0xC0 else fill = 0x48484A90 end
        ImGui.DrawList_AddRectFilled(dl, x1, y1, x2, y2, fill, 6)
        if S.selE == b.e then ImGui.DrawList_AddRect(dl, x1, y1, x2, y2, 0xFFFFFFFF, 6, 0, 2) end
        ImGui.DrawList_PushClipRect(dl, x1 + 4, y1, x2 - 4, y2, true)
        if b.kind == "song" then
          ImGui.DrawList_AddText(dl, x1 + 6, y1 + 6, text, b.name)
          ImGui.DrawList_AddText(dl, x1 + 6, y1 + 24, 0xFFFFFFB0, string.format("%s · %s", fmtTime(b.len), plural(b.bars, "bar")))
        else
          ImGui.DrawList_AddText(dl, x1 + 6, y1 + 6, text, b.name)
          ImGui.DrawList_AddText(dl, x1 + 6, y1 + 24, 0xFFFFFFB0, string.format("%.0f s · %s", b.len, plural(b.bars, "bar")))
        end
        ImGui.DrawList_PopClipRect(dl)
        if hovering and mx >= x1 and mx <= x2 and my >= y1 and my <= y2 then
          ImGui.SetTooltip(ctx, string.format("%s\nstarts %s · %s", b.name, fmtTime(b.start), fmtTime(b.len)))
          if ImGui.IsMouseClicked(ctx, 0) then clickEntry(b.e, false, false) end
        end
      end
    end

    if hovering then
      local wheel = ImGui.GetMouseWheel(ctx)
      local mods = ImGui.GetKeyMods(ctx)
      if wheel ~= 0 and (mods & MOD_CMD) ~= 0 then
        S.zoom = math.max(0.5, math.min(40, S.zoom * (1.15 ^ wheel)))
      end
    end
    ImGui.EndChild(ctx)
  end
end

---------------------------------------------------------------------------
-- Tab: Markers
---------------------------------------------------------------------------
local function markerKey(m) return (m.guid and m.guid ~= "") and m.guid or ((m.isrgn and "R" or "M") .. m.idx) end

local function tabMarker()
  ImGui.SetNextItemWidth(ctx, 150)
  local c1, v1 = ImGui.Combo(ctx, "##lane", MM.lane + 1, laneComboItems("All lanes"))
  if c1 then MM.lane = v1 - 1 end
  ImGui.SameLine(ctx)
  ImGui.SetNextItemWidth(ctx, 130)
  local c2, v2 = ImGui.Combo(ctx, "##typ", MM.typ, "All\0Markers only\0Regions only\0")
  if c2 then MM.typ = v2 end
  ImGui.SameLine(ctx)
  ImGui.SetNextItemWidth(ctx, -1)
  local c3, v3 = ImGui.InputTextWithHint(ctx, "##flt", "Search…", MM.filter)
  if c3 then MM.filter = v3 end

  if ImGui.Button(ctx, "+ Marker at cursor") then
    r.Undo_BeginBlock2(0)
    local idx = r.AddProjectMarker2(0, false, r.GetCursorPosition(), 0, "", -1, 0)
    if MM.lane >= 0 then local nm = findMarker(false, idx); if nm then laneSet(nm.guid, MM.lane) end end
    r.Undo_EndBlock2(0, "Insert marker", -1)
  end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "+ Region from time selection") then
    local s, en = r.GetSet_LoopTimeRange(false, false, 0, 0, false)
    if en > s then
      r.Undo_BeginBlock2(0)
      local idx = r.AddProjectMarker2(0, true, s, en, "", -1, 0)
      if MM.lane >= 0 then local nm = findMarker(true, idx); if nm then laneSet(nm.guid, MM.lane) end end
      r.Undo_EndBlock2(0, "Insert region", -1)
    else
      S.status = "No time selection."
    end
  end
  ImGui.SameLine(ctx)
  ImGui.TextDisabled(ctx, "Click = go to · double-click region = loop")

  local selM
  if ImGui.BeginTable(ctx, "markers", 7, TABLE_FLAGS, 0, -90) then
    ImGui.TableSetupScrollFreeze(ctx, 0, 1)
    ImGui.TableSetupColumn(ctx, "#", ImGui.TableColumnFlags_WidthFixed, 40)
    ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 14)
    ImGui.TableSetupColumn(ctx, "Name", ImGui.TableColumnFlags_WidthStretch, 3)
    ImGui.TableSetupColumn(ctx, "Position", ImGui.TableColumnFlags_WidthStretch, 1.2)
    ImGui.TableSetupColumn(ctx, "Length", ImGui.TableColumnFlags_WidthStretch, 1)
    ImGui.TableSetupColumn(ctx, "Lane", ImGui.TableColumnFlags_WidthStretch, 1.2)
    ImGui.TableSetupColumn(ctx, "Role", ImGui.TableColumnFlags_WidthFixed, 70)
    ImGui.TableHeadersRow(ctx)
    local flt = MM.filter:lower()
    for _, m in ipairs(S.all) do
      local show = (MM.lane < 0 or m.lane == MM.lane)
        and (MM.typ == 0 or (MM.typ == 1 and not m.isrgn) or (MM.typ == 2 and m.isrgn))
        and (flt == "" or m.name:lower():find(flt, 1, true))
      if show then
        local key = markerKey(m)
        if MM.sel == key then selM = m end
        ImGui.TableNextRow(ctx)
        ImGui.TableNextColumn(ctx)
        if ImGui.Selectable(ctx, (m.isrgn and "R" or "M") .. m.idx .. "##" .. key, MM.sel == key, SEL_FLAGS) then
          MM.sel, MM.editName, selM = key, m.name, m
          r.SetEditCurPos(m.pos, true, false)
          if m.isrgn and ImGui.IsMouseDoubleClicked(ctx, 0) then
            r.GetSet_LoopTimeRange(true, true, m.pos, m.rend, false)
          end
        end
        ImGui.TableNextColumn(ctx)
        ImGui.ColorButton(ctx, "##c" .. key, rgba(m.color), ImGui.ColorEditFlags_NoTooltip, 12, 12)
        ImGui.TableNextColumn(ctx); ImGui.Text(ctx, m.name)
        ImGui.TableNextColumn(ctx); ImGui.Text(ctx, r.format_timestr_pos(m.pos, "", 2))
        ImGui.TableNextColumn(ctx); ImGui.Text(ctx, m.isrgn and r.format_timestr_len(m.rend - m.pos, "", m.pos, 2) or "")
        ImGui.TableNextColumn(ctx); ImGui.Text(ctx, laneName(m.lane))
        ImGui.TableNextColumn(ctx)
        if m.isrgn then
          local ro = roleOf(m)
          if ro == "other" then ImGui.TextDisabled(ctx, "Other") else ImGui.Text(ctx, ROLE_LABEL[ro] or ro) end
        end
      end
    end
    ImGui.EndTable(ctx)
  end

  ImGui.BeginDisabled(ctx, selM == nil)
  ImGui.SetNextItemWidth(ctx, 220)
  local cn, vn = ImGui.InputText(ctx, "Name (Enter)", selM and MM.editName or "", ImGui.InputTextFlags_EnterReturnsTrue)
  if selM and ImGui.IsItemEdited(ctx) then MM.editName = vn end
  if cn and selM then
    MM.editName = vn
    r.Undo_BeginBlock2(0)
    setMarker(selM, selM.pos, selM.rend, vn, selM.color)
    r.Undo_EndBlock2(0, "Rename marker", -1)
  end
  if lanesActive() then
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 140)
    local cl, vl = ImGui.Combo(ctx, "Lane##ml", selM and math.max(0, selM.lane) or 0, laneComboItems(nil))
    if cl and selM then
      r.Undo_BeginBlock2(0)
      laneSet(selM.guid, vl)
      r.Undo_EndBlock2(0, "Change marker lane", -1)
      r.UpdateTimeline()
    end
  end
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, not (selM and selM.isrgn))
  ImGui.SetNextItemWidth(ctx, 100)
  local curRole = (selM and selM.isrgn) and (indexOf(ROLES, roleOf(selM)) or 5) - 1 or 4
  local cr, vr = ImGui.Combo(ctx, "Role##mr", curRole, "Song\0Pause\0Overlap\0Gig\0Other\0")
  if cr and selM then
    setRole(keyOf(selM), ROLES[vr + 1])
    save()
    sync()
    S.status = string.format("\"%s\" is now: %s (stored, auto-detect won't change it).", selM.name, ROLE_LABEL[ROLES[vr + 1]])
  end
  ImGui.EndDisabled(ctx)
  if ImGui.Button(ctx, "Color…") and selM then
    local ok, col = r.GR_SelectColor(r.GetMainHwnd())
    if ok ~= 0 then
      r.Undo_BeginBlock2(0)
      setMarker(selM, selM.pos, selM.rend, selM.name, col | 0x1000000)
      r.Undo_EndBlock2(0, "Marker color", -1)
    end
  end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Set as loop") and selM and selM.isrgn then
    r.GetSet_LoopTimeRange(true, true, selM.pos, selM.rend, false)
  end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Delete##mk") and selM then
    r.Undo_BeginBlock2(0)
    r.DeleteProjectMarker(0, selM.idx, selM.isrgn)
    r.Undo_EndBlock2(0, "Delete marker", -1)
    MM.sel = nil
  end
  ImGui.EndDisabled(ctx)
end

---------------------------------------------------------------------------
-- Tab: Settings (incl. lane editor)
---------------------------------------------------------------------------
local ROLE_KEYS = { "gigLane", "songLane", "transLane" }

local function roleCombo(label, key, noneLabel)
  ImGui.SetNextItemWidth(ctx, 220)
  local c, v = ImGui.Combo(ctx, label, S.cfg[key] + 1, laneComboItems(noneLabel))
  if c then
    local lane = v - 1
    for _, other in ipairs(ROLE_KEYS) do
      if other ~= key and lane >= 0 and S.cfg[other] == lane then
        S.status = "That lane already has another role."
        return
      end
    end
    local old = S.cfg[key]
    S.cfg[key] = lane
    local affected = 0
    for _, m in ipairs(S.all) do
      if m.isrgn and (m.lane == old or m.lane == lane) and S.roles[keyOf(m)] then affected = affected + 1 end
    end
    if affected > 0 and r.MB(string.format("%d regions in the old/new lane already have a stored role.\n\nRe-detect their roles with the new lane setting?", affected),
        SCRIPT, 4) == 6 then
      for _, m in ipairs(S.all) do
        if m.isrgn and (m.lane == old or m.lane == lane) then S.roles[keyOf(m)] = nil end
      end
    end
    S.rolesDirty = true
    sync()
    save()
  end
end

-- delete lane i: its markers are deleted, lanes above move down by one
local function deleteLane(i)
  local n = laneCount()
  local cnt = 0
  for _, m in ipairs(S.all) do if m.lane == i then cnt = cnt + 1 end end
  local msg = string.format("Delete lane \"%s\"?", laneName(i))
  if cnt > 0 then msg = msg .. string.format("\n\nIt contains %d markers/regions – they will be deleted too.", cnt) end
  if r.MB(msg, SCRIPT, 1) ~= 1 then return end

  pushProject()
  r.Undo_BeginBlock2(0)
  r.PreventUIRefresh(1)
  for _, m in ipairs(S.all) do
    if m.lane == i then r.DeleteProjectMarker(0, m.idx, m.isrgn) end
  end
  for _, m in ipairs(scanMarkers()) do
    if m.lane > i then laneSet(m.guid, m.lane - 1) end
  end
  for j = i + 1, n - 1 do
    setLaneName(j - 1, laneName(j))
    for _, key in ipairs({ "RULER_LANE_HIDDEN", "RULER_LANE_LOCKED", "RULER_LANE_COLOR", "RULER_LANE_TIMEBASE" }) do
      pcall(function() setLaneVal(key, j - 1, laneVal(key, j)) end)
    end
  end
  local ok = pcall(function() r.GetSetProjectInfo(0, "RULER_LANE_COUNT", n - 1, true) end)
  r.PreventUIRefresh(-1)
  r.Undo_EndBlock2(0, "Delete ruler lane", -1)
  if not ok or laneCount() ~= n - 1 then
    r.Undo_DoUndo2(0)
    table.remove(S.history)
    S.status = "REAPER did not allow deleting the lane from a script – nothing changed. Use the Ruler Lane Manager."
    return
  end
  for _, key in ipairs(ROLE_KEYS) do
    if S.cfg[key] == i then S.cfg[key] = -1 elseif S.cfg[key] > i then S.cfg[key] = S.cfg[key] - 1 end
  end
  save()
  sync()
  r.UpdateTimeline()
  S.status = "Lane deleted."
end

local function tabSettings()
  local n = laneCount()
  if not lanesActive() then
    ImGui.TextWrapped(ctx, "No ruler lanes found. Songs are then detected from all regions (or the prefix).")
  else
    ImGui.SeparatorText(ctx, "Lane roles")
    roleCombo("1  Gig lane", "gigLane", "(none)")
    roleCombo("2  Song lane", "songLane", "– choose –")
    roleCombo("3  Transition lane (pauses & overlaps)", "transLane", "(none – use song lane)")
    if S.cfg.transLane < 0 then
      ImGui.SameLine(ctx)
      if ImGui.SmallButton(ctx, "create") then
        r.Undo_BeginBlock2(0)
        local idx = addLane("Transitions")
        r.Undo_EndBlock2(0, "Create transition lane", -1)
        if idx then S.cfg.transLane = idx; save(); sync()
        else S.status = "REAPER did not allow creating a lane from a script – use the Ruler Lane Manager." end
      end
    end
    ImGui.TextDisabled(ctx, "All other lanes (e.g. light colours) are never songs, but move with the song they start in.")
    ImGui.TextDisabled(ctx, "Lanes are only used to detect roles of NEW regions. Stored roles never change by themselves;\nchange a single region's role in the Markers tab.")
  end
  ImGui.SetNextItemWidth(ctx, 80)
  local c3, v3 = ImGui.InputInt(ctx, "Bars between gig end and Not played", S.cfg.parkGap, 0, 0)
  if c3 then S.cfg.parkGap = math.max(0, v3); save() end
  local ct, vt = ImGui.Checkbox(ctx, "Audio tails: next song waits until the last item of a song has ended", S.cfg.tailMode)
  if ct then S.cfg.tailMode = vt; save() end
  if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, "Off: the song region end decides (tails may ring into the next song).\nOn: the end of the song's longest item decides.") end
  ImGui.SetNextItemWidth(ctx, 160)
  local c4, v4 = ImGui.InputText(ctx, "Song name prefix (empty = any)", S.cfg.prefix)
  if c4 then S.cfg.prefix = v4; save(); sync() end

  if lanesActive() then
    ImGui.SeparatorText(ctx, "Lane editor")
    if ImGui.BeginTable(ctx, "lanes", 4, ImGui.TableFlags_Borders | ImGui.TableFlags_RowBg) then
      ImGui.TableSetupColumn(ctx, "Name (Enter to rename)", ImGui.TableColumnFlags_WidthStretch, 3)
      ImGui.TableSetupColumn(ctx, "Visible", ImGui.TableColumnFlags_WidthFixed, 50)
      ImGui.TableSetupColumn(ctx, "Role", ImGui.TableColumnFlags_WidthFixed, 80)
      ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 60)
      ImGui.TableHeadersRow(ctx)
      local delete
      for i = 0, n - 1 do
        ImGui.PushID(ctx, "lane" .. i)
        ImGui.TableNextRow(ctx)
        ImGui.TableNextColumn(ctx)
        if S.laneEdit[i] == nil then S.laneEdit[i] = laneName(i) end
        ImGui.SetNextItemWidth(ctx, -1)
        local cr, vr = ImGui.InputText(ctx, "##name", S.laneEdit[i], ImGui.InputTextFlags_EnterReturnsTrue)
        if ImGui.IsItemEdited(ctx) then S.laneEdit[i] = vr end
        if cr then
          r.Undo_BeginBlock2(0)
          setLaneName(i, vr)
          r.Undo_EndBlock2(0, "Rename ruler lane", -1)
          r.UpdateTimeline()
        end
        if not ImGui.IsItemActive(ctx) and not cr then S.laneEdit[i] = laneName(i) end
        ImGui.TableNextColumn(ctx)
        local cv, vis = ImGui.Checkbox(ctx, "##vis", not laneHidden(i))
        if cv then setLaneVal("RULER_LANE_HIDDEN", i, vis and 0 or 1); r.UpdateTimeline() end
        ImGui.TableNextColumn(ctx)
        local role = (i == S.cfg.gigLane and "Gig") or (i == S.cfg.songLane and "Songs")
          or (i == S.cfg.transLane and "Transitions") or ""
        ImGui.TextDisabled(ctx, role)
        ImGui.TableNextColumn(ctx)
        if ImGui.SmallButton(ctx, "Delete") then delete = i end
        ImGui.PopID(ctx)
      end
      ImGui.EndTable(ctx)
      if delete then deleteLane(delete); S.laneEdit = {} end
    end
    ImGui.SetNextItemWidth(ctx, 180)
    local cn, vn = ImGui.InputTextWithHint(ctx, "##newlane", "New lane name", S.newLaneName)
    if cn then S.newLaneName = vn end
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Add lane") and S.newLaneName ~= "" then
      r.Undo_BeginBlock2(0)
      local idx = addLane(S.newLaneName)
      r.Undo_EndBlock2(0, "Add ruler lane", -1)
      if idx then S.newLaneName = ""; S.laneEdit = {}
      else S.status = "REAPER did not allow creating a lane from a script – use the Ruler Lane Manager." end
    end

    if ImGui.CollapsingHeader(ctx, "Danger zone") then
      if ImGui.SmallButton(ctx, "Forget all stored region roles and detect again") then
        if r.MB("Forget all stored roles (Song/Pause/Overlap/Gig) and detect them again from lanes and names?\n\nManual role changes will be lost.", SCRIPT, 1) == 1 then
          S.roles = {}
          S.rolesDirty = true
          sync()
          save()
        end
      end
      ImGui.TextDisabled(ctx, "Deletes all markers/regions in a lane, the lane itself stays (asks first, undo works).")
      for i = 0, n - 1 do
        ImGui.PushID(ctx, "clr" .. i)
        if ImGui.SmallButton(ctx, "Clear \"" .. laneName(i) .. "\"") then
          local cnt = 0
          for _, m in ipairs(S.all) do if m.lane == i then cnt = cnt + 1 end end
          if cnt > 0 and r.MB(string.format("Really delete all %d markers/regions in \"%s\"?", cnt, laneName(i)), SCRIPT, 1) == 1 then
            pushProject()
            r.Undo_BeginBlock2(0)
            for _, m in ipairs(S.all) do if m.lane == i then r.DeleteProjectMarker(0, m.idx, m.isrgn) end end
            r.Undo_EndBlock2(0, "Clear ruler lane", -1)
          end
        end
        ImGui.PopID(ctx)
      end
    end
  end
end

---------------------------------------------------------------------------
-- Main loop
---------------------------------------------------------------------------
local function frame()
  if ImGui.BeginTabBar(ctx, "tabs") then
    local function tab(name, fn)
      local fl = (S.gotoTab == name) and ImGui.TabItemFlags_SetSelected or 0
      if ImGui.BeginTabItem(ctx, name, nil, fl) then fn(); ImGui.EndTabItem(ctx) end
    end
    tab("Setlist", tabSetlist)
    tab("Blocks", tabBlocks)
    tab("Fix", tabFix)
    tab("Markers", tabMarker)
    tab("Settings", tabSettings)
    S.gotoTab = nil
    ImGui.EndTabBar(ctx)
  end
  local now = r.time_precise()
  if S.status ~= S.shownStatus then S.shownStatus, S.statusT = S.status, now end
  if S.status ~= "" and now - (S.statusT or 0) < 8 then
    ImGui.TextColored(ctx, 0x8E8E93FF, S.status)
  else
    ImGui.Text(ctx, " ")
  end
end

local function loop()
  local proj = r.EnumProjects(-1)
  if proj ~= S.proj then
    S.proj = proj
    S.lastState = nil
    load()
    loadPresets()
  end
  local sc = r.GetProjectStateChangeCount(0)
  if sc ~= S.lastState then
    S.lastState = sc
    sync()
  end

  ImGui.SetNextWindowSize(ctx, 640, 780, ImGui.Cond_FirstUseEver)
  ImGui.PushFont(ctx, FONT)
  local nv, nc = pushTheme()
  local visible, open = ImGui.Begin(ctx, SCRIPT .. "  ·  v" .. VERSION .. "###SetlistManager", true)
  if visible then
    frame()
    ImGui.End(ctx)
  end
  ImGui.PopStyleColor(ctx, nc)
  ImGui.PopStyleVar(ctx, nv)
  ImGui.PopFont(ctx)
  if open then r.defer(loop) end
end

r.defer(loop)
