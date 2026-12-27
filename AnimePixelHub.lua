--[[
    Anime Pixel Defense Hub
    Match:           auto start / skip / 3x speed, anti AFK, auto replay / leave / next act
    Macro:           record + play (place, upgrade, sell, targeting, abilities)
    Auto Play:       place around a point on the track, upgrade by priority, sell
    Custom Traits:   swap the traits of your equipped units
    Deal or No Deal: auto floors, deals and new runs, its own auto play, traits per slot, your own units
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
local function isDond() return G.runVariant == "dond" end -- on a floor of Deal or No Deal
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
-- (Deal or No Deal hands out its own units, those are on its tab)
local function loadout()
    if G.state == "playing" and not isDond() then return G.loadout or {} end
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
    Dond = Window:AddTab("Deal or No Deal", "dices"),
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
    return { t = d.t or {}, o = d.o or {}, traits = d.traits or {}, dond = d.dond or {} }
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
    M:AddLabel("Deal or No Deal has its own switches for these three, on its tab.", true)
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

-- the switch of the tab that's in charge of this run
local function modeT(name) return T((isDond() and "Dond" or "") .. name) end

-- presses SKIP like you would: once per break and once per wave
local function autoSkip()
    local key = ("%d %d %s"):format(Run.id, wave(), tostring(G.waveActive))
    if Match.pressed == key or G.talking then return end
    local ready
    if not G.waveActive then
        ready = modeT(wave() == 0 and "AutoStart" or "AutoSkip") and (G.waveTimer or 0) > 0
    elseif modeT("AutoSkip") and wave() < waveCount() then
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
    if modeT("AutoSpeed") and (G.speed or 1) < top and not CS.guest and not (CS.wbFight and CS.wbFight()) then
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

local function fieldWidth() return CS.fieldW or CS.VW end

-- tracks start a little off screen: that bit counts as the edge
local function trackPoint(pct)
    local x, y = CS.pathPos((CS.pathLen or 0) * pct / 100)
    return math.clamp(x, 0, fieldWidth()), y
end

local function sellAll()
    for _, t in ipairs(myUnits()) do sellUnit(t) end
end

-- The hub has two auto plays that share nothing but this code: the one on this
-- tab for normal runs, and the one on the Deal or No Deal tab for that mode.
--   tab, title  where its boxes go, and what's in front of their names
--   about       what it's for, in the menu; elsewhere = shown in other runs
--   pre         in front of the names its settings are saved under
--   mine()      true while the run being played is its job
--   team()      { key, id } per unit; a key stays when the unit in it changes
--   most(u)     how many copies of a unit can be placed
--   placeAny    true = "Place any available" starts out on
-- and for a team that changes during a run:
--   unitOf(t)   which unit of the team a placed one counts as
--   busy()      true while it has to wait
--   memory      counts and orders by key, so that a slot that's away for a
--               while finds its settings again when it's back
local function newAutoPlay(cfg)
    local Auto = { noSpot = {} }
    local pre, memory = cfg.pre, cfg.memory
    local function on(name) return T(pre .. name) end
    local function val(name) return O(pre .. name) end
    local function playing() return inRun() and cfg.mine() end

    local function areaRadius() return 25 + 1.75 * (val("PlaceCoverage") or 30) end

    -- The closest free spot to the chosen point. If the area has none left it
    -- widens step by step, so units still end up as near as possible.
    local function findSpot(id)
        local stats = CS.Towers[id].stats
        local hillOnly = stats.requiresHill and CS.isOnHill
        local cx, cy = trackPoint(val("PlaceAlong") or 30)
        local side, radius, width = val("PlaceSide") or 20, areaRadius(), fieldWidth()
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

    function Auto.clearArea()
        if Auto.area then Auto.area:Destroy() Auto.area = nil end
    end

    -- the chosen point and the area around it, drawn on the field
    local function drawArea()
        Auto.clearArea()
        if not on("PlaceArea") or not playing() then return end
        local x, y = trackPoint(val("PlaceAlong") or 30)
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
        Auto.area = holder
        Auto.drawnFor = Run.id
    end

    -- Slots: "BLOODEDGE 1", "BLOODEDGE 2", ... one per copy you want placed.
    -- The Nth one placed fills slot N. In a team that changes they're called
    -- "S2#1" (slot 2, copy 1), and the menu shows the unit's name for it.
    local slotUnit = {}
    local function slotLabel(slot)
        local s = slotUnit[slot]
        return s and unitName(s.id) .. " " .. s.k or slot
    end
    local function copies(u) -- how many of it you want
        if not memory then return val("Limit_" .. u.key) or 0 end
        local most = cfg.most(u)
        return math.min(memory.count[u.key] or most, most)
    end
    local function slotList()
        local list = {}
        for _, u in ipairs(cfg.team()) do
            for k = 1, copies(u) do
                local slot = memory and u.key .. "#" .. k or unitName(u.id) .. " " .. k
                slotUnit[slot] = { id = u.id, k = k }
                table.insert(list, slot)
            end
        end
        return list
    end

    -- the slots in the order picked in a list of rows, any others last
    local function rowOrder(list, slots)
        local valid, seen, order = {}, {}, {}
        for _, s in ipairs(slots) do valid[s] = true end
        local kept = memory and memory[list]
        for i = 1, kept and #kept or MAX_ROWS do
            local v
            if kept then v = kept[i] else v = val(list .. i) end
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
    function Auto.step()
        local doPlace, doUp = on("AutoPlace"), on("AutoUpgrade")
        if not (doPlace or doUp) or not playing() or isPvp() or Mac.playing or Auto.sold == Run.id then return end
        if CS.conveyorRun and CS.conveyorRun() then return end
        if cfg.busy and cfg.busy() then return end
        local anyUnit, allFirst, ownOrder = on("PlaceAny"), on("PlaceAllFirst"), on("PlaceOrder")
        local order, have = priorityOrder(), {}
        local units = myUnits()
        if cfg.unitOf then table.sort(units, function(a, b) return a.serial < b.serial end) end
        for _, t in ipairs(units) do
            local id = cfg.unitOf and cfg.unitOf(t) or t.id
            have[id] = have[id] or {}
            table.insert(have[id], t)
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

    -- Menu ------------------------------------------------------------
    local function title(s) return cfg.title and cfg.title .. s:lower() or s end
    local function box(side, name, icon)
        local add = (side == "right" or cfg.title) and cfg.tab.AddRightGroupbox or cfg.tab.AddLeftGroupbox
        return add(cfg.tab, title(name), icon)
    end
    -- the second auto play starts out the way the Auto Play tab is set
    local from = memory and savedState() or { t = {}, o = {} }
    local function like(name, default)
        local v = from[type(default) == "boolean" and "t" or "o"][name]
        if type(v) == type(default) then return v end
        return default
    end

    local P = box("left", "Placement", "map-pinned")
    P:AddLabel(cfg.about, true)
    P:AddToggle(pre .. "AutoPlace", { Text = "Auto place", Default = like("AutoPlace", false) })
    P:AddToggle(pre .. "PlaceAny", { Text = "Place any available", Default = cfg.placeAny or like("PlaceAny", false),
        Tooltip = "On: places whatever you can afford right now. Off: saves up for the first unit in line" })
    P:AddToggle(pre .. "PlaceOrder", { Text = "Placement order", Default = like("PlaceOrder", false),
        Tooltip = "On: pick the order units are placed in. Off: same order as the upgrade priority" })
    P:AddSlider(pre .. "PlaceAlong", { Text = "Where on the track", Default = like("PlaceAlong", 30), Min = 0, Max = 100, Rounding = 0, Suffix = "%",
        Tooltip = "0% = where enemies come in, 100% = your gate. Follows every turn, so it works on any map." })
    P:AddSlider(pre .. "PlaceCoverage", { Text = "Area size", Default = like("PlaceCoverage", 30), Min = 0, Max = 100, Rounding = 0, Suffix = "%" })
    P:AddSlider(pre .. "PlaceSide", { Text = "Min distance from the track", Default = like("PlaceSide", 20), Min = 20, Max = 80, Rounding = 0 })
    P:AddToggle(pre .. "PlaceArea", { Text = "Show the area on the map", Default = like("PlaceArea", false) })
    labels[pre .. "track"] = P:AddLabel("", true)
    for _, name in ipairs({ "PlaceAlong", "PlaceCoverage" }) do Options[pre .. name]:OnChanged(function() drawArea() end) end
    Toggles[pre .. "PlaceArea"]:OnChanged(function() drawArea() end)
    P:AddDivider()
    P:AddLabel("How many of each unit to place:", true)

    local limits, setting = {}, false
    local function refreshLimits()
        local equipped, saved = {}, nil
        for _, u in ipairs(cfg.team()) do
            local key, most = u.key, cfg.most(u)
            equipped[key] = true
            if not limits[key] then
                saved = saved or savedState().o
                local want = memory and memory.count[key] or not memory and tonumber(saved["Limit_" .. key]) or most
                limits[key] = P:AddSlider(pre .. "Limit_" .. key, { Text = unitName(u.id), Min = 0, Max = most, Rounding = 0,
                    Default = math.clamp(want, 0, most),
                    Callback = function(v)
                        if setting then return end
                        -- all the way up = as many as whatever unit is there allows
                        if memory then memory.count[key] = v < limits[key].Max and v or nil end
                        if Auto.refreshLists then Auto.refreshLists() end
                    end })
            end
            if memory then
                local slider = limits[key]
                setting = true
                slider:SetText(unitName(u.id))
                if slider.Max ~= most then slider:SetMax(most) end
                slider:SetValue(math.min(memory.count[key] or most, most))
                setting = false
            end
        end
        for key, slider in pairs(limits) do slider:SetVisible(equipped[key] == true) end
    end

    -- only there while "Placement order" is on
    local R = box("right", "Placement order", "list-ordered")
    R:AddLabel("1 = placed first. Upgrades still follow the upgrade priority.", true)
    R:SetVisible(false)

    local U = box("right", "Upgrade priority", "list-ordered")
    U:AddToggle(pre .. "AutoUpgrade", { Text = "Auto upgrade", Default = like("AutoUpgrade", false) })
    U:AddToggle(pre .. "PlaceAllFirst", { Text = "Place all before upgrading", Default = like("PlaceAllFirst", true),
        Tooltip = "Off: each slot in the list is placed and maxed before the next one starts" })
    U:AddLabel("1 = first. Mix farms and damage however you like.", true)

    -- a slot the memory doesn't know yet goes right behind the one before it
    local function remember(list, slots)
        local kept = memory[list]
        for i, s in ipairs(slots) do
            if not table.find(kept, s) then
                table.insert(kept, i == 1 and 1 or table.find(kept, slots[i - 1]) + 1, s)
            end
        end
    end

    -- A list of rows, one per slot. Picking a slot that's in another row swaps
    -- the two. The function it returns matches the rows to getSlots(), keeping
    -- the order you picked.
    local function slotRows(group, list, getSlots)
        local prefix, rows, made, filling = pre .. list, {}, 0, false
        local function swapRows(i, slot)
            local old = rows[i]
            rows[i] = slot
            if filling or not slot then return end
            if memory and old then
                local kept = memory[list]
                local a, b = table.find(kept, old), table.find(kept, slot)
                if a and b then kept[a], kept[b] = slot, old end
            end
            for j = 1, made do
                if j ~= i and rows[j] == slot then
                    filling = true
                    Options[prefix .. j]:SetValue(old)
                    filling = false
                    return
                end
            end
        end
        return function()
            local slots, used, saved = getSlots(), {}, nil
            if memory then remember(list, slots) end
            local inOrder = memory and rowOrder(list, slots)
            filling = true
            for i = made + 1, math.min(#slots, MAX_ROWS) do
                group:AddDropdown(prefix .. i, { Text = "#" .. i, Values = {}, AllowNull = not memory,
                    FormatDisplayValue = memory and slotLabel, FormatListValue = memory and slotLabel,
                    Callback = function(v) swapRows(i, v) end })
                made = i
            end
            for i = 1, made do
                local op = Options[prefix .. i]
                local before = op.Value
                op:SetValues(slots)
                if i <= #slots then
                    local pick = inOrder and inOrder[i]
                    if not pick then
                        saved = saved or savedState().o
                        for _, want in ipairs({ before or false, saved[prefix .. i] or false }) do
                            if want and not pick and table.find(slots, want) and not used[want] then pick = want end
                        end
                        for _, s in ipairs(slots) do
                            if not pick and not used[s] then pick = s end
                        end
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
        if on("PlaceOrder") then refreshPlacing() end
    end
    local function showPlacing(shown)
        R:SetVisible(shown) -- first: a hidden box doesn't grow with its rows
        if shown then refreshPlacing() end
    end
    Toggles[pre .. "PlaceOrder"]:OnChanged(showPlacing)

    function Auto.refresh()
        refreshLimits()
        Auto.refreshLists()
    end
    if on("PlaceOrder") then R:SetVisible(true) end
    Auto.refresh()

    local S = box("right", "Sell", "badge-dollar-sign")
    S:AddToggle(pre .. "AutoSell", { Text = "Sell all at wave", Default = like("AutoSell", false),
        Tooltip = "Auto place and upgrade stop after that, until the next run" })
    S:AddSlider(pre .. "SellWave", { Text = "Sell wave", Default = like("SellWave", 20), Min = 1, Max = 100, Rounding = 0 })
    S:AddButton({ Text = "Sell all", DoubleClick = true, Func = function()
        if inRun() then sellAll() else notify("Only works in a run") end
    end })

    loop(0.1, Auto.step)

    loop(0.5, function()
        -- a different team needs its own sliders and slots
        local key = {}
        for i, u in ipairs(cfg.team()) do key[i] = ("%s:%s:%s"):format(u.key, u.id, tostring(cfg.most(u))) end
        key = table.concat(key, ",")
        if key ~= Auto.team then
            Auto.team = key
            Auto.refresh()
        end
        if playing() then
            local pct = val("PlaceAlong") or 30
            setLabel(pre .. "track", ("%s: %d%% is %d of %d along the track"):format(tostring(G.runMap or "This map"), pct,
                (CS.pathLen or 0) * pct / 100, CS.pathLen or 0))
        else
            setLabel(pre .. "track", inRun() and cfg.elsewhere or "The area shows up once you're in a run")
        end
        if Auto.area and (not playing() or Auto.drawnFor ~= Run.id) then Auto.clearArea() end
        if on("PlaceArea") and playing() and not Auto.area then drawArea() end
        if on("AutoSell") and playing() and not isPvp() and not Mac.playing and wave() >= (val("SellWave") or 20) and Auto.sold ~= Run.id then
            Auto.sold = Run.id
            sellAll()
        end
    end)
    return Auto
end

local normalPlay = newAutoPlay({
    tab = Tabs.Auto,
    pre = "",
    about = "For every run except Deal or No Deal. That mode has its own auto play, on its own tab.",
    elsewhere = "Waiting: this run uses the auto play on the Deal or No Deal tab",
    mine = function() return not isDond() end,
    team = function()
        local list = {}
        for i, id in ipairs(loadout()) do list[i] = { key = id, id = id } end
        return list
    end,
    most = function(u) return CS.Towers[u.id].stats.maxPlaced or 10 end,
})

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
local Dond = {} -- the Deal or No Deal tab, further down

local function customTraits(id)
    if isDond() then return Dond.traitsFor(id) or realTraits(id) end
    local list = Traits.active[id]
    -- PvP and the conveyor ignore traits: leave that alone
    if list and not isPvp() and not (CS.conveyorRun and CS.conveyorRun()) then return table.clone(list) end
    return realTraits(id)
end

-- only swapped while something needs it
local function syncTraits()
    local needed = next(Traits.active) or T("DondTraits") or T("DondOwn")
    CS.traitsFor = needed and customTraits or realTraits
end

local function savedTraits(id) -- the ones on the copy you equipped
    local ok, uid = pcall(CS.battleUid, id)
    local entry = ok and uid and CS.Data.traited and CS.Data.traited[uid]
    return entry and entry.traits or {}
end

local function currentTraits(id)
    if CS.traitsFor == customTraits or isDond() then return Traits.active[id] or savedTraits(id) end
    local ok, list = pcall(CS.traitsFor, id)
    return ok and list or savedTraits(id)
end

local function sameList(a, b) return table.concat(a, ",") == table.concat(b, ",") end

local function filled(slots) -- the slots with a trait in them
    local list = {}
    for _, t in ipairs(slots or {}) do if t then table.insert(list, t) end end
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

-- The buttons and dropdowns that edit one unit's traits, inside a box.
-- slotsOf() is the list they change: a trait id per slot, false while a slot is
-- empty. The function it returns shows that list.
local function traitRows(group, prefix, word, row, slotsOf, changed)
    local drops = {}
    group:AddButton({ Text = "Add " .. word, Func = function()
        if #slotsOf() >= MAX_SLOTS then return notify(("%d slots is the most"):format(MAX_SLOTS)) end
        table.insert(slotsOf(), false)
        changed()
    end }):AddButton({ Text = "Remove " .. word, Func = function()
        table.remove(slotsOf())
        changed()
    end })
    return function()
        local slots = slotsOf()
        for k = 1, math.max(#slots, #drops) do
            if not drops[k] then
                drops[k] = group:AddDropdown(prefix .. k, { Text = row .. " " .. k, Values = TRAIT_NAMES, AllowNull = true,
                    Callback = function(v)
                        local mine, new = slotsOf(), v and traitId[v] or false
                        if k > #mine or mine[k] == new then return end
                        mine[k] = new
                        changed()
                    end })
            end
            local want = slots[k] and traitName[slots[k]] or nil
            if drops[k].Value ~= want then drops[k]:SetValue(want) end
            drops[k]:SetVisible(k <= #slots)
        end
    end
end

local function refreshBox(id)
    local box = Traits.boxes[id]
    box.showSlots()
    local now, real, mine = currentTraits(id), savedTraits(id), filled(Traits.slots[id])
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
    local box = { group = add(Tabs.Traits, unitName(id)) }
    box.now = box.group:AddLabel("", true)
    box.total = box.group:AddLabel("", true)
    box.showSlots = traitRows(box.group, "Slot_" .. id .. "_", "slot", "Slot", function() return Traits.slots[id] end, function()
        Traits.edited[id] = true
        refreshBox(id)
    end)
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
        local list = filled(Traits.slots[id])
        Traits.active[id] = #list > 0 and not sameList(list, savedTraits(id)) and list or nil
        if Traits.active[id] then Traits.edited[id] = true end -- remembered for next time
    end
    syncTraits()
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
        syncTraits()
        for _, id in ipairs(Traits.shown) do refreshBox(id) end
        traitStatus()
    end })
    labels.traits = C:AddLabel("Custom traits are off", true)
    C:AddLabel("Traits count from when a unit is placed. PvP ignores them. For Deal or No Deal, use the traits on that tab.", true)
end

------------------------------------------------------------------------
-- DEAL OR NO DEAL tab
------------------------------------------------------------------------
-- That mode is a tower: every floor is a short run with units it hands out,
-- and between floors its own screens ask things (deals, popups, the shop). The
-- hub answers those by pressing their buttons, so the game does the rest.
local Rules = CS.Config.Dond
local TEAM = Rules and Rules.maxRoster or 6

Dond.traits = {}                                    -- slot 1-6 = its traits, like Traits.slots
Dond.own = {}                                       -- your own team: { id, traits } each
Dond.memory = { count = {}, Prio = {}, Order = {} } -- of its auto play
Dond.won, Dond.highest, Dond.lost, Dond.restarts = 0, 0, 0, 0 -- since the hub started: floors, runs, new runs after your floor
Dond.missed = 0 -- floors in a row that didn't count
Dond.pressAt, Dond.topAt, Dond.typedAt = 0, 0, 0

-- what the hub remembered of this tab, next to its switches and sliders
do
    local function list(v) return type(v) == "table" and v or {} end
    local function traits(v)
        local slots = {}
        for k, t in ipairs(list(v)) do slots[k] = traitName[t] and t or false end
        return slots
    end
    local d = list(savedState().dond)
    for slot = 1, TEAM do Dond.traits[slot] = traits(list(d.traits)[slot]) end
    for i, u in ipairs(list(d.own)) do
        if i <= TEAM and type(u) == "table" then
            Dond.own[i] = { id = type(u.id) == "string" and CS.Towers[u.id] and u.id or false, traits = traits(u.traits) }
        end
    end
    for name, to in pairs(Dond.memory) do
        for k, v in pairs(list(list(d.memory)[name])) do
            if type(v) == (name == "count" and "number" or "string") then to[k] = v end
        end
    end
    local at = list(d.at)
    if type(at.key) == "string" and type(at.ids) == "table" and type(at.slots) == "table" and #at.ids == #at.slots then Dond.at = at end
end
function Dond.save()
    return { traits = Dond.traits, own = Dond.own, memory = Dond.memory, at = Dond.at }
end

-- The run as the game has it right now: floor = the next one to play, roster =
-- its units, yen = your chips, deal = an offer that waits. Nil without a run,
-- or while the tower hasn't been opened yet.
local function liveRun()
    local ok, find = pcall(debug.getupvalue, CS.dondTraitsFor, 1)
    local run
    if ok and type(find) == "function" then
        ok, run = pcall(debug.getupvalue, find, 1)
    else -- not every executor can look there: your saved data has a copy
        run = CS.Data.dond
    end
    return type(run) == "table" and type(run.roster) == "table" and run or nil
end

-- every tower has its own maps, so those tell two runs apart
local function runKey(run)
    return table.concat(run.floors or {}, ",", 1, math.min(#(run.floors or {}), Rules.floors or 15))
end

-- A maxed unit can turn into another one for the rest of the floor. This gives
-- the unit it was before.
local function beforePromotion(id)
    local ok, was = pcall(function() return debug.getupvalue(CS.dondTraitsFor, 2)[id] end)
    return ok and was or id
end

-- Which slot each unit of the run belongs to: unit 1 starts in slot 1 and so
-- on. A unit that takes another's place takes over its slot. When two are fused
-- into one, the new one gets the slot of the first (or of the second, if only
-- that one has custom traits) and all the others keep theirs.
local function matchSlots(old, ids, offer)
    local function rarity(id) return CS.Towers[id] and (CS.Config.RarityRank or {})[CS.Towers[id].stats.rarity] or 0 end
    local inPlace = #ids == #old.ids -- no fuse: everyone's where they were, maybe upgraded
    for j, id in ipairs(ids) do
        local was = old.ids[j]
        if was and id ~= was and rarity(id) <= rarity(was) then inPlace = false end
    end
    if inPlace then return old.slots end

    local slots, free = {}, {}
    for j, slot in ipairs(old.slots) do free[slot] = old.ids[j] end
    local function take(j, slot) slots[j], free[slot] = slot, nil end
    for j, id in ipairs(ids) do
        for slot = 1, TEAM do
            if free[slot] == id then take(j, slot) break end
        end
    end
    for j, id in ipairs(ids) do
        if not slots[j] then
            local pick
            if offer and offer.to == id then
                for _, was in ipairs({ offer.unit or false, offer.unit2 or false }) do
                    for slot = 1, TEAM do
                        if free[slot] == was and (not pick or #filled(Dond.traits[pick]) == 0 and #filled(Dond.traits[slot]) > 0) then
                            pick = slot
                        end
                    end
                end
            end
            if not pick and old.slots[j] and free[old.slots[j]] then pick = old.slots[j] end
            for slot = 1, TEAM do
                if not pick and free[slot] then pick = slot end
            end
            local used = {}
            for _, slot in pairs(slots) do used[slot] = true end
            for slot = 1, TEAM do
                if not pick and not used[slot] then pick = slot end
            end
            take(j, pick or j)
        end
    end
    return slots
end

-- the run's units: { id, slot, traits = the ones it got from deals } each
local function roster()
    local run = liveRun() or CS.Data.dond
    if type(run) ~= "table" or type(run.roster) ~= "table" then
        local list = {}
        for slot, id in ipairs(Rules.start or {}) do list[slot] = { id = id, slot = slot, traits = {} } end
        return list
    end
    local ids, key, at = {}, runKey(run), Dond.at
    for j, u in ipairs(run.roster) do ids[j] = u.id end
    if not at or at.key ~= key then
        local slots = {}
        for j in ipairs(ids) do slots[j] = j end
        Dond.at = { key = key, ids = ids, slots = slots }
    elseif not sameList(ids, at.ids) then
        Dond.at = { key = key, ids = ids, slots = matchSlots(at, ids, Dond.offer) }
    end
    local list = {}
    for j, u in ipairs(run.roster) do list[j] = { id = u.id, slot = Dond.at.slots[j], traits = u.t or {} } end
    return list
end

local function owned(id) return id and CS.Towers[id] ~= nil and (tonumber((CS.Data.owned or {})[id]) or 0) > 0 end

-- What plays on the floors: { key, id, slots = its custom traits, real = the
-- traits it has without them } each. On a floor that's what it started with.
function Dond.team()
    local list, playing = {}, G.state == "playing" and isDond()
    local own = T("DondOwn")
    if playing then
        if Dond.brought == nil then -- the hub was started on this floor
            local ids = {}
            for _, u in ipairs(roster()) do ids[u.id] = true end
            Dond.brought = false
            for _, id in ipairs(G.loadout or {}) do if not ids[id] then Dond.brought = true end end
        end
        own = Dond.brought
    end
    local function add(u)
        if not playing or table.find(G.loadout or {}, u.id) then table.insert(list, u) end
    end
    if own then
        for i, u in ipairs(Dond.own) do
            if owned(u.id) then add({ key = "C" .. i, id = u.id, slots = u.traits, real = {} }) end
        end
        if #list > 0 or playing then return list end
    end
    for _, u in ipairs(roster()) do
        add({ key = "S" .. u.slot, id = u.id, slots = T("DondTraits") and Dond.traits[u.slot] or {}, real = u.traits })
    end
    return list
end

-- the custom traits of a unit on a floor, or nil to leave it to the game
function Dond.traitsFor(id)
    id = beforePromotion(id)
    for _, u in ipairs(Dond.team()) do
        if u.id == id then
            local list = filled(u.slots)
            return #list > 0 and list or nil
        end
    end
end

local function mostCopies(u) -- some traits lower it
    local stats, list = CS.Towers[u.id].stats, filled(u.slots)
    if #list == 0 then list = u.real end
    local ok, n = pcall(function() return CS.Config.placementCap(stats, #list > 0 and CS.Traits.combine(list, stats) or nil) end)
    return ok and n or stats.maxPlaced or 5
end

-- A placed unit counts as the one you placed, also after a promotion. The game
-- gives the new one the same serial number.
local placedAs = { run = 0 }
local function placedUnit(t)
    if placedAs.run ~= Run.id then placedAs = { run = Run.id } end
    if not placedAs[t.serial] then
        placedAs[t.serial] = table.find(G.loadout or {}, t.id) and t.id or beforePromotion(t.id)
    end
    return placedAs[t.serial]
end

-- Custom units: the tower starts a floor with startGame(its units). This hands
-- it yours instead.
local realStart
local function startWithMine(units, tutorial)
    if alive() and T("DondOwn") and isDond() and not tutorial then
        local mine = {}
        for _, u in ipairs(Dond.own) do
            if owned(u.id) then table.insert(mine, u.id) end
        end
        Dond.brought = #mine > 0
        if #mine > 0 then units = mine end
    end
    return realStart(units, tutorial)
end
function Dond.sync(off)
    if not off and T("DondOwn") then
        if not realStart then realStart, CS.startGame = CS.startGame, startWithMine end
    elseif realStart and CS.startGame == startWithMine then
        CS.startGame, realStart = realStart, nil
    end
end

-- Pressing buttons ----------------------------------------------------
-- Screen (the tower), Talk, Upgrade, Over, Top, Deal, Shop, Confirm or Promo,
-- while it's showing
local function screen(name)
    local g = CS.overlayLayer and CS.overlayLayer:FindFirstChild("Dond" .. name)
    return g and g.Visible and g or nil
end

local function buttonOn(gui, text) -- text is a pattern
    for _, b in ipairs(gui and gui:GetDescendants() or {}) do
        local label = b:IsA("TextButton") and b.Visible and b:FindFirstChildOfClass("TextLabel")
        if label and label.Text:find(text) then return b end
    end
end

-- clicks a button and gives the game `wait` seconds before the next one
local function click(b, wait)
    Dond.pressAt = os.clock() + wait
    asGame(function()
        if firesignal then return firesignal(b.Activated) end
        for _, c in ipairs(getconnections(b.Activated)) do c:Fire() end -- executors without firesignal
    end)
end

local function press(gui, text, wait)
    local b = buttonOn(gui, text)
    if b then click(b, wait) end
    return b ~= nil
end

local function say(s) setLabel("dondStatus", "Status: " .. s) end
local function endDelay() return O("DondEndDelay") or 3 end

-- "New run after beating floor": nil = never. A number counts once it's been
-- left alone for 3 s, so typing 15 isn't taken for a 1.
local function lastFloor(now)
    local n = math.floor(tonumber(O("DondLastFloor")) or 0)
    if n ~= Dond.typed then Dond.typed, Dond.typedAt = n, now end
    return n > 0 and now - Dond.typedAt >= 3 and n or nil
end

local RESULTS = { ["LUCKY!"] = true, ["JACKPOT!!"] = true, ["CURSED!"] = true, ["UNLUCKY..."] = true }
local function dealResult(gui) -- what the card says after No Deal
    for _, l in ipairs(gui:GetDescendants()) do
        if l:IsA("TextLabel") and RESULTS[l.Text] and l.Parent.Visible then
            for _, other in ipairs(l.Parent:GetChildren()) do
                if other ~= l and other:IsA("TextLabel") then return l.Text .. " " .. other.Text end
            end
            return l.Text
        end
    end
end

local function dealText(deal)
    if deal.kind == "trait" then
        return ("%s for %s"):format(traitName[deal.trait] or tostring(deal.trait), unitName(deal.unit))
    elseif deal.kind == "fuse" then
        return ("%s + %s into %s"):format(unitName(deal.unit), unitName(deal.unit2), unitName(deal.to))
    end
    return ("%s into %s"):format(unitName(deal.unit), unitName(deal.to))
end

local function dealStep(gui, run, now)
    if buttonOn(gui, "^OK$") then -- answered: the result is on the card
        Dond.okAt = Dond.okAt or now + 1.5
        if Dond.asked then
            setLabel("dondDeal", ("Last deal: %s. %s"):format(Dond.asked, Dond.took and "Deal!" or "No Deal: " .. (dealResult(gui) or "?")))
            Dond.asked = nil
        end
        if now >= Dond.okAt and (Dond.took ~= nil or T("DondNext")) then
            Dond.okAt = now + 3
            press(gui, "^OK$", 0.8)
        end
        return say("deal answered")
    end
    local deal = run and run.deal
    if not deal then return end
    local trait = deal.kind == "trait"
    if not T(trait and "DondNoTraits" or "DondUpgrades") then
        Dond.asked, Dond.took = nil, nil
        return say("waiting for you to answer the deal")
    end
    local text = dealText(deal)
    if now - Dond.topAt < 1 or Dond.asked == text and now - Dond.askedAt < 4 then return end
    -- too few chips (or the game keeps refusing): only No Deal gets you on
    Dond.tries = Dond.asked == text and Dond.tries + 1 or 1
    local yes = not trait and (deal.cost or 0) <= (run.yen or 0) and Dond.tries <= 3
    Dond.asked, Dond.askedAt, Dond.took = text, now, yes
    press(gui, yes and "^DEAL$" or "^NO DEAL$", 0.5)
    say(yes and "taking the upgrade" or trait and "declining the trait" or "not enough chips, so No Deal")
end

-- Starts over at floor 1, whatever the tower is asking right now. This is the
-- NEW RUN button of the game's "START A NEW RUN?" question.
local function newRun(run)
    local L = Dond.leaving
    if not L or L.key ~= runKey(run) then
        L = { key = runKey(run), tries = 0 }
        Dond.leaving = L
    end
    L.tries += 1
    if L.tries > 3 then
        Dond.leaving = nil
        Toggles.DondAgain:SetValue(false)
        return notify("The game doesn't start a new run, so Auto new run is off now", 8)
    end
    for _, name in ipairs({ "Top", "Deal", "Shop" }) do
        local g = screen(name)
        if g then g.Visible = false end
    end
    press(CS.overlayLayer:FindFirstChild("DondConfirm"), "^NEW RUN$", 4)
    say("starting a new run")
end

local function strength(id) -- rarest first, then how hard it hits at its first and last level
    local stats = CS.Towers[id].stats
    local function perSecond(s) return (s.damage or 0) / math.max(s.cooldown or stats.cooldown or 1, 0.1) end
    local best = 0
    for _, s in pairs(stats.upgradeStats or {}) do best = math.max(best, perSecond(s)) end
    return ((CS.Config.RarityRank or {})[stats.rarity] or 0) * 1e6 + perSecond(stats) + best
end

-- "PROMOTION!": a unit that hits its max level becomes one of up to three
-- others, and the floor stands still until one is picked.
local function pickPromotion(gui)
    local function middle(o) return o.Position.X.Scale + o.Size.X.Scale / 2 end
    if not Dond.called then
        Dond.called = {}
        for id, t in pairs(CS.Towers) do
            if t.stats and t.stats.name and not t.stats.minion then Dond.called[t.stats.name:upper()] = id end
        end
    end
    local cards, best, most = {}, nil, nil
    for _, o in ipairs(gui:GetDescendants()) do
        local id = o:IsA("TextLabel") and Dond.called[o.Text]
        if id then table.insert(cards, { x = middle(o), id = id }) end
    end
    for _, b in ipairs(gui:GetDescendants()) do
        local label = b:IsA("TextButton") and b.Visible and b:FindFirstChildOfClass("TextLabel")
        if label and label.Text == "PICK" then
            local s = 0
            for _, card in ipairs(cards) do -- the name above the button
                if math.abs(card.x - middle(b)) < 0.02 then s = strength(card.id) end
            end
            if not best or s > most then best, most = b, s end
        end
    end
    if best then click(best, 2) end
end

-- After a floor the game asks its server how it went, and until that's in the
-- tower still shows the old floor. Nil = not in yet.
local function floorResult(E, run, now)
    local over = screen("Over")
    if over then
        for _, l in ipairs(over:GetDescendants()) do
            if l:IsA("TextLabel") and l.Text:find("TOP OF THE TOWER") then return "won" end
        end
        return "lost"
    end
    if run and E.key and runKey(run) ~= E.key then return "lost" end -- it already made a new tower
    if run and run.floor > E.floor then return "won" end
    return now - E.at > 10 and "none" or nil
end

-- One look at the mode, at most one press.
local function dondStep()
    local now, run = os.clock(), liveRun()
    local auto, last = T("DondNext"), lastFloor(now)
    roster() -- moves the slots along when a deal changed the team
    if run and run.deal then Dond.offer = run.deal end

    if G.state == "playing" then
        if not isDond() then return say("not in this mode right now") end
        Dond.floor = Dond.floor or { floor = G.runAct or 1, key = run and runKey(run) }
        Dond.ended, Dond.left = nil, nil
        local gui = screen("Promo")
        if not gui then
            Dond.promoAt = nil
        elseif not T("DondPromote") or not (auto or T("DondAutoUpgrade")) then
            return say("a unit hit its max level: pick what it becomes")
        else
            Dond.promoAt = Dond.promoAt or now
            if now - Dond.promoAt > 0.6 and now >= Dond.pressAt then pickPromotion(gui) end
        end
        return say(("playing floor %d"):format(Dond.floor.floor))
    end
    Dond.brought = nil
    if Dond.floor then
        Dond.ended, Dond.floor = { at = now, floor = Dond.floor.floor, key = Dond.floor.key }, nil
    end

    local E, tower = Dond.ended, screen("Screen")
    if tower and not Dond.watching then -- did you close it, or did the game?
        Dond.watching = true
        for name, text in pairs({ Screen = "BACK$", Top = "^BACK$", Over = "^LATER$" }) do
            local b = buttonOn(CS.overlayLayer:FindFirstChild("Dond" .. name), text)
            if b then conn(b.Activated, function() Dond.left = true end) end
        end
    end
    if not tower then
        -- the game closes it when its server doesn't answer after a floor
        if auto and E and not Dond.left and G.state == "menu" and now - E.at > 5 and now >= Dond.pressAt and (E.opened or 0) < 3 then
            E.opened, Dond.pressAt = (E.opened or 0) + 1, now + 6
            asGame(function() CS.openDond(CS.dondShowResult) end)
        end
        return say("the tower isn't open")
    end
    if E and not E.result then
        E.result = floorResult(E, run, now)
        if not E.result then return say("waiting for the floor's result") end
        if E.result == "none" then
            Dond.missed += 1
        else
            Dond[E.result] += 1
            if E.result == "won" then Dond.highest = math.max(Dond.highest, E.floor) end
            Dond.missed = 0
        end
    end
    if Dond.leaving and run and runKey(run) ~= Dond.leaving.key then
        Dond.leaving, Dond.ended, E = nil, nil, nil
        Dond.restarts += 1
    end

    local top
    for _, name in ipairs({ "Confirm", "Talk", "Upgrade", "Over", "Top", "Deal", "Shop" }) do
        if screen(name) then top = name break end
    end
    if top ~= Dond.top then
        Dond.top, Dond.topAt = top, now
        Dond.asked, Dond.took, Dond.okAt = nil, nil, nil
    end
    if now < Dond.pressAt then return end
    local gui, age = top and screen(top), now - Dond.topAt

    if top == "Confirm" then
        return say("waiting for you")
    elseif top == "Talk" then
        if auto and age > 0.6 then press(gui, "%a", 0.6) end
        return say(auto and "closing the messages" or "waiting for you to read the message")
    elseif top == "Upgrade" then
        if auto and age > 1.5 then press(gui, "^OK$", 0.8) end
        return say(auto and "units upgraded" or "waiting for you")
    elseif top == "Over" then
        if not T("DondAgain") then return say("the run is over (Auto new run is off)") end
        if age > math.max(endDelay(), 1.5) then press(gui, "^NEW RUN$", 3) end
        return say("the run is over, starting a new one")
    end

    if T("DondAgain") and last and run and run.floor > last then
        local justNow = E and E.result == "won" and E.floor == run.floor - 1
        if not Dond.restartAt then
            Dond.restartAt = now + (justNow and math.max(endDelay(), 2) or 8)
            if not justNow then
                notify(("This run already beat floor %d, so a new run starts in 8 seconds. Turn off Auto new run to keep it."):format(last), 8)
            end
        end
        if now >= Dond.restartAt then return newRun(run) end
        return say(("floor %d is beaten, new run in %d s"):format(last, math.ceil(Dond.restartAt - now)))
    end
    Dond.restartAt = nil

    if top == "Deal" then
        return dealStep(gui, run, now)
    elseif top == "Top" then
        if auto and age > 2 then press(gui, "^INF MODE$", 1) end
        return say(auto and "going on in infinite mode" or "waiting for you")
    elseif top == "Shop" then
        if auto and age > 1 then press(gui, "^LEAVE$", 0.8) end
        return say(auto and "leaving the shop" or "waiting for you")
    end

    if not auto then return say("Auto next floor is off") end
    if Dond.missed >= 3 then
        Dond.missed = 0
        Toggles.DondNext:SetValue(false)
        return notify("The game didn't count this floor 3 times in a row, so Auto next floor is off now. Custom units or traits may be too strong for it.", 12)
    end
    local wait = math.max(E and E.at + endDelay() or 0, Dond.topAt + 1, Dond.typedAt + 3) - now
    if wait > 0 then return say(("next floor in %d s"):format(math.ceil(wait))) end
    if not press(tower, "^ENTER FLOOR", 2) then press(tower, "^START A RUN", 4) end
end

-- Menu ----------------------------------------------------------------
local function curses(run) -- "-10% damage, +5% cooldown"
    local out = {}
    for _, c in ipairs({ { "dmg", "damage", -1 }, { "rng", "range", -1 }, { "cd", "cooldown", 1 } }) do
        local sum, cap = 0, (Rules.curseCap or {})[c[1]]
        for name, n in pairs(type(run.curses) == "table" and run.curses or {}) do
            local curse = (Rules.curses or {})[name]
            sum += (curse and curse[c[1]] or 0) * (n == true and 1 or tonumber(n) or 0)
        end
        if cap then sum = c[3] < 0 and math.max(sum, cap) or c[3] > 0 and math.min(sum, cap) or sum end
        if sum ~= 0 then table.insert(out, ("%+d%% %s"):format(math.round(sum * 100), c[2])) end
    end
    return #out > 0 and table.concat(out, ", ") or "none"
end

-- everything you can pick from, rarest first
local function inventory()
    local list, rank = {}, CS.Config.RarityRank or {}
    for id in pairs(CS.Data.owned or {}) do
        local stats = CS.Towers[id] and CS.Towers[id].stats
        if stats and owned(id) and not stats.locked and not stats.minion then table.insert(list, id) end
    end
    table.sort(list, function(a, b)
        local ra, rb = rank[CS.Towers[a].stats.rarity] or 0, rank[CS.Towers[b].stats.rarity] or 0
        if ra ~= rb then return ra > rb end
        return unitName(a) < unitName(b)
    end)
    return list
end

local function giveText(id, slots, real) -- what a unit's custom traits do
    local list = filled(slots)
    if #list == 0 then return "No custom traits, so it has: " .. listNames(real) end
    local fx = effects(id, list)
    return "Custom traits give: " .. (fx ~= "" and fx or "nothing") .. (#real > 0 and "\nInstead of: " .. listNames(real) or "")
end

local function ownText(u) -- the same for one of your own units
    local list = filled(u.traits)
    local fx = effects(u.id, list)
    return (sameList(list, savedTraits(u.id)) and "Its real traits: " or "Custom traits: ") .. listNames(list) .. (fx ~= "" and "\nThey give: " .. fx or "")
end

local function buildDond()
    local tab = Tabs.Dond
    tab:UpdateWarningBox({ Visible = true, Title = "Custom units and custom traits are risky", Text =
        "The game's server gets a report of how hard your units hit. If that's more than they should do, it can refuse to count a floor, "
        .. "and the developers could ban you for it. Use them at your own risk. The rest of this tab only does what you could click yourself." })
    local was = savedState().t -- the switches it shares with the Match tab start out like those

    local C = tab:AddLeftGroupbox("Run", "building-2")
    labels.dondStatus = C:AddLabel("Status: -", true)
    C:AddButton({ Text = "Open the tower", Func = function()
        if G.state ~= "menu" then return notify("Only works in the menu") end
        if not CS.openDond then return notify("The game hasn't loaded this mode yet") end
        asGame(CS.openDond)
    end })
    C:AddToggle("DondNext", { Text = "Auto next floor", Default = false,
        Tooltip = "While the tower is open: enters every floor by itself and closes the messages, the shop and the other popups in between" })
    C:AddToggle("DondAutoStart", { Text = "Auto start", Default = was.AutoStart == true,
        Tooltip = "Starts wave 1 right away instead of waiting for the countdown" })
    C:AddToggle("DondAutoSkip", { Text = "Auto skip wave", Default = was.AutoSkip == true,
        Tooltip = "Skips the break between waves, and the rest of a wave as soon as the game allows it. Faster, but also harder: turn it off if you lose floors." })
    C:AddToggle("DondAutoSpeed", { Text = "Auto 3x speed", Default = was.AutoSpeed == true })
    C:AddSlider("DondEndDelay", { Text = "Delay after a floor ends (s)", Default = 3, Min = 0, Max = 30, Rounding = 0 })
    C:AddDivider()
    C:AddToggle("DondAgain", { Text = "Auto new run", Default = false,
        Tooltip = "Starts over at floor 1 when a run is over, and after the floor you set below" })
    C:AddInput("DondLastFloor", { Text = "New run after beating floor", Default = "0", Numeric = true, ClearTextOnFocus = false,
        MaxLength = 4, Placeholder = "0" })
    C:AddLabel(("Works while Auto new run is on. Beating a floor = winning it, with all its waves cleared. So with %d here, floor %d is won first, and then a new run starts at floor 1. Floor %d isn't played.")
        :format(Rules.floors, Rules.floors, Rules.floors + 1), true)
    C:AddLabel(("0 = keep going until you lose or there are no floors left. After floor %d it's infinite mode, and the game's files don't have a last floor.")
        :format(Rules.floors), true)

    local D = tab:AddLeftGroupbox("Deals", "handshake")
    D:AddToggle("DondUpgrades", { Text = "Take unit upgrade deals", Default = false,
        Tooltip = "Presses DEAL when a unit gets upgraded or two are fused into one. With too few chips, the only way on is NO DEAL." })
    D:AddToggle("DondNoTraits", { Text = "Decline trait deals", Default = false,
        Tooltip = "Presses NO DEAL on every trait offer, also on the free one at the start of a run" })
    D:AddToggle("DondPromote", { Text = "Pick max level promotions", Default = true,
        Tooltip = "A unit that hits its max level turns into another one, and the floor waits until you pick. This picks the strongest, while Auto next floor or this tab's Auto upgrade is on." })
    local odds = Rules.noDeal
    if odds then
        D:AddLabel(("No Deal is a gamble: about %d%% good, %d%% jackpot, %d%% curse and %d%% bad. The curse chance grows to %d%% as you climb.")
            :format(odds.good * 100, odds.jackpot * 100, odds.curse * 100, odds.bad * 100, odds.curseMax * 100), true)
    end
    labels.dondDeal = D:AddLabel("Last deal: -", true)

    local I = tab:AddRightGroupbox("Info", "info")
    for _, key in ipairs({ "dondFloor", "dondChips", "dondCurses", "dondCount" }) do labels[key] = I:AddLabel("-", true) end

    -- traits per slot of the run
    local slotBoxes, ownBoxes, filling, refresh = {}, {}, false, nil
    local V = tab:AddLeftGroupbox("Custom traits", "sparkles")
    V:AddToggle("DondTraits", { Text = "Custom traits", Default = false, Risky = true,
        Tooltip = "The run's units get the traits you pick for their slot, on every floor" })
    V:AddLabel("Pick traits per slot. They're used on every floor by themselves, there's nothing to apply. When a deal upgrades a unit or fuses two into one, the new unit takes over the slot and its traits. New runs use the same slots.", true)
    local copyAll = V:AddButton({ Text = "Copy slot 1 to every slot", DoubleClick = true, Func = function()
        for slot = 2, TEAM do Dond.traits[slot] = table.clone(Dond.traits[1]) end
        refresh()
    end })
    for slot = 1, TEAM do
        local box = { group = tab:AddLeftGroupbox("Slot " .. slot) }
        box.info = box.group:AddLabel("", true)
        box.showTraits = traitRows(box.group, "Slot_Dond" .. slot .. "_", "trait slot", "Trait", function() return Dond.traits[slot] end,
            function() refresh() end)
        slotBoxes[slot] = box
    end

    -- your own team
    local W = tab:AddLeftGroupbox("Custom units", "users")
    W:AddToggle("DondOwn", { Text = "Custom units", Default = false, Risky = true,
        Tooltip = "Brings units from your inventory to every floor instead of the run's units" })
    labels.dondOwn = W:AddLabel("", true)
    W:AddButton({ Text = "Add unit slot", Func = function()
        if #Dond.own >= TEAM then return notify(("%d units is the most"):format(TEAM)) end
        table.insert(Dond.own, { id = false, traits = {} })
        refresh()
    end }):AddButton({ Text = "Remove unit slot", Func = function()
        table.remove(Dond.own)
        refresh()
    end })
    for i = 1, TEAM do
        local box = { group = tab:AddLeftGroupbox("Unit " .. i) }
        box.unit = box.group:AddDropdown("Slot_DondUnit" .. i, { Text = "Unit", Values = {}, AllowNull = true, Searchable = true,
            FormatDisplayValue = unitName, FormatListValue = unitName,
            Callback = function(id)
                local mine, count = Dond.own[i], Dond.memory.count
                if filling or not mine or mine.id == (id or false) then return end
                for j, other in ipairs(Dond.own) do
                    if id and j ~= i and other.id == id then -- it's in another slot: the two change places
                        Dond.own[i], Dond.own[j] = other, mine
                        count["C" .. i], count["C" .. j] = count["C" .. j], count["C" .. i]
                        return refresh()
                    end
                end
                -- it comes with its real traits, unless you already picked others for this slot
                if sameList(filled(mine.traits), mine.id and savedTraits(mine.id) or {}) then
                    mine.traits = table.clone(id and savedTraits(id) or {})
                end
                mine.id, count["C" .. i] = id or false, nil
                refresh()
            end })
        box.info = box.group:AddLabel("", true)
        box.showTraits = traitRows(box.group, "Slot_DondOwn" .. i .. "_", "trait slot", "Trait", function() return Dond.own[i] and Dond.own[i].traits or {} end,
            function() refresh() end)
        ownBoxes[i] = box
    end

    function refresh()
        local own, traits, here = T("DondOwn") == true, T("DondTraits") == true, {}
        for _, u in ipairs(roster()) do here[u.slot] = u end
        copyAll:SetVisible(traits and not own)
        for slot, box in ipairs(slotBoxes) do
            local shown, u = traits and not own, here[slot]
            box.group:SetVisible(shown) -- first: a hidden box doesn't grow with its rows
            if shown then
                box.group:SetDescription(u and unitName(u.id) or "empty right now")
                box.showTraits()
                box.info:SetText(u and giveText(u.id, Dond.traits[slot], u.traits) or "No unit has this slot at the moment. It's used again in the next run.")
            end
        end
        local list, usable = inventory(), 0
        for i, box in ipairs(ownBoxes) do
            local u = Dond.own[i]
            box.group:SetVisible(own and u ~= nil)
            if u and owned(u.id) then usable += 1 end
            if own and u then
                filling = true -- a unit that's gone from the list stays picked
                box.unit:SetValues(list)
                box.unit:SetValue(table.find(list, u.id) and u.id or nil)
                filling = false
                box.showTraits()
                box.info:SetText(owned(u.id) and ownText(u) or u.id and unitName(u.id) .. " isn't in your inventory, so it's left out"
                    or "Pick a unit from your inventory")
            end
        end
        setLabel("dondOwn", not own and "Off: the floors are played with the units the run gives you."
            or usable == 0 and "Add a unit slot and pick a unit from your inventory. Until then the run's units are used."
            or ("Your %s used on every floor from the next one on. The auto play on the right places them. A unit starts out with its real traits, and you can change them in its box.")
                :format(usable == 1 and "unit is" or usable .. " units are"))
    end
    Dond.refresh = refresh
    for _, name in ipairs({ "DondTraits", "DondOwn" }) do
        Toggles[name]:OnChanged(function()
            Dond.sync()
            syncTraits()
            refresh()
        end)
    end
    Toggles.DondNext:OnChanged(function() Dond.missed = 0 end)

    Dond.play = newAutoPlay({
        tab = tab,
        title = "Auto play: ",
        pre = "Dond",
        about = "Only for Deal or No Deal. The Auto Play tab keeps its own settings for every other run.",
        elsewhere = "Waiting: this run uses the Auto Play tab",
        mine = isDond,
        team = Dond.team,
        most = mostCopies,
        placeAny = true, -- a floor is over in 5 waves: no time to save up for the first unit
        unitOf = placedUnit,
        busy = function() return screen("Promo") ~= nil end,
        memory = Dond.memory,
    })

    loop(0.25, dondStep)
    loop(0.5, function()
        local run = liveRun() or CS.Data.dond
        if type(run) == "table" and run.floor then
            setLabel("dondFloor", ("%s: %d%s"):format(isDond() and "Floor" or "Next floor", run.floor,
                run.floor > Rules.floors and " (infinite mode)" or " of " .. Rules.floors))
            setLabel("dondChips", ("Chips: %d"):format(run.yen or 0))
            setLabel("dondCurses", "Curses: " .. curses(run))
        else
            setLabel("dondFloor", "No run yet: open the tower to start one")
            setLabel("dondChips", "Chips: -")
            setLabel("dondCurses", "Curses: -")
        end
        setLabel("dondCount", ("Since the hub started:\nFloors beaten: %d%s\nRuns lost: %d\nNew runs after your floor: %d"):format(Dond.won,
            Dond.highest > 0 and " (highest: " .. Dond.highest .. ")" or "", Dond.lost, Dond.restarts))
        -- a deal or a summon changes what the boxes show
        local key = {}
        for _, u in ipairs(roster()) do table.insert(key, u.slot .. u.id .. table.concat(u.traits, ",")) end
        for _, id in ipairs(inventory()) do table.insert(key, id) end
        key = table.concat(key, " ")
        if key ~= Dond.shown then
            Dond.shown = key
            refresh()
        end
    end)
end

if Rules then
    buildDond()
else
    Tabs.Dond:AddLeftGroupbox("Deal or No Deal"):AddLabel("This mode isn't in the game right now.", true)
end

------------------------------------------------------------------------
-- SETTINGS
------------------------------------------------------------------------
function Hub.Unload()
    if not Hub.Running then return end
    stopRecording()
    Hub.Running = false
    if CS.traitsFor == customTraits then CS.traitsFor = realTraits end
    Dond.sync(true)
    for _, auto in pairs({ normalPlay, Dond.play }) do pcall(auto.clearArea) end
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

-- everything but the record switch is remembered (traits, custom units and
-- the slots of Deal or No Deal have their own lists)
local NO_SAVE = { MacroRecord = true, MacroNew = true, MenuKeybind = true }
local function saveable(k, v)
    if NO_SAVE[k] or k:find("^Slot_") or k:find("^ThemeManager_")
        or k:find("^DondLimit_") or k:find("^DondPrio%d") or k:find("^DondOrder%d") then return false end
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
    d.dond = Dond.save()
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
