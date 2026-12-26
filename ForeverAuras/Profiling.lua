-- Modified for ForeverAuras, 2026-09-18.
-- Modifications Copyright (C) 2026 ForeverAuras. Licensed under the GNU GPL v2 (see LICENSE).
if not WeakAuras.IsLibsOK() then
  return
end
---@type string
local AddonName = ...
---@class Private
local Private = select(2, ...)

---@class WeakAuras
local WeakAuras = WeakAuras
local L = WeakAuras.L
local prettyPrint = WeakAuras.prettyPrint
local LGF = LibStub("LibGetFrame-1.0")
-- LibCustomGlow's per-frame glow handlers are timed under "glow ..." while
-- profiling runs (see Timed in the library).
local LCG = LibStub("LibCustomGlow-1.0-foreverauras", true)
if LCG then
  LCG.StartProfiling = function(name) Private.StartProfileSystem(name) end
  LCG.StopProfiling = function(name) Private.StopProfileSystem(name) end
end

local profileData = {}
profileData.systems = {}
profileData.auras = {}

local currentProfileState, ProfilingTimer
function Private.ExitTraceProfilerBusy()
  return currentProfileState ~= nil
end

local table_to_string
table_to_string = function(tbl, depth)
  if depth and depth >= 3 then
    return "{ ... }"
  end
  local str
  for k, v in pairs(tbl) do
    if type(v) ~= "userdata" then
      if type(v) == "table" then
        v = table_to_string(v, (depth and depth + 1 or 1))
      elseif type(v) == "function" then
        v = "function"
      elseif type(v) == "string" then
        v = '"' .. v .. '"'
      end

      if type(k) == "string" then
        k = '"' .. k .. '"'
      end

      str = (str and str .. "|cff999999,|r " or "|cff999999{|r ") .. "|cffffff99[" .. tostring(k) .. "]|r |cff999999=|r |cffffffff" .. tostring(v) .. "|r"
    end
  end
  return (str or "{ ") .. " }"
end

WeakAurasProfilingReportMixin = {}
function WeakAurasProfilingReportMixin:OnShow()
  if self.initialised then
    return
  end
  self.initialised = true

  ButtonFrameTemplate_HidePortrait(self)
  self:SetTitle(L["ForeverAuras Profiling Report"])
  self:SetSize(500, 300)
end

function WeakAurasProfilingReportMixin:ClearText()
  self.ScrollBox.messageFrame:SetText("")
end

function WeakAurasProfilingReportMixin:AddText(v)
  if not v then
    return
  end
  --- @type string?
  local m = self.ScrollBox.messageFrame:GetText()
  if m ~= "" then
    m = m .. "|n"
  end
  if type(v) == "table" then
    v = table_to_string(v)
  end
  self.ScrollBox.messageFrame.originalText = m .. v
  self.ScrollBox.messageFrame:SetText(self.ScrollBox.messageFrame.originalText)
end

local hitchActive = false
local function StartProfiling(map, id)
  if not map[id] then
    map[id] = {}
    map[id].count = 1
    map[id].start = debugprofilestop()
    map[id].elapsed = 0
    map[id].spike = 0
    map[id].calls = 1   -- ForeverAuras (dev.99): how often it ran (the focus report)
    -- ForeverAuras 1.2.4 (Dan's collector hitches): Lua allocation is attributed too (entry.alloc, the
    -- profile's allocation list; the hitch capture's per-frame buckets, HitchAccumulate)
    map[id].memStart = collectgarbage("count")
    return
  end

  if map[id].count == 0 then
    map[id].count = 1
    map[id].calls = (map[id].calls or 0) + 1
    map[id].start = debugprofilestop()
    map[id].memStart = collectgarbage("count")
  else
    map[id].count = map[id].count + 1
  end
end

local function StopProfiling(map, id)
  -- A handler that began before profiling (re)started has no entry to stop.
  if not map[id] then return end
  map[id].count = map[id].count - 1
  if map[id].count == 0 then
    local elapsed = debugprofilestop() - map[id].start
    map[id].elapsed = map[id].elapsed + elapsed
    if elapsed > map[id].spike then
      map[id].spike = elapsed
    end
    -- ForeverAuras 1.2.4: the allocation of this run (a collector step inside it can make the delta
    -- negative; such a run counts as nothing)
    if map[id].memStart then
      local delta = collectgarbage("count") - map[id].memStart
      if delta > 0 then map[id].alloc = (map[id].alloc or 0) + delta end
    end
  end
end

-- Hitch capture (/fa phitch): while active, every finished measurement is also
-- added to a per-frame bucket so a slow frame can be broken down afterwards.
-- The buckets live beside the normal totals and are only touched in this mode.
local hitch = {active = false, threshold = 30, touched = {}, events = {}, counts = {}}

-- Capture-only timing on the same OnUpdate boundaries as the hitch report.
-- Subtract completed nested scopes so immediate listeners aren't billed twice.
local cooldownTiming = {}
do
  local fields = {"spells", "listeners", "items", "gcd", "flags", "other", "sum",
    "readyCalls", "fullVisits", "singleVisits", "reads", "queries",
    "gcdSent", "gcdNamed", "gcdFull", "gcdQuiet", "gcdOther",
    "sentCalls", "namedCalls", "fullCalls", "quietCalls", "otherCalls"}
  local gcdCalls = {gcdSent = "sentCalls", gcdNamed = "namedCalls", gcdFull = "fullCalls",
    gcdQuiet = "quietCalls", gcdOther = "otherCalls"}
  local function NewRow()
    local row = {}
    for _, field in ipairs(fields) do row[field] = 0 end
    return row
  end

  function cooldownTiming.Start()
    local current = NewRow()
    local capture = {current = current, total = NewRow(), worst = NewRow(),
      withCast = NewRow(), open = 0, interrupted = 0}
    function capture.Begin()
      capture.open = capture.open + 1
      return debugprofilestop(), current.sum
    end
    function capture.Finish(kind, started, accounted, source)
      if Private.cooldownHitchTiming ~= capture then return end
      local ms = math.max(0, debugprofilestop() - started - (current.sum - accounted))
      if kind == "gcdSent" then kind, source = "gcd", "gcdSent" end
      if kind == "gcd" then
        source = source or "gcdOther"
        local key = gcdCalls[source]
        current[key] = current[key] + 1
        current[source] = current[source] + ms
      end
      current[kind] = current[kind] + ms
      current.sum = current.sum + ms
      if kind == "other" then current.readyCalls = current.readyCalls + 1 end
      capture.open = capture.open - 1
    end
    Private.cooldownHitchTiming = capture
  end

  function cooldownTiming.Sample(snap)
    local capture = Private.cooldownHitchTiming
    if not capture then return end
    local row = capture.current
    local counts = hitch.counts
    row.fullVisits = counts["cooldown full-check spell"] or 0
    row.singleVisits = counts["cooldown single-check spell"] or 0
    row.reads = counts["cooldown spell read"] or 0
    row.queries = counts["cooldown base query"] or 0
    if row.sum == 0 and row.readyCalls == 0 and capture.open == 0
      and row.sentCalls == 0 and row.otherCalls == 0
      and row.fullVisits == 0 and row.singleVisits == 0 and row.reads == 0 and row.queries == 0 then return end
    if capture.open ~= 0 then
      -- A callback may have raised an error. Only complete intervals enter the report.
      if snap then capture.interrupted = capture.interrupted + 1 end
    elseif snap then
      local isWorst = row.sum > capture.worst.sum
      local withCast = hitch.events["cast:player"] and capture.withCast
      for _, field in ipairs(fields) do
        capture.total[field] = capture.total[field] + row[field]
        if withCast then withCast[field] = withCast[field] + row[field] end
        if isWorst then capture.worst[field] = row[field] end
      end
      if isWorst then capture.wall, capture.hitchId = snap.frameMs, snap.sampleId end
    end
    capture.open = 0
    for _, field in ipairs(fields) do row[field] = 0 end
  end

  function cooldownTiming.Stop()
    local capture = Private.cooldownHitchTiming
    Private.cooldownHitchTiming = nil
    return capture
  end

  function cooldownTiming.Print(capture)
    if not capture then return end
    local function PrintRow(label, row)
      prettyPrint(("Cooldown %s: %.1fms | spell checks %.1f, spell listeners %.1f, GCD listeners %.1f, items/slots %.1f, GCD flags %.1f, other ready work %.1f | ready calls %d, spell visits %d full + %d single, fresh reads %d, base queries %d")
        :format(label, row.sum, row.spells, row.listeners, row.gcd, row.items, row.flags, row.other,
          row.readyCalls, row.fullVisits, row.singleVisits, row.reads, row.queries))
    end
    PrintRow("total (all complete frames)", capture.total)
    local total, cast = capture.total, capture.withCast
    if total.sum > 0 or total.readyCalls > 0 or total.sentCalls > 0 or total.otherCalls > 0 then
      prettyPrint(("Cooldown intervals with / without player cast success | ms %.1f/%.1f | ready calls %d/%d | full visits %d/%d | single visits %d/%d | GCD ms %.1f/%.1f")
        :format(cast.sum, total.sum - cast.sum, cast.readyCalls, total.readyCalls - cast.readyCalls,
          cast.fullVisits, total.fullVisits - cast.fullVisits, cast.singleVisits, total.singleVisits - cast.singleVisits,
          cast.gcd, total.gcd - cast.gcd))
      prettyPrint(("GCD listener dispatches (calls/ms) | sent %d/%.1f | named %d/%.1f | full %d/%.1f | quiet %d/%.1f | other %d/%.1f")
        :format(total.sentCalls, total.gcdSent, total.namedCalls, total.gcdNamed, total.fullCalls, total.gcdFull,
          total.quietCalls, total.gcdQuiet, total.otherCalls, total.gcdOther))
    end
    if capture.wall then
      local id = capture.hitchId and ("hitch #" .. capture.hitchId .. ", ") or ""
      PrintRow(("slowest cooldown interval (%s%.1fms frame)"):format(id, capture.wall), capture.worst)
    end
    if capture.interrupted > 0 then prettyPrint(("Cooldown timing skipped %d interrupted intervals."):format(capture.interrupted)) end
  end
end

-- Counts a widget call of note (container refreshes, reparenting, texture and
-- font changes) in the current frame's bucket. These calls cost the client
-- layout or loading time that no Lua profiler sees, so the counts are printed
-- with a slow frame to show what ForeverAuras asked of the client in it.
function Private.HitchCount(name, n)
  if hitch.active then hitch.counts[name] = (hitch.counts[name] or 0) + (n or 1) end
end
-- ForeverAuras (1.4.6-dev.9, Astra's combat-drop handoff, item B; dev.10, Astra's dev.9 review):
-- what a Modern display did in a frame, by display and by what set it off, inside this capture
-- only ("/fa phitch").
--   Private.HitchOp(what, id, role, n)     one operation of display `id` (role: which of its lists)
--   Private.HitchLoadBegin(event)          the load scan that starts now is the cause ...
--   Private.HitchLoadEnd(previous, isScan) ... until it ends: the cause before it is put back
--   Private.ProfiledEvent(name, func)      Private.Profiled for an event handler: its event is the cause
-- These are requests, returned calls and ATTEMPTS made by this addon. They are NOT counts of the
-- client's own layout passes (the client may combine several requests into one pass), and an
-- "attempted" entry does not say the work completed.
-- The cause is the innermost scope running: a scan started inside an event handler is the cause
-- while it runs, and the handler's event is the cause again when the scan returns; the same the
-- other way round. Work outside both is "cause not recorded": only the Modern displays' own
-- event handlers and the load scan set a cause, so this is not proof of a timer or frame update.
-- With no capture running nothing is built, kept or walked per event: HitchOp returns at once,
-- no cause is written, and ProfiledEvent runs exactly as Private.Profiled does.
local hitchCause, hitchCauseIsScan
local compactRole = {main="main", ["shared group clones"]="group", ["group clones"]="group",
  missing="missing", ["shared reminders"]="reminders"}
function Private.HitchOp(what, id, role, n)
  if not hitch.active then return end
  if hitch.report then
    if what == "list created" then Private.HitchCount("list created", n)
    elseif what == "list refresh asked" then Private.HitchCount("refresh requests", n)
    elseif what == "list refresh returned" then Private.HitchCount("refresh returns", n)
    elseif what == "owed full unit refresh attempted" then Private.HitchCount("deferred refresh attempts", n) end
  end
  if hitch.compact then
    if what == "list refresh asked" then
      local key = compactRole[role] or "other"
      local a = hitch.phase.requests
      a[key] = (a[key] or 0)+(n or 1)
    elseif what == "owed member refresh attempted" then Private.HitchCount("member retries", n)
    elseif what == "owed unit placement attempted" then Private.HitchCount("placement retries", n) end
    return
  end
  local cause = hitchCause == nil and "cause not recorded" or hitchCauseIsScan and ("load scan on " .. tostring(hitchCause)) or ("on " .. tostring(hitchCause))
  local name = "ops: " .. what .. " | " .. tostring(id) .. (role and (" [" .. role .. "]") or "") .. " | " .. cause
  hitch.counts[name] = (hitch.counts[name] or 0) + (n or 1)
end
-- Begin returns the cause that stood before as two plain values (no table is made); the
-- caller hands both back to End.
function Private.HitchLoadBegin(event)
  if not hitch.active then return nil, nil end
  local previous, previousIsScan = hitchCause, hitchCauseIsScan
  hitchCause, hitchCauseIsScan = event, true
  return previous, previousIsScan
end
function Private.HitchLoadEnd(previous, previousIsScan)
  if hitch.active then hitchCause, hitchCauseIsScan = previous, previousIsScan else hitchCause, hitchCauseIsScan = nil, nil end
end
-- ForeverAuras: whether a capture is running, for counters whose name is
-- built on the spot (no string is made when nothing is listening).
function Private.HitchCounting()
  return hitch.active
end

