-- Combat transition recorder. Only the slash command installs the observer and timing hooks.
if not WeakAuras.IsLibsOK() then return end
local addon, Private = ...
local precise = GetTimePreciseSec
local clock = precise and function() return precise() * 1000 end or debugprofilestop
local say = WeakAuras.prettyPrint
local isSecret = issecretvalue or function() return false end
local observer, run, window, activeMode
local entry = {name="entry", label="Entry", command="entrytrace", event="PLAYER_REGEN_DISABLED",
  saved="entryTraceReport", windows="entries", near="entryFrames"}
local exit = {name="exit", label="Exit", command="exittrace", event="PLAYER_REGEN_ENABLED",
  saved="exitTraceReport", windows="exits", near="exitFrames"}
local savedHooks = {}
local stack, depth = {}, 0
local roots, nodes, touched, actions
local nodeCount, newPaths, seq, covered, broken, lastClock, lastHeap, lastProbe
local marked, discardBoundary, waitingCPU
local flags, faction, auras, flagsBefore
local plateUnits, plateBindings
local flagHandlerCalls, flagHandlerHeap
local roster, roles, rosterBefore, rolesBefore, rosterBatches
local slotObservers, partyFlags, raidFlags, partyBefore, raidBefore
local function partyDelivery() partyFlags = partyFlags + 1 end
local function raidDelivery() raidFlags = raidFlags + 1 end
-- Validate our own registrations once at arm. A successful call can still
-- leave an unreadable or shorter-than-requested list of tokens.
local function exactFlagFilter(a, b, registered, ...)
  if isSecret(registered) or registered ~= true then return false end
  local sawA, sawB = false, false
  for i = 1, select("#", ...) do
    local token = select(i, ...)
    if isSecret(token) then return false end
    if token ~= nil then
      if token == a and not sawA then sawA = true
      elseif token == b and not sawB then sawB = true
      else return false end
    end
  end
  return sawA and (not b or sawB)
end
local function readFlagFilter(frame, a, b)
  return exactFlagFilter(a, b, frame:IsEventRegistered("UNIT_FLAGS"))
end
local function armSlotFlags()
  local coverage = {party=0, raid=0}
  slotObservers = slotObservers or {}
  for i = 1, 22 do
    local frame = slotObservers[i]
    if not frame then frame = CreateFrame("Frame"); slotObservers[i] = frame end
    local group, n = i <= 2 and "party" or "raid", i <= 2 and 2*i or 2*(i-2)
    local a, b = group .. (n-1), group .. n
    local ok, receipt = pcall(frame.RegisterUnitEvent, frame, "UNIT_FLAGS", a, b)
    local verified, exact
    if ok and (isSecret(receipt) or receipt ~= false) then
      verified, exact = pcall(readFlagFilter, frame, a, b)
    end
    if verified and exact then
      coverage[group] = coverage[group] + 2
      frame:SetScript("OnEvent", group == "party" and partyDelivery or raidDelivery)
    else
      frame:UnregisterAllEvents()
    end
  end
  return coverage
end
local batchSource = {
  ["BlizzardAuraDisplay OnEvent PLAYER_REGEN_DISABLED"] = "entry",
  ["BlizzardAuraDisplay OnEvent PLAYER_REGEN_ENABLED"] = "exit",
  ["BlizzardAuraDisplay OnEvent ADDON_RESTRICTION_STATE_CHANGED"] = "restriction",
  ["BlizzardAuraDisplay timer"] = "timer",
}
local OTHER = "(additional paths)"
local LIMIT, MAX_WINDOWS, MAX_ROWS = 12000, 5, 6
local function isFlagHandler(kind, id)
  return kind == "handler" and type(id) == "string" and id:find(" OnEvent UNIT_FLAGS$") ~= nil
end
local function newNode(kind, id, parent)
  return {kind=kind, id=id, parent=parent, children={}, flagHandler=not parent and isFlagHandler(kind, id) or nil}
end
local overflow

-- A path identifies both who called and what ran. Numbers are reset lazily per interval.
function Private.ExitTraceBegin(kind, id)
  if not run then return end
  if isSecret(id) then id = "(unreadable)" end
  id = id or "(unknown)"
  local parent = depth > 0 and stack[depth].node
  local children = parent and parent.children or roots
  local group = children[kind]
  local node = group and group[id]
  if not node then
    if nodeCount < LIMIT then
      group = group or {}
      children[kind] = group
      node = newNode(kind, id, parent)
      group[id] = node
      nodeCount = nodeCount + 1
      newPaths = newPaths + 1
    else
      node = overflow
      run.capped = true
    end
  end
  depth = depth + 1
  local span = stack[depth]
  if not span then span = {}; stack[depth] = span end
  span.node, span.kind, span.id, span.child, span.stop = node, kind, id, 0, nil
  -- Only sample the heap in outer callbacks around a drop. The client can
  -- collect inside a callback; this is a net change, never an allocation bill.
  -- A flags handler can finish before our frame receives the combat event.
  span.flagHandler = depth == 1 and (node.flagHandler or node == overflow and isFlagHandler(kind, id))
  if depth == 1 and (span.flagHandler or window or marked or
      (kind == "handler" and type(id) == "string" and id:find(activeMode.event, 1, true))) then
    span.heap = collectgarbage("count")
  else
    span.heap = nil
  end
  span.start = clock()
  return depth
end

