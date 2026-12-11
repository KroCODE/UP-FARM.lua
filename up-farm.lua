-- up-farm.lua - Project Triune / MQ Lua controller with compact ImGui dashboard
-- Run: /lua run up-farm    (then press START in the window)
-- Set Auto-reset after (min) in the dashboard; default 5 minutes.
-- Uses Bazaar/map navigation; requires triune.lua with generic /ac wpimport TACWP1 command.
-- Expedition button verified from /windows WaypointsWnd child list; TAC mode command verified against user-provided triune.lua source.
local mq = require('mq')
local ImGui = require('ImGui')

local C = {
    bazaarZone = 'bazaar', umbralZone = 'umbral', priestName = 'Priest of Triune',
    mapTravelExpeditionCommand = '/notify WaypointsWnd MyExpeditionButton leftmouseup', -- verified from map child list
    waypointProfile = 'UP Good - umbral',
    requestRespawningDZCommand = '/say Respawning', readyToZoneCommand = '/say Ready to zone in',
    tacStartPullerHuntCommand = '/ac run', -- start after explicit mode selection
    tacStopCommand = '/ac pause',
    waitForBazaarSeconds = 65, waitForUmbralSeconds = 65, waitForDZSeconds = 75,
    maxRetries = 2, monitorIntervalMS = 1000,
    dzOutsideConfirmSeconds = 5, priestRecoveryDistance = 150, dzLoadingTimeoutSeconds = 75,
    autoResetMinutes = 5,
    waypointArrivalRadius = 80,
    minimumDisplacement = 100, underworldDrop = 70,
    requireUnderworldForRecovery = false, recoveryCooldownSeconds = 90,
}

-- Waypoints route retained for reference; TAC adapter uses same exact export.
local TAC_WAYPOINT_EXPORT = 'TACWP1:VVAgR29vZB51bWJyYWwedW1icmFsHjgwLjAwHjE4MC4wMB4xHldQIDEfMTU3Ny4yMB8tNDU1LjUwHzEwLjgwHldQIDIfMTM3NS41MB8tMTE4LjMwHzI2LjQwHldQIDMfMTE4NS40MB8xODUuODAfNi44MB5XUCA0HzExMzYuOTAfNDQwLjMwHzI1LjcwHldQIDUfMTI5My40MB85MjcuMzAfMjkuODAeV1AgNh83OTMuMzAfMTE3OC40MB8tMTUuMjAeV1AgNx81MjQuOTAfMTM2My44MB8tMTQuNDAeV1AgOB8xNTEuMjAfMTI3OC41MB8wLjQwHldQIDkfMjE0LjEwHzcwNi4wMB8tNDkuMTAeV1AgMTAfNDQ2LjMwHy01OS45MB8tMy4xMB5XUCAxMR8xMzguMTAfLTE3OC4xMB8tNS4yMB5XUCAxMh8tNDM1LjUwHzI1OC44MB8zNC4xMB5XUCAxMx8tMTA2OC4zMB8tMzUuNTAfLTE0LjYwHldQIDE0Hy0xMjY4LjEwHzMwMi4yMB8xNi44MB5XUCAxNR8tOTU3LjgwHzYwMC4wMB8tMjYuODAeV1AgMTYfLTc4OS40MB8xMTM5LjYwHzEuMTAeV1AgMTcfLTgyOC41MB8xMDIuODAfLTIwLjYwHldQIDE4Hy03MjUuNjAfLTQ1My44MB8tMTQuMTAeV1AgMTkfLTY3Ni45MB8tMTM4MS4zMB8yOS42MB5XUCAyMB8tMTAxMC41MB8tMTY1My42MB8tMi4wMB5XUCAyMR8tODQyLjkwHy0xNTQwLjIwHy0yLjAwHldQIDIyHy02MTMuNTAfLTE1NDguODAfLTAuMzAeV1AgMjMfLTQ5NS45MB8tMTY1Ni43MB8zLjgwHldQIDI0Hy01NC4zMB8tMTM2MC44MB8xNS40MB5XUCAyNR8yNzguMDAfLTE0MDQuNzAfMy41MB5XUCAyNh83MDguMzAfLTEyNjIuMDAfLTYuNTAeV1AgMjcfMTIzMy40MB8tNzkyLjYwHzEuMTAeV1AgMjgfMTUwNS40MB8tNTE1LjkwHzIyLjUw'

