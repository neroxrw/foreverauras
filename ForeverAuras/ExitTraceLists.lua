-- Only registrations on hosts in Modern's existing trackedContainers set.
-- Grids, unit glows, linked text, CDM timer slots and custom overlays allocate
-- their own hosts outside that registry. No per-host state is added here.
if not WeakAuras.IsLibsOK() then return end
local _, Private = ...

local function classify(registered, ...)
  if issecretvalue(registered) or type(registered) ~= "boolean" then return "unknown" end
  if not registered then return "unregistered" end
  local n = select("#", ...)
  local hasUnit, hasPlayer = false, false
  for i = 1, n do
    local unit = select(i, ...)
    if issecretvalue(unit) then
      return "unknown"
    elseif type(unit) == "string" then
      if unit == "player" then hasPlayer = true end
      hasUnit = true
    elseif unit ~= nil then
      return "unknown"
    end
  end
  if hasPlayer then return "player" end
  return hasUnit and "otherUnits" or "noUnits"
end

local function registration(host)
  return classify(host:IsEventRegistered("UNIT_FLAGS"))
end

function Private.ExitTracePlayerLists()
  local tracked = Private.BlizzardAuraDisplay and Private.BlizzardAuraDisplay.trackedContainers
  local counts = {available = tracked ~= nil, hosts = 0, player = 0, otherUnits = 0, noUnits = 0, unknown = 0, unregistered = 0}
  if tracked then
    for host in pairs(tracked) do
      local ok, key = pcall(registration, host)
      if not ok then key = "unknown" end
      counts.hosts = counts.hosts + 1
      counts[key] = counts[key] + 1
    end
  end
  return counts
end

-- This one-shot inventory reads the settings FA recorded on its own containers.
-- Neither a native registration nor the completion of a refresh is observable here.
local function ownedHostInfo(host)
  local enabled, pending = host.faEnabled, host.faPending
  if issecretvalue(enabled) or issecretvalue(pending) then return "unknown" end
  if pending ~= nil then return "pending" end
  if enabled == false then return "disabled" end
  if enabled ~= true then return "unknown" end
  local owner, role = host.faOwnerId, host.faRole
  if issecretvalue(owner) or type(owner) ~= "string" then owner = "(unassigned)" end
  if issecretvalue(role) or type(role) ~= "string" then role = "(unspecified)" end
  return "enabled", owner, role
end

-- The hitch recorder counts accepted FA settings, not native subscriptions
-- or completed refreshes. Keep the live index separate from both snapshots.
local numberedUnits = {raid=40, raidpet=40, party=4, partypet=4, arena=5,
  arenapet=5, nameplate=100, boss=10}
local fixedUnits = {player=true, pet=true, vehicle=true, target=true, focus=true,
  mouseover=true, targettarget=true, focustarget=true, pettarget=true}
local function publicToken(host)
  if host.IsForbidden and host:IsForbidden() then return "unknown" end
  if not host.GetUnit then return "unknown" end
  local unit = host:GetUnit()
  if issecretvalue(unit) or type(unit) ~= "string" then return "unknown" end
  if fixedUnits[unit] then return unit end
  local family, index = unit:match("^([a-z]+)([1-9]%d?%d?)$")
  if family and numberedUnits[family] and tonumber(index) <= numberedUnits[family] then return unit end
  return "other"
end

local function readerUnit(host)
  local ok, unit = pcall(publicToken, host)
  return ok and unit or "unknown"
end

local function inventory(live)
  local hosts = Private.BlizzardAuraDisplay and Private.BlizzardAuraDisplay.trackedContainers
  if not hosts then return end
  local result = {enabled=0, disabled=0, pending=0, unknown=0, byUnit={}}
  for host in pairs(hosts) do
    local ok, state = pcall(ownedHostInfo, host)
    if not ok then state = "unknown" end
    result[state] = result[state] + 1
    if state == "enabled" then
      local unit = readerUnit(host)
      result.byUnit[unit] = (result.byUnit[unit] or 0) + 1
      if live then live[host] = unit end
    end
  end
  return result