local function closeSpan(token, now)
  local span = stack[token]
  local occupied = math.max(0, now - span.start)
  local elapsed = span.stop and math.max(0, span.stop - span.start) or occupied
  -- Only a nonempty FlushRaidFrameRoster enters this existing scope. Count its
  -- direct caller, even if the recorder's path table is full or the work is
  -- too small to rank. An unrelated scope in the same interval is not a caller.
  if span.kind == "system" and span.id == "aura (modern) - raid frame roster" then
    local p = stack[token - 1]
    local source = (p and not p.stop and p.kind == "handler" and batchSource[p.id]) or "other"
    local b = rosterBatches[source]
    if not b then b = {}; rosterBatches[source] = b end
    if b.seq ~= seq then b.seq, b.calls, b.ms = seq, 0, 0 end
    b.calls, b.ms = b.calls + 1, b.ms + elapsed
  end
  local n = span.node
  if n.seq ~= seq then
    n.seq, n.self, n.total, n.calls, n.heap = seq, 0, 0, 0, 0
    touched[#touched + 1] = n
  end
  n.calls, n.total = n.calls + 1, n.total + elapsed
  n.self = n.self + (span.stop and span.selfAtStop or math.max(0, elapsed - span.child))
  if span.heap then
    local delta = collectgarbage("count") - span.heap
    n.heap = n.heap + delta
    if span.flagHandler then
      flagHandlerCalls = flagHandlerCalls + 1
      flagHandlerHeap = flagHandlerHeap + delta
    end
  end
  depth = token - 1
  if depth > 0 then
    stack[depth].child = stack[depth].child + occupied
  else
    covered = covered + occupied
  end
end
function Private.ExitTraceEnd(token)
  if not run or not token or token < 1 or token > depth then return end
  local now = clock()
  if depth ~= token then broken = true end
  closeSpan(token, now)
  while depth > 0 and stack[depth].stop do closeSpan(depth, now) end
end

local function closeNamed(kind, id)
  if isSecret(id) then id = "(unreadable)" end
  for i = depth, 1, -1 do
    local s = stack[i]
    if not s.stop and s.kind == kind and s.id == id then
      if i == depth then
        Private.ExitTraceEnd(i)
      else
        -- Dynamic groups end their system marker before their aura marker.
        -- Close the named interval now and let the overlapping child finish.
        s.stop = clock()
        s.selfAtStop = math.max(0, stack[i+1].start - s.start - s.child)
      end
      return
    end
  end
  -- Profiling may have started in the middle of a callback.
end

function Private.ExitTraceAction(action, id)
  if not run or isSecret(id) or not id then return end
  local group = actions[action]
  if not group then group = {}; actions[action] = group end
  group[id] = (group[id] or 0) + 1
end

local function order(a, b)
  if a.self ~= b.self then return a.self > b.self end
  return a.total > b.total
end
local function ranked(list, n)
  local i = #list + 1
  while i > 1 and order(n, list[i-1]) do i = i - 1 end
  if i <= MAX_ROWS then
    for j = math.min(#list + 1, MAX_ROWS), i + 1, -1 do list[j] = list[j-1] end
    list[i] = n
  end
end
local function path(n)
  local parts = {}
  while n do
    table.insert(parts, 1, n.kind .. " " .. tostring(n.id))
    n = n.parent
  end
  return table.concat(parts, " > ")
end
local function snapshot(wall, heap, offset)
  local f = {offset=offset, wall=wall, heap=heap, covered=covered, priorProbe=lastProbe,
    flagHandlerCalls=flagHandlerCalls, flagHandlerHeap=flagHandlerHeap,
    plateUnits=plateUnits, plateBindings=plateBindings,
    partial=broken, rows={}, actions={}, flags=flags, flagsBefore=flagsBefore, faction=faction, auras=auras,
    newPaths=newPaths, roster=roster, roles=roles, rosterBefore=rosterBefore, rolesBefore=rolesBefore,
    partyFlags=partyFlags, raidFlags=raidFlags, partyBefore=partyBefore, raidBefore=raidBefore}
  for source, b in pairs(rosterBatches) do
    if b.seq == seq then
      f.rosterBatches = f.rosterBatches or {}
      f.rosterBatches[source] = {calls=b.calls, ms=b.ms}
    end
  end
  local top = {}
  local heapLeader, outer
  local categories, loadTime = {}, 0
  for _, n in ipairs(touched) do
    ranked(top, n)
    if n.heap > 0 and (not heapLeader or n.heap > heapLeader.heap) then heapLeader = n end
    if not n.parent and (not outer or n.total > outer.total) then outer = n end
    categories[n.kind] = (categories[n.kind] or 0) + n.self
    if n.kind == "load scan" then
      local parent = n.parent
      while parent and parent.kind ~= "load scan" do parent = parent.parent end
      if not parent then loadTime = loadTime + n.total end
    end
  end
  f.categorySelf, f.loadScan = categories, loadTime
  if outer then f.outer = {path=path(outer), total=outer.total} end
  if heapLeader then f.heapScope = {path=path(heapLeader), net=heapLeader.heap} end
  for i, n in ipairs(top) do
    f.rows[i] = {path=path(n), self=n.self, total=n.total, calls=n.calls}
  end
  for action, group in pairs(actions) do
    if next(group) then
      local copy = {}
      for id, count in pairs(group) do copy[id] = count end
      f.actions[action] = copy
    end
  end
  return f
end
local function finishWindow()
  if window and window.edge then
    local windows = run[activeMode.windows]
    if #windows == MAX_WINDOWS then table.remove(windows, 1) end
    windows[#windows+1] = window
  end
  window = nil
end
local function event(_, e)
  if e == "UNIT_FLAGS" then
    if flags == 0 and Private.TracePlateCounts and run.slotFlagsCoverage.player == 1 then
      plateUnits, plateBindings = Private.TracePlateCounts()
    end
    flags = flags + 1
  elseif e == "UNIT_FACTION" then faction = faction + 1
  elseif e == "UNIT_AURA" then auras = auras + 1
  elseif e == "GROUP_ROSTER_UPDATE" then roster = roster + 1
  elseif e == "PLAYER_ROLES_ASSIGNED" then roles = roles + 1
  elseif e == activeMode.event then
    marked = true
  elseif e == "PLAYER_REGEN_ENABLED" or e == "PLAYER_REGEN_DISABLED" then
    if activeMode == entry and marked then run.interrupted = run.interrupted + 1 end
    finishWindow()
    marked = false
    discardBoundary = true
  else
    if window or marked then run.interrupted = run.interrupted + 1 end
    window, waitingCPU, marked = nil, nil, false
    discardBoundary = true
  end
end
local function clientMetric(name, metric)
  local ok, value = pcall(C_AddOnProfiler.GetAddOnMetric, name, metric)
  if ok and not isSecret(value) and type(value) == "number" then return value end
end
local function boundary()
  local now = clock()
  local heap = collectgarbage("count")
  if waitingCPU then
    local metric = Enum and Enum.AddOnProfilerMetric
    if metric and C_AddOnProfiler and C_AddOnProfiler.GetAddOnMetric and
        (not C_AddOnProfiler.IsEnabled or C_AddOnProfiler.IsEnabled()) then
      waitingCPU.nextCPU = clientMetric(addon, metric.LastTime)
      waitingCPU.nextContainerCPU = clientMetric("Blizzard_AuraContainer", metric.LastTime)
    end
    waitingCPU = nil
  end
  if depth > 0 then broken = true; depth = 0 end
  if lastClock and not discardBoundary then
    if marked then
      finishWindow()
      window = {start=now, index=0}
    end
    local comparison = (window and run[activeMode.near] or run.otherFrames)[flags > 0 and 1 or 2]
    comparison.total = comparison.total + 1
    if now - lastClock >= 25 then comparison.slow = comparison.slow + 1 end
    if heap - lastHeap >= 1024 then comparison.rises = comparison.rises + 1 end
    if window then
      local wall, delta = now - lastClock, heap - lastHeap
      -- Keep the old flags summary even when the first following frame is quiet.
      if window.index == 1 and window.edge then
        window.edge.flagsAfter, window.edge.partyAfter, window.edge.raidAfter = flags, partyFlags, raidFlags
      end
      local worstWall = not window.worst or wall > window.worst.wall
      local worstFA = not window.hot or covered > window.hot.covered
      local following = activeMode == entry and window.index == 1
      if following or worstWall or worstFA then
        local f = snapshot(wall, delta, window.index)
        if not window.edge then
          window.edge = f
          if activeMode == entry and Private.SharedPlayerGridCounts then
            f.playerGrids = Private.SharedPlayerGridCounts()
          end
        end
        if following then window.following = f end
        if worstWall then window.worst = f end
        if worstFA then window.hot = f end
        waitingCPU = f
      end
      window.index = window.index + 1
      if now - window.start >= 1000 then finishWindow() end
    elseif flags > 0 then
      local wall = now - lastClock
      if not run.flagControl or wall > run.flagControl.wall then
        run.flagControl = snapshot(wall, heap - lastHeap, 0)
        waitingCPU = run.flagControl
      end
    elseif partyFlags > 0 or raidFlags > 0 then
      local wall = now - lastClock
      if not run.slotControl or wall > run.slotControl.wall then
        run.slotControl = snapshot(wall, heap - lastHeap, 0)
        waitingCPU = run.slotControl
      end
    end
  elseif marked then
    run.interrupted = run.interrupted + 1
  end
  -- A partial interval (arm, loading, re-pull) is not evidence about the
  -- previous complete interval. Preserve a genuine zero separately.
  if lastClock and not discardBoundary then
    flagsBefore, rosterBefore, rolesBefore, partyBefore, raidBefore = flags, roster, roles, partyFlags, raidFlags
  else flagsBefore, rosterBefore, rolesBefore, partyBefore, raidBefore = nil, nil, nil, nil, nil end
  partyFlags, raidFlags = 0, 0
  roster, roles = 0, 0
  marked, discardBoundary = false, false
  plateUnits, plateBindings = nil, nil
  flags, faction, auras = 0, 0, 0
  flagHandlerCalls, flagHandlerHeap = 0, 0
  seq, covered, broken, newPaths = seq + 1, 0, false, 0
  for _, group in pairs(actions) do wipe(group) end
  wipe(touched)
  lastClock, lastHeap = now, heap
  lastProbe = clock() - now
end
local function slotCount(value, coverage, limit)
  if value == nil or coverage == 0 then return "?" end
  return tostring(value) .. (coverage < limit and "+" or "")
end
local function showFrame(label, f, slots, edge)
  say(("%s | %.1f ms interval | %.1f ms timed | %.1f ms outside timed scopes | UI heap %+.0f KB | next FA CPU %s | prior observer %.2f ms%s")
    :format(label, f.wall, f.covered, math.max(0,f.wall-f.covered), f.heap,
      f.nextCPU and ("%.1f ms"):format(f.nextCPU) or "unavailable", f.priorProbe,
      f.partial and " | incomplete scope" or ""))
  local cpu = f.nextContainerCPU and ("%.1f ms"):format(f.nextContainerCPU) or "unavailable"
  if f.flagHandlerCalls and (f.flagHandlerCalls > 0 or (f.flags or 0) > 0) then
    say(("  FA outer UNIT_FLAGS handlers: %d calls, %+.0f KB combined net UI heap during those calls")
      :format(f.flagHandlerCalls, f.flagHandlerHeap))
  end
  if f.plateUnits and f.plateBindings then
    say(("  First player flags | nameplates %d | Modern plate bindings %d"):format(f.plateUnits, f.plateBindings))
  end
  if f.playerGrids then
    local groups = {}
    for id, count in pairs(f.playerGrids) do groups[#groups+1] = id .. " (" .. count .. ")" end
    table.sort(groups)
    say("  Committed personal buff grids at interval end (cells per reader): "
      .. (#groups > 0 and table.concat(groups, ", ") or "none"))
  end
  if slots and f.partyFlags ~= nil then
    say(("  Player events: faction %d, aura %d | next Blizzard_AuraContainer CPU %s | new recorder paths %d")
      :format(f.faction, f.auras, cpu, f.newPaths))
  else
    say(("  Player events: flags %d (prior interval %s), faction %d, aura %d | next Blizzard_AuraContainer CPU %s | new recorder paths %d")
      :format(f.flags, tostring(f.flagsBefore or "?"), f.faction, f.auras, cpu, f.newPaths))
  end
  if f.roster ~= nil then -- Old saved frames did not observe either event.
    say(("  Raw events (current/prior): GROUP_ROSTER_UPDATE %d/%s, PLAYER_ROLES_ASSIGNED %d/%s")
      :format(f.roster, tostring(f.rosterBefore or "?"), f.roles, tostring(f.rolesBefore or "?")))
    if f.rosterBatches then
      for _, source in ipairs({"entry", "exit", "restriction", "timer", "other"}) do
        local b = f.rosterBatches[source]
        if b then
          say(("  Completed Modern raid-frame roster batches | caller %s | %d calls, %.2f ms inclusive")
            :format(source, b.calls, b.ms))
        end
      end
    else say("  Completed Modern raid-frame roster batches: 0") end
  end
  if slots and f.partyFlags ~= nil then
    say(("  UNIT_FLAGS deliveries (this/prior): player %s/%s, party slots %s/%s, raid slots %s/%s")
      :format(slotCount(f.flags, slots.player, 1), slotCount(f.flagsBefore, slots.player, 1),
        slotCount(f.partyFlags, slots.party, 4), slotCount(f.partyBefore, slots.party, 4),
        slotCount(f.raidFlags, slots.raid, 40), slotCount(f.raidBefore, slots.raid, 40)))
    if edge then
      say(("  UNIT_FLAGS deliveries at +1: player %s, party slots %s, raid slots %s")
        :format(slotCount(f.flagsAfter, slots.player, 1), slotCount(f.partyAfter, slots.party, 4),
          slotCount(f.raidAfter, slots.raid, 40)))
    end
  end
  if f.outer then
    say(("  Largest outer scope %.1f ms %s | load scans %.1f ms inclusive"):format(f.outer.total, f.outer.path, f.loadScan))
  end
  for i, row in ipairs(f.rows) do
    if i <= 3 then
      say(("  %.1f ms self (%.1f inclusive, x%d) %s"):format(row.self,row.total,row.calls,row.path))
    end
  end
  if f.heapScope then
    say(("  Largest observed net heap rise inside an outer scope: %+.0f KB during %s"):format(f.heapScope.net, f.heapScope.path))
  end
  for action, group in pairs(f.actions) do
    local ids = {}
    for id, count in pairs(group) do ids[#ids+1] = count > 1 and (id .. " x" .. count) or id end
    table.sort(ids)
    say("  " .. action .. " | " .. table.concat(ids, ", "))
  end
end
local function report(r, mode)
  if not r then say("No combat-" .. mode.name .. " trace saved."); return end
  local windows = r[mode.windows]
  say(("Combat-%s trace %s | %d saved %s | %d interrupted%s"):format(mode.name,r.version,#windows,mode.windows,r.interrupted,
    r.capped and " | path limit reached" or ""))
  local slots = r.slotFlagsCoverage
  if slots then
    say(("  UNIT_FLAGS filters verified at start: player %d/1, party %d/4, raid %d/40. Slots can alias one member. ? = unavailable; + = incomplete coverage."):format(slots.player,slots.party,slots.raid))
  end
  for _, label in ipairs({"start", "stop"}) do
    local c = r[label .. "Lists"]
    if c and c.available then
      say(("  %s: %d tracked Modern hosts, player UNIT_FLAGS explicitly registered on %d, %d other units, %d without unit tokens, %d unreadable, %d unregistered")
        :format(label, c.hosts, c.player, c.otherUnits, c.noUnits, c.unknown, c.unregistered))
    end
  end
  if slots and slots.player == 0 then
    say("  Player filter unverified. Player flags comparison unavailable.")
  else
    for _, key in ipairs({mode.near, "otherFrames"}) do
      local a,b = r[key][1],r[key][2]
      say(("  %s: player flags %d intervals, %d slow, %d grew 1 MiB; no player flags %d intervals, %d slow, %d grew 1 MiB (slow = 25 ms+)")
        :format(key == mode.near and "Near " .. mode.name or "Outside " .. mode.windows,a.total,a.slow,a.rises,b.total,b.slow,b.rises))
    end
  end
  for i, w in ipairs(windows) do
    showFrame(mode.label .. " " .. i .. " +0", w.edge, slots, true)
    local lastShown = 0
    if mode == entry then
      if w.following then
        showFrame("Entry " .. i .. " +1", w.following, slots)
        lastShown = 1
      else say("  +1 unavailable (no complete following interval).") end
    end
    if w.worst.offset > lastShown then
      showFrame("Worst after " .. mode.name .. " " .. i .. " +" .. w.worst.offset .. " frames", w.worst, slots)
    end
    if w.hot.offset > lastShown and w.hot.offset ~= w.worst.offset then
      showFrame("Most timed FA work after " .. mode.name .. " " .. i .. " +" .. w.hot.offset .. " frames", w.hot, slots)
    end
  end
  local playerVerified = not slots or slots.player == 1
  if r.flagControl and playerVerified then
    showFrame("Slowest player flags interval outside " .. mode.name .. " windows", r.flagControl, slots)
  end
  if r.slotControl then
    local qualifier = playerVerified and " with no player-filter delivery" or " (player filter unavailable)"
    showFrame("Slowest slot flags interval outside " .. mode.windows .. qualifier, r.slotControl, slots)
  end
end
local function stop()
  Private.exitTraceActive = false
  observer:SetScript("OnUpdate", nil)
  observer:UnregisterAllEvents()
  for _, frame in ipairs(slotObservers) do
    frame:SetScript("OnEvent", nil)
    frame:UnregisterAllEvents()
  end
  for name, old in pairs(savedHooks) do Private[name] = old end
  wipe(savedHooks)
  Private.exitTraceFrameNames = nil
  if activeMode == entry and marked then run.interrupted = run.interrupted + 1 end
  finishWindow()
  local r, mode = run, activeMode
  r.stopLists = Private.ExitTracePlayerLists()
  run, window, waitingCPU, roots, touched, actions, overflow, rosterBatches = nil,nil,nil,nil,nil,nil,nil,nil
  wipe(stack)
  depth = 0
  activeMode = nil
  ForeverAurasSaved[mode.saved] = r
  report(r, mode)
end
local function start(mode)
  if Private.ExitTraceProfilerBusy() then say("Stop the active or scheduled FA profile before starting the " .. mode.name .. " trace."); return end
  partyFlags, raidFlags, partyBefore, raidBefore = 0, 0, nil, nil
  local slots = armSlotFlags()
  if not observer then observer = CreateFrame("Frame"); observer:SetScript("OnEvent",event) end
  roots, touched, actions = {}, {}, {}
  overflow = newNode("scope",OTHER)
  activeMode = mode
  run = {version=WeakAuras.versionString or addon, [mode.windows]={}, interrupted=0, startLists=Private.ExitTracePlayerLists()}
  run.slotFlagsCoverage = slots
  for _, key in ipairs({mode.near,"otherFrames"}) do
    run[key] = {{total=0,slow=0,rises=0},{total=0,slow=0,rises=0}}
  end
  seq, covered, depth, broken, nodeCount, newPaths = 1, 0, 0, false, 0, 0
  flagHandlerCalls, flagHandlerHeap = 0, 0
  plateUnits, plateBindings = nil, nil
  flags, flagsBefore, faction, auras = 0, nil, 0, 0
  roster, roles, rosterBefore, rolesBefore, rosterBatches = 0, 0, nil, nil, {}
  lastClock, lastHeap, lastProbe, marked, discardBoundary = nil, 0, 0, false, false
  for _, pair in ipairs({{"System","system"},{"Aura","aura"},{"UID","animation"}}) do
    local suffix, kind = pair[1], pair[2]
    local a,b = "StartProfile"..suffix,"StopProfile"..suffix
    savedHooks[a],savedHooks[b] = Private[a],Private[b]
    Private[a] = function(id)
      if suffix == "UID" then id = Private.UIDtoID(id) or id end
      Private.ExitTraceBegin(kind,id)
    end
    Private[b] = function(id)
      if suffix == "UID" then id = Private.UIDtoID(id) or id end
      closeNamed(kind,isSecret(id) and "(unreadable)" or id or "(unknown)")
    end
  end
  local scan = Private.ScanForLoads
  savedHooks.ScanForLoads = scan
  Private.ScanForLoads = function(displays, eventName, ...)
    return Private.ExitTraceCallback("load scan", eventName, scan, displays, eventName, ...)
  end
  Private.exitTraceFrameNames = Private.ExitTraceBuildFrameNames()
  Private.exitTraceActive = true
  for _, e in ipairs({"PLAYER_REGEN_ENABLED","PLAYER_REGEN_DISABLED","PLAYER_LEAVING_WORLD","PLAYER_ENTERING_WORLD",
    "GROUP_ROSTER_UPDATE","PLAYER_ROLES_ASSIGNED"}) do observer:RegisterEvent(e) end
  local registered, receipt = pcall(observer.RegisterUnitEvent, observer, "UNIT_FLAGS", "player")
  local ok, exact
  if registered and (isSecret(receipt) or receipt ~= false) then
    ok, exact = pcall(readFlagFilter, observer, "player")
  end
  slots.player = ok and exact and 1 or 0
  if slots.player == 0 then observer:UnregisterEvent("UNIT_FLAGS") end
  for _, e in ipairs({"UNIT_FACTION","UNIT_AURA"}) do observer:RegisterUnitEvent(e,"player") end
  observer:SetScript("OnUpdate",boundary)
  say("Combat-" .. mode.name .. " trace armed. Play through the hitch, then use /fa " .. mode.command .. " stop between pulls.")
end

-- Temporary, explicitly invoked out-of-combat comparison. Do not install
-- listeners or allocate trial tables at login. No hooks into native code.
local compareFrame, cancelCompare
-- Explicit out-of-combat experiment. No real reader changes unit, filter,
-- enabled state or priority. A single reusable set of blank native slots
-- keeps the fetched union constant while changing candidate fan-out.
local filterBank
-- Only the configured numeric spell IDs, never any visible or hidden aura.
-- Base secrecy is a necessary precondition for a public index. It says
-- nothing about unit access, update delivery or the availability of names.
local function spellMetadata(rows)
  local levels=Enum and Enum.SecrecyLevel
  if not (levels and C_Secrets.GetSpellAuraSecrecy and C_UnitAuras and C_UnitAuras.AuraIsPrivate) then return end
  local seen={}
  local n,always,sometimes,never,unknown,checked=0,0,0,0,0,0
  for _,item in ipairs(rows) do
    for id,selected in pairs(item.row.candidates.includeSpellIDs) do
      if isSecret(id) or isSecret(selected) or type(id)~="number" or selected~=true or checked>=512 then return end
      checked=checked+1
      if not seen[id] then
        seen[id]=true
        n=n+1
        if n>256 then return end
        local ok,base=pcall(C_Secrets.GetSpellAuraSecrecy,id)
        local public,private=pcall(C_UnitAuras.AuraIsPrivate,id)
        if not ok or isSecret(base) or base==nil or not public or isSecret(private) or private~=false then
          unknown=unknown+1
        elseif base==levels.NeverSecret then always=always+1
        elseif base==levels.ContextuallySecret then sometimes=sometimes+1
        elseif base==levels.AlwaysSecret then never=never+1
        else unknown=unknown+1 end
      end
    end
  end
  return ("Configured IDs %d | never secret %d | contextual %d | always secret %d | private or unknown %d"):format(n,always,sometimes,never,unknown)
end
local function startFilterStudy(pool, filters, stable, blocked, rowsToTest)
  local count = #pool
  if not C_Secrets or not C_Secrets.ShouldAurasBeSecret or not CustomAuraContainerAuraProcessingPolicy or filters ~= 8 then
    return say("This comparison needs an eight-filter shared tracker.")
  end
  local ok,metadata=pcall(spellMetadata,rowsToTest)
  say(ok and metadata or "Configured ID metadata unavailable.")
  if not filterBank then
    local root = CreateFrame("Frame")
    root:Hide()
    root:SetAlpha(0)
    root:EnableMouse(false)
    root:SetSize(1,1)
    root:SetPoint("CENTER")
    filterBank = {root=root}
  end
  local bank, root = filterBank, filterBank.root
  if bank.failed then return say("Filter comparison unavailable until reload.") end
  local frame = compareFrame or CreateFrame("Frame")
  compareFrame = frame
  -- Identical HELPFUL enumeration in both passes. Enable two slots
  -- or all eight on the same native hosts, with the same candidate maps.
  -- Empty allowlists mean zero matches, no reading of aura state or widgets.
  local function configure(index, wide, setup)
    local row = bank[index]
    if not row then
      local h = CreateFrame("AuraContainer",nil,root,"CustomAuraContainerTemplate")
      row = {host=h}
      bank[index] = row
      h:SetEnabled(false)
      h:SetSize(1,1)
      h:SetPoint("CENTER")
      h:EnableMouse(false)
      h:SetAuraProcessingPolicy(CustomAuraContainerAuraProcessingPolicy.None)
      for j=1,8 do
        local button = h:AddAuraSlot("Cost"..j,"HELPFUL",{candidateFilters={includeSpellIDs={}},
          initializeFrame=function(b) b:EnableMouse(false) end})
        if isSecret(button) or not button then error("Slot unavailable") end
      end
      row.wide=true
    end
    local h = row.host
    if h:IsForbidden() then error("Host unavailable") end
    if setup then h:SetUnit(pool[index].unit) end
    if row.wide ~= wide then
      for j=3,8 do h:SetAuraSlotEnabled("Cost"..j,wide) end
      row.wide=wide
    end
    if setup then
      h:Show()
      h:SetEnabled(true)
    end
    for j=1,8 do
      local active=h:IsAuraSlotEnabled("Cost"..j)
      if isSecret(active) or active~=(j<=2 or wide) then error("Slot not ready") end
    end
  end
  local wide=false
  local function intact()
    if not stable() then return false end
    for i=1,count do
      local row=bank[i]
      local h=row.host
      if h:IsForbidden() or row.wide~=wide then return false end
      local u,on,visible=h:GetUnit(),h:IsEnabled(),h:IsVisible()
      if isSecret(u) or u~=pool[i].unit or isSecret(on) or on~=true or isSecret(visible) or visible~=true then return false end
    end
    return true
  end
  local function disable(h)
    h:SetEnabled(false)
    local on=h:IsEnabled()
    return not isSecret(on) and on==false
  end
  local function clean()
    local ok=true
    for i=1,#bank do
      local success,off=pcall(disable,bank[i].host)
      if not success or not off then ok=false end
    end
    if not ok then bank.failed=true end
    return ok
  end
  -- Control, narrow, wide, and real refresh. Reverse each ordering
  -- in the following block. Never mix real and artificial requests.
  local order={1,0,3,2, 2,3,0,1, 0,1,2,3, 3,2,1,0, 1,3,0,2, 2,0,3,1}
  local rows, done={},0
  for i,arm in ipairs(order) do rows[i]={arm=arm,i=i,peak=0} end
  local function report()
    say(("Filter study %s | %d members, 2 vs 8 slots | whole UI, paired ms"):format(WeakAuras.versionString or addon,count))
    local function pair(title,a,b)
      local values,earlier,later={},{},{}
      for i=1,done-3,4 do
        local x,y
        for k=i,i+3 do
          local sample=rows[k]
          if sample.arm==a then x=sample elseif sample.arm==b then y=sample end
        end
        if not x.noise and not y.noise then
          local v={wall=x.wall-y.wall,peak=x.peak-y.peak,heap=x.heap-y.heap}
          values[#values+1]=v
          local side=x.i<y.i and earlier or later
          side[#side+1]=v
        end
      end
      if #values<3 or #earlier==0 or #later==0 then
        return say(("%s | too few clean pairs (%d/6)"):format(title,#values))
      end
      local function mid(set,key)
        table.sort(set,function(x,y) return x[key]<y[key] end)
        return (set[math.floor(#set/2)+1][key]+set[math.ceil(#set/2)][key])/2
      end
      say(("%s | %d/6 | window %+.2f | peak %+.2f | heap %+.0f KB | order %+.2f / %+.2f"):format(
        title,#values,mid(values,"wall"),mid(values,"peak"),mid(values,"heap"),mid(earlier,"wall"),mid(later,"wall")))
    end
    pair("Tracker minus idle",3,0)
    pair("Two slots minus idle",1,0)
    pair("Eight slots minus idle",2,0)
    pair("Six extra slots (eight minus two)",2,1)
  end
  local draining
  local function finish(why)
    if cancelCompare~=finish then return end
    frame:SetScript("OnUpdate",nil)
    frame:SetScript("OnEvent",nil)
    frame:UnregisterAllEvents()
    local ok=clean()
    if ok and not why and not draining then
      -- Keep disabled, transparent hosts visible for the client's deferred
      -- cache release. On interruption hide immediately instead.
      draining=2
      frame:SetScript("OnUpdate",function()
        draining=draining-1
        if draining==0 then finish() end
      end)
      return
    end
    cancelCompare=nil
    root:Hide()
    if not ok then return say("Filter study cleanup refused. Reload before continuing.") end
    if why then say("Filter study stopped. "..why) else report() end
  end
  cancelCompare=finish
  local start=clock()
  local nextAt,quiet,noise=start+450,3,false
  local setup,cursor,trial,step,last=true,1
  local function onEvent(_,eventName)
    if eventName=="UNIT_AURA" or eventName=="UNIT_FLAGS" or eventName=="UNIT_FACTION" or eventName=="PLAYER_TARGET_CHANGED" then
      noise=true
    else finish("Combat, zone or group changed.") end
  end
  local function advance()
    if blocked() then return finish("Session interrupted.") end
    local now=clock()
    if now-start>20000 then
      if done>=12 and stable() then return finish() end
      return finish("Too much other activity.")
    end
    if trial then
      step=step+1
      trial.peak=math.max(trial.peak,now-last)
      last=now
      if step<3 then return end
      trial.wall,trial.heap,trial.noise=now-trial.at,collectgarbage("count")-trial.heap,noise
      if not intact() then return finish("Readers changed.") end
      done=done+1
      if done==#rows then return finish() end
      trial,nextAt,noise=nil,now+175,false
      return
    end
    local sample=rows[done+1]
    local arm=sample.arm
    if not cursor and (arm==1 and wide or arm==2 and not wide) then cursor=1 end
    if cursor then
      if cursor==1 then
        if not stable() then return finish("Readers changed.") end
        if setup then root:Show() end
      end
      -- One member per frame. Even a filter setter schedules native work.
      configure(cursor,arm==2,setup)
      if cursor==count then
        cursor,setup,wide=nil,false,arm==2
        nextAt=math.max(nextAt,now+80)
        quiet=3
      else cursor=cursor+1 end
      return
    end
    if noise then quiet,noise=3,false; return end
    if quiet>0 then quiet=quiet-1; return end
    if now<nextAt then return end
    if not intact() then return finish("Readers changed.") end
    trial,step=sample,0
    trial.heap,trial.at=collectgarbage("count"),clock()
    last=trial.at
    for i=1,count do
      local h=arm==3 and pool[i].host or bank[i].host
      if arm~=0 then h:UpdateAllAuras() end
      if not cancelCompare then return end
    end
  end
  local function tick()
    if not pcall(advance) and cancelCompare==finish then
      bank.failed=true
      finish("Native setup or refresh refused.")
    end
  end
  frame:SetScript("OnEvent",onEvent)
  for _,name in ipairs({"PLAYER_REGEN_DISABLED","PLAYER_REGEN_ENABLED","PLAYER_LEAVING_WORLD","PLAYER_ENTERING_WORLD",
    "GROUP_ROSTER_UPDATE","ENCOUNTER_START","UNIT_FLAGS","UNIT_FACTION","UNIT_AURA","PLAYER_TARGET_CHANGED","AURA_DATA_PROVIDER_SWITCH"}) do
    local ok=frame:RegisterEvent(name)
    local bound=frame:IsEventRegistered(name)
    if isSecret(ok) or ok==false or isSecret(bound) or bound~=true then return finish("Observation unavailable.") end
  end
  frame:SetScript("OnUpdate",tick)
  say("Testing the tracker and blank slots separately. Stand still out of combat for up to 20 seconds.")
end

local function startCompare(testFilters)
  local D = Private.BlizzardAuraDisplay
  -- Optional comparison only. The denominator is all readable, enabled
  -- player hosts at setup, not subscriptions. No native button is queried.
  local function selectPlayer()
    local hosts = D.trackedContainers
    if not hosts then return nil, "Player list inventory unavailable." end
    local picks, total = {}, 0
    local function onPlayer(h)
      if h:IsForbidden() or isSecret(h.faEnabled) or h.faEnabled ~= true
        or isSecret(h.faPending) or h.faPending ~= nil then return false end
      local token = h:GetUnit()
      return not isSecret(token) and token == "player"
    end
    -- As for the tracker's plain icons, exclude effects that could replay.
    -- A simple Remaining Time main and Missing presence are eligible here.
    local function plain(data,t,native)
      local cfg, acts = data.blizzardAuraDisplay, data.actions
      if not cfg or data.regionType ~= "icon" or cfg.glow or cfg.unitGlow
        or (data.conditions and next(data.conditions)) or (native.soundIDs and next(native.soundIDs))
        or (not cfg.actionSounds and cfg.soundMode and cfg.soundMode ~= "none")
        or (acts and ((acts.start and acts.start.do_sound) or (acts.finish and acts.finish.do_sound)
          or (acts.stack and acts.stack.do_sound)))
        or D.FlashSeconds(data) > 0 or D.AuraAnimation(data,"start") ~= "none"
        or D.AuraAnimation(data,"main") ~= "none" or D.MergesAcross(D.FlowGroup(data))
        or t.unit ~= "player" or t.debuffType ~= "HELPFUL" or (t.nativeFilters and next(t.nativeFilters))
        or not (D.UsesSpellIDs(t) or D.UsesRankSpellIDs(t)) then return false end
      if data.subRegions then
        for _, e in ipairs(data.subRegions) do
          if e.type == "subglow" and e.glow then return false end
        end
      end
      return true
    end
    local function member(r)
      local n = r and r.blizzardAuraDisplay
      local i = n and n.instances and n.instances[1]
      local t = n and n.appliedTrigger
      if not i or not t or not n.data or type(n.data.id) ~= "string" then return end
      return {id=n.data.id,region=r,native=n,data=n.data,trigger=t,instance=i,list=D.SpellList(t),
        config=i.appliedConfig}
    end
    local function current(a)
      local id, r, n, t, i = a.id, a.region, a.native, a.trigger, a.instance
      local slot = Private.regions[id]
      if not slot or slot.region ~= r or Private.loaded[id] ~= true
        or r.blizzardAuraDisplay ~= n or n.data ~= a.data or WeakAuras.GetData(id) ~= a.data
        or not n.active or n.applying or n.instanceQueue or n.appliedTrigger ~= t
        or D.GetSavedTrigger(a.data) ~= t or D.SpellList(t) ~= a.list
        or not n.instances or n.instances[1] ~= i or n.instances[2] or not i.applied or not i.visible
        or i.boundUnit ~= "player" or i.previewMuted or i.retainedMuted or i.recipientRetry
        or not plain(a.data,t,n) then return false end
      local visible = r:IsVisible()
      if isSecret(visible) or not visible then return false end
      -- An in-place reapply can change the filter without replacing its owner.
      if i.appliedConfig ~= a.config then return false end
      -- Never resolve names or fill the rank cache on a diagnostic path.
      return (D.UsesRankSpellIDs(t) and t.auraRankSpellIDs and t.auraRankSpellIDs[1])
        or (D.UsesSpellIDs(t) and t.auraspellids and t.auraspellids[1])
        or (a.list and a.list.spellIDs and a.list.spellIDs[1])
    end
    -- A shared host can only be pulsed as a whole. Follow the addon's
    -- committed ownership links in both directions. Save identities once
    -- and check every member again before and after every sample.
    local function shared(a, setup)
      local id, role = a.id, a.role
      local missing = role == "missing strip" or role == "paired reminders"
      local timer, popup = role == "remaining timers", role == "shared popup"
      local owner = WeakAuras.GetData(id)
      local group = owner
      if missing and not a.combined then group = owner and D.FlowGroup(owner) end
      local slot = group and Private.regions[group.id]
      local anchor = slot and slot.region
      if not anchor or WeakAuras.GetData(group.id) ~= group then return false end
      local p, count, cells
      if missing then
        if role == "missing strip" then
          p = anchor.faMissingStrip
          count = p and p.chunk
          if not count or count < 3 then return false end
        else
          local left = Private.regions[id]
          p, count = left and left.region and left.region.faRightPool, 2
          if not p or p.chunk then return false end
        end
        cells = p
      elseif timer then
        p = anchor.faTimeTail
        if not p or not p.liveCells then return false end
        cells, count = p.liveCells, p.count
        if p.group ~= group or p.retired or p.waiting or #cells ~= count or p.owedStrip then return false end
        -- A timer host may also own a committed leading Missing strip.
        -- Exclude the whole reader if either part is ineligible.
        if p.borrower then
          if p.borrower ~= anchor.faMissingStrip or p.borrower.timer ~= p or p.markerCount ~= p.borrower.chunk
            or not p.borrower.solo or p.borrower.solo.faEnabled ~= false or p.borrower.solo.faPending ~= nil then return false end
          if setup then a.strip = {id=id,role="missing strip",host=a.host,combined=true} end
          if not a.strip or not shared(a.strip,setup) then return false end
        elseif a.strip or anchor.faMissingStrip and anchor.faMissingStrip.timer==p then return false end
      else
        local tail = anchor.faMeasuredTail
        if not tail or not tail.live or tail.broken or tail.owed or tail.unit ~= "player" or tail.group ~= group then return false end
        p, count = tail, tail.count
        if popup then p = tail.popup end
        if not p or p.group ~= group or popup and count > 4 then return false end
        cells = p
      end
      if not p.live or p.host ~= a.host or p.owed or p.failed or p.building or p.pendingCommit
        or p.pendingStrip or p.retry or count < 2 or count > 8 then return false end
      if setup then
        a.pool, a.owner, a.group, a.anchor, a.members = p, owner, group, anchor, {}
      elseif a.pool ~= p or a.owner ~= owner or a.anchor ~= anchor or a.group ~= group or #a.members ~= count then return false end
      for j=1,count do
        local cell = cells[j]
        if not cell or cell.parked then return false end
        local r = (timer or missing) and cell.flow.region or cell.region
        if setup then
          local item = member(r)
          if not item then return false end
          item.cell, a.members[j] = cell, item
        end
        local item = a.members[j]
        local i, t, data = item.instance, item.trigger, item.data
        if cell ~= item.cell or item.region ~= r or data.id ~= item.id or not current(item) or D.FlowGroup(data) ~= group
          or data.triggers[2] or i.unitGlow or item.native.groupResultOwned or item.native.screenMemberMode
          or D.ShowOn(t) ~= (missing and "showOnMissing" or "showOnActive") then return false end
        if data.actions then
          for _, act in pairs(data.actions) do
            if type(act) == "table" and (act.do_sound or act.do_custom or act.do_message) then return false end
          end
        end
        if missing then
          local m = i.single and i.single.missing
          if not m or cell.m ~= m or not m.active or m.rightPair ~= p or cell.flow.rightPair ~= p
            or item.native.flow ~= cell.flow or not m.presenceActive or m.presenceBoundUnit ~= "player"
            or m.presence.faEnabled ~= false or m.presence.faPending ~= nil or m.presenceFailed
            or m.presenceChangePending or m.restoreReader or m.centerReader or m.centerWait or m.sharedReminder then return false end
        elseif timer then
          if cell.inst ~= i or i.timeTail ~= p or r.faTimeTailMember ~= p or item.native.flow ~= cell.flow
            or cell.slot.data ~= data or cell.slot.container ~= a.host
            or i.container.faEnabled ~= false or i.container.faPending ~= nil then return false end
        elseif popup then
          if cell.slot ~= i or cell.data ~= data or i.popup ~= p or i.shadowPool ~= anchor.faMeasuredTail
            or i.container.faEnabled ~= false or i.container.faPending ~= nil then return false end
        elseif cell.slot ~= i or i.shadowPool ~= p or not i.flowShadowActive or i.flowShadowUnit ~= "player"
          or i.flowShadow.faEnabled ~= false or i.flowShadow.faPending ~= nil then return false end
      end
      return true
    end
    local function matches(a, setup)
      local h, id, role, t, i = a.host, a.id, a.role, a.trigger, a.instance
      if D.trackedContainers ~= hosts or not hosts[h] or not onPlayer(h)
        or isSecret(h.faOwnerId) or h.faOwnerId ~= id or isSecret(h.faRole) or h.faRole ~= role then return false end
      if not i then return shared(a, setup) end
      if not current(a) then return false end
      local mode = D.ShowOn(t)
      if mode == "showOnActive" then
        if i.single and i.single.listDisabled then return false end
        if role == "main" then return i.container == h end
        return role == "measure" and i.flowShadowActive and i.flowShadow == h and i.flowShadowUnit == "player"
      end
      local m = i.single and i.single.missing
      return mode == "showOnMissing" and role == "presence" and m and m.active
        and m.presence == h and m.presenceActive and m.presenceBoundUnit == "player"
        and not m.centerReader and not m.centerWait and not m.sharedReminder and not m.restoreReader
        and not m.presenceChangePending and not m.presenceFailed
    end
    local function consider(h)
      if not onPlayer(h) then return end
      total = total + 1
      local id, role = h.faOwnerId, h.faRole
      if isSecret(id) or type(id) ~= "string" or isSecret(role) then return end
      local a
      if role == "main" or role == "measure" or role == "presence" then
        local slot = Private.regions[id]
        a = slot and member(slot.region)
        if not a or a.id ~= id then return end
      elseif role == "shared measure" or role == "shared popup" or role == "remaining timers"
          or role == "paired reminders" or role == "missing strip" then
        a = {id=id}
      else return end
      a.host, a.unit, a.role = h, "player", role
      if matches(a, true) then picks[#picks+1] = a end
    end
    for h in pairs(hosts) do pcall(consider,h) end
    local function stable()
      for _,a in ipairs(picks) do
        local ok, good = pcall(matches,a)
        if not ok or not good then return false end
      end
      return true
    end
    return picks, total, stable
  end
  local function blocked()
    return not WeakAuras.IsLoginFinished() or WeakAuras.IsPaused() or WeakAuras.IsImporting()
      or InCombatLockdown() or (C_Secrets and C_Secrets.ShouldAurasBeSecret()) or not IsInGroup()
      or (IsEncounterInProgress and IsEncounterInProgress())
      or WeakAuras.IsOptionsOpen() or Private.ExitTraceProfilerBusy() or run
  end
  if blocked() then
    say("Use /fa exittrace "..(testFilters and "filters" or "compare").." in a quiet group outside combat, with options and profiling closed.")
    return
  end
  -- Test one intact plain spell tracker, with no competing animations,
  -- sounds or glows. Never alter grouping, binding or visibility.
  local owner, parent, s
  for id, slot in pairs(Private.regions) do
    local r = slot.region
    local state = r and r.faMemberReaders
    if state and r.toShow and next(state.rows) then
      if s then return say("Comparison needs just one active shared tracker.") end
      owner, parent, s = id, r, state
    end
  end
  if not s then return say("No active shared tracker.") end
  local pool, rows, seen, reminders = {}, {}, {}, 0
  local filters = #s.members
  for i = 1, filters do
    local r = s.rows[i]
    if not r or r.filter ~= "HELPFUL" or not r.candidates or not r.candidates.includeSpellIDs
      or not next(r.candidates.includeSpellIDs) or not r.trigger or not r.trigger.showClones
      or not D.PlainCentreRefreshEligible(r.data, r.trigger, r) then
      return say("Comparison needs plain shared group buff icons without effects.")
    end
    rows[i] = {id=s.members[i], row=r, visit=r.visit, generation=r.generation}
  end
  for unit, b in pairs(s.buckets) do
    if b.host.faEnabled then
      if b.unit ~= unit or seen[b.host] or (unit ~= "player"
        and not unit:match("^party[1-4]$") and not unit:match("^raid%d%d?$")) then
        return say("Comparison needs one shared reader per member.")
      end
      seen[b.host] = true
      pool[#pool+1] = {unit=unit, bucket=b, host=b.host, reminder=b.reminder}
      if b.reminder then reminders = reminders + 1 end
    end
  end
  local count = #pool
  local function stable()
    local slot = Private.regions[owner]
    if not slot or slot.region ~= parent or not parent.toShow or parent.faMemberReaders ~= s
      or parent.faMemberStopped or s.blocked or s.cancelled or s.collecting or s.retiringOrdinary
      or s.busy or #s.members ~= filters or GetNumGroupMembers() ~= count then return false end
    for i, item in ipairs(rows) do
      local r, id = item.row, item.id
      if s.rows[i] ~= r or s.members[i] ~= id or r.shared ~= s or not r.shown or r.batchHeld or r.memberPending
        or r.visit ~= item.visit or r.generation ~= item.generation or r.region.faGroupClones ~= r
        or Private.loaded[id] ~= true or r.data.id ~= id or WeakAuras.GetData(id) ~= r.data then return false end
    end
    for _, item in ipairs(pool) do
      local unit, b, h = item.unit, item.bucket, item.host
      if s.buckets[unit] ~= b or b.host ~= h or b.owner ~= s or b.unit ~= unit or b.n ~= filters
        or b.reminder ~= item.reminder or h:IsForbidden() or not D.trackedContainers[h]
        or h.faEnabled ~= true or h.faPending ~= nil or h.faOwnerId ~= owner
        or h.faRole ~= "shared group clones" then return false end
      local bound = h:GetUnit()
      if isSecret(bound) or bound ~= unit then return false end
      for _, field in ipairs(rows) do
        local e = field.row.entries[unit]
        if not e or not e.active or not e.enabled or e.bucket ~= b or e.host ~= h
          or e.unit ~= unit or e.labelPaused then return false end
      end
    end
    return true
  end
  if count < 2 or count > 40 or filters < 2 or not stable() then
    return say("Wait for a stable shared tracker covering every group member.")
  end
  if testFilters then return startFilterStudy(pool,filters,stable,blocked,rows) end
  -- Use all six orderings when there are two groups of readers. Both
  -- comparisons use the control from their own block. Never combine bursts.
  local players, enabled, playerStable = selectPlayer()
  if not players then return say(enabled) end
  local size = #players
  local pooled = 0
  for _, a in ipairs(players) do if a.members then pooled = pooled + 1 end end
  if size > 40 then return say("More than 40 eligible player lists. Comparison skipped.") end
  if not playerStable() then return say("Wait for stable player lists.") end
  local width = size > 0 and 3 or 2
  local order = size > 0 and {0,1,2, 2,1,0, 1,2,0, 0,2,1, 1,0,2, 2,0,1}
    or {0,1, 1,0, 0,1, 1,0, 0,1, 1,0}
  local trials, completed = {}, 0
  for i, arm in ipairs(order) do
    trials[i] = {arm=arm, peak=0, index=i}
  end
  local function report(timedOut)
    local blocks, kept, before, after = {}, 0, {}, {}
    for i = 1, completed - width + 1, width do
      local block, clean = {}, true
      for j = i, i + width - 1 do
        local sample = trials[j]
        if sample.noise then clean = false end
        block[sample.arm] = sample
      end
      if clean then
        kept = kept + 1
        blocks[kept] = block
        for arm = 1, width - 1 do
          if block[arm].index < block[0].index then before[arm] = true else after[arm] = true end
        end
      end
    end
    say(("Tracker comparison %s | %d readers x %d filters, %d reminders | %d/6 clean %s%s"):format(
      WeakAuras.versionString or addon, count, filters, reminders, kept,
      size > 0 and "blocks" or "pairs", timedOut and " (time limit)" or ""))
    say(("Player buffs | %d tested of %d enabled on self at start%s"):format(
      size, enabled, size == 0 and " (tracker only)" or ""))
    say(("Player subset | %d shared, %d individual | enabled count includes helpers | flags coverage unknown"):format(pooled, size-pooled))
    for arm = 1, width - 1 do
      if kept < 3 or not before[arm] or not after[arm] then
        say("Too much other activity for a comparison. No result.")
        return
      end
    end
    local function median(arm, field, delta)
      local values = {}
      for i, block in ipairs(blocks) do
        values[i] = block[arm][field] - (delta and block[0][field] or 0)
      end
      table.sort(values)
      return (values[math.ceil(kept/2)] + values[math.floor(kept/2)+1]) / 2
    end
    say("Whole UI medians | peak of 3 frame intervals | window includes calls | net heap")
    local labels = {"Control", "Tracker", "Player"}
    local sizes = {0, count, size}
    for i = 0, width - 1 do
      say(("%s | %d requests | calls %.2f ms | peak %.1f ms | window %.1f ms | heap %+.0f KB"):format(
        labels[i+1], sizes[i+1], median(i,"cost"), median(i,"peak"), median(i,"wall"), median(i,"heap")))
    end
    for i = 1, width - 1 do
      say(("%s minus control, paired | peak %+.1f ms | window %+.1f ms | heap %+.0f KB"):format(
        labels[i+1], median(i,"peak",true), median(i,"wall",true), median(i,"heap",true)))
    end
  end
  compareFrame = compareFrame or CreateFrame("Frame")
  local frame = compareFrame
  local function finish(reason, timedOut)
    cancelCompare = nil
    frame:SetScript("OnUpdate",nil)
    frame:SetScript("OnEvent",nil)
    frame:UnregisterAllEvents()
    if reason then say("Tracker comparison stopped. "..reason) else report(timedOut) end
  end
  local trial, index, step, last, startTime, nextAt, noise
  index, startTime = 0, clock()
  nextAt = startTime + 450
  local quietFrames = 0
  local function onEvent(_, name)
    if name == "UNIT_FLAGS" or name == "UNIT_FACTION" or name == "UNIT_AURA" or name == "PLAYER_TARGET_CHANGED" then
      if name == "UNIT_AURA" then noise = noise or "aura" else noise = true end
    else
      finish("Combat, zone or group changed.")
    end
  end
  local function advance()
    local now = clock()
    if blocked() then return finish("Session interrupted.") end
    if now - startTime > 12000 then
      if completed < width then return finish("Session interrupted.") end
      if not stable() or not playerStable() then return finish("The lists changed.") end
      return finish(nil, true)
    end
    -- A refresh already pending can merge with a request. Wait through a
    -- quiet interval and keep events during dispatch until the sample ends.
    if not trial and noise then
      -- Keep 175 ms between trials. Outside the sampling window, a buff
      -- update needs two quiet boundaries to drain pending native work.
      if noise ~= "aura" then nextAt = math.max(now + 175, nextAt) end
      noise, quietFrames = false, 2
      return
    elseif not trial and quietFrames > 0 then
      quietFrames = quietFrames - 1
      return
    end
    if trial then
      step = step + 1
      trial.peak = math.max(trial.peak, now - last)
      last = now
      if step < 3 then return end
      trial.wall, trial.heap = now - trial.at, collectgarbage("count") - trial.before
      trial.noise, noise = noise, false
      if not stable() or not playerStable() then return finish("The lists changed.") end
      completed = index
      if index == #trials then return finish() end
      trial, nextAt = nil, now + 175
    elseif now >= nextAt then
      if not stable() or not playerStable() then return finish("The lists changed.") end
      index = index + 1
      trial, step = trials[index], 0
      trial.before, trial.at = collectgarbage("count"), clock()
      last = trial.at
      for arm = 1, width - 1 do
        local ask = trial.arm == arm
        for _, item in ipairs(arm == 1 and pool or players) do
          local ok, refused = D.RequestBoundAuraRefresh(item.host, item.unit, item.unit, true, ask)
          if not cancelCompare then return end
          if refused ~= 0 or ok ~= (ask and 1 or 0) then return finish("Refresh refused.") end
        end
      end
      trial.cost = clock() - trial.at
    end
  end
  local function guardedAdvance()
    if not pcall(advance) and cancelCompare then finish("A check failed.") end
  end
  cancelCompare = finish
  frame:SetScript("OnEvent",onEvent)
  for _, eventName in ipairs({"PLAYER_REGEN_DISABLED","PLAYER_REGEN_ENABLED","PLAYER_LEAVING_WORLD",
    "PLAYER_ENTERING_WORLD","GROUP_ROSTER_UPDATE","ENCOUNTER_START","UNIT_FLAGS","UNIT_FACTION","UNIT_AURA","PLAYER_TARGET_CHANGED"}) do
    local result = frame:RegisterEvent(eventName)
    local registered = frame:IsEventRegistered(eventName)
    if isSecret(result) or result == false or isSecret(registered) or registered ~= true then
      return finish("Observation unavailable.")
    end
  end
  frame:SetScript("OnUpdate",guardedAdvance)
  if size > 0 then
    say(("Comparing control, %d tracker and %d player refreshes separately. Stand still for up to 12 seconds."):format(count, size))
  else
    say(("Comparing 0 and %d tracker refresh requests. Stand still for a few seconds."):format(count))
  end
end

function Private.ExitTraceCommand(cmd, command)
  if cancelCompare then
    if cmd == "stop" then cancelCompare("Cancelled.") else say("Comparison running. Use /fa exittrace stop to cancel.") end
    return
  elseif command == "exittrace" and (cmd=="paceon" or cmd=="paceoff" or cmd=="paceinfo") then
    local mode=cmd=="paceon" and "on" or cmd=="paceoff" and "off" or "status"
    local ok,info=pcall(WeakAuras.TrackerPace,mode)
    say(ok and info or "Pacing check failed. Use /fa exittrace paceoff or /reload.")
    return
  elseif (cmd == "compare" or cmd == "filters") and command == "exittrace" then
    if Private.BlizzardAuraDisplay and Private.BlizzardAuraDisplay.TrackerPaceBusy and Private.BlizzardAuraDisplay.TrackerPaceBusy() then
      say("Use /fa exittrace paceoff before a comparison, then /fa exittrace paceon to restore automatic pacing. This setting is saved.")
      return
    end
    if not pcall(startCompare, cmd=="filters") then
      if cancelCompare then cancelCompare("Setup failed.") else say("Tracker comparison unavailable.") end
    end
    return
  end
  local mode = command == "entrytrace" and entry or exit
  if cmd == "hosts" then Private.ExitTraceHostReport()
  elseif cmd == "report" then report(ForeverAurasSaved[mode.saved], mode)
  elseif activeMode and activeMode ~= mode then
    say("Stop /fa " .. activeMode.command .. " first.")
  elseif cmd == "stop" or (not cmd and run) then
    if run then stop() else report(ForeverAurasSaved[mode.saved], mode) end
  elseif not cmd or cmd == "start" then
    if not run then start(mode) else say("Combat-" .. mode.name .. " trace is already running.") end
  else say("/fa " .. mode.command .. " start, stop, report, or hosts") end
end