local running, active, resetRequested = true, false, false
local pauseRequested = false
local state, kills, earnedCopper, recoveries = 'IDLE', 0, 0, 0
local lastKillTime = -100
local dzReady = false
local waypointImported = false
local waypointCleared = false
local waypointImportCount = nil
local waypointImportError = nil
local lastKillAt, lastMovedAt, lastRecoveryAt = os.time(), os.time(), 0
-- Independent clocks: timeout of EITHER movement OR kills triggers recovery.
-- Farming clock counts MONITOR time only (excludes Bazaar travel and recovery).
local farmingSeconds = 0
local farmingSince = nil
local function farmingElapsed()
    return farmingSeconds + (farmingSince and math.max(0, os.time() - farmingSince) or 0)
end
local function beginFarmingClock()
    if not farmingSince then farmingSince = os.time() end
end
local function pauseFarmingClock()
    if farmingSince then
        farmingSeconds = farmingSeconds + math.max(0, os.time() - farmingSince)
        farmingSince = nil
    end
end
local previousPosition, normalZ = nil, nil

local function log(s) print('[UP] ' .. tostring(s)) end
local function now() return os.time() end
local function zone() return tostring(mq.TLO.Zone.ShortName() or ''):lower() end
local function inZone(z) return zone() == z:lower() end
local function validCommand(s) return type(s)=='string' and s:match('%S') ~= nil end
local function doCommand(s) if not validCommand(s) then return false end mq.cmd(s); return true end
local function requiredCommand(key)
    if doCommand(C[key]) then return true end
    log('CONFIG REQUIRED: '..key..' is not set; stopping automatic travel.')
    active = false; state = 'CONFIG NEEDED'; return false
end
local function position()
    local m = mq.TLO.Me
    local x,y,z = tonumber(m.X()), tonumber(m.Y()), tonumber(m.Z())
    if x and y and z then return {x=x,y=y,z=z} end
end
local function dist(a,b)
    return math.sqrt((a.x-b.x)^2+(a.y-b.y)^2+(a.z-b.z)^2)
end
-- NMS prints the actual automatic sale amount; carried coin is NOT used.
local function updateSales() end
-- MQ event callbacks receive the complete chat line as argument #1.
-- #*# is an UNCAPTURED wildcard; the old callback treated later arguments
-- as item and money, so it silently discarded every sale.
local function onSale(line)
    if not active or type(line) ~= 'string' then return end
    local lower = line:lower()
    -- Accept NMS notices with optional chat timestamp / color prefix.
    local money = lower:match('%[nms%].- sold for (.+)')
    if not money then return end
    local total = 0
    for number, denomination in money:gmatch('(%d+)%s+(platinum)') do
        total = total + tonumber(number) * 1000
    end
    for number, denomination in money:gmatch('(%d+)%s+(gold)') do
        total = total + tonumber(number) * 100
    end
    for number, denomination in money:gmatch('(%d+)%s+(silver)') do
        total = total + tonumber(number) * 10
    end
    for number, denomination in money:gmatch('(%d+)%s+(copper)') do
        total = total + tonumber(number)
    end
    if total > 0 then
        earnedCopper = earnedCopper + total
    end
end
mq.event('UPSale','#*#[NMS] #*# sold for #*#',onSale)
mq.event('UPReady','#*#The instance is [ready].#*#',function() dzReady=true end)
mq.event('UPWaypointCleared','#*#Cleared all waypoints.#*#',function() waypointCleared=true end)
mq.event('UPWaypointImported','#*#[WPIMPORT] READY: #*#',function(line)
    local count, zs = tostring(line):match('%[WPIMPORT%] READY: (%d+) waypoints loaded for ([%w_]+)')
    waypointImportCount = tonumber(count)
    waypointImported = waypointImportCount == 28 and zs == C.umbralZone
end)
mq.event('UPWaypointError','#*#[WPIMPORT] ERROR: #*#',function(line) waypointImportError=tostring(line) end)
local function formatMoney(copper)
    local p = math.floor(copper/1000)
    local g = math.floor(copper%1000/100)
    local s = math.floor(copper%100/10)
    local c = copper%10
    return string.format('%dp %dg %ds %dc',p,g,s,c)
end
local function killEvent()
    -- A short duplicate guard helps when one kill generates multiple chat messages.
    local t = os.clock()
    if t-lastKillTime < 0.35 then return end
    lastKillTime = t
    if active and state == 'MONITOR' then
        kills = kills+1
        lastKillAt = now()
    end
end
-- Count kills by the character or their verified pets.
local function onPersonalKill(line)
    -- Require a named killer while grouped.
    local members = tonumber(mq.TLO.Group.Members())
    if members == nil or members > 0 then return end
    if type(line) ~= 'string' then return end
    local message = line:gsub('^%b[]%s*', '')
    if message:match('^You have slain%s+') then killEvent() end
end
mq.event('UPKill1','#*#You have slain #*#',onPersonalKill)