end

-- Only the existing SetEnabled recorder path touches this index. Remove
-- pending writes before calling the client. A refused write stays pending.
function Private.BeginHitchReaders()
  local live = setmetatable({}, {__mode="k"})
  local start = inventory(live)
  if not start then return end
  local counts = {enabled=start.enabled, byUnit={}}
  for unit, n in pairs(start.byUnit) do counts.byUnit[unit] = n end
  Private.HitchReaderWrite = function(host, enabled)
    local old = live[host]
    if old then
      counts.enabled = counts.enabled - 1
      counts.byUnit[old] = counts.byUnit[old] - 1
      live[host] = nil
    end
    if enabled then
      local unit = readerUnit(host)
      live[host] = unit
      counts.enabled = counts.enabled + 1
      counts.byUnit[unit] = (counts.byUnit[unit] or 0) + 1
    end
  end
  return start, counts
end

function Private.EndHitchReaders(counts)
  Private.HitchReaderWrite = nil
  local finish = inventory()
  if not finish or not counts then return finish end
  local aligned = finish.enabled == counts.enabled
  for unit, n in pairs(counts.byUnit) do
    if (finish.byUnit[unit] or 0) ~= n then aligned = false end
  end
  return finish, aligned
end

-- One registration snapshot after compact recording has ended. The
-- client's unit list can be missing or restricted. Neither is proof
-- of a player subscription. Save only fixed categories. Never keep
-- identities, arbitrary labels, exact unit tokens or frames.
local selfRoles = {main="main", measure="measure", presence="presence", missing="missing",
  ["shared reminders"]="shared", ["shared row"]="shared", ["pet row"]="shared",
  ["shared grid"]="shared", ["shared group clones"]="shared", ["shared measure"]="shared",
  ["shared popup"]="shared", ["remaining timers"]="shared", ["paired reminders"]="shared", ["missing strip"]="shared"}
local function compactStatus(host)
  if host.IsForbidden and host:IsForbidden() then return "unknown" end
  if not host.IsEventRegistered then return "unknown" end
  return registration(host)
end
function Private.CompactFlagBindings()
  local hosts = Private.BlizzardAuraDisplay and Private.BlizzardAuraDisplay.trackedContainers
  if not hosts then return end
  local t = {enabled=0,player=0,otherUnits=0,noUnits=0,unknown=0,unregistered=0,
    self=0,target=0,raid=0,other=0,clones=0,playerRoles={}}
  for host in pairs(hosts) do
    local usable, state, _, role = pcall(ownedHostInfo, host)
    if usable and state == "enabled" then
      t.enabled = t.enabled + 1
      local ok, status = pcall(compactStatus, host)
      if not ok then status = "unknown" end
      t[status] = t[status] + 1
      local unit = readerUnit(host)
      if unit == "player" then
        local key = selfRoles[role] or "other"
        local a = t.playerRoles[key]
        if not a then a = {count=0,confirmed=0,unverified=0}; t.playerRoles[key]=a end
        a.count = a.count+1
        if status == "player" then a.confirmed = a.confirmed+1
        elseif status == "unknown" or status == "noUnits" then a.unverified = a.unverified+1 end
      end
      if status == "player" then
        local key = unit == "player" and "self" or unit == "target" and "target" or unit:match("^raid%d+$") and "raid" or "other"
        t[key] = t[key]+1
        if role == "shared group clones" or role == "group clones" then t.clones = t.clones+1 end
      end
    end
  end
  WeakAuras.prettyPrint(("Player flags at stop | %d/%d enabled lists confirmed (self %d target %d raid %d other %d, including %d group clones) | unspecified %d unknown %d")
    :format(t.player,t.enabled,t.self,t.target,t.raid,t.other,t.clones,t.noUnits,t.unknown))
  local function count(key)
    return t.playerRoles[key] and t.playerRoles[key].count or 0
  end
  WeakAuras.prettyPrint(("Enabled on self by role | main %d measure %d presence %d missing %d shared %d other %d")
    :format(count("main"),count("measure"),count("presence"),count("missing"),count("shared"),count("other")))
  return t
