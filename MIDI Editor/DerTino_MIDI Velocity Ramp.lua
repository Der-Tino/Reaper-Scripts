-- @description MIDI Velocity Ramp
-- @version 3.1
-- @author Der-Tino
-- @license GPL-3.0-or-later
-- @link https://github.com/Der-Tino/Reaper-Scripts
-- @donation
--   https://github.com/sponsors/Der-Tino
--   https://ko-fi.com/dertino
-- @provides [main=midi_editor] .
-- @changelog
--   First release in the ReaPack repository.
-- @about
--   # MIDI Velocity Ramp
--
--   Builds quantized velocity ramps (fades) as stepped MIDI notes, with a GUI.
--   Made for light shows with MIDI-ArtNet-Bridge (velocity = brightness / DMX level),
--   also useful for drum rolls and other repeated-note crescendos.
--
--   **Usage:** select note(s) in the MIDI editor, set start/end velocity, length,
--   curve and step grid in the window, click **APPLY**. Each selected note is
--   replaced by grid-aligned step notes whose velocity runs from start to end.
--
--   - Length from the selected notes, the time selection, beats or seconds
--   - Curves: linear, slow start, fast start, S-curve (with slope)
--   - Midpoint sampling: the ideal curve crosses each step at its centre
--   - XY preview with beat and seconds scale, invert button
--
--   Requires the **ReaImGui** extension (available in ReaPack).

local SCRIPT = "MIDI Velocity Ramp"
local EXT    = "DerTino_MIDIVelocityRamp"

-------------------------------------------------------------------------------
-- ReaImGui check
-------------------------------------------------------------------------------
if not reaper.ImGui_GetBuiltinPath then
  local txt = "MIDI Velocity Ramp needs the ReaImGui extension.\n\n" ..
              "1. Install ReaPack (https://reapack.com) if you don't have it yet.\n" ..
              "2. Extensions > ReaPack > Browse packages > search \"ReaImGui\" > Install.\n" ..
              "3. Restart REAPER."
  if reaper.ReaPack_BrowsePackages then
    if reaper.ShowMessageBox(txt .. "\n\nOpen the ReaPack package browser now?", SCRIPT, 4) == 6 then
      reaper.ReaPack_BrowsePackages("ReaImGui")
    end
  else
    reaper.ShowMessageBox(txt, SCRIPT, 0)
  end
  return
end

package.path = reaper.ImGui_GetBuiltinPath() .. "/?.lua"
local ImGui = require "imgui" "0.9"

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------
local LEN_BEATS, LEN_SEC, LEN_NOTE, LEN_SEL = 0, 1, 2, 3
local SH_LIN, SH_EXP, SH_LOG, SH_S = 0, 1, 2, 3
local SHAPE_ITEMS = "Linear\0Slow start (exp)\0Fast start (log)\0S-curve\0"

local GRIDS = {
  { "Editor grid", nil },
  { "1/8",   0.5 },     { "1/16",  0.25 },  { "1/32",  0.125 }, { "1/64", 0.0625 },
  { "1/8T",  1 / 3 },   { "1/16T", 1 / 6 }, { "1/32T", 1 / 12 },
}
local GRID_ITEMS = ""
for _, g in ipairs(GRIDS) do GRID_ITEMS = GRID_ITEMS .. g[1] .. "\0" end

local S = {
  useNoteVel = true, startV = 0, endV = 0,
  lenMode = LEN_NOTE, len = 4.0,
  shape = SH_LIN, slope = 40, grid = 3, merge = false, individual = true, allowZero = false,
}

local function loadState()
  local str = reaper.GetExtState(EXT, "gui5")
  for k, v in str:gmatch("(%w+)=([^;]*)") do
    if S[k] ~= nil then
      if type(S[k]) == "boolean" then S[k] = (v == "true")
      else S[k] = tonumber(v) or S[k] end
    end
  end
  for _, k in ipairs({ "startV", "endV", "lenMode", "shape", "slope", "grid" }) do
    S[k] = math.floor(S[k])
  end
  if S.grid < 0 or S.grid >= #GRIDS then S.grid = 0 end