local function isOwnPetKiller(killer)
    local ok, mine = pcall(function()
        local me = tonumber(mq.TLO.Me.ID()) or 0
        if me <= 0 then return false end
        local primary = tonumber(mq.TLO.Me.Pet.ID()) or 0
        local matches, owned = 0, false
        local seen = {}
        local function inspect(pet)
            if not pet or not pet() then return end
            local id = tonumber(pet.ID()) or 0
            if id <= 0 or seen[id] then return end
            seen[id] = true
            local clean = tostring(pet.CleanName() or ''):lower()
            local raw = tostring(pet.Name() or ''):lower()
            if killer ~= clean and killer ~= raw then return end
            matches = matches + 1
            local function ownerID(field)
                local success, value = pcall(function()
                    local owner = pet[field]
                    if owner and owner() then return tonumber(owner.ID()) or 0 end
                    return 0
                end)
                return success and value or 0
            end
            local master, owner = ownerID('Master'), ownerID('Owner')
            if (master > 0 and master ~= me) or (owner > 0 and owner ~= me) then return end
            if id == primary or master == me or owner == me then owned = true end
        end
        if primary > 0 then inspect(mq.TLO.Spawn(primary)) end
        local count = tonumber(mq.TLO.SpawnCount('pet')())
        if not count then return false end
        for i = 1, count do inspect(mq.TLO.NearestSpawn(i, 'pet')) end
        -- Reject ambiguous names and unverifiable ownership.
        return matches == 1 and owned
    end)
    return ok and mine == true
end

local function onNamedKill(line)
    if not active or state ~= 'MONITOR' or type(line) ~= 'string' then return end
    local killer = line:match('^[^!\r\n]+ [Hh]as been slain by%s+([^!%.\r\n]+)[!%.]?%s*$')
    if not killer then return end
    killer = killer:match('^%s*(.-)%s*$'):lower()
    local me = tostring(mq.TLO.Me.CleanName() or mq.TLO.Me.Name() or ''):lower()
    if (me ~= '' and killer == me) or isOwnPetKiller(killer) then
        killEvent()
    end
end
mq.event('UPKill2','#*#has been slain by #*#',onNamedKill)

local function interrupt() return not running or not active or resetRequested or pauseRequested end
local function sleep(ms)
    local finish = os.clock()+ms/1000
    while os.clock()<finish and not interrupt() do
        mq.doevents(); mq.delay(100)
    end
    return not interrupt()
end
local function waitUntil(pred, seconds)
    local deadline=now()+seconds
    while now()<=deadline and not interrupt() do
        if pred() then return true end
        mq.doevents(); updateSales(); mq.delay(200)
    end
    return not interrupt() and pred()
end
local function reachBazaar()
    state='BAZAAR'
    if inZone(C.bazaarZone) then return true end
    local ready=waitUntil(function()
        return mq.TLO.Me.AltAbilityReady(331)() == true
    end,180)
    if not ready then log('Bazaar and Back AA 331 is not ready'); return false end
    mq.cmd('/alt activate 331')
    if not waitUntil(function() return inZone('bazaar') or inZone('ecommons') end,75) then
        log('Bazaar AA did not complete'); return false
    end
    if inZone('ecommons') then log('AA took us to East Commons rather than Bazaar'); return false end
    return true
end
local function confirmDialog()
    if mq.TLO.Window('ConfirmationDialogBox').Open() then
        mq.cmd('/notify ConfirmationDialogBox Yes_Button leftmouseup')
    end
    if mq.TLO.Window('LargeDialogWindow').Open() then
        mq.cmd('/notify LargeDialogWindow LDW_YesButton leftmouseup')
    end
