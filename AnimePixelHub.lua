--[[
    Anime Pixel Defense Hub
    Match:         auto start / skip / 3x speed, anti AFK, auto replay / leave / next act
    Macro:         record + play (place, upgrade, sell, targeting, abilities)
    Auto Play:     place around a point on the track, upgrade by priority, sell
    Custom Traits: swap the traits of your equipped units
    UI: Obsidian (local copy in workspace, GitHub fallback)
]]

if not game:IsLoaded() then game.Loaded:Wait() end

local genv = getgenv and getgenv() or _G
if genv.APDHub then
    local old = genv.APDHub
    if old.Unload then pcall(old.Unload) end
    old.Running = false
end

local Hub = { Running = true, Connections = {} }
genv.APDHub = Hub

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")
local VirtualUser = game:GetService("VirtualUser")
local LP = Players.LocalPlayer

local DIR = "APDHub"
local MACRO_DIR = DIR .. "/macros"
local AUTOSAVE = DIR .. "/autosave.json"

-- false once this copy is unloaded or a newer one was started
local function alive() return Hub.Running and genv.APDHub == Hub end

local function conn(sig, fn)
    local c = sig:Connect(fn)
    table.insert(Hub.Connections, c)
    return c
end

local function loop(interval, fn)
    task.spawn(function()
        while alive() do
            local ok, err = pcall(fn)
            if not ok then warn("[APDHub] " .. tostring(err)) end
            task.wait(interval)
        end
    end)
end

------------------------------------------------------------------------
-- The game: one shared table holds the whole client side. Runs are played
-- out on this side, so the hub reads that table and calls the same
-- functions your clicks do.
------------------------------------------------------------------------
local CS
do
    local t0 = os.clock()
    repeat
        local scripts, gui = LP:FindFirstChild("PlayerScripts"), LP:FindFirstChild("PlayerGui")
        local root = scripts and scripts:FindFirstChild("PixelTDClient")
        local module = root and root:FindFirstChild("ClientState")
        if module and gui and gui:FindFirstChild("PixelTD") then
            local ok, s = pcall(require, module)
            if ok and type(s) == "table" and s.G and s.Data and s.Towers and s.Traits and s.tryPlace
                and s.upgradeUnit and s.traitsFor and s.startGame then
                CS = s
            end
        end
        if not CS then task.wait(0.25) end
    until CS or not alive() or os.clock() - t0 > 60
end
if not CS then
    if genv.APDHub == Hub then genv.APDHub = nil end
    warn("[APDHub] Anime Pixel Defense isn't loaded here, so the hub stopped")
    return
end
local G = CS.G

------------------------------------------------------------------------
-- UI library
------------------------------------------------------------------------
local REPO = "https://raw.githubusercontent.com/deividcomsono/Obsidian/refs/heads/main/"
local function loadLib(localPath, remote)
    if isfile and isfile(localPath) then
        local ok, lib = pcall(function() return loadstring(readfile(localPath))() end)
        if ok and lib then return lib end
    end
    return loadstring(game:HttpGet(REPO .. remote))()
end

local Library = loadLib("JDRS/ignore/L", "Library.lua")
local ThemeManager = loadLib("JDRS/ignore/T", "addons/ThemeManager.lua")

-- another copy started while this one was loading: let the newest one win
if not alive() then return end
local Toggles, Options = Library.Toggles, Library.Options
Hub.Library = Library

local function notify(msg, time)
    pcall(function() Library:Notify(msg, time or 4) end)
end

local function T(name) return Toggles[name] and Toggles[name].Value end
local function O(name) return Options[name] and Options[name].Value end

------------------------------------------------------------------------
-- Shared game helpers
------------------------------------------------------------------------
-- Game functions `require` modules while they run, which Roblox refuses for
-- a script at the executor's level: drop to the game's level for the call,
-- then go back up (the menu needs that).
local setLevel = setthreadidentity or setidentity or set_thread_identity
local getLevel = getthreadidentity or getidentity or get_thread_identity
local function asGame(fn, ...)
    local old = getLevel and getLevel() or 8
    if setLevel then setLevel(2) end
    local res = table.pack(pcall(fn, ...))
    if setLevel then setLevel(old) end
    if not res[1] then
        warn("[APDHub] " .. tostring(res[2]))
        return nil
    end
    return table.unpack(res, 2, res.n)
end

local function inRun() return G.state == "playing" and not G.tutorial end
local function isPvp() return G.runVariant == "pvp" end
local function wave() return G.wave or 0 end