-- Adds one finished measurement to the current frame's bucket for map[id]:
-- its time, and the Lua memory it allocated (garbage drives the collector's
-- steps, which the time of no handler shows).
local function HitchAccumulate(map, id, elapsed)
  local entry = map[id]
  if not entry.frame or entry.frame == 0 then
    entry.frame = 0
    entry.frameMem = 0
    -- Reuse one table per measurement in a frame. The snapshots
    -- own their copies. Release references at every boundary.
    local i = hitch.used + 1
    local t = hitch.touched[i]
    if not t then t = {}; hitch.touched[i] = t end
    t.entry, t.name, t.aura = entry, id, map == profileData.auras
    hitch.used = i
  end
  entry.frame = entry.frame + elapsed
  if entry.memStart then
    local total = collectgarbage("count") - entry.memStart
    if total > 0 then entry.alloc = (entry.alloc or 0) + total end   -- ForeverAuras 1.2.4: the profile's allocation list
  end
  -- ForeverAuras 1.2.4 (Dan's combat-drop hitches): when in the frame the addon's code ran, so a
  -- slow frame's untracked time can be placed before, between or after the addon's handlers
  local now = debugprofilestop()
  local start = now - elapsed
  if not hitch.firstStart or start < hitch.firstStart then hitch.firstStart = start end
  if not hitch.lastStop or now > hitch.lastStop then hitch.lastStop = now end
  if entry.memStart then
    local delta = collectgarbage("count") - entry.memStart
    if delta > 0 then entry.frameMem = (entry.frameMem or 0) + delta end
  end
end

-- Same as StopProfiling, plus the per-frame bucket used by hitch capture.
local function StopProfilingHitch(map, id)
  -- A handler that began before profiling (re)started has no entry to stop.
  if not map[id] then return end
  map[id].count = map[id].count - 1
  if map[id].count == 0 then
    local now = debugprofilestop()
    local elapsed = now - map[id].start
    map[id].elapsed = map[id].elapsed + elapsed
    if elapsed > map[id].spike then
      map[id].spike = elapsed
    end
    HitchAccumulate(map, id, elapsed)
    return now
  end
end

-- Helper functions used by the built-in cooldown triggers, timed one by one
-- while profiling runs ("api ..." systems) to see which part of a trigger is
-- expensive. The original functions are put back when profiling stops.
local apiWrapped = {}
local function ApiTargets()
  return {
    {WeakAuras, "WeakAuras", {"GetSpellCooldown", "GetSpellCharges", "IsSpellKnownIncludingPet",
      "GetSpellCooldownDurationNoGCD", "GetSpellCooldownDuration", "GetSpellLossOfControlCooldown"}},
    {Private.ExecEnv, "ExecEnv", {"GetEffectiveSpellId", "GetSpellCooldownData", "GetSpellCooldownTriggerValues", "GetSpellInfo", "GetSpellName"}},
    {Private, "Private", {"GetWandCooldownDuration", "GetSpellCooldownData", "GCDTextAlpha"}},
  }
end
local function StopApi(name, ...)
  Private.StopProfileSystem(name)
  return ...
end
local function WrapApis()
  for _, target in ipairs(ApiTargets()) do
    local tbl, prefix, keys = target[1], target[2], target[3]
    for _, key in ipairs(keys) do
      local fn = tbl and rawget(tbl, key)
      if type(fn) == "function" then
        local name = "api " .. prefix .. "." .. key
        apiWrapped[#apiWrapped + 1] = {tbl, key, fn}
        rawset(tbl, key, function(...)
          Private.StartProfileSystem(name)
          return StopApi(name, fn(...))
        end)
      end
    end
  end
end
local function UnwrapApis()
  for i = #apiWrapped, 1, -1 do
    local entry = apiWrapped[i]
    rawset(entry[1], entry[2], entry[3])
    apiWrapped[i] = nil
  end
end

-- ForeverAuras (dev.99): "/fa pfocus <aura name>" names one aura whose time
-- the next profile breaks down: by the place in the addon that charged it
-- (the trigger scan, the region update, the conditions, the custom text...)
-- and by the systems that ran inside those charges. Printed by /fa pprint.
local focus = {id = nil, stack = {}, sites = {}, systems = {}}
local focusEnrolled = {}   -- system -> how many of its open intervals the focus enrolled
function Private.ProfileFocusReset()
  focus.stack, focus.sites, focus.systems = {}, {}, {}
  focusEnrolled = {}
end
local function FocusStart(id)
  if focus.id ~= id then return end
  local site = debugstack(3, 1, 0) or "?"
  site = site:gsub("^%s+", ""):gsub("%s+$", ""):gsub("Interface/AddOns/ForeverAuras/", ""):gsub(": in function.*$", "")
  focus.stack[#focus.stack + 1] = site
  StartProfiling(focus.sites, site)
end
local function FocusStop(id)
  if focus.id ~= id or #focus.stack == 0 then return end
  StopProfiling(focus.sites, table.remove(focus.stack))
end

-- (Astra's dev.99 review) a system enrolled in the focus at its start is closed at its stop whatever the
-- focus depth is then (a system may start before the aura's charge and stop inside it, or the reverse)
local function FocusSystemStart(system)
  if #focus.stack > 0 then
    StartProfiling(focus.systems, system)
    focusEnrolled[system] = (focusEnrolled[system] or 0) + 1
  end
end
local function FocusSystemStop(system)
  local n = focusEnrolled[system]
  if n and n > 0 then
    focusEnrolled[system] = n - 1
    StopProfiling(focus.systems, system)
  end
end

local function StartProfileSystem(system)
  StartProfiling(profileData.systems, "wa")
  StartProfiling(profileData.systems, system)
  if focus.id then FocusSystemStart(system) end
end

local function StartProfileAura(id)
  StartProfiling(profileData.auras, id)
  if focus.id then FocusStart(id) end
end

local function StopProfileSystem(system)
  StopProfiling(profileData.systems, "wa")
  StopProfiling(profileData.systems, system)
  if focus.id then FocusSystemStop(system) end
end

local function StopProfileAura(id)
  StopProfiling(profileData.auras, id)
  if focus.id then FocusStop(id) end
end

function WeakAuras.ProfileFocus(id)
  if id and id ~= "" and WeakAuras.GetData(id) then
    focus.id = id
    Private.ProfileFocusReset()
    prettyPrint(L["Profile focus: %s (the next /fa pstart ... /fa pprint breaks its time down)."]:format(id))
  elseif id and id ~= "" then
    prettyPrint(L["Profile focus: no aura named %s."]:format(id))
  else
    focus.id = nil
    Private.ProfileFocusReset()
    prettyPrint(L["Profile focus cleared."])
  end
end

local function StartProfileUID(uid)
  local id = Private.UIDtoID(uid)
  StartProfiling(profileData.auras, id)
  if focus.id then FocusStart(id) end   -- (dev.100) animations charge through the uid
end

local function StopProfileUID(uid)
  local id = Private.UIDtoID(uid)
  StopProfiling(profileData.auras, id)
  if focus.id then FocusStop(id) end
end

function Private.ProfileRenameAura(oldid, id)
  profileData.auras[id] = profileData.auras[id]
  profileData.auras[oldid] = nil
end

local RegisterProfile = function(startType)
  if startType == "boss" then
    startType = "encounter"
  end
  local delayedStart
  if startType == "encounter" then
    WeakAurasProfilingFrame:UnregisterAllEvents()
    prettyPrint(L["Your next encounter will automatically be profiled."])
    WeakAurasProfilingFrame:RegisterEvent("ENCOUNTER_START")
    WeakAurasProfilingFrame:RegisterEvent("ENCOUNTER_END")
    currentProfileState = startType
    delayedStart = true
  elseif startType == "combat" then
    WeakAurasProfilingFrame:UnregisterAllEvents()
    prettyPrint(L["Your next instance of combat will automatically be profiled."])
    WeakAurasProfilingFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
    WeakAurasProfilingFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
    currentProfileState = startType
    delayedStart = true
  elseif startType == "autostart" then
    prettyPrint(L["Profiling automatically started."])
    currentProfileState = "profiling"
  elseif startType and startType:match("%d") then
    WeakAurasProfilingFrame:UnregisterAllEvents()
    local time = startType + 0
    prettyPrint(L["Profiling started. It will end automatically in %d seconds"]:format(time))
    ProfilingTimer = WeakAuras.timer:ScheduleTimer(WeakAuras.StopProfile, time)
    currentProfileState = "profiling"
  else
    WeakAurasProfilingFrame:UnregisterAllEvents()
    prettyPrint(L["Profiling started."])
    currentProfileState = "profiling"
  end
  WeakAurasProfilingFrame:UpdateButtons()
  return delayedStart
end

---@diagnostic disable-next-line: duplicate-set-field
function WeakAuras.StartProfile(startType)
  if Private.exitTraceActive then prettyPrint("Stop the active combat trace first."); return end
  if currentProfileState == "profiling" then
    prettyPrint(L["Profiling already started."])
    return
  end

  if RegisterProfile(startType) then
    -- Scheduled for later
    return
  end

  profileData.systems = {}
  profileData.auras = {}
  Private.ProfileFocusReset()
  profileData.systems.time = {}
  profileData.systems.time.start = debugprofilestop()
  profileData.systems.time.elapsed = nil
  profileData.systems.time.count = 1

  Private.StartProfileSystem = StartProfileSystem
  -- Times handlers set through Private.TimedAPI while profiling runs.
  Private.handlerTiming = true
  if #apiWrapped == 0 then WrapApis() end
  Private.StartProfileAura = StartProfileAura
  Private.StartProfileUID = StartProfileUID
  Private.StopProfileSystem = StopProfileSystem
  Private.StopProfileAura = StopProfileAura
  Private.StopProfileUID = StopProfileUID
  LGF.StartProfile()
  -- ForeverAuras (1.4.6-dev.7, measurement only): the unit-frame finder's runs also reach the
  -- per-frame capture. Read through Private at call time: the capture swaps the stop function.
  LGF.faProfileStart = function(id) Private.StartProfileSystem(id) end
  LGF.faProfileStop = function(id) Private.StopProfileSystem(id) end
end

local function doNothing() end

-- Hitch-capture variants of the stop functions; installed instead of the
-- normal ones by WeakAuras.StartHitchCapture.
local function StopProfileSystemHitch(system)
  if focus.id then FocusSystemStop(system) end
  StopProfilingHitch(profileData.systems, "wa")
  StopProfilingHitch(profileData.systems, system)
end

-- Compact capture only. Split the same outer "wa" clock by its innermost
-- labelled system. Aura timers, cooldown samples and client work aren't
-- additional pieces. A child without its own category inherits the parent.
-- Keep the working stack local to this recording, never save system labels.
local phase = {}
do
  local function category(name)
    if type(name) ~= "string" then return false end
    if name:find("^LibGetFrame:") then return "finder" end
    if name:find("^Modern group roster ") or name:find("^Modern group clones ") then return "group" end
    if name:find("^aura %(modern%)") or name:find("^BlizzardAuraDisplay ") or name:find("^SecretAura") or name == "load: secretAura" then return "modern" end
    if name:find("^bufftrigger2 ") or name:find("^BuffTrigger2 ") or name == "load: aura2" then return "legacy" end
    if name:find("^Conditions ") or name == "dynamic conditions" or name == "timer conditions" or name == "load: conditions" then return "conditions" end
    if name == "load" or name:find("^load: ") then return "load" end
    if name == "generictrigger cd tracking" or name == "generictrigger GCD_UPDATE" then return "cooldown" end
    if name == "display updates" or name:find("^display: ") or name == "frame tick" or name:find("^Region")
      or name:find("^Sub") or name:find("^dynamicgroup") or name == "animations" then return "regions" end
    return false
  end

  local function charge(p, t)
    local key = p.stack[p.depth]
    if t < p.last then p.invalid = true; return end
    p.times[key] = (p.times[key] or 0) + (t - p.last)
    p.last = t
  end

  function phase.start(system)
    StartProfileSystem(system)
    local p = hitch.phase
    if not p then return end
    if system == "LibGetFrame: GetUnitFrame" then Private.HitchCount("frame lookup calls") end
    if p.invalid then return end
    local i = p.depth + 1
    local all, item = profileData.systems.wa, profileData.systems[system]
    if i > 128 or all.count ~= i then p.invalid = true; return end
    -- Common case reuses the timestamp already read by the profiler.
    if i == 1 then p.last = all.start
    else charge(p, item.count == 1 and item.start or debugprofilestop()) end
    if item.phaseKey == nil then item.phaseKey = category(system) end
    p.names[i], p.stack[i], p.depth = system, item.phaseKey or p.stack[i-1] or "other", i
  end

  function phase.stop(system)
    if focus.id then FocusSystemStop(system) end
    local outer = StopProfilingHitch(profileData.systems, "wa")
    local inner = StopProfilingHitch(profileData.systems, system)
    local p = hitch.phase
    if not p or p.invalid then return end
    local i = p.depth
    if i == 0 or p.names[i] ~= system or (i == 1) ~= (outer ~= nil) then p.invalid = true; return end
    charge(p, outer or inner or debugprofilestop())
    p.names[i], p.stack[i], p.depth = nil, nil, i-1
  end

  function phase.clear(p)
    for i=1,p.depth do p.names[i], p.stack[i] = nil, nil end
    p.depth, p.last, p.invalid = 0, nil, nil
    p.flagsAt, p.combatAt, p.restrictionAt = nil, nil, nil
    for k in pairs(p.times) do p.times[k] = 0 end
    for k in pairs(p.requests) do p.requests[k] = 0 end
  end

  local keys = {"load","legacy","modern","group","finder","conditions","regions","cooldown","other"}
  local roles = {"main","group","missing","reminders","other"}
  function phase.store(out, p)
    -- Events and slow frames rotate independently. Never point at live
    -- accumulators and always replace every field on reuse.
    local wa = profileData.systems.wa
    local invalid = p.invalid or p.depth ~= 0 or (wa and wa.count ~= 0)
    local sum = 0
    local t = out.phases or {}
    for _,k in ipairs(keys) do
      t[k] = p.times[k] or 0
      sum = sum + t[k]
    end
    if invalid or math.abs(sum - out.trackedMs) > 0.001 then
      out.phases, out.phaseSkipped = nil, true
    else
      out.phases, out.phaseSkipped = t, nil
    end
    local requests = out.phaseRefreshes or {}
    for _,k in ipairs(roles) do requests[k] = p.requests[k] or 0 end
    out.phaseRefreshes = requests
    out.flagsAt, out.combatAt, out.restrictionAt = p.flagsAt, p.combatAt, p.restrictionAt
    local c = hitch.counts
    out.memberRetries, out.placeRetries = c["member retries"], c["placement retries"]
    out.clip, out.spare, out.glow = c["clip access"], c["spare access"], c["unit glow returned"]
    out.lookupCalls = c["frame lookup calls"]
  end

  -- One example per kind, selected from the last 128 event records.
  -- Counts apply to the same interval. The whole-interface wait outside
  -- these timers cannot be assigned to Blizzard or to any one addon.
  function phase.print(r)
    local peaks, skipped = {}, 0
    for _,s in ipairs(r.events) do
      local k = s.edge or (s.flags and "flags")
      if k and not s.equip and k ~= "mixed" then
        if s.phaseSkipped then skipped = skipped+1 end
        if not peaks[k] or s.ms > peaks[k].ms then peaks[k] = s end
      end
    end
    for _,k in ipairs({"entry","exit","flags"}) do
      local s = peaks[k]
      if s then
        local p = s.phases
        local label = k == "flags" and "flags only" or k
        local split = p and ("load %.2f legacy %.2f modern %.2f group %.2f finder %.2f conditions %.2f regions %.2f CD %.2f other %.2f")
          :format(p.load,p.legacy,p.modern,p.group,p.finder,p.conditions,p.regions,p.cooldown,p.other) or "timing interrupted"
        prettyPrint(("Recent peak %s #%d ms | wall %.2f FA %.2f | %s"):format(label,s.frame,s.ms,s.trackedMs,split))
        local a = s.phaseRefreshes
        prettyPrint(("  #%d refresh asks | main %d group %d missing %d reminders %d other %d | glow calls %d | lookups %d | retries full/member/place %d/%d/%d")
          :format(s.frame,a.main,a.group,a.missing,a.reminders,a.other,s.glow or 0,s.lookupCalls or 0,s.deferred or 0,s.memberRetries or 0,s.placeRetries or 0))
      end
    end
    if skipped > 0 then prettyPrint(("Incomplete FA splits in recent events | %d"):format(skipped)) end
    if r.entry.edges + r.exit.edges > 0 then
      prettyPrint(("Up to 1s from entry/exit, including edge | glow calls %d/%d | reminder access denied clip %d/%d spare %d/%d")
        :format(r.entry.glow or 0,r.exit.glow or 0,r.entry.clip or 0,r.exit.clip or 0,r.entry.spare or 0,r.exit.spare or 0))
    end
  end
end

local function StopProfileAuraHitch(id)
  StopProfilingHitch(profileData.auras, id)
  if focus.id then FocusStop(id) end
end

local function StopProfileUIDHitch(uid)
  local id = Private.UIDtoID(uid)
  StopProfilingHitch(profileData.auras, id)
  if focus.id then FocusStop(id) end
end

-- ForeverAuras 1.2.4 (Astra's dev.6 review): one interval is the stretch
-- between two hitchFrame OnUpdates, measured on ONE clock
-- (debugprofilestop at those two points); the heap is read at the same
-- points, so "heap" is the NET change of the whole Lua heap over the
-- interval (allocation minus whatever the collector took back), not an
-- allocation count. The client's own profiler counters (LastTime) are
-- sampled there too, but WHEN the client publishes them relative to this
-- interval is not validated on this client, so they are labelled as the
-- client's samples. What no counter accounts for is reported as
-- "unassigned": a remainder, not a measurement of any one activity.
-- Each interval is kept as a bounded snapshot of numbers; the text is
-- built only for a slow interval and the one before it.
local function RecordCounts(list, counts)
  local n = 0
  for name, count in pairs(counts) do
    n = n + 1
    local row = list[n]
    if not row then row = {}; list[n] = row end
    row.name, row.count = name, count
  end
  for i = #list, n + 1, -1 do list[i] = nil end
end

-- One bounded local report, only for manually requested quiet / compact
-- captures. Keep values, not references to frames or profiling entries.
local report = {}
do
  local MAX_EVENTS, MAX_SLOW = 128, 12

  local function stamp()
    return GetServerTime and GetServerTime() or time and time()
  end

  local function newWindow()
    return {edges=0, frames=0, loads=0, unloads=0, paced=0, enables=0, disables=0,
      creates=0, requested=0, returned=0, deferred=0}
  end

-- Compare like lengths on the same pull, including work landing
-- after the combat notification. No sweeps or per-interval allocation.
local function groupSize()
  if not GetNumGroupMembers then return end
  local ok, n = pcall(GetNumGroupMembers)
  if ok and not issecretvalue(n) and type(n) == "number" and n >= 0 and n <= 40 and n == math.floor(n) then return n end
end

local function side()
  return {before={}, after={}, count=0}
end

function report.beginPairs(r)
  r.partyStart = groupSize()
  r.interfaceStartKB = collectgarbage("count")
  r.pairs = {entry=side(), exit=side(), clean=0, skipped=0}
end

local function completePair(p)
  local q = p[p.kind]
  q.count = q.count + 1
  local pos = (q.count-1) % 64 + 1
  q.before[pos], q.after[pos] = p.old, p.peak
  p.kind = nil
end

function report.pair(r, e, edge, ms)
  local p = r.pairs
  if not p then return end
  local dirty = e.equip or e.loading or e.zone or e.scale or e.roster
  if p.kind then
    if dirty or edge then
      p.kind, p.skipped = nil, p.skipped+1
    else
      p.peak = math.max(p.peak, ms)
      p.left = p.left - 1
      if p.left == 0 then completePair(p) end
      -- Neither post interval can become the next baseline.
      p.clean = 0
      return
    end
  end
  if edge then
    if not dirty and edge ~= "mixed" and p.clean >= 3 then
      p.kind, p.left, p.peak = edge, 2, ms
      p.old = math.max(p.one, p.two, p.three)
    else
      p.skipped = p.skipped+1
    end
  end
  if dirty or edge or e["flags:player"] or e["faction:player"] then
    p.clean = 0
  else
    p.clean = math.min(3, p.clean+1)
    p.one, p.two, p.three = ms, p.one, p.two
  end
end

function report.endPairs(r)
  local p = r.pairs
  if not p then return end
  r.partyStop = groupSize()
  r.interfaceStopKB = collectgarbage("count")
  if p.kind then p.skipped = p.skipped+1 end
  p.kind,p.left,p.old,p.peak,p.clean,p.one,p.two,p.three = nil,nil,nil,nil,nil,nil,nil,nil
  local function median(values)
    local v = {}
    for i,n in ipairs(values) do v[i]=n end
    table.sort(v)
    local m = math.floor(#v/2)+1
    if #v%2 == 1 then return v[m] end
    return (v[m-1]+v[m])/2
  end
  local function label(t)
    if t.count == 0 then return "none" end
    local diff = {}
    for i,n in ipairs(t.after) do diff[i]=n-t.before[i] end
    return ("%d/%d %.1f > %.1f (paired %+.1f)"):format(#t.before,t.count,median(t.before),median(t.after),median(diff))
  end
  prettyPrint(("Group size %s > %s | UI heap %.1f > %.1f MiB | 3-frame peak ms, medians of last 64 quiet starts, before > from event | entry %s | exit %s | skipped %d")
    :format(tostring(r.partyStart or "?"),tostring(r.partyStop or "?"),r.interfaceStartKB/1024,r.interfaceStopKB/1024,label(p.entry),label(p.exit),p.skipped))
end

  -- One window per complete player-flags interval, even when they overlap.
  -- Only a combat edge in that same interval identifies entry or exit.
  -- Keep the nine wall times and pending bins in capture scratch only.
  local function flagBin()
    return {n=0, sumMs=0, peakMs=0}
  end

  local function flagWindow(r, snap, flags, edge, ms)
    local w = r.flagWindows
    local slot = (r.total-1) % 9 + 1
    snap.wall[slot] = ms
    if flags then
      snap.pending[slot] = (edge == "entry" or edge == "exit") and w[edge] or w.other
      w.incomplete = w.incomplete + 1
    end
    local first = r.total % 9 + 1
    local bin = snap.pending[first]
    if not bin then return end
    snap.pending[first] = false
    w.incomplete = w.incomplete - 1
    bin.n = bin.n + 1
    for offset=0,8 do
      local wall = snap.wall[(first-1+offset) % 9 + 1]
      bin.sumMs = bin.sumMs + wall
      if not bin.frame or wall > bin.peakMs then
        bin.peakMs, bin.frame, bin.offset = wall, r.total-8+offset, offset
      end
    end
  end

  local function printFlagWindows(w)
    local parts = {}
    for _,key in ipairs({"entry","exit","other"}) do
      local b = w[key]
      if b.n > 0 then
        parts[#parts+1] = ("%s %d/%.2f (#%d +%d)/%.2f"):format(key,b.n,b.peakMs,b.frame,b.offset,b.sumMs/b.n)
      end
    end
    if #parts > 0 or w.incomplete > 0 then
      parts[#parts+1] = ("incomplete %d"):format(w.incomplete)
      prettyPrint("Player flags + 8, wall ms | count/peak (#frame +offset)/mean total | " .. table.concat(parts," | "))
    end
  end

  -- Cumulative counters span switches. Two boundary reads also catch an
  -- off/on cycle whose final setting matches the start of the capture.
  local function finishPace(r)
    local first = r.paceStart
    r.paceStart = nil
    if not first and not Private.TrackerPaceSnapshot then
      if WeakAuras.TrackerPace then prettyPrint(WeakAuras.TrackerPace("status")) end
      return
    end
    local last = Private.TrackerPaceSnapshot and Private.TrackerPaceSnapshot()
    if not first or not last then
      prettyPrint("Aura list pacing this capture | unavailable")
      return
    end
    local mixed = first.generation ~= last.generation or first.on ~= last.on or first.failed ~= last.failed
    local start, stop = first.on and "ON" or "OFF", last.on and "ON" or "OFF"
    local p = {mode=mixed and "MIXED" or stop, startOn=first.on, stopOn=last.on, failed=last.failed,
      pendingStart=first.pending, pending=last.pending}
    -- ForeverAuras: what SecretAuraTurns.lua counts.
    for _,key in ipairs({"waves","delayed","early","overlap","batches","refused"}) do
      p[key] = last[key] - first[key]
    end
    p.owed = last.owed
    -- Eligibility may have come and gone between the two snapshots.
    if p.mode=="OFF" and p.waves>0 then p.mode="MIXED" end
    r.pace = p
    prettyPrint(("Aura list pacing this capture | %s (%s > %s)%s | waiting %d > %d | waves %d, delayed %d, early %d, overlaps %d, batches %d, refused %d, not resumed %d")
      :format(p.mode,start,stop,p.failed and " STOPPED" or "",p.pendingStart,p.pending,p.waves,p.delayed,p.early,
        p.overlap,p.batches,p.refused,p.owed))
  end

  function report.start()
    if not hitch.quiet and not hitch.compact then return end
    local r = {build=WeakAuras.versionString, threshold=hitch.threshold, started=stamp(),
      mode=hitch.compact and "compact" or "quiet", total=0, slow=0, peak=0,
      eventCount=0, events={}, slowest={}, entry=newWindow(), exit=newWindow(), mixed=newWindow()}
    if UnitClass then
      local _, class = UnitClass("player")
      if not issecretvalue(class) and type(class) == "string" then r.class = class end
    end
    if Private.BeginHitchReaders then r.startReaders, hitch.readers = Private.BeginHitchReaders() end
    if r.mode == "compact" then
      report.beginPairs(r)
      if Private.TrackerPaceSnapshot then r.paceStart = Private.TrackerPaceSnapshot() end
      r.flagWindows = {entry=flagBin(), exit=flagBin(), other=flagBin(), incomplete=0}
      hitch.compact.wall, hitch.compact.pending = {}, {}
      for i=1,9 do hitch.compact.wall[i], hitch.compact.pending[i] = 0, false end
    end
    hitch.report = r
  end

  -- An edge interval plus subsequent complete intervals starting within a
  -- second of its end. The next edge replaces the window. No double billing.
  local function window(r, edge, ms)
    if edge then
      hitch.window = r[edge]
      hitch.window.edges = hitch.window.edges + 1
      hitch.left = 1000
    elseif hitch.window then
      hitch.left = hitch.left - ms
    end
    local w = hitch.window
    if not w then return end
    local c = hitch.counts
    w.frames = w.frames + 1
    w.loads = w.loads + (c["display loaded"] or 0)
    w.unloads = w.unloads + (c["display unloaded"] or 0)
    w.paced = w.paced + (c["display load paced"] or 0)
    w.enables = w.enables + (c["container enable"] or 0)
    w.disables = w.disables + (c["container disable"] or 0)
    w.creates = w.creates + (c["list created"] or 0)
    w.requested = w.requested + (c["refresh requests"] or 0)
    w.returned = w.returned + (c["refresh returns"] or 0)
    w.deferred = w.deferred + (c["deferred refresh attempts"] or 0)
    if hitch.phase then
      w.glow = (w.glow or 0) + (c["unit glow returned"] or 0)
      w.spare = (w.spare or 0) + (c["spare access"] or 0)
      w.clip = (w.clip or 0) + (c["clip access"] or 0)
    end
    if hitch.left <= 0 then hitch.window = nil end
  end

  -- At most three system labels, without display names. Like the detailed
  -- profiler these values can nest. They must not be added together.
  -- System keys can also include display IDs, timer owners or custom event
  -- names. Only carry fixed addon labels into SavedVariables.
  local known = {
    ["frame tick"]=true, ["dynamic conditions"]=true, ["trigger functions"]=true,
    ["load"]=true, ["load: load displays"]=true, ["load: unload displays"]=true,
    ["load: secretAura"]=true, ["load: conditions"]=true, ["display updates"]=true,
    ["RegionRegionPrototype OnUpdate"]=true, ["GenericTrigger OnUpdate"]=true,
    ["generictrigger cd tracking"]=true, ["generictrigger GCD_UPDATE"]=true,
    ["aura (modern) - events"]=true, ["aura (modern) - turns"]=true, ["aura (modern) - group layout"]=true,
    ["LibGetFrame: GetUnitFrame"]=true, ["LibGetFrame: verify raid parents"]=true, ["LibGetFrame: scan frames"]=true,
    ["ForeverAuras OnEvent PLAYER_REGEN_ENABLED"]=true,
    ["ForeverAuras OnEvent PLAYER_REGEN_DISABLED"]=true,
    ["BlizzardAuraDisplay OnEvent ADDON_RESTRICTION_STATE_CHANGED"]=true,
    ["Secrets OnEvent ADDON_RESTRICTION_STATE_CHANGED"]=true,
    ["Conditions OnEvent UNIT_POWER_FREQUENT"]=true, ["Conditions OnEvent SPELL_UPDATE_USABLE"]=true,
    ["GenericTrigger OnEvent UNIT_POWER_FREQUENT"]=true, ["GenericTrigger OnEvent SPELL_UPDATE_COOLDOWN"]=true,
    ["GenericTrigger OnEvent UNIT_SPELLCAST_SENT"]=true, ["GenericTrigger OnEvent UNIT_SPELLCAST_SUCCEEDED"]=true,
  }
  local function topSystems(out)
    local a, b, c, x, y, z = nil, nil, nil, 0, 0, 0
    for i=1,hitch.used do
      local t = hitch.touched[i]
      if not t.aura and known[t.name] then
        local ms = t.entry.frame
        if ms > x then a,b,c,x,y,z = t.name,a,b,ms,x,y
        elseif ms > y then b,c,y,z = t.name,b,ms,y
        elseif ms > z then c,z = t.name,ms end
      end
    end
    out.first, out.second, out.third = a,b,c
    out.firstMs, out.secondMs, out.thirdMs = x,y,z
  end

  -- These existing inner handler timings overlap trackedMs. A restriction
  -- interval can include more than one notification, including activation.
  local function legacyMs(label)
    local entry = profileData.systems[label]
    return entry and entry.frame or 0
  end

  local function store(out, r, snap, edge)
    local e, c, readers = hitch.events, hitch.counts, hitch.readers
    out.frame, out.ms, out.heapKB = r.total, snap.frameMs, snap.memDelta
    out.trackedMs = profileData.systems.wa and profileData.systems.wa.frame or 0
    out.edge, out.flags, out.faction = edge, e["flags:player"], e["faction:player"]
    out.equip, out.restriction, out.loading = e.equip, e.restriction, e.loading
    out.legacyVisits = c["Legacy restriction unit visits"]
    out.legacyRestrictionMs = (e.restriction or out.legacyVisits) and legacyMs("bufftrigger2 - ADDON_RESTRICTION_STATE_CHANGED")
    out.legacyRosterMs = e.roster and legacyMs("bufftrigger2 - GROUP_ROSTER_UPDATE")
    out.requested, out.returned = c["refresh requests"], c["refresh returns"]
    out.deferred, out.creates = c["deferred refresh attempts"], c["list created"]
    out.enables, out.disables = c["container enable"], c["container disable"]
    out.loads, out.unloads, out.paced = c["display loaded"], c["display unloaded"], c["display load paced"]
    out.atFlags, out.playerAtFlags = hitch.atFlags, hitch.playerAtFlags
    if hitch.phase then
      if edge or out.flags then phase.store(out, hitch.phase)
      else
        out.phases, out.phaseSkipped, out.phaseRefreshes = nil, nil, nil
        out.flagsAt, out.combatAt, out.restrictionAt = nil, nil, nil
        out.memberRetries, out.placeRetries, out.clip, out.spare, out.glow, out.lookupCalls = nil, nil, nil, nil, nil, nil
      end
    end
    if readers then
      out.enabled, out.player, out.target = readers.enabled, readers.byUnit.player or 0, readers.byUnit.target or 0
      out.unknownUnit = readers.byUnit.unknown or 0
    end
  end

  -- LastTime need not describe our wall interval. Preserve both observations
  -- separately at consecutive boundaries. Never sum or shift their values.
  local function publicMs(x)
    if not issecretvalue(x) and type(x) == "number" and x >= 0 and x < math.huge then return x end
  end

  local function readMs(fn, ...)
    if not fn then return nil end
    local ok, value = pcall(fn, ...)
    if ok then return publicMs(value) end
  end

  local function clientSample(snap)
    -- Quiet already made these observations. No additional calls there.
    if not hitch.compact then
      return publicMs(snap.addonMs), publicMs(snap.allMs), publicMs(snap.containerMs), publicMs(snap.clientMs)
    end
    local p = C_AddOnProfiler
    local metric = Enum and Enum.AddOnProfilerMetric and Enum.AddOnProfilerMetric.LastTime
    if not p or not metric or not p.GetAddOnMetric or not (p.GetApplicationMetric or p.GetOverallMetric) then return end
    local before = debugprofilestop()
    local fa = readMs(p.GetAddOnMetric, AddonName, metric)
    local all = readMs(p.GetOverallMetric, metric)
    local container = readMs(p.GetAddOnMetric, "Blizzard_AuraContainer", metric)
    local client = readMs(p.GetApplicationMetric, metric)
    return fa, all, container, client, publicMs(debugprofilestop() - before)
  end

  local function clientPair(out, snap, want)
    local preceding = hitch.nextClientRow
    hitch.nextClientRow = nil
    -- Recycled ring slots must forget both samples, even on a non-edge.
    if out then
      out.faNext, out.allNext, out.containerNext, out.clientNext, out.probeNext = nil, nil, nil, nil, nil
      out.wallNext, out.observerNext, out.sweepNext = nil, nil, nil
      if not want then
        out.faAt, out.allAt, out.containerAt, out.clientAt, out.probeAt = nil, nil, nil, nil, nil
        out.observerAt, out.sweepAt = nil, nil
      end
    end
    if not preceding and not want then return end
    local fa, all, container, client, probe = clientSample(snap)
    if preceding then
      preceding.faNext, preceding.allNext, preceding.containerNext = fa, all, container
      preceding.clientNext, preceding.probeNext, preceding.wallNext = client, probe, snap.frameMs
      preceding.observerNext, preceding.sweepNext = hitch.observerMs, hitch.sweepMs
    end
    if want then
      out.faAt, out.allAt, out.containerAt = fa, all, container
      out.clientAt, out.probeAt, out.observerAt, out.sweepAt = client, probe, hitch.observerMs, hitch.sweepMs
      hitch.nextClientRow = out
    end
  end


  function report.sample(snap)
    local r, e, ms = hitch.report, hitch.events, snap.frameMs
    r.total = r.total + 1
    if ms > r.peak then r.peak = ms end
    local edge = e["+combat"] and (e["-combat"] and "mixed" or "entry") or e["-combat"] and "exit"
    if r.pairs then
      report.pair(r, e, edge, ms)
      flagWindow(r, snap, e["flags:player"], edge, ms)
    end
    if edge or hitch.window then window(r, edge, ms) end
    local discovery = hitch.counts["discovery parents checked"]
    if discovery then r.discoveryParents = (r.discoveryParents or 0) + discovery end
    local stable = hitch.counts["glow placement reused"]
    if stable then r.stableGlows = (r.stableGlows or 0) + stable end
    local confirmed = hitch.counts["confirmed raid parent"]
    if confirmed then r.confirmedParents = (r.confirmedParents or 0) + confirmed end
    local visits = hitch.counts["Legacy restriction unit visits"]
    if visits then
      local t = r.legacyRestriction or {frames=0, visits=0, sum=0, peak=0}
      r.legacyRestriction = t
      local elapsed = legacyMs("bufftrigger2 - ADDON_RESTRICTION_STATE_CHANGED")
      t.frames, t.visits, t.sum = t.frames + 1, t.visits + visits, t.sum + elapsed
      if elapsed > t.peak then t.peak = elapsed end
    end
    if e["flags:player"] or edge or e.restriction or visits or hitch.counts["deferred refresh attempts"] then
      local index = r.eventCount % MAX_EVENTS + 1
      r.eventCount = r.eventCount + 1
      local out = r.events[index] or {}
      r.events[index] = out
      store(out, r, snap, edge)
      clientPair(out, snap, edge or out.flags)
      if hitch.atFlags then
        r.minEnabled = math.min(r.minEnabled or hitch.atFlags, hitch.atFlags)
        r.maxEnabled = math.max(r.maxEnabled or hitch.atFlags, hitch.atFlags)
        if out.enabled ~= hitch.atFlags then r.changed = (r.changed or 0) + 1 end
      end
    elseif hitch.nextClientRow then
      clientPair(nil, snap, false)
    end
    if ms < r.threshold then return end
    r.slow = r.slow + 1
    local list = r.slowest
    if #list == MAX_SLOW and ms <= list[MAX_SLOW].ms then return end
    local i = math.min(#list + 1, MAX_SLOW)
    local out = list[i] or {}
    while i > 1 and ms > list[i-1].ms do
      list[i] = list[i-1]
      i = i - 1
    end
    list[i] = out
    store(out, r, snap, edge)
    topSystems(out)
  end

  function report.stop(cd)
    local r = hitch.report
    hitch.nextClientRow = nil
    hitch.report, hitch.window, hitch.left, hitch.atFlags, hitch.playerAtFlags = nil, nil, nil, nil, nil
    if not r then return end
    if Private.EndHitchReaders then
      r.stopReaders, r.readersAligned = Private.EndHitchReaders(hitch.readers)
    end
    hitch.readers = nil
    r.stopped, r.signals, r.intervals, r.casts = stamp(), hitch.signals, hitch.edges, hitch.cast
    table.sort(r.events, function(a,b) return a.frame < b.frame end)
    if r.mode == "compact" then
      report.endPairs(r)
      printFlagWindows(r.flagWindows)
      finishPace(r)
      if Private.CompactFlagBindings then r.flagBindings = Private.CompactFlagBindings() end
      phase.print(r)
    end
    if cd then
      r.cooldown = {total=cd.total, worst=cd.worst, wall=cd.wall, withCast=cd.withCast, interrupted=cd.interrupted}
    end
    r.finder = {}
    local finder = LGF.GetProfileData()
    for _, id in ipairs({"scan started", "scan frames", "callbacks", "GetUnitFrame", "verify raid parents"}) do
      local row = finder[id]
      if row then r.finder[id] = {calls=row.calls, elapsed=row.elapsed, spike=row.spike} end
    end
    local check = finder["verify raid parents"]
    if (check or r.stableGlows) and r.mode == "compact" then
      prettyPrint(("Raid-frame checks | %d batches, %d bindings reused | %d verified at discovery, %d unchanged glows")
        :format(check and check.calls or 0, r.confirmedParents or 0, r.discoveryParents or 0, r.stableGlows or 0))
    end
    if type(ForeverAurasSaved) == "table" then ForeverAurasSaved.hitchSummary = r end
    if Private.PrintHitchReaders then Private.PrintHitchReaders(r) end
    local t = r.legacyRestriction
    if t then
      prettyPrint(("Legacy restriction handler | %d intervals with %d unit visits | %.2f ms total, %.2f ms peak")
        :format(t.frames, t.visits, t.sum, t.peak))
    end
    if r.minEnabled then
      prettyPrint(("Enabled at first flags event | %d to %d across %d intervals, total changed in %d by interval end")
        :format(r.minEnabled, r.maxEnabled, r.signals[2].total + r.signals[4].total, r.changed or 0))
      local recent = {}
      for i=#r.events,1,-1 do
        local item = r.events[i]
        if item.atFlags then
          table.insert(recent, 1, item.atFlags == item.enabled and tostring(item.enabled) or item.atFlags .. ">" .. item.enabled)
          if #recent == 16 then break end
        end
      end
      if #recent > 0 then prettyPrint("Recent flags, enabled lists at event > end | " .. table.concat(recent, ", ")) end
    end
  end
end

-- Count all complete capture intervals, including fast ones and those past
-- the quiet log cap. Events sharing an interval count once, not once per unit.
local function StartSignalCounts()
  local signals = {}
  for i = 1, 4 do signals[i] = {total = 0, slow = 0, growth = 0} end
  hitch.signals = signals
  hitch.edges = {{n = 0, sum = 0, peak = 0}, {n = 0, sum = 0, peak = 0}, {n = 0, sum = 0, peak = 0}}
  hitch.cast = {total = 0, ms = 0, peak = 0}
  Private.hitchTicks = {normal = 0, text = 0, flush = 0}
end

-- Each event type has its own denominator. A combat edge and a player flags
-- change can share one interval. Exclude equipment only from this comparison.
local function SampleEdge(row, ms)
  row.n = row.n + 1
  row.sum = row.sum + ms
  if ms > row.peak then row.peak = ms end
end

local function SampleSignals(snap)
  if hitch.report then report.sample(snap) end
  local events = hitch.events
  local index = (events["flags:player"] and 2 or 1) + (events["faction:player"] and 2 or 0)
  local row = hitch.signals[index]
  row.total = row.total + 1
  if snap.frameMs >= hitch.threshold then row.slow = row.slow + 1 end
  if snap.memDelta >= 1024 then row.growth = row.growth + 1 end
  if not events.equip then
    if events["+combat"] then SampleEdge(hitch.edges[1], snap.frameMs) end
    if events["-combat"] then SampleEdge(hitch.edges[2], snap.frameMs) end
    if events["flags:player"] then SampleEdge(hitch.edges[3], snap.frameMs) end
  end
  -- Sample before cooldownTiming.Sample resets the current row. A successful
  -- cast need not be a shot and other cooldown work may share this interval.
  local cd = Private.cooldownHitchTiming
  if events["cast:player"] and cd and cd.open == 0 then
    local cast = hitch.cast
    cast.total = cast.total + 1
    cast.ms = cast.ms + cd.current.sum
    cast.peak = math.max(cast.peak, cd.current.sum)
  end
  local ticks = Private.hitchTicks
  snap.tickNormal, snap.tickText, snap.tickFlush = ticks.normal, ticks.text, ticks.flush
end

local function PrintSignalCounts()
  local parts = {}
  for i, label in ipairs({"neither", "flags", "faction", "both"}) do
    local r = hitch.signals[i]
    parts[i] = ("%s %d/%d/%d"):format(label, r.slow, r.total, r.growth)
  end
  prettyPrint(("Player events | slow (>= %.1fms) / all / net heap up >= 1 MiB | "):format(hitch.threshold) .. table.concat(parts, " | "))
  wipe(parts)
  for i, label in ipairs({"entry", "exit", "player flags"}) do
    local r = hitch.edges[i]
    if r.n > 0 then
      parts[#parts + 1] = ("%s %d/%.2f/%.2f"):format(label, r.n, r.sum / r.n, r.peak)
    end
  end
  if #parts > 0 then
    prettyPrint("All wall intervals without equipment (count/mean ms/peak ms, may overlap) | " .. table.concat(parts, " | "))
  end
  hitch.edges = nil
  local cast = hitch.cast
  if cast.total > 0 then
    prettyPrint(("Cooldown work in %d complete player cast-success intervals | mean %.2fms, peak %.2fms")
      :format(cast.total, cast.ms / cast.total, cast.peak))
  end
  hitch.signals, hitch.cast = nil, nil
end

local function SnapshotInterval(frameMs, memDelta)
  -- A slow frame keeps both itself and the preceding interval. Only two
  -- consecutive fast intervals can use the same scratch space.
  local snap = hitch.previous
  if snap and snap.frameMs < hitch.threshold and frameMs < hitch.threshold then
    local systems, auras, events, counts, addons = snap.systems, snap.auras, snap.events, snap.counts, snap.addons
    wipe(snap)
    snap.systems, snap.auras, snap.events, snap.counts, snap.addons = systems, auras, events, counts, addons
  else
    snap = {systems = {}, auras = {}, events = {}, counts = {}, addons = {}}
  end
  snap.frameMs, snap.memDelta = frameMs, memDelta
  local sweepMs
  if C_AddOnProfiler and C_AddOnProfiler.GetAddOnMetric and Enum.AddOnProfilerMetric then
    local metric = Enum.AddOnProfilerMetric.LastTime
    snap.addonMs = C_AddOnProfiler.GetAddOnMetric(AddonName, metric)
    if C_AddOnProfiler.GetOverallMetric then
      local all = C_AddOnProfiler.GetOverallMetric(metric)
      if type(all) == "number" then snap.allMs = all end
      local ok, container = pcall(C_AddOnProfiler.GetAddOnMetric, "Blizzard_AuraContainer", metric)
      if ok and type(container) == "number" then snap.containerMs = container end
    end
    if C_AddOnProfiler.GetApplicationMetric then
      local ok, ms = pcall(C_AddOnProfiler.GetApplicationMetric, metric)
      if ok and type(ms) == "number" then snap.clientMs = ms end
    end
    -- the other addons' samples, only for a slow interval (a loop over every addon)
    if frameMs >= hitch.threshold and C_AddOns and C_AddOns.GetNumAddOns then
      local sweepStart = debugprofilestop()
      for i = 1, C_AddOns.GetNumAddOns() do
        local name = C_AddOns.GetAddOnInfo(i)
        if name and name ~= AddonName and C_AddOns.IsAddOnLoaded(i) then
          local ok, ms = pcall(C_AddOnProfiler.GetAddOnMetric, name, metric)
          if ok and type(ms) == "number" and ms >= 1 then snap.addons[#snap.addons + 1] = {name = name, ms = ms} end
        end
      end
      sweepMs = debugprofilestop() - sweepStart
    end
  end
  local waEntry = profileData.systems.wa
  snap.tracked = waEntry and waEntry.frame or 0
  local systems, auras = 0, 0
  for i = 1, hitch.used do
    local t = hitch.touched[i]
    if t.name ~= "wa" then
      local list, index
      if t.aura then
        auras = auras + 1
        list, index = snap.auras, auras
      else
        systems = systems + 1
        list, index = snap.systems, systems
      end
      local row = list[index]
      if not row then row = {}; list[index] = row end
      row.name, row.ms, row.kb = t.name, t.entry.frame, t.entry.frameMem or 0
    end
  end
  for i = #snap.systems, systems + 1, -1 do snap.systems[i] = nil end
  for i = #snap.auras, auras + 1, -1 do snap.auras[i] = nil end
  snap.plateUnits, snap.plateBindings = hitch.plateUnits, hitch.plateBindings
  RecordCounts(snap.events, hitch.events)
  RecordCounts(snap.counts, hitch.counts)
  if hitch.firstStart and hitch.stamp then
    snap.codeFrom, snap.codeTo = hitch.firstStart - hitch.stamp, hitch.lastStop - hitch.stamp
  end
  return snap, sweepMs
end

-- The two report lines of a snapshot (built only when printed).
local function SummariseInterval(snap)
  local byTime = function(a, b) return a.ms > b.ms end
  sort(snap.systems, byTime)
  sort(snap.auras, byTime)
  local parts = {}
  local shown = 0
  for _, row in ipairs(snap.systems) do
    if row.ms >= 0.2 and shown < 14 then parts[#parts + 1] = ("%s %.1f"):format(row.name, row.ms); shown = shown + 1 end
  end
  shown = 0
  for _, row in ipairs(snap.auras) do
    if row.ms >= 0.2 and shown < 3 then parts[#parts + 1] = ("|cffffff99%s|r %.1f"):format(row.name, row.ms); shown = shown + 1 end
  end
  -- the systems whose runs saw the heap grow the most (net, per run; nested systems overlap)
  local allocators = {}
  for _, row in ipairs(snap.systems) do if row.kb >= 16 then allocators[#allocators + 1] = row end end
  sort(allocators, function(a, b) return a.kb > b.kb end)
  for i = 1, math.min(8, #allocators) do
    parts[#parts + 1] = ("|cffcc99ff%s|r +%.0fKB"):format(allocators[i].name, allocators[i].kb)
  end
  sort(snap.counts, function(a, b) if a.count ~= b.count then return a.count > b.count end return a.name < b.name end)
  -- ForeverAuras (1.4.0-dev.16): the eight busiest counters, plus every diagnostic counter whose
  -- name starts with "shapeshift:", "cdm catalog:", "cdm: spell" or "gained:" however small its
  -- count, so the capture's own questions are always answered in the line.
  -- (1.4.6-dev.9) the per-display operations ("ops:") are listed apart, below, at most
  -- forty of them, the busiest first, with how many were left out.
  local printed = 0
  local ops, opsLeft = {}, 0
  for i = 1, #snap.counts do
    local name = snap.counts[i].name
    if name:find("^ops: ") then
      if #ops < 40 then ops[#ops + 1] = ("%s x%d"):format(name:sub(6), snap.counts[i].count) else opsLeft = opsLeft + 1 end
    end
  end
  local opsText = #ops > 0 and (table.concat(ops, "; ") .. (opsLeft > 0 and ("; and %d more"):format(opsLeft) or "")) or nil
  for i = 1, #snap.counts do
    local name = snap.counts[i].name
    local isOp = name:find("^ops: ")
    local pinned = name:find("^shapeshift:") or name:find("^cdm catalog:") or name:find("^cdm: spell") or name:find("^cdm: info") or name:find("^gained:") or name:find("^layout:")
    if not isOp and (printed < 8 or pinned) then
      parts[#parts + 1] = ("|cff99ccff%s|r x%d"):format(name, snap.counts[i].count)
      if not pinned then printed = printed + 1 end
    end
  end
  sort(snap.addons, function(a, b) return a.ms > b.ms end)
  for i = 1, math.min(5, #snap.addons) do
    parts[#parts + 1] = ("|cffff9966%s|r %.1fms"):format(snap.addons[i].name, snap.addons[i].ms)
  end
  local samples = ""
  if snap.addonMs then
    samples = (" | client's samples: FA %.1fms, all addons %s, AuraContainer %s, whole client %s"):format(snap.addonMs,
      snap.allMs and ("%.1fms"):format(snap.allMs) or "?", snap.containerMs and ("%.1fms"):format(snap.containerMs) or "?",
      snap.clientMs and ("%.1fms"):format(snap.clientMs) or "?")
  end
  local unassigned = ""
  if snap.allMs then unassigned = (" | unassigned %.0fms"):format(math.max(0, snap.frameMs - snap.allMs)) end
  local placement = ""
  if snap.codeFrom then placement = (" | FA code +%.0f..+%.0fms"):format(snap.codeFrom, snap.codeTo) end
  local events = {}
  for i, e in ipairs(snap.events) do events[i] = e.count > 1 and (e.name .. "x" .. e.count) or e.name end
  if snap.plateUnits and snap.plateBindings then
    events[#events + 1] = ("| first player flags, nameplates %d, Modern plate bindings %d"):format(snap.plateUnits, snap.plateBindings)
  end
  local reporter = ""
  if snap.reporterMs and snap.reporterMs > 0 then reporter = (" | reporter %.1fms %+.0fKB"):format(snap.reporterMs, snap.reporterKB or 0) end
  if snap.observerMs then
    reporter = reporter .. (" | capture observer %.1fms (addon sweep %.1fms)"):format(snap.observerMs, snap.sweepMs or 0)
  end
  if snap.sampleId then reporter = reporter .. (" | hitch #%d"):format(snap.sampleId) end
  local header = ("%.0fms | tracked %.1fms | heap %+.0fKB net%s%s%s%s%s"):format(snap.frameMs, snap.tracked, snap.memDelta,
    samples, unassigned, placement, reporter, #events > 0 and (" | " .. table.concat(events, " ")) or "")
  if snap.tickNormal + snap.tickText + snap.tickFlush >= 3 then
    parts[#parts + 1] = ("inside frame tick (ms) regular %.1f, text-only %.1f, subscription changes %.1f")
      :format(snap.tickNormal, snap.tickText, snap.tickFlush)
  end
  local details = #parts > 0 and ("   " .. table.concat(parts, ", ")) or nil
  -- (1.4.6-dev.9) what each Modern display did in this interval, on a line of its own
  if opsText then details = (details and (details .. "\n") or "") .. "   |cffffd200display operations (requests, not the client's layout passes):|r " .. opsText end
  return header, details
end

-- Keep just the next boundary's numeric samples. Printing them only on stop keeps
-- a slow-frame follow-up from generating another live report if chat is expensive.
local function KeepFollowingSample(snap)
  local samples = hitch.followingSamples
  if samples and samples[#samples] and not samples[#samples].wall then
    local row = samples[#samples]
    row.wall, row.tracked = snap.frameMs, snap.tracked
    row.addon, row.all, row.application = snap.addonMs, snap.allMs, snap.clientMs
    row.observer, row.sweep = snap.observerMs, snap.sweepMs
    -- ForeverAuras (1.4.9-dev.26, capture only; Dan's quiet capture of 25 November on
    -- dev.25): the client's LastTime counters describe the frame before the one they are
    -- read in. On 18 of 19 slow frames the sample read on the slow frame itself said
    -- "all addons 0.2ms" and this following sample said 27 to 42ms, of which ForeverAuras
    -- was under 1ms. The per-addon names were only ever read on the slow frame, so they
    -- named the wrong frame. They are read here as well, where the totals line up: every
    -- loaded addon at 1ms or more, and the client's own aura container code by name.
    -- One loop over the addon list on the frame after a slow one; nothing otherwise.
    row.container = snap.containerMs
    if C_AddOnProfiler and C_AddOnProfiler.GetAddOnMetric and Enum.AddOnProfilerMetric
      and C_AddOns and C_AddOns.GetNumAddOns then
      local metric = Enum.AddOnProfilerMetric.LastTime
      local named = {}
      for i = 1, C_AddOns.GetNumAddOns() do
        local name = C_AddOns.GetAddOnInfo(i)
        if name and name ~= AddonName and C_AddOns.IsAddOnLoaded(i) then
          local ok, value = pcall(C_AddOnProfiler.GetAddOnMetric, name, metric)
          if ok and type(value) == "number" and value >= 1 then named[#named + 1] = {name = name, ms = value} end
        end
      end
      table.sort(named, function(a, b) return a.ms > b.ms end)
      row.named = named
    end
  end
  if snap.frameMs >= hitch.threshold then
    if not samples then samples = {}; hitch.followingSamples = samples end
    if #samples < 80 then
      samples[#samples + 1] = {}
      snap.sampleId = #samples
    end
  end
end

-- Runs at the start of every frame while hitch capture is active. Events are
-- dispatched before OnUpdate, so the frame in which combat starts or ends is
-- summarised one interval before the slow drawing it causes shows up. Each
-- interval's snapshot is therefore kept, and a slow interval is reported
-- together with the one before it.
local hitchFrame = CreateFrame("Frame")
hitchFrame:Hide()
hitchFrame:SetScript("OnUpdate", function()
  -- the interval boundary: one clock, the heap read at the same point
  local now = debugprofilestop()
  local mem = collectgarbage("count")
  local sweepMs
  -- Compact reuses one record. Take fixed client metrics only at the
  -- selected boundaries in report.sample. No sweep or detailed snapshot.
  if hitch.stamp and hitch.compact then
    local snap = hitch.compact
    snap.frameMs, snap.memDelta = now - hitch.stamp, mem - hitch.lastMem
    snap.total = snap.total + 1
    if snap.frameMs >= hitch.threshold then snap.slow = snap.slow + 1 end
    if snap.frameMs > snap.peak then snap.peak = snap.frameMs end
    SampleSignals(snap)
    cooldownTiming.Sample(snap)
  elseif hitch.stamp then
    local frameMs = now - hitch.stamp
    local snap
    snap, sweepMs = SnapshotInterval(frameMs, mem - hitch.lastMem)
    -- This callback draws time from the interval starting at 'now'. The
    -- interval we just finished contains the preceding callback's work.
    snap.observerMs, snap.sweepMs = hitch.observerMs, hitch.sweepMs
    KeepFollowingSample(snap)
    SampleSignals(snap)
    cooldownTiming.Sample(snap)
    -- ForeverAuras (1.4.0-dev.17, Astra's live review, item D): the reporter's own work
    -- (summarising and printing) ran after the interval's clock and heap were read, so it
    -- landed in the next interval unmeasured. It is timed and its heap growth measured
    -- here and shown on the next report ("reporter"); in quiet mode (/fa phitch quiet)
    -- the snapshots are kept (bounded) and summarised only when the capture stops.
    snap.reporterMs, snap.reporterKB = hitch.reporterMs or 0, hitch.reporterKB or 0
    hitch.reporterMs, hitch.reporterKB = nil, nil
    if frameMs >= hitch.threshold then
      local reportStart, reportMem = debugprofilestop(), collectgarbage("count")
      if hitch.quiet then
        hitch.kept = hitch.kept or {}
        if #hitch.kept < 80 then hitch.kept[#hitch.kept + 1] = {before = hitch.previous, hitch = snap} end
      else
        if hitch.previous then
          local header, details = SummariseInterval(hitch.previous)
          prettyPrint("Before hitch: " .. header)
          if details then print(details) end
        end
        local header, details = SummariseInterval(snap)
        prettyPrint("Hitch " .. header)
        if details then print(details) end
      end
      hitch.reporterMs, hitch.reporterKB = debugprofilestop() - reportStart, collectgarbage("count") - reportMem
    end
    hitch.previous = snap
  else
    cooldownTiming.Sample(nil)
  end
  if hitch.phase then phase.clear(hitch.phase) end
  if hitch.atFlags then hitch.atFlags, hitch.playerAtFlags = nil, nil end
  hitch.lastMem = mem
  hitch.stamp = now
  hitch.firstStart, hitch.lastStop = nil, nil
  local ticks = Private.hitchTicks
  if ticks then ticks.normal, ticks.text, ticks.flush = 0, 0, 0 end
  for i = 1, hitch.used do
    local t = hitch.touched[i]
    t.entry.frame = 0
    t.entry.frameMem = 0
    t.entry, t.name, t.aura = nil, nil, nil
  end
  hitch.used = 0
  hitch.plateUnits, hitch.plateBindings = nil, nil
  wipe(hitch.events)
  wipe(hitch.counts)
  -- ForeverAuras (1.4.6-dev.9): a cause never outlives its frame. A handler that raises an
  -- error does not hand its cause back (nothing here catches errors), so it is dropped at the
  -- frame's end instead of being filed against later, unrelated work.
  hitchCause, hitchCauseIsScan = nil, nil
  hitch.sweepMs = sweepMs
  hitch.observerMs = debugprofilestop() - now
end)
-- Combat and restriction changes are labelled in the report so transitions
-- can be told apart from other slow frames; the other labels mark the common
-- causes of display work outside combat changes (target, auras, cooldowns,
-- nameplates, roster), so a slow frame can be matched to what happened in it.
local hitchEvents = {PLAYER_REGEN_DISABLED = "+combat", PLAYER_REGEN_ENABLED = "-combat",
  ADDON_RESTRICTION_STATE_CHANGED = "restriction", PLAYER_ENTERING_WORLD = "loading",
  PLAYER_TARGET_CHANGED = "target", PLAYER_FOCUS_CHANGED = "focus", UPDATE_MOUSEOVER_UNIT = "mouseover",
  UNIT_FLAGS = "flags", UNIT_FACTION = "faction",
  UNIT_AURA = "aura", SPELL_UPDATE_COOLDOWN = "cooldown", SPELL_UPDATE_USABLE = "usable",
  NAME_PLATE_UNIT_ADDED = "+plate", NAME_PLATE_UNIT_REMOVED = "-plate", GROUP_ROSTER_UPDATE = "roster",
  UNIT_PET = "pet", PLAYER_EQUIPMENT_CHANGED = "equip", UNIT_SPELLCAST_SUCCEEDED = "cast",
  ZONE_CHANGED_NEW_AREA = "zone", UI_SCALE_CHANGED = "scale", COOLDOWN_VIEWER_DATA_LOADED = "cdm"}
-- Unit events are only labelled for the player and its target.
local hitchUnitEvents = {UNIT_FLAGS = true, UNIT_FACTION = true, UNIT_AURA = true, UNIT_SPELLCAST_SUCCEEDED = true}
hitchFrame:SetScript("OnEvent", function(_, event, unit)
  local label = hitchEvents[event]
  if hitchUnitEvents[event] then
    if unit ~= "player" and unit ~= "target" then return end
    label = label .. ":" .. unit
  end
  -- Offsets mark the recorder's first callback, not the start of client work.
  local p = hitch.phase
  if p and hitch.stamp then
    if label == "flags:player" and not p.flagsAt then p.flagsAt = debugprofilestop() - hitch.stamp
    elseif (label == "+combat" or label == "-combat") and not p.combatAt then p.combatAt = debugprofilestop() - hitch.stamp
    elseif label == "restriction" and not p.restrictionAt then p.restrictionAt = debugprofilestop() - hitch.stamp end
  end
  if event == "UNIT_FLAGS" and unit == "player" and hitch.readers and not hitch.events[label] then
    hitch.atFlags, hitch.playerAtFlags = hitch.readers.enabled, hitch.readers.byUnit.player or 0
  end
  if event == "UNIT_FLAGS" and unit == "player" and not hitch.compact and not hitch.events[label] and Private.TracePlateCounts then
    hitch.plateUnits, hitch.plateBindings = Private.TracePlateCounts()
  end
  hitch.events[label] = (hitch.events[label] or 0) + 1
end)

-- /fa phitch [ms]: starts profiling and reports every frame slower than ms
-- (default 30) until /fa phitch is used again. The normal profiling report
-- stays available afterwards through /fa pprint.
Private.hitchStopHooks = Private.hitchStopHooks or {}
local function RunHitchStopHooks()
  for _, hook in ipairs(Private.hitchStopHooks) do pcall(hook) end
end
local function PrintKeptHitches()
  local kept = hitch.kept
  hitch.kept = nil
  if not kept or #kept == 0 then return end
  prettyPrint(("Quiet capture: %d slow frames kept%s"):format(#kept, #kept >= 80 and " (the first 80; later ones not kept)" or ""))
  for _, record in ipairs(kept) do
    if record.before then
      local header, details = SummariseInterval(record.before)
      prettyPrint("Before hitch: " .. header)
      if details then print(details) end
    end
    local header, details = SummariseInterval(record.hitch)
    prettyPrint("Hitch " .. header)
    if details then print(details) end
  end
end
local function PrintFollowingSamples()
  local samples = hitch.followingSamples
  hitch.followingSamples = nil
  if not samples then return end
  local function ms(value) return value and ("%.1f"):format(value) or "?" end
  for id, row in ipairs(samples) do
    if row.wall then
      prettyPrint(("After hitch #%d (ms): wall %s, tracked %s, client samples FA %s / all addons %s / application %s, capture observer %s (addon sweep %s)")
        :format(id, ms(row.wall), ms(row.tracked), ms(row.addon), ms(row.all), ms(row.application), ms(row.observer), ms(row.sweep or 0)))
      -- (1.4.9-dev.26) who the client billed for the slow frame: the other addons by
      -- name, the client's aura container code, and what no listed addon accounts for
      if row.named then
        local parts, sum = {}, row.addon or 0
        for index, entry in ipairs(row.named) do
          sum = sum + entry.ms
          if index <= 8 then parts[#parts + 1] = ("%s %.1f"):format(entry.name, entry.ms) end
        end
        local rest = row.all and math.max(0, row.all - sum) or nil
        print(("   hitch #%d billed to: %s | AuraContainer %s | not listed above %s"):format(id,
          #parts > 0 and table.concat(parts, ", ") or "no other addon at 1ms or more", ms(row.container), ms(rest)))
      end
    else
      prettyPrint(("After hitch #%d: capture ended before the next sample"):format(id))
    end
  end
end
local function PrintUnitFrameSearches()
  if not LGF.GetScanProfile then
    prettyPrint("The active unit-frame finder does not report search results.")
    return
  end
  local report = LGF.GetScanProfile()
  if not report then return end
  local starts = report.started
  local totalStarted = (starts.immediate or 0) + (starts.timer or 0) + (starts.followup or 0)
  prettyPrint(("Unit-frame searches | %d completed, %d found changes, %d unchanged, %d failed, %d unfinished, %d already running at capture start.")
    :format(report.completed, report.changed, report.unchanged, report.failed,
      totalStarted - report.completed - report.failed, report.carryIn))
  if report.mixed > 0 then
    prettyPrint(("Searches with several sources appear in each source's row (%d shared)."):format(report.mixed))
  end
  local sources = {}
  for source in pairs(report.bySource) do sources[#sources + 1] = source end
  table.sort(sources)
  if #sources > 0 then
    prettyPrint("Source | changed / finished when requested alone | all finished | found new / reassigned / removed frames")
  end
  for _, source in ipairs(sources) do
    local row = report.bySource[source]
    prettyPrint(("%s | %d/%d | %d | %d/%d/%d")
      :format(source, row.aloneChanged or 0, row.alone or 0, (row.changed or 0) + (row.unchanged or 0),
        row.added or 0, row.rebound or 0, row.removed or 0))
  end
end

local function FinishHitchCapture(cooldownCapture)
  local counts = Private.hitchSpecializationCounts
  Private.hitchSpecializationCounts = nil
  hitch.active = false
  hitchActive = false
  hitchFrame:Hide()
  hitchFrame:UnregisterAllEvents()
  Private.hitchTicks = nil
  wipe(hitch.touched)
  hitch.used = 0
  local compact = hitch.compact
  hitch.compact, hitch.phase, Private.hitchCompactCounts = nil, nil, nil
  if compact then
    Private.StartProfileSystem, Private.StopProfileSystem = StartProfileSystem, StopProfileSystemHitch
    prettyPrint(("Compact capture | %d of %d complete intervals >= %.1fms | peak %.2fms")
      :format(compact.slow, compact.total, hitch.threshold, compact.peak))
  else
    -- The only stop hook prints the detailed shapeshift event log.
    RunHitchStopHooks()
    PrintKeptHitches()
    PrintFollowingSamples()
  end
  report.stop(cooldownCapture)
  PrintSignalCounts()
  if Private.PrintHitchCloneCounts then Private.PrintHitchCloneCounts() end
  hitch.previous = nil
  prettyPrint(("Specialization change events during this capture | your character %d, confirmed other unit %d, unknown unit %d")
    :format(counts.player, counts.other, counts.unknown))
end

function WeakAuras.ToggleHitchCapture(threshold, quiet, compact)
  if Private.exitTraceActive then prettyPrint("Stop the active combat trace first."); return end
  if hitch.active then
    local cooldownCapture = cooldownTiming.Stop()
    FinishHitchCapture(cooldownCapture)
    hitch.quiet = nil
    -- ForeverAuras (1.4.6-dev.7, measurement only): the unit-frame finder over the WHOLE capture,
    -- slow frames or not (its scan is spread over many frames, a little in each). (dev.8, Astra's
    -- review) no heap figure: the library sums only the runs where the heap grew, which is
    -- neither a net change nor the memory made. Times overlap with whatever called them.
    local finder = LGF.GetProfileData()
    local parts = {}
    for _, id in ipairs({"scan started", "scan frames", "callbacks", "GetUnitFrame", "verify raid parents"}) do
      local entry = finder[id]
      if entry then
        parts[#parts + 1] = ("%s x%d, %.1fms total, worst %.1fms"):format(id, entry.calls or 0, entry.elapsed or 0, entry.spike or 0)
      end
    end
    local asked = {}
    for id, entry in pairs(finder) do
      if type(id) == "string" and id:find("^asked on ") then asked[#asked + 1] = ("%s x%d"):format(id:sub(10), entry.calls or 0) end
    end
    table.sort(asked)
    prettyPrint("Unit-frame finder over this whole capture: " .. (#parts > 0 and table.concat(parts, "; ") or "did not run"))
    if #asked > 0 then prettyPrint("  scan requests by event (several requests can share one scan): " .. table.concat(asked, ", ")) end
    PrintUnitFrameSearches()
    local hiddenSearch = LGF.SetHiddenSearchCapture and LGF.SetHiddenSearchCapture(false)
    if hiddenSearch then
      prettyPrint(("Unit-frame hidden branches | %d of %d child lists in branches found hidden, including %d hidden roots across %d complete searches.")
        :format(hiddenSearch.hidden, hiddenSearch.lists, hiddenSearch.roots, hiddenSearch.completed))
    end
    WeakAuras.StopProfile()
    cooldownTiming.Print(cooldownCapture)
    return
  end
  hitch.quiet = quiet == true or nil
  hitch.kept = nil
  hitch.followingSamples, hitch.observerMs, hitch.sweepMs = nil, nil, nil
  hitch.reporterMs, hitch.reporterKB = nil, nil
  if currentProfileState == "profiling" then
    WeakAuras.StopProfile()
  end
  hitch.threshold = tonumber(threshold) or 30
  WeakAuras.StartProfile()
  if currentProfileState ~= "profiling" then return end
  hitch.compact = compact == true and {total = 0, slow = 0, peak = 0} or nil
  if hitch.compact then
    hitch.phase = {names={}, stack={}, depth=0, times={}, requests={}}
    Private.hitchCompactCounts = hitch.counts
  end
  hitch.active = true; hitchActive = true
  Private.hitchSpecializationCounts = {player = 0, other = 0, unknown = 0}
  cooldownTiming.Start()
  StartSignalCounts()
  report.start()
  hitch.used = 0
  if LGF.SetHiddenSearchCapture then LGF.SetHiddenSearchCapture(true) end
  -- ForeverAuras (1.4.0-dev.11): capture-scoped diagnostics elsewhere reset on a new generation
  -- and print their ordered observations when the capture stops (Private.hitchStopHooks).
  Private.hitchCaptureGeneration = (Private.hitchCaptureGeneration or 0) + 1
  hitch.lastMem = nil
  hitch.previous = nil
  hitchCause, hitchCauseIsScan = nil, nil   -- (1.4.6-dev.9) no cause is carried into a new capture
  hitch.stamp, hitch.firstStart, hitch.lastStop = nil, nil, nil   -- ForeverAuras 1.2.4 (the first boundary is the first OnUpdate)
  wipe(hitch.touched)
  hitch.plateUnits, hitch.plateBindings = nil, nil
  wipe(hitch.events)
  wipe(hitch.counts)
  if hitch.compact then
    Private.StartProfileSystem, Private.StopProfileSystem = phase.start, phase.stop
  else
    Private.StopProfileSystem = StopProfileSystemHitch
  end
  Private.StopProfileAura = StopProfileAuraHitch
  Private.StopProfileUID = StopProfileUIDHitch
  for event in pairs(hitchEvents) do
    if hitchUnitEvents[event] then
      hitchFrame:RegisterUnitEvent(event, "player", "target")
    else
      hitchFrame:RegisterEvent(event)
    end
  end
  hitchFrame:Show()
  if hitch.compact then
    prettyPrint(("Compact hitch capture started (ForeverAuras %s, >= %.1fms). Type /fa phitch to stop and print a summary.")
      :format(tostring(WeakAuras.versionString), hitch.threshold))
  else
    prettyPrint(("Hitch capture started (ForeverAuras %s)%s: frames slower than %dms are %s. Type /fa phitch again to stop."):format(tostring(WeakAuras.versionString),
      hitch.quiet and ", quiet" or "", hitch.threshold, hitch.quiet and "kept and printed when the capture stops" or "reported"))
  end
  -- How much native aura content the Modern displays currently hold.
  if Private.BlizzardAuraDisplay and Private.BlizzardAuraDisplay.CountContainers then
    local displays, containers, shown = Private.BlizzardAuraDisplay.CountContainers()
    prettyPrint(("Modern displays active: %d, native containers: %d (%d shown)"):format(displays, containers, shown))
  end
end

-- /fa phitch login [ms] [seconds]: the next reload runs the hitch capture
-- from the moment the addon's saved variables are read, through login and
-- for `seconds` (default 20) after entering the world, then prints the slow
-- frames seen, the load time breakdown and the profile. One reload only.
local LOGIN_HITCH_SECONDS = 20
function WeakAuras.ArmLoginHitchCapture(threshold, seconds)
  if not Private.db then return end
  Private.db.hitchOnLogin = {threshold = tonumber(threshold) or 30, seconds = tonumber(seconds) or LOGIN_HITCH_SECONDS}
  prettyPrint(L["Hitch capture armed for the next reload: frames slower than %dms are reported from addon load until %d s after entering the world."]:format(
    Private.db.hitchOnLogin.threshold, Private.db.hitchOnLogin.seconds))
end

-- Called once the saved variables are read (ADDON_LOADED in ForeverAuras.lua).
function Private.StartLoginHitchCapture()
  local arm = Private.db and Private.db.hitchOnLogin
  if not arm then return end
  Private.db.hitchOnLogin = nil
  WeakAuras.ToggleHitchCapture(arm.threshold)
  if not hitch.active then return end
  local watcher = CreateFrame("Frame")
  watcher:RegisterEvent("PLAYER_ENTERING_WORLD")
  watcher:SetScript("OnEvent", function(self)
    self:UnregisterAllEvents()
    prettyPrint(L["Entered the world; hitch capture continues for %d s."]:format(arm.seconds))
    C_Timer.After(arm.seconds, function()
      if hitch.active then WeakAuras.ToggleHitchCapture() end
      if Private.PrintLoadProfile then Private.PrintLoadProfile() end
      WeakAuras.PrintProfile()
    end)
  end)
end

---@diagnostic disable-next-line: duplicate-set-field
function WeakAuras.StopProfile()
  if currentProfileState ~= "profiling" then
    prettyPrint(L["Profiling not running."])
    return
  end

  prettyPrint(L["Profiling stopped."])

  -- Stopping profiling by any route also ends hitch capture.
  local cooldownCapture
  if hitch.active then
    cooldownCapture = cooldownTiming.Stop()
    FinishHitchCapture(cooldownCapture)
    PrintUnitFrameSearches()
    hitch.quiet = nil
  end

  profileData.systems.time.elapsed = debugprofilestop() - profileData.systems.time.start
  profileData.systems.time.count = 0

  Private.StartProfileSystem = doNothing
  Private.handlerTiming = false
  UnwrapApis()
  Private.StartProfileAura = doNothing
  Private.StartProfileUID = doNothing
  Private.StopProfileSystem = doNothing
  Private.StopProfileAura = doNothing
  Private.StopProfileUID = doNothing
  LGF.faProfileStart, LGF.faProfileStop = nil, nil
  LGF.StopProfile()

  currentProfileState = nil
  if WeakAurasProfilingFrame then
    WeakAurasProfilingFrame:UnregisterAllEvents()
    WeakAurasProfilingFrame:UpdateButtons()
  end

  if ProfilingTimer then
    WeakAuras.timer:CancelTimer(ProfilingTimer)
    ProfilingTimer = nil
  end
  cooldownTiming.Print(cooldownCapture)
end

function WeakAuras.ToggleProfile()
  if not profileData.systems.time or profileData.systems.time.count ~= 1 then
    WeakAuras.StartProfile()
  else
    WeakAuras.StopProfile()
  end
end

local function CancelScheduledProfile()
  prettyPrint(L["Your scheduled automatic profile has been cancelled."])
  currentProfileState = nil
  WeakAurasProfilingFrame:UnregisterAllEvents()
  WeakAurasProfilingFrame:UpdateButtons()
end

WeakAuras.CancelScheduledProfile = CancelScheduledProfile

local function AutoStartStopProfiling(frame, event)
  if event == "ENCOUNTER_START" or event == "PLAYER_REGEN_DISABLED" then
    WeakAuras.StartProfile("autostart")
  elseif event == "ENCOUNTER_END" or event == "PLAYER_REGEN_ENABLED" then
    WeakAuras.StopProfile()
  end
end

local function ColoredSpike(spike)
  local r, g, b
  if spike < 2 then
    r, g, b = WeakAuras.GetHSVTransition(spike / 2, 0, 1, 0, 1, 1, 1, 0, 1)
  elseif spike < 2.5 then
    r, g, b = WeakAuras.GetHSVTransition((spike - 2) * 2, 1, 1, 0, 1, 1, 0.65, 0, 1)
  elseif spike < 3 then
    r, g, b = WeakAuras.GetHSVTransition((spike - 2.5) * 2, 1, 0.65, 0, 1, 1, 0, 0, 1)
  else
    r, g, b = 1, 0, 0
  end
  return ("|cff%02x%02x%02x%.2fms|r"):format(r * 255, g * 255, b * 255, spike)
end

local function PrintOneProfile(popup, name, map, total)
  if map.count ~= 0 then
    popup:AddText(name .. "  ERROR: count is not zero:" .. " " .. map.count)
  end

  local percent = ""
  if total then
    percent = (", %.2f%%"):format(100 * map.elapsed / total)
  end

  local spikeInfo = ""
  if map.spike then
    spikeInfo = ColoredSpike(map.spike)
  end

  popup:AddText(("%s |cff999999%.2fms%s (%s)|r"):format(name, map.elapsed, percent, spikeInfo))
end

local function SortProfileMap(map, sortField)
  local result = {}
  for k in pairs(map) do
    tinsert(result, k)
  end

  sort(result, function(a, b)
    if sortField then
      local x, y = map[a][sortField], map[b][sortField]
      if x and y then
        return x > y
      end
    end

    return map[a].elapsed > map[b].elapsed
  end)

  return result
end

local function TotalProfileTime(map)
  local total = 0
  for k, v in pairs(map) do
    if k ~= "time" and k ~= "wa" then
      total = total + v.elapsed
    end
  end
  return total
end

local function unitEventToMultiUnit(event)
  local count
  event, count = event:gsub("nameplate%d+$", "nameplate")
  if count == 1 then
    return event
  end
  event, count = event:gsub("boss%d$", "boss")
  if count == 1 then
    return event
  end
  event, count = event:gsub("arena%d$", "arena")
  if count == 1 then
    return event
  end
  event, count = event:gsub("raid%d+$", "group")
  if count == 1 then
    return event
  end
  event, count = event:gsub("raidpet%d+$", "group")
  if count == 1 then
    return event
  end
  event, count = event:gsub("party%d$", "party")
  if count == 1 then
    return event
  end
  event, count = event:gsub("partypet%d$", "party")
  return event
end

---@diagnostic disable-next-line: duplicate-set-field
function WeakAuras.PrintProfile()
  local popup = WeakAurasProfilingReport
  if not profileData.systems.time then
    prettyPrint(L["No Profiling information saved."])
    return
  end

  if profileData.systems.time.count == 1 then
    prettyPrint(L["Profiling still running, stop before trying to print."])
    return
  end

  popup:ClearAllPoints()
  if WeakAurasProfilingFrame and WeakAurasProfilingFrame:IsShown() then
    popup:SetParent(WeakAurasProfilingFrame)
    popup:SetPoint("TOPLEFT", WeakAurasProfilingFrame, "TOPRIGHT", 5, 0)
  else
    popup:SetParent(UIParent)
    if ForeverAurasSaved.ProfilingWindow then
      popup:SetPoint("TOPLEFT", UIParent, "TOPLEFT", ForeverAurasSaved.ProfilingWindow.xOffset or 0, ForeverAurasSaved.ProfilingWindow.yOffset or 0)
    else
      popup:SetPoint("CENTER")
    end
  end

  popup:ClearText()

  PrintOneProfile(popup, "|cff9900ffTotal time:|r", profileData.systems.time)
  PrintOneProfile(popup, "|cff9900ffTime inside WA:|r", profileData.systems.wa)
  popup:AddText(string.format("|cff9900ffTime spent inside WA:|r %.2f%%", 100 * profileData.systems.wa.elapsed / profileData.systems.time.elapsed))

  popup:AddText("")
  popup:AddText("Note: Not every aspect of each aura can be tracked.")

  popup:AddText("")
  popup:AddText("|cff9900ffAuras:|r")
  local total = TotalProfileTime(profileData.auras)
  popup:AddText("Total time attributed to auras: ", floor(total) .. "ms")
  for _, k in ipairs(SortProfileMap(profileData.auras), "spike") do
    PrintOneProfile(popup, k, profileData.auras[k], total)
  end

  if focus.id then
    popup:AddText("")
    popup:AddText("|cff9900ffFocus:|r " .. focus.id)
    local auraTotal = profileData.auras[focus.id] and profileData.auras[focus.id].elapsed or 0
    popup:AddText(("Its aura line: %.2fms. By the place that charged it (times it ran in brackets; a place inside another is counted in both, so the rows overlap and do not add up):"):format(auraTotal))
    for _, k in ipairs(SortProfileMap(focus.sites)) do
      PrintOneProfile(popup, ("%s [%d]"):format(k, focus.sites[k].calls or 0), focus.sites[k], auraTotal > 0 and auraTotal or nil)
    end
    popup:AddText("Systems that ran inside those charges (overlapping too):")
    for _, k in ipairs(SortProfileMap(focus.systems)) do
      PrintOneProfile(popup, ("%s [%d]"):format(k, focus.systems[k].calls or 0), focus.systems[k], auraTotal > 0 and auraTotal or nil)
    end
  end

  -- ForeverAuras 1.2.4 (Dan's collector hitches): who makes the garbage. The collector's work, and
  -- the frames it lands in, grow with what is allocated; these are the systems and auras that
  -- allocated the most while profiling ran (a system inside another is counted in both).
  popup:AddText("")
  popup:AddText("|cff9900ffAllocation:|r net heap growth measured over each system's runs (positive runs summed; a collector step inside a run hides part of it; nested systems overlap), most first")
  local function PrintAllocation(map, label)
    local rows = {}
    for k, v in pairs(map) do
      if (v.alloc or 0) >= 64 and k ~= "wa" and k ~= "time" then rows[#rows + 1] = k end
    end
    sort(rows, function(a, b) return map[a].alloc > map[b].alloc end)
    popup:AddText(label)
    for i = 1, math.min(15, #rows) do
      local v = map[rows[i]]
      popup:AddText(("  %s |cff999999%.0f KB in %d runs (%.1f KB a run)|r"):format(rows[i], v.alloc, v.calls or 1, v.alloc / math.max(1, v.calls or 1)))
    end
    if #rows == 0 then popup:AddText("  (nothing above 64 KB)") end
  end
  PrintAllocation(profileData.auras, "Auras:")
  PrintAllocation(profileData.systems, "Systems:")

  popup:AddText("")
  popup:AddText("|cff9900ffSystems:|r")

  -- make a new table for system data with multiUnits grouped
  local systemRegrouped = {}
  for k, v in pairs(profileData.systems) do
    local event = unitEventToMultiUnit(k)
    if systemRegrouped[event] == nil then
      systemRegrouped[event] = CopyTable(v)
    else
      if v.elapsed then
        systemRegrouped[event].elapsed = (systemRegrouped[event].elapsed or 0) + v.elapsed
      end
      if v.spike then
        systemRegrouped[event].spike = (systemRegrouped[event].spike or 0) + v.spike
      end
    end
  end

  for i, k in ipairs(SortProfileMap(systemRegrouped)) do
    if k ~= "time" and k ~= "wa" then
      PrintOneProfile(popup, k, systemRegrouped[k], profileData.systems.wa.elapsed)
    end
  end

  popup:AddText("")
  popup:AddText("|cff9900ffLibGetFrame:|r (runs in brackets; the net heap growth over its runs, as above)")
  for id, map in pairs(LGF.GetProfileData()) do
    PrintOneProfile(popup, ("%s [%d] +%.0f KB"):format(id, map.calls or 0, map.alloc or 0), map)
  end

  popup:Show()
end

WeakAurasProfilingLineMixin = {
  spikeTooltip = L["Maximum time used on a single frame"],
  timeTooltip = L["Cumulated time used during profiling"],
}

function WeakAurasProfilingLineMixin:Init(e)
  -- button.pct:SetText(pct)
  self.progressBar.name:SetText(e.name)
  self.time:SetText(("%.2fms"):format(e.time))
  self.spike:SetText(ColoredSpike(e.spike))
  self.progressBar:SetValue(e.pct)
end

local COLUMN_INFO = {
  {
    title = L["Name"],
    width = 1,
    attribute = "name",
  },
  {
    title = L["Time"],
    width = 100,
    attribute = "time",
  },
  {
    title = L["Spike"],
    width = 100,
    attribute = "spike",
  },
}

local function ApplyAlternateState(frame, alternate)
  if alternate then
    frame.progressBar:SetStatusBarColor(0.7, 0.7, 0.7, 0.7)
  else
    frame.progressBar:SetStatusBarColor(0.5, 0.5, 0.5, 0.7)
  end
end

local modes = {
  L["Auras"],
  L["Systems"],
}
WeakAurasProfilingMixin = {}

local MinPanelWidth, MinPanelHeight = 500, 300
local MinPanelMinimizedWidth, MinPanelMinimizedHeight = 250, 80
function WeakAurasProfilingMixin:OnShow()
  if self.initialised then
    return
  end
  self.initialised = true

  ButtonFrameTemplate_HidePortrait(self)
  self:SetTitle(L["ForeverAuras Profiling"])
  self:SetSize(MinPanelWidth, MinPanelHeight)
  self.ResizeButton:Init(self, MinPanelMinimizedWidth, MinPanelMinimizedHeight)
  self:SetResizeBounds(MinPanelWidth, MinPanelHeight)
  self.mode = 1
  UIDropDownMenu_SetText(self.buttons.modeDropDown, modes[1])

  self.buttons.report:SetText(L["Report Summary"])
  self.buttons.report.tooltip = L["A detailed overview of your auras and ForeverAuras systems\nCopy the whole text to Weakaura's Discord if you need assistance."]

  local minimizeButton = CreateFrame("Button", nil, self, "MaximizeMinimizeButtonFrameTemplate")
  minimizeButton:SetPoint("RIGHT", self.CloseButton, "LEFT")
  minimizeButton:SetOnMaximizedCallback(function()
    self.minimized = false
    self.buttons:Show()
    self.ResizeButton:Show()
    self.ColumnDisplay:Show()
    self.ScrollBox:Show()
    self.ScrollBar:Show()
    self.stats:Show()
    self:ClearAllPoints()
    self:SetPoint("TOPRIGHT", UIParent, "BOTTOMLEFT", self.right, self.top)
    self:SetHeight(self.prevHeight > MinPanelHeight and self.prevHeight or MinPanelHeight)
    self:SetWidth(self.prevWidth > MinPanelWidth and self.prevWidth or MinPanelWidth)
  end)
  minimizeButton:SetOnMinimizedCallback(function()
    self.minimized = true
    self.buttons:Hide()
    self.ResizeButton:Hide()
    self.ColumnDisplay:Hide()
    self.ScrollBox:Hide()
    self.ScrollBar:Hide()
    self.stats:Hide()
    self.right, self.top = self:GetRight(), self:GetTop()
    self:ClearAllPoints()
    self:SetPoint("TOPRIGHT", UIParent, "BOTTOMLEFT", self.right, self.top)
    self.prevHeight = self:GetHeight()
    self.prevWidth = self:GetWidth()
    self:SetHeight(MinPanelMinimizedHeight)
    self:SetWidth(MinPanelMinimizedWidth)
  end)

  self.ColumnDisplay:LayoutColumns(COLUMN_INFO)

  -- LayoutColumns doesn't handle resizable columns, fix it
  local headers = {}
  for header in self.ColumnDisplay.columnHeaders:EnumerateActive() do
    headers[header:GetID()] = header
  end
  local prevHeader
  for i, header in ipairs_reverse(headers) do
    header:ClearAllPoints()
    local info = COLUMN_INFO[i]
    if info.width ~= 1 then
      header:SetWidth(info.width)
    end
    if prevHeader == nil then
      header:SetPoint("BOTTOMRIGHT", -25, 1)
    else
      header:SetPoint("BOTTOMRIGHT", prevHeader, "BOTTOMLEFT", 2, 0)
    end
    if i == 1 then
      header:SetPoint("BOTTOMLEFT", 3, 0)
    end
    prevHeader = header
  end

  local view = CreateScrollBoxListLinearView()
  view:SetElementInitializer("WeakAurasProfilingLineTemplate", function(frame, elementData)
    frame:Init(elementData)
  end)
  ScrollUtil.InitScrollBoxListWithScrollBar(self.ScrollBox, self.ScrollBar, view)
  ScrollUtil.RegisterAlternateRowBehavior(self.ScrollBox, ApplyAlternateState)

  self.sortField = "time"
  self.bars = CreateDataProvider()
  self:SortByColumnIndex(2)
  self.ScrollBox:SetDataProvider(self.bars)

  self:InitDropDown()
  self:InitModeDropDown()
  self:SetScript("OnEvent", AutoStartStopProfiling)

  self:SetScript("OnUpdate", function()
    if profileData.systems.time and profileData.systems.time.count > 0 then
      self:RefreshBars()
    end
  end)
  self:UpdateButtons()
end

function WeakAurasProfilingResultButton_OnClick(self)
  WeakAuras.PrintProfile()
end

local function nextEncounterButton_OnClick(self)
  if currentProfileState ~= "encounter" then
    WeakAuras.StartProfile("encounter")
  end
  local parent = self:GetParent()
  local profilingFrame = parent.dropdown.Button:GetParent():GetParent():GetParent()
  profilingFrame:ResetBars()
  profilingFrame:UpdateButtons()
end

local function nextCombatButton_OnClick(self)
  if currentProfileState ~= "combat" then
    WeakAuras.StartProfile("combat")
  end
  local parent = self:GetParent()
  local profilingFrame = parent.dropdown.Button:GetParent():GetParent():GetParent()
  profilingFrame:ResetBars()
  profilingFrame:UpdateButtons()
end

local function startNowButton_OnClick(self)
  WeakAuras.StartProfile()
  local parent = self:GetParent()
  local profilingFrame = parent.dropdown.Button:GetParent():GetParent():GetParent()
  profilingFrame:ResetBars()
  profilingFrame:UpdateButtons()
end

function WeakAurasProfilingStopButton_OnClick(self)
  if currentProfileState == "profiling" then
    WeakAuras.StopProfile()
  else
    CancelScheduledProfile()
  end
  self:GetParent():GetParent():UpdateButtons()
end

function WeakAurasProfilingMixin:InitDropDown()
  local function Initializer(dropDown, level)
    local entries = {
      {
        text = L["Start Now"],
        func = startNowButton_OnClick,
      },
      {
        text = L["Next Encounter"],
        func = nextEncounterButton_OnClick,
      },
      {
        text = L["Next Combat"],
        func = nextCombatButton_OnClick,
      },
    }
    for _, entry in ipairs(entries) do
      local info = UIDropDownMenu_CreateInfo()
      info.notCheckable = true
      info.text = entry.text
      info.func = entry.func
      UIDropDownMenu_AddButton(info)
    end
  end

  local dropDown = self.buttons.startDropDown
  local dropDownButton = self.buttons.start
  UIDropDownMenu_SetInitializeFunction(dropDown, Initializer)
  UIDropDownMenu_SetDisplayMode(dropDown, "MENU")

  dropDownButton.Text:SetText(L["Start Profiling"])
  dropDownButton:SetScript("OnMouseDown", function(o, button)
    UIMenuButtonStretchMixin.OnMouseDown(dropDownButton, button)
    ToggleDropDownMenu(1, nil, dropDown, dropDownButton, 130, 20)
  end)
end

local function selectMode(self, mode)
  local parent = self:GetParent()
  local profilingFrame = parent.dropdown.Button:GetParent():GetParent():GetParent()
  profilingFrame.mode = mode
  UIDropDownMenu_SetText(profilingFrame.buttons.modeDropDown, modes[mode])
  profilingFrame:ResetBars()
  profilingFrame:RefreshBars(nil, true)
end

function WeakAurasProfilingMixin:InitModeDropDown()
  local function Initializer(dropDown, level)
    for i = 1, 2 do
      local info = UIDropDownMenu_CreateInfo()
      info.text = modes[i]
      info.func = selectMode
      info.checked = i == self.mode
      info.arg1 = i
      UIDropDownMenu_AddButton(info)
    end
  end

  local dropDown = self.buttons.modeDropDown
  UIDropDownMenu_SetWidth(dropDown, 120)
  UIDropDownMenu_JustifyText(dropDown, "LEFT")
  UIDropDownMenu_Initialize(dropDown, Initializer)
end


local lastRefresh
function WeakAurasProfilingMixin:RefreshBars(_, force)
  if force or (not lastRefresh or lastRefresh < GetTime() - 1) then
    lastRefresh = GetTime()
  else
    return
  end

  if not profileData.systems.time then
    return
  end

  local data
  if self.mode == 1 then -- auras
    data = profileData.auras
  elseif self.mode == 2 then -- systems
    data = {}
    for k, v in pairs(profileData.systems) do
      if k ~= "time" and k ~= "wa" then
        local event = unitEventToMultiUnit(k)
        if data[event] == nil then
          data[event] = CopyTable(v)
        else
          if v.elapsed then
            data[event].elapsed = (data[event].elapsed or 0) + v.elapsed
          end
          if v.spike then
            data[event].spike = (data[event].spike or 0) + v.spike
          end
        end
      end
    end
  end

  local total = TotalProfileTime(data)
  for _, name in ipairs(SortProfileMap(data)) do
    if name ~= "time" and name ~= "wa" then
      local elapsed = data[name].elapsed
      local pct = 100 * elapsed / total
      local spike = data[name].spike
      self:UpdateBar(name, elapsed, pct, spike)
    end
  end

  self.bars:Sort()
  if profileData.systems.wa then
    local timespent = profileData.systems.time.elapsed or (debugprofilestop() - profileData.systems.time.start)
    self.stats:SetText(
      ("|cFFFFFFFFTime in WA: %.2fs / %ds (%.1f%%)"):format(profileData.systems.wa.elapsed / 1000, timespent / 1000, 100 * profileData.systems.wa.elapsed / timespent)
    )
  end
end

function WeakAurasProfilingMixin:ResetBars()
  self.bars:Flush()
end

function WeakAurasProfilingMixin:UpdateBar(name, time, pct, spike)
  local elementData = self.bars:FindElementDataByPredicate(function(elementData)
    return elementData.name == name
  end)
  if elementData then
    elementData.time = time
    elementData.pct = pct
    elementData.spike = spike
    local button = WeakAurasProfilingFrame.ScrollBox:FindFrame(elementData)
    if button then
      button.time:SetText(("%.2fms"):format(time))
      button.spike:SetText(ColoredSpike(spike))
      button.progressBar:SetValue(pct)
    end
  else
    self.bars:Insert({ name = name, time = time, pct = pct, spike = spike })
  end
end

function WeakAurasProfilingMixin:SortByColumnIndex(index)
  local previousField = self.sortField
  self.sortField = COLUMN_INFO[index].attribute
  if previousField == self.sortField then
    self.sortDirection = not self.sortDirection
  else
    self.sortDirection = true
  end
  self.bars:SetSortComparator(function(lhs, rhs)
    local field = self.sortField
    local lhsF, rhsF = lhs[field] or 0, rhs[field] or 0
    if type(lhsF) == "string" then
      lhsF = lhsF:lower()
    end
    if type(rhsF) == "string" then
      rhsF = rhsF:lower()
    end
    if lhsF == rhsF then
      return lhs.name < rhs.name
    end
    if self.sortDirection then
      return lhsF > rhsF
    else
      return lhsF < rhsF
    end
  end)
end

function WeakAurasProfilingMixin:UpdateButtons()
  local b = self.buttons
  if currentProfileState == "combat" or currentProfileState == "encounter" then
    b.stop:SetText(L["Cancel"])
    b.stop:Show()
    b.start:Hide()
  elseif currentProfileState == "profiling" then
    b.stop:SetText(L["Stop"])
    b.stop:Show()
    b.start:Hide()
  else
    b.start:Show()
    b.stop:Hide()
    if profileData.systems.time then
      b.report:Show()
    end
  end
end

function WeakAurasProfilingMixin:Start()
  self:Show()
end

function WeakAurasProfilingMixin:Stop()
  WeakAuras.StopProfile()
  self:UpdateButtons()
  self:ResetBars()
end

function WeakAurasProfilingMixin:Toggle()
  if self:IsShown() then
    if currentProfileState == "profiling" then
      self:Stop()
    end
    self:Hide()
  else
    self:Start()
  end
end

local function StopSystem(name, ...)
  Private.StopProfileSystem(name)
  return ...
end

function Private.Profiled(name, func)
  return function(...)
    Private.StartProfileSystem(name)
    return StopSystem(name, func(...))
  end
end
-- ForeverAuras (1.4.6-dev.9): the same for an event handler; while a capture runs, the event
-- is the cause the handler's operations are filed under (Private.HitchOp). An event raised
-- inside another's handler gives the cause back when it returns.
-- (dev.10, Astra's dev.9 review) ... and when it does not return: while a capture runs the
-- handler is called protected, the cause that stood before is put back, and the SAME error is
-- raised again for the caller (nothing is swallowed; its message is unchanged, but its stack
-- trace then starts here). With no capture the handler is called exactly as before.
local function EndCaused(name, previous, previousIsScan, ok, ...)
  hitchCause, hitchCauseIsScan = previous, previousIsScan
  Private.StopProfileSystem(name)
  if not ok then error((...), 0) end
  return ...
end
function Private.ProfiledEvent(name, func)
  return function(frame, event, ...)
    Private.StartProfileSystem(name)
    if not hitchActive then return StopSystem(name, func(frame, event, ...)) end
    local previous, previousIsScan = hitchCause, hitchCauseIsScan
    hitchCause, hitchCauseIsScan = event, false
    return EndCaused(name, previous, previousIsScan, pcall(func, frame, event, ...))
  end
end

function WeakAurasProfilingColumnDisplay_OnClick(self, columnIndex)
  self:GetParent():SortByColumnIndex(columnIndex)
end

-- ForeverAuras 1.2.4 (Dan's combat-drop hitches): "/fa memscan". The client's
-- collector walks every live Lua object, so a slow combat-drop frame grows
-- with the heap; this walks the addon's own tables and estimates how much
-- each part holds (Lua 5.1, 64-bit: a table header 56 bytes, an array slot
-- 16, a hash node 40, a string 25 plus its length, a function 64; frames
-- themselves are not Lua memory). Every object is counted once, for the
-- first root that reaches it, so the roots are walked from the most
-- specific to the most general.
local memScan = {}
local function ScanValue(v, seen)
  local t = type(v)
  if t == "string" then
    if seen[v] then return 0 end
    seen[v] = true
    return 25 + #v
  elseif t == "function" then
    if seen[v] then return 0 end
    seen[v] = true
    memScan.functions = memScan.functions + 1
    return 64
  elseif t ~= "table" then
    return 0
  end
  if seen[v] then return 0 end
  seen[v] = true
  if issecretvalue and issecretvalue(v) then return 0 end
  memScan.tables = memScan.tables + 1
  local bytes = 56
  local n = #v
  bytes = bytes + n * 16
  for k, x in pairs(v) do
    if type(k) ~= "number" or k > n or k < 1 or k % 1 ~= 0 then bytes = bytes + 40 end
    bytes = bytes + ScanValue(k, seen) + ScanValue(x, seen)
  end
  return bytes
end
local function MB(bytes) return ("%.1f MB"):format(bytes / 1048576) end
function Private.MemoryScan()
  memScan.tables, memScan.functions, memScan.refused = 0, 0, 0
  local seen = {}
  -- (Astra's dev.3 review) both readings are taken BEFORE the scan allocates its own tables, so they
  -- are comparable; the scanner's own allocation is reported separately
  local reported
  if UpdateAddOnMemoryUsage and GetAddOnMemoryUsage then
    UpdateAddOnMemoryUsage()
    local ok, kb = pcall(GetAddOnMemoryUsage, AddonName)
    if ok and type(kb) == "number" then reported = kb * 1024 end
  end
  local before = collectgarbage("count")
  local started = debugprofilestop()
  local lines = {}
  local total = 0
  -- the global table is never walked (a reference to it would pull in the whole UI)
  seen[_G] = true
  local function Root(name, value)
    if value == nil then return 0 end
    -- a part the client refuses to walk (secret contents) is reported as refused, the scan goes on
    local ok, bytes = pcall(ScanValue, value, seen)
    if not ok then memScan.refused = memScan.refused + 1; return 0 end
    total = total + bytes
    if bytes >= 65536 then lines[#lines + 1] = ("  %s: %s"):format(name, MB(bytes)) end
    return bytes
  end
  -- ForeverAuras (Dan's memory scans): an entry that is a table is measured
  -- field by field (same total, same walk order as ScanValue), and the three
  -- largest fields of the biggest entries are printed under them, so a 6 MB
  -- aura environment says which of its fields the memory sits behind.
  local function ScanFields(value)
    if type(value) ~= "table" or seen[value] or (issecretvalue and issecretvalue(value)) then
      return ScanValue(value, seen)
    end
    seen[value] = true
    memScan.tables = memScan.tables + 1
    local n = #value
    local bytes, fields = 56 + n * 16, {}
    for k, x in pairs(value) do
      local field = 0
      if type(k) ~= "number" or k > n or k < 1 or k % 1 ~= 0 then field = 40 end
      field = field + ScanValue(k, seen) + ScanValue(x, seen)
      bytes = bytes + field
      if field >= 65536 then fields[#fields + 1] = {name = tostring(k), bytes = field} end
    end
    sort(fields, function(a, b) return a.bytes > b.bytes end)
    return bytes, fields
  end
  local function Top(name, map, keyName)
    local parts, entries = {}, 0
    for key, value in pairs(map or {}) do
      entries = entries + 1
      local ok, bytes, fields = pcall(ScanFields, value)
      if not ok then memScan.refused = memScan.refused + 1; bytes = 0 end
      if bytes > 0 then parts[#parts + 1] = {name = key, bytes = bytes, fields = fields} end
    end
    sort(parts, function(a, b) return a.bytes > b.bytes end)
    local sum = 0
    for _, part in ipairs(parts) do sum = sum + part.bytes end
    total = total + sum
    -- (Astra's dev.3 review) all entries are counted; an entry reached by an earlier part first adds nothing here
    lines[#lines + 1] = ("  %s: %s (%d %s, %d first reached here)"):format(name, MB(sum), entries, keyName, #parts)
    for i = 1, math.min(6, #parts) do
      lines[#lines + 1] = ("      %s %s"):format(MB(parts[i].bytes), tostring(parts[i].name))
      local fields = parts[i].fields
      for j = 1, math.min(3, fields and #fields or 0) do
        lines[#lines + 1] = ("          %s .%s"):format(MB(fields[j].bytes), fields[j].name)
      end
    end
  end
  -- 1. the saved displays, by field across all displays
  local db = Private.db
  if db and db.displays then
    local fields, count = {}, 0
    for _, data in pairs(db.displays) do
      count = count + 1
      if type(data) == "table" then
        for key, value in pairs(data) do
          local ok, bytes = pcall(ScanValue, value, seen)
          if not ok then memScan.refused = memScan.refused + 1; bytes = 0 end
          fields[key] = (fields[key] or 0) + bytes + ScanValue(key, seen)
        end
      end
    end
    local parts, sum = {}, 0
    for key, bytes in pairs(fields) do parts[#parts + 1] = {name = key, bytes = bytes}; sum = sum + bytes end
    sort(parts, function(a, b) return a.bytes > b.bytes end)
    total = total + sum
    lines[#lines + 1] = ("  saved displays: %s (%d displays), the largest fields:"):format(MB(sum), count)
    for i = 1, math.min(10, #parts) do
      lines[#lines + 1] = ("      %s %s"):format(MB(parts[i].bytes), tostring(parts[i].name))
    end
    seen[db.displays] = true
    Root("saved data (other than displays)", db)
  end
  -- 2. per-display runtime tables
  -- (Astra's dev.1 review) a root is an accessor returning the CURRENT table; resolved here only
  local function RootTable(name)
    local accessor = Private.memoryRootAccessors and Private.memoryRootAccessors[name]
    if type(accessor) ~= "function" then return nil end
    local ok, value = pcall(accessor)
    if ok and type(value) == "table" then return value end
    return nil
  end
  Top("aura environments (custom code's aura_env)", RootTable("aura environments"), "displays")
  Root("custom action functions", Private.customActionsFunctions)
  local regions = {}
  for id, entry in pairs(Private.regions or {}) do regions[id] = entry.region end
  Top("live displays (regions)", regions, "regions")
  Root("clones", Private.clones)
  Root("trigger states", RootTable("trigger states"))
  Root("loaded displays list", Private.loaded)
  -- (Astra's dev.3 review) the compiled runtime stores: the load functions and the trigger functions
  Root("load functions", RootTable("load functions"))
  Root("load functions (options)", RootTable("load functions (options)"))
  Root("trigger functions (GenericTrigger)", RootTable("trigger functions (GenericTrigger)"))
  Root("loaded trigger events", RootTable("loaded trigger events"))
  -- 3. the options addon, when it has been opened this session
  Root("spell cache (options)", WeakAuras.spellCache)
  Root("options saved data", ForeverAurasOptionsSaved)
  Root("options addon (everything reachable)", WASYNC_OPTIONS_PRIVATE)
  -- 3b. (1.2.4, Dan's session-long growth; corrected per Astra's dev.1 review) additional local caches and
  -- queues of the addon's files, registered as accessors at the end of each file and resolved to their
  -- current tables here; not every closure-owned table, and never function upvalues or native memory
  local handled = {["aura environments"] = true, ["trigger states"] = true, ["load functions"] = true,
    ["load functions (options)"] = true, ["trigger functions (GenericTrigger)"] = true, ["loaded trigger events"] = true,
    ["deferred displays"] = true}
  local names = {}
  for name in pairs(Private.memoryRootAccessors or {}) do if not handled[name] then names[#names + 1] = name end end
  sort(names)
  for _, name in ipairs(names) do Root(name, RootTable(name)) end
  -- 4. the rest of the addon and its libraries
  Root("the addon's other tables (Private)", Private)
  Root("the addon's other tables (WeakAuras)", WeakAuras)
  Root("libraries (LibStub)", LibStub and LibStub.libs)
  Root("the ExecEnv", Private.ExecEnv)
  local took = debugprofilestop() - started
  local scanner = (collectgarbage("count") - before) * 1024
  prettyPrint(("Memory scan: %s estimated for the tables and strings reached (%d tables, %d function objects%s); before the scan the client attributed %s to ForeverAuras and the whole Lua heap was %s. Scan took %.0f ms; the heap moved %s during it (net, the scan's own tables less what the collector took back)."):format(
    MB(total), memScan.tables, memScan.functions, memScan.refused > 0 and (", %d refused"):format(memScan.refused) or "",
    reported and MB(reported) or "?", MB(before * 1024), took, MB(scanner)))
  for _, line in ipairs(lines) do print(line) end
  if Private.CountDeferredDisplays then
    print(("  displays not prepared on this character (never loadable here: other classes' specializations, races, faction, Never): %d"):format(Private.CountDeferredDisplays()))
  end
  print("  (estimates of reachable size, not ownership: fixed per-object overheads, no table capacity; a function's code, upvalues and environment are not walked; a shared object counts for the first part that reaches it; frames and textures are not Lua memory)")
end

-- ForeverAuras 1.2.4 (Dan's session-long growth): the file's own tables are memory scan roots (/fa memscan), resolved to the CURRENT table only when the scan runs (Astra's dev.1 review: a saved reference would pin a table a reset has replaced)
Private.memoryRootAccessors = Private.memoryRootAccessors or {}
Private.memoryRootAccessors["Profiling: profileData"] = function() return profileData end
Private.memoryRootAccessors["Profiling: apiWrapped"] = function() return apiWrapped end
Private.memoryRootAccessors["Profiling: focusEnrolled"] = function() return focusEnrolled end
Private.memoryRootAccessors["Profiling: memScan"] = function() return memScan end