end

function Private.PrintHitchReaders(result)
  local start, finish = result.startReaders, result.stopReaders
  if not start or not finish then return end
  local keys = {}
  for unit in pairs(finish.byUnit) do keys[#keys+1] = unit end
  for unit in pairs(start.byUnit) do
    if not finish.byUnit[unit] then keys[#keys+1] = unit end
  end
  table.sort(keys)
  WeakAuras.prettyPrint(("Tracked Modern lists, start > stop | enabled %d > %d, disabled %d > %d, pending %d > %d, unknown %d > %d")
    :format(start.enabled,finish.enabled,start.disabled,finish.disabled,start.pending,finish.pending,start.unknown,finish.unknown))
  local line = ""
  for i, unit in ipairs(keys) do
    local a, b = start.byUnit[unit] or 0, finish.byUnit[unit] or 0
    local part = unit .. " " .. (a == b and b or a .. ">" .. b)
    if #line > 160 then WeakAuras.prettyPrint("Enabled | " .. line); line = "" end
    line = line == "" and part or line .. ", " .. part
  end
  if line ~= "" then WeakAuras.prettyPrint("Enabled | " .. line) end
  if result.readersAligned == false then
    WeakAuras.prettyPrint("Reader totals differed at stop. Treat the interval counts as estimates.")
  end
end

-- Once at capture stop, outside all recorded intervals. Only inspect the
-- same owned fields as /fa exittrace hosts. Count enabled lists across
-- all clone rows, including those using the ordinary fallback.
function Private.PrintHitchCloneCounts()
  local hosts = Private.BlizzardAuraDisplay and Private.BlizzardAuraDisplay.trackedContainers
  if not hosts then return end
  local shared, separate, pending, unknown = 0, 0, 0, 0
  for host in pairs(hosts) do
    local ok, state, _, role = pcall(ownedHostInfo, host)
    if not ok or state == "unknown" then unknown = unknown + 1
    elseif state == "pending" then pending = pending + 1
    elseif state == "enabled" then
      if role == "shared group clones" then shared = shared + 1
      elseif role == "group clones" then separate = separate + 1 end
    end
  end
  WeakAuras.prettyPrint(("At capture stop | enabled group clone readers %d shared, %d separate | all tracked lists %d pending, %d unknown")
    :format(shared, separate, pending, unknown))
end

function Private.ExitTraceHostReport()
  local display = Private.BlizzardAuraDisplay
  local hosts = display and display.trackedContainers
  if not hosts then WeakAuras.prettyPrint("Modern host inventory unavailable."); return end
  local r = {enabled=0,disabled=0,pending=0,unknown=0,byOwner={}}
  for host in pairs(hosts) do
    local ok, state, owner, role = pcall(ownedHostInfo, host)
    if not ok then state = "unknown" end
    r[state] = r[state] + 1
    if state == "enabled" then
      local group = r.byOwner[owner]
      if not group then group = {count=0,roles={}}; r.byOwner[owner] = group end
      group.count = group.count + 1
      group.roles[role] = (group.roles[role] or 0) + 1
    end
  end
  ForeverAurasSaved.exitTraceHostReport = r
  local names = {}
  for name in pairs(r.byOwner) do names[#names+1] = name end
  table.sort(names,function(a,b)
    local x,y=r.byOwner[a].count,r.byOwner[b].count
    if x == y then return a < b end
    return x > y
  end)
  WeakAuras.prettyPrint(("FA tracked Modern lists now: %d enabled, %d disabled, %d pending, %d unknown; %d enabled owners")
    :format(r.enabled,r.disabled,r.pending,r.unknown,#names))
  for i=1,math.min(8,#names) do
    local name=names[i]
    local group=r.byOwner[name]
    local roles={}
    for role, count in pairs(group.roles) do roles[#roles+1] = role.." x"..count end
    table.sort(roles)
    WeakAuras.prettyPrint(("  %d  %s  (%s)"):format(group.count,name,table.concat(roles,", ")))
  end
end