end
local function reachUmbral(mode)
    state = mode=='expedition' and 'MAP EXPEDITION' or 'MAP WAYPOINT'
    if not inZone('bazaar') then return false end
    mq.cmd('/nav locyxz -646.5 2.9 4.8')
    if not waitUntil(function()
        return ((tonumber(mq.TLO.Me.Y()) or 9999)+646.5)^2 + ((tonumber(mq.TLO.Me.X()) or 9999)-2.9)^2 < 20^2
    end,180) then log('Could not reach Bazaar map'); mq.cmd('/nav stop'); return false end
    mq.cmd('/nav stop')
    mq.cmd('/doortarget id 146'); mq.delay(250)
    mq.cmd('/face fast door'); mq.cmd('/click left door')
    if not waitUntil(function() return mq.TLO.Window('WaypointsWnd').Open() end,10) then
        log('Map did not open'); return false
    end
    local root=mq.TLO.Window('WaypointsWnd')
    if mode=='expedition' then
        -- Existing DZ: immediately click Travel To Expedition; no list selection.
        -- MyExpeditionButton is the confirmed Travel To Expedition control.
        -- Confirmed in /windows WaypointsWnd listing on this server.
        doCommand(C.mapTravelExpeditionCommand)
    else
        local continent=tonumber(root.Child('ContinentsList').List('=Luclin')() or 0) or 0
        if continent<1 then log('Luclin not found in map'); return false end
        mq.cmd('/notify WaypointsWnd ContinentsList listselect '..continent)
        mq.delay(400)
        local row=tonumber(root.Child('WaypointsList').List('=The Umbral Plains')() or 0) or 0
        if row<1 then log('The Umbral Plains not found in map'); return false end
        mq.cmd('/notify WaypointsWnd WaypointsList listselect '..row)
        mq.delay(350)
        mq.cmd('/notify WaypointsWnd SelectedWaypointButton leftmouseup')
    end
    mq.delay(700); confirmDialog()
    -- In an expedition transition the destination can retain the same zone short name.
    -- Do not issue TAC commands until the map has closed and the client is in-game.
    if not waitUntil(function()
        local game=tostring(mq.TLO.EverQuest.GameState() or ''):upper()
        local mapOpen=mq.TLO.Window('WaypointsWnd').Open()
        return inZone('umbral') and game=='INGAME' and not mapOpen
    end,90) then
        log('Umbral map travel timed out or map remained open'); return false
    end
    -- Allow UI/plugin hooks and the expedition spawn position to initialize.
    if not sleep(4500) then return false end
    log('Expedition arrival confirmed; ready to activate TAC')
    return true
end
local function getDZ()
    state='DZ'
    if not inZone(C.umbralZone) then return false end
    mq.cmdf('/target npc %s', C.priestName)
    if not waitUntil(function()
        local t=mq.TLO.Target
        return t() ~= nil and tostring(t.CleanName() or ''):lower():find(C.priestName:lower(),1,true)~=nil
    end,10) then log('Priest not found'); return false end
    mq.cmd('/nav target')
    local approached=waitUntil(function() return (tonumber(mq.TLO.Target.Distance3D()) or 999)<25 end,55)
    mq.cmd('/nav stop')
    if not approached then log('Could not reach priest'); return false end
    dzReady=false
    mq.cmd('/hail')
    if not sleep(1200) then return false end
    if not requiredCommand('requestRespawningDZCommand') then return false end
    if not waitUntil(function() return dzReady end,90) then
        log('No DZ ready message received; not zoning blindly'); return false
    end
    local entryPos = position()
    if not requiredCommand('readyToZoneCommand') then return false end
    -- Same-zone DZs retain Zone.ShortName = umbral. The loading-state
    -- transition may last less than a single MQ polling interval. Confirm
    -- by either observing loading or a substantial relocation away from
    -- the Priest, rather than requiring a witnessed loading screen.
    local sawLoading=false
    local sawRelocation=false
    local transitionDeadline=now()+C.waitForDZSeconds
    while now()<=transitionDeadline and not interrupt() do
        local game=tostring(mq.TLO.EverQuest.GameState() or ''):upper()
        if game~='INGAME' then sawLoading=true end
        local p=position()
        if entryPos and p and dist(entryPos,p)>120 then sawRelocation=true end
        if inZone(C.umbralZone) and game=='INGAME' and (sawLoading or sawRelocation) then
            mq.cmd('/nav stop')
            if not sleep(4500) then return false end
            log('DZ entry confirmed ('..(sawLoading and 'loading detected' or 'relocated from Priest')..').')
            return true
        end
        mq.doevents(); updateSales(); mq.delay(100)
    end
    -- CRITICAL: Failure to observe the same-zone transition is NOT evidence
    -- that entry failed. Never send the character back to Bazaar automatically.
    if interrupt() then return false end
    state='DZ UNVERIFIED'
    active=false
    log('Could not independently confirm same-zone DZ entry. Staying in Umbral; NO automatic Bazaar retry. If inside DZ, click RESUME.')
    return false
end

local function fullyInUP()
    return inZone(C.umbralZone) and tostring(mq.TLO.EverQuest.GameState() or ''):upper() == 'INGAME'
end

-- Membership alone is not proof of being inside an expedition.
local function expeditionStatus()
    local ok, status = pcall(function()
        local me = mq.TLO.Me.CleanName() or mq.TLO.Me.Name()
        return mq.TLO.DynamicZone.Member(me).Status()
    end)
    if ok and status then
        local v = tostring(status):lower()
        if v == 'in dynamic zone' then return 'inside' end
        if v == 'online' then return 'outside' end
    end
    local nameOK, name = pcall(function() return mq.TLO.DynamicZone.Name() end)
    local priestOK, priest = pcall(function() return mq.TLO.SpawnCount('npc =' .. C.priestName)() end)
    if nameOK and (name == nil or name == '' or tostring(name):upper() == 'NULL')
        and priestOK and tonumber(priest) and tonumber(priest) > 0 then
        return 'outside'
    end
    return 'unknown'
