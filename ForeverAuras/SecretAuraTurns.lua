if not WeakAuras.IsLibsOK() then return end
---@type string
local AddonName = ...
---@class Private
local Private = select(2, ...)
local Display = Private.BlizzardAuraDisplay
if not Display then return end

-- Taking turns. When the player's flags change (a fight starts or ends, a
-- stun), the client rebuilds every aura list that filters by spell, all in
-- one frame. A list does that work in its own OnUpdate, so each one is marked
-- as needing it and then told to wait. It keeps showing what it has. A few
-- lists go on every frame until all have had their turn. Any display on any
-- unit takes part, whatever it looks like. No list is hidden or moved, and no
-- aura or unit state is read. The client keeps its own answers about a list
-- secret, so everything here goes by the calls the addon made itself.
local modes = Enum and Enum.OnUpdateMode
local WAIT, GO = modes and modes.Disabled, modes and modes.RunWhenVisibleOnce

-- One frame's work, in aura checks. A list costs its unit's usual number of
-- auras for every filter, and about twice more to read them.
local BUDGET = 900
-- How long a list should wait at most, in seconds.
local LIMIT = 0.3
-- From this age on, new work can no longer take the whole frame from a list.
local AGED = 0.1
-- One frame never counts for more than this. A single long frame, common when
-- a fight starts, would otherwise send all lists at once.
local LONGEST = 0.1
-- Whatever is late is still spread over this many frames. On a very slow
-- machine the last lists then take longer than LIMIT.
local SPREAD = 3
-- A list the addon changed this recently has something new to show.
local RECENT = 0.1
-- Frames in which a refused release is tried again before events take over.
local TRIES = 10

local live = setmetatable({}, {__mode = "k"})   -- lists that are switched on
local units = {}                                -- unit -> its lists
local touched = {}                              -- unit -> last aura change
local owed = {}                                 -- lists the client would not release
local totals = {generation = 0, waves = 0, delayed = 0, early = 0, batches = 0, overlap = 0, refused = 0}
local held, tries, serial, clock, lastGo, lastSerial = 0, 0, 0, 0, 0, 0
local failed, warned, running, lastElapsed = false, false, false, nil
local spent, spentAt = 0, 0                     -- work that runs in this frame without waiting
local waves = {}                                -- oldest first: when it is due and what is left of it
local frame

-- Every waiting list stands in ALL, in the order the events came. Lists of a
-- unit whose auras changed also stand in one of the two lines before it.
local AHEAD, MEMBERS, ALL = {head = 1, tail = 0}, {head = 1, tail = 0}, {head = 1, tail = 0}
local lanes = {AHEAD, MEMBERS, ALL}
local Run

local function Secret(value) return issecretvalue and issecretvalue(value) end

local function Member(unit)
  return unit ~= "player" and (Private.multiUnitUnits.raid[unit] or Private.multiUnitUnits.party[unit]) or false
end

local function Off()
  return failed or not WAIT or Private.db and Private.db.disableTrackerPacing
end

local function Weight(list)
  return (list.faUnit == "player" and 40 or 24) * ((list.faOn or 0) + 2)
end

-- Refused releases are kept, shown by /fa exittrace paceinfo and tried again.
local function Resume(list)
  if pcall(list.SetOnUpdateMode, list, GO) then owed[list] = nil; return true end
  if not owed[list] then owed[list], totals.refused = true, totals.refused + 1 end
  return false
end

local function Join(lane, list)
  lane.tail = lane.tail + 1
  lane[lane.tail] = list
  if lane == ALL then list.faSlot = lane.tail else list.faLane, list.faEarly = lane, lane.tail end
end

-- An entry is out of date once its list has gone, or stands elsewhere.
local function Stands(lane, i)
  local list = lane[i]
  if lane == ALL then return list.faSlot == i end
  return list.faLane == lane and list.faEarly == i
end

-- The list does its work in its next OnUpdate, this frame or the next.
local function Go(list)
  local weight = list.faTurn
  if not weight then return end
  held = held - 1
  list.faWave.left = list.faWave.left - weight
  list.faTurn, list.faWave, list.faSlot, list.faLane, list.faEarly = nil, nil, nil, nil, nil
  list.faGone, lastSerial, lastGo = serial, serial, GetTime()
  if not Resume(list) then failed, tries = true, TRIES; Run(true) end
end

local cut -- the line in which a big row was split, to go on with it first
local function Drain()
  for _, lane in ipairs(lanes) do
    for i = lane.head, lane.tail do
      if lane[i] and Stands(lane, i) then Go(lane[i]) end
      lane[i] = nil
    end
    lane.head, lane.tail = 1, 0
  end
  cut = nil
  wipe(waves)