end

local function saveState()
  local t = {}
  for k, v in pairs(S) do t[#t + 1] = k .. "=" .. tostring(v) end
  reaper.SetExtState(EXT, "gui5", table.concat(t, ";"), true)
end

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------
local function round(x) return math.floor(x + 0.5) end
local function clamp(x, a, b) if x < a then return a elseif x > b then return b end return x end

local function getTake()
  local ed = reaper.MIDIEditor_GetActive()
  local take = ed and reaper.MIDIEditor_GetTake(ed)
  if take and reaper.ValidatePtr(take, "MediaItem_Take*") then return take end
end

local function stepQN(take)
  local g = GRIDS[S.grid + 1][2]
  if g then return g end
  if take then
    local q = reaper.MIDI_GetGrid(take)
    if q and q > 0 then return q end
  end
  return 0.25
end

local function curve(t)
  local p = 1 + 4 * S.slope / 100            -- 1 (linear) .. 5 (strong)
  if S.shape == SH_EXP then return t ^ p
  elseif S.shape == SH_LOG then return 1 - (1 - t) ^ p
  elseif S.shape == SH_S then
    local a, b = t ^ p, (1 - t) ^ p
    return a / (a + b)
  end
  return t
end

local function stepValues(startV, endV, steps)
  local vals = {}
  for i = 0, steps - 1 do
    -- midpoint sampling: each step takes the curve value at its centre, so the
    -- error is spread evenly (fade up and fade down are exact mirrors).
    -- First and last step are pinned to the exact start / end value.
    local t
    if steps == 1 or i == steps - 1 then t = 1
    elseif i == 0 then t = 0
    else t = (i + 0.5) / steps end
    -- by default never 0 inside the fade: velocity 1 keeps every step visible as a note.
    -- With "Allow 0" steps that round to 0 are left empty (no note).
    vals[#vals + 1] = clamp(round(startV + (endV - startV) * curve(t)), S.allowZero and 0 or 1, 127)
  end
  return vals
end

-- Snap to the step grid, relative to the start of the measure (odd meters safe)
local function snapQN(qn, step)
  local _, measStart = reaper.TimeMap_QNToMeasures(0, qn)
  return measStart + round((qn - measStart) / step) * step
end

local function fadeEndQN(fs, noteEndQN)
  if S.lenMode == LEN_BEATS then return fs + S.len
  elseif S.lenMode == LEN_SEC then
    return reaper.TimeMap2_timeToQN(0, reaper.TimeMap2_QNToTime(0, fs) + S.len)
  end
  return noteEndQN
end

-- span of the selected notes on the first selected pitch (for the preview)
local function firstSelectedNote(take)
  if not take then return end
  local idx = reaper.MIDI_EnumSelNotes(take, -1)
  if idx < 0 then return end
  local _, _, _, s, e, ch, p, v = reaper.MIDI_GetNote(take, idx)
  if S.individual and S.lenMode ~= LEN_SEL then return s, e, v end
  local i = reaper.MIDI_EnumSelNotes(take, idx)
  while i >= 0 do
    local _, _, _, s2, e2, ch2, p2 = reaper.MIDI_GetNote(take, i)
    if ch2 == ch and p2 == p then
      if s2 < s then s = s2 end
      if e2 > e then e = e2 end
    end
    i = reaper.MIDI_EnumSelNotes(take, i)
  end
  return s, e, v
end

-------------------------------------------------------------------------------
-- Apply fade to selected notes
-------------------------------------------------------------------------------
local function applyFade()
  local take = getTake()
  if not take then return false, "No active MIDI editor – open the MIDI item first." end

  local _, noteCount = reaper.MIDI_CountEvts(take)
  local notes, selected = {}, {}
  for i = 0, noteCount - 1 do
    local _, sel, muted, s, e, ch, p, v = reaper.MIDI_GetNote(take, i)
    local n = { idx = i, sel = sel, muted = muted, s = s, e = e, ch = ch, p = p, v = v }
    notes[#notes + 1] = n
    if sel then selected[#selected + 1] = n end
  end
  if #selected == 0 then return false, "No notes selected." end

  local step = stepQN(take)
  local ppq2qn = function(ppq) return reaper.MIDI_GetProjQNFromPPQPos(take, ppq) end
  local qn2ppq = function(qn) return round(reaper.MIDI_GetPPQPosFromProjQN(take, qn)) end
  local fixedStart = (not S.useNoteVel) and S.startV or nil

  -- fade ranges: one per pitch/channel. Several selected notes on the same
  -- pitch are joined into one fade from the first note start to the last note end.
  local ts, te
  if S.lenMode == LEN_SEL then
    ts, te = reaper.GetSet_LoopTimeRange(false, false, 0, 0, false)
    if te <= ts then return false, "No time selection set." end
  end
  local groups, byKey = {}, {}
  for _, n in ipairs(selected) do
    local key = n.ch .. ":" .. n.p
    if S.individual and S.lenMode ~= LEN_SEL then key = "n" .. n.idx end
    local g = byKey[key]
    if not g then
      g = { ch = n.ch, p = n.p, s = n.s, e = n.e, v = n.v, members = {} }
      byKey[key] = g
      groups[#groups + 1] = g
    end
    if n.s < g.s then g.s, g.v = n.s, n.v end
    if n.e > g.e then g.e = n.e end
    g.members[n.idx] = true
  end
  for _, g in ipairs(groups) do
    if S.lenMode == LEN_SEL then
      g.fs = snapQN(reaper.TimeMap2_timeToQN(0, ts), step)
      g.fe = reaper.TimeMap2_timeToQN(0, te)
    else
      g.fs = snapQN(ppq2qn(g.s), step)
      g.fe = fadeEndQN(g.fs, ppq2qn(g.e))
    end
    g.startV = fixedStart or g.v
  end

  local toDelete, newNotes, totalSteps = {}, {}, 0
  for _, g in ipairs(groups) do
    local steps = math.max(1, round((g.fe - g.fs) / step))
    g.fe = g.fs + steps * step
    totalSteps = totalSteps + steps
    local fsP, feP = qn2ppq(g.fs), qn2ppq(g.fe)

    -- existing notes of this pitch/channel overlapping the fade range
    for _, n in ipairs(notes) do
      if n.ch == g.ch and n.p == g.p and n.s < feP and n.e > fsP and not toDelete[n.idx] then
        toDelete[n.idx] = true
        if n.s < fsP then
          newNotes[#newNotes + 1] = { s = n.s, e = fsP, ch = n.ch, p = n.p, v = n.v, muted = n.muted, sel = false }
        end
        if n.e > feP then
          local v = g.members[n.idx] and S.endV or n.v
          if v > 0 then
            newNotes[#newNotes + 1] = { s = feP, e = n.e, ch = n.ch, p = n.p, v = v, muted = n.muted, sel = false }
          end
        end
      end
    end

    -- step notes: one note per grid step (optionally merge equal neighbours)
    local vals, cur = stepValues(g.startV, S.endV, steps), nil
    for i, v in ipairs(vals) do
      local s, e = qn2ppq(g.fs + (i - 1) * step), qn2ppq(g.fs + i * step)
      if S.merge and cur and cur.v == v then
        cur.e = e
      else
        if cur and cur.v > 0 then newNotes[#newNotes + 1] = cur end
        cur = { s = s, e = e, ch = g.ch, p = g.p, v = v, muted = false, sel = true }
      end
    end
    if cur and cur.v > 0 then newNotes[#newNotes + 1] = cur end
  end

  reaper.Undo_BeginBlock()
  local del = {}
  for idx in pairs(toDelete) do del[#del + 1] = idx end
  table.sort(del, function(a, b) return a > b end)
  for _, idx in ipairs(del) do reaper.MIDI_DeleteNote(take, idx) end
  reaper.MIDI_SelectAll(take, false)
  for _, n in ipairs(newNotes) do
    reaper.MIDI_InsertNote(take, n.sel, n.muted, n.s, n.e, n.ch, n.p, n.v, true)
  end
  reaper.MIDI_Sort(take)
  local item = reaper.GetMediaItemTake_Item(take)
  reaper.MarkTrackItemsDirty(reaper.GetMediaItemTake_Track(take), item)
  reaper.UpdateItemInProject(item)
  reaper.Undo_EndBlock(SCRIPT, -1)

  saveState()
  return true, string.format("Done: %d ramp(s), %d steps.", #groups, totalSteps)
end

-------------------------------------------------------------------------------
-- Preview data (based on first selected note / time selection / edit cursor)
-------------------------------------------------------------------------------
local function previewPlan()
  local take = getTake()
  local step = stepQN(take)
  local ns, ne, nv = firstSelectedNote(take)

  local startQN
  if ns then startQN = reaper.MIDI_GetProjQNFromPPQPos(take, ns)
  else startQN = reaper.TimeMap2_timeToQN(0, reaper.GetCursorPosition()) end

  local lenQN
  if S.lenMode == LEN_BEATS then lenQN = S.len
  elseif S.lenMode == LEN_SEC then
    lenQN = reaper.TimeMap2_timeToQN(0, reaper.TimeMap2_QNToTime(0, startQN) + S.len) - startQN
  elseif S.lenMode == LEN_NOTE then
    if ns then lenQN = reaper.MIDI_GetProjQNFromPPQPos(take, ne) - startQN end
  else
    local ts, te = reaper.GetSet_LoopTimeRange(false, false, 0, 0, false)
    if te > ts then
      startQN = reaper.TimeMap2_timeToQN(0, ts)
      lenQN = reaper.TimeMap2_timeToQN(0, te) - startQN
    end
  end

  local example = (lenQN == nil)              -- nothing to measure: show a 4-beat example
  if example then lenQN = 4 end
  local startV = S.useNoteVel and (nv or 127) or S.startV
  local steps = math.max(1, round(lenQN / step))
  local secs = reaper.TimeMap2_QNToTime(0, startQN + steps * step) - reaper.TimeMap2_QNToTime(0, startQN)
  return {
    vals = stepValues(startV, S.endV, steps), steps = steps, step = step,
    startQN = startQN, startV = startV, endV = S.endV,
    beats = steps * step, secs = secs, example = example,
  }
end

-------------------------------------------------------------------------------
-- GUI
-------------------------------------------------------------------------------
local ctx = ImGui.CreateContext(SCRIPT)
local status, statusOk = "Select notes in the MIDI editor, then click APPLY.", true

local COL_BG, COL_GRID, COL_AXIS, COL_TXT = 0x1E1E1EFF, 0xFFFFFF1C, 0xFFFFFF70, 0xBBBBBBFF
local COL_BAR, COL_CURVE = 0x4FC3F790, 0xFFB74DFF

-- XY chart: x = time (beats + seconds from fade start), y = value 0..127
local function drawPreview(plan)
  local dl = ImGui.GetWindowDrawList(ctx)
  local x0, y0 = ImGui.GetCursorScreenPos(ctx)
  local W = ImGui.GetContentRegionAvail(ctx)
  local H = 190
  local _, th = ImGui.CalcTextSize(ctx, "0")
  local ml, mr, mt, mb = 40, 14, 8, th * 2 + 10
  local px1, py1, px2, py2 = x0 + ml, y0 + mt, x0 + W - mr, y0 + H - mb
  local pw, ph = px2 - px1, py2 - py1

  ImGui.DrawList_AddRectFilled(dl, x0, y0, x0 + W, y0 + H, COL_BG, 4)

  local function X(q) return px1 + q / plan.beats * pw end   -- q = beats from fade start
  local function Y(v) return py2 - v / 127 * ph end

  -- y axis: grid + scale
  for _, v in ipairs({ 0, 32, 64, 96, 127 }) do
    local y = Y(v)
    ImGui.DrawList_AddLine(dl, px1, y, px2, y, COL_GRID)
    local txt = tostring(v)
    local tw = ImGui.CalcTextSize(ctx, txt)
    ImGui.DrawList_AddText(dl, px1 - tw - 6, y - th / 2, COL_TXT, txt)
  end

  -- x axis: ticks in beats, seconds below (tempo map aware)
  local tick = 64
  for _, c in ipairs({ 0.25, 0.5, 1, 2, 4, 8, 16, 32, 64 }) do
    if plan.beats / c <= 8 then tick = c break end
  end
  local t0 = reaper.TimeMap2_QNToTime(0, plan.startQN)
  local function label(txt, x, y)
    local tw = ImGui.CalcTextSize(ctx, txt)
    local lx = clamp(x - tw / 2, x0 + 2, x0 + W - tw - 2)
    ImGui.DrawList_AddText(dl, lx, y, COL_TXT, txt)
  end
  local q = 0
  while q <= plan.beats + 1e-6 do
    local x = X(q)
    ImGui.DrawList_AddLine(dl, x, py1, x, py2 + 3, COL_GRID)
    label(string.format("%g", q), x, py2 + 4)
    label(string.format("%.2f", reaper.TimeMap2_QNToTime(0, plan.startQN + q) - t0), x, py2 + 6 + th)
    q = q + tick
  end
  ImGui.DrawList_AddText(dl, x0 + 4, py2 + 4, COL_TXT, "beat")
  ImGui.DrawList_AddText(dl, x0 + 4, py2 + 6 + th, COL_TXT, "sec")

  -- steps as they will be written
  local n = #plan.vals
  local gap = (pw / n > 4) and 1 or 0
  for i, v in ipairs(plan.vals) do
    local xa, xb = X((i - 1) * plan.step), X(i * plan.step) - gap
    ImGui.DrawList_AddRectFilled(dl, xa, Y(v), math.max(xa + 1, xb), py2, COL_BAR)
  end

  -- ideal curve over the full fade length (crosses the steps at their centres)
  local px, py
  for k = 0, 160 do
    local t = k / 160
    local v = plan.startV + (plan.endV - plan.startV) * curve(t)
    local cx, cy = X(t * plan.beats), Y(v)
    if px then ImGui.DrawList_AddLine(dl, px, py, cx, cy, COL_CURVE, 2) end
    px, py = cx, cy
  end

  -- axes
  ImGui.DrawList_AddLine(dl, px1, py1, px1, py2, COL_AXIS)
  ImGui.DrawList_AddLine(dl, px1, py2, px2, py2, COL_AXIS)

  ImGui.Dummy(ctx, W, H)
end

local function frame()
  local rv

  -- Values
  ImGui.SeparatorText(ctx, "Velocity (= brightness / DMX level)")
  rv, S.useNoteVel = ImGui.Checkbox(ctx, "Start = velocity of the selected note", S.useNoteVel)
  ImGui.BeginDisabled(ctx, S.useNoteVel)
  rv, S.startV = ImGui.SliderInt(ctx, "Start", S.startV, 0, 127)
  ImGui.EndDisabled(ctx)
  rv, S.endV = ImGui.SliderInt(ctx, "End", S.endV, 0, 127)
  if ImGui.Button(ctx, "Invert ramp (up <-> down)") then
    -- swap start/end and mirror the curve in time (slow start <-> fast start)
    local startNow = previewPlan().startV
    S.useNoteVel = false
    S.startV, S.endV = S.endV, startNow
    if S.shape == SH_EXP then S.shape = SH_LOG
    elseif S.shape == SH_LOG then S.shape = SH_EXP end
  end

  -- Length
  ImGui.SeparatorText(ctx, "Length")
  rv, S.lenMode = ImGui.RadioButtonEx(ctx, "Selected notes", S.lenMode, LEN_NOTE); ImGui.SameLine(ctx)
  rv, S.lenMode = ImGui.RadioButtonEx(ctx, "Time selection", S.lenMode, LEN_SEL); ImGui.SameLine(ctx)
  rv, S.lenMode = ImGui.RadioButtonEx(ctx, "Beats", S.lenMode, LEN_BEATS); ImGui.SameLine(ctx)
  rv, S.lenMode = ImGui.RadioButtonEx(ctx, "Seconds", S.lenMode, LEN_SEC)
  if S.lenMode == LEN_BEATS or S.lenMode == LEN_SEC then
    local unit = (S.lenMode == LEN_BEATS) and "beats" or "s"
    rv, S.len = ImGui.InputDouble(ctx, unit, S.len, (S.lenMode == LEN_BEATS) and 1 or 0.5, 4, "%.2f")
    if S.len < 0.01 then S.len = 0.01 end
  end
  ImGui.BeginDisabled(ctx, S.lenMode == LEN_SEL)
  rv, S.individual = ImGui.Checkbox(ctx, "Edit notes individually (don't join notes on the same key)", S.individual)
  ImGui.EndDisabled(ctx)

  -- Curve
  ImGui.SeparatorText(ctx, "Curve")
  rv, S.shape = ImGui.Combo(ctx, "Shape", S.shape, SHAPE_ITEMS)
  ImGui.BeginDisabled(ctx, S.shape == SH_LIN)
  rv, S.slope = ImGui.SliderInt(ctx, "Slope", S.slope, 0, 100)
  ImGui.EndDisabled(ctx)
  rv, S.grid = ImGui.Combo(ctx, "Step grid", S.grid, GRID_ITEMS)
  rv, S.merge = ImGui.Checkbox(ctx, "Merge equal steps (fewer notes)", S.merge)
  rv, S.allowZero = ImGui.Checkbox(ctx, "Allow 0 (steps at 0 stay empty instead of velocity 1)", S.allowZero)

  -- Preview
  ImGui.SeparatorText(ctx, "Preview")
  local plan = previewPlan()
  drawPreview(plan)
  ImGui.TextColored(ctx, COL_CURVE, "Curve"); ImGui.SameLine(ctx)
  ImGui.TextColored(ctx, 0x4FC3F7FF, "Steps"); ImGui.SameLine(ctx)
  ImGui.Text(ctx, string.format("  %d steps  |  %.2f beats  |  %.2f s", plan.steps, plan.beats, plan.secs))
  if plan.example then
    if S.lenMode == LEN_SEL then ImGui.TextDisabled(ctx, "No time selection set - showing a 4-beat example.")
    else ImGui.TextDisabled(ctx, "No notes selected - showing a 4-beat example.") end
  end

  -- Apply
  ImGui.Spacing(ctx)
  ImGui.Separator(ctx)
  ImGui.Spacing(ctx)
  if ImGui.Button(ctx, "APPLY to selected notes", -1, 40) then
    statusOk, status = applyFade()
  end
  if statusOk then ImGui.TextColored(ctx, 0x8BC34AFF, status)
  else ImGui.TextColored(ctx, 0xFF7043FF, status) end
end

local function loop()
  ImGui.SetNextWindowSize(ctx, 500, 680, ImGui.Cond_FirstUseEver)
  local visible, open = ImGui.Begin(ctx, SCRIPT, true)
  if visible then
    frame()
    ImGui.End(ctx)
  end
  if open then
    reaper.defer(loop)
  else
    saveState()
  end
end

loadState()
reaper.atexit(saveState)
reaper.defer(loop)