end

local function synchronizeWaypoints(idle)
    local function cancelled()
        return not running or not fullyInUP() or pauseRequested or resetRequested
            or (idle and active) or (not idle and not active)
    end
    local function syncWait(pred, seconds)
        local deadline = now() + seconds
        while not cancelled() and now() <= deadline do
            mq.doevents()
            if pred() and not cancelled() then return true end
            mq.delay(100)
        end
        return false
    end
    if cancelled() then return false end
    mq.cmd('/ac pause')
    mq.cmd('/nav stop')
    mq.delay(750)
    -- Explicitly clear the current Umbral route before importing the replacement.
    if cancelled() then return false end
    waypointCleared = false
    mq.cmd('/ac wp clear')
    if not syncWait(function() return waypointCleared end, 10) then
        if cancelled() then return false end
        log('Waypoint clear not confirmed; TAC remains paused.')
        state='IMPORT FAILED'; return false
    end
    waypointImported = false
    waypointImportCount = nil
    waypointImportError = nil
    mq.cmd('/ac wpimport ' .. TAC_WAYPOINT_EXPORT)
    if not syncWait(function()
        return waypointImported or waypointImportCount ~= nil or waypointImportError ~= nil
    end, 10) or not waypointImported then
        if cancelled() then return false end
        log('Expected 28 Umbral waypoints; import failed or wrong count: '..tostring(waypointImportError or waypointImportCount or 'no confirmation'))
        state='IMPORT FAILED'; return false
    end
    mq.cmdf('/ac wp radius %d', C.waypointArrivalRadius)
    log('Confirmed: 28 Umbral Plains waypoints loaded.')
    return true
end

local function startTAC()
    state='START TAC'
    -- TAC source triune.lua confirms /ac puller hunt explicitly sets both modes.
    if not waitUntil(function()
        return inZone(C.umbralZone) and tostring(mq.TLO.EverQuest.GameState() or ''):upper()=='INGAME'
    end,25) then log('TAC restart aborted: not in-game in Umbral'); return false end
    -- Set the mode EXPLICITLY. Merely using /ac run can preserve Manual mode.
    mq.cmd('/ac pause')
    if not sleep(350) then return false end
    mq.cmd('/ac puller hunt')
    if not sleep(500) then return false end
    if not synchronizeWaypoints(false) then return false end
    mq.cmd('/ac burn off')
    if not sleep(350) then return false end
    if not requiredCommand('tacStartPullerHuntCommand') then return false end
    if not sleep(1500) then return false end
    log('TAC Puller/Hunt start requested after waypoint import.')
    mq.cmd('/ac status')
    lastKillAt,lastMovedAt=now(),now()
    previousPosition=position()
    normalZ=previousPosition and previousPosition.z or nil
    state='MONITOR'
    beginFarmingClock()
    log('TAC running after Umbral waypoint synchronization')
    return true
end
-- Restart TAC in the current Umbral Plains DZ without touching its route.
-- This is equivalent to pressing START in TAC after choosing Puller/Hunt.
local function resumeTAC()
    if not inZone(C.umbralZone) or tostring(mq.TLO.EverQuest.GameState() or ''):upper() ~= 'INGAME' then
        log('RESUME aborted: not fully loaded in Umbral Plains.')
        state='STOPPED'; active=false; return false
    end
    mq.cmd('/nav stop') -- release any Bazaar-controller navigation
    mq.cmd('/ac puller hunt')
    mq.cmdf('/ac wp radius %d', C.waypointArrivalRadius)
    if not sleep(500) then return false end
    if not requiredCommand('tacStartPullerHuntCommand') then return false end
    if not sleep(1000) then return false end
    lastKillAt,lastMovedAt=now(),now()
    previousPosition=position()
    normalZ=previousPosition and previousPosition.z or nil
    state='MONITOR'
    beginFarmingClock()
    log('RESUME: TAC Puller/Hunt started in existing DZ; waypoints unchanged.')
    return true
end

-- Public UP and the expedition share the same short zone name.
local function outsideExpedition()
    local dz = expeditionStatus()
    if dz == 'outside' then return true end
    if dz == 'inside' then return false end
    -- Custom DZs may not expose membership status. A nearby Priest is
    -- fallback evidence of ejection when the status is unknown.
    local ok, near = pcall(function()
        local priest = mq.TLO.Spawn('npc =' .. C.priestName)
        if not priest() then return false end
        local distance = tonumber(priest.Distance3D())
        return distance ~= nil and distance <= C.priestRecoveryDistance
    end)
    return ok and near == true