-- Which run this is and how far into the current wave it is, in game
-- seconds (so the game speed doesn't matter).
local Run = { id = 0, wave = 0 }
local function track()
    if not inRun() then
        Run.on = false
    elseif not Run.on or Run.towers ~= G.towers then -- every run starts with a fresh list
        Run.id += 1
        Run.on, Run.towers, Run.wave = true, G.towers, wave()
        if Run.wave == 0 then
            Run.waveAt = G.gameT or 0
        else -- joined in the middle: known only while the wave is running
            Run.waveAt = G.waveActive and (G.gameT or 0) - (G.waveClock or 0) or nil
        end
    elseif wave() ~= Run.wave then
        Run.wave = wave()
        Run.waveAt = (G.gameT or 0) - (G.waveClock or 0)
    end
end
local function sinceWave()
    track() -- the wave may have changed since the last look
    return Run.waveAt and (G.gameT or 0) - Run.waveAt or nil
end

-- the game's names; two units share one, so those also show their id
local nameUses = {}
for _, t in pairs(CS.Towers) do
    local n = t.stats and t.stats.name
    if n then nameUses[n] = (nameUses[n] or 0) + 1 end
end
local function unitName(id)
    local n = CS.Towers[id] and CS.Towers[id].stats and CS.Towers[id].stats.name
    if not n then return tostring(id) end
    return nameUses[n] > 1 and ("%s (%s)"):format(n, id) or n
end

-- unit ids: what you brought into this run, or what's equipped in the menu
local function loadout()
    if G.state == "playing" then return G.loadout or {} end
    local ok, list = pcall(CS.ownedLoadout)
    return ok and type(list) == "table" and list or {}
end

-- your placed units, oldest first (not teammates' or ones units spawn)
local function myUnits()
    local list = {}
    for _, t in ipairs(G.towers) do
        if t.serial and not (t.remote or t.subtower or t.minion or t.companionOf) then table.insert(list, t) end
    end
    return list
end
local function onField(t) return table.find(G.towers, t) ~= nil end

local function placeLimit(id)
    local ok, n = pcall(CS.maxPlacedFor, id)
    return ok and n or CS.Towers[id].stats.maxPlaced or 99
end

-- Places a unit like clicking its slot and then the field: the game pays,
-- builds it with its traits and tells the server. Returns the unit, or nil
-- and what's in the way.
local function placeUnit(id, x, y)
    if not inRun() then return nil, "run" end
    if G.talking or G.aiming then return nil, "busy" end
    if not table.find(G.loadout or {}, id) then return nil, "loadout" end
    local stats, count = CS.Towers[id].stats, 0
    for _, t in ipairs(myUnits()) do if t.id == id then count += 1 end end
    if count >= placeLimit(id) then return nil, "limit" end
    -- picking it up checks the full price, putting it down the price there
    if G.money < math.max(CS.placeCost(id, stats), CS.placeCost(id, stats, x, y)) then return nil, "money" end
    if not CS.canPlace(x, y, true) then return nil, "spot" end
    if stats.requiresHill and CS.isOnHill and not CS.isOnHill(x, y) then return nil, "spot" end

    local before, held, selected = G.serial or 0, G.placing, G.selected
    asGame(function()
        CS.startPlacing(id)
        if G.placing == id then CS.tryPlace(x, y) end
    end)
    asGame(function()
        if G.placing then CS.cancelPlacing() end
        -- hand back what you were holding or had open
        if held then
            CS.startPlacing(held)
        elseif selected and onField(selected) then
            CS.selectTower(selected)
        end
    end)
    for _, t in ipairs(myUnits()) do
        if t.id == id and t.serial > before then return t end
    end
    return nil, "refused"
end

-- true = upgraded, false = not yet (money), nil = maxed or gone
local function upgradeUnit(t)
    if not onField(t) or t.def.selfUpgrade then return nil end
    local price = CS.upgradeCost(t)
    if not price then return nil end
    if G.money < price then return false end
    return asGame(CS.upgradeUnit, t) == true
end

local function sellUnit(t)
    if onField(t) then asGame(CS.sellTower, t) end
    return not onField(t)
end

local function setTarget(t, to)
    t.priority = to
    if t.serial and not G.testMode then CS.Remotes.RunAction:FireServer("priority", t.serial, to) end
    if G.selected == t and CS.refreshPanel then asGame(CS.refreshPanel) end
end

local function abilityReady(t)
    local ability = asGame(CS.abilityOf, t)
    if not ability or not t.look.ability then return false end
    if ((G.abilityCd or {})[ability.group or t.id] or 0) > 0 then return false end
    return not (t.look.abilityBlocked and asGame(t.look.abilityBlocked, t, CS.towerCtx))
end

-- aim = { x, y } for the units whose ability you point somewhere
local function useAbility(t, aim)
    if aim then
        t.aimPick = { aim[1], aim[2] }
    elseif t.look.beginAim then
        t.autoUse = true -- no spot saved: the unit picks one itself
    end
    local used = asGame(CS.useAbility, t) == true
    t.aimPick, t.autoUse = nil, nil
    return used
end

------------------------------------------------------------------------
-- Window
------------------------------------------------------------------------
local Window = Library:CreateWindow({
    Title = "Anime Pixel Hub",
    Footer = "Anime Pixel Defense",
    Center = true,
    AutoShow = true,
    ToggleKeybind = Enum.KeyCode.RightControl,
})
local Tabs = {
    Match = Window:AddTab("Match", "swords"),
    Macro = Window:AddTab("Macro", "list-video"),
    Auto = Window:AddTab("Auto Play", "bot"),
    Traits = Window:AddTab("Custom Traits", "sparkles"),
    Settings = Window:AddTab("Settings", "settings"),
}

local labels, shownText = {}, {}
local function setLabel(key, s)
    if labels[key] and shownText[key] ~= s then
        shownText[key] = s
        labels[key]:SetText(s)
    end
end

local function savedState()
    local ok, d = pcall(function() return HttpService:JSONDecode(readfile(AUTOSAVE)) end)
    d = ok and type(d) == "table" and d or {}
    return { t = d.t or {}, o = d.o or {}, traits = d.traits or {} }
end

------------------------------------------------------------------------
-- MATCH tab
------------------------------------------------------------------------
local Match = { won = 0, lost = 0 }

local function waveCount() -- endless modes: math.huge
    local ok, n = pcall(CS.Config.waveCount, G.runMode, G.runMap, G.runAct, G.runVariant)
    return ok and tonumber(n) or math.huge
end

-- the results screen with its RETRY / NEXT / MENU buttons (PvP and a few
-- special modes end on a screen of their own)
local function runOver()
    return (G.state == "won" or G.state == "lost") and CS.retryButton.Parent.Visible
end

-- These do what those three buttons do; in a squad it's a vote. False when
-- the game doesn't offer it, like RETRY after a won challenge.
local function replay(auto)
    if not runOver() or not CS.retryButton.Visible then return false end
    asGame(CS.retryResult, auto)
    return CS.squad ~= nil or not runOver()
end

local function nextAct()
    if not runOver() or not CS.nextButton.Visible then return false end -- only after a win
    if CS.squad then
        if not (CS.squad.votes and CS.squad.votes.mine) then asGame(CS.squadSend, "vote", "next") end
        return true
    end
    local maps = CS.ModeCatalog and CS.ModeCatalog[G.runMode] and CS.ModeCatalog[G.runMode].maps or {}
    for i, map in ipairs(maps) do
        if map.id == G.runMap then
            local act = (G.runAct or 1) + 1
            if act > map.acts then map, act = maps[i + 1], 1 end
            local units = CS.ownedLoadout()
            if not map or #units == 0 then return false end
            G.runMap, G.runAct = map.id, act
            asGame(CS.startGame, units, false)
            return not runOver()
        end
    end
    return false
end

local function toMenu()
    if G.state == "playing" then
        if CS.squad then return asGame(CS.squadSend, "vote", "forfeit") end
        asGame(CS.forfeit) -- lands in the menu, or on the end screen for an infinite run past wave 10
    end
    if not runOver() then return end
    asGame(function()
        if CS.squad then
            CS.squadSend("leave")
            CS.endSquad()
        end
        CS.clearField()
        CS.showMenu()
    end)
end

-- If you own a revive, the game holds a lost run and asks whether to use it.
-- This is the "GIVE UP" button of that question, while it's on screen.
local function reviveNo()
    local box = CS.overlayLayer and CS.overlayLayer:FindFirstChild("SecondChance")
    return box and box.Visible and box:FindFirstChild("GiveUp", true) or nil
end

do
    local M = Tabs.Match:AddLeftGroupbox("Game", "gamepad-2")
    M:AddToggle("AutoStart", { Text = "Auto start", Default = false,
        Tooltip = "Starts wave 1 right away instead of waiting for the countdown" })
    M:AddToggle("AutoSkip", { Text = "Auto skip wave", Default = false,
        Tooltip = "Skips the break between waves, and the rest of a wave as soon as the game allows it" })
    M:AddToggle("AutoSpeed", { Text = "Auto 3x speed", Default = false })
    M:AddToggle("AntiAFK", { Text = "Anti AFK", Default = true,
        Tooltip = "Stops Roblox from disconnecting you after 20 minutes without input" })
    M:AddDivider()
    M:AddLabel("When a run ends (first one on wins):", true)
    M:AddToggle("AutoRetry", { Text = "1. Auto replay", Default = false })
    M:AddToggle("AutoLeave", { Text = "2. Auto leave to menu", Default = false,
        Tooltip = "Also used if replay is on but the run can't be replayed" })
    M:AddToggle("AutoNext", { Text = "3. Auto next act", Default = false,
        Tooltip = "After a win: the next act, then the next map. Replays after a loss or when nothing is next." })
    M:AddSlider("EndDelay", { Text = "Delay after a run ends (s)", Default = 4, Min = 0, Max = 30, Rounding = 0 })
    M:AddButton({ Text = "Replay now", Func = function()
        if not replay(false) then notify("Only on the end screen of a run that has RETRY") end
    end })
    M:AddButton({ Text = "Back to menu now", DoubleClick = true,
        Tooltip = "In the middle of a run this is the game's FORFEIT", Func = toMenu })

    local I = Tabs.Match:AddRightGroupbox("Info", "info")
    for _, key in ipairs({ "wave", "cash", "base", "runs", "afk" }) do labels[key] = I:AddLabel("-", true) end
end

-- Anti AFK: a listener of Roblox's own on the Idled signal disconnects you
-- after 20 minutes without input, so that one gets switched off. Not every
-- executor can do that. Fake input resets the idle timer as well, each time
-- the signal fires (the first time after 2 minutes).
local Idle = { listeners = {} }
if getconnections then
    -- (looked up before the hub adds its own listener, so it's not in the list)
    local ok, list = pcall(getconnections, LP.Idled)
    for _, c in ipairs(ok and type(list) == "table" and list or {}) do
        local read, enabled = pcall(function() return c.Enabled end)
        if read and enabled == false then
            Idle.already = true -- by another anti AFK script: not ours to switch back on
        else
            table.insert(Idle.listeners, c)
        end
    end
end

local function blockKick(on)
    local off = 0
    for _, c in ipairs(Idle.listeners) do
        pcall(function()
            if on then c:Disable() else c:Enable() end
            if c.Enabled == false then off += 1 end
        end)
    end
    Idle.on = on
    Idle.blocked = off == #Idle.listeners and (off > 0 or Idle.already == true)
end

conn(LP.Idled, function(idleFor)
    if not Idle.on then return end
    -- idle for longer than since the last fake input: that one didn't count
    Idle.fails = Idle.sent ~= nil and idleFor > os.clock() - Idle.sent + 2
    Idle.sent = os.clock()
    pcall(function()
        VirtualUser:CaptureController()
        VirtualUser:ClickButton2(Vector2.new())
    end)
    pcall(function() -- a key that nothing uses
        local input = game:GetService("VirtualInputManager")
        input:SendKeyEvent(true, Enum.KeyCode.F15, false, game)
        input:SendKeyEvent(false, Enum.KeyCode.F15, false, game)
    end)
end)

-- presses SKIP like you would: once per break and once per wave
local function autoSkip()
    local key = ("%d %d %s"):format(Run.id, wave(), tostring(G.waveActive))
    if Match.pressed == key or G.talking then return end
    local ready
    if not G.waveActive then
        ready = T(wave() == 0 and "AutoStart" or "AutoSkip") and (G.waveTimer or 0) > 0
    elseif T("AutoSkip") and wave() < waveCount() then
        local after = CS.Config.waveSkipAfter
        ready = (G.waveGame or 0) >= (after and after(G.runVariant, G.runMap) or CS.WAVE_SKIP_EARLY or 15)
    end
    if ready then
        Match.pressed = key
        asGame(CS.pressSkip)
    end
end

loop(0.2, function()
    if not inRun() or isPvp() then return end
    autoSkip()
    -- (the host sets a squad's speed, and world bosses stay at x1)
    local top = CS.Config.MaxGameSpeed
    if T("AutoSpeed") and (G.speed or 1) < top and not CS.guest and not (CS.wbFight and CS.wbFight()) then
        G.speed = top
        if CS.speedButton then CS.speedButton.Text = "x" .. top end
        if CS.squad then asGame(CS.squadSend, "speed", top) end
    end
end)

loop(0.25, function()
    if inRun() then
        local last, t = waveCount(), sinceWave()
        setLabel("wave", ("Wave: %d%s%s"):format(wave(), last < math.huge and "/" .. last or "", t and (" (%ds)"):format(t) or ""))
        setLabel("cash", ("Cash: $%d"):format(G.money or 0))
        setLabel("base", ("Base health: %d/%d"):format(math.max(0, G.hp or 0), CS.Config.BaseHP))
    else
        setLabel("wave", "Wave: -")
        setLabel("cash", "Cash: -")
        setLabel("base", "Base health: -")
    end
    setLabel("runs", ("Since the hub started: %d won, %d lost"):format(Match.won, Match.lost))

    local antiAfk = T("AntiAFK") == true
    if antiAfk ~= Idle.on then blockKick(antiAfk) end
    setLabel("afk", "Anti AFK: " .. (not antiAfk and "off" or Idle.blocked and "idle kick blocked"
        or Idle.fails and "doesn't work in this executor" or "resets the idle timer"))

    local auto, delay = T("AutoRetry") or T("AutoLeave") or T("AutoNext"), O("EndDelay") or 4
    local no = reviveNo()
    Match.askedAt = no and (Match.askedAt or os.clock()) or nil
    if no and auto and os.clock() - Match.askedAt >= delay then firesignal(no.Activated) end

    if not runOver() then
        Match.endedAt, Match.triedAt = nil, nil
        return
    end
    if not Match.endedAt then
        Match.endedAt = os.clock()
        Match[G.state] += 1
    end
    -- if it doesn't go through: again in 3 s
    if not auto or os.clock() - Match.endedAt < delay or os.clock() - (Match.triedAt or -3) < 3 then return end
    local first = not Match.triedAt
    Match.triedAt = os.clock()
    if T("AutoRetry") and replay(true) then return end
    if T("AutoLeave") then return toMenu() end
    if T("AutoNext") and (nextAct() or replay(true)) then return end
    if first then notify("The game has no RETRY for this run") end
end)

------------------------------------------------------------------------
-- MACRO tab
------------------------------------------------------------------------
if makefolder then
    pcall(makefolder, DIR)
    pcall(makefolder, MACRO_DIR)
end

local Rec, Mac = { on = false }, { playing = false, press = 0 }

local function macroPath(name) return MACRO_DIR .. "/" .. name .. ".json" end

local function macroList()
    local names = {}
    local ok, files = pcall(listfiles, MACRO_DIR)
    for _, f in ipairs(ok and files or {}) do
        local n = f:match("([^/\\]+)%.json$")
        if n then table.insert(names, n) end
    end
    table.sort(names)
    return names
end

local function loadMacro(name)
    if not name or not isfile(macroPath(name)) then return nil end
    local ok, d = pcall(function() return HttpService:JSONDecode(readfile(macroPath(name))) end)
    return ok and type(d) == "table" and type(d.steps) == "table" and d or nil
end

local function saveMacro(name, info, steps)
    local d = { name = name, version = 1, recordedAt = os.time(), steps = steps }
    for k, v in pairs(info or {}) do d[k] = v end
    writefile(macroPath(name), HttpService:JSONEncode(d))
end

local function plural(n, word) return ("%d %s%s"):format(n, word, n == 1 and "" or "s") end

local function describeMacro(name)
    local d = loadMacro(name)
    if not d then return "No macro selected" end
    if #d.steps == 0 then return "Empty: turn Record on to fill it" end
    local units, seen = {}, {}
    for _, s in ipairs(d.steps) do
        if s.type == "place" and not seen[s.unit] then
            seen[s.unit] = true
            table.insert(units, unitName(s.unit))
        end
    end
    return ("%s%s: %s, up to wave %d\nUnits: %s"):format(d.map or "Any map", d.difficulty and " (" .. d.difficulty .. ")" or "",
        plural(#d.steps, "step"), d.steps[#d.steps].wave or 0, table.concat(units, ", "))
end

local function setStatus(s) setLabel("status", s) end
local function setAbilityStatus(s) setLabel("ability", s) end

-- Recording -----------------------------------------------------------
-- Every frame the field is compared with the last look at it, so anything
-- that places, upgrades, sells or retargets is caught, clicks and auto play
-- alike. Each step keeps the wave and the game seconds since it began.
local function startTarget(t) return t.look.pickTarget and "strong" or "first" end

local function recordFrame(early)
    local function add(s)
        s.wave, s.t = 0, 0 -- early: was already there when Record was pressed
        if not early then
            s.wave, s.t = wave(), math.max(0, math.floor((sinceWave() or 0) * 100 + 0.5) / 100)
        end
        table.insert(Rec.steps, s)
    end
    local units, here = myUnits(), {}
    for _, t in ipairs(units) do here[t] = true end
    -- sells first: something may already stand on the freed spot
    for t, k in pairs(Rec.seen) do
        if not here[t] and not k.gone then
            k.gone = true
            add({ type = "sell", target = k.ref, unit = t.id })
        end
    end
    for _, t in ipairs(units) do
        if not Rec.seen[t] then
            Rec.refs += 1
            Rec.seen[t] = { ref = Rec.refs, level = 1, target = startTarget(t) }
            add({ type = "place", ref = Rec.refs, unit = t.id, x = t.placeX or t.x, y = t.placeY or t.y })
        end
    end
    for _, t in ipairs(units) do
        local k = Rec.seen[t]
        if t.def.selfUpgrade then k.level = t.level end -- levels up on its own
        while k.level < t.level do
            k.level += 1
            add({ type = "upgrade", target = k.ref, unit = t.id })
        end
        if t.priority ~= k.target then
            k.target = t.priority
            add({ type = "target", target = k.ref, unit = t.id, to = t.priority })
        end
    end
end

local function startRecording()
    Rec = { on = true, name = O("MacroName"), run = Run.id, steps = {}, seen = {}, refs = 0,
        info = { map = G.runMap, mode = G.runMode, act = G.runAct, difficulty = G.runDifficulty, variant = G.runVariant } }
    recordFrame(true)
    Rec.early = Rec.refs

    -- abilities leave nothing to see on the field, so listen for them
    local rec, original = Rec, CS.useAbility
    local function listen(t)
        local aim, auto = t and t.aimPick, t and t.autoUse
        local used = original(t)
        if used == true and rec.on and not auto then
            if not rec.seen[t] then recordFrame() end
            local k = rec.seen[t]
            if k then
                table.insert(rec.steps, { type = "ability", target = k.ref, unit = t.id, wave = wave(),
                    t = math.max(0, math.floor((sinceWave() or 0) * 100 + 0.5) / 100),
                    aim = aim and { math.floor(aim[1] + 0.5), math.floor(aim[2] + 0.5) } or nil })
            end
        end
        return used
    end
    CS.useAbility = listen
    rec.unhook = function() if CS.useAbility == listen then CS.useAbility = original end end
end

local function stopRecording()
    if not Rec.on then return end
    Rec.on = false
    Rec.unhook()
    if #Rec.steps == 0 then
        setStatus("Nothing was recorded, so the macro wasn't changed")
        return
    end
    saveMacro(Rec.name, Rec.info, Rec.steps)
    setLabel("info", describeMacro(O("MacroName")))
    setStatus(("Saved %s to %s"):format(plural(#Rec.steps, "step"), Rec.name))
    notify(("Macro saved: %s"):format(plural(#Rec.steps, "step")))
end

-- Playing -------------------------------------------------------------
-- true once the run is at (or past) the moment a step was recorded
local function reached(s)
    local w = s.wave or 0
    if wave() ~= w then return wave() > w end
    local t = sinceWave()
    return t == nil or t >= (s.t or 0)
end

local WHY = {
    loadout = "isn't in your loadout",
    limit = "is at its placement limit",
    spot = "doesn't fit where it was recorded",
    refused = "couldn't be placed",
}

-- Abilities run on their own clock, whatever the other steps are waiting
-- on: each fires at its recorded wave + time, or as soon after that as its
-- unit is there and off cooldown.
local function runAbilities(list, refs, go)
    local waiting, i, used, skipped = {}, 1, 0, 0
    local function show()
        setAbilityStatus(("Abilities %d/%d%s"):format(used, #list, skipped > 0 and (", %d skipped"):format(skipped) or ""))
    end
    show()
    while go() and (list[i] or #waiting > 0) do
        while list[i] and reached(list[i]) do
            table.insert(waiting, { s = list[i], since = G.gameT or 0, next = 0 })
            i += 1
        end
        local keep, behind = {}, {}
        for _, e in ipairs(waiting) do
            local t, now = refs[e.s.target], os.clock()
            if t == false or (t and not onField(t)) or (G.gameT or 0) - e.since > 60 then
                skipped += 1
            elseif t and not behind[e.s.target] and now >= e.next and abilityReady(t) and useAbility(t, e.s.aim) then
                used += 1
            else
                if t and now >= e.next then e.next = now + 0.25 end
                behind[e.s.target] = true -- keeps one unit's abilities in order
                table.insert(keep, e)
            end
        end
        waiting = keep
        show()
        task.wait()
    end
end

local function playMacro(data)
    local run, press, steps = Run.id, Mac.press, data.steps
    local refs, ups, gone, taken = {}, {}, {}, {}
    local skipped, lastWhy = 0, nil
    Mac.playing = true

    local function go() return alive() and T("MacroPlay") and Mac.press == press and inRun() and Run.id == run end
    local function waitFor(fn)
        while go() do
            local r = fn()
            if r then return r end
            task.wait()
        end
    end

    -- Picking up a run that's already going (Play turned on again, hub run
    -- again): what the macro already sold isn't placed again, units already
    -- standing on their spot are reused, and abilities from waves that are
    -- over are dropped.
    local abilities = {}
    for _, s in ipairs(steps) do
        if s.type == "sell" and reached(s) then gone[s.target] = true end
    end
    for _, s in ipairs(steps) do
        if s.type == "ability" and not gone[s.target] and (s.wave or 0) >= wave() then table.insert(abilities, s) end
    end
    if #abilities > 0 then
        task.spawn(runAbilities, abilities, refs, go)
    else
        setAbilityStatus("")
    end

    local act = {}
    function act.place(s)
        refs[s.ref] = false
        if gone[s.ref] then return end
        for _, t in ipairs(myUnits()) do
            if not taken[t] and t.id == s.unit and math.abs((t.placeX or t.x) - s.x) < 2 and math.abs((t.placeY or t.y) - s.y) < 2 then
                taken[t], refs[s.ref] = true, t
                return
            end
        end
        refs[s.ref] = nil -- not known yet, so its abilities wait
        local why, since
        local got = waitFor(function()
            local t, reason = placeUnit(s.unit, s.x, s.y)
            if t then return t end
            if reason == "money" or reason == "busy" then why = nil return false end -- comes by itself
            if reason ~= why then why, since = reason, os.clock() end
            if reason == "refused" then task.wait(0.5) end -- no use asking every frame
            return (reason == "loadout" or reason == "limit" or os.clock() - since > 5) and "skip"
        end)
        if type(got) == "table" then
            taken[got], refs[s.ref] = true, got
        else
            refs[s.ref] = false
            if got == "skip" then
                skipped += 1
                lastWhy = unitName(s.unit) .. " " .. (WHY[why] or "couldn't be placed")
                    .. (why == "limit" and (" (%d)"):format(placeLimit(s.unit)) or "")
                notify(lastWhy)
            end
        end
    end
    function act.upgrade(s)
        ups[s.target] = (ups[s.target] or 0) + 1
        local t = refs[s.target]
        if not t then
            if not gone[s.target] then skipped += 1 end
        elseif t.level <= ups[s.target] then -- otherwise it already has this one
            waitFor(function()
                local done = upgradeUnit(t)
                return done or done == nil
            end)
        end
    end
    function act.target(s)
        local t = refs[s.target]
        if t and onField(t) and t.priority ~= s.to then setTarget(t, s.to) end
    end
    function act.sell(s)
        local t = refs[s.target]
        if t then waitFor(function() return sellUnit(t) end) end
        refs[s.target] = false
        gone[s.target] = true
    end

    for i, s in ipairs(steps) do
        if not go() then break end
        if act[s.type] then
            setStatus(("Step %d/%d: %s %s (wave %d)"):format(i, #steps, s.type, unitName(s.unit), s.wave or 0))
            waitFor(function()
                if T("MacroTiming") then return reached(s) end
                return not T("MacroWave") or wave() >= (s.wave or 0)
            end)
            if not go() then break end
            act[s.type](s)
            -- with Cash or Timing the gaps come from those
            if T("MacroTiming") or T("MacroWaitCash") then
                task.wait()
            else
                task.wait(O("MacroStepDelay") or 0.3)
            end
        end
    end
    if go() then
        setStatus(("Macro finished: %s%s"):format(plural(#steps, "step"),
            skipped > 0 and (", %d skipped%s"):format(skipped, lastWhy and " (" .. lastWhy .. ")" or "") or ""))
    end
    Mac.playing = false
end

do
    local M = Tabs.Macro:AddLeftGroupbox("Macro", "list-video")
    M:AddDropdown("MacroName", { Text = "Macro", Values = macroList(), Default = nil, AllowNull = true })
    M:AddButton({ Text = "Refresh list", Func = function() Options.MacroName:SetValues(macroList()) end })
    M:AddInput("MacroNew", { Text = "New macro name", Default = "", Placeholder = "name" })
    M:AddButton({ Text = "Create", Func = function()
        local n = tostring(O("MacroNew")):gsub("[^%w%-_ ]", "")
        if n == "" then return notify("Type a name first") end
        if isfile(macroPath(n)) then return notify("There's already a macro called " .. n) end
        saveMacro(n, nil, {})
        Options.MacroName:SetValues(macroList())
        Options.MacroName:SetValue(n)
    end })
    M:AddButton({ Text = "Delete selected", DoubleClick = true, Func = function()
        local n = O("MacroName")
        if n and delfile then pcall(delfile, macroPath(n)) end
        Options.MacroName:SetValues(macroList())
    end })
    labels.info = M:AddLabel("No macro selected", true)
    Options.MacroName:OnChanged(function()
        setLabel("info", describeMacro(O("MacroName")))
        if Mac.wrongMap then Mac.done, Mac.wrongMap = nil, nil end -- maybe this one fits the map
    end)

    local P = Tabs.Macro:AddRightGroupbox("Record / Play", "circle-play")
    P:AddToggle("MacroRecord", { Text = "Record", Default = false, Callback = function(v)
        if not v then return stopRecording() end
        local d = loadMacro(O("MacroName"))
        if not d then
            notify("Select or create a macro first")
            return Toggles.MacroRecord:SetValue(false)
        end
        if T("MacroPlay") then Toggles.MacroPlay:SetValue(false) end
        if #d.steps > 0 then notify(("Recording over %s (%s)"):format(O("MacroName"), plural(#d.steps, "step"))) end
    end })
    P:AddToggle("MacroPlay", { Text = "Play", Default = false, Callback = function(v)
        Mac.press += 1
        Mac.done, Mac.wrongMap = nil, nil -- on again: picks up where the run is
        if v and T("MacroRecord") then Toggles.MacroRecord:SetValue(false) end
    end })
    labels.status = P:AddLabel("Idle", true)
    labels.ability = P:AddLabel("", true)
    P:AddLabel("Both can be turned on in the menu: they start with your next run and Play repeats every run.", true)
    P:AddDivider()
    P:AddLabel("How each step waits (mix them):", true)
    P:AddToggle("MacroWaitCash", { Text = "Cash: when affordable", Default = true,
        Tooltip = "Each step runs as soon as you can pay for it, with no pause between steps" })
    P:AddToggle("MacroWave", { Text = "Waves: recorded wave", Default = true,
        Tooltip = "A step never runs before the wave it was recorded on" })
    P:AddToggle("MacroTiming", { Text = "Timing: recorded time", Default = false,
        Tooltip = "Waits until as far into the wave as when you recorded it. Uses the recorded wave too." })
    P:AddLabel("Cash only = each step the moment it's affordable, ignoring waves.", true)
    P:AddLabel("Abilities you use while recording always replay at the wave + time you used them.", true)
    P:AddSlider("MacroStepDelay", { Text = "Step delay (Cash and Timing off)", Default = 0.3, Min = 0, Max = 3, Rounding = 1 })
end

conn(RunService.Heartbeat, function()
    track()
    if Run.on and T("MacroRecord") and not Rec.on then startRecording() end -- from a run's very first frame
    if Rec.on and Run.on and Run.id == Rec.run then recordFrame() end
end)

loop(0.1, function()
    if T("MacroRecord") then
        if not Rec.on then
            setStatus("Recording starts with your next run")
        elseif not Run.on or Run.id ~= Rec.run then
            Toggles.MacroRecord:SetValue(false) -- the run is over: saves it
        else
            setStatus(("Recording %s: %s%s"):format(Rec.name, plural(#Rec.steps, "step"),
                Rec.early > 0 and (" (%s already down)"):format(plural(Rec.early, "unit")) or ""))
        end
    elseif T("MacroPlay") and not Mac.playing then
        if not Run.on then
            setStatus("Plays when your next run starts")
        elseif Mac.done ~= Run.id then
            local name = O("MacroName")
            local d = loadMacro(name)
            if not d or #d.steps == 0 then
                setStatus(d and "This macro is empty" or "Select a macro first")
            elseif isPvp() then
                setStatus("Macros are off in PvP")
            elseif d.map and d.map ~= G.runMap then
                Mac.done, Mac.wrongMap = Run.id, true
                local msg = ("%s was recorded on %s, this is %s"):format(name, d.map, tostring(G.runMap))
                setStatus(msg)
                notify(msg, 6)
            else
                Mac.done = Run.id
                task.spawn(function()
                    local ok, err = pcall(playMacro, d)
                    Mac.playing = false
                    if not ok then
                        warn("[APDHub] " .. tostring(err))
                        setStatus("The macro stopped: " .. tostring(err))
                    end
                end)
            end
        end
    end
end)

------------------------------------------------------------------------
-- AUTO PLAY tab
------------------------------------------------------------------------
-- A track is one line of pieces from where enemies come in (0%) to your
-- gate (100%), turns included. Units go around the point you pick on it,
-- closest spots first.
local MAX_ROWS = 30
local Auto = { noSpot = {} }

local function fieldWidth() return CS.fieldW or CS.VW end

-- tracks start a little off screen: that bit counts as the edge
local function trackPoint(pct)
    local x, y = CS.pathPos((CS.pathLen or 0) * pct / 100)
    return math.clamp(x, 0, fieldWidth()), y
end

local function areaRadius() return 25 + 1.75 * (O("PlaceCoverage") or 30) end

-- The closest free spot to the chosen point. If the area has none left it
-- widens step by step, so units still end up as near as possible.
local function findSpot(id)
    local stats = CS.Towers[id].stats
    local hillOnly = stats.requiresHill and CS.isOnHill
    local cx, cy = trackPoint(O("PlaceAlong") or 30)
    local side, radius, width = O("PlaceSide") or 20, areaRadius(), fieldWidth()
    while true do
        local bx, by, best
        for x = math.max(12, math.ceil(cx - radius)), math.min(width - 12, math.floor(cx + radius)), 3 do
            for y = math.max(36, math.ceil(cy - radius)), math.min(216, math.floor(cy + radius)), 3 do
                local d = (x - cx) ^ 2 + (y - cy) ^ 2
                if d <= radius * radius and (not best or d < best) and (CS.distToPath(x, y)) >= side
                    and CS.canPlace(x, y, true) and (not hillOnly or CS.isOnHill(x, y)) then
                    bx, by, best = x, y, d
                end
            end
        end
        if best then return bx, by end
        if radius > width then return nil end
        radius = radius * 1.5 + 10
    end
end

local function clearArea()
    if Hub.Area then Hub.Area:Destroy() Hub.Area = nil end
end

-- the chosen point and the area around it, drawn on the field
local function drawArea()
    clearArea()
    if not T("PlaceArea") or not inRun() then return end
    local x, y = trackPoint(O("PlaceAlong") or 30)
    local holder = Instance.new("Frame")
    holder.Name = "APDHubArea"
    holder.Size = UDim2.fromScale(1, 1)
    holder.BackgroundTransparency = 1
    local function circle(radius, color, transparency)
        local c = Instance.new("Frame")
        c.AnchorPoint = Vector2.new(0.5, 0.5)
        c.Position, c.Size = CS.P(x, y), CS.P(radius * 2, radius * 2)
        c.BackgroundColor3, c.BackgroundTransparency, c.BorderSizePixel = color, transparency, 0
        local round = Instance.new("UICorner")
        round.CornerRadius = UDim.new(1, 0)
        round.Parent = c
        c.Parent = holder
    end
    circle(areaRadius(), Color3.fromRGB(80, 200, 255), 0.75)
    circle(4, Color3.fromRGB(255, 255, 255), 0.1)
    holder.Parent = CS.rangeLayer
    Hub.Area = holder
    Auto.drawnFor = Run.id
end

-- Slots: "BLOODEDGE 1", "BLOODEDGE 2", ... one per copy you want placed.
-- The Nth one placed fills slot N.
local function limitId(id) return "Limit_" .. id end
local slotUnit = {}
local function slotList()
    local list = {}
    for _, id in ipairs(loadout()) do
        for k = 1, O(limitId(id)) or 0 do
            local slot = unitName(id) .. " " .. k
            slotUnit[slot] = { id = id, k = k }
            table.insert(list, slot)
        end
    end
    return list
end

-- the slots in the order picked in a list of rows, any others last
local function rowOrder(prefix, slots)
    local valid, seen, order = {}, {}, {}
    for _, s in ipairs(slots) do valid[s] = true end
    for i = 1, MAX_ROWS do
        local v = O(prefix .. i)
        if v and valid[v] and not seen[v] then seen[v] = true table.insert(order, v) end
    end
    for _, s in ipairs(slots) do
        if not seen[s] then seen[s] = true table.insert(order, s) end
    end
    return order
end
local function priorityOrder() return rowOrder("Prio", slotList()) end

-- false = not enough money for it yet
local function autoPlace(id)
    if G.money < CS.placeCost(id, CS.Towers[id].stats) then return false end
    local x, y = findSpot(id)
    local unit, why = nil, "spot"
    if x then unit, why = placeUnit(id, x, y) end
    if not unit and (why == "spot" or why == "refused") then Auto.noSpot[id] = os.clock() end -- again in 5 s
    return why ~= "money"
end

-- one step: a place, an upgrade, or wait for money
local function autoStep()
    local doPlace, doUp = T("AutoPlace"), T("AutoUpgrade")
    if not (doPlace or doUp) or not inRun() or isPvp() or Mac.playing or Auto.sold == Run.id then return end
    if CS.conveyorRun and CS.conveyorRun() then return end
    local anyUnit, allFirst, ownOrder = T("PlaceAny"), T("PlaceAllFirst"), T("PlaceOrder")
    local order, have = priorityOrder(), {}
    for _, t in ipairs(myUnits()) do
        have[t.id] = have[t.id] or {}
        table.insert(have[t.id], t)
    end
    local function copy(id, k) return have[id] and have[id][k] end
    local function canPlaceNow(id, k)
        return k <= placeLimit(id) and os.clock() - (Auto.noSpot[id] or -10) > 5
    end

    -- Units still to place, first one first. In your own placement order the
    -- 2nd row of a unit is its 2nd copy, whatever number that row shows.
    local left, rowsOf = {}, {}
    if doPlace then
        for _, slot in ipairs(ownOrder and rowOrder("Order", order) or order) do
            local id, k = slotUnit[slot].id, slotUnit[slot].k
            rowsOf[id] = (rowsOf[id] or 0) + 1
            if ownOrder then k = rowsOf[id] end
            if not copy(id, k) and canPlaceNow(id, k) then table.insert(left, id) end
        end
    end
    if anyUnit or allFirst then
        for _, id in ipairs(left) do
            if autoPlace(id) or not anyUnit then return end
        end
        if allFirst and left[1] then return end -- can't afford any of them yet
    end
    for _, slot in ipairs(order) do
        local s = slotUnit[slot]
        local t = copy(s.id, s.k)
        if t then
            if doUp and upgradeUnit(t) ~= nil then return end -- done, or saving for it
        elseif left[1] and not anyUnit and canPlaceNow(s.id, s.k) then
            return autoPlace(left[1])
        end
    end
end

local function sellAll()
    for _, t in ipairs(myUnits()) do sellUnit(t) end
end

do
    local P = Tabs.Auto:AddLeftGroupbox("Placement", "map-pinned")
    P:AddToggle("AutoPlace", { Text = "Auto place", Default = false })
    P:AddToggle("PlaceAny", { Text = "Place any available", Default = false,
        Tooltip = "On: places whatever you can afford right now. Off: saves up for the first unit in line" })
    P:AddToggle("PlaceOrder", { Text = "Placement order", Default = false,
        Tooltip = "On: pick the order units are placed in. Off: same order as the upgrade priority" })
    P:AddSlider("PlaceAlong", { Text = "Where on the track", Default = 30, Min = 0, Max = 100, Rounding = 0, Suffix = "%",
        Tooltip = "0% = where enemies come in, 100% = your gate. Follows every turn, so it works on any map." })
    P:AddSlider("PlaceCoverage", { Text = "Area size", Default = 30, Min = 0, Max = 100, Rounding = 0, Suffix = "%" })
    P:AddSlider("PlaceSide", { Text = "Min distance from the track", Default = 20, Min = 20, Max = 80, Rounding = 0 })
    P:AddToggle("PlaceArea", { Text = "Show the area on the map", Default = false })
    labels.track = P:AddLabel("", true)
    for _, id in ipairs({ "PlaceAlong", "PlaceCoverage" }) do Options[id]:OnChanged(function() drawArea() end) end
    Toggles.PlaceArea:OnChanged(function() drawArea() end)
    P:AddDivider()
    P:AddLabel("How many of each unit to place:", true)

    local limits = {}
    local function refreshLimits()
        local equipped, saved = {}, nil
        for _, id in ipairs(loadout()) do
            equipped[id] = true
            if not limits[id] then
                saved = saved or savedState().o
                local most = CS.Towers[id].stats.maxPlaced or 10
                limits[id] = P:AddSlider(limitId(id), { Text = unitName(id), Min = 0, Max = most, Rounding = 0,
                    Default = math.clamp(tonumber(saved[limitId(id)]) or most, 0, most),
                    Callback = function() if Auto.refreshLists then Auto.refreshLists() end end })
            end
        end
        for id, slider in pairs(limits) do slider:SetVisible(equipped[id] == true) end
    end

    -- only there while "Placement order" is on
    local R = Tabs.Auto:AddRightGroupbox("Placement order", "list-ordered")
    R:AddLabel("1 = placed first. Upgrades still follow the upgrade priority.", true)
    R:SetVisible(false)

    local U = Tabs.Auto:AddRightGroupbox("Upgrade priority", "list-ordered")
    U:AddToggle("AutoUpgrade", { Text = "Auto upgrade", Default = false })
    U:AddToggle("PlaceAllFirst", { Text = "Place all before upgrading", Default = true,
        Tooltip = "Off: each slot in the list is placed and maxed before the next one starts" })
    U:AddLabel("1 = first. Mix farms and damage however you like.", true)

    -- A list of rows, one per slot. Picking a slot that's in another row swaps
    -- the two. The function it returns matches the rows to getSlots(), keeping
    -- the order you picked.
    local function slotRows(box, prefix, getSlots)
        local rows, made, filling = {}, 0, false
        local function swapRows(i, slot)
            local old = rows[i]
            rows[i] = slot
            if filling or not slot then return end
            for j = 1, made do
                if j ~= i and rows[j] == slot then return Options[prefix .. j]:SetValue(old) end
            end
        end
        return function()
            local slots, used, saved = getSlots(), {}, nil
            filling = true
            for i = made + 1, math.min(#slots, MAX_ROWS) do
                box:AddDropdown(prefix .. i, { Text = "#" .. i, Values = {}, AllowNull = true,
                    Callback = function(v) swapRows(i, v) end })
                made = i
            end
            for i = 1, made do
                local op = Options[prefix .. i]
                local before = op.Value
                op:SetValues(slots)
                if i <= #slots then
                    saved = saved or savedState().o
                    local pick
                    for _, want in ipairs({ before or false, saved[prefix .. i] or false }) do
                        if want and not pick and table.find(slots, want) and not used[want] then pick = want end
                    end
                    for _, s in ipairs(slots) do
                        if not pick and not used[s] then pick = s end
                    end
                    if op.Value ~= pick then op:SetValue(pick) end
                    used[pick] = true
                elseif op.Value then
                    op:SetValue(nil)
                end
                op:SetVisible(i <= #slots)
            end
            filling = false
        end
    end
    local refreshUpgrades = slotRows(U, "Prio", slotList)
    local refreshPlacing = slotRows(R, "Order", priorityOrder) -- starts out as the upgrade order

    function Auto.refreshLists()
        refreshUpgrades()
        if T("PlaceOrder") then refreshPlacing() end
    end
    Toggles.PlaceOrder:OnChanged(function(on)
        R:SetVisible(on) -- first: a hidden box doesn't grow with its rows
        if on then refreshPlacing() end
    end)

    function Auto.refresh()
        refreshLimits()
        Auto.refreshLists()
    end
    Auto.refresh()

    local S = Tabs.Auto:AddRightGroupbox("Sell", "badge-dollar-sign")
    S:AddToggle("AutoSell", { Text = "Sell all at wave", Default = false,
        Tooltip = "Auto place and upgrade stop after that, until the next run" })
    S:AddSlider("SellWave", { Text = "Sell wave", Default = 20, Min = 1, Max = 100, Rounding = 0 })
    S:AddButton({ Text = "Sell all", DoubleClick = true, Func = function()
        if inRun() then sellAll() else notify("Only works in a run") end
    end })
end

loop(0.1, autoStep)

loop(0.5, function()
    -- a different loadout needs its own sliders and slots
    local key = table.concat(loadout(), ",")
    if key ~= Auto.loadout then
        Auto.loadout = key
        Auto.refresh()
    end
    if inRun() then
        local pct = O("PlaceAlong") or 30
        setLabel("track", ("%s: %d%% is %d of %d along the track"):format(tostring(G.runMap or "This map"), pct,
            (CS.pathLen or 0) * pct / 100, CS.pathLen or 0))
    else
        setLabel("track", "The area shows up once you're in a run")
    end
    if Hub.Area and (not inRun() or Auto.drawnFor ~= Run.id) then clearArea() end
    if T("PlaceArea") and inRun() and not Hub.Area then drawArea() end
    if T("AutoSell") and inRun() and not isPvp() and not Mac.playing and wave() >= (O("SellWave") or 20) and Auto.sold ~= Run.id then
        Auto.sold = Run.id
        sellAll()
    end
end)

------------------------------------------------------------------------
-- CUSTOM TRAITS tab
------------------------------------------------------------------------
-- The game asks ClientState.traitsFor(unit) which traits a unit has at the
-- moment it's placed. Apply swaps that function for one that answers with
-- your list; every other unit still goes to the game's own.
local MAX_SLOTS = 10
local traitName, traitId, TRAIT_NAMES = {}, {}, {}
for _, t in ipairs(CS.Traits.List) do
    traitName[t.id], traitId[t.name] = t.name, t.id
    table.insert(TRAIT_NAMES, t.name)
end

local function fromGame(f)
    local ok, src = pcall(debug.info, f, "s")
    return ok and tostring(src):find("PixelTDClient", 1, true) ~= nil
end
-- another script may have swapped it already: use the game's own if it was kept
local realTraits = CS.traitsFor
if not fromGame(realTraits) then
    for _, key in ipairs({ "APDRealTraits", "realTraitsFor" }) do
        local f = genv[key]
        if type(f) == "function" and fromGame(f) then realTraits = f break end
    end
end
genv.APDRealTraits = realTraits

local Traits = { active = {}, slots = {}, edited = {}, boxes = {}, shown = {} }

local function customTraits(id)
    local list = Traits.active[id]
    -- where the game ignores or hands out traits itself, leave that alone
    if list and not isPvp() and not (CS.conveyorRun and CS.conveyorRun()) and not (CS.dondRun and CS.dondRun()) then
        return table.clone(list)
    end
    return realTraits(id)
end

-- the traits you really have on the copy you equipped
local function savedTraits(id)
    local ok, uid = pcall(CS.battleUid, id)
    local entry = ok and uid and CS.Data.traited and CS.Data.traited[uid]
    return entry and entry.traits or {}
end

local function currentTraits(id)
    if CS.traitsFor == customTraits then return Traits.active[id] or savedTraits(id) end
    local ok, list = pcall(CS.traitsFor, id)
    return ok and list or savedTraits(id)
end

local function sameList(a, b) return table.concat(a, ",") == table.concat(b, ",") end

local function picked(id) -- the slots with a trait in them
    local list = {}
    for _, t in ipairs(Traits.slots[id] or {}) do if t then table.insert(list, t) end end
    return list
end

local function listNames(list) -- "Omnipotent x2, Range III"
    local count, out = {}, {}
    for _, t in ipairs(list) do
        if not count[t] then table.insert(out, t) end
        count[t] = (count[t] or 0) + 1
    end
    for i, t in ipairs(out) do out[i] = (traitName[t] or t) .. (count[t] > 1 and " x" .. count[t] or "") end
    return #out > 0 and table.concat(out, ", ") or "none"
end

local function effects(id, list) -- what they add up to, by the game's own maths
    local stats = CS.Towers[id].stats
    local ok, c = pcall(CS.Traits.combine, list, stats)
    if not ok then return "" end
    local out = {}
    local function times(name, m)
        if math.abs(m - 1) > 0.001 then
            table.insert(out, ("%s x%s"):format(name, (("%.2f"):format(m):gsub("%.?0+$", ""))))
        end
    end
    times("damage", c.dmg)
    times("range", c.rng)
    times("cooldown", c.cd)
    times("DOT", c.dot)
    if stats.waveIncome then times("cash", c.cash) end
    if c.crit > 0 then table.insert(out, ("crit chance +%d%%"):format(c.crit * 100 + 0.5)) end
    if c.critDmg > 0 then table.insert(out, ("crit damage +%d%%"):format(c.critDmg * 100 + 0.5)) end
    if c.placements then table.insert(out, ("only %d can be placed"):format(c.placements)) end
    return table.concat(out, ", ")
end

local function refreshBox(id)
    local box, slots = Traits.boxes[id], Traits.slots[id]
    for k = 1, math.max(#slots, #box.drops) do
        if not box.drops[k] then
            box.drops[k] = box.group:AddDropdown("Slot_" .. id .. "_" .. k, { Text = "Slot " .. k, Values = TRAIT_NAMES, AllowNull = true,
                Callback = function(v)
                    local mine, new = Traits.slots[id], v and traitId[v] or false
                    if k > #mine or mine[k] == new then return end
                    mine[k], Traits.edited[id] = new, true
                    refreshBox(id)
                end })
        end
        local want = slots[k] and traitName[slots[k]] or nil
        if box.drops[k].Value ~= want then box.drops[k]:SetValue(want) end
        box.drops[k]:SetVisible(k <= #slots)
    end

    local now, real, mine = currentTraits(id), savedTraits(id), picked(id)
    box.now:SetText("Now: " .. listNames(now) .. (sameList(now, real) and "" or " (custom)\nReal: " .. listNames(real)))
    local after = #mine > 0 and mine or real
    local fx = effects(id, after)
    box.total:SetText((#mine == 0 and "No slots filled: it keeps its real traits" or "Slots give: " .. (fx ~= "" and fx or "nothing"))
        .. (sameList(after, now) and "" or "\nNot applied yet"))
end

local function traitStatus()
    local on = {}
    for id in pairs(Traits.active) do table.insert(on, unitName(id)) end
    table.sort(on)
    setLabel("traits", CS.traitsFor == customTraits and #on > 0 and "Custom traits on: " .. table.concat(on, ", ")
        or "Custom traits are off")
end

local function makeBox(id)
    Traits.made = (Traits.made or 0) + 1
    local add = Traits.made % 2 == 1 and Tabs.Traits.AddRightGroupbox or Tabs.Traits.AddLeftGroupbox
    local box = { group = add(Tabs.Traits, unitName(id)), drops = {} }
    box.now = box.group:AddLabel("", true)
    box.total = box.group:AddLabel("", true)
    box.group:AddButton({ Text = "Add slot", Func = function()
        if #Traits.slots[id] >= MAX_SLOTS then return notify(("%d slots is the most"):format(MAX_SLOTS)) end
        table.insert(Traits.slots[id], false)
        Traits.edited[id] = true
        refreshBox(id)
    end }):AddButton({ Text = "Remove slot", Func = function()
        table.remove(Traits.slots[id])
        Traits.edited[id] = true
        refreshBox(id)
    end })
    Traits.boxes[id] = box
end

local function reloadTraits()
    Traits.shown = table.clone(loadout())
    local equipped = {}
    for _, id in ipairs(Traits.shown) do
        equipped[id] = true
        if not Traits.boxes[id] then makeBox(id) end
        -- your own picks stay; anything else follows what the unit has now
        if not Traits.edited[id] then Traits.slots[id] = table.clone(currentTraits(id)) end
        refreshBox(id)
    end
    for id, box in pairs(Traits.boxes) do box.group:SetVisible(equipped[id] == true) end
    traitStatus()
end

local function applyTraits()
    for _, id in ipairs(Traits.shown) do
        local list = picked(id)
        Traits.active[id] = #list > 0 and not sameList(list, savedTraits(id)) and list or nil
        if Traits.active[id] then Traits.edited[id] = true end -- remembered for next time
    end
    CS.traitsFor = next(Traits.active) and customTraits or realTraits
    for _, id in ipairs(Traits.shown) do refreshBox(id) end
    traitStatus()
    notify(next(Traits.active) and "Applied. Units get them when they're placed, so re-place any that are already down."
        or "Every unit has its real traits")
end

do
    local C = Tabs.Traits:AddLeftGroupbox("Equipped units", "sparkles")
    C:AddButton({ Text = "Reload equipped units", Func = function()
        reloadTraits()
        if #Traits.shown == 0 then notify("No units equipped") end
    end })
    C:AddButton({ Text = "Apply custom traits", Func = applyTraits })
    C:AddButton({ Text = "Back to real traits", Func = function()
        table.clear(Traits.active)
        CS.traitsFor = realTraits
        for _, id in ipairs(Traits.shown) do refreshBox(id) end
        traitStatus()
    end })
    labels.traits = C:AddLabel("Custom traits are off", true)
    C:AddLabel("Traits count from when a unit is placed. PvP ignores them.", true)
end

------------------------------------------------------------------------
-- SETTINGS
------------------------------------------------------------------------
function Hub.Unload()
    if not Hub.Running then return end
    stopRecording()
    Hub.Running = false
    if CS.traitsFor == customTraits then CS.traitsFor = realTraits end
    pcall(clearArea)
    blockKick(false)
    for _, c in ipairs(Hub.Connections) do pcall(function() c:Disconnect() end) end
    pcall(function() Library:Unload() end)
    if genv.APDHub == Hub then genv.APDHub = nil end
end

do
    local S = Tabs.Settings:AddLeftGroupbox("Menu", "menu")
    S:AddLabel("Menu key"):AddKeyPicker("MenuKeybind", { Default = "RightControl", NoUI = true, Text = "Menu keybind" })
    S:AddButton({ Text = "Unload", Func = Hub.Unload })
    Library.ToggleKeybind = Options.MenuKeybind
end

ThemeManager:SetLibrary(Library)
ThemeManager:SetFolder(DIR)
ThemeManager:ApplyToTab(Tabs.Settings)

-- everything but the record switch is remembered
local NO_SAVE = { MacroRecord = true, MacroNew = true, MenuKeybind = true }
local function saveable(k, v)
    if NO_SAVE[k] or k:find("^Slot_") or k:find("^ThemeManager_") then return false end
    local t = typeof(v)
    return t == "string" or t == "number" or t == "boolean"
end

local lastSaved
local function saveState()
    local d = savedState()
    for k, tg in pairs(Toggles) do if saveable(k, tg.Value) then d.t[k] = tg.Value end end
    for k, op in pairs(Options) do
        if op.Type ~= "KeyPicker" and op.Type ~= "ColorPicker" and saveable(k, op.Value) then d.o[k] = op.Value end
    end
    for id in pairs(Traits.edited) do d.traits[id] = Traits.slots[id] end
    local s = HttpService:JSONEncode(d)
    if s ~= lastSaved then
        lastSaved = s
        writefile(AUTOSAVE, s)
    end
end

do
    local d = savedState()
    for k, v in pairs(d.o) do
        -- (unit counts and both orders are restored when their rows are made)
        if Options[k] and saveable(k, v) and not k:find("^Limit_") and not k:find("^Prio%d")
            and not k:find("^Order%d") then
            pcall(function() Options[k]:SetValue(v) end)
        end
    end
    for id, list in pairs(d.traits) do
        if type(list) == "table" and CS.Towers[id] then
            local slots = {}
            for k, t in ipairs(list) do slots[k] = traitName[t] and t or false end
            Traits.slots[id], Traits.edited[id] = slots, true
        end
    end
    for k, v in pairs(d.t) do
        if Toggles[k] and saveable(k, v) then pcall(function() Toggles[k]:SetValue(v) end) end
    end
end
reloadTraits()

loop(3, saveState)

notify("Anime Pixel Hub loaded", 5)