end

local function Warn()
  if warned then return end
  warned = true
  if WeakAuras.prettyPrint then
    WeakAuras.prettyPrint("Aura list pacing stopped. If an icon looks out of date, /reload outside combat.")
  end
end

-- Lists of one row can depend on each other, icons in one and their widths in
-- another. They go in the same frame, unless the row is a very big one.
-- With aged, only lists that have waited that long.
local function Release(lane, budget, aged)
  local row
  while lane.head <= lane.tail do
    local i = lane.head
    local list = lane[i]
    if Stands(lane, i) then
      if budget <= 0 and (list.faRow ~= row or budget <= -BUDGET)
        or aged and list.faWave.due - clock > LIMIT - AGED then
        if list.faRow == row then cut = lane end
        return budget
      end
      row, budget = list.faRow, budget - list.faTurn
      Go(list)
    end
    lane[i] = nil
    lane.head = i + 1
  end
  lane.head, lane.tail = 1, 0
  return budget
end

local Tick
Run = function(on)
  if running == on then return end
  running = on
  frame:SetScript("OnUpdate", on and Tick or nil)
  lastElapsed = nil
end

Tick = function(_, elapsed)
  serial = serial + 1
  if failed then
    Drain()
    Warn()
    for list in pairs(owed) do Resume(list) end
    tries = tries - 1
  elseif held > 0 then
    local budget = BUDGET
    -- The frame of the event itself says nothing about the frame rate.
    if lastElapsed then
      clock = clock + math.min(elapsed, LONGEST)
      local length, due = math.max(0.001, math.min(elapsed, lastElapsed, LONGEST)), 0
      while waves[1] and waves[1].left <= 0 do table.remove(waves, 1) end
      -- Slow frames carry more each, so that no list is late.
      for _, wave in ipairs(waves) do
        due = due + wave.left
        budget = math.max(budget, due / math.max(SPREAD, math.floor((wave.due - clock) / length + 0.01)))
      end
    end
    if spentAt == GetTime() then budget = budget - spent end
    totals.batches = totals.batches + 1
    if cut then
      local lane = cut
      cut = nil
      budget = budget - 1 + Release(lane, 1)
    end
    -- With a second event on top of an older one, the lists that have waited
    -- longest get half of the frame, so that new work cannot pass them again
    -- and again. At least one row of them goes, even if the addon's own
    -- changes already used up this frame.
    local oldest = waves[1]
    if oldest and (waves[2] or budget <= 0) and oldest.due - clock <= LIMIT - AGED then
      local share = math.max(1, budget / 2)
      budget = budget - share + Release(ALL, share, true)
    end
    for _, lane in ipairs(lanes) do budget = Release(lane, budget) end
  end
  lastElapsed = elapsed
  -- Stay one more frame, in which the last released lists run at the latest.
  -- Nothing waits any more, so this only clears what is left in the lines.
  if held == 0 and serial > lastSerial and not (failed and tries > 0 and next(owed)) then
    Drain()
    Run(false)
  end
end

-- Lists of one row are kept next to each other: one Modern Aura Group on one
-- unit, or the lists of one display. A list without an owner stands alone.
local function Row(list)
  if not list.faRow then
    local owner = list.faOwnerId
    local data = owner and WeakAuras.GetData(owner)
    if data and Display.FlowGroup(data) then owner = data.parent end
    list.faRow = owner and tostring(list.faUnit) .. ":" .. tostring(owner) or list
  end
  return list.faRow
end

local rows = {{}, {}, {}}
local function Sort(list, order)
  local row, heads = Row(list), rows[order]
  list.faNext = heads[row]
  heads[row] = list
end

local function EachRow(call, value)
  for _, heads in ipairs(rows) do
    for _, list in pairs(heads) do
      while list do
        local nextList = list.faNext
        list.faNext = nil
        call(list, value)
        list = nextList
      end
    end
    wipe(heads)
  end
end

-- Marking a list that is already marked does not wake it, so the client's own
-- answer to the same event changes nothing. The list is on the books before
-- the client is asked, so whatever goes wrong here is released again.
local function Hold(list, wave)
  if failed then return end
  list.faTurn, list.faWave = Weight(list), wave
  wave.left = wave.left + list.faTurn
  held, totals.delayed = held + 1, totals.delayed + 1
  Join(ALL, list)
  if list.faSoon then Join(Member(list.faUnit) and MEMBERS or AHEAD, list) end
  list.faSoon = nil
  local marked = pcall(list.faRebuild, list)
  -- Gone already: something in that call asked for it right away.
  if marked and not list.faTurn then return end
  if not (marked and pcall(list.SetOnUpdateMode, list, WAIT)) then failed, tries = true, TRIES end