end

local function monitor()
    local outsideSince, loadingSince = nil, nil
    while not interrupt() and state=='MONITOR' do
        mq.doevents(); updateSales()
        if interrupt() then return false end
        local t=now()
        local game=tostring(mq.TLO.EverQuest.GameState() or ''):upper()
        if game ~= 'INGAME' then
            loadingSince=loadingSince or t
            outsideSince=nil
            if t-loadingSince >= C.dzLoadingTimeoutSeconds then
                log('Loading did not finish; stopping instead of traveling blindly.')
                return 'loading_timeout'
            end
        elseif not inZone(C.umbralZone) then
            log('Unexpected zone change'); return false
        else
            if loadingSince then
                -- Do not let loading time consume either idle countdown.
                local elapsed=t-loadingSince
                lastMovedAt=lastMovedAt+elapsed
                lastKillAt=lastKillAt+elapsed
                loadingSince=nil
            end
            if outsideExpedition() then
                outsideSince=outsideSince or t
                if t-outsideSince >= C.dzOutsideConfirmSeconds then
                    log('Expedition ended or character ejected into public UP; requesting a new DZ locally.')
                    return 'public_up'
                end
            else
                outsideSince=nil
            end
        end
        -- Give zoning and public-UP confirmation priority over idle resets.
        if not loadingSince and not outsideSince then
        local p=position()
        if p then
            if not previousPosition then previousPosition=p end
            -- Travel must be at least 100 units from the last qualifying
            -- position before the movement clock is refreshed. Small jitter
            -- or pacing within that radius does not count as progress.
            if dist(previousPosition,p)>=C.minimumDisplacement then
                lastMovedAt=t
                previousPosition=p
            end
        end
        local idleLimitSeconds = C.autoResetMinutes * 60
        local movementIdleSeconds = t - lastMovedAt
        local killIdleSeconds = t - lastKillAt
        -- Independent OR conditions: a kill never postpones a movement timeout,
        -- and travel never postpones a kill timeout. Timer begins at TAC start.
        if movementIdleSeconds >= idleLimitSeconds or killIdleSeconds >= idleLimitSeconds then
            local reason = movementIdleSeconds >= idleLimitSeconds and
                string.format('No movement of at least %d units for %d seconds', C.minimumDisplacement, movementIdleSeconds) or
                string.format('No mob killed for %d seconds', killIdleSeconds)
            log(string.format('%s (limit %d seconds); resetting.', reason, idleLimitSeconds))
            return false
        end
        end
        mq.delay(C.monitorIntervalMS)
    end
    return false
end
local function stopTAC()
    pauseFarmingClock()
    if not validCommand(C.tacStopCommand) then
        log('CONFIG REQUIRED: tacStopCommand (must safely stop TAC before reset)')
        active=false; state='CONFIG NEEDED'; return false
    end
    doCommand(C.tacStopCommand)
    mq.cmd('/nav stop')
    return true
end
-- All farming entry paths use this supervisor (START, RESET, RESUME).
-- An ejection into public UP is handled locally, not through Bazaar.
local function monitorAndRecover()
    while not interrupt() do
        local result=monitor()
        pauseFarmingClock()
        if interrupt() then return end
        if result == 'loading_timeout' then
            stopTAC(); active=false; state='STOPPED'; return
        end
        if result ~= 'public_up' then
            if active and not resetRequested then resetRequested=true end
            return
        end
        state='RENEWING DZ'
        if not stopTAC() then return end
        recoveries=recoveries+1
        lastRecoveryAt=now()
        -- getDZ already navigates to the Priest, requests Respawning,
        -- and confirms entry. One bounded attempt avoids duplicate requests.
        if not fullyInUP() or not getDZ() then
            if not interrupt() then active=false; state='STOPPED' end
            log('Local expedition renewal did not complete; no Bazaar fallback.')
            return
        end
        if interrupt() then return end
        if not startTAC() then
            if not interrupt() then
                active=false
                if state~='IMPORT FAILED' then state='STOPPED' end
            end
            return
        end
        log('New expedition entered; farming and both idle timers restarted.')
    end
end
local function resetCycle()
    state='RESETTING'
    if not stopTAC() then return false end
    recoveries=recoveries+1
    lastRecoveryAt=now()
    return true
end
-- RESUME is deliberately distinct from START and RESET: it must not
-- travel, zone, clear/import waypoints, or change TAC's current patrol route.
local function requestPause()
    if not running or not active then return end
    pauseRequested=true
    resetRequested=false
    active=false
    state='PAUSING'
    pauseFarmingClock()
end
local function requestResume()
    if not running or pauseRequested then return end
    if state=='IMPORT FAILED' then log('Waypoint import failed; use RESET to retry before resuming.'); return end
    if not inZone(C.umbralZone) or tostring(mq.TLO.EverQuest.GameState() or ''):upper() ~= 'INGAME' then
        log('RESUME requires being in-game inside Umbral Plains; no travel attempted.')
        return
    end
    if state=='MONITOR' and active then
        log('Already monitoring TAC; RESUME is not needed.')
        return
    end
    resetRequested=false
    active=true
    state='RESUMING'
end
local function requestStart()
    if pauseRequested then return end
    if not active and (state=='IDLE' or state=='CONFIG NEEDED' or state=='STOPPED' or state=='PAUSED' or state=='IMPORT FAILED' or state=='DZ UNVERIFIED') then
        resetRequested=false; active=true; state='STARTING'
    end
end
local function requestReset()
    if pauseRequested then return end
    if active then resetRequested=true; state='RESET REQUESTED'
    else resetRequested=false; active=true; state='RESETTING'; resetRequested=true end
end
local function requestEnd() pauseFarmingClock(); running=false; active=false; state='ENDING' end
local function clearCounters()
    kills=0; earnedCopper=0; farmingSeconds=0
    farmingSince=(active and state=='MONITOR') and os.time() or nil
    log('Counters and farming timer cleared')
end
-- Let ImGui retain the window position and size under its stable window ID.
-- /upshow expands and focuses the window without moving it.
local showRequested = true
local function requestShow()
    showRequested = true
    log('Restoring UP dashboard without changing its position')
end
mq.bind('/upshow', requestShow)
mq.bind('/upstart',requestStart)
mq.bind('/uppause',requestPause)
mq.bind('/upresume',requestResume)
mq.bind('/upreset',requestReset)
mq.bind('/upend',requestEnd)
mq.bind('/upclear',clearCounters)

local function render()
    ImGui.SetNextWindowPos(100, 100, 4) -- FirstUseEver only
    ImGui.SetNextWindowSize(410, 265, 4)
    if showRequested then
        ImGui.SetNextWindowCollapsed(false, 1)
        pcall(function() ImGui.SetNextWindowFocus() end)
        showRequested = false
    end
    local visible, windowOpen = ImGui.Begin('UP - Umbral Farm##up', true)
    if visible then
        ImGui.Text('Status: '..state)
        ImGui.Text('Zone: '..zone())
        ImGui.Text(string.format('Own/pet kills: %d',kills))
        ImGui.Text('Loot sold: '..formatMoney(earnedCopper))
        local secs=farmingElapsed()
        ImGui.Text(string.format('Farming time: %dh %02dm',math.floor(secs/3600),math.floor(secs%3600/60)))
        local platPerHour=secs>0 and (earnedCopper/1000)*3600/secs or 0
        ImGui.Text(string.format('Platinum/hour: %.1fp',platPerHour))
        ImGui.Text(string.format('Resets: %d', recoveries))
        if state == 'MONITOR' then
            local moveIdle = math.max(0, now() - lastMovedAt)
            local killIdle = math.max(0, now() - lastKillAt)
            local limit = C.autoResetMinutes * 60
            local moveRemaining = math.max(0, limit - moveIdle)
            local killRemaining = math.max(0, limit - killIdle)
            ImGui.Text(string.format('Movement (100+ units): reset in %dm %02ds',
                math.floor(moveRemaining / 60), moveRemaining % 60))
            ImGui.Text(string.format('Own/pet kills: reset in %dm %02ds',
                math.floor(killRemaining / 60), killRemaining % 60))
        end
        local minutes = ImGui.InputInt('Auto-reset after (min)', C.autoResetMinutes, 1, 5)
        if type(minutes) == 'number' then
            C.autoResetMinutes = math.max(1, math.min(240, math.floor(minutes)))
        end
        ImGui.Separator()
        if ImGui.Button('START') then requestStart() end
        ImGui.SameLine()
        if ImGui.Button('PAUSE') then requestPause() end
        ImGui.SameLine()
        if ImGui.Button('RESUME') then requestResume() end
        ImGui.SameLine()
        if ImGui.Button('RESET') then requestReset() end
        ImGui.SameLine()
        if ImGui.Button('END') then requestEnd() end
        if ImGui.Button('Reset Counts') then clearCounters() end
    end
    ImGui.End()
    -- Closing the dashboard is not END. Explicit END button is authoritative;
    -- always pass true to Begin() next frame so a clicked X can be reopened.