end

local function Early(list, lane)
  Join(lane, list)
  totals.early = totals.early + 1
end

-- A waiting list with a new aura goes ahead of the others, within the same
-- amount of work per frame.
local function Hurry(unit)
  local lists = units[unit]
  if not lists then return end
  local lane = Member(unit) and MEMBERS or AHEAD
  for list in pairs(lists) do
    if list.faTurn and not list.faLane then Sort(list, 1) end
  end
  EachRow(Early, lane)
end

-- Lists the client rebuilds for this event: shown, and filtering by spell.
-- One with something new to show, or released a moment ago, is left alone. The
-- client does not say whether it has run yet. If the addon changed many lists
-- just before, the rest of those wait too, ahead of the others. A change made
-- late in a long frame is still recent in the next one.
local function Collect(unit)
  local total, now, recently = 0, GetTime(), RECENT + (GetTickTime and GetTickTime() or 0)
  for _, heads in ipairs(rows) do wipe(heads) end
  if spentAt ~= now then spent, spentAt = 0, now end
  for list in pairs(unit == "player" and live or units[unit] or {}) do
    if live[list] and not list.faTurn and (list.faSpells or 0) > 0 then
      local ok, visible = pcall(list.IsVisible, list)
      if ok and not Secret(visible) and visible then
        local weight = Weight(list)
        local recent = list.faChanged and now - list.faChanged <= recently
        if list.faChanged == now or recent and spent + weight <= 3 * BUDGET
          or running and list.faGone and serial <= list.faGone or owed[list] then
          spent = spent + weight
        else
          total = total + weight
          list.faSoon = recent or nil
          Sort(list, list.faUnit == "player" and 1 or Member(list.faUnit) and 3 or 2)
        end
      end
    end
  end
  return total
end