end
mq.imgui.init('up_window',render)

local function executeCycle(useExistingExpedition)
    local ok=false
    for attempt=1,C.maxRetries do
        if interrupt() then break end
        log(string.format('Travel attempt %d/%d (%s)',attempt,C.maxRetries,
            useExistingExpedition and 'existing expedition' or 'new expedition'))
        if reachBazaar() and not interrupt() then
            local traveled = reachUmbral(useExistingExpedition and 'expedition' or 'waypoint')
            if traveled and not interrupt() then
                local ready = useExistingExpedition or getDZ()
                if ready and not interrupt() and startTAC() then ok=true; break end
            end
        end
        if not active or state=='DZ UNVERIFIED' or state=='IMPORT FAILED' then break end
        if not sleep(1500) then break end
    end
    if not ok then
        pauseFarmingClock()
        if active and not resetRequested then
            active=false
            if state~='IMPORT FAILED' then state='STOPPED'; log('Travel failed; stopped to avoid looping blindly') end
        end
        return
    end
    monitorAndRecover()
end

local function startSmart()
    if not fullyInUP() then
        executeCycle(false)
        return
    end
    local dz = expeditionStatus()
    if dz == 'unknown' then
        -- Custom server/client may not expose expedition status reliably.
        -- Never send a character already in UP to Bazaar on an uncertain reading.
        if not synchronizeWaypoints(false) then
            if active and not resetRequested then active=false end
            return
        end
        state='DZ UNVERIFIED'; active=false
        log('Cannot verify expedition status in UP. Staying here; press RESUME if inside the expedition.')
        return
    end
    if dz == 'outside' then
        log('Already in public UP; requesting expedition locally, no Bazaar travel.')
        if not getDZ() then
            if active and not resetRequested then active=false; state='STOPPED' end
            return
        end
    else
        log('Already inside UP expedition; starting locally, no Bazaar travel.')
    end
    if not startTAC() then
        if active and not resetRequested then
            active=false
            if state~='IMPORT FAILED' then state='STOPPED' end
        end
        return
    end
    monitorAndRecover()
end

-- Idle synchronization once per observed UP arrival, including Lua startup.
local idleArrivalHandled = false
local idleArrivalAt = nil
local lastIdleDZ = nil
log('Dashboard loaded. Press START when ready.')

while running do
    mq.doevents(); updateSales()
    if not fullyInUP() then
        idleArrivalHandled=false; idleArrivalAt=nil; lastIdleDZ=nil
    elseif not active then
        local dz=expeditionStatus()
        if lastIdleDZ and dz ~= lastIdleDZ and dz ~= 'unknown' then
            idleArrivalHandled=false; idleArrivalAt=nil
        end
        lastIdleDZ=dz
    end
    if pauseRequested then
        pauseRequested=false
        if stopTAC() then
            state='PAUSED'
            log('Paused: TAC and monitoring stopped; RESUME to continue.')
        end
    elseif resetRequested then
        resetRequested=false
        -- If TAC stop is not configured, do not attempt travel.
        if resetCycle() then active=true; executeCycle(true) end
        idleArrivalHandled=fullyInUP()
    elseif active and state=='STARTING' then
        startSmart()
        idleArrivalHandled=fullyInUP()
    elseif active and state=='RESUMING' then
        idleArrivalHandled=fullyInUP()
        if resumeTAC() then
            monitorAndRecover()
        end
    elseif not active and fullyInUP() and not idleArrivalHandled then
        idleArrivalAt = idleArrivalAt or now()
        if now()-idleArrivalAt >= 4 then
            idleArrivalHandled=true
            local priorState=state
            log('UP arrival: synchronizing 28 waypoints without starting TAC.')
            if synchronizeWaypoints(true) then
                if not active then state=priorState end
            elseif not active and not pauseRequested and not resetRequested and fullyInUP() then
                state='IMPORT FAILED'
            end
        end
        mq.delay(100)
    else
        mq.delay(100)
    end
end
if validCommand(C.tacStopCommand) then doCommand(C.tacStopCommand) end
mq.cmd('/nav stop')
mq.imgui.destroy('up_window')
for _,name in ipairs({'/upstart','/uppause','/upresume','/upreset','/upend','/upclear','/upshow'}) do mq.unbind(name) end
mq.unevent('UPKill1'); mq.unevent('UPKill2'); mq.unevent('UPSale'); mq.unevent('UPReady'); mq.unevent('UPWaypointImported'); mq.unevent('UPWaypointCleared'); mq.unevent('UPWaypointError')
log('Ended.')