local function OnEvent(_, event, unit)
  if event == "UNIT_AURA" then
    if Secret(unit) or type(unit) ~= "string" then return end
    touched[unit] = GetTime()
    if held > 0 then Hurry(unit) end
    return
  elseif event == "PLAYER_REGEN_ENABLED" or event == "PLAYER_ENTERING_WORLD" then
    for list in pairs(owed) do Resume(list) end
    return
  elseif event == "PLAYER_LEAVING_WORLD" then
    if held > 0 then Drain() end
    return
  end
  if Off() or Secret(unit) or type(unit) ~= "string" then return end
  if unit ~= "player" and not Member(unit) then return end
  local total, now = Collect(unit), GetTime()
  -- A little work needs no turns. Many members can report in one frame.
  if total == 0 or held == 0 and spent + total <= BUDGET then
    spent = spent + total
    return
  end
  if held > 0 then totals.overlap = totals.overlap + 1 else totals.waves = totals.waves + 1 end
  -- The way out comes first.
  Run(true)
  local wave = waves[#waves]
  if not wave or wave.at ~= now then
    wave = {at = now, due = clock + LIMIT, left = 0}
    waves[#waves + 1] = wave
  end
  EachRow(Hold, wave)
  -- An aura that changed just before this event, in the same frame, is among
  -- the work these lists now wait with.
  for changed, at in pairs(touched) do
    if at == now then Hurry(changed) end
  end
end

-- What the addon told a list, kept once the client took it: which filters are
-- on, and which of those name spells. Only those are rebuilt for the events.
local function Note(list, slot, key, on, spells)
  local known = slot and "faSlots" or "faGroups"
  local filters = list[known]
  if not filters then filters = {}; list[known] = filters end
  local old = filters[key] or 0
  if on == nil then on = old % 2 == 1 end
  if spells == nil then spells = old >= 2 end
  filters[key] = (on and 1 or 0) + (spells and 2 or 0)
  list.faOn = (list.faOn or 0) - old % 2 + (on and 1 or 0)
  list.faSpells = (list.faSpells or 0) - (old == 3 and 1 or 0) + (on and spells and 1 or 0)
end

local function BySpell(filters)
  return type(filters) == "table" and (filters.includeSpellIDs ~= nil or filters.excludeSpellIDs ~= nil)
end

local after = {
  SetEnabled = function(list, enabled) live[list] = enabled and true or nil end,
  SetUnit = function(list, unit)
    if list.faUnit and units[list.faUnit] then units[list.faUnit][list] = nil end
    list.faUnit, list.faRow = not Secret(unit) and type(unit) == "string" and unit or nil, nil
    if not list.faUnit then return end
    local lists = units[list.faUnit]
    if not lists then lists = setmetatable({}, {__mode = "k"}); units[list.faUnit] = lists end
    lists[list] = true
  end,
  AddAuraGroup = function(list, key, _, options) Note(list, false, key, true, BySpell(options and options.candidateFilters)) end,
  AddAuraSlot = function(list, key, _, options) Note(list, true, key, true, BySpell(options and options.candidateFilters)) end,
  SetAuraGroupCandidateFilters = function(list, key, filters) Note(list, false, key, nil, BySpell(filters)) end,
  SetAuraSlotCandidateFilters = function(list, key, filters) Note(list, true, key, nil, BySpell(filters)) end,
  SetAuraGroupEnabled = function(list, key, enabled) Note(list, false, key, enabled and true or false) end,
  SetAuraSlotEnabled = function(list, key, enabled) Note(list, true, key, enabled and true or false) end,
}
local changes = {"SetEnabled", "SetUnit", "UpdateAllAuras", "AddAuraGroup", "AddAuraSlot",
  "SetAuraGroupCandidateFilters", "SetAuraSlotCandidateFilters", "SetAuraGroupEnabled", "SetAuraSlotEnabled",
  "SetAuraGroupFilterString", "SetAuraSlotFilterString", "SetAuraGroupSortMethod", "SetAuraSlotSortMethod",
  "SetAuraGroupMaxFrameCount", "SetAuraGroupLayout", "SetFlowLayoutAxis", "SetFlowLayoutAnchorPoint",
  "SetFlowLayoutGrowthDirection", "SetFlowLayoutPadding", "SetFlowLayoutMaximumLineSize",
  "AddItemEnchantment", "SetItemEnchantmentEnabled", "SetItemEnchantmentSortMethod", "SetItemEnchantmentLayout"}

-- Something new to show does not wait.
local function Changed(list)
  list.faChanged = GetTime()
  if list.faTurn then Go(list) elseif owed[list] then Resume(list) end
end

local function Finish(note, list, a, b, c, ...)
  if note then note(list, a, b, c) end
  return ...
end

-- One function for all lists, not one per list.
local shared = {}
local function Notify(name, original)
  local entry = shared[name]
  if not entry or entry.original ~= original then
    local note = after[name]
    entry = {original = original, call = function(list, a, b, c, ...)
      Changed(list)
      return Finish(note, list, a, b, c, original(list, a, b, c, ...))
    end}
    shared[name] = entry
  end
  return entry.call
end

-- Called for every list the addon makes.
function Display.TrackTurns(list)
  if not WAIT or not list.SetOnUpdateMode or list.faRebuild then return end
  list.faRebuild = list.UpdateAllAuras
  for _, name in ipairs(changes) do
    if list[name] then list[name] = Notify(name, list[name]) end
  end
  if not frame then
    frame = CreateFrame("Frame")
    Private.frames["Aura List Turns"] = frame
    frame:SetScript("OnEvent", Private.ProfiledEvent("aura (modern) - turns", OnEvent))
    for _, event in ipairs({"UNIT_AURA", "UNIT_FLAGS", "UNIT_FACTION", "PLAYER_REGEN_ENABLED",
        "PLAYER_LEAVING_WORLD", "PLAYER_ENTERING_WORLD"}) do
      frame:RegisterEvent(event)
    end
  end
end

-- The capture, the load queue and /fa exittrace paceon, paceoff and paceinfo.
local function Owed()
  local count = 0
  for _ in pairs(owed) do count = count + 1 end
  return count
end

function Private.TrackerPaceReturning()
  return held > 0 or lastGo == GetTime()
end

function Private.TrackerPaceSnapshot()
  local t = {on = not Off(), failed = failed, pending = held, owed = Owed()}
  for key, value in pairs(totals) do t[key] = value end
  return t
end

function Display.TrackerPaceBusy()
  return not Off()
end

function WeakAuras.TrackerPace(mode)
  if mode == "off" or mode == "on" then
    if Private.db then Private.db.disableTrackerPacing = mode == "off" or nil end
    totals.generation = totals.generation + 1
    if mode == "off" and held > 0 then Drain() end
    for list in pairs(owed) do Resume(list) end
    if mode == "on" and not next(owed) then failed, warned = false, false end
  end
  if not WAIT then return "Aura list pacing unavailable | the client has no OnUpdate modes" end
  local lists, count = 0, Owed()
  for _ in pairs(live) do lists = lists + 1 end
  return ("Aura list pacing %s | %d lists, %d waiting%s | waves %d, delayed %d, early %d, overlapping %d, refused %d"):format(
    failed and "STOPPED" or Off() and "off | saved for all characters" or "ON", lists, held,
    count > 0 and (" | %d could not resume, /reload outside combat"):format(count) or "",
    totals.waves, totals.delayed, totals.early, totals.overlap, totals.refused)
end
