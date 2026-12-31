-- maneshub | combat | updated for the 2026-12-05 build (new place file diff)
-- made by manepough | maneshub

local K = {}

K.windcharge_id = "wind_charge"
K.spear_id = "netherite_spear"
K.lunge_speed = 0.1
K.lunge_debounce = false

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local LP = Players.LocalPlayer

local env = (getgenv and getgenv()) or _G
if env.ManeClientUnload then pcall(env.ManeClientUnload) end

local connections = {}
local function track(conn)
    table.insert(connections, conn)
    return conn
end

-- module map for the 2026-11-29 build, from dump c27578 (Minecraft_smp_ffa_scripts_c27578.txt)
-- [path | build 2026-11-29 dump c27578 | read from dump, not yet confirmed live]
local Client = LP:WaitForChild("PlayerScripts"):WaitForChild("Client")
local Shared = ReplicatedStorage:WaitForChild("GameShared")

local function resolveModule(root, path)
    local parts = {}
    for part in path:gmatch("[^%.]+") do table.insert(parts, part) end
    local node = root
    for _, part in ipairs(parts) do
        node = node and node:WaitForChild(part, 8)
        if not node then break end
    end
    if not node or not node:IsA("ModuleScript") then
        node = nil
        local want = parts[#parts]
        for _, inst in ipairs(root:GetDescendants()) do
            if inst.Name == want and inst:IsA("ModuleScript") then
                node = inst
                break
            end
        end
    end
    if not node then
        error("maneclient: module not found: " .. root.Name .. "." .. path, 2)
    end
    return require(node)
end

local Config     = resolveModule(Shared, "Settings.Config")
local Combat     = resolveModule(Shared, "Systems.Combat")
local Items      = resolveModule(Shared, "Data.Items.Items")
local Net        = resolveModule(Client, "Core.Net")
local Input      = resolveModule(Client, "Core.Input")
local Controller = resolveModule(Client, "Player.Controller")
local Hands      = resolveModule(Client, "Player.Hands")
local World      = resolveModule(Client, "WorldView.World")
local RunService = game:GetService("RunService")
K.UIS = game:GetService("UserInputService")

-- AUTO MACE
local Cfg = {
    AutoMace            = false,
    MaceSilentAim       = true,
    Mace1TickSwap       = true,
    MaceDualSmart       = true,
    MaceAutoReturnSword = true,
    MaceElytraDive      = true,
    ShieldBreaker       = false,
    AutoTotem           = false,
    AutoCobweb          = false,
    AutoEscapeWeb       = false,
    BreachSwap          = false,
    AuraWeapon          = "netherite_sword",
    AuraRequireWeapon   = false,
    AntiKB              = false,
    XbowAntiKB          = true,
    SmartGapple         = false,
    AutoPearl           = false,
    KillAura            = false,
    AuraCritOnly        = false,
    AuraAutoCrit        = false,
    MaceFallSpoof       = false,
    MaceSpoofHeight     = 12,
    MaceMinFall         = Combat.SMASH_MIN_FALL or 1.5,
}

local savedYaw, savedPitch   = nil, nil
local pendingRestoreSlot     = nil
local pendingRestoreTick     = 0
local lastMaceSmashTick      = -100
local lastArmorSwapTick      = 0
local elytraTargetId         = nil
local elytraGlow             = nil
local elyGui                 = nil
local xbowGui                = nil
local MINI                   = {locked = false}
local stopElytraChain
local elyBtn                 = nil
local u116_queue             = nil
local u224_targets           = nil

local function upv(fn, i)
    local ok, a, b = pcall(debug.getupvalue, fn, i)
    if not ok then return nil end
    if b ~= nil then return b end
    return a
end

local function looksLikeTargetQueue(t)
    return type(t) == "table" and rawget(t, "inv") == nil
        and rawget(t, "attacks") == nil and rawget(t, "select") == nil
end

local function fnName(f)
    local ok, name = pcall(debug.info, f, "n")
    if ok then return name end
    return nil
end

local function bindHandsQueues()
    for _, btFn in ipairs(Controller.beforeTick) do
        if type(btFn) == "function" then
            local okSrc, src = pcall(debug.info, btFn, "s")
            if okSrc and type(src) == "string" and src:find("Hands", 1, true) then
                local q = upv(btFn, 1)
                if type(q) == "table" and q.attacks ~= nil and q.swaps ~= nil then
                    u116_queue = q
                    local pool = {}
                    for idx = 1, 12 do
                        local f = upv(btFn, idx)
                        if type(f) == "function" then table.insert(pool, f) end
                    end
                    for _, f in ipairs(pool) do
                        if fnName(f) == "attack" then
                            local t = upv(f, 1)
                            if looksLikeTargetQueue(t) then
                                u224_targets = t
                                break
                            end
                        end
                    end
                    if not u224_targets then
                        for _, f in ipairs(pool) do
                            local t = upv(f, 1)
                            if looksLikeTargetQueue(t) then
                                u224_targets = t
                                break
                            end
                        end
                    end
                    return true
                end
            end
        end
    end
    return false
end
bindHandsQueues()
if not u116_queue then
    warn("[maneclient] Hands queue not bound: auto mace and hotbar armor swap are off")
elseif not u224_targets then
    warn("[maneclient] attack target queue not bound: smash uses the game's own aim pick")
end

local function isAlive()
    if workspace:GetAttribute("JugHold") == true then return false end
    local char = LP.Character
    return Controller.state ~= nil and char ~= nil and char:GetAttribute("Alive") == true
end

local function findAnySlot(predicate)
    for i = 1, 9 do
        local item = Hands.inv.hotbar[i]
        if item and predicate(item) then return i, item, "hotbar" end
    end
    for k, item in pairs(Hands.inv.inventory) do
        if type(k) == "number" and item and predicate(item) then
            return k + 10, item, "inventory"
        end
    end
    return nil, nil, nil
end

local function findHotbarSlot(predicate)
    for i = 1, 9 do
        local item = Hands.inv.hotbar[i]
        if item and predicate(item) then return i, item end
    end
    return nil, nil
end

local function getBestSwordSlot()
    return (findHotbarSlot(function(it)
        local def = Items.def(it)
        return def and def.kind == "sword"
    end))
end

local function getBestMaceSlot(fallDist)
    local densitySlot, breachSlot, anyMaceSlot = nil, nil, nil
    for i = 1, 9 do
        local item = Hands.inv.hotbar[i]
        if item and item.id == "mace" then
            anyMaceSlot = anyMaceSlot or i
            if item.ench then
                if (item.ench.density or 0) > 0 or (item.ench.wind_burst or 0) > 0 then densitySlot = densitySlot or i end
                if (item.ench.breach or 0) > 0 then breachSlot = breachSlot or i end
            end
        end
    end
    if not Cfg.MaceDualSmart then return densitySlot or breachSlot or anyMaceSlot end
    if fallDist > 5.5 and densitySlot then return densitySlot end
    if breachSlot and fallDist <= 5.5 then return breachSlot end
    return densitySlot or breachSlot or anyMaceSlot
end

local function swapChestArmor(wantElytra, hotbarOnly)
    if not isAlive() or Controller.tickCount - lastArmorSwapTick < 5 then return false end
    local currentChest = Hands.inv.armor and Hands.inv.armor.chest
    local currentlyElytra = currentChest and currentChest.id == "elytra"
    if wantElytra ~= nil and currentlyElytra == wantElytra then return false end
    local targetSlot, _, where = findAnySlot(function(it)
        if wantElytra == true then return it.id == "elytra"
        elseif wantElytra == false then
            local def = Items.def(it)
            return def and def.kind == "armor" and def.slot == "chest"
        else
            local def = Items.def(it)
            return it.id == "elytra" or (def and def.kind == "armor" and def.slot == "chest")
        end
    end)
    if not targetSlot then return false end
    if hotbarOnly and where ~= "hotbar" then return false end
    lastArmorSwapTick = Controller.tickCount
    if where == "hotbar" and u116_queue then
        local prev = Hands.inv.selected
        if prev ~= targetSlot then
            u116_queue.select = targetSlot
            pendingRestoreSlot = prev
            pendingRestoreTick = Controller.tickCount + 1
        end
        u116_queue.uses = (u116_queue.uses or 0) + 1
        return true
    else
        Net.send({a = "inv", op = "open"})
        Net.send({a = "inv", op = "click", slot = targetSlot, shift = false, right = false})
        Net.send({a = "inv", op = "click", slot = 102, shift = false, right = false})
        Net.send({a = "inv", op = "click", slot = targetSlot, shift = false, right = false})
        Net.send({a = "inv", op = "close"})
        return true
    end
end

local function getBestAimPointAndAngles(eyePos, target)
    local width  = target.width  or Config.WIDTH
    local height = target.height or Config.HEIGHT
    local halfW  = (width * 0.5) * 0.80
    local minB = Vector3.new(target.feet.X - halfW, target.feet.Y + 0.08, target.feet.Z - halfW)
    local maxB = Vector3.new(target.feet.X + halfW, target.feet.Y + height - 0.08, target.feet.Z + halfW)
    local closestPt = Vector3.new(
        math.clamp(eyePos.X, minB.X, maxB.X),
        math.clamp(eyePos.Y, minB.Y, maxB.Y),
        math.clamp(eyePos.Z, minB.Z, maxB.Z)
    )
    local centerPt = target.feet + Vector3.new(0, height * 0.5, 0)
    local aimPt = closestPt:Lerp(centerPt, 0.25)
    local delta = aimPt - eyePos
    if delta.Magnitude < 1e-5 then return Controller.look(), Controller.yaw, Controller.pitch end
    local unit = delta.Unit
    return unit, math.atan2(-unit.X, -unit.Z), math.asin(math.clamp(unit.Y, -0.999, 0.999))
end

local function getClosestTarget(maxReach, fovDeg)
    local eye = Controller.eye()
    if not eye then return nil end
    local myLook = Controller.look()
    local cosHalf = math.cos(math.rad((fovDeg or 360) * 0.5))
    local bestT, bestD = nil, maxReach
    for _, t in ipairs(World.targets()) do
        local aimDir = getBestAimPointAndAngles(eye, t)
        if (fovDeg or 360) >= 359 or myLook:Dot(aimDir) >= cosHalf then
            local hitDist = World.rayBox(eye, aimDir, t.feet, t.height, 0, t.width)
            if hitDist and hitDist <= bestD then
                local wall = World.blockRay(eye, aimDir, hitDist, {"Solid"})
                if not wall or wall.dist >= hitDist then bestT, bestD = t, hitDist end
            end
        end
    end
    return bestT
end

function K.getSpearSlot()
    return (findHotbarSlot(function(it)
        local def = Items.def(it)
        return def and def.kind == "spear"
    end))
end

K.dtapOn = false
K.DTAP_GAP = 1
K.DTAP_LEAD = 8
K.dtap = nil
K.dtapGo = false

function K.dtapRelease()
    K.dtap = nil
    pcall(Input.setVirtual, "use", false)
    if Hands.using and Hands.using.kind == "spear" then pcall(Hands.stopUsing, false) end
end

-- Dtap, spear half. The spear is used the way the game wants it: select it, hold use, and once chargeDelay has passed the game's
-- own tick sends spearHit every tick the target is picked inside the spear's maxReach. The charge starts K.DTAP_LEAD blocks
-- before mace reach so it is ready when you arrive. Returns "busy" while it works, "mace" the tick the mace should go.
function K.dtapStep(target, spearSlot, aimYaw, aimPitch, inReach)
    local tick = Controller.tickCount
    local d = K.dtap
    if d and d.target ~= target.id then K.dtapRelease(); d = nil end
    if not d then
        d = {target = target.id, started = tick}
        K.dtap = d
    end
    d.lastTick = tick
    if d.hitTick then
        if tick - d.hitTick >= K.DTAP_GAP then
            K.dtapRelease()
            return "mace"
        end
        return "busy"
    end
    -- the spear never connected (cooldown, no pick, no spear charge): inside mace reach the smash goes anyway
    if inReach and ((d.chargedAt and tick - d.chargedAt > 10) or tick - d.started > 30) then
        K.dtapRelease()
        return "mace"
    end
    if tick - d.started > 80 then
        K.dtapRelease()
        return "busy"
    end
    if savedYaw == nil then
        savedYaw = Controller.yaw
        savedPitch = Controller.pitch
    end
    Controller.yaw = aimYaw
    Controller.pitch = aimPitch
    K.headNote(aimYaw, aimPitch)
    if Hands.using and Hands.using.kind ~= "spear" then pcall(Hands.stopUsing, false) end
    if Hands.inv.selected ~= spearSlot then
        u116_queue.select = spearSlot
        return "busy"
    end
    local using = Hands.using
    if not (using and using.kind == "spear") then
        Input.setVirtual("use", true)
        return "busy"
    end
    local def = Items.def(Hands.held())
    if not def or def.kind ~= "spear" then return "busy" end
    if (tick - using.start) / 20 < def.chargeDelay then return "busy" end
    d.chargedAt = d.chargedAt or tick
    local eye = Controller.eye()
    local picked = eye and World.pick(eye, Controller.look(), def.maxReach, 0.3)
    if picked and picked.id == target.id then d.hitTick = tick end -- the game's tick sends spearHit this tick
    return "busy"
end

-- a Dtap that lost its target or ran out of fall lets go of the spear
function K.dtapWatch()
    local d = K.dtap
    if d and (d.lastTick or 0) < Controller.tickCount - 1 then K.dtapRelease() end
end
table.insert(Controller.beforeTick, K.dtapWatch)

local function queueMaceSmash(target)
    local state = Controller.state
    local eye = Controller.eye()
    if not state or not eye or not target or not u116_queue then return false end
    if Controller.tickCount - lastMaceSmashTick < 6 then return false end
    local aimLook, aimYaw, aimPitch
    if Cfg.MaceSilentAim then
        aimLook, aimYaw, aimPitch = getBestAimPointAndAngles(eye, target)
    else
        aimLook, aimYaw, aimPitch = Controller.look(), Controller.yaw, Controller.pitch
    end
    local effFall = Cfg.MaceFallSpoof and math.max(state.fallDistance, Cfg.MaceSpoofHeight) or state.fallDistance
    local maceSlot = getBestMaceSlot(effFall)
    if not maceSlot then return false end
    -- stun slam: a shielding target takes an axe hit first, the mace follows about 0.1s later
    local followUp = false
    if K.slam and state.onGround then K.slam = nil end
    if K.slam then
        local age = Controller.tickCount - K.slam.started
        if Controller.tickCount < K.slam.at and age < 20 then return false end
        K.slam = nil
        followUp = age < 20
    elseif K.stunSlamStart(target) then
        return true
    end
    -- Dtap | the spear half already happened in onPreTick (K.dtapStep), the mace goes this tick
    if not followUp and K.dtapGo then
        K.dtapGo = false
        followUp = true
    end
    local origSlot = Hands.inv.selected
    if Hands.using and Hands.using.kind == "shield" then pcall(Hands.stopUsing, false) end
    if maceSlot ~= origSlot then
        u116_queue.select = maceSlot
        if Cfg.MaceAutoReturnSword then
            pendingRestoreSlot = getBestSwordSlot() or origSlot
            pendingRestoreTick = Controller.tickCount + 1
        end
        if not Cfg.Mace1TickSwap and not followUp then return true end
    end
    if Cfg.MaceFallSpoof then
        state.fallDistance = math.max(state.fallDistance, Cfg.MaceSpoofHeight)
        state.onGround = false
        state.gliding = false
    end
    if Cfg.MaceSilentAim then
        if savedYaw == nil then savedYaw = Controller.yaw; savedPitch = Controller.pitch end
        Controller.yaw = aimYaw
        Controller.pitch = aimPitch
        K.headNote(aimYaw, aimPitch)
    end
    u116_queue.attacks = 1
    if u224_targets then
        table.clear(u224_targets)
        table.insert(u224_targets, {look = Controller.look(), target = target})
    end
    lastMaceSmashTick = Controller.tickCount
    if K.playMaceSound then K.playMaceSound() end
    if K.noteMaceHit then K.noteMaceHit(target) end
    return true
end

local function onPreTick(state)
    if not state or not isAlive() then return end

    if pendingRestoreSlot and Controller.tickCount >= pendingRestoreTick and u116_queue then
        if not u116_queue.select and Hands.inv.selected ~= pendingRestoreSlot then
            u116_queue.select = pendingRestoreSlot
        end
        pendingRestoreSlot = nil
    end

    if not Cfg.AutoMace and not elytraTargetId and not K.triTargetId then return end
    local reach = K.reach and K.reach(Config.REACH) or Config.REACH
    local hasMace = getBestMaceSlot(state.fallDistance) ~= nil
    if not hasMace then return end

    if Cfg.MaceElytraDive and state.gliding and state.fallDistance > 2.0 then
        local diveTarget = getClosestTarget(reach + math.max(K.DIVE_LEAD or 2.5, state.vel.Magnitude * 3), 360)
        if diveTarget then
            if swapChestArmor(false, true) then return end
        end
    end

    local falling = (state.fallDistance > Cfg.MaceMinFall) or Cfg.MaceFallSpoof
    if falling and not state.gliding then
        local maceTarget = getClosestTarget(math.min(K.maceRange or reach, reach), 360)
        -- Dtap: Auto Mace and Dtap both on, a spear in the hotbar, the target not behind a shield (that is the stun slam job)
        if Cfg.AutoMace and K.dtapOn and not K.slam and Controller.tickCount - lastMaceSmashTick >= 6 then
            local spearSlot = K.getSpearSlot()
            local dtTarget = spearSlot and (maceTarget or getClosestTarget(reach + K.DTAP_LEAD, 360))
            if dtTarget and dtTarget.model and dtTarget.model:GetAttribute("Using") ~= "shield" then
                local eye = Controller.eye()
                if eye then
                    local _, ay, ap = getBestAimPointAndAngles(eye, dtTarget)
                    if K.dtapStep(dtTarget, spearSlot, ay, ap, maceTarget ~= nil) == "mace" then
                        K.dtapGo = true
                    else
                        return
                    end
                end
            end
        end
        if maceTarget and queueMaceSmash(maceTarget) then K.dtapGo = false return end
        K.dtapGo = false
    end
end

local function onPostTick()
    if savedYaw ~= nil and savedPitch ~= nil then
        Controller.yaw = savedYaw
        Controller.pitch = savedPitch
        savedYaw, savedPitch = nil, nil
    end
end

table.insert(Controller.beforeTick, 1, onPreTick)
table.insert(Controller.onTick, onPostTick)

K.SHIELD_RELOCK_TICKS = 40
K.lastShieldHitTick = -100
K.shieldLock = {}

local function getShieldBreakSlot()
    return (findHotbarSlot(function(it)
        local def = Items.def(it)
        return def and def.disablesShield == true
    end))
end

-- Stun slam | called from queueMaceSmash, so it covers AutoMace and the Ely chain and has no setting of its own
K.STUN_GAP_TICKS = 1 -- the server reads the axe hit before the mace packet that follows one tick later
K.SHIELD_GAP_TICKS = 2
K.slam = nil

-- ticks until the feet reach the floor under you, falling with the game's own step: vy = (vy - GRAVITY) * DRAG_Y
-- how far from the target the elytra has to come off. K.elySwapDist, when set above 0, is used as-is; left at 0 it falls back
-- to reach plus the distance flown while the armor swap goes through.
K.elySwapDist = 0

function K.swapDist(state, reach)
    if K.elySwapDist > 0 then return K.elySwapDist end
    local speed = state.vel.Magnitude
    return math.max(reach + 4, reach + speed * 5)
end

function K.groundTicks(state)
    local hit = World.blockRay(state.pos, Vector3.new(0, -1, 0), 40, {"Solid"})
    if not hit then return 99 end
    local drop, vy, ticks = hit.dist, state.vel.Y, 0
    while drop > 0 and ticks < 40 do
        vy = (vy - Config.GRAVITY) * Config.DRAG_Y
        drop = drop + vy
        ticks = ticks + 1
    end
    return ticks
end

function K.stunSlamStart(target)
    if not target or not target.model or not u116_queue then return false end
    local st = Controller.state
    -- axe and mace both have to land before you do, otherwise skip the stun and just smash
    if not st or st.onGround or K.groundTicks(st) < K.STUN_GAP_TICKS + 3 then return false end
    if target.model:GetAttribute("Using") ~= "shield" then return false end
    if (K.shieldLock[target.id] or 0) > Controller.tickCount then return false end
    local axeSlot = getShieldBreakSlot()
    local eye = Controller.eye()
    if not axeSlot or not eye then return false end
    local _, aimYaw, aimPitch = getBestAimPointAndAngles(eye, target)
    if Hands.using and Hands.using.kind == "shield" then pcall(Hands.stopUsing, false) end
    if Hands.inv.selected ~= axeSlot then u116_queue.select = axeSlot end
    if savedYaw == nil then
        savedYaw = Controller.yaw
        savedPitch = Controller.pitch
    end
    Controller.yaw = aimYaw
    Controller.pitch = aimPitch
    K.headNote(aimYaw, aimPitch)
    u116_queue.attacks = 1
    if u224_targets then
        table.clear(u224_targets)
        table.insert(u224_targets, {look = Controller.look(), target = target})
    end
    K.lastShieldHitTick = Controller.tickCount
    K.shieldLock[target.id] = Controller.tickCount + K.SHIELD_RELOCK_TICKS
    K.slam = {at = Controller.tickCount + K.STUN_GAP_TICKS, started = Controller.tickCount}
    return true
end

local function onShieldTick(state)
    if not Cfg.ShieldBreaker or not state or not isAlive() or not u116_queue then return end
    if Controller.tickCount - K.lastShieldHitTick < K.SHIELD_GAP_TICKS then return end
    if lastMaceSmashTick == Controller.tickCount or u116_queue.attacks > 0 or u116_queue.select then return end
    local target = getClosestTarget(K.reach and K.reach(Config.REACH) or Config.REACH, 360)
    if not target or not target.model then return end
    if target.model:GetAttribute("Using") ~= "shield" then return end
    if (K.shieldLock[target.id] or 0) > Controller.tickCount then return end
    local axeSlot = getShieldBreakSlot()
    local eye = Controller.eye()
    if not axeSlot or not eye then return end
    local _, aimYaw, aimPitch = getBestAimPointAndAngles(eye, target)
    local origSlot = Hands.inv.selected
    if Hands.using and Hands.using.kind == "shield" then pcall(Hands.stopUsing, false) end
    -- after the axe: mace only while AutoMace or the Ely chain is running, otherwise the sword as before
    local maceMode = Cfg.AutoMace or elytraTargetId ~= nil or K.triTargetId ~= nil
    local followSlot = getBestSwordSlot() or origSlot
    if maceMode then followSlot = getBestMaceSlot(state.fallDistance) or followSlot end
    if axeSlot ~= origSlot then
        u116_queue.select = axeSlot
        pendingRestoreSlot = followSlot
        pendingRestoreTick = Controller.tickCount + 1
    elseif maceMode and followSlot ~= axeSlot then
        pendingRestoreSlot = followSlot
        pendingRestoreTick = Controller.tickCount + 1
    end
    if savedYaw == nil then
        savedYaw = Controller.yaw
        savedPitch = Controller.pitch
    end
    Controller.yaw = aimYaw
    Controller.pitch = aimPitch
    K.headNote(aimYaw, aimPitch)
    u116_queue.attacks = 1
    if u224_targets then
        table.clear(u224_targets)
        table.insert(u224_targets, {look = Controller.look(), target = target})
    end
    K.lastShieldHitTick = Controller.tickCount
    K.shieldLock[target.id] = Controller.tickCount + K.SHIELD_RELOCK_TICKS
end


local EL = {
    height = 14,
    maxRockets = 2,
    swapRange = 16,
    climbPitch = math.rad(60),
    pickRange = 200,
    pickCone = 20,
    aimRocketsMax = 2,
    turnScreen = true,
    lastJump = -100,
    lastFirework = -100,
    swapTick = nil,
    rockets = 0,
    mark = -1,
    feet = nil,
    trackTick = nil,
    vel = Vector3.new(0, 0, 0),
    phase = "launch",
    flipTick = nil,
    aimRockets = 0,
}

-- Head Turn | silent aim never moves the screen, it turns the head. Every silent look is noted here. For K.headHold ticks after
-- it, then a K.headFade tick blend back to your real look, the "l" field of Net.state (the look the game replicates for other
-- players' head and pitch) carries the noted look instead of the real one. Camera, movement and attack packets are untouched:
-- they read Controller.yaw and Controller.pitch, which are restored every tick. Your own third-person head is not changed.
K.headOn = true
K.headHold = 10
K.headFade = 6
K.headSelf = true
K.head = nil
K.headDead = false

function K.headNote(yaw, pitch)
    if not K.headOn then return end
    K.head = {look = CFrame.fromEulerAnglesYXZ(pitch, yaw, 0).LookVector, yaw = yaw, pitch = pitch, tick = Controller.tickCount}
end

function K.headWeight()
    local h = K.head
    if not h then return 0 end
    local age = Controller.tickCount - h.tick
    if age <= K.headHold then return 1 end
    local f = (age - K.headHold) / math.max(K.headFade, 1)
    if f >= 1 then
        K.head = nil
        return 0
    end
    return 1 - f
end

K.netStateOrig = Net.state
K.netStateHook = function(p)
    if K.smallHit and not K.unloaded and type(p) == "table" then p.spin = math.max(p.spin or 0, 2) end
    local h = K.head
    if K.headOn and not K.headDead and h and type(p) == "table" and typeof(p.l) == "Vector3" and h.tick ~= Controller.tickCount then
        local w = K.headWeight()
        if w > 0 then
            local mixed = p.l:Lerp(h.look, w)
            if mixed.Magnitude > 1e-3 then p.l = mixed.Unit end
        end
    end
    return K.netStateOrig(p)
end
Net.state = K.netStateHook

-- Head Turn on your own rig | the game poses your head from Controller.pitch and the yaw of your root part. Right after the
-- game's step (priority Last) the pitch and root yaw are swapped for the head look, right before the next one (priority First)
-- the real pitch goes back, so the camera, input and ticks never read the head look. Root yaw only moves the head: the body
-- follows it only past the game's own 50 degree head limit.
K.headSwapped = false
K.headRealPitch = 0

function K.headAngle(a, b)
    return (b - a + math.pi) % (2 * math.pi) - math.pi
end

function K.headVisualSet()
    if K.unloaded or not K.headOn or not K.headSelf then return end
    local h = K.head
    if not h or not h.yaw then return end
    local w = K.headWeight()
    if w <= 0 then return end
    local realYaw = Controller.yaw
    K.headRealPitch = Controller.pitch
    Controller.pitch = K.headRealPitch + (h.pitch - K.headRealPitch) * w
    K.headSwapped = true
    local char = LP.Character
    local root = char and char.PrimaryPart
    if root then
        local ang = realYaw + K.headAngle(realYaw, h.yaw) * w
        root.CFrame = CFrame.new(root.Position) * CFrame.fromEulerAnglesYXZ(0, ang, 0)
    end
end

function K.headVisualRestore()
    if K.headSwapped then
        Controller.pitch = K.headRealPitch
        K.headSwapped = false
    end
end

game:GetService("RunService"):BindToRenderStep("ManeHeadRestore", Enum.RenderPriority.First.Value, K.headVisualRestore)
game:GetService("RunService"):BindToRenderStep("ManeHeadSet", Enum.RenderPriority.Last.Value, K.headVisualSet)

local function silentLook(yaw, pitch)
    if savedYaw == nil then
        savedYaw = Controller.yaw
        savedPitch = Controller.pitch
    end
    Controller.yaw = yaw
    Controller.pitch = pitch
    K.headNote(yaw, pitch)
end

local function findTargetById(id)
    for _, t in ipairs(World.targets()) do
        if t.id == id then return t end
    end
    return nil
end

local function pulseJump()
    Input.setVirtual("jump", true)
    task.delay(0.06, function() Input.setVirtual("jump", false) end)
end

local function getFireworkSlot()
    return (findHotbarSlot(function(it)
        local def = Items.def(it)
        return def and def.kind == "firework"
    end))
end

local function chainLook(yaw, pitch)
    if EL.turnScreen then
        Controller.yaw = yaw
        Controller.pitch = pitch
    else
        silentLook(yaw, pitch)
    end
end

local function chainFire(tick)
    local fwSlot = getFireworkSlot()
    if K.boostForFireworks and K.boostForFireworks(fwSlot) then
        if K.boostThrust() then
            EL.lastFirework = tick
            return true
        end
        return false
    end
    if not fwSlot then return false end
    local prev = Hands.inv.selected
    if prev ~= fwSlot then
        u116_queue.select = fwSlot
        pendingRestoreSlot = prev
        pendingRestoreTick = tick + 1
    end
    u116_queue.uses = (u116_queue.uses or 0) + 1
    EL.lastFirework = tick
    return true
end

local function resetChainCycle()
    EL.rockets = 0
    EL.aimRockets = 0
    EL.phase = "launch"
    EL.flipTick = nil
    EL.swapTick = nil
end

local function onElytraChainTick(state)
    if not elytraTargetId or not state or not isAlive() or not u116_queue then return end
    local target = findTargetById(elytraTargetId)
    if not target then
        stopElytraChain()
        return
    end
    local tick = Controller.tickCount
    if EL.feet and EL.trackTick and tick > EL.trackTick then
        EL.vel = EL.vel:Lerp((target.feet - EL.feet) / (tick - EL.trackTick), 0.5)
    end
    EL.feet, EL.trackTick = target.feet, tick
    if getBestMaceSlot(state.fallDistance) == nil then return end
    if EL.mark ~= lastMaceSmashTick then
        EL.mark = lastMaceSmashTick
        resetChainCycle()
    end
    if state.onGround and EL.phase ~= "launch" then resetChainCycle() end
    local sinceSmash = tick - lastMaceSmashTick
    if sinceSmash < 4 then return end

    local dx, dz = target.feet.X - state.pos.X, target.feet.Z - state.pos.Z
    local hdist = math.sqrt(dx * dx + dz * dz)
    local height = state.pos.Y - target.feet.Y
    local dist3 = math.sqrt(hdist * hdist + height * height)
    local predicted = target.feet + Vector3.new(EL.vel.X, 0, EL.vel.Z) * math.clamp(dist3 / 2, 0, 15)
    local headYaw = math.atan2(-(predicted.X - state.pos.X), -(predicted.Z - state.pos.Z))
    local aimYaw, aimPitch = headYaw, 0
    local eye = Controller.eye()
    if eye then
        local _, ay, ap = getBestAimPointAndAngles(eye, {feet = predicted, width = target.width, height = target.height})
        aimYaw, aimPitch = ay, ap
    end
    local chest = Hands.inv.armor and Hands.inv.armor.chest
    local wearingElytra = chest ~= nil and chest.id == "elytra"
    local rocketActive = (state.rocketTicks or 0) > 0

    if EL.phase == "launch" then
        if not wearingElytra then
            if not state.gliding then swapChestArmor(true, false) end
            return
        end
        chainLook(headYaw, math.rad(70))
        if state.gliding then
            EL.phase = "climb"
            return
        end
        if tick - EL.lastJump >= 6 then
            pulseJump()
            EL.lastJump = tick
        end
        return
    end

    if EL.phase == "climb" then
        if not state.gliding then
            EL.phase = "launch"
            return
        end
        chainLook(headYaw, EL.climbPitch)
        local spent = EL.rockets >= EL.maxRockets
        if not rocketActive and not spent and state.vel.Y < 0.5 and tick - EL.lastFirework >= 8 then
            if chainFire(tick) then EL.rockets = EL.rockets + 1 end
        end
        if height >= EL.height or (spent and not rocketActive and state.vel.Y <= 0) then
            EL.phase = "flip"
            EL.flipTick = nil
        end
        return
    end

    if EL.phase == "flip" then
        if not EL.flipTick then
            if swapChestArmor(false, false) then EL.flipTick = tick end
            return
        end
        if tick - EL.flipTick >= 5 and swapChestArmor(true, false) then
            EL.phase = "aim"
        end
        return
    end

    if EL.phase == "aim" then
        chainLook(aimYaw, aimPitch)
        if dist3 <= K.STRIKE_RANGE then K.govern(state, K.STRIKE_CAP) end
        if not wearingElytra then
            swapChestArmor(true, false)
            return
        end
        if not state.gliding then
            if tick - EL.lastJump >= 4 then
                pulseJump()
                EL.lastJump = tick
            end
            return
        end
        if not rocketActive and dist3 > K.STRIKE_RANGE and EL.aimRockets < EL.aimRocketsMax and tick - EL.lastFirework >= 8 then
            if chainFire(tick) then EL.aimRockets = EL.aimRockets + 1 end
        end
        if dist3 <= K.swapDist(state, K.reach and K.reach(Config.REACH) or Config.REACH) then EL.phase = "strike" end
        return
    end

    chainLook(aimYaw, aimPitch)
    if dist3 <= K.STRIKE_RANGE then K.govern(state, K.STRIKE_CAP) end
    if dist3 > K.swapDist(state, K.reach and K.reach(Config.REACH) or Config.REACH) + 12 then
        EL.phase = "aim"
        return
    end
    if state.gliding and wearingElytra and not rocketActive and dist3 > K.STRIKE_RANGE and EL.aimRockets < EL.aimRocketsMax and tick - EL.lastFirework >= 8 then
        if chainFire(tick) then EL.aimRockets = EL.aimRockets + 1 end
    end
    if wearingElytra and swapChestArmor(false, false) then EL.swapTick = tick end
    if state.gliding and EL.swapTick and tick - EL.swapTick >= 4 then
        state.gliding = false
        EL.swapTick = nil
    end
end

table.insert(Controller.beforeTick, 2, onShieldTick)
table.insert(Controller.beforeTick, 3, onElytraChainTick)

-- LUNGE
local function findSlot(itemId)
    local inv = Hands.inv
    if not inv or not inv.hotbar then return nil end
    for i = 1, 9 do
        local item = inv.hotbar[i]
        if item and (item.id or item.item or item.name) == itemId then return i end
    end
    return nil
end

-- "Wind Charge", "wind-charge" and "wind_charge" all become wind_charge
function K.normalizeItemId(text)
    local id = tostring(text or ""):lower()
    id = id:gsub("^%s+", ""):gsub("%s+$", ""):gsub("[%s%-]+", "_")
    return id
end

local function doLunge()
    if K.lunge_debounce or not isAlive() then return end
    K.lunge_debounce = true
    local windSlot = findSlot(K.windcharge_id)
    local spearSlot = findSlot(K.spear_id)
    if windSlot and spearSlot then
        pcall(function()
            Hands.select(spearSlot)
            Input.setVirtual("attack", true)
            Input.setVirtual("attack", false)
            if K.lungeFx then K.lungeFx() end
            task.wait(K.lunge_speed)
            Hands.select(windSlot)
        end)
    elseif K.notifyFn then
        K.notifyFn("Lunge", "Hotbar needs " .. K.windcharge_id .. " and " .. K.spear_id)
    end
    K.lunge_debounce = false
end

local ROLE = {
    roles = {
        ilovemydadaphone = {key = "moderator", text = "Moderator"},
        alexthelion608 = {key = "headmod", text = "Head Moderator"},
        rip_light110311 = {key = "admin", text = "Administrator"},
        manepouh = {key = "owner", text = "Owner"},
        manepough = {key = "owner", text = "Owner"},
        vurii = {key = "friend", text = "[nether kingdom [Friend]]", textColor = Color3.fromRGB(0, 0, 0)},
    },
    colors = {
        moderator = Color3.fromRGB(255, 150, 30),
        headmod = Color3.fromRGB(230, 40, 40),
        admin = Color3.fromRGB(50, 110, 255),
        owner = Color3.fromRGB(255, 204, 51),
        friend = Color3.fromRGB(220, 30, 30),
    },
    url = "",
    alive = true,
    tags = {},
}

function ROLE.of(player)
    local r = ROLE.roles[player.Name:lower()] or ROLE.roles[player.DisplayName:lower()]
    if r then return r end
    if K.presenceUsers and K.presenceUsers[player.UserId] and ROLE.isOwner() then return K.USER_ROLE end
    return nil
end

function ROLE.isOwner()
    local r = ROLE.roles[LP.Name:lower()]
    return r ~= nil and r.key == "owner"
end

function ROLE.pill(parent, role, order)
    local tag = Instance.new("TextLabel")
    tag.Size = UDim2.new(0, 0, 0, 20)
    tag.AutomaticSize = Enum.AutomaticSize.X
    tag.BackgroundColor3 = ROLE.colors[role.key]
    tag.TextColor3 = role.textColor or Color3.fromRGB(255, 255, 255)
    tag.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
    tag.TextStrokeTransparency = role.textColor and 1 or 0.4
    tag.Font = Enum.Font.GothamBold
    tag.TextSize = 13
    tag.Text = role.text
    tag.LayoutOrder = order
    tag.Parent = parent
    local tagCorner = Instance.new("UICorner")
    tagCorner.CornerRadius = UDim.new(0, 6)
    tagCorner.Parent = tag
    local tagPad = Instance.new("UIPadding")
    tagPad.PaddingLeft = UDim.new(0, 8)
    tagPad.PaddingRight = UDim.new(0, 8)
    tagPad.Parent = tag
    return tag
end

function ROLE.apply(tbl)
    for key, hex in pairs(tbl) do
        if type(hex) == "string" and ROLE.colors[key] then
            local ok, c = pcall(Color3.fromHex, hex)
            if ok then ROLE.colors[key] = c end
        end
    end
end

local ARMOR_SLOTS = {"head", "chest", "legs", "feet"}
local EspHttp = game:GetService("HttpService")
local okIcons, Icons = pcall(resolveModule, Client, "UI.Framework.Icons")
if not okIcons then Icons = nil end

local espGui = Instance.new("ScreenGui")
espGui.Name = "ManeEspGui"
espGui.ResetOnSpawn = false
espGui.IgnoreGuiInset = true
espGui.DisplayOrder = 5
espGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
espGui.Parent = LP:WaitForChild("PlayerGui")

local espEnabled = false
K.esp = {box = false, hearts = true, gear = true, tracers = false}
local activeESP = {}
local espParts = {}

local function decodeStack(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    local ok, value = pcall(EspHttp.JSONDecode, EspHttp, raw)
    if ok and type(value) == "table" then return value end
    return nil
end

local function removeESP(player)
    local holder = activeESP[player]
    if holder then holder:Destroy() end
    activeESP[player] = nil
    espParts[player] = nil
end

local function espLine(parent, order, size, bold)
    local label = Instance.new("TextLabel")
    label.Size = UDim2.new(1, 0, 0, size + 4)
    label.BackgroundTransparency = 1
    label.TextColor3 = Color3.fromRGB(255, 255, 255)
    label.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
    label.TextStrokeTransparency = 0.2
    label.TextSize = size
    label.Font = bold and Enum.Font.GothamBold or Enum.Font.GothamMedium
    label.RichText = true
    label.Text = ""
    label.LayoutOrder = order
    label.Parent = parent
    return label
end

local function makeSlot(parent, order, size, alwaysShow)
    size = size or 28
    local slot = Instance.new("Frame")
    slot.Size = UDim2.new(0, size, 0, size + 6)
    slot.BackgroundColor3 = Color3.fromRGB(80, 160, 255)
    slot.BackgroundTransparency = 1
    slot.BorderSizePixel = 0
    slot.LayoutOrder = order
    slot.Visible = alwaysShow == true
    slot.Parent = parent
    local iconBox = Instance.new("Frame")
    iconBox.Size = UDim2.new(0, size, 0, size)
    iconBox.BackgroundColor3 = Color3.fromRGB(20, 20, 24)
    iconBox.BackgroundTransparency = 0.35
    iconBox.BorderSizePixel = 0
    iconBox.ZIndex = 3
    iconBox.Parent = slot
    local boxCorner = Instance.new("UICorner")
    boxCorner.CornerRadius = UDim.new(0, 4)
    boxCorner.Parent = iconBox
    local barBack = Instance.new("Frame")
    barBack.Position = UDim2.new(0, 2, 0, size + 2)
    barBack.Size = UDim2.new(1, -4, 0, 3)
    barBack.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
    barBack.BorderSizePixel = 0
    barBack.Visible = false
    barBack.Parent = slot
    local barFill = Instance.new("Frame")
    barFill.Size = UDim2.new(1, 0, 1, 0)
    barFill.BackgroundColor3 = Color3.fromRGB(85, 255, 85)
    barFill.BorderSizePixel = 0
    barFill.Parent = barBack
    return {slot = slot, iconBox = iconBox, barBack = barBack, barFill = barFill, key = nil, alwaysShow = alwaysShow}
end

local function setSlot(slotData, stack)
    local key = ""
    if type(stack) == "table" and stack.id then
        key = tostring(stack.id) .. "|" .. tostring(stack.dmg) .. "|" .. tostring(stack.count)
    end
    if slotData.key == key then return end
    slotData.key = key
    for _, child in ipairs(slotData.iconBox:GetChildren()) do
        if not child:IsA("UICorner") then child:Destroy() end
    end
    if key == "" then
        slotData.slot.Visible = slotData.alwaysShow == true
        slotData.barBack.Visible = false
        return
    end
    slotData.slot.Visible = true
    local drawn = false
    if Icons then
        local view = table.clone(stack)
        view.ench = view.ench or {}
        view.dmg = nil
        drawn = pcall(Icons.fill, slotData.iconBox, view, {ZIndex = 3})
    end
    if not drawn then
        local fallback = Instance.new("TextLabel")
        fallback.Size = UDim2.new(1, 0, 1, 0)
        fallback.BackgroundTransparency = 1
        fallback.Font = Enum.Font.GothamBold
        fallback.TextSize = 9
        fallback.TextColor3 = Color3.fromRGB(255, 255, 255)
        fallback.TextStrokeTransparency = 0.3
        fallback.ZIndex = 4
        fallback.Text = tostring(stack.id):sub(1, 4)
        fallback.Parent = slotData.iconBox
    end
    local okDur, left, max = pcall(Items.durabilityLeft, stack)
    if okDur and left and max and max > 0 then
        local ratio = math.clamp(left / max, 0, 1)
        slotData.barFill.Size = UDim2.new(ratio, 0, 1, 0)
        slotData.barFill.BackgroundColor3 = Color3.fromHSV(ratio / 3, 1, 1)
        slotData.barBack.Visible = true
    else
        slotData.barBack.Visible = false
    end
end

local function createESP(player)
    removeESP(player)
    if player == LP then return end
    local char = player.Character
    if not char then return end
    local head = char:FindFirstChild("Head")
    if not head then return end

    local holder = Instance.new("Frame")
    holder.Name = "EspHolder"
    holder.AnchorPoint = Vector2.new(0.5, 1)
    holder.Size = UDim2.new(0, 300, 0, 110)
    holder.BackgroundTransparency = 1
    holder.Visible = false
    holder.Parent = espGui
    local scale = Instance.new("UIScale")
    scale.Parent = holder

    local stack = Instance.new("Frame")
    stack.Size = UDim2.new(1, 0, 1, 0)
    stack.BackgroundTransparency = 1
    stack.Parent = holder
    local layout = Instance.new("UIListLayout")
    layout.FillDirection = Enum.FillDirection.Vertical
    layout.SortOrder = Enum.SortOrder.LayoutOrder
    layout.VerticalAlignment = Enum.VerticalAlignment.Bottom
    layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
    layout.Padding = UDim.new(0, 2)
    layout.Parent = stack

    local role = ROLE.of(player)
    local rolePill = nil
    if role then rolePill = ROLE.pill(stack, role, 1) end

    local heartsRow = Instance.new("Frame")
    heartsRow.Size = UDim2.new(1, 0, 0, 14)
    heartsRow.BackgroundTransparency = 1
    heartsRow.LayoutOrder = 2
    heartsRow.Parent = stack
    local heartsLayout = Instance.new("UIListLayout")
    heartsLayout.FillDirection = Enum.FillDirection.Horizontal
    heartsLayout.SortOrder = Enum.SortOrder.LayoutOrder
    heartsLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
    heartsLayout.Parent = heartsRow
    local hearts = {}
    local heartRed = Color3.fromRGB(255, 59, 59)
    local heartBlack = Color3.fromRGB(0, 0, 0)
    for i = 1, 10 do
        local h = Instance.new("TextLabel")
        h.Size = UDim2.new(0, 13, 0, 14)
        h.BackgroundTransparency = 1
        h.Font = Enum.Font.GothamBold
        h.TextSize = 14
        h.Text = "\u{2665}"
        h.TextColor3 = heartBlack
        h.TextStrokeColor3 = Color3.fromRGB(110, 110, 110)
        h.TextStrokeTransparency = 0.3
        h.LayoutOrder = i
        h.Parent = heartsRow
        local grad = Instance.new("UIGradient")
        grad.Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, heartRed),
            ColorSequenceKeypoint.new(0.5, heartRed),
            ColorSequenceKeypoint.new(0.501, heartBlack),
            ColorSequenceKeypoint.new(1, heartBlack),
        })
        grad.Enabled = false
        grad.Parent = h
        hearts[i] = {label = h, grad = grad}
    end

    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 34)
    row.BackgroundTransparency = 1
    row.LayoutOrder = 3
    row.Parent = stack
    local rowLayout = Instance.new("UIListLayout")
    rowLayout.FillDirection = Enum.FillDirection.Horizontal
    rowLayout.SortOrder = Enum.SortOrder.LayoutOrder
    rowLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
    rowLayout.VerticalAlignment = Enum.VerticalAlignment.Bottom
    rowLayout.Padding = UDim.new(0, 3)
    rowLayout.Parent = row

    local nameLabel = espLine(stack, 4, 14, true)
    local wantedLabel = espLine(stack, 5, 13, true)

    activeESP[player] = holder
    espParts[player] = {
        head = head,
        scale = scale,
        nameLabel = nameLabel,
        wantedLabel = wantedLabel,
        role = role,
        rolePill = rolePill,
        heartsRow = heartsRow,
        row = row,
        hearts = hearts,
        slots = {
            off = makeSlot(row, 1),
            head = makeSlot(row, 2),
            chest = makeSlot(row, 3),
            legs = makeSlot(row, 4),
            feet = makeSlot(row, 5),
            held = makeSlot(row, 6),
        },
    }
end

local function setHearts(parts, hp)
    if type(hp) ~= "number" then
        parts.heartsRow.Visible = false
        return
    end
    parts.heartsRow.Visible = true
    for i = 1, 10 do
        local h = parts.hearts[i]
        if hp >= i * 2 then
            h.grad.Enabled = false
            h.label.TextColor3 = Color3.fromRGB(255, 59, 59)
            h.label.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
        elseif hp >= i * 2 - 1 then
            h.label.TextColor3 = Color3.fromRGB(255, 255, 255)
            h.grad.Enabled = true
            h.label.TextStrokeColor3 = Color3.fromRGB(110, 110, 110)
        else
            h.grad.Enabled = false
            h.label.TextColor3 = Color3.fromRGB(0, 0, 0)
            h.label.TextStrokeColor3 = Color3.fromRGB(110, 110, 110)
        end
    end
end

local ESPK = {t = 0, map = {}}

local function espKill(char, parts, hp, absorb)
    local state = Controller.state
    if type(hp) ~= "number" or not state then return false end
    local now = os.clock()
    if now - ESPK.t > 0.2 then
        ESPK.t = now
        ESPK.map = {}
        for _, t in ipairs(World.targets()) do ESPK.map[t.model] = t end
    end
    local target = ESPK.map[char]
    if not target then return false end
    local mace = nil
    for i = 1, 9 do
        local it = Hands.inv.hotbar[i]
        if it and it.id == "mace" then
            mace = it
            break
        end
    end
    if not mace then return false end
    local fall = math.max(state.fallDistance, state.pos.Y - target.feet.Y)
    if fall <= Combat.SMASH_MIN_FALL then return false end
    local ok, dmg = pcall(function()
        local def = Items.def(mace)
        local raw = (def.damage or 6) + Combat.maceBonus(fall, Items.ench(mace, "density"))
        local armor, toughness, _, blast = Combat.armorTotals(parts.armorTable or {})
        return Combat.afterArmor(raw, armor, toughness, blast)
    end)
    return ok and type(dmg) == "number" and dmg >= hp + absorb
end

local function updateESPData(player, char, parts, blocks)
    if parts.rolePill then parts.rolePill.BackgroundColor3 = ROLE.colors[parts.role.key] end
    local armorRaw = char:GetAttribute("Armor")
    if armorRaw ~= parts.armorRaw then
        parts.armorRaw = armorRaw
        parts.armorTable = decodeStack(armorRaw) or {}
        for _, slot in ipairs(ARMOR_SLOTS) do
            setSlot(parts.slots[slot], parts.armorTable[slot])
        end
    end
    local hp = char:GetAttribute("Health")
    local absorb = char:GetAttribute("Absorption") or 0
    local kill = espKill(char, parts, hp, absorb)
    local wlNow = K.isWL and K.isWL(player) or false
    if hp ~= parts.hp or absorb ~= parts.absorb or blocks ~= parts.blocks or kill ~= parts.kill or parts.heartOpt ~= K.esp.hearts or parts.wl ~= wlNow then
        parts.hp, parts.absorb, parts.blocks, parts.kill, parts.heartOpt, parts.wl = hp, absorb, blocks, kill, K.esp.hearts, wlNow
        setHearts(parts, hp)
        local text = char:GetAttribute("DisplayName") or player.Name
        if type(hp) == "number" and K.esp.hearts then
            local ratio = math.clamp(hp / 20, 0, 1)
            local color = Color3.fromRGB(255, 85, 85):Lerp(Color3.fromRGB(85, 255, 85), ratio)
            text = text .. string.format(' <font color="#%s">\u{2665} %s</font>', color:ToHex(), tostring(math.floor(hp * 10 + 0.5) / 10))
            if absorb > 0 then
                text = text .. string.format(' <font color="#ffaa00">+%s</font>', tostring(math.floor(absorb * 10 + 0.5) / 10))
            end
        end
        if blocks then
            text = text .. ' <font color="#55ffff">[' .. blocks .. 'm]</font>'
        end
        if kill then
            text = text .. ' <font color="#ff4040">KILL</font>'
        end
        if wlNow then
            text = text .. ' <font color="#55ff77">[WL]</font>'
        end
        parts.nameLabel.Text = text
    end
    parts.row.Visible = K.esp.gear
    parts.heartsRow.Visible = K.esp.hearts and type(parts.hp) == "number"
    local heldRaw = char:GetAttribute("Held")
    if heldRaw ~= parts.heldRaw then
        parts.heldRaw = heldRaw
        setSlot(parts.slots.held, decodeStack(heldRaw))
    end
    local offRaw = char:GetAttribute("Offhand")
    if offRaw ~= parts.offRaw then
        parts.offRaw = offRaw
        setSlot(parts.slots.off, decodeStack(offRaw))
    end
end

track(Players.PlayerRemoving:Connect(removeESP))

track(RunService.RenderStepped:Connect(function()
    if not espEnabled then
        for p in pairs(activeESP) do removeESP(p) end
        return
    end
    local cam = workspace.CurrentCamera
    local myChar = LP.Character
    local myRoot = myChar and (myChar.PrimaryPart or myChar:FindFirstChild("HumanoidRootPart"))
    for _, player in ipairs(Players:GetPlayers()) do
        if player ~= LP then
            local char = player.Character
            local head = char and char:FindFirstChild("Head")
            local holder = activeESP[player]
            local parts = espParts[player]
            if head and (not holder or parts.head ~= head or not holder.Parent) then
                createESP(player)
                holder = activeESP[player]
                parts = espParts[player]
            elseif not head and holder then
                removeESP(player)
                holder = nil
            end
            if holder then
                local root = char.PrimaryPart or char:FindFirstChild("HumanoidRootPart")
                local on = char:GetAttribute("Alive") ~= false
                local blocks = nil
                local studs = nil
                if on and myRoot and root then
                    studs = (root.Position - myRoot.Position).Magnitude
                    on = studs <= 500
                    blocks = math.floor(studs / Config.BLOCK + 0.5)
                end
                if on then updateESPData(player, char, parts, blocks) end
                if on and cam then
                    local screen, visible = cam:WorldToViewportPoint(head.Position + Vector3.new(0, 1.3, 0))
                    on = visible and screen.Z > 0
                    if on then
                        holder.Position = UDim2.fromOffset(screen.X, screen.Y)
                        parts.scale.Scale = math.clamp(70 / math.max(studs or 70, 1), 0.6, 1)
                    end
                end
                holder.Visible = on
            end
        end
    end
end))

-- Box and Tracers | drawn with plain frames in the same gui as the name ESP, each works without the name ESP
K.espDraw = {}

function K.espDrawRemove(player)
    local d = K.espDraw[player]
    if d then
        d.box:Destroy()
        d.tracer:Destroy()
        K.espDraw[player] = nil
    end
end

function K.espDrawClear()
    for player in pairs(K.espDraw) do K.espDrawRemove(player) end
end

function K.espDrawMake(player)
    local box = Instance.new("Frame")
    box.Name = "EspBox"
    box.BackgroundTransparency = 1
    box.BorderSizePixel = 0
    box.Visible = false
    box.Parent = espGui
    local stroke = Instance.new("UIStroke")
    stroke.Color = Color3.fromRGB(255, 70, 70)
    stroke.Thickness = 1.5
    stroke.Parent = box
    local tracer = Instance.new("Frame")
    tracer.Name = "EspTracer"
    tracer.AnchorPoint = Vector2.new(0.5, 0.5)
    tracer.BackgroundColor3 = Color3.fromRGB(80, 160, 255)
    tracer.BorderSizePixel = 0
    tracer.Visible = false
    tracer.Parent = espGui
    K.espDraw[player] = {box = box, tracer = tracer}
    return K.espDraw[player]
end

track(Players.PlayerRemoving:Connect(function(player) K.espDrawRemove(player) end))

track(RunService.RenderStepped:Connect(function()
    local cam = workspace.CurrentCamera
    if not (K.esp.box or K.esp.tracers) or not cam then
        if next(K.espDraw) then K.espDrawClear() end
        return
    end
    local vp = cam.ViewportSize
    for _, player in ipairs(Players:GetPlayers()) do
        if player ~= LP then
            local char = player.Character
            local root = char and (char.PrimaryPart or char:FindFirstChild("HumanoidRootPart"))
            local shown = false
            if root and char:GetAttribute("Alive") ~= false then
                local cf, size = char:GetBoundingBox()
                local top = cam:WorldToViewportPoint(cf.Position + Vector3.new(0, size.Y / 2, 0))
                local bot = cam:WorldToViewportPoint(cf.Position - Vector3.new(0, size.Y / 2, 0))
                if top.Z > 0 and bot.Z > 0 and (root.Position - cam.CFrame.Position).Magnitude <= 600 then
                    local d = K.espDraw[player] or K.espDrawMake(player)
                    local h = math.abs(bot.Y - top.Y)
                    local w = h * 0.55
                    d.box.Visible = K.esp.box
                    d.box.Position = UDim2.fromOffset(bot.X - w / 2, math.min(top.Y, bot.Y))
                    d.box.Size = UDim2.fromOffset(w, h)
                    if K.esp.tracers then
                        local fx, fy = vp.X / 2, vp.Y
                        local dx, dy = bot.X - fx, bot.Y - fy
                        d.tracer.Visible = true
                        d.tracer.Size = UDim2.fromOffset(math.sqrt(dx * dx + dy * dy), 1.5)
                        d.tracer.Position = UDim2.fromOffset(fx + dx / 2, fy + dy / 2)
                        d.tracer.Rotation = math.deg(math.atan2(dy, dx))
                    else
                        d.tracer.Visible = false
                    end
                    shown = true
                end
            end
            if not shown then
                local d = K.espDraw[player]
                if d then
                    d.box.Visible = false
                    d.tracer.Visible = false
                end
            end
        end
    end
end))

-- LUAUI
local LuaUI = (function()
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local CoreGui = game:GetService("CoreGui")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local GuiService = game:GetService("GuiService")
local TextService = game:GetService("TextService")

local LocalPlayer = Players.LocalPlayer
local isMobile = UserInputService.TouchEnabled

local engineConns = {}
local ActiveSlider = nil
local function bindInput(signal, handler)
    local conn = signal:Connect(handler)
    table.insert(engineConns, conn)
    return conn
end

for _, oldName in ipairs({"LUAHub", "ManeClient"}) do
    pcall(function()
        local old = CoreGui:FindFirstChild(oldName)
        if old then old:Destroy() end
    end)
end

local DETECTED_GAME = "ManeClient"
local GAME_DB = {ManeClient = {name = "ManeClient"}}
local KeybindRegistry = {}
local PerfGraph = {}
local sessionStart = os.clock()

local IconsV2
pcall(function()
    IconsV2 = loadstring(game:HttpGet("https://raw.githubusercontent.com/Footagesus/Icons/main/Main-v2.lua"))()
end)

pcall(function()
    if IconsV2 and IconsV2.SetIconsType then
        IconsV2.SetIconsType("lucide")
    end
end)

local function icon(name, fallback)
    if not IconsV2 or not IconsV2.GetIcon then return fallback end
    local ok, result = pcall(IconsV2.GetIcon, name)
    if ok and type(result) == "string" and result ~= "" then
        return result
    end
    return fallback
end


local ICON_ALIASES = {flask = "flask-conical"}
local function resolveIcon(name)
    if not name then return "" end
    local id = icon(name, "")
    if id == "" and ICON_ALIASES[name] then id = icon(ICON_ALIASES[name], "") end
    return id
end

local ROOT_FOLDER = "LUAHub"
local GAME_FOLDER = ROOT_FOLDER .. "/ManeClient"
local AUTOSAVE_FILE = GAME_FOLDER .. "/_autosave.json"
local ACTIVE_FILE = GAME_FOLDER .. "/_active.txt"

local hasFileAPI = (writefile and readfile and isfile and makefolder and listfiles) ~= nil

local Config = {toggles = {}, sliders = {}, dropdowns = {}, keybinds = {}, accent = nil, menukey = "RSHIFT"}
local ActiveConfigName = "autosave"

local function ensureFolders()
    if not hasFileAPI then return end
    pcall(function()
        if not isfolder(ROOT_FOLDER) then makefolder(ROOT_FOLDER) end
        if not isfolder(GAME_FOLDER) then makefolder(GAME_FOLDER) end
    end)
end

local function saveToFile(path)
    if not hasFileAPI then return false end
    ensureFolders()
    local ok = pcall(function() writefile(path, HttpService:JSONEncode(Config)) end)
    return ok
end

local function saveAutosave() return saveToFile(AUTOSAVE_FILE) end

local function loadFromFile(path)
    if not hasFileAPI then return false end
    local ok = pcall(function()
        if isfile(path) then
            local data = HttpService:JSONDecode(readfile(path))
            Config.toggles = data.toggles or {}
            Config.sliders = data.sliders or {}
            Config.dropdowns = data.dropdowns or {}
            Config.keybinds = data.keybinds or {}
            Config.floatPos = data.floatPos
            Config.accent = data.accent or Config.accent
        end
    end)
    return ok
end

ensureFolders()
loadFromFile(AUTOSAVE_FILE)
pcall(function()
    if isfile(ACTIVE_FILE) then ActiveConfigName = readfile(ACTIVE_FILE) end
end)
pcall(function()
    if Config.accent then
        local a = Config.accent
        _G.__LUAHubAccent = Color3.fromRGB(a.r or 255, a.g or 255, a.b or 255)
    end
end)

local Theme = {
    Background   = Color3.fromRGB(7, 9, 16),
    Sidebar      = Color3.fromRGB(11, 14, 24),
    Panel        = Color3.fromRGB(15, 19, 32),
    PanelLight   = Color3.fromRGB(22, 28, 46),
    PanelLighter = Color3.fromRGB(30, 38, 62),
    ActiveTab    = Color3.fromRGB(28, 36, 60),
    Accent       = _G.__LUAHubAccent or Color3.fromRGB(212, 175, 55),
    Secondary    = Color3.fromRGB(46, 74, 125),
    Text         = Color3.fromRGB(242, 240, 232),
    TextDim      = Color3.fromRGB(150, 156, 176),
    TextVeryDim  = Color3.fromRGB(92, 100, 124),
    Border       = Color3.fromRGB(38, 46, 70),
    BorderLight  = Color3.fromRGB(62, 74, 106),
    ToggleOff    = Color3.fromRGB(40, 48, 72),
    Danger       = Color3.fromRGB(240, 85, 95),
    Success      = Color3.fromRGB(100, 220, 140),
}

local Fonts = {
    Bold    = Enum.Font.GothamBold,
    Medium  = Enum.Font.GothamMedium,
    Regular = Enum.Font.Gotham,
}

local Spring         = TweenInfo.new(0.45, Enum.EasingStyle.Back,  Enum.EasingDirection.Out)
local Smooth         = TweenInfo.new(0.30, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)
local Quick          = TweenInfo.new(0.16, Enum.EasingStyle.Quad,  Enum.EasingDirection.Out)
local Snappy         = TweenInfo.new(0.30, Enum.EasingStyle.Back,  Enum.EasingDirection.Out)
local PageTransition = TweenInfo.new(0.35, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)

local AccentTrack = {}
local AccentCallbacks = {}
local function trackAccent(inst, prop)
    table.insert(AccentTrack, {inst = inst, prop = prop})
    return inst
end
local function applyAccent(color)
    Theme.Accent = color
    for _, reg in ipairs(AccentTrack) do
        pcall(function() TweenService:Create(reg.inst, Quick, {[reg.prop] = color}):Play() end)
    end
    for _, cb in ipairs(AccentCallbacks) do
        pcall(cb, color)
    end
    Config.accent = {r = math.floor(color.R*255), g = math.floor(color.G*255), b = math.floor(color.B*255)}
    pcall(saveAutosave)
end

local Icons = {
    Throwing   = icon("navigation",      ""),
    Catching   = icon("hand",            ""),
    Magnets    = icon("magnet",          ""),
    Player     = icon("user",            ""),
    Automatics = icon("wrench",          ""),
    Defense    = icon("shield",          ""),
    Shooting   = icon("target",          ""),
    Settings   = icon("settings",        ""),
    X          = icon("x",              ""),
    Crosshair  = icon("crosshair",       ""),
    Zap        = icon("zap",            ""),
    Eye        = icon("eye",            ""),
    Monitor    = icon("monitor",         ""),
    Layers     = icon("layers",          ""),
    Save       = icon("save",            ""),
    Folder     = icon("folder",          ""),
    Trash      = icon("trash-2",         ""),
    Check      = icon("check",           ""),
    Sliders    = icon("sliders",         ""),
    Filter     = icon("filter",          ""),
    Sparkles   = icon("sparkles",        ""),
    Keyboard   = icon("keyboard",        ""),
    Home       = icon("house",            ""),
    Users      = icon("users",           ""),
    Bell       = icon("bell",            ""),
    Star       = icon("star",            ""),
    Upload     = icon("upload",          ""),
    Download   = icon("download",        ""),
    Search     = icon("search",          ""),
    Palette    = icon("palette",         ""),
}

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "ManeClient"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.IgnoreGuiInset = true
pcall(function() ScreenGui.Parent = CoreGui end)
if not ScreenGui.Parent then ScreenGui.Parent = LocalPlayer:WaitForChild("PlayerGui") end

local UI_SCALE = 0.8
local UiSizeFactor = 1
local function currentUiScale()
    local s = ScreenGui:FindFirstChildOfClass("UIScale")
    return s and s.Scale or 1
end
if not isMobile then
    local uiScale = Instance.new("UIScale")
    uiScale.Scale = UI_SCALE
    uiScale.Parent = ScreenGui
end

local mainSize = UDim2.fromOffset(920, 560)

if isMobile then
    task.spawn(function()
        local camera = workspace.CurrentCamera
        local function applyScale()
            local vp = camera.ViewportSize
            local scaleX = vp.X / 960
            local scaleY = vp.Y / 600
            local scale = math.min(scaleX, scaleY) * 0.95 * UI_SCALE * UiSizeFactor
            local existing = ScreenGui:FindFirstChildOfClass("UIScale")
            if existing then
                existing.Scale = scale
            else
                local s = Instance.new("UIScale")
                s.Scale = scale
                s.Parent = ScreenGui
            end
        end
        applyScale()
        camera:GetPropertyChangedSignal("ViewportSize"):Connect(applyScale)
    end)
end

local GlowWrap = Instance.new("Frame")
GlowWrap.Name = "GlowWrap"
GlowWrap.Size = UDim2.fromOffset(0, 0)
GlowWrap.Position = UDim2.fromScale(0.5, 0.5)
GlowWrap.AnchorPoint = Vector2.new(0.5, 0.5)
GlowWrap.BackgroundTransparency = 1
GlowWrap.Parent = ScreenGui

local Main = Instance.new("Frame")
Main.Name = "Main"
Main.Size = mainSize
Main.Position = UDim2.fromScale(0.5, 0.5)
Main.AnchorPoint = Vector2.new(0.5, 0.5)
Main.BackgroundColor3 = Theme.Background
Main.BorderSizePixel = 0
Main.ClipsDescendants = true
Main.ZIndex = 2  -- must be above bloom layers (ZIndex 1)
Main.Parent = GlowWrap
Instance.new("UICorner", Main).CornerRadius = UDim.new(0, 20)
local mainGradient = Instance.new("UIGradient", Main)
mainGradient.Rotation = 90
mainGradient.Color = ColorSequence.new(Theme.Panel, Theme.Background)

local glow1 = Instance.new("UIStroke")
glow1.Color = Theme.Accent
glow1.Thickness = 1
glow1.Transparency = 0.1
glow1.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
glow1.Parent = Main
trackAccent(glow1, "Color")

local glowLayers = {}
local glowPads    = {3, 7, 13, 22}
local glowAlphas  = {0.90, 0.94, 0.965, 0.985}
for i, pad in ipairs(glowPads) do
    local f = Instance.new("Frame")
    f.Size = UDim2.new(1, pad * 2, 1, pad * 2)
    f.Position = UDim2.fromScale(0.5, 0.5)
    f.AnchorPoint = Vector2.new(0.5, 0.5)
    f.BackgroundColor3 = Theme.Accent
    f.BackgroundTransparency = glowAlphas[i]
    f.BorderSizePixel = 0
    f.ZIndex = 1
    f.Parent = GlowWrap
    Instance.new("UICorner", f).CornerRadius = UDim.new(0, 20 + pad)
    glowLayers[i] = f
    trackAccent(f, "BackgroundColor3")
end

local openYOffset = 30

local openScale = Instance.new("UIScale")
openScale.Scale = 1
openScale.Parent = GlowWrap

local function fadeGlow(visible)
    TweenService:Create(glow1, Smooth, {Transparency = visible and 0.1 or 1}):Play()
    for i, f in ipairs(glowLayers) do
        TweenService:Create(f, Smooth, {BackgroundTransparency = visible and glowAlphas[i] or 1}):Play()
    end
end

local FloatBtn -- forward-declared: the island's handlers are defined before the button itself
local uiOpen = true
local uiGen = 0

local function animateOpen()
    uiGen = uiGen + 1
    uiOpen = true
    if K.islandApply then K.islandApply() end
    GlowWrap.Visible = true
    GlowWrap.Size = mainSize
    Main.Size = mainSize
    Main.BackgroundTransparency = 1
    openScale.Scale = 0.88
    fadeGlow(false)
    TweenService:Create(openScale, Spring, {Scale = 1}):Play()
    TweenService:Create(Main, Smooth, {BackgroundTransparency = 0}):Play()
    task.delay(0.12, function()
        if uiOpen then fadeGlow(true) end
    end)
end

local function animateClose(cb)
    uiGen = uiGen + 1
    uiOpen = false
    local myGen = uiGen
    fadeGlow(false)
    TweenService:Create(openScale, Smooth, {Scale = 0.9}):Play()
    TweenService:Create(Main, Smooth, {BackgroundTransparency = 1}):Play()
    task.delay(0.28, function()
        if myGen ~= uiGen then return end -- a newer open/close already took over
        GlowWrap.Visible = false
        openScale.Scale = 1
        Main.BackgroundTransparency = 0
        if K.islandApply then K.islandApply() end
        if cb then cb() end
    end)
end

animateOpen()

local sidebarWidth = 210

local Sidebar = Instance.new("Frame")
Sidebar.Size = UDim2.new(0, sidebarWidth, 1, 0)
Sidebar.BackgroundColor3 = Theme.Sidebar
Sidebar.BorderSizePixel = 0
Sidebar.Parent = Main
Instance.new("UICorner", Sidebar).CornerRadius = UDim.new(0, 20)

local SideDivider = Instance.new("Frame")
SideDivider.Size = UDim2.new(0, 1, 1, -30)
SideDivider.Position = UDim2.new(1, -1, 0, 15)
SideDivider.BackgroundColor3 = Theme.Border
SideDivider.BorderSizePixel = 0
SideDivider.Parent = Sidebar

local divGrad = Instance.new("UIGradient", SideDivider)
divGrad.Rotation = 90
divGrad.Transparency = NumberSequence.new({
    NumberSequenceKeypoint.new(0, 1),
    NumberSequenceKeypoint.new(0.5, 0),
    NumberSequenceKeypoint.new(1, 1),
})

local Header = Instance.new("Frame")
Header.Size = UDim2.new(1, 0, 0, 84)
Header.BackgroundTransparency = 1
Header.Parent = Sidebar

local Logo = Instance.new("TextLabel")
Logo.BackgroundTransparency = 1
Logo.Text = "MANE"
Logo.Font = Fonts.Bold
Logo.TextColor3 = Theme.Accent
Logo.Parent = Header
Logo.Size = UDim2.new(1, -22, 0, 44)
Logo.Position = UDim2.fromOffset(22, 14)
Logo.TextSize = 30
Logo.TextXAlignment = Enum.TextXAlignment.Left
trackAccent(Logo, "TextColor3")

local GameTag = Instance.new("TextLabel")
GameTag.BackgroundTransparency = 1
GameTag.Text = (GAME_DB[DETECTED_GAME] and GAME_DB[DETECTED_GAME].name or "Unknown"):upper()
GameTag.Font = Fonts.Medium
GameTag.TextColor3 = Theme.TextVeryDim
GameTag.Parent = Header
GameTag.Size = UDim2.new(1, -22, 0, 12)
GameTag.Position = UDim2.fromOffset(22, 58)
GameTag.TextSize = 9
GameTag.TextXAlignment = Enum.TextXAlignment.Left
GameTag.Visible = true

local SearchWrap = Instance.new("Frame")
SearchWrap.Size = UDim2.new(1, -24, 0, 30)
SearchWrap.Position = UDim2.fromOffset(12, 90)
SearchWrap.BackgroundColor3 = Theme.PanelLight
SearchWrap.BorderSizePixel = 0
SearchWrap.Parent = Sidebar
Instance.new("UICorner", SearchWrap).CornerRadius = UDim.new(0, 12)
local swStroke = Instance.new("UIStroke", SearchWrap); swStroke.Color = Theme.Border

local searchIconImg = Instance.new("ImageLabel", SearchWrap)
searchIconImg.Size = UDim2.fromOffset(14, 14)
searchIconImg.Position = UDim2.new(0, 8, 0.5, -7)
searchIconImg.BackgroundTransparency = 1
searchIconImg.ImageColor3 = Theme.TextDim
searchIconImg.Image = Icons.Search

local searchInput = Instance.new("TextBox", SearchWrap)
searchInput.Size = UDim2.new(1, -32, 1, 0)
searchInput.Position = UDim2.fromOffset(26, 0)
searchInput.BackgroundTransparency = 1
searchInput.Text = ""
searchInput.PlaceholderText = "Search tabs..."
searchInput.PlaceholderColor3 = Theme.TextVeryDim
searchInput.Font = Fonts.Regular
searchInput.TextSize = 12
searchInput.TextColor3 = Theme.Text
searchInput.TextXAlignment = Enum.TextXAlignment.Left
searchInput.ClearTextOnFocus = false

searchInput.Focused:Connect(function()
    TweenService:Create(swStroke, Quick, {Color = Theme.BorderLight}):Play()
end)
searchInput.FocusLost:Connect(function()
    TweenService:Create(swStroke, Quick, {Color = Theme.Border}):Play()
end)

local NavContainer = Instance.new("ScrollingFrame")
NavContainer.Size = UDim2.new(1, 0, 1, -132)
NavContainer.Position = UDim2.fromOffset(0, 128)
NavContainer.BackgroundTransparency = 1
NavContainer.BorderSizePixel = 0
NavContainer.ScrollBarThickness = 0
NavContainer.CanvasSize = UDim2.new(0, 0, 0, 0)
NavContainer.AutomaticCanvasSize = Enum.AutomaticSize.Y
NavContainer.Parent = Sidebar

local NavList = Instance.new("UIListLayout", NavContainer)
NavList.Padding = UDim.new(0, 6)
NavList.SortOrder = Enum.SortOrder.LayoutOrder

local NavPadding = Instance.new("UIPadding", NavContainer)
NavPadding.PaddingLeft = UDim.new(0, 12)
NavPadding.PaddingRight = UDim.new(0, 12)
NavPadding.PaddingBottom = UDim.new(0, 20)

local selectors = {}
local PageTitle, PageSubtitle

local pages = {}
local buttons = {}
local pageSubtitles = {}
local pageWrappers = {}

local function createNavButton(name, iconId, order, isDivider)
    if isDivider then
        local div = Instance.new("Frame")
        div.Size = UDim2.new(1, -10, 0, 1)
        div.BackgroundColor3 = Theme.Border
        div.BorderSizePixel = 0
        div.LayoutOrder = order
        div.Parent = NavContainer
        return
    end

    local btn = Instance.new("TextButton")
    btn.Name = name
    btn.Size = UDim2.new(1, 0, 0, 42)
    btn.BackgroundColor3 = Theme.ActiveTab
    btn.BackgroundTransparency = 1
    btn.Text = ""
    btn.AutoButtonColor = false
    btn.LayoutOrder = order
    btn.Parent = NavContainer
    Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 12)

    local btnStroke = Instance.new("UIStroke", btn)
    btnStroke.Color = Theme.BorderLight
    btnStroke.Thickness = 1
    btnStroke.Transparency = 1

    local accentBar = Instance.new("Frame")
    accentBar.Size = UDim2.new(0, 0, 0.55, 0)
    accentBar.Position = UDim2.new(0, -6, 0.225, 0)
    accentBar.BackgroundColor3 = Theme.Accent
    accentBar.BorderSizePixel = 0
    accentBar.Parent = btn
    Instance.new("UICorner", accentBar).CornerRadius = UDim.new(1, 0)
    trackAccent(accentBar, "BackgroundColor3")

    local isCustomIcon = false
    local iconImg = Instance.new("ImageLabel")
    iconImg.Size = UDim2.fromOffset(18, 18)
    iconImg.Position = UDim2.fromOffset(14, 12)
    iconImg.BackgroundTransparency = 1
    iconImg.ImageColor3 = Theme.TextDim
    iconImg.Image = iconId or ""
    iconImg.Parent = btn

    local label
    local labelOffset = 42
    local labelSize = 14
    label = Instance.new("TextLabel")
    label.Size = UDim2.new(1, -labelOffset - 4, 1, 0)
    label.Position = UDim2.fromOffset(labelOffset, 0)
    label.BackgroundTransparency = 1
    label.Text = name
    label.Font = Fonts.Medium
    label.TextSize = labelSize
    label.TextColor3 = Theme.TextDim
    label.TextXAlignment = Enum.TextXAlignment.Left
    label.TextTruncate = Enum.TextTruncate.AtEnd
    label.Parent = btn

    buttons[name] = {button = btn, icon = iconImg, label = label, accent = accentBar, stroke = btnStroke}

    btn.MouseEnter:Connect(function()
        if buttons[name].active then return end
        TweenService:Create(btn, Quick, {BackgroundTransparency = 0.85}):Play()
        TweenService:Create(iconImg, Quick, {ImageColor3 = Color3.fromRGB(210, 210, 215)}):Play()
        if label then TweenService:Create(label, Quick, {TextColor3 = Color3.fromRGB(210, 210, 215)}):Play() end
    end)
    btn.MouseLeave:Connect(function()
        if buttons[name].active then return end
        TweenService:Create(btn, Quick, {BackgroundTransparency = 1}):Play()
        TweenService:Create(iconImg, Quick, {ImageColor3 = Theme.TextDim}):Play()
        if label then TweenService:Create(label, Quick, {TextColor3 = Theme.TextDim}):Play() end
    end)

    local function selectTab()
        for pname, wrap in pairs(pageWrappers) do
            if pname == name then
                wrap.Visible = true
                wrap.Position = UDim2.fromOffset(0, 16)
                TweenService:Create(wrap, PageTransition, {Position = UDim2.fromOffset(0, 0)}):Play()
            else
                wrap.Visible = false
            end
        end
        for bname, data in pairs(buttons) do
            local active = bname == name
            data.active = active
            TweenService:Create(data.button, Smooth, {BackgroundTransparency = active and 0 or 1}):Play()
            TweenService:Create(data.icon, Smooth, {ImageColor3 = active and Theme.Accent or Theme.TextDim}):Play()
            if data.label then
                TweenService:Create(data.label, Smooth, {TextColor3 = active and Theme.Text or Theme.TextDim}):Play()
            end
            TweenService:Create(data.accent, Spring, {
                Size = active and UDim2.new(0, 3, 0.5, 0) or UDim2.new(0, 0, 0.5, 0)
            }):Play()
            TweenService:Create(data.stroke, Smooth, {Transparency = active and 0 or 1}):Play()
        end
        task.spawn(function()
            TweenService:Create(PageTitle, Quick, {TextTransparency = 1}):Play()
            TweenService:Create(PageSubtitle, Quick, {TextTransparency = 1}):Play()
            task.wait(0.12)
            PageTitle.Text = name
            PageSubtitle.Text = pageSubtitles[name] or ""
            TweenService:Create(PageTitle, Spring, {TextTransparency = 0}):Play()
            TweenService:Create(PageSubtitle, Spring, {TextTransparency = 0}):Play()
        end)
    end
    selectors[name] = selectTab
    btn.MouseButton1Click:Connect(selectTab)
    return btn
end

local Content = Instance.new("Frame")
Content.Size = UDim2.new(1, -sidebarWidth, 1, 0)
Content.Position = UDim2.new(0, sidebarWidth, 0, 0)
Content.BackgroundTransparency = 1
Content.ClipsDescendants = true
Content.Parent = Main

local StatusBar = Instance.new("Frame")
StatusBar.Name = "StatusBar"
StatusBar.Size = UDim2.new(1, 0, 0, 22)
StatusBar.Position = UDim2.new(0, 0, 1, -22)
StatusBar.BackgroundColor3 = Theme.Panel
StatusBar.BorderSizePixel = 0
StatusBar.ZIndex = 6
StatusBar.Parent = Content
Instance.new("UICorner", StatusBar).CornerRadius = UDim.new(0, 20)
local sbBorderTop = Instance.new("Frame", StatusBar)
sbBorderTop.Size = UDim2.new(1, 0, 0, 1)
sbBorderTop.Position = UDim2.new(0, 0, 0, 0)
sbBorderTop.BackgroundColor3 = Theme.Border
sbBorderTop.BorderSizePixel = 0
sbBorderTop.ZIndex = 7
local sbLayout = Instance.new("UIListLayout", StatusBar)
sbLayout.FillDirection = Enum.FillDirection.Horizontal
sbLayout.VerticalAlignment = Enum.VerticalAlignment.Center
sbLayout.Padding = UDim.new(0, 0)
Instance.new("UIPadding", StatusBar).PaddingLeft = UDim.new(0, 10)

local function sbItem(text)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0, 100, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = text
    lbl.Font = Fonts.Regular
    lbl.TextSize = 10
    lbl.TextColor3 = Theme.TextDim
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.ZIndex = 7
    lbl.Parent = StatusBar
    return lbl
end
local sbFPS     = sbItem("FPS: --")
local sbPing    = sbItem("Ping: --ms")
local sbPlayers = sbItem("Players: --")

local TopBar = Instance.new("Frame")
TopBar.Size = UDim2.new(1, 0, 0, 74)
TopBar.BackgroundTransparency = 1
TopBar.Parent = Content

PageTitle = Instance.new("TextLabel")
PageTitle.BackgroundTransparency = 1
PageTitle.Text = ""
PageTitle.Font = Fonts.Bold
PageTitle.TextColor3 = Theme.Text
PageTitle.TextXAlignment = Enum.TextXAlignment.Left
PageTitle.Size = UDim2.new(1, -200, 0, 32)
PageTitle.Position = UDim2.fromOffset(24, 16)
PageTitle.TextSize = 24
PageTitle.Parent = TopBar

PageSubtitle = Instance.new("TextLabel")
PageSubtitle.Size = UDim2.new(1, -200, 0, 16)
PageSubtitle.Position = UDim2.fromOffset(24, 46)
PageSubtitle.BackgroundTransparency = 1
PageSubtitle.Text = ""
PageSubtitle.Font = Fonts.Regular
PageSubtitle.TextSize = 12
PageSubtitle.TextColor3 = Theme.TextDim
PageSubtitle.TextXAlignment = Enum.TextXAlignment.Left
PageSubtitle.Visible = true
PageSubtitle.Parent = TopBar

local ConfigChip = Instance.new("Frame")
ConfigChip.Size = UDim2.fromOffset(120, 26)
ConfigChip.Position = UDim2.new(1, -166, 0, 24)
ConfigChip.BackgroundColor3 = Theme.Panel
ConfigChip.BorderSizePixel = 0
ConfigChip.Visible = false
ConfigChip.Parent = TopBar
Instance.new("UICorner", ConfigChip).CornerRadius = UDim.new(1, 0)
local chipStroke = Instance.new("UIStroke", ConfigChip)
chipStroke.Color = Theme.Accent
trackAccent(chipStroke, "Color")

local chipDot = Instance.new("Frame")
chipDot.Size = UDim2.fromOffset(6, 6)
chipDot.Position = UDim2.new(0, 10, 0.5, -3)
chipDot.BackgroundColor3 = Theme.Success
chipDot.BorderSizePixel = 0
chipDot.Parent = ConfigChip
Instance.new("UICorner", chipDot).CornerRadius = UDim.new(1, 0)

local chipText = Instance.new("TextLabel")
chipText.Size = UDim2.new(1, -24, 1, 0)
chipText.Position = UDim2.fromOffset(20, 0)
chipText.BackgroundTransparency = 1
chipText.Text = ActiveConfigName
chipText.Font = Fonts.Medium
chipText.TextSize = 11
chipText.TextColor3 = Theme.Text
chipText.TextXAlignment = Enum.TextXAlignment.Left
chipText.TextTruncate = Enum.TextTruncate.AtEnd
chipText.Parent = ConfigChip

local CloseBtn = Instance.new("TextButton")
CloseBtn.Size = UDim2.fromOffset(32, 32)
CloseBtn.Position = UDim2.new(1, -42, 0, 21)
CloseBtn.BackgroundColor3 = Theme.Panel
CloseBtn.Text = ""
CloseBtn.AutoButtonColor = false
CloseBtn.Parent = TopBar
Instance.new("UICorner", CloseBtn).CornerRadius = UDim.new(0, 12)
local cs = Instance.new("UIStroke", CloseBtn); cs.Color = Theme.Border

local CloseIcon = Instance.new("ImageLabel")
CloseIcon.Size = UDim2.fromOffset(14, 14)
CloseIcon.Position = UDim2.new(0.5, -7, 0.5, -7)
CloseIcon.BackgroundTransparency = 1
CloseIcon.ImageColor3 = Theme.Text
CloseIcon.Image = Icons.X
CloseIcon.Parent = CloseBtn

CloseBtn.MouseEnter:Connect(function()
    TweenService:Create(CloseBtn, Quick, {BackgroundColor3 = Theme.PanelLight}):Play()
end)
CloseBtn.MouseLeave:Connect(function()
    TweenService:Create(CloseBtn, Quick, {BackgroundColor3 = Theme.Panel}):Play()
end)

local PageArea = Instance.new("Frame")
PageArea.Size = UDim2.new(1, -30, 1, -108)
PageArea.Position = UDim2.fromOffset(15, 80)
PageArea.BackgroundTransparency = 1
PageArea.ClipsDescendants = true
PageArea.Parent = Content

local sectionOrderCounters = {}

local function nextOrder(parent)
    sectionOrderCounters[parent] = (sectionOrderCounters[parent] or 0) + 1
    return sectionOrderCounters[parent]
end

local function createPage(name, subtitle)
    pageSubtitles[name] = subtitle or ""
    local wrapper = Instance.new("Frame")
    wrapper.Name = name .. "_wrap"
    wrapper.Size = UDim2.fromScale(1, 1)
    wrapper.BackgroundTransparency = 1
    wrapper.ClipsDescendants = false
    wrapper.Visible = false
    wrapper.Parent = PageArea
    pageWrappers[name] = wrapper

    local p = Instance.new("ScrollingFrame")
    p.Name = name
    p.Size = UDim2.fromScale(1, 1)
    p.BackgroundTransparency = 1
    p.BorderSizePixel = 0
    p.ScrollBarThickness = 2
    p.ScrollBarImageColor3 = Theme.BorderLight
    p.CanvasSize = UDim2.new(0, 0, 0, 0)
    p.AutomaticCanvasSize = Enum.AutomaticSize.Y
    p.Parent = wrapper
    pages[name] = p
    return p
end

local function createColumns(page)
    local container = Instance.new("Frame")
    container.Size = UDim2.new(1, 0, 0, 0)
    container.AutomaticSize = Enum.AutomaticSize.Y
    container.BackgroundTransparency = 1
    container.Parent = page
    local cp = Instance.new("UIPadding", container)
    cp.PaddingTop = UDim.new(0, 10)
    cp.PaddingBottom = UDim.new(0, 10)
    cp.PaddingLeft = UDim.new(0, 2)
    cp.PaddingRight = UDim.new(0, 2)

    local layout = Instance.new("UIListLayout", container)
    layout.FillDirection = Enum.FillDirection.Horizontal
    layout.Padding = UDim.new(0, 12)
    layout.SortOrder = Enum.SortOrder.LayoutOrder

    local function newCol(order)
        local col = Instance.new("Frame")
        col.Size = UDim2.new(0.5, -6, 0, 0)
        col.AutomaticSize = Enum.AutomaticSize.Y
        col.BackgroundTransparency = 1
        col.LayoutOrder = order
        col.Parent = container
        local cl = Instance.new("UIListLayout", col)
        cl.Padding = UDim.new(0, 12)
        cl.SortOrder = Enum.SortOrder.LayoutOrder
        return col
    end
    return newCol(1), newCol(2)
end

local function createSingleColumn(page)
    local layout = Instance.new("UIListLayout", page)
    layout.Padding = UDim.new(0, 12)
    layout.SortOrder = Enum.SortOrder.LayoutOrder
    local pp = Instance.new("UIPadding", page)
    pp.PaddingTop = UDim.new(0, 10)
    pp.PaddingBottom = UDim.new(0, 10)
    pp.PaddingLeft = UDim.new(0, 2)
    pp.PaddingRight = UDim.new(0, 2)
end

local function createSection(parent, title)
    local section = Instance.new("Frame")
    section.Size = UDim2.new(1, 0, 0, 0)
    section.AutomaticSize = Enum.AutomaticSize.Y
    section.BackgroundColor3 = Theme.Panel
    section.BorderSizePixel = 0
    section.Parent = parent
    Instance.new("UICorner", section).CornerRadius = UDim.new(0, 16)
    local s = Instance.new("UIStroke", section)
    s.Color = Theme.Border
    s.Transparency = 0.4

    local outerPad = Instance.new("UIPadding", section)
    outerPad.PaddingLeft = UDim.new(0, 16)
    outerPad.PaddingRight = UDim.new(0, 16)

    local outerLayout = Instance.new("UIListLayout", section)
    outerLayout.Padding = UDim.new(0, 0)
    outerLayout.SortOrder = Enum.SortOrder.LayoutOrder

    local headerBtn = Instance.new("TextButton")
    headerBtn.Size = UDim2.new(1, 0, 0, 34)
    headerBtn.BackgroundTransparency = 1
    headerBtn.Text = ""
    headerBtn.AutoButtonColor = false
    headerBtn.LayoutOrder = 1
    headerBtn.Parent = section

    local headerText = Instance.new("TextLabel", headerBtn)
    headerText.Size = UDim2.new(1, -24, 1, 0)
    headerText.BackgroundTransparency = 1
    headerText.Text = title
    headerText.Font = Fonts.Bold
    headerText.TextSize = 13
    headerText.TextColor3 = Theme.Text
    headerText.TextXAlignment = Enum.TextXAlignment.Left

    local chevronLbl = Instance.new("ImageLabel", headerBtn)
    chevronLbl.Size = UDim2.fromOffset(14, 14)
    chevronLbl.Position = UDim2.new(1, -18, 0.5, -7)
    chevronLbl.BackgroundTransparency = 1
    chevronLbl.ImageColor3 = Theme.TextVeryDim
    chevronLbl.Image = Icons.Download
    chevronLbl.Rotation = 0

    local body = Instance.new("Frame")
    body.Name = "Body"
    body.Size = UDim2.new(1, 0, 0, 0)
    body.AutomaticSize = Enum.AutomaticSize.Y
    body.BackgroundTransparency = 1
    body.ClipsDescendants = true
    body.LayoutOrder = 2
    body.Parent = section

    local bodyPad = Instance.new("UIPadding", body)
    bodyPad.PaddingBottom = UDim.new(0, 14)

    local bodyLayout = Instance.new("UIListLayout", body)
    bodyLayout.Padding = UDim.new(0, 10)
    bodyLayout.SortOrder = Enum.SortOrder.LayoutOrder

    local collapsed = false
    local lastExpandedH = 0

    headerBtn.MouseButton1Click:Connect(function()
        collapsed = not collapsed
        if collapsed then
            lastExpandedH = body.AbsoluteSize.Y
            body.AutomaticSize = Enum.AutomaticSize.None
            TweenService:Create(body, Quick, {Size = UDim2.new(1, 0, 0, 0)}):Play()
            TweenService:Create(chevronLbl, Quick, {Rotation = -90}):Play()
        else
            body.AutomaticSize = Enum.AutomaticSize.None
            body.Size = UDim2.new(1, 0, 0, 0)
            TweenService:Create(body, Quick, {Size = UDim2.new(1, 0, 0, lastExpandedH)}):Play()
            TweenService:Create(chevronLbl, Quick, {Rotation = 0}):Play()
            task.delay(0.22, function()
                if not collapsed then body.AutomaticSize = Enum.AutomaticSize.Y end
            end)
        end
    end)

    return body  -- callers add children to body, preserving existing API
end

local function createSubHeader(parent, title, iconId)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 22)
    row.BackgroundTransparency = 1
    row.LayoutOrder = nextOrder(parent)
    row.Parent = parent

    local bar = Instance.new("Frame")
    bar.Size = UDim2.fromOffset(3, 14)
    bar.Position = UDim2.new(0, 0, 0.5, -7)
    bar.BackgroundColor3 = Theme.Accent
    bar.BorderSizePixel = 0
    bar.Parent = row
    Instance.new("UICorner", bar).CornerRadius = UDim.new(1, 0)
    trackAccent(bar, "BackgroundColor3")

    if iconId and iconId ~= "" then
        local iconImg = Instance.new("ImageLabel")
        iconImg.Size = UDim2.fromOffset(14, 14)
        iconImg.Position = UDim2.new(0, 10, 0.5, -7)
        iconImg.BackgroundTransparency = 1
        iconImg.ImageColor3 = Theme.Text
        iconImg.Image = iconId
        iconImg.Parent = row
    end

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -32, 1, 0)
    lbl.Position = UDim2.fromOffset((iconId and iconId ~= "") and 30 or 12, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = title
    lbl.Font = Fonts.Bold
    lbl.TextSize = 13
    lbl.TextColor3 = Theme.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    return row
end

local KeyShortNames = {
    [Enum.KeyCode.LeftShift]   = "LSHIFT",
    [Enum.KeyCode.RightShift]  = "RSHIFT",
    [Enum.KeyCode.LeftControl] = "LCTRL",
    [Enum.KeyCode.RightControl]= "RCTRL",
    [Enum.KeyCode.LeftAlt]     = "LALT",
    [Enum.KeyCode.RightAlt]    = "RALT",
    [Enum.KeyCode.Space]       = "SPACE",
    [Enum.KeyCode.Tab]         = "TAB",
    [Enum.KeyCode.Return]      = "ENTER",
}

local ToastContainer = Instance.new("Frame")
ToastContainer.Name = "ToastContainer"
ToastContainer.Size = UDim2.fromOffset(290, 0)
ToastContainer.Position = UDim2.new(1, -302, 1, -12)
ToastContainer.AnchorPoint = Vector2.new(0, 1)
ToastContainer.BackgroundTransparency = 1
ToastContainer.ZIndex = 120
ToastContainer.Parent = ScreenGui

local toastLayout = Instance.new("UIListLayout", ToastContainer)
toastLayout.VerticalAlignment = Enum.VerticalAlignment.Bottom
toastLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
toastLayout.Padding = UDim.new(0, 6)
toastLayout.SortOrder = Enum.SortOrder.LayoutOrder

local toastCount = 0
local toastTypeData = {
    success = {color = Color3.fromRGB(100, 220, 140), iconName = "check",          bg = Color3.fromRGB(12, 28, 18)},
    error   = {color = Color3.fromRGB(235, 80,  80),  iconName = "x",              bg = Color3.fromRGB(28, 12, 12)},
    warning = {color = Color3.fromRGB(235, 165, 50),  iconName = "alert-triangle",  bg = Color3.fromRGB(28, 22, 10)},
    info    = {color = Color3.fromRGB(90,  160, 255), iconName = "info",            bg = Color3.fromRGB(10, 18, 30)},
}

local NotifyLog = {entries = {}}

local function Notify(title, message, ntype)
    ntype = ntype or "info"
    table.insert(NotifyLog.entries, 1, {
        t = string.format("%ds", math.floor(os.clock() - sessionStart)),
        title = title, msg = message, kind = ntype,
    })
    while #NotifyLog.entries > 40 do table.remove(NotifyLog.entries) end
    if NotifyLog.render then NotifyLog.render() end
    local td = toastTypeData[ntype] or toastTypeData.info
    toastCount = toastCount + 1

    local toast = Instance.new("Frame")
    toast.Name = "toast" .. toastCount
    local msgH = math.max(26, TextService:GetTextSize(message, 11, Enum.Font.Gotham, Vector2.new(246, 1000)).Y)
    toast.Size = UDim2.fromOffset(290, 38 + msgH)
    toast.BackgroundColor3 = td.bg
    toast.BorderSizePixel = 0
    toast.ClipsDescendants = true
    toast.LayoutOrder = toastCount
    toast.BackgroundTransparency = 1
    toast.Parent = ToastContainer
    Instance.new("UICorner", toast).CornerRadius = UDim.new(0, 16)
    local ts = Instance.new("UIStroke", toast)
    ts.Color = td.color; ts.Thickness = 1; ts.Transparency = 0.5

    local accentBar = Instance.new("Frame", toast)
    accentBar.Size = UDim2.new(0, 3, 1, 0)
    accentBar.BackgroundColor3 = td.color
    accentBar.BorderSizePixel = 0

    local iconImg = Instance.new("ImageLabel", toast)
    iconImg.Size = UDim2.fromOffset(20, 20)
    iconImg.Position = UDim2.fromOffset(14, 12)
    iconImg.BackgroundTransparency = 1
    iconImg.ImageColor3 = td.color
    iconImg.Image = icon(td.iconName, "")

    local titleLbl = Instance.new("TextLabel", toast)
    titleLbl.Size = UDim2.new(1, -44, 0, 18)
    titleLbl.Position = UDim2.fromOffset(40, 10)
    titleLbl.BackgroundTransparency = 1
    titleLbl.Text = title
    titleLbl.Font = Fonts.Bold
    titleLbl.TextSize = 13
    titleLbl.TextColor3 = Color3.fromRGB(255, 255, 255)
    titleLbl.TextXAlignment = Enum.TextXAlignment.Left

    local msgLbl = Instance.new("TextLabel", toast)
    msgLbl.Size = UDim2.new(1, -44, 0, msgH)
    msgLbl.Position = UDim2.fromOffset(40, 28)
    msgLbl.BackgroundTransparency = 1
    msgLbl.Text = message
    msgLbl.Font = Fonts.Regular
    msgLbl.TextSize = 11
    msgLbl.TextColor3 = Color3.fromRGB(180, 180, 185)
    msgLbl.TextXAlignment = Enum.TextXAlignment.Left
    msgLbl.TextWrapped = true

    local progBg = Instance.new("Frame", toast)
    progBg.Size = UDim2.new(1, 0, 0, 3)
    progBg.Position = UDim2.new(0, 0, 1, -3)
    progBg.BackgroundColor3 = Color3.fromRGB(30, 30, 35)
    progBg.BorderSizePixel = 0

    local prog = Instance.new("Frame", progBg)
    prog.Size = UDim2.fromScale(1, 1)
    prog.BackgroundColor3 = td.color
    prog.BorderSizePixel = 0

    toast.Position = UDim2.fromOffset(340, 0)
    TweenService:Create(toast, Spring, {BackgroundTransparency = 0, Position = UDim2.fromOffset(0, 0)}):Play()
    TweenService:Create(prog, TweenInfo.new(3, Enum.EasingStyle.Linear), {Size = UDim2.fromScale(0, 1)}):Play()

    local function dismiss()
        if not toast.Parent then return end
        TweenService:Create(toast, Smooth, {BackgroundTransparency = 1, Position = UDim2.fromOffset(340, 0)}):Play()
        task.delay(0.3, function()
            if toast.Parent then toast:Destroy() end
        end)
    end

    task.delay(3, dismiss)

    local dismissBtn = Instance.new("TextButton", toast)
    dismissBtn.Size = UDim2.fromScale(1, 1)
    dismissBtn.BackgroundTransparency = 1
    dismissBtn.Text = ""
    dismissBtn.ZIndex = 10
    dismissBtn.MouseButton1Click:Connect(dismiss)
end

local Island = {}
local Hud = {keybindsOn = false}
local hudWatermark, refreshKeybindList
do

hudWatermark = Instance.new("TextLabel")
hudWatermark.Name = "Watermark"
hudWatermark.AnchorPoint = Vector2.new(0, 1)
hudWatermark.Position = UDim2.new(0, 12, 1, -12)
hudWatermark.Size = UDim2.fromOffset(0, 26)
hudWatermark.AutomaticSize = Enum.AutomaticSize.X
hudWatermark.BackgroundColor3 = Theme.Panel
hudWatermark.BackgroundTransparency = 0.1
hudWatermark.BorderSizePixel = 0
hudWatermark.Font = Fonts.Medium
hudWatermark.TextSize = 11
hudWatermark.TextColor3 = Theme.TextDim
hudWatermark.Text = "Mane Client"
hudWatermark.Visible = false
hudWatermark.ZIndex = 50
hudWatermark.Parent = ScreenGui
Instance.new("UICorner", hudWatermark).CornerRadius = UDim.new(1, 0)
local hudWmStroke = Instance.new("UIStroke", hudWatermark)
hudWmStroke.Color = Theme.Border
local hudWmPad = Instance.new("UIPadding", hudWatermark)
hudWmPad.PaddingLeft = UDim.new(0, 12)
hudWmPad.PaddingRight = UDim.new(0, 12)

local hudKeybinds = Instance.new("Frame")
hudKeybinds.Name = "KeybindList"
hudKeybinds.AnchorPoint = Vector2.new(1, 0.5)
hudKeybinds.Position = UDim2.new(1, -12, 0.5, 0)
hudKeybinds.Size = UDim2.fromOffset(190, 0)
hudKeybinds.AutomaticSize = Enum.AutomaticSize.Y
hudKeybinds.BackgroundColor3 = Theme.Panel
hudKeybinds.BackgroundTransparency = 0.1
hudKeybinds.BorderSizePixel = 0
hudKeybinds.Visible = false
hudKeybinds.ZIndex = 50
hudKeybinds.Parent = ScreenGui
Instance.new("UICorner", hudKeybinds).CornerRadius = UDim.new(0, 16)
local hudKbStroke = Instance.new("UIStroke", hudKeybinds)
hudKbStroke.Color = Theme.Border
local hudKbPad = Instance.new("UIPadding", hudKeybinds)
hudKbPad.PaddingTop = UDim.new(0, 10)
hudKbPad.PaddingBottom = UDim.new(0, 10)
hudKbPad.PaddingLeft = UDim.new(0, 12)
hudKbPad.PaddingRight = UDim.new(0, 12)
local hudKbLayout = Instance.new("UIListLayout", hudKeybinds)
hudKbLayout.Padding = UDim.new(0, 6)
hudKbLayout.SortOrder = Enum.SortOrder.LayoutOrder

local hudKbTitle = Instance.new("TextLabel")
hudKbTitle.Size = UDim2.new(1, 0, 0, 14)
hudKbTitle.LayoutOrder = 0
hudKbTitle.BackgroundTransparency = 1
hudKbTitle.Text = "KEYBINDS"
hudKbTitle.Font = Fonts.Bold
hudKbTitle.TextSize = 10
hudKbTitle.TextColor3 = Theme.TextDim
hudKbTitle.TextXAlignment = Enum.TextXAlignment.Left
hudKbTitle.ZIndex = 51
hudKbTitle.Parent = hudKeybinds

local hudKbSignature = ""
refreshKeybindList = function()
    local entries = {}
    for _, reg in pairs(KeybindRegistry) do
        local bind = reg.get()
        if bind and bind ~= "NONE" then
            table.insert(entries, {label = reg.label, bind = bind})
        end
    end
    table.sort(entries, function(a, b) return a.label < b.label end)

    local sig = ""
    for _, e in ipairs(entries) do sig = sig .. e.label .. "=" .. e.bind .. ";" end
    if sig == hudKbSignature then return end
    hudKbSignature = sig

    for _, child in ipairs(hudKeybinds:GetChildren()) do
        if child:IsA("Frame") then child:Destroy() end
    end
    hudKeybinds.Visible = Hud.keybindsOn and #entries > 0

    for i, e in ipairs(entries) do
        local row = Instance.new("Frame")
        row.Size = UDim2.new(1, 0, 0, 16)
        row.LayoutOrder = i
        row.BackgroundTransparency = 1
        row.ZIndex = 51
        row.Parent = hudKeybinds

        local lbl = Instance.new("TextLabel")
        lbl.Size = UDim2.new(1, -70, 1, 0)
        lbl.BackgroundTransparency = 1
        lbl.Text = e.label
        lbl.Font = Fonts.Medium
        lbl.TextSize = 12
        lbl.TextColor3 = Theme.Text
        lbl.TextXAlignment = Enum.TextXAlignment.Left
        lbl.TextTruncate = Enum.TextTruncate.AtEnd
        lbl.ZIndex = 52
        lbl.Parent = row

        local key = Instance.new("TextLabel")
        key.Size = UDim2.new(0, 64, 1, 0)
        key.Position = UDim2.new(1, -64, 0, 0)
        key.BackgroundColor3 = Theme.PanelLighter
        key.BorderSizePixel = 0
        key.Text = e.bind
        key.Font = Fonts.Bold
        key.TextSize = 10
        key.TextColor3 = Theme.Accent
        key.ZIndex = 52
        key.Parent = row
        Instance.new("UICorner", key).CornerRadius = UDim.new(0, 8)
    end
end

local hudPanicked = false
function Hud.togglePanic()
    hudPanicked = not hudPanicked
    ScreenGui.Enabled = not hudPanicked
end

local SIZE_FACTORS = {Small = 0.85, Normal = 1, Large = 1.2}
function Hud.setSize(option)
    local f = SIZE_FACTORS[option] or 1
    local s = ScreenGui:FindFirstChildOfClass("UIScale")
    if s then s.Scale = s.Scale / UiSizeFactor * f end
    UiSizeFactor = f
end

function Hud.setWatermark(on)
    hudWatermark.Visible = on
end
function Hud.setKeybindList(on)
    Hud.keybindsOn = on
    hudKbSignature = ""
    refreshKeybindList()
end

end

local accentPresets = {
    {name = "Gold",   color = Color3.fromRGB(212, 175, 55)},
    {name = "White",  color = Color3.fromRGB(255, 255, 255)},
    {name = "Blue",   color = Color3.fromRGB(90, 160, 255)},
    {name = "Purple", color = Color3.fromRGB(160, 100, 255)},
    {name = "Pink",   color = Color3.fromRGB(255, 100, 200)},
    {name = "Green",  color = Color3.fromRGB(100, 220, 140)},
    {name = "Red",    color = Color3.fromRGB(235, 80, 80)},
}

table.insert(AccentCallbacks, function(color)
    for _, data in pairs(buttons) do
        if data.active then
            data.icon.ImageColor3 = color
            if data.label then data.label.TextColor3 = color end
        end
    end
end)

do
local paletteFrame = Instance.new("Frame")
paletteFrame.Name = "CommandPalette"
paletteFrame.AnchorPoint = Vector2.new(0.5, 0.5)
paletteFrame.Position = UDim2.fromScale(0.5, 0.4)
paletteFrame.Size = UDim2.fromOffset(420, 340)
paletteFrame.BackgroundColor3 = Theme.Panel
paletteFrame.BorderSizePixel = 0
paletteFrame.Visible = false
paletteFrame.ZIndex = 80
paletteFrame.Parent = ScreenGui
Instance.new("UICorner", paletteFrame).CornerRadius = UDim.new(0, 20)
local palStroke = Instance.new("UIStroke", paletteFrame)
palStroke.Color = Theme.BorderLight

local palInput = Instance.new("TextBox")
palInput.Size = UDim2.new(1, -24, 0, 38)
palInput.Position = UDim2.fromOffset(12, 12)
palInput.BackgroundColor3 = Theme.PanelLight
palInput.BorderSizePixel = 0
palInput.Text = ""
palInput.PlaceholderText = "Jump to a tab..."
palInput.PlaceholderColor3 = Theme.TextVeryDim
palInput.Font = Fonts.Medium
palInput.TextSize = 13
palInput.TextColor3 = Theme.Text
palInput.TextXAlignment = Enum.TextXAlignment.Left
palInput.ClearTextOnFocus = false
palInput.ZIndex = 81
palInput.Parent = paletteFrame
Instance.new("UICorner", palInput).CornerRadius = UDim.new(0, 12)
local palInputPad = Instance.new("UIPadding", palInput)
palInputPad.PaddingLeft = UDim.new(0, 12)

local palList = Instance.new("ScrollingFrame")
palList.Size = UDim2.new(1, -24, 1, -66)
palList.Position = UDim2.fromOffset(12, 58)
palList.BackgroundTransparency = 1
palList.BorderSizePixel = 0
palList.ScrollBarThickness = 2
palList.CanvasSize = UDim2.new(0, 0, 0, 0)
palList.AutomaticCanvasSize = Enum.AutomaticSize.Y
palList.ZIndex = 81
palList.Parent = paletteFrame
local palLayout = Instance.new("UIListLayout", palList)
palLayout.Padding = UDim.new(0, 4)
palLayout.SortOrder = Enum.SortOrder.LayoutOrder

local palNames = {}
local palItems = {}
local rebuildPalette
local function togglePalette(on)
    paletteFrame.Visible = on
    if on then
        rebuildPalette()
        palInput.Text = ""
        palInput:CaptureFocus()
    else
        palInput:ReleaseFocus()
    end
end

rebuildPalette = function()
    for _, old in pairs(palItems) do old:Destroy() end
    palItems = {}
    palNames = {}
    for name in pairs(buttons) do table.insert(palNames, name) end
    table.sort(palNames, function(a, b)
        return buttons[a].button.LayoutOrder < buttons[b].button.LayoutOrder
    end)
    for i, name in ipairs(palNames) do
    local item = Instance.new("TextButton")
    item.Size = UDim2.new(1, -4, 0, 34)
    item.LayoutOrder = i
    item.BackgroundColor3 = Theme.PanelLight
    item.BorderSizePixel = 0
    item.Text = name
    item.Font = Fonts.Medium
    item.TextSize = 13
    item.TextColor3 = Theme.Text
    item.TextXAlignment = Enum.TextXAlignment.Left
    item.AutoButtonColor = false
    item.ZIndex = 82
    item.Parent = palList
    Instance.new("UICorner", item).CornerRadius = UDim.new(0, 12)
    local itemPad = Instance.new("UIPadding", item)
    itemPad.PaddingLeft = UDim.new(0, 12)
    item.MouseEnter:Connect(function()
        TweenService:Create(item, Quick, {BackgroundColor3 = Theme.PanelLighter}):Play()
    end)
    item.MouseLeave:Connect(function()
        TweenService:Create(item, Quick, {BackgroundColor3 = Theme.PanelLight}):Play()
    end)
    item.MouseButton1Click:Connect(function()
        togglePalette(false)
        selectors[name]()
    end)
    palItems[name] = item
    end
end

local function palFilter()
    local q = palInput.Text:lower()
    for name, item in pairs(palItems) do
        item.Visible = q == "" or name:lower():find(q, 1, true) ~= nil
    end
end
palInput:GetPropertyChangedSignal("Text"):Connect(palFilter)

palInput.FocusLost:Connect(function(enterPressed)
    if not enterPressed then return end
    local q = palInput.Text:lower()
    for _, name in ipairs(palNames) do
        if palItems[name].Visible and name:lower():find(q, 1, true) then
            togglePalette(false)
            selectors[name]()
            return
        end
    end
end)

bindInput(UserInputService.InputBegan, function(input)
    if input.KeyCode == Enum.KeyCode.K and UserInputService:IsKeyDown(Enum.KeyCode.LeftControl) then
        togglePalette(not paletteFrame.Visible)
    elseif input.KeyCode == Enum.KeyCode.Escape and paletteFrame.Visible then
        togglePalette(false)
    end
end)

end

do
    -- Fixed geometry keeps the pill from reflowing when its text changes
    local topInset = GuiService:GetGuiInset()
    local ISLAND_W, ISLAND_H = 470, 54
    local ICON = 40
    local ICON_Y = math.floor((ISLAND_H - ICON) / 2)
    local ISLAND_TOP = topInset.Y + 8

    local island = Instance.new("Frame")
    island.Name = "Island"
    island.AnchorPoint = Vector2.new(0.5, 0)
    island.Position = UDim2.new(0.5, 0, 0, ISLAND_TOP)
    island.Size = UDim2.fromOffset(ISLAND_W, ISLAND_H)
    island.BackgroundColor3 = Theme.Background
    island.BorderSizePixel = 0
    island.ZIndex = 100
    island.Parent = ScreenGui
    Instance.new("UICorner", island).CornerRadius = UDim.new(1, 0)
    local islandGrad = Instance.new("UIGradient", island)
    islandGrad.Rotation = 90
    islandGrad.Color = ColorSequence.new(Theme.PanelLighter, Theme.Background)
    local islandStroke = Instance.new("UIStroke", island)
    islandStroke.Color = Theme.Accent
    islandStroke.Transparency = 0.35
    islandStroke.Thickness = 1.2
    trackAccent(islandStroke, "Color")

    -- Body hit area sits underneath everything, so the icon buttons always win their own clicks
    local hit = Instance.new("TextButton")
    hit.Size = UDim2.fromScale(1, 1)
    hit.BackgroundTransparency = 1
    hit.Text = ""
    hit.AutoButtonColor = false
    hit.ZIndex = 100
    hit.Parent = island

    local badge = Instance.new("Frame")
    badge.Size = UDim2.fromOffset(42, 42)
    badge.Position = UDim2.fromOffset(6, 6)
    badge.BackgroundColor3 = Theme.Accent
    badge.BorderSizePixel = 0
    badge.ZIndex = 101
    badge.Parent = island
    Instance.new("UICorner", badge).CornerRadius = UDim.new(1, 0)
    trackAccent(badge, "BackgroundColor3")
    local badgeLbl = Instance.new("TextLabel")
    badgeLbl.Size = UDim2.fromScale(1, 1)
    badgeLbl.BackgroundTransparency = 1
    badgeLbl.Text = "M"
    badgeLbl.Font = Fonts.Bold
    badgeLbl.TextSize = 20
    badgeLbl.TextColor3 = Color3.fromRGB(0, 0, 0)
    badgeLbl.ZIndex = 102
    badgeLbl.Parent = badge

    local caption = Instance.new("TextLabel")
    caption.Position = UDim2.fromOffset(60, 9)
    caption.Size = UDim2.fromOffset(150, 12)
    caption.BackgroundTransparency = 1
    caption.Text = "MANE CLIENT"
    caption.Font = Fonts.Bold
    caption.TextSize = 9
    caption.TextColor3 = Theme.TextVeryDim
    caption.TextXAlignment = Enum.TextXAlignment.Left
    caption.ZIndex = 101
    caption.Parent = island

    local pageLbl = Instance.new("TextLabel")
    pageLbl.Position = UDim2.fromOffset(60, 22)
    pageLbl.Size = UDim2.fromOffset(150, 22)
    pageLbl.BackgroundTransparency = 1
    pageLbl.Text = "Home"
    pageLbl.Font = Fonts.Bold
    pageLbl.TextSize = 16
    pageLbl.TextColor3 = Theme.Text
    pageLbl.TextXAlignment = Enum.TextXAlignment.Left
    pageLbl.TextTruncate = Enum.TextTruncate.AtEnd
    pageLbl.ZIndex = 101
    pageLbl.Parent = island

    local chip = Instance.new("Frame")
    chip.Position = UDim2.fromOffset(222, 15)
    chip.Size = UDim2.fromOffset(126, 24)
    chip.BackgroundColor3 = Theme.PanelLight
    chip.BorderSizePixel = 0
    chip.ZIndex = 101
    chip.Parent = island
    Instance.new("UICorner", chip).CornerRadius = UDim.new(1, 0)
    local statsLbl = Instance.new("TextLabel")
    statsLbl.Size = UDim2.fromScale(1, 1)
    statsLbl.BackgroundTransparency = 1
    statsLbl.Text = ""
    statsLbl.Font = Fonts.Medium
    statsLbl.TextSize = 12
    statsLbl.TextColor3 = Theme.TextDim
    statsLbl.TextTruncate = Enum.TextTruncate.AtEnd
    statsLbl.ZIndex = 102
    statsLbl.Parent = chip

    local function makeIconButton(xOffset, iconAsset, fallbackText, onClick)
        local b = Instance.new("TextButton")
        b.Size = UDim2.fromOffset(ICON, ICON)
        b.Position = UDim2.fromOffset(xOffset, ICON_Y)
        b.BackgroundColor3 = Theme.PanelLight
        b.BorderSizePixel = 0
        b.Text = ""
        b.AutoButtonColor = false
        b.ZIndex = 102
        b.Parent = island
        Instance.new("UICorner", b).CornerRadius = UDim.new(1, 0)
        if iconAsset ~= "" then
            local ic = Instance.new("ImageLabel")
            ic.Size = UDim2.fromOffset(20, 20)
            ic.Position = UDim2.new(0.5, -10, 0.5, -10)
            ic.BackgroundTransparency = 1
            ic.Image = iconAsset
            ic.ImageColor3 = Theme.Text
            ic.ZIndex = 103
            ic.Parent = b
        else
            local fb = Instance.new("TextLabel")
            fb.Size = UDim2.fromScale(1, 1)
            fb.BackgroundTransparency = 1
            fb.Text = fallbackText
            fb.Font = Fonts.Bold
            fb.TextSize = 18
            fb.TextColor3 = Theme.Text
            fb.ZIndex = 103
            fb.Parent = b
        end
        b.MouseEnter:Connect(function()
            TweenService:Create(b, Quick, {BackgroundColor3 = Theme.PanelLighter}):Play()
        end)
        b.MouseLeave:Connect(function()
            TweenService:Create(b, Quick, {BackgroundColor3 = Theme.PanelLight}):Play()
        end)
        b.MouseButton1Click:Connect(onClick)
        return b
    end

    makeIconButton(ISLAND_W - 100, Icons.Sliders, "≡", function()
        if Island.toggleQuick then Island.toggleQuick() end
    end)
    makeIconButton(ISLAND_W - 50, Icons.Eye, "◉", function()
        if not uiOpen then return end
        if Island.closeQuick then Island.closeQuick() end
        animateClose(function() FloatBtn.Visible = true end)
    end)

    hit.MouseButton1Click:Connect(function()
        if uiOpen then return end
        FloatBtn.Visible = false
        animateOpen()
    end)

    Island.bottom = ISLAND_TOP + ISLAND_H
    Island.setPage = function(name)
        if pageLbl.Text ~= name then pageLbl.Text = name end
    end
    Island.setStatText = function(text)
        if statsLbl.Text ~= text then statsLbl.Text = text end
    end
    Island.setStatsVisible = function(on)
        chip.Visible = on
    end
    Island.setStatsVisible(Config.toggles["hud_island_stats"] ~= false)

    -- the bar can be removed while the menu is closed; it always shows while the menu is open so the menu can still be closed
    K.islandHidden = false
    K.islandApply = function()
        island.Visible = (not K.islandHidden) or uiOpen
        if not island.Visible and Island.closeQuick then Island.closeQuick() end
    end
end

do
    local QUICK_W = 320
    local quick = Instance.new("Frame")
    quick.Name = "QuickSettings"
    quick.AnchorPoint = Vector2.new(0.5, 0)
    quick.Position = UDim2.new(0.5, 0, 0, Island.bottom + 10)
    quick.Size = UDim2.fromOffset(QUICK_W, 0)
    quick.AutomaticSize = Enum.AutomaticSize.Y
    quick.BackgroundColor3 = Theme.Background
    quick.BorderSizePixel = 0
    quick.Visible = false
    quick.ZIndex = 70
    quick.Parent = ScreenGui
    Instance.new("UICorner", quick).CornerRadius = UDim.new(0, 22)
    local quickStroke = Instance.new("UIStroke", quick)
    quickStroke.Color = Theme.Border
    local quickGrad = Instance.new("UIGradient", quick)
    quickGrad.Rotation = 90
    quickGrad.Color = ColorSequence.new(Theme.PanelLight, Theme.Background)
    local quickPad = Instance.new("UIPadding", quick)
    quickPad.PaddingTop = UDim.new(0, 16)
    quickPad.PaddingBottom = UDim.new(0, 16)
    quickPad.PaddingLeft = UDim.new(0, 16)
    quickPad.PaddingRight = UDim.new(0, 16)
    local quickLayout = Instance.new("UIListLayout", quick)
    quickLayout.Padding = UDim.new(0, 12)
    quickLayout.SortOrder = Enum.SortOrder.LayoutOrder

    local function label(text, order, font, size, color, height)
        local l = Instance.new("TextLabel")
        l.Size = UDim2.new(1, 0, 0, height)
        l.LayoutOrder = order
        l.BackgroundTransparency = 1
        l.Text = text
        l.Font = font
        l.TextSize = size
        l.TextColor3 = color
        l.TextXAlignment = Enum.TextXAlignment.Left
        l.Parent = quick
        return l
    end

    label("Quick settings", 1, Fonts.Bold, 15, Theme.Text, 20)
    label("INTERFACE SIZE", 2, Fonts.Bold, 10, Theme.TextDim, 12)

    -- Segmented size control
    local sizeTrack = Instance.new("Frame")
    sizeTrack.Size = UDim2.new(1, 0, 0, 38)
    sizeTrack.LayoutOrder = 3
    sizeTrack.BackgroundColor3 = Theme.PanelLight
    sizeTrack.BorderSizePixel = 0
    sizeTrack.Parent = quick
    Instance.new("UICorner", sizeTrack).CornerRadius = UDim.new(0, 12)
    local sizePad = Instance.new("UIPadding", sizeTrack)
    sizePad.PaddingTop = UDim.new(0, 4)
    sizePad.PaddingBottom = UDim.new(0, 4)
    sizePad.PaddingLeft = UDim.new(0, 4)
    sizePad.PaddingRight = UDim.new(0, 4)
    local sizeLayout = Instance.new("UIListLayout", sizeTrack)
    sizeLayout.FillDirection = Enum.FillDirection.Horizontal
    sizeLayout.Padding = UDim.new(0, 4)
    sizeLayout.SortOrder = Enum.SortOrder.LayoutOrder

    local SIZE_OPTIONS = {"Small", "Normal", "Large"}
    local sizeButtons = {}
    local function refreshSize(selected)
        for name, b in pairs(sizeButtons) do
            local on = name == selected
            TweenService:Create(b, Smooth, {
                BackgroundColor3 = on and Theme.Accent or Theme.PanelLighter,
                BackgroundTransparency = on and 0 or 1,
            }):Play()
            b.TextColor3 = on and Color3.fromRGB(0, 0, 0) or Theme.TextDim
        end
    end
    for i, opt in ipairs(SIZE_OPTIONS) do
        local b = Instance.new("TextButton")
        b.Size = UDim2.new(1 / 3, -3, 1, 0)
        b.LayoutOrder = i
        b.BackgroundColor3 = Theme.PanelLighter
        b.BackgroundTransparency = 1
        b.BorderSizePixel = 0
        b.Text = opt
        b.Font = Fonts.Bold
        b.TextSize = 13
        b.TextColor3 = Theme.TextDim
        b.AutoButtonColor = false
        b.Parent = sizeTrack
        Instance.new("UICorner", b).CornerRadius = UDim.new(0, 9)
        b.MouseButton1Click:Connect(function()
            Hud.setSize(opt)
            Config.dropdowns.ui_size = opt
            saveAutosave()
            refreshSize(opt)
        end)
        sizeButtons[opt] = b
    end
    local startSize = (Config.dropdowns and Config.dropdowns.ui_size) or "Normal"
    Hud.setSize(startSize)
    refreshSize(startSize)

    -- Pill button to the full settings page
    local openBtn = Instance.new("TextButton")
    openBtn.Size = UDim2.new(1, 0, 0, 42)
    openBtn.LayoutOrder = 5
    openBtn.BorderSizePixel = 0
    openBtn.Text = "Open settings"
    openBtn.Font = Fonts.Bold
    openBtn.TextSize = 14
    openBtn.TextColor3 = Color3.fromRGB(0, 0, 0)
    openBtn.AutoButtonColor = false
    openBtn.Parent = quick
    Instance.new("UICorner", openBtn).CornerRadius = UDim.new(0, 14)
    trackAccent(openBtn, "BackgroundColor3")
    openBtn.MouseButton1Click:Connect(function()
        Island.closeQuick()
        if buttons["Settings"] then selectors["Settings"]() end
    end)

    Island.toggleQuick = function()
        quick.Visible = not quick.Visible
    end
    Island.closeQuick = function()
        quick.Visible = false
    end
end

searchInput:GetPropertyChangedSignal("Text"):Connect(function()
    local q = searchInput.Text:lower()
    for bname, data in pairs(buttons) do
        data.button.Visible = q == "" or bname:lower():find(q, 1, true) ~= nil
    end
end)
searchInput.FocusLost:Connect(function(enterPressed)
    if not enterPressed then
        local q = searchInput.Text:lower()
        if q == "" then
            for _, data in pairs(buttons) do
                data.button.Visible = true
            end
        end
        return
    end
    local q = searchInput.Text:lower()
    for bname, _ in pairs(buttons) do
        if bname:lower():find(q, 1, true) and buttons[bname].button.Visible then
            selectors[bname]()
            searchInput.Text = ""
            for _, data in pairs(buttons) do data.button.Visible = true end
            break
        end
    end
end)

local dragging, dragStart, startPos
local dragHandle = Main
dragHandle.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true; dragStart = input.Position; startPos = GlowWrap.Position
    end
end)
dragHandle.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = false
    end
end)
bindInput(UserInputService.InputChanged, function(input)
    if dragging and not ActiveSlider and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - dragStart
        local sc = currentUiScale()
        GlowWrap.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X / sc, startPos.Y.Scale, startPos.Y.Offset + delta.Y / sc)
    end
end)

local floatBtnPx = isMobile and 64 or 52
FloatBtn = Instance.new("TextButton")
FloatBtn.Size = UDim2.fromOffset(floatBtnPx, floatBtnPx)
FloatBtn.BackgroundColor3 = Theme.Background
FloatBtn.Text = "M"
FloatBtn.Font = Fonts.Bold
FloatBtn.TextSize = 22
FloatBtn.TextColor3 = Theme.Text
FloatBtn.AutoButtonColor = false
FloatBtn.Visible = false
FloatBtn.Parent = ScreenGui
Instance.new("UICorner", FloatBtn).CornerRadius = UDim.new(1, 0)
local fs = Instance.new("UIStroke", FloatBtn); fs.Color = Theme.Accent; fs.Thickness = 1.5
trackAccent(fs, "Color")

local DRAG_THRESHOLD = 6
local fDrag, fStartInput, fStartPos, fMoved = false, nil, nil, false

local function clampFloat(x, y)
    local cam = workspace.CurrentCamera
    local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
    local sc = currentUiScale()
    local maxX = math.max(0, vp.X / sc - floatBtnPx)
    local maxY = math.max(0, vp.Y / sc - floatBtnPx)
    return math.clamp(x, 0, maxX), math.clamp(y, 0, maxY)
end

local function setFloatPos(x, y)
    x, y = clampFloat(x, y)
    FloatBtn.Position = UDim2.fromOffset(x, y)
    Config.floatPos = {x = x, y = y}
end

local savedFloat = Config.floatPos
if savedFloat and savedFloat.x and savedFloat.y then
    setFloatPos(savedFloat.x, savedFloat.y)
else
    setFloatPos(20, 200)
end

workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(function()
    setFloatPos(FloatBtn.Position.X.Offset, FloatBtn.Position.Y.Offset)
end)

FloatBtn.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        fDrag = true
        fMoved = false
        fStartInput = input.Position
        fStartPos = Vector2.new(FloatBtn.Position.X.Offset, FloatBtn.Position.Y.Offset)
    end
end)

bindInput(UserInputService.InputChanged, function(input)
    if not fDrag then return end
    if input.UserInputType ~= Enum.UserInputType.MouseMovement and input.UserInputType ~= Enum.UserInputType.Touch then return end
    local delta = (input.Position - fStartInput) / currentUiScale()
    if not fMoved and Vector2.new(delta.X, delta.Y).Magnitude > DRAG_THRESHOLD then
        fMoved = true
    end
    if fMoved then
        setFloatPos(fStartPos.X + delta.X, fStartPos.Y + delta.Y)
    end
end)

bindInput(UserInputService.InputEnded, function(input)
    if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then return end
    if not fDrag then return end
    fDrag = false
    if not fMoved then
        FloatBtn.Visible = false
        animateOpen()
    end
end)

CloseBtn.Visible = false
CloseBtn.MouseButton1Click:Connect(function()
    animateClose(function()
        FloatBtn.Visible = true
    end)
end)

bindInput(UserInputService.InputBegan, function(input, gpe)
    if gpe then return end
    if input.UserInputType == Enum.UserInputType.Keyboard then
        local pressedName = KeyShortNames[input.KeyCode] or input.KeyCode.Name:upper()
        local panicKey = Config.keybinds and Config.keybinds.panickey
        if panicKey and panicKey ~= "NONE" and pressedName == panicKey then
            Hud.togglePanic()
            return
        end
        local targetKey = Config.menukey or "RSHIFT"
        if pressedName == targetKey then
            if uiOpen then
                animateClose(function()
                    FloatBtn.Visible = true
                end)
            else
                FloatBtn.Visible = false
                animateOpen()
            end
        end
    end
end)

task.spawn(function()
    while Main and Main.Parent do
        local ok, fps = pcall(function()
            return math.floor(1 / RunService.RenderStepped:Wait())
        end)
        local pingMs = 0
        pcall(function() pingMs = math.floor(Players.LocalPlayer:GetNetworkPing() * 1000) end)
        local plrCount = #Players:GetPlayers()
        if sbFPS then sbFPS.Text = "FPS: " .. (ok and fps or "--") end
        if sbPing then sbPing.Text = "Ping: " .. pingMs .. "ms" end
        if sbPlayers then sbPlayers.Text = "Players: " .. plrCount end
        if hudWatermark.Visible then
            hudWatermark.Text = "Mane Client  ·  " .. DETECTED_GAME .. "  ·  " .. (sbFPS and sbFPS.Text or "") .. "  ·  " .. (sbPing and sbPing.Text or "")
        end
        refreshKeybindList()
        if PerfGraph.push then PerfGraph.push(ok and fps or 0) end
        if Island.setPage then Island.setPage(PageTitle.Text) end
        if Island.setStatText then
            Island.setStatText(sbFPS.Text:gsub("FPS: ", "") .. " fps  " .. sbPing.Text:gsub("Ping: ", ""))
        end
        task.wait(1)
    end
end)

local api = {}

local function fire(callback, ...)
    if not callback then return end
    task.spawn(function(...)
        local ok, err = pcall(callback, ...)
        if not ok then warn("[maneclient] ui callback: " .. tostring(err)) end
    end, ...)
end

local tabOfBody = {}
local activeTab = nil
local tabOrder = 0

local function resolve(parent)
    if type(parent) == "table" and parent.page then
        return parent.current or api.newSection(parent, parent.name)
    end
    return parent
end

local function register(kind, parent, title, value, callback)
    local hook = api.Hook
    if not hook then return callback, nil end
    local tab = tabOfBody[parent]
    local entry, wrapped = hook(kind, tab and tab.name or "Tab", title, value, callback)
    return wrapped or callback, entry
end

local function makeDescLabel(parent, text, order)
    local desc = Instance.new("TextLabel")
    desc.Size = UDim2.new(1, 0, 0, 13)
    desc.AutomaticSize = Enum.AutomaticSize.Y
    desc.BackgroundTransparency = 1
    desc.Text = text
    desc.Font = Fonts.Regular
    desc.TextSize = 10
    desc.TextColor3 = Theme.TextDim
    desc.TextXAlignment = Enum.TextXAlignment.Left
    desc.TextYAlignment = Enum.TextYAlignment.Top
    desc.TextWrapped = true
    desc.LayoutOrder = order
    desc.Parent = parent
    return desc
end

local function makeStack(parent, padding)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 0)
    row.AutomaticSize = Enum.AutomaticSize.Y
    row.BackgroundTransparency = 1
    row.LayoutOrder = nextOrder(parent)
    row.Parent = parent
    local layout = Instance.new("UIListLayout", row)
    layout.Padding = UDim.new(0, padding or 3)
    layout.SortOrder = Enum.SortOrder.LayoutOrder
    return row
end

local function createToggle(parent, id, labelText, subText, default, callback)
    parent = resolve(parent)
    local entry
    callback, entry = register("Toggle", parent, labelText, default, callback)

    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, subText and 38 or 24)
    row.AutomaticSize = Enum.AutomaticSize.Y
    row.BackgroundTransparency = 1
    row.LayoutOrder = nextOrder(parent)
    row.Parent = parent

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -60, 0, 16)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.Font = Fonts.Medium
    lbl.TextSize = 13
    lbl.TextColor3 = Theme.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    if subText then
        local sub = Instance.new("TextLabel")
        sub.Size = UDim2.new(1, -60, 0, 13)
        sub.AutomaticSize = Enum.AutomaticSize.Y
        sub.Position = UDim2.fromOffset(0, 18)
        sub.BackgroundTransparency = 1
        sub.Text = subText
        sub.Font = Fonts.Regular
        sub.TextSize = 10
        sub.TextColor3 = Theme.TextDim
        sub.TextXAlignment = Enum.TextXAlignment.Left
        sub.TextYAlignment = Enum.TextYAlignment.Top
        sub.TextWrapped = true
        sub.Parent = row
    end

    local saved = id and Config.toggles[id]
    local state = (saved ~= nil) and saved or (default == true)

    local toggle = Instance.new("TextButton")
    toggle.Size = UDim2.fromOffset(38, 20)
    toggle.Position = UDim2.new(1, -42, 0, subText and 9 or 2)
    toggle.BackgroundColor3 = state and Theme.Accent or Theme.ToggleOff
    toggle.Text = ""
    toggle.AutoButtonColor = false
    toggle.Parent = row
    Instance.new("UICorner", toggle).CornerRadius = UDim.new(1, 0)

    local glow = Instance.new("UIStroke", toggle)
    glow.Color = Theme.Accent
    glow.Thickness = state and 2 or 0
    glow.Transparency = 0.6
    trackAccent(glow, "Color")
    table.insert(AccentCallbacks, function(color)
        if state then toggle.BackgroundColor3 = color end
    end)

    local knob = Instance.new("Frame")
    knob.Size = UDim2.fromOffset(14, 14)
    knob.Position = state and UDim2.new(1, -17, 0.5, -7) or UDim2.fromOffset(3, 3)
    knob.BackgroundColor3 = state and Color3.fromRGB(0, 0, 0) or Color3.fromRGB(255, 255, 255)
    knob.BorderSizePixel = 0
    knob.Parent = toggle
    Instance.new("UICorner", knob).CornerRadius = UDim.new(1, 0)

    local handle = {Value = state}

    local function render()
        TweenService:Create(toggle, Smooth, {
            BackgroundColor3 = state and Theme.Accent or Theme.ToggleOff
        }):Play()
        TweenService:Create(knob, Spring, {
            Position = state and UDim2.new(1, -17, 0.5, -7) or UDim2.fromOffset(3, 3),
            BackgroundColor3 = state and Color3.fromRGB(0, 0, 0) or Color3.fromRGB(255, 255, 255)
        }):Play()
        TweenService:Create(glow, Smooth, {Thickness = state and 2 or 0}):Play()
    end

    function handle:Set(value, isCallback)
        state = value and true or false
        handle.Value = state
        if id then
            Config.toggles[id] = state
            saveAutosave()
        end
        render()
        if isCallback ~= false then fire(callback, state) end
    end

    toggle.MouseButton1Click:Connect(function()
        handle:Set(not state)
    end)

    if entry then entry.el = handle end
    return handle
end


bindInput(UserInputService.InputChanged, function(input)
    if ActiveSlider and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        ActiveSlider.update(input)
    end
end)

bindInput(UserInputService.InputEnded, function(input)
    if ActiveSlider and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
        ActiveSlider = nil
        saveAutosave()
    end
end)

local function createSlider(parent, id, labelText, min, max, default, suffix, callback, step, subText)
    parent = resolve(parent)
    local entry
    callback, entry = register("Slider", parent, labelText, default, callback)

    suffix = suffix or ""
    step = step or 1
    local isFloat = step % 1 ~= 0
    local span = max - min
    if span <= 0 then span = 1 end

    local function format(v)
        if isFloat then return tonumber(string.format("%.2f", v)) end
        return math.floor(v + 0.5)
    end
    local function snap(v)
        return math.floor(v / step + 0.5) * step
    end

    local saved = id and Config.sliders[id]
    local current = saved or default or min
    local last = current

    local row = makeStack(parent, 2)

    local header = Instance.new("Frame")
    header.Size = UDim2.new(1, 0, 0, 16)
    header.BackgroundTransparency = 1
    header.LayoutOrder = 1
    header.Parent = row

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -70, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.Font = Fonts.Medium
    lbl.TextSize = 13
    lbl.TextColor3 = Theme.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = header

    local val = Instance.new("TextLabel")
    val.Size = UDim2.fromOffset(70, 16)
    val.Position = UDim2.new(1, -70, 0, 0)
    val.BackgroundTransparency = 1
    val.Text = tostring(current) .. suffix
    val.Font = Fonts.Bold
    val.TextSize = 12
    val.TextColor3 = Theme.Text
    val.TextXAlignment = Enum.TextXAlignment.Right
    val.Parent = header

    if subText then makeDescLabel(row, subText, 2) end

    local hitbox = Instance.new("TextButton")
    hitbox.Size = UDim2.new(1, 0, 0, 24)
    hitbox.BackgroundTransparency = 1
    hitbox.Text = ""
    hitbox.AutoButtonColor = false
    hitbox.LayoutOrder = 3
    hitbox.Parent = row

    local track = Instance.new("Frame")
    track.Size = UDim2.new(1, 0, 0, 4)
    track.Position = UDim2.new(0, 0, 0.5, -2)
    track.BackgroundColor3 = Theme.ToggleOff
    track.BorderSizePixel = 0
    track.Parent = hitbox
    Instance.new("UICorner", track).CornerRadius = UDim.new(1, 0)

    local fill = Instance.new("Frame")
    fill.Size = UDim2.fromScale((current - min) / span, 1)
    fill.BackgroundColor3 = Theme.Accent
    fill.BorderSizePixel = 0
    fill.Parent = track
    Instance.new("UICorner", fill).CornerRadius = UDim.new(1, 0)
    trackAccent(fill, "BackgroundColor3")

    local knob = Instance.new("Frame")
    knob.Size = UDim2.fromOffset(14, 14)
    knob.Position = UDim2.new((current - min) / span, -7, 0.5, -7)
    knob.BackgroundColor3 = Theme.Accent
    knob.BorderSizePixel = 0
    knob.ZIndex = 2
    knob.Parent = track
    Instance.new("UICorner", knob).CornerRadius = UDim.new(1, 0)
    trackAccent(knob, "BackgroundColor3")
    local knobGlow = Instance.new("UIStroke", knob)
    knobGlow.Color = Theme.Accent
    knobGlow.Thickness = 2
    knobGlow.Transparency = 0.6
    trackAccent(knobGlow, "Color")

    local handle = {Value = current}

    local function show(value)
        local rel = math.clamp((value - min) / span, 0, 1)
        val.Text = tostring(value) .. suffix
        fill.Size = UDim2.fromScale(rel, 1)
        knob.Position = UDim2.new(rel, -7, 0.5, -7)
        handle.Value = value
        if id then Config.sliders[id] = value end
    end

    local function update(input)
        local rel = math.clamp((input.Position.X - track.AbsolutePosition.X) / track.AbsoluteSize.X, 0, 1)
        local value = format(math.clamp(snap(min + span * rel), min, max))
        show(value)
        if value ~= last then
            last = value
            fire(callback, value)
        end
    end

    function handle:Set(value, isCallback)
        local number = tonumber(value)
        if not number then return end
        local clamped = format(math.clamp(number, min, max))
        show(clamped)
        last = clamped
        if isCallback ~= false then fire(callback, clamped) end
    end

    hitbox.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            ActiveSlider = {update = update}
            update(input)
        end
    end)

    if entry then entry.el = handle end
    return handle
end

local function createDropdown(parent, id, labelText, options, default, callback, subText)
    parent = resolve(parent)
    local entry
    callback, entry = register("Dropdown", parent, labelText, default, callback)

    local items = {}
    for _, option in ipairs(options or {}) do table.insert(items, tostring(option)) end

    local saved = id and Config.dropdowns[id]
    local current = saved or default

    local row = makeStack(parent, 3)

    local top = Instance.new("Frame")
    top.Size = UDim2.new(1, 0, 0, 30)
    top.BackgroundTransparency = 1
    top.LayoutOrder = 1
    top.Parent = row

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0.5, 0, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.Font = Fonts.Medium
    lbl.TextSize = 13
    lbl.TextColor3 = Theme.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = top

    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(0.5, -6, 0, 26)
    btn.Position = UDim2.new(0.5, 6, 0.5, -13)
    btn.BackgroundColor3 = Theme.PanelLight
    btn.Font = Fonts.Medium
    btn.TextSize = 12
    btn.TextColor3 = Theme.Text
    btn.TextXAlignment = Enum.TextXAlignment.Left
    btn.TextTruncate = Enum.TextTruncate.AtEnd
    btn.AutoButtonColor = false
    btn.Parent = top
    Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 10)
    local bs = Instance.new("UIStroke", btn); bs.Color = Theme.Border
    local btnPad = Instance.new("UIPadding", btn)
    btnPad.PaddingLeft = UDim.new(0, 8)
    btnPad.PaddingRight = UDim.new(0, 22)

    local arrow = Instance.new("TextLabel")
    arrow.Size = UDim2.fromOffset(20, 26)
    arrow.Position = UDim2.new(1, -2, 0, 0)
    arrow.AnchorPoint = Vector2.new(1, 0)
    arrow.BackgroundTransparency = 1
    arrow.Text = "▾"
    arrow.Font = Fonts.Bold
    arrow.TextSize = 12
    arrow.TextColor3 = Theme.TextDim
    arrow.Parent = btn

    if subText then makeDescLabel(row, subText, 2) end

    local handle = {Value = current}

    local function display()
        btn.Text = (current ~= nil and tostring(current) ~= "") and tostring(current) or "--"
    end
    display()

    local blocker
    local function closeList()
        if blocker then
            blocker:Destroy()
            blocker = nil
        end
    end

    local function openList()
        closeList()
        local scaleObj = ScreenGui:FindFirstChildOfClass("UIScale")
        local scale = scaleObj and scaleObj.Scale or 1
        local abs = btn.AbsolutePosition
        local size = btn.AbsoluteSize
        local shown = math.min(#items, 6)
        local listHeight = shown * 26 + 4
        local viewport = workspace.CurrentCamera.ViewportSize
        local below = abs.Y + size.Y + 4
        local y = below
        if below + listHeight * scale > viewport.Y then
            y = abs.Y - 4 - listHeight * scale
        end

        blocker = Instance.new("TextButton")
        blocker.Size = UDim2.fromScale(1, 1)
        blocker.BackgroundTransparency = 1
        blocker.Text = ""
        blocker.AutoButtonColor = false
        blocker.ZIndex = 200
        blocker.Parent = ScreenGui
        blocker.MouseButton1Click:Connect(closeList)

        local list = Instance.new("ScrollingFrame")
        list.Size = UDim2.fromOffset(size.X / scale, listHeight)
        list.Position = UDim2.fromOffset(abs.X / scale, y / scale)
        list.BackgroundColor3 = Theme.PanelLighter
        list.BorderSizePixel = 0
        list.ScrollBarThickness = 2
        list.ScrollBarImageColor3 = Theme.BorderLight
        list.CanvasSize = UDim2.new(0, 0, 0, #items * 26 + 4)
        list.ZIndex = 201
        list.Active = true
        list.Parent = blocker
        Instance.new("UICorner", list).CornerRadius = UDim.new(0, 10)
        local ls = Instance.new("UIStroke", list); ls.Color = Theme.BorderLight
        local lp = Instance.new("UIPadding", list)
        lp.PaddingTop = UDim.new(0, 2); lp.PaddingBottom = UDim.new(0, 2)
        Instance.new("UIListLayout", list)

        for _, opt in ipairs(items) do
            local o = Instance.new("TextButton")
            o.Size = UDim2.new(1, 0, 0, 26)
            o.BackgroundColor3 = Theme.Accent
            o.BackgroundTransparency = 1
            o.Text = opt
            o.Font = Fonts.Medium
            o.TextSize = 12
            o.TextColor3 = (opt == current) and Theme.Accent or Theme.Text
            o.TextXAlignment = Enum.TextXAlignment.Left
            o.TextTruncate = Enum.TextTruncate.AtEnd
            o.AutoButtonColor = false
            o.ZIndex = 202
            o.Parent = list
            local op = Instance.new("UIPadding", o)
            op.PaddingLeft = UDim.new(0, 8)
            o.MouseEnter:Connect(function()
                TweenService:Create(o, Quick, {BackgroundTransparency = 0.85}):Play()
            end)
            o.MouseLeave:Connect(function()
                TweenService:Create(o, Quick, {BackgroundTransparency = 1}):Play()
            end)
            o.MouseButton1Click:Connect(function()
                closeList()
                handle:Select(opt)
            end)
        end
    end

    function handle:Select(value)
        current = value
        handle.Value = value
        if id then
            Config.dropdowns[id] = value
            saveAutosave()
        end
        display()
        fire(callback, value)
    end

    function handle:Refresh(values)
        items = {}
        for _, option in ipairs(values or {}) do table.insert(items, tostring(option)) end
        closeList()
    end

    btn.MouseButton1Click:Connect(function()
        if blocker then closeList() else openList() end
    end)

    if entry then entry.el = handle end
    return handle
end

local function createTextInput(parent, placeholder, labelText, subText, value, callback)
    parent = resolve(parent)
    local entry
    if labelText then
        callback, entry = register("Input", parent, labelText, value, callback)
    end

    local row = makeStack(parent, 3)

    if labelText then
        local lbl = Instance.new("TextLabel")
        lbl.Size = UDim2.new(1, 0, 0, 16)
        lbl.BackgroundTransparency = 1
        lbl.Text = labelText
        lbl.Font = Fonts.Medium
        lbl.TextSize = 13
        lbl.TextColor3 = Theme.Text
        lbl.TextXAlignment = Enum.TextXAlignment.Left
        lbl.LayoutOrder = 1
        lbl.Parent = row
    end
    if subText then makeDescLabel(row, subText, 2) end

    local box = Instance.new("Frame")
    box.Size = UDim2.new(1, 0, 0, 36)
    box.BackgroundColor3 = Theme.PanelLight
    box.BorderSizePixel = 0
    box.LayoutOrder = 3
    box.Parent = row
    Instance.new("UICorner", box).CornerRadius = UDim.new(0, 12)
    local bs = Instance.new("UIStroke", box); bs.Color = Theme.Border

    local tb = Instance.new("TextBox")
    tb.Size = UDim2.new(1, -20, 1, 0)
    tb.Position = UDim2.fromOffset(12, 0)
    tb.BackgroundTransparency = 1
    tb.Text = value ~= nil and tostring(value) or ""
    tb.PlaceholderText = placeholder or ""
    tb.PlaceholderColor3 = Theme.TextVeryDim
    tb.Font = Fonts.Medium
    tb.TextSize = 13
    tb.TextColor3 = Theme.Text
    tb.TextXAlignment = Enum.TextXAlignment.Left
    tb.ClearTextOnFocus = false
    tb.Parent = box

    tb.Focused:Connect(function()
        TweenService:Create(bs, Quick, {Color = Theme.BorderLight}):Play()
    end)
    tb.FocusLost:Connect(function()
        TweenService:Create(bs, Quick, {Color = Theme.Border}):Play()
        fire(callback, tb.Text)
    end)

    local handle = {TextBox = tb}
    function handle:Set(text, isCallback)
        tb.Text = text ~= nil and tostring(text) or ""
        if isCallback ~= false then fire(callback, tb.Text) end
    end

    if entry then entry.el = handle end
    return handle
end

local function createButton(parent, text, callback, danger, small, subText, iconName)
    parent = resolve(parent)
    local holder = makeStack(parent, 4)

    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(1, 0, 0, small and 30 or 36)
    btn.BackgroundColor3 = danger and Theme.Danger or Theme.Accent
    btn.Text = text
    btn.Font = Fonts.Bold
    btn.TextSize = small and 12 or 13
    btn.TextColor3 = danger and Color3.fromRGB(255, 255, 255) or Color3.fromRGB(0, 0, 0)
    btn.AutoButtonColor = false
    btn.LayoutOrder = 1
    btn.Parent = holder
    Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 12)
    if not danger then trackAccent(btn, "BackgroundColor3") end

    local iconId = iconName and resolveIcon(iconName) or ""
    if iconId ~= "" then
        local img = Instance.new("ImageLabel")
        img.Size = UDim2.fromOffset(14, 14)
        img.Position = UDim2.new(0, 12, 0.5, -7)
        img.BackgroundTransparency = 1
        img.Image = iconId
        img.ImageColor3 = btn.TextColor3
        img.Parent = btn
    end

    btn.MouseEnter:Connect(function()
        TweenService:Create(btn, Quick, {BackgroundColor3 = danger and Color3.fromRGB(200, 60, 60) or Color3.fromRGB(215, 215, 220)}):Play()
    end)
    btn.MouseLeave:Connect(function()
        TweenService:Create(btn, Quick, {BackgroundColor3 = danger and Theme.Danger or Theme.Accent}):Play()
    end)
    btn.MouseButton1Click:Connect(function() fire(callback) end)

    local descLabel
    if subText then descLabel = makeDescLabel(holder, subText, 2) end

    local handle = {Button = btn}
    function handle:SetTitle(title)
        btn.Text = tostring(title)
    end
    function handle:SetDesc(desc)
        if desc == nil or desc == "" then
            if descLabel then descLabel.Visible = false end
            return
        end
        if not descLabel then descLabel = makeDescLabel(holder, tostring(desc), 2) end
        descLabel.Text = tostring(desc)
        descLabel.Visible = true
    end
    return handle
end

local function createParagraph(parent, titleText, subText)
    parent = resolve(parent)
    local box = Instance.new("Frame")
    box.Size = UDim2.new(1, 0, 0, 0)
    box.AutomaticSize = Enum.AutomaticSize.Y
    box.BackgroundColor3 = Theme.PanelLight
    box.BorderSizePixel = 0
    box.LayoutOrder = nextOrder(parent)
    box.Parent = parent
    Instance.new("UICorner", box).CornerRadius = UDim.new(0, 12)
    local bs = Instance.new("UIStroke", box); bs.Color = Theme.Border
    local pad = Instance.new("UIPadding", box)
    pad.PaddingTop = UDim.new(0, 10)
    pad.PaddingBottom = UDim.new(0, 10)
    pad.PaddingLeft = UDim.new(0, 12)
    pad.PaddingRight = UDim.new(0, 12)
    local layout = Instance.new("UIListLayout", box)
    layout.Padding = UDim.new(0, 4)
    layout.SortOrder = Enum.SortOrder.LayoutOrder

    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, 0, 0, 16)
    title.BackgroundTransparency = 1
    title.Text = titleText
    title.Font = Fonts.Bold
    title.TextSize = 13
    title.TextColor3 = Theme.Text
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.LayoutOrder = 1
    title.Parent = box

    if subText then
        local desc = makeDescLabel(box, subText, 2)
        desc.TextSize = 11
    end
    return box
end

local function inputPoint(input)
    if input.UserInputType == Enum.UserInputType.Touch then
        return Vector2.new(input.Position.X, input.Position.Y + GuiService:GetGuiInset().Y)
    end
    return UserInputService:GetMouseLocation()
end

local ActivePicker = nil

bindInput(UserInputService.InputChanged, function(input)
    if ActivePicker and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        ActivePicker.update(inputPoint(input))
    end
end)

bindInput(UserInputService.InputEnded, function(input)
    if ActivePicker and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
        local picker = ActivePicker
        ActivePicker = nil
        picker.commit()
    end
end)

local function createColorpicker(parent, labelText, subText, default, callback)
    parent = resolve(parent)
    local current = default or Color3.fromRGB(255, 255, 255)
    local hue, sat, val = current:ToHSV()

    local row = makeStack(parent, 3)

    local top = Instance.new("Frame")
    top.Size = UDim2.new(1, 0, 0, 26)
    top.BackgroundTransparency = 1
    top.LayoutOrder = 1
    top.Parent = row

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -60, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.Font = Fonts.Medium
    lbl.TextSize = 13
    lbl.TextColor3 = Theme.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = top

    local swatch = Instance.new("TextButton")
    swatch.Size = UDim2.fromOffset(44, 22)
    swatch.Position = UDim2.new(1, -44, 0.5, -11)
    swatch.BackgroundColor3 = current
    swatch.Text = ""
    swatch.AutoButtonColor = false
    swatch.Parent = top
    Instance.new("UICorner", swatch).CornerRadius = UDim.new(0, 6)
    local swStroke = Instance.new("UIStroke", swatch); swStroke.Color = Theme.BorderLight

    if subText then makeDescLabel(row, subText, 2) end

    local handle = {Value = current}
    local blocker

    local function closePopup()
        if blocker then
            blocker:Destroy()
            blocker = nil
        end
    end

    local function setColor(color)
        current = color
        handle.Value = color
        swatch.BackgroundColor3 = color
    end

    function handle:Set(color, isCallback)
        if typeof(color) ~= "Color3" then return end
        hue, sat, val = color:ToHSV()
        setColor(color)
        if isCallback ~= false then fire(callback, color) end
    end

    local function openPopup()
        closePopup()
        local scaleObj = ScreenGui:FindFirstChildOfClass("UIScale")
        local scale = scaleObj and scaleObj.Scale or 1
        local abs = swatch.AbsolutePosition
        local viewport = workspace.CurrentCamera.ViewportSize
        local panelW, panelH = 220, 196
        local x = math.clamp(abs.X + swatch.AbsoluteSize.X - panelW * scale, 8, math.max(8, viewport.X - panelW * scale - 8))
        local y = abs.Y + swatch.AbsoluteSize.Y + 6
        if y + panelH * scale > viewport.Y then y = abs.Y - 6 - panelH * scale end

        blocker = Instance.new("TextButton")
        blocker.Size = UDim2.fromScale(1, 1)
        blocker.BackgroundTransparency = 1
        blocker.Text = ""
        blocker.AutoButtonColor = false
        blocker.ZIndex = 200
        blocker.Parent = ScreenGui
        blocker.MouseButton1Click:Connect(closePopup)

        local panel = Instance.new("Frame")
        panel.Size = UDim2.fromOffset(panelW, panelH)
        panel.Position = UDim2.fromOffset(x / scale, y / scale)
        panel.BackgroundColor3 = Theme.Panel
        panel.BorderSizePixel = 0
        panel.Active = true
        panel.ZIndex = 201
        panel.Parent = blocker
        Instance.new("UICorner", panel).CornerRadius = UDim.new(0, 16)
        local ps = Instance.new("UIStroke", panel); ps.Color = Theme.BorderLight

        local svBox = Instance.new("TextButton")
        svBox.Size = UDim2.fromOffset(200, 120)
        svBox.Position = UDim2.fromOffset(10, 10)
        svBox.BackgroundColor3 = Color3.fromHSV(hue, 1, 1)
        svBox.Text = ""
        svBox.AutoButtonColor = false
        svBox.BorderSizePixel = 0
        svBox.ZIndex = 202
        svBox.Parent = panel
        Instance.new("UICorner", svBox).CornerRadius = UDim.new(0, 6)

        local whiteLayer = Instance.new("Frame")
        whiteLayer.Size = UDim2.fromScale(1, 1)
        whiteLayer.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
        whiteLayer.BorderSizePixel = 0
        whiteLayer.ZIndex = 203
        whiteLayer.Parent = svBox
        Instance.new("UICorner", whiteLayer).CornerRadius = UDim.new(0, 6)
        local whiteGrad = Instance.new("UIGradient", whiteLayer)
        whiteGrad.Transparency = NumberSequence.new({NumberSequenceKeypoint.new(0, 0), NumberSequenceKeypoint.new(1, 1)})

        local blackLayer = Instance.new("Frame")
        blackLayer.Size = UDim2.fromScale(1, 1)
        blackLayer.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
        blackLayer.BorderSizePixel = 0
        blackLayer.ZIndex = 204
        blackLayer.Parent = svBox
        Instance.new("UICorner", blackLayer).CornerRadius = UDim.new(0, 6)
        local blackGrad = Instance.new("UIGradient", blackLayer)
        blackGrad.Rotation = 90
        blackGrad.Transparency = NumberSequence.new({NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(1, 0)})

        local svKnob = Instance.new("Frame")
        svKnob.Size = UDim2.fromOffset(10, 10)
        svKnob.AnchorPoint = Vector2.new(0.5, 0.5)
        svKnob.BackgroundTransparency = 1
        svKnob.ZIndex = 205
        svKnob.Parent = svBox
        Instance.new("UICorner", svKnob).CornerRadius = UDim.new(1, 0)
        local svKnobStroke = Instance.new("UIStroke", svKnob)
        svKnobStroke.Color = Color3.fromRGB(255, 255, 255)
        svKnobStroke.Thickness = 2

        local hueBar = Instance.new("TextButton")
        hueBar.Size = UDim2.fromOffset(200, 12)
        hueBar.Position = UDim2.fromOffset(10, 138)
        hueBar.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
        hueBar.Text = ""
        hueBar.AutoButtonColor = false
        hueBar.BorderSizePixel = 0
        hueBar.ZIndex = 202
        hueBar.Parent = panel
        Instance.new("UICorner", hueBar).CornerRadius = UDim.new(1, 0)
        local hueGrad = Instance.new("UIGradient", hueBar)
        hueGrad.Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, Color3.fromHSV(0, 1, 1)),
            ColorSequenceKeypoint.new(0.167, Color3.fromHSV(0.167, 1, 1)),
            ColorSequenceKeypoint.new(0.333, Color3.fromHSV(0.333, 1, 1)),
            ColorSequenceKeypoint.new(0.5, Color3.fromHSV(0.5, 1, 1)),
            ColorSequenceKeypoint.new(0.667, Color3.fromHSV(0.667, 1, 1)),
            ColorSequenceKeypoint.new(0.833, Color3.fromHSV(0.833, 1, 1)),
            ColorSequenceKeypoint.new(1, Color3.fromHSV(1, 1, 1)),
        })

        local hueKnob = Instance.new("Frame")
        hueKnob.Size = UDim2.fromOffset(6, 16)
        hueKnob.AnchorPoint = Vector2.new(0.5, 0.5)
        hueKnob.Position = UDim2.new(hue, 0, 0.5, 0)
        hueKnob.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
        hueKnob.BorderSizePixel = 0
        hueKnob.ZIndex = 203
        hueKnob.Parent = hueBar
        Instance.new("UICorner", hueKnob).CornerRadius = UDim.new(0, 3)

        local hexWrap = Instance.new("Frame")
        hexWrap.Size = UDim2.fromOffset(200, 24)
        hexWrap.Position = UDim2.fromOffset(10, 162)
        hexWrap.BackgroundColor3 = Theme.PanelLighter
        hexWrap.BorderSizePixel = 0
        hexWrap.ZIndex = 202
        hexWrap.Parent = panel
        Instance.new("UICorner", hexWrap).CornerRadius = UDim.new(0, 6)
        local hexStroke = Instance.new("UIStroke", hexWrap); hexStroke.Color = Theme.Border

        local hexBox = Instance.new("TextBox")
        hexBox.Size = UDim2.new(1, -16, 1, 0)
        hexBox.Position = UDim2.fromOffset(8, 0)
        hexBox.BackgroundTransparency = 1
        hexBox.Font = Fonts.Regular
        hexBox.TextSize = 12
        hexBox.TextColor3 = Theme.Text
        hexBox.TextXAlignment = Enum.TextXAlignment.Left
        hexBox.PlaceholderText = "#RRGGBB"
        hexBox.PlaceholderColor3 = Theme.TextVeryDim
        hexBox.ClearTextOnFocus = false
        hexBox.ZIndex = 203
        hexBox.Parent = hexWrap

        local function refreshVisuals()
            local color = Color3.fromHSV(hue, sat, val)
            svBox.BackgroundColor3 = Color3.fromHSV(hue, 1, 1)
            svKnob.Position = UDim2.fromScale(sat, 1 - val)
            hueKnob.Position = UDim2.new(hue, 0, 0.5, 0)
            hexBox.Text = "#" .. color:ToHex()
            setColor(color)
        end
        refreshVisuals()

        svBox.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
                local function update(point)
                    sat = math.clamp((point.X - svBox.AbsolutePosition.X) / svBox.AbsoluteSize.X, 0, 1)
                    val = 1 - math.clamp((point.Y - svBox.AbsolutePosition.Y) / svBox.AbsoluteSize.Y, 0, 1)
                    refreshVisuals()
                end
                ActivePicker = {update = update, commit = function() fire(callback, current) end}
                update(inputPoint(input))
            end
        end)

        hueBar.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
                local function update(point)
                    hue = math.clamp((point.X - hueBar.AbsolutePosition.X) / hueBar.AbsoluteSize.X, 0, 1)
                    refreshVisuals()
                end
                ActivePicker = {update = update, commit = function() fire(callback, current) end}
                update(inputPoint(input))
            end
        end)

        hexBox.FocusLost:Connect(function()
            local raw = hexBox.Text:gsub("^#", ""):gsub("%s", "")
            if #raw == 6 then
                local r = tonumber(raw:sub(1, 2), 16)
                local g = tonumber(raw:sub(3, 4), 16)
                local b = tonumber(raw:sub(5, 6), 16)
                if r and g and b then
                    hue, sat, val = Color3.fromRGB(r, g, b):ToHSV()
                    refreshVisuals()
                    fire(callback, current)
                    return
                end
            end
            hexBox.Text = "#" .. current:ToHex()
        end)
    end

    swatch.MouseButton1Click:Connect(function()
        if blocker then closePopup() else openPopup() end
    end)

    return handle
end

local function showDialog(titleText, contentText, buttonList)
    local overlay = Instance.new("TextButton")
    overlay.Size = UDim2.fromScale(1, 1)
    overlay.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
    overlay.BackgroundTransparency = 0.5
    overlay.Text = ""
    overlay.AutoButtonColor = false
    overlay.ZIndex = 250
    overlay.Parent = ScreenGui

    local panel = Instance.new("Frame")
    panel.Size = UDim2.new(0, 340, 0, 0)
    panel.AutomaticSize = Enum.AutomaticSize.Y
    panel.AnchorPoint = Vector2.new(0.5, 0.5)
    panel.Position = UDim2.fromScale(0.5, 0.5)
    panel.BackgroundColor3 = Theme.Panel
    panel.BorderSizePixel = 0
    panel.Active = true
    panel.ZIndex = 251
    panel.Parent = overlay
    Instance.new("UICorner", panel).CornerRadius = UDim.new(0, 20)
    local ps = Instance.new("UIStroke", panel); ps.Color = Theme.Accent
    trackAccent(ps, "Color")
    local pad = Instance.new("UIPadding", panel)
    pad.PaddingTop = UDim.new(0, 18)
    pad.PaddingBottom = UDim.new(0, 18)
    pad.PaddingLeft = UDim.new(0, 18)
    pad.PaddingRight = UDim.new(0, 18)
    local layout = Instance.new("UIListLayout", panel)
    layout.Padding = UDim.new(0, 10)
    layout.SortOrder = Enum.SortOrder.LayoutOrder

    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, 0, 0, 20)
    title.BackgroundTransparency = 1
    title.Text = titleText or ""
    title.Font = Fonts.Bold
    title.TextSize = 15
    title.TextColor3 = Theme.Text
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.LayoutOrder = 1
    title.ZIndex = 252
    title.Parent = panel

    local body = Instance.new("TextLabel")
    body.Size = UDim2.new(1, 0, 0, 14)
    body.AutomaticSize = Enum.AutomaticSize.Y
    body.BackgroundTransparency = 1
    body.Text = contentText or ""
    body.Font = Fonts.Regular
    body.TextSize = 12
    body.TextColor3 = Theme.TextDim
    body.TextXAlignment = Enum.TextXAlignment.Left
    body.TextYAlignment = Enum.TextYAlignment.Top
    body.TextWrapped = true
    body.LayoutOrder = 2
    body.ZIndex = 252
    body.Parent = panel

    local function close()
        if overlay.Parent then overlay:Destroy() end
    end
    overlay.MouseButton1Click:Connect(close)

    local list = buttonList or {}
    if #list > 0 then
        local buttonRow = Instance.new("Frame")
        buttonRow.Size = UDim2.new(1, 0, 0, 32)
        buttonRow.BackgroundTransparency = 1
        buttonRow.LayoutOrder = 3
        buttonRow.ZIndex = 252
        buttonRow.Parent = panel
        local rowLayout = Instance.new("UIListLayout", buttonRow)
        rowLayout.FillDirection = Enum.FillDirection.Horizontal
        rowLayout.Padding = UDim.new(0, 8)
        rowLayout.SortOrder = Enum.SortOrder.LayoutOrder

        for index, spec in ipairs(list) do
            local b = Instance.new("TextButton")
            b.Size = UDim2.new(1 / #list, -8 * (#list - 1) / #list, 1, 0)
            b.BackgroundColor3 = Theme.Accent
            b.Text = spec.Title or "OK"
            b.Font = Fonts.Bold
            b.TextSize = 12
            b.TextColor3 = Color3.fromRGB(0, 0, 0)
            b.AutoButtonColor = false
            b.LayoutOrder = index
            b.ZIndex = 253
            b.Parent = buttonRow
            Instance.new("UICorner", b).CornerRadius = UDim.new(0, 12)
            trackAccent(b, "BackgroundColor3")
            b.MouseEnter:Connect(function()
                TweenService:Create(b, Quick, {BackgroundColor3 = Color3.fromRGB(215, 215, 220)}):Play()
            end)
            b.MouseLeave:Connect(function()
                TweenService:Create(b, Quick, {BackgroundColor3 = Theme.Accent}):Play()
            end)
            b.MouseButton1Click:Connect(function()
                close()
                fire(spec.Callback)
            end)
        end
    end
    return {Close = close}
end

function api.newSection(tab, title)
    tab.current = createSection(tab.page, title)
    tabOfBody[tab.current] = tab
    return tab.current
end

local function makeHolder(tab)
    local parent = resolve(tab)
    local holder = Instance.new("Frame")
    holder.Size = UDim2.new(1, 0, 0, 0)
    holder.AutomaticSize = Enum.AutomaticSize.Y
    holder.BackgroundTransparency = 1
    holder.LayoutOrder = nextOrder(parent)
    holder.Parent = parent
    local layout = Instance.new("UIListLayout", holder)
    layout.Padding = UDim.new(0, 8)
    layout.SortOrder = Enum.SortOrder.LayoutOrder
    return holder
end

local function activateInitial(name)
    local data = buttons[name]
    data.button.BackgroundTransparency = 0
    data.icon.ImageColor3 = Theme.Accent
    if data.label then data.label.TextColor3 = Theme.Accent end
    data.accent.Size = UDim2.new(0, 2, 0.55, 0)
    data.stroke.Transparency = 0
    data.active = true
    pageWrappers[name].Visible = true
    PageTitle.Text = name
    PageSubtitle.Text = pageSubtitles[name] or ""
end

local function createTab(name, iconName)
    local page = createPage(name, "")
    createSingleColumn(page)
    tabOrder = tabOrder + 1
    createNavButton(name, resolveIcon(iconName), tabOrder)
    if not activeTab then
        activeTab = name
        activateInitial(name)
    end
    local tab = {name = name, page = page, current = nil}
    tab.UIElements = setmetatable({}, {
        __index = function(_, key)
            if key == "ContainerFrame" then return makeHolder(tab) end
            return nil
        end,
    })
    return tab
end

function api.Unload()
    for _, conn in ipairs(engineConns) do
        pcall(function() conn:Disconnect() end)
    end
    engineConns = {}
    pcall(function() ScreenGui:Destroy() end)
end

api.createTab = createTab
api.createToggle = createToggle
api.createSlider = createSlider
api.createDropdown = createDropdown
api.createTextInput = createTextInput
api.createButton = createButton
api.createColorpicker = createColorpicker
api.createParagraph = createParagraph
api.showDialog = showDialog
api.Notify = Notify

return api
end)()

-- Autosave registry: tabs made from here on record every Toggle, Slider, Dropdown and Input under "tab/kind/title"
-- (a repeated title gets #2, #3), so the settings can be saved and put back on the next launch
K.ui = {}
K.uiCount = {}
K.floatReg = K.floatReg or {}
K.autosaveDirty = false
LuaUI.Hook = function(kind, tabName, title, value, callback)
    local entry = {kind = kind, cb = callback, value = value}
    local base = tabName .. "/" .. kind .. "/" .. title
    K.uiCount[base] = (K.uiCount[base] or 0) + 1
    K.ui[K.uiCount[base] > 1 and (base .. "#" .. K.uiCount[base]) or base] = entry
    local function wrapped(v)
        if type(v) ~= "table" then entry.value = v end
        K.autosaveDirty = true
        if entry.cb then return entry.cb(v) end
    end
    return entry, wrapped
end

local function notify(title, content)
    pcall(function()
        LuaUI.Notify(title, content, "info")
    end)
end
K.notifyFn = notify

if Config.NO_MACE == true then
    notify("ManeClient", "Maces are disabled on this place")
end

stopElytraChain = function()
    elytraTargetId = nil
    resetChainCycle()
    EL.feet = nil
    EL.trackTick = nil
    EL.vel = Vector3.new(0, 0, 0)
    if elytraGlow then
        elytraGlow:Destroy()
        elytraGlow = nil
    end
    if elyBtn then elyBtn.Text = "ELY MACE" end
end

local function startElytraChain(forced)
    if not isAlive() then return end
    local target = forced or getClosestTarget(EL.pickRange, EL.pickCone)
    if not target or not target.model then
        notify("Elytra Mace", "Look at a player first")
        return
    end
    local missing = {}
    if getBestMaceSlot(0) == nil then table.insert(missing, "mace (hotbar)") end
    if not getFireworkSlot() and not (K.boostInstead or K.boostWhenOut) then table.insert(missing, "fireworks (hotbar)") end
    local worn = Hands.inv.armor and Hands.inv.armor.chest
    if not (worn and worn.id == "elytra") and not findAnySlot(function(it) return it.id == "elytra" end) then
        table.insert(missing, "elytra")
    end
    if #missing > 0 then
        notify("Elytra Mace", "Missing: " .. table.concat(missing, ", "))
        return
    end
    stopElytraChain()
    elytraTargetId = target.id
    resetChainCycle()
    local glow = Instance.new("Highlight")
    glow.Name = "ManeElyGlow"
    glow.Adornee = target.model
    glow.FillColor = Color3.fromRGB(255, 60, 60)
    glow.FillTransparency = 0.45
    glow.OutlineColor = Color3.fromRGB(255, 255, 255)
    glow.OutlineTransparency = 0
    glow.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
    glow.Parent = target.model
    elytraGlow = glow
    if elyBtn then elyBtn.Text = "ELY: ON" end
end

local function toggleElytraChain()
    if elytraTargetId then
        stopElytraChain()
    else
        startElytraChain()
    end
end

local MainTab = LuaUI.createTab("Main", "star")

local CombatTab = LuaUI.createTab("Combat", "swords")
local FarmTab = LuaUI.createTab("Auto Farm", "target")

-- tab order sets the sidebar order: Config second to last, Misc last
local VisualTab = LuaUI.createTab("Visual", "eye")
local KeybindsTab = LuaUI.createTab("Keybinds", "keyboard")
local PotionTab = LuaUI.createTab("Potion", "flask")
local SettingsTab = LuaUI.createTab("Settings", "settings")
local ConfigTab = LuaUI.createTab("Config", "save")
local MusicTab = LuaUI.createTab("Music", "music")

local MiscTab = LuaUI.createTab("Misc", "info")

local lunge_enabled = false

-- Customize Controls | one edit mode for every floating button. Off: buttons are pinned and only tap. On: drag a button to
-- move it, the + corner scales it, the R handle rotates it. Leaving the mode writes the layout to disk and pins everything.
K.ctl = {on = false, items = {}}
K.CTL_BASE = 72
K.GuiService = game:GetService("GuiService")

function K.ctlIsPtr(i)
    return i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseButton1
end

function K.ctlTrack(i0, onMove, onEnd)
    local c1, c2
    c1 = UserInputService.InputChanged:Connect(function(inp)
        if inp.UserInputType == Enum.UserInputType.MouseMovement or inp == i0 then onMove(inp.Position) end
    end)
    c2 = UserInputService.InputEnded:Connect(function(inp)
        if inp == i0 or (i0.UserInputType == Enum.UserInputType.MouseButton1 and inp.UserInputType == Enum.UserInputType.MouseButton1) then
            c1:Disconnect()
            c2:Disconnect()
            if onEnd then onEnd() end
        end
    end)
end

function K.ctlCenter(btn)
    local p, sz = btn.AbsolutePosition, btn.AbsoluteSize
    return Vector2.new(p.X + sz.X / 2, p.Y + sz.Y / 2) + K.GuiService:GetGuiInset()
end

-- cfg: onTap, firePress (fire on press instead of release), onChange(item), scale, rot
function K.ctlWire(btn, gui, cfg)
    local item = {btn = btn, gui = gui, cfg = cfg, scale = 1, rot = 0, baseTS = btn.TextSize}
    local stroke = btn:FindFirstChildOfClass("UIStroke")

    local function mkHandle(name, text, pos)
        local h = Instance.new("TextButton")
        h.Name = name
        h.Size = UDim2.new(0, 26, 0, 26)
        h.AnchorPoint = Vector2.new(0.5, 0.5)
        h.Position = pos
        h.BackgroundColor3 = Color3.fromRGB(70, 130, 255)
        h.TextColor3 = Color3.new(1, 1, 1)
        h.Text = text
        h.Font = Enum.Font.GothamBold
        h.TextSize = 14
        h.BorderSizePixel = 0
        h.ZIndex = 10
        h.Visible = false
        h.Parent = btn
        local c = Instance.new("UICorner")
        c.CornerRadius = UDim.new(1, 0)
        c.Parent = h
        return h
    end
    item.rz = mkHandle("CtlResize", "+", UDim2.new(1, 0, 1, 0))
    item.rt = mkHandle("CtlRotate", "R", UDim2.new(0.5, 0, 0, -18))
    item.sh = mkHandle("CtlShape", "O", UDim2.new(0, 0, 1, 0))
    item.shape = 1

    local function changed()
        if cfg.onChange then pcall(cfg.onChange, item) end
        K.autosaveDirty = true
    end

    function item.setScale(sc, keepCenter)
        sc = math.max(0.4, math.min(3, sc))
        local old = btn.Size.X.Offset
        local new = math.floor(K.CTL_BASE * sc + 0.5)
        if keepCenter then
            local sh = (new - old) / 2
            local pos = btn.Position
            btn.Position = UDim2.new(pos.X.Scale, pos.X.Offset - sh, pos.Y.Scale, pos.Y.Offset - sh)
        end
        btn.Size = UDim2.new(0, new, 0, new)
        btn.TextSize = math.max(6, math.min(60, math.floor(item.baseTS * sc + 0.5)))
        item.scale = sc
    end

    function item.setRot(r)
        r = r % 360
        btn.Rotation = r
        item.rot = r
    end

    function item.setShape(idx)
        idx = ((idx - 1) % 3) + 1
        item.shape = idx
        local corner = btn:FindFirstChildOfClass("UICorner")
        if corner then
            if idx == 1 then corner.CornerRadius = UDim.new(0, 0)
            elseif idx == 2 then corner.CornerRadius = UDim.new(0, 14)
            else corner.CornerRadius = UDim.new(0.5, 0) end
        end
        item.sh.Text = (idx == 1 and "â¡") or (idx == 2 and "â¢") or "â"
    end

    function item.setEdit(on)
        item.rz.Visible = on
        item.rt.Visible = on
        item.sh.Visible = on
        if stroke then
            if on then
                item.oldStroke = {stroke.Color, stroke.Thickness}
                stroke.Color = Color3.fromRGB(70, 130, 255)
                stroke.Thickness = 2
            elseif item.oldStroke then
                stroke.Color, stroke.Thickness = item.oldStroke[1], item.oldStroke[2]
                item.oldStroke = nil
            end
        end
    end

    item.rz.InputBegan:Connect(function(i)
        if not K.ctl.on or not K.ctlIsPtr(i) then return end
        local half = K.CTL_BASE * 1.41421356 / 2
        K.ctlTrack(i, function(pos)
            item.setScale((pos - K.ctlCenter(btn)).Magnitude / half, true)
            changed()
        end)
    end)

    item.rt.InputBegan:Connect(function(i)
        if not K.ctl.on or not K.ctlIsPtr(i) then return end
        K.ctlTrack(i, function(pos)
            local d = pos - K.ctlCenter(btn)
            item.setRot(math.deg(math.atan2(d.Y, d.X)) + 90)
            changed()
        end)
    end)

    item.sh.InputBegan:Connect(function(i)
        if not K.ctl.on or not K.ctlIsPtr(i) then return end
        item.setShape(item.shape + 1)
        changed()
    end)

    local armed = false
    btn.InputBegan:Connect(function(i)
        if not K.ctlIsPtr(i) then return end
        if K.ctl.on then
            local ds, sp = i.Position, btn.Position
            K.ctlTrack(i, function(pos)
                local d = pos - ds
                btn.Position = UDim2.new(sp.X.Scale, sp.X.Offset + d.X, sp.Y.Scale, sp.Y.Offset + d.Y)
                changed()
            end)
        else
            armed = true
            if cfg.firePress and cfg.onTap then task.spawn(cfg.onTap) end
        end
    end)
    btn.InputEnded:Connect(function(i)
        if not K.ctlIsPtr(i) or not armed then return end
        armed = false
        if not cfg.firePress and not K.ctl.on and cfg.onTap then task.spawn(cfg.onTap) end
    end)

    if cfg.scale then item.setScale(cfg.scale, false) end
    if cfg.rot then item.setRot(cfg.rot) end
    item.setShape(cfg.shape or 2)
    item.setEdit(K.ctl.on)
    table.insert(K.ctl.items, item)
    return item
end

function K.ctlBannerBuild()
    local gui = Instance.new("ScreenGui")
    gui.Name = "CtlBanner"
    gui.ResetOnSpawn = false
    gui.DisplayOrder = 1000
    gui.Enabled = false
    gui.Parent = LP:WaitForChild("PlayerGui")
    local f = Instance.new("Frame")
    f.Size = UDim2.new(0, 330, 0, 44)
    f.AnchorPoint = Vector2.new(0.5, 0)
    f.Position = UDim2.new(0.5, 0, 0, 8)
    f.BackgroundColor3 = Color3.fromRGB(13, 13, 17)
    f.BorderSizePixel = 0
    f.Parent = gui
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, 10)
    c.Parent = f
    local st = Instance.new("UIStroke")
    st.Color = Color3.fromRGB(70, 130, 255)
    st.Thickness = 2
    st.Parent = f
    local t = Instance.new("TextLabel")
    t.Size = UDim2.new(1, -110, 1, 0)
    t.Position = UDim2.new(0, 10, 0, 0)
    t.BackgroundTransparency = 1
    t.Text = "Customize Controls: drag, + scales, R rotates"
    t.TextColor3 = Color3.fromRGB(210, 210, 210)
    t.TextWrapped = true
    t.TextXAlignment = Enum.TextXAlignment.Left
    t.Font = Enum.Font.GothamBold
    t.TextSize = 11
    t.Parent = f
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, 90, 0, 30)
    b.AnchorPoint = Vector2.new(1, 0.5)
    b.Position = UDim2.new(1, -7, 0.5, 0)
    b.BackgroundColor3 = Color3.fromRGB(70, 130, 255)
    b.TextColor3 = Color3.new(1, 1, 1)
    b.Text = "DONE"
    b.Font = Enum.Font.GothamBold
    b.TextSize = 13
    b.BorderSizePixel = 0
    b.Parent = f
    local bc = Instance.new("UICorner")
    bc.CornerRadius = UDim.new(0, 8)
    bc.Parent = b
    b.Activated:Connect(function() K.ctlSet(false) end)
    K.ctlBanner = gui
end

function K.ctlSync()
    if K.ctlToggle then pcall(function() K.ctlToggle:Set(K.ctl.on) end) end
end

function K.ctlSet(on)
    if K.ctl.on == on then
        K.ctlSync()
        return
    end
    K.ctl.on = on
    local live = {}
    for _, it in ipairs(K.ctl.items) do
        if it.btn and it.btn.Parent then table.insert(live, it) end
    end
    K.ctl.items = live
    for _, it in ipairs(live) do it.setEdit(on) end
    if not K.ctlBanner then K.ctlBannerBuild() end
    K.ctlBanner.Enabled = on
    K.ctlSync()
    if not on and K.ctlSave then pcall(K.ctlSave) end
end

local function makeFloatBtn(text, callback, xOffset)
    local gui = Instance.new("ScreenGui")
    gui.ResetOnSpawn = false
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    gui.Parent = LP:WaitForChild("PlayerGui")
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(0, 72, 0, 72)
    btn.Position = UDim2.new(1, xOffset, 0.5, 0)
    btn.BackgroundColor3 = Color3.fromRGB(13, 13, 17)
    btn.BackgroundTransparency = 0.1
    btn.TextColor3 = Color3.fromRGB(210, 210, 210)
    btn.Text = text
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 13
    btn.BorderSizePixel = 0
    btn.Parent = gui
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, 10)
    c.Parent = btn
    local s = Instance.new("UIStroke")
    s.Color = Color3.fromRGB(50, 50, 80)
    s.Thickness = 1
    s.Parent = btn
    local item = K.ctlWire(btn, gui, {onTap = callback})
    K.floatReg = K.floatReg or {}
    K.floatReg[text] = {gui = gui, btn = btn, def = btn.Position, item = item}
    return gui, btn
end

local lungeGui = makeFloatBtn("LUNGE", doLunge, -90)
lungeGui.Enabled = false

local elyBtnRef
elyGui, elyBtnRef = makeFloatBtn("ELY MACE", toggleElytraChain, -170)
elyGui.Enabled = false
elyBtn = elyBtnRef
elyBtn.TextSize = 11

K.miniGui, K.miniBtn = makeFloatBtn("INV", function()
    if not MINI.gui then return end
    MINI.gui.Enabled = not MINI.gui.Enabled
    if MINI.gui.Enabled then MINI.refresh() end
end, -430)
K.miniGui.Enabled = false

-- LUNGE SECTION
LuaUI.newSection(CombatTab, "Lunge")

LuaUI.createToggle(CombatTab, nil, "Lunge Button", "Show the floating lunge button on screen.", false, function(val)
    lunge_enabled = val
    lungeGui.Enabled = val
end)

LuaUI.createButton(CombatTab, "Lunge Settings", function()
    LuaUI.showDialog("Lunge Settings", "Current speed: " .. K.lunge_speed .. "s", {
        { Title = "Speed -", Callback = function() K.lunge_speed = math.max(0.05, math.floor((K.lunge_speed - 0.05) * 100 + 0.5) / 100) end },
        { Title = "Speed +", Callback = function() K.lunge_speed = math.min(1, math.floor((K.lunge_speed + 0.05) * 100 + 0.5) / 100) end },
    })
end, false, true, "Adjust lunge speed.", "settings")

local lungeEquipInput = LuaUI.createTextInput(CombatTab, "wind_charge", "Lunge Equip Item", "Item selected after the lunge hit. Default: wind_charge.", K.windcharge_id, function(text)
    local id = K.normalizeItemId(text)
    if id == "" then id = "wind_charge" end
    K.windcharge_id = id
end)

-- AUTO MACE SECTION
LuaUI.newSection(CombatTab, "Auto Mace")

local autoMaceToggle = LuaUI.createToggle(CombatTab, nil, "Auto Mace", "Automatically smashes with mace when falling near a target. Uses silent aim.", false, function(val)
    Cfg.AutoMace = val
end)

LuaUI.createToggle(CombatTab, nil, "Dtap", "Spear and mace double tap. Does nothing unless Auto Mace is on too. Falling toward a target: the spear is used (charged, then spearHit) first, then the mace smash follows. Needs a spear and a mace in the hotbar.", false, function(val)
    K.dtapOn = val
    if not val then K.dtapRelease() end
end)

LuaUI.createSlider(CombatTab, nil, "Dtap Spear Lead (blocks)", 2, 16, 8, "", function(val)
    K.DTAP_LEAD = val
end, 1, "How far before mace reach the spear starts charging. The charge takes about 0.4s, so a bigger lead means it is ready when you arrive.")

K.maceRange = Config.REACH

LuaUI.createSlider(CombatTab, nil, "Mace Trigger Distance (blocks)", 1, 3, Config.REACH, "", function(val)
    K.maceRange = val
end, 0.25, "How close a target has to be before Auto Mace or Dtap smashes. Capped at your real reach.")

LuaUI.createSlider(CombatTab, nil, "Dtap Gap (ticks)", 1, 6, 1, "", function(val)
    K.DTAP_GAP = math.floor(val)
end, 1, "Ticks between the spear hit and the mace smash. 1 is fastest. Raise it if the mace hit lands weak right after the spear.")

LuaUI.createSlider(CombatTab, nil, "Chestplate Swap Distance (blocks)", 0, 20, 0, "", function(val)
    K.elySwapDist = val
end, 1, "Distance to the target where Elytra Mace and Elytra Spear take the chestplate off. 0 works it out from your fall speed instead.")

LuaUI.createToggle(CombatTab, nil, "Elytra Mace Button", "Shows the floating ELY MACE button. Look at a player and tap it to dive-attack them.", false, function(val)
    if elyGui then elyGui.Enabled = val end
    if not val then stopElytraChain() end
end)

LuaUI.createToggle(CombatTab, nil, "Kill Aura", "Swings at enemies in real reach with a fully charged hit, lowest health first. Your screen never turns.", false, function(val)
    Cfg.KillAura = val
end)

LuaUI.newSection(SettingsTab, "Kill Aura")

LuaUI.createToggle(SettingsTab, nil, "Only Swing With Weapon Equipped", "Kill Aura only swings while your hand already holds a sword, axe, spear, mace or trident. It never auto-equips one, so it does nothing while you hold anything else.", false, function(val)
    Cfg.AuraRequireWeapon = val
end)

LuaUI.createToggle(SettingsTab, nil, "Crit Only", "Only swings when a real crit is available: airborne, falling and not sprinting.", false, function(val)
    Cfg.AuraCritOnly = val
end)

LuaUI.createToggle(SettingsTab, nil, "Auto Crit", "Reports a crit on every swing, even without jumping. The server may ignore it.", false, function(val)
    Cfg.AuraAutoCrit = val
end)

LuaUI.createSlider(SettingsTab, nil, "Extra Reach", 0, 10, 0, "", function(val)
    K.extraReach = math.min(val, K.REACH_CAP - Config.REACH)
end, 0.25, "Extra reach for your own taps, used by the Hitbox Expander only. Kill Aura, Auto Mace and Elytra Mace always use the normal reach.")

LuaUI.createDropdown(SettingsTab, nil, "Weapon", {"netherite_sword", "netherite_axe"}, "netherite_sword", function(val)
    Cfg.AuraWeapon = val
end, "What Kill Aura equips when an enemy is close and you hold no weapon.")

LuaUI.newSection(MiscTab, "Mace Sound")

-- Mace sound | one "huss" per mace hit while the toggle is on. The default sound is written into the executor workspace
-- folder Maneclient_sounds on launch. The custom box can point to a Roblox sound id, a direct mp3/ogg link or a workspace file.
K.SOUND_FOLDER = "Maneclient_sounds"
K.SOUND_DEFAULT = "Maneclient_sounds/huss.mp3"
K.maceSoundOn = false
K.maceCustom = ""
K.maceSound = nil
K.HUSS_B64 = "SUQzBAAAAAABBlRYWFgAAAASAAADbWFqb3JfYnJhbmQAaXNvbQBUWFhYAAAAEwAAA21pbm9yX3ZlcnNpb24ANTEyAFRYWFgAAAAgAAADY29tcGF0aWJsZV9icmFuZHMAaXNvbWlzbzJtcDQxAFRTU0UAAAAPAAADTGF2ZjU4Ljc2LjEwMAAAAAAAAAAAAAAA//vgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAASW5mbwAAAA8AAAAHAAAgpgA/Pz8/Pz8/Pz8/Pz8/P19fX19fX19fX19fX19ff39/f39/f39/f39/f3+fn5+fn5+fn5+fn5+fn5+/v7+/v7+/v7+/v7+/v9/f39/f39/f39/f39/f//////////////////8AAAAATGF2YzU4LjEzAAAAAAAAAAAAAAAAJAKaAAAAAAAAIKb9uAi5AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA//vgZAAAAAAAaQUAAAgAAA0goAABKxoufBlrAAAAADSDAAAA0jUDY0h4DSJALJ9gOayugGDaa4GM8eIGJsFO7Abkk/AY9gN9N0ALBXAz7KSA0gAI+eN0AM7ZQQP+s/wMHDSANkBbv/AzRkHAwTEOAyVCQAzcE8AwJmF/pMmyYGecgoGWNbAHAobgG2dOoHFVIYGQY8H+paboJgZMAmAZzikAYVBMgYyQvgZikfAaxlPAZ2hef//gYiQcAiJYBinDeBioBEBgcHIBlUGABjlGOBhON4BpAJ9/9F0DxugeT2A0bhNAwGrpA43qlA1CvxA4mqLAw+DgA3yu3A1Fg6A0EFOA27KmAxWH9//6ZuYGn92wNWJewMo5MANeTRgNNQ+gM+5QQMdSugNmRuAMS4cQMNhegM6g/AM7J6QMh5RgNJRWgMqIzwoFP/////////AwPgTAwxhJBQGwCgBAGgVhxgN4w5cMIBYoCIBYhUBQAYDAHxshc2GqwSAAAoAxMQU1FMy4xMDBVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVMQU1FMy4xMDBVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVW22222/8UFjLBgxvCMrOf9poGFD3I845B/4zfEpMs5/mVCCghkCCZSyf/oDDKRcQghiB+YckH1mH//gYcN5bzVTEWFzbEIxBjMsPjBzH///MDBQgHuJaA4AMfHzIhwYCzGCA1st////nTY2M1c5DCs1s9AReYwoGaCB7t0aehGvqywn////prmACRQQmHgJg4aYeDqTHQc2NeMeawsiGIphhoKZym//////goPgeXg4MTLQrY6CQUOAzDSowsDDiIlJQMoBiIJCZtBiZ+h///////5lY+YqIg4bMgKDMCoFGEseNp4CJBABGIoBjCEZnlGgs4LOQYeiB5FvEw9FMiSTg6z/////////8DDgWKTXV0zUDMnBwoCKQGg8AAiNAcDGHAz8goHXWYIJmMT5wQAa6gGVqxmJedIInUGB4b+NaJhqsYBOmqBy1EN///////////////////i8P97///////////////+sEPAy//viZLaAC3iESS5vYAAAAA0gwAAAPemnKR3OAAgAADSDgAAETFtAHEAABhDLxGFAUaZkBv5uGKxOYpCxsGxFAoNCGQEAAxiBDaIoGhyZfBK2EmzDI0McmAaFI6Ix0UGbA+LAswWNEIhEUjJ6sOLAs4qaTJYYM7FUzoOTEYDHiKYEA5hxMlQvGhR6aUEphQVCxSVCYFAwgApiMHhBdMCjcxYISgCt1MCABWJrBgMHbAI6AocMAj0eHACHJgAfgYCGHB2YgHBnUrGPQybQSpn0dOqYeLZjoAGOjuYYAhMAzAQDJgKYBABgAAmAAEWRTOMeD0wYKTB48a6BhIYkKpiYIlqy6Zg4UmETcFQmDQgTCMGhMDCQxMVSgRAYQAgIEwjUJ8vCYQCOJhEIF30HTEwRBwmBoTBxXLAoKEGYTFIGEAEDpCAzDpYMNgUwCASIAGOg2ZdHplo+GIAAUH4qgAy2ejEJCMEh0x2sjTA/Jj0ZYaZQNAKOjLwhQ6GPSCYBHph0wmWy4ZaO5hoOkg6GBGAQKAgQYBDplsNAkSmHQKneZ0SsDmGxwRA0w+AQMCAMNjAAbMbJUz0tDO5jMQAQx0WwAIQxujoRMIg4MDRIFDEg7BQYM2mwHH4FCcweVDNZoM1lQwmDTBA7MdA8GhACCtIkIDIOEwhHRlUTGDh6Y6BphMIFpQcIVZkA3P9Wcu7tWdAKVQCVgAFVTEFNRTMuMTAwVVVVVVVAAgAAMahTS0oCAnmKCiaYtgTphHC2mB4I8aJya5o9OnVYua1PZqslGvGOqqYIBJhwkA4cGAQCZrO5ggWFgWGISKbTCZiMBGYgmZDMRs0sFgOFihGWSwbMSYsi0kAQORUEmFUeZeEB6w0GMjSZoGYENCBSbBhlCmGRmYNGpgwGmDRqEEBTgsCAzoDAgMBUaKcIqmDRqYhBhjQGIqhCXMal4IDJjclhCXM6jVTkyeTisnlgMmMhmBAyYzGX/6BZYNKBZaQDJwKgwIIZjcamNBAYgJZg0GmISUEGsrEAVEBg0GmDBqY3EBYEJg0vKcmDAYZvAhYAhWKTFIFKwL/lgCFglmBRSYpAhgQClgUmBAIZLFBWKTAooMUigzckTAiRLBKKw6ZYLJlgslgOlgOGHQ6aSSZYSZWWDDoc8sFkw4HDDqSMsh0w4zCtJGzYQaTSRpMsGHSyZYDhlksGHEmZYSZYCJj0eGPR4Y9CBWEDCA9MeDwrCBjwemPTWaYNZmpMmPAiZrHhhEIGPAgZrCJj0ImEAiWAgYQHpWajHqYNMhEsGswgESwazSJK8rApigUlgClYEMCCkxQkTJRLLApM3G4wKKTApLKxQVgQyWBTFApMCCgxSBSwKTAgEKxSVgQyWKTAoEMCAUrFJigCeVgT///MCv/74mT4i/+QZ8bDfuAgAAANIAAAAT4NoxgPc23QAAA0gAAABAUAAJmBmCCFQiTImNfMtMrMxEgYjQCAdOCNSgwFQFDB3EqMRIS4wLxJzQXBpMDMBkCAMlghmszGZiEZkuhmiS+ZeGhkolGogGYiARmMpmcjmb7ApktamtTeVm40iSzXQYApoLBOAzSMZDMCmgxkTzGa7Ai7MMGg0IhAM0DDCfMME4CLo5InjJyfNqoUDJ4081AM0zDAYMZBg0IGAgMBBpCohMQDUxuNTEKJNEnU7ZWDTqyM6CExASjRIgMYTzMhkCJ5mQwWmA04BmRNgzNpNpGTTjIsJxjBmZknoFgVoOFGThDMCGRaUzJPMYMgNPGMwpWMFgZQKKxk2hPQKLAyaUlmCgpgpQVgpWC/5YBCwlmCght4IYKUFZQYIlmCghWCeVgpgpSbc3GCgpYPTPRAxEQMREDED0xGYMQPCweG1HpYECwImInhWIlg8LAgYgeGeHptQiWD0xERMRETPDwxBqM8EDPRE2s9MQECw1G1HhYPStrM8ESwIGICBiAgViJiIgYi1lYiYiIGIHhiOKeKenMiBnkwWJgxE9MQETETwxARM9ECsRLBAYaGlg0NKSjDA0yFeNLNzDHUIQQhAM3NjIF80o0LBoEDajRmpAYYQmQGpmoYYYQBA0WDUyAMLAapwWCArDAgaRW9Tn/CgYEDSK6nCkxBTUUzLjEwMKqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqoxhBJjASB6MAUNcxHFMjUQeoNrJKgy4gSzZKKdMAgOYxewjzF8FWMCQCU0QhYjBTFTMbMRMEBBGKQLYLComFmBAEDxBQF8KDLnhWseEaxrRam+46aR9xx1aHHVqWEib7WprMlmNxCaIRBnQQGSxoaJLxrQ3GKGuZvN5ik3GSyWaRN5rUUmBBSFXidtTptpOBGOOX20xuNTOsFM6nQyW2wheFhCgZpmTjQaEDJYJxk40GaBmZOQoGn5k5qAUMGnk8acLxg0alYNCgMMGCEwaICsveYNBhiEaGIRqioYML5gwvBCXCoNMGiExCDDOpfMQiFRsxCNQqDDBpLMGjc0SIQgNGDAYEBkyWNTBg0KxhYGBRCEazGDDQSj6SgiAFBhyxgRrMZeNA1CIBoUJoRpYGIrlgabVCYxAbOeBTJsjCbAGZmZZHpMgTQZhkbJkZgwBTJWYLSFpwMzApnysyBmRaczDMtKgUmwWlLBktOZkwBsoEMlgwWkNkYMwZLBktOWkAzA2ZgtMZhmbLSgWZgyBmIFMIFFpU2S0paQ0RMOimDJGzZB2YQMxAjKyRkyTVDJEiwSauYJG1UsAg4IqYODmTRGCBNVVOWARggYcnL/++Jk5Y//DGnIA9zUcAAADSAAAAE7aaMqD3NywAAANIAAAASwTVzBAvMECas1RqqphCDauIQZWELAQydgJTAzFQMMUaYy5V5DlLb4Nb4G4xbAqDK7BrMHUQAy5C8jWva5NJso8xsxczFiFDMEIHIWGyMNkQswgxqzEuKHMSY9Ixo0mzKtA5MeIYIy8w0zFiLzMRMNI60aDDOsOFp80JkDhbxMBEIwmkg5TmE0GayORmIpGSgaYggpgxEBUvmShCacBqnISCjXZoOSIQzT/TNJpN46w9Y1DNCfNCvAwwGQIaQKZgbQNPujhBgDTpwpmWDI9QYMZnjnp454YAxmZmhGJEZmTEYGBmRqZYIvNSMjM0Nq5kQmZkBiAyKyI2JCNDIjAiIsCRkSmZmRmZgYhIjEhIyIjMjQzczIwMCMyAjIxMsGRoQEFAxFYIQzICAIQggaRUCBlFYzQ0CpAZAGGlGijZhgYEIQVDTDUsw01CEE18gNoCTe482kvNDSzCBwIXyyRkpcY4EmckgCJS3yEaEBb0t8hGiqhCNHZbtyhgSGBIsBIhA1TNWKwMyMTaoIRMyMDMCAg4kVKWCJqwcSFgCKwJUqpFTBwIYEBFYEqVUpWJhwIqVSLZhEAIBTAQFprThIDUgWBZdrZEqAYAGDgJgICpN/iwAFgOUZUTLAA00HB6iTS2lKHg0AXaIgERALS0A6jIOA1DZMQU1FMy4xMDCqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqgAAAAAAAOZRECSAUAQgMZTRMXhRMg5wNegsNegsARDmQ55GTqFm1WtGi4ZP8DAXMIAJMUjZNVCoBScAopjCAUzP5tzeilT6QUjtNtzIMjiteBEcYqvGW+Zu5AZCWiwmCSwEnAIIDOS0VIS5YopmWIpkJYCUQwksBRUXIMgODXuY8BeBcyZYpm1Wp2haVr5zpaYqEgksNFgjOUU16CMgXgQWFyzCVIyEJMhUjCDg1OARCCqTVIURLlM4BYQqqLgs4LkpGihJwkAlUXCSOOEkEQi1JYIBYIuAWCAWEWCS5CR5cl8S5ZkkptJGlykjVEQUiWIXyTbOFUVhLlPkkioikgZPBwks5VjcsZJCtxkEKwoqqwOSESIR/8GQa5EHoqKcwbBiscHfB7lwcW6ChCEJZFAkqsW7VhcpWJWM0iSySjQ0gWRLfgAkt3BsHIQuRBzlKwwagRQJKrKNqNqqqcIES3iBFRtyhgguc//viZLQG/FFpTWO7zMAAAA0gAAABOfWlLw9zM8AAADSAAAAEquApEIwCQhGW9U5VgChKKpblFRVZCByPWnBiqqDaEBZFnKBADDKAWIA0BkA4w3ADzCTBXMIon4yqABzBREHMAoFIwNgZTBcBdMRUuAyYQoSsOcwcAKAwKMwKwPjDPEqMr4UQwQQiTBYBZLACZgfAAmGyVEYqcTxnMoom0aiZFWhm4bGYT6Y3DRigsmcQkCQmZBOJnFEGiCAZcihlwumIQAYAAJWIDLi4NcD4sD4xCICsAGXR+V5E1zjysumPxCYgHxYTZnwQGfXsZcLpYHxgAQmAAAYhXBiEQmPk0YgHxj4QmIC6ZcPhj4QFgfGIAAYgEBiEQmIBAViAx8ACwXDAAALABMuAAxAPjEA+BRTMJFgEikFLEyAKDFCIBSBBRTLlgk4lyjIASBASBApMUhMyyQQQEjCQSMJFgyCEjCYSBQmURLllgUlYTMJEExSEi5ZigUeYpCZchNry5YJIAKKIYYp2YwxjVBb4r+McYLDqdFgYLMGwwmIp2p2mOVjhh6Ypjjhh6nzHHU7TG8LDhYcMNP4YLMGMMbDAYYp862TGGTEU8WBwvWF6wzMMPTFC45WMGG+p5T6Y7JWSqmTZQEGYIPEGaaaosmQFNWao/xmisgVIZgiAkDFqmVMBmEClSoCkBCpn9kj+KkZI/hadAfJWRFgCTEFNRTMuMTAwqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqMFoB4wwgCxGBQARsjDQCKMBpMQwgA7zBwEoMH0DEIAiMG4FowkB4DKvDeAQfQiAMMCkAwsAGGCmIyYxIYRgUAUmDeEyYG4TJgbh2mEwOcZs5NBjuhoGEyEWIxiDIUHqMJgXsx3RXjmo3KymYNN5vxaGKIycKIpWNxJugKKIEl3miymaYIpYKQkUC/RlI+gJEHe0UZhGxt8iGb2gYoKZjc+m0EWZ9GxkQirtLAaMUO028wzDREEouAmCZSGwjhRoopFa0N9pkxSKQCRTGwoMbCgABsBDYxQRDDZ8MwlI1MUzNwNNMt81qKQENzFKKMGG8xQUjUxSAQ0NFg0w0GzMCYMbG8AnwBIsBFMAhoAG4yIGhGKC+i7f8w0RCwUjDZFM3CkzcbzBrQMUjZAmX2L7FgNIEC/ZkQwgIaiIYVjSyAjNG2UgJou8AGywoNQoOKNMaNEZsRqQFSEQw1Awxjcxhv2ytlMZFAW0xgwSbgIwImxm2wC3CTYSbmNbiTQzVMvsY1uJUBIwu81BsvyY0aY02Y0aX2AJszRsRGjUNyyYkaB1xPQxxkzK9y3IBi81w8x5kxw4wZlRIwQIzA8YRg4IWDEHIBBgEDro1KMEYBv/74mTmB/9QasuD3NVgAAANIAAAATpxrTUVzYAAAAA0goAABA4wYIHH3LBx0aOwbBzkKJOSMjwaCcsHMi/Bfhs7ZoFDHg4MuocyCVTVr1Pm/k7czTIocMOIEFLciPRg4miMJmWCIoiVg9eYYAzBxTRVNUWzHgoQjJlQ+YOJmTJZy5sCpQvCdfMGPIZtTWZ4XgaHESebMwigAhSAhkyoUCpSmeFQMyoGMRFgISByA/Jg60Y6cg4zAwwYqPmbMoYemmJZniuDBkz8ejYsBGqhRKIlgSMVdTDB404hM7BTMiMypSMFLzGXlTU2tQARaZmWnUCIiPgE8CUGYiYmrHps54Q04ohG0tBnaiZshGYhoIYDAEAzpeBK4aKdmFlIgDzxy0z8qNKNTUVMFSQYEQjiR5h5wXsJmw1BADsEwozMVojGhozIGMGCWPpiFqDChAwAaMNEBEEMveJVhnq+aSHmKCIBN4iY0ZGaGAXJzExsmAaoGGTIx0GjBoBEGCIJDSgzhowgYRjCAsw4sMuFDLSEs0EIAkSGbCQQJJ4jQeY6MozNMXO6BgpCXhMlCRI5MHQzJVEzUWMmPAIGhyuYCdoqmFnZmoCFRQ05eM2JTS3kzcLEJwaQKBxenMECqcxiRSDlcxg2CGoxwuM4Ah4QMeVgoCmRkJlBYYEQiIlMdC2sKWmBhIFCViwEAB4ycXMREzHR0cBjBAK72kxBTUUzLjEwMKqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqACSJFqAAAMKr86BbDEiEPrOczCsjVJyNMjgSEplYXmRgUHKYRgoMWpgsEgJ8AwQkAVAw5MDUTKzYcEz5+QLAQVKTfkkzNpAyMYAOgqKNTEjDgYwwLQREIUNGZk4IZwCCyqacAjx8Z+GGBhRc5xwqOAgRJhU0sKNKASQTAw6AC8KDhgBghSWVGQIsmYKCO0Chcx1CM+awaOGRIYKPhplMZNRZNMABjHQcxUlFQNi6sAjBS0zXhYfM+bDRS0xcUMUFTHxoEpxgIqYaHGQiZggycAlmsABMGqqgQdMgExYEMIJTDhAzUiKEQsA5kzEZaXhgwZmMGMBgoLlgUMCCRQxERWY6ZFrFgDNCAwMnIVEwUICw2YcKGKB5dpCQYECuyGAJQ8GBkARNjUuAgM1JSMbJTQSRYxihMCRoxsIM3WTOjwyleEY8EGhkIGZkRGljgXBQMeL/++JkqQAP4YvOpnNgAAAADSDAAAAo8b7/Wc6AAAAANIMAAAD9YmIAJHgyEsMxOk9DEwB1DBBMIETIUMwMJFrg08iLamDl5liKZ3bGwDKPZIDm3ihjZYBk4VDTARAUITLygxsaMQMjIyASPgAkmYA4XRjCgcyEqNCQgSDCEBZS7VUQDJi5gZKMEw2YGGF3jH0Isqoss9p6eCUYGGbMCf///////////////gwZIgNTOz///////////////+kkzq/qrWxpbV6zfpLFukqV6gAAAECEAAAAAAAABw72ngCvlv/NGqgzGmNZf5gMnmVY9vX+ZgpUYmjvlv/NB8KNXZKNVST1rf/5kgEiERhMB5jacn////+ZnuYb6lkcMdib7XyZwMF//vX//+YaJqZLHaYZDsYSI6Y5GyPJBvet71///+GC0YICuZACmYgl4YhCaYnkAYzKn+//f/////5ggPJmYNZn2+hoazhjia5hu5hjyXhguLJiynH/+W9Zb1/////+ZDmkYTjCYkpcZAm0YwhiYMmMZDmQKkqYLpAYbjoLFNlvWW9Zb1////////5g8D5hIDZiiLBkQqpkMZ5gUPBiEnZh4QJisBxjiSRiqUxjmBZj0T5kIbZigKH///r///////////////8RlOYNCCGB4TAPAxbUwBCYEgAFAHMAw4MCQWIQHBIaGBYQFkyUGjAUGhoE2OVMQU1FMy4xMDBVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"

function K.b64decode(data)
    local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local lookup = {}
    for i = 1, #alphabet do lookup[alphabet:sub(i, i)] = i - 1 end
    local out, buffer, bits = {}, 0, 0
    for i = 1, #data do
        local v = lookup[data:sub(i, i)]
        if v then
            buffer = buffer * 64 + v
            bits = bits + 6
            if bits >= 8 then
                bits = bits - 8
                out[#out + 1] = string.char(math.floor(buffer / 2 ^ bits) % 256)
                buffer = buffer % 2 ^ bits
            end
        end
    end
    return table.concat(out)
end

-- creates Maneclient_sounds and the default sound inside it, returns the file path or nil when the executor cannot
function K.ensureDefaultSound()
    if not (makefolder and isfolder and isfile and writefile) then return nil end
    pcall(function()
        if not isfolder(K.SOUND_FOLDER) then makefolder(K.SOUND_FOLDER) end
    end)
    if not isfile(K.SOUND_DEFAULT) then
        local ok = pcall(function() writefile(K.SOUND_DEFAULT, K.b64decode(K.HUSS_B64)) end)
        if not ok then return nil end
    end
    return isfile(K.SOUND_DEFAULT) and K.SOUND_DEFAULT or nil
end

function K.resolveSoundId(source)
    source = tostring(source or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if source == "" then
        local path = K.ensureDefaultSound()
        if path and getcustomasset then return getcustomasset(path) end
        return nil
    end
    if source:match("^%d+$") then return "rbxassetid://" .. source end
    if source:find("^rbxassetid://") or source:find("^rbxasset://") then return source end
    if not (getcustomasset and isfile and writefile) then return nil end
    if source:find("^https?://") then
        local ext = source:lower():match("%.(mp3)") or source:lower():match("%.(ogg)") or "mp3"
        K.ensureDefaultSound()
        local path = K.SOUND_FOLDER .. "/custom." .. ext
        local ok = pcall(function() writefile(path, game:HttpGet(source)) end)
        if ok and isfile(path) then return getcustomasset(path) end
        return nil
    end
    if isfile(source) then return getcustomasset(source) end
    return nil
end

function K.dropMaceSound()
    if K.maceSound then
        K.maceSound:Destroy()
        K.maceSound = nil
    end
end

function K.buildMaceSound()
    K.dropMaceSound()
    task.spawn(function()
        local id = K.resolveSoundId(K.maceCustom)
        if not id then
            notify("Mace Sound", "Could not load the sound, this executor may not support custom files")
            return
        end
        if not K.maceSoundOn then return end
        local snd = Instance.new("Sound")
        snd.Name = "ManeMaceSound"
        snd.SoundId = id
        snd.Volume = 1
        snd.Parent = game:GetService("SoundService")
        K.maceSound = snd
    end)
end

function K.playMaceSound()
    local snd = K.maceSound
    if K.maceSoundOn and snd then
        pcall(function()
            snd.TimePosition = 0
            snd:Play()
        end)
    end
end

task.spawn(K.ensureDefaultSound)

LuaUI.createToggle(MiscTab, nil, "Mace Sound", "Plays a huss on every mace hit. Uses the sound in the Maneclient_sounds folder unless a custom one is set below.", false, function(val)
    K.maceSoundOn = val
    if val then K.buildMaceSound() else K.dropMaceSound() end
end)

-- every mp3/ogg inside Maneclient_sounds, so a file is picked from a list instead of typed
function K.soundFiles()
    local names = {}
    if listfiles and isfolder and isfolder(K.SOUND_FOLDER) then
        local ok, paths = pcall(listfiles, K.SOUND_FOLDER)
        if ok then
            for _, path in ipairs(paths) do
                local name = tostring(path):match("([^/\\]+)$")
                local lower = name and name:lower()
                if lower and (lower:match("%.mp3$") or lower:match("%.ogg$")) then table.insert(names, name) end
            end
        end
    end
    table.sort(names)
    if #names == 0 then names = {"huss.mp3"} end
    return names
end

K.soundDropdown = LuaUI.createDropdown(MiscTab, nil, "Sound File", K.soundFiles(), "huss.mp3", function(name)
    if type(name) ~= "string" then return end
    K.maceCustom = (name == "huss.mp3") and "" or (K.SOUND_FOLDER .. "/" .. name)
    if K.maceSoundOn then K.buildMaceSound() end
end, "Files in the Maneclient_sounds folder of your executor workspace. Drop your own mp3 or ogg there, then press Refresh.")

LuaUI.createButton(MiscTab, "Refresh Sound List", function()
    pcall(function() K.soundDropdown:Refresh(K.soundFiles()) end)
end, false, true, nil, nil)

LuaUI.createTextInput(MiscTab, "empty = default huss", "Custom Mace Sound", "Optional. A Roblox sound id or a direct mp3 link. Empty keeps the file chosen above.", "", function(text)
    K.maceCustom = tostring(text or "")
    if K.maceSoundOn then K.buildMaceSound() end
end)

LuaUI.newSection(SettingsTab, "Breach Swap")

LuaUI.createToggle(SettingsTab, nil, "Breach Swap", "Tap attack while jumping: after the delay below it hits with the Breach mace, then swaps to your sword for a crit. No fall height needed. Needs a Breach mace and a sword in the hotbar.", false, function(val)
    Cfg.BreachSwap = val
end)

LuaUI.createSlider(SettingsTab, nil, "Breach Swap Delay", 1, 10, 5, "", function(val)
    K.breachScale = val
end, 1, "How long after your tap the swap begins. 5 is about 0.5 seconds, 10 is about 4 seconds, the lowest settings still wait 0.2s.")

LuaUI.newSection(SettingsTab, "Hitbox Expander")

LuaUI.createToggle(SettingsTab, nil, "Hitbox Expander", "Enlarges enemy hitboxes for your own taps. A swing that just misses is silent-aimed onto the player so it still hits. Separate from Kill Aura.", false, function(val)
    K.hitboxOn = val
end)

LuaUI.createSlider(SettingsTab, nil, "Hitbox Size", 0.25, 1.25, 0.5, "", function(val)
    K.hitboxSize = math.min(val, 1.25)
end, 0.25, "How many blocks bigger the hitbox is on every side.")

LuaUI.newSection(SettingsTab, "Head Turn")

LuaUI.createToggle(SettingsTab, nil, "Head Turn", "Silent aim (Kill Aura, Auto Mace, potions, pearls, webs and the rest) turns your head toward the aim without moving your screen. Other players see the head turn and hold.", true, function(val)
    K.headOn = val
    if not val then K.head = nil end
end)

LuaUI.createToggle(SettingsTab, nil, "Head Turn On My Rig", "Also turns the head of your own character, the one you see in third person. Camera stays put.", true, function(val)
    K.headSelf = val
end)

LuaUI.createSlider(SettingsTab, nil, "Head Hold (ticks)", 1, 20, 10, "", function(val)
    K.headHold = math.floor(val)
end, 1, "How many ticks the head stays on the aim before easing back to where you look.")

LuaUI.newSection(SettingsTab, "Triggerbot")

LuaUI.createToggle(SettingsTab, nil, "Triggerbot", "Swings for you when your crosshair is on an enemy inside reach with a clear line. Uses the enlarged hitbox when the Hitbox Expander is on. Needs a weapon in hand and a charged swing.", false, function(val)
    K.trigOn = val
end)

LuaUI.createSlider(SettingsTab, nil, "Trigger Delay (ms)", 0, 300, 0, "", function(val)
    K.trigDelay = val / 1000
end, 10, "How long the crosshair must stay on the enemy before the swing fires.")

LuaUI.newSection(SettingsTab, "Mace Wind Boost")

LuaUI.createToggle(SettingsTab, nil, "Mace Wind Boost", "Holding a mace, right click switches to the wind charge, throws it, then returns to the mace. Mouse right click only.", false, function(val)
    K.mwcOn = val
end)

LuaUI.createToggle(SettingsTab, nil, "Wind Boost Aims Down", "Silent-aims the wind charge at your feet. Off throws it where you look.", true, function(val)
    K.mwcDown = val
end)

LuaUI.newSection(SettingsTab, "Elytra Mace")

LuaUI.newSection(SettingsTab, "Xbow Cart")

LuaUI.createSlider(SettingsTab, nil, "Xbow Cart Step Delay", 1, 5, 1, "", function(val)
    K.XBOW_STEP_TICKS = math.floor(val)
end, 1, "Ticks between rail, cart, fire and shot. 1 is fastest, raise it if a step misfires.")

LuaUI.createSlider(SettingsTab, nil, "Xbow Fire Wait (ticks)", 1, 6, 2, "", function(val)
    K.XBOW_FIRE_TICKS = math.floor(val)
end, 1, "Ticks the fire step waits to appear before the shot goes. It was fixed at 4. 2 is the fast default, raise it if the shot flies before the fire shows.")

LuaUI.createToggle(SettingsTab, nil, "Xbow Cart Fire In Front", "The fire goes on the side of the cart that faces you. Off: the side with the clearest shot at the cart is used instead.", true, function(val)
    K.xbowFireFront = val
end)

LuaUI.createToggle(SettingsTab, nil, "Xbow Cart Instant Rail and Cart", "Rail and cart go out in the same tick, the cart does not wait for the rail to show up on your screen. Turn it off to go back to one step at a time if your server drops the cart.", true, function(val)
    K.xbowFast = val
end)

LuaUI.createToggle(SettingsTab, nil, "Anti-Knockback While Xbow Cart", "Ignores knockback only for the length of an xbow cart run, without turning the global toggle on.", true, function(val)
    Cfg.XbowAntiKB = val
end)

LuaUI.newSection(SettingsTab, "Mini Inventory")

LuaUI.createToggle(MainTab, nil, "Anti-Knockback", "Ignores knockback from hits. Always on while enabled here.", false, function(val)
    Cfg.AntiKB = val
end)

LuaUI.createToggle(MainTab, nil, "Small Inventory", "Small floating inventory. Tap an item, then tap a slot to move it onto your real hotbar.", false, function(val)
    if MINI.gui then
        MINI.gui.Enabled = val
        if val then MINI.refresh() end
    end
end)

LuaUI.createToggle(SettingsTab, nil, "Show Toggle Button", "Shows a floating INV button that opens and closes the mini inventory.", false, function(val)
    if K.miniGui then K.miniGui.Enabled = val end
end)

LuaUI.createToggle(CombatTab, nil, "Xbow Cart Button", "Shows the floating XBOW CART button.", false, function(val)
    if xbowGui then xbowGui.Enabled = val end
end)

LuaUI.createToggle(CombatTab, nil, "Insta Cart", "Shoot a normal bow (not the crossbow): the arrow's landing spot is calculated from the game's projectile step and a rail with a TNT minecart is placed there at once. Needs a rail, a TNT minecart and arrows.", false, function(val)
    K.instaOn = val
end)

LuaUI.createToggle(CombatTab, nil, "Auto Totem", "Keeps a totem of undying in your offhand and refills it after one pops.", false, function(val)
    Cfg.AutoTotem = val
end)

LuaUI.createToggle(MainTab, nil, "Auto Cobweb Button", "Shows a floating WEB button. One tap places one cobweb under the nearest enemy within 4 blocks. Needs cobwebs in the hotbar.", false, function(val)
    if K.webGui then K.webGui.Enabled = val end
end)

LuaUI.createToggle(MainTab, nil, "Auto Escape Cobweb", "Stuck in a cobweb: throws an ender pearl to a nearby spot with no cobweb. Takes a pearl from your inventory to the hotbar if needed.", false, function(val)
    Cfg.AutoEscapeWeb = val
end)

LuaUI.createToggle(MainTab, nil, "Smart Gapple", "Eats a golden apple when health is low and an enemy is near. Uses the enchanted one when you are very low.", false, function(val)
    Cfg.SmartGapple = val
end)

LuaUI.createToggle(MainTab, nil, "Auto Pearl Escape", "At low health with an enemy close, throws an ender pearl away from them toward open space.", false, function(val)
    Cfg.AutoPearl = val
end)

LuaUI.createToggle(MainTab, nil, "Pearl Catching Button", "Shows a floating CATCH button. One tap: silent aim straight up, throw an ender pearl, then a wind charge. Needs both in the hotbar.", false, function(val)
    if K.catchGui then K.catchGui.Enabled = val end
end)

LuaUI.createSlider(MainTab, nil, "Catch Gap (ticks)", 2, 6, 2, "", function(val)
    K.catchTicks = math.floor(val)
end, 1, "Ticks between the pearl throw and the wind charge throw. 2 matches the old 0.1s gap. Tune this on the live build.")

LuaUI.createToggle(CombatTab, nil, "Shield Breaker", "Axe hit on a target blocking with a shield, then back to your sword.", false, function(val)
    Cfg.ShieldBreaker = val
end)

-- VISUAL TAB

LuaUI.newSection(VisualTab, "ESP")

LuaUI.createToggle(VisualTab, nil, "Name ESP", "Shows player names above their heads.", false, function(val)
    espEnabled = val
    if val then
        for _, p in ipairs(Players:GetPlayers()) do
            if p ~= LP then createESP(p) end
        end
    else
        for p in pairs(activeESP) do removeESP(p) end
    end
end)

LuaUI.createToggle(VisualTab, nil, "Box ESP", "Draws a box around every other player. Works without Name ESP.", false, function(val)
    K.esp.box = val
end)

LuaUI.createToggle(VisualTab, nil, "Heart Indicator", "Shows the health hearts and the health number on the name ESP.", true, function(val)
    K.esp.hearts = val
end)

LuaUI.createToggle(VisualTab, nil, "Armor and Inventory HUD", "Shows their armor, held item and offhand icons on the name ESP.", true, function(val)
    K.esp.gear = val
end)

LuaUI.createToggle(VisualTab, nil, "Tracers", "Draws a line from the bottom of your screen to every other player. Works without Name ESP.", false, function(val)
    K.esp.tracers = val
end)

-- MISC TAB

LuaUI.newSection(MiscTab, "Camera")

K.fcToggle = LuaUI.createToggle(MiscTab, nil, "Freecam", "Detaches the camera and flies it around the map. Move keys or the thumbstick fly, jump goes up, sneak goes down. Your character stands still. Turns Freelook off.", false, function(val)
    if K.cam.syncing or not K.cam.ready then return end
    if val then K.camSet("cam") elseif K.cam.mode == "cam" then K.camSet(nil) end
    K.camSync()
end)

LuaUI.createSlider(MiscTab, nil, "Freecam Speed", 10, 150, 40, "", function(val)
    K.FC_SPEED = val
end, 5, "Camera speed in studs per second.")

K.flToggle = LuaUI.createToggle(MiscTab, nil, "Freelook", "Turns the camera a full circle on its own. Your character keeps its facing, its aim and its attack direction. Turns Freecam off.", false, function(val)
    if K.cam.syncing or not K.cam.ready then return end
    if val then K.camSet("look") elseif K.cam.mode == "look" then K.camSet(nil) end
    K.camSync()
end)

LuaUI.newSection(MiscTab, "Chat")

LuaUI.createButton(MiscTab, "Fix Game Chat", function()
    task.spawn(K.chatFix)
end, false, true, "Resets the game's own chat: closes a stuck input box, unhides it, turns Roblox's chat window back off and rebuilds the message list.", nil)

LuaUI.newSection(MiscTab, "Discord")

local unloadManeClient

LuaUI.createButton(MiscTab, "ManeClient Discord", function()
    local ok = pcall(setclipboard, "https://discord.gg/Gknr9B5nUG")
    notify("Discord", ok and "Link copied" or "Clipboard is not available on this executor")
end, false, true, "discord.gg/Gknr9B5nUG, tap to copy", "link")

LuaUI.createButton(MiscTab, "UROUS Discord", function()
    local ok = pcall(setclipboard, "https://discord.gg/kddmYvzH2")
    notify("Discord", ok and "Link copied" or "Clipboard is not available on this executor")
end, false, true, "discord.gg/kddmYvzH2, tap to copy", "link")

LuaUI.newSection(MiscTab, "Client")

LuaUI.createButton(MiscTab, "Unload ManeClient", function()
    if unloadManeClient then unloadManeClient() end
end, true, true, "Removes the window, floating buttons, ESP and all hooks.", "power")

-- ============================================================
-- KEYBINDS + CONFIG SYSTEM
-- ============================================================

local HS = game:GetService("HttpService")
K.FOLDER = "ManeClient"
K.MAX_CONFIGS = 5
local keybindData = {}
local configs = {}

-- ensure folder exists
pcall(function() makefolder(K.FOLDER) end)

local function saveToFile(name, data)
    pcall(function() writefile(K.FOLDER .. "/" .. name .. ".json", HS:JSONEncode(data)) end)
end

local function loadFromFile(name)
    local ok, result = pcall(function()
        return HS:JSONDecode(readfile(K.FOLDER .. "/" .. name .. ".json"))
    end)
    return ok and result or nil
end

-- load persisted configs on start
K.savedCfgs = loadFromFile("configs")
if K.savedCfgs then configs = K.savedCfgs end

-- ============================================================
-- INLINE DROPDOWN KIT
-- chevron "v" triggers, option chips open in a panel under the row.
-- inline panel (not an overlay) so the tab's ScrollingFrame never clips it.
-- ============================================================

local KIT = {
    text     = Color3.fromRGB(235, 235, 240),
    muted    = Color3.fromRGB(150, 150, 160),
    fill     = Color3.fromRGB(255, 255, 255),
    font     = Enum.Font.GothamMedium,
    fontBold = Enum.Font.GothamBold,
    h        = 28,
}

local function mk(class, props, children)
    local inst = Instance.new(class)
    local parent = nil
    for k, v in pairs(props or {}) do
        if k == "Parent" then parent = v else inst[k] = v end
    end
    for _, child in ipairs(children or {}) do child.Parent = inst end
    inst.Parent = parent
    return inst
end

local function kitCorner(r)
    return mk("UICorner", {CornerRadius = UDim.new(0, r)})
end

local function kitStroke(transparency)
    return mk("UIStroke", {
        Color = KIT.fill,
        Transparency = transparency,
        Thickness = 1,
        ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
    })
end

local function kitPad(l, r, t, b)
    return mk("UIPadding", {
        PaddingLeft = UDim.new(0, l), PaddingRight = UDim.new(0, r),
        PaddingTop = UDim.new(0, t), PaddingBottom = UDim.new(0, b),
    })
end

local openHost = nil

local function newHost(parent)
    local host = {current = nil, triggers = {}}

    host.frame = mk("Frame", {
        Size = UDim2.new(1, 0, 0, 0),
        AutomaticSize = Enum.AutomaticSize.Y,
        BackgroundColor3 = KIT.fill,
        BackgroundTransparency = 0.93,
        BorderSizePixel = 0,
        Parent = parent,
    }, {
        kitCorner(10), kitStroke(0.9), kitPad(10, 10, 8, 8),
        mk("UIListLayout", {SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 8)}),
    })

    host.bar = mk("Frame", {
        Size = UDim2.new(1, 0, 0, 0),
        AutomaticSize = Enum.AutomaticSize.Y,
        BackgroundTransparency = 1,
        LayoutOrder = 1,
        Parent = host.frame,
    }, {
        mk("UIListLayout", {
            FillDirection = Enum.FillDirection.Horizontal,
            Wraps = true,
            SortOrder = Enum.SortOrder.LayoutOrder,
            VerticalAlignment = Enum.VerticalAlignment.Center,
            Padding = UDim.new(0, 8),
        }),
    })

    host.panel = mk("Frame", {
        Size = UDim2.new(1, 0, 0, 0),
        AutomaticSize = Enum.AutomaticSize.Y,
        BackgroundTransparency = 1,
        Visible = false,
        LayoutOrder = 2,
        Parent = host.frame,
    }, {
        mk("UIListLayout", {
            FillDirection = Enum.FillDirection.Horizontal,
            Wraps = true,
            SortOrder = Enum.SortOrder.LayoutOrder,
            Padding = UDim.new(0, 6),
        }),
    })

    local function refreshAll()
        for _, tr in ipairs(host.triggers) do tr.refresh() end
    end

    function host.renderPanel()
        for _, child in ipairs(host.panel:GetChildren()) do
            if child:IsA("TextButton") then child:Destroy() end
        end
        local t = host.current
        if not t then return end
        for i, entry in ipairs(t.values) do
            local on
            if t.multi then
                on = t.get()[entry.value] == true
            else
                on = (t.get() == entry.value)
            end
            local chip = mk("TextButton", {
                Text = entry.text,
                AutoButtonColor = false,
                Font = KIT.font,
                TextSize = 12,
                TextColor3 = on and KIT.text or KIT.muted,
                Size = UDim2.new(0, 0, 0, 26),
                AutomaticSize = Enum.AutomaticSize.X,
                BackgroundColor3 = KIT.fill,
                BackgroundTransparency = on and 0.72 or 0.92,
                BorderSizePixel = 0,
                LayoutOrder = i,
                Parent = host.panel,
            }, {kitCorner(7), kitPad(10, 10, 0, 0)})
            chip.Activated:Connect(function() host.pick(t, entry) end)
        end
    end

    function host.close()
        host.current = nil
        host.panel.Visible = false
        if openHost == host then openHost = nil end
        refreshAll()
    end

    function host.toggle(t)
        if host.current == t then
            host.close()
            return
        end
        if openHost and openHost ~= host then openHost.close() end
        host.current = t
        openHost = host
        host.panel.Visible = true
        host.renderPanel()
        refreshAll()
    end

    function host.pick(t, entry)
        if t.multi then
            local map = t.get()
            t.set(entry.value, not (map[entry.value] == true))
            refreshAll()
            host.renderPanel()
        else
            t.set(entry.value)
            host.close()
        end
    end

    function host.destroy()
        if openHost == host then openHost = nil end
        host.frame:Destroy()
    end

    -- def: label, width, order, values = {{text=, value=}}, multi, get(), set(value[, on])
    function host.addTrigger(def)
        local t = {values = def.values, multi = def.multi, get = def.get, set = def.set}

        local holder = mk("Frame", {
            Size = UDim2.new(0, 0, 0, KIT.h),
            AutomaticSize = Enum.AutomaticSize.X,
            BackgroundTransparency = 1,
            LayoutOrder = def.order,
            Parent = host.bar,
        }, {
            mk("UIListLayout", {
                FillDirection = Enum.FillDirection.Horizontal,
                SortOrder = Enum.SortOrder.LayoutOrder,
                VerticalAlignment = Enum.VerticalAlignment.Center,
                Padding = UDim.new(0, 6),
            }),
        })

        if def.label then
            mk("TextLabel", {
                Text = def.label,
                Font = KIT.font,
                TextSize = 12,
                TextColor3 = KIT.muted,
                BackgroundTransparency = 1,
                Size = UDim2.new(0, 0, 1, 0),
                AutomaticSize = Enum.AutomaticSize.X,
                LayoutOrder = 1,
                Parent = holder,
            })
        end

        local btn = mk("TextButton", {
            Text = "",
            AutoButtonColor = false,
            Size = UDim2.new(0, def.width, 1, 0),
            BackgroundColor3 = KIT.fill,
            BackgroundTransparency = 0.9,
            BorderSizePixel = 0,
            LayoutOrder = 2,
            Parent = holder,
        }, {kitCorner(8), kitStroke(0.88)})

        local valueLabel = mk("TextLabel", {
            BackgroundTransparency = 1,
            Size = UDim2.new(1, -30, 1, 0),
            Position = UDim2.new(0, 10, 0, 0),
            Font = KIT.font,
            TextSize = 12,
            TextColor3 = KIT.text,
            TextXAlignment = Enum.TextXAlignment.Left,
            TextTruncate = Enum.TextTruncate.AtEnd,
            Text = "",
            Parent = btn,
        })

        local chevron = mk("TextLabel", {
            Text = "v",
            Font = KIT.fontBold,
            TextSize = 13,
            TextColor3 = KIT.muted,
            BackgroundTransparency = 1,
            AnchorPoint = Vector2.new(0.5, 0.5),
            Position = UDim2.new(1, -14, 0.5, 0),
            Size = UDim2.new(0, 14, 0, 14),
            Parent = btn,
        })

        function t.text()
            if t.multi then
                local names, map = {}, t.get()
                for _, e in ipairs(t.values) do
                    if map[e.value] then table.insert(names, e.text) end
                end
                if #names == 0 then return "None" end
                return table.concat(names, ", ")
            end
            local v = t.get()
            for _, e in ipairs(t.values) do
                if e.value == v then return e.text end
            end
            return "--"
        end

        function t.refresh()
            local open = host.current == t
            valueLabel.Text = t.text()
            chevron.Rotation = open and 180 or 0
            chevron.TextColor3 = open and KIT.text or KIT.muted
            btn.BackgroundTransparency = open and 0.82 or 0.9
        end

        btn.Activated:Connect(function() host.toggle(t) end)
        table.insert(host.triggers, t)
        t.refresh()
        return t
    end

    -- ghost button: muted until hovered/clicked
    function host.addGhost(text, order, onClick)
        local b = mk("TextButton", {
            Text = text,
            AutoButtonColor = false,
            Font = KIT.font,
            TextSize = 12,
            TextColor3 = KIT.muted,
            TextTransparency = 0.3,
            BackgroundTransparency = 1,
            BorderSizePixel = 0,
            Size = UDim2.new(0, 0, 0, KIT.h),
            AutomaticSize = Enum.AutomaticSize.X,
            LayoutOrder = order,
            Parent = host.bar,
        }, {kitPad(6, 6, 0, 0)})
        b.MouseEnter:Connect(function()
            b.TextColor3 = KIT.text
            b.TextTransparency = 0
        end)
        b.MouseLeave:Connect(function()
            b.TextColor3 = KIT.muted
            b.TextTransparency = 0.3
        end)
        b.Activated:Connect(onClick)
        return b
    end

    return host
end

-- ============================================================
-- KEYBIND MODEL
-- kb = {name, actions = {{slot = 1..9|nil, action = "attack"|"use"|"glide"|"jump"|nil}, ...}, pos*}
-- ============================================================

K.MAX_STEPS = 5

local SLOT_VALUES = {{text = "None"}}
for i = 1, 9 do table.insert(SLOT_VALUES, {text = tostring(i), value = i}) end

local ACTION_VALUES = {
    {text = "None"},
    {text = "Attack", value = "attack"},
    {text = "Use",    value = "use"},
    {text = "Glide",  value = "glide"},
    {text = "Jump",   value = "jump"},
}

-- upgrades the old {slot, slot2, action = "attack+use"} format in place
local function normalizeKb(kb)
    if type(kb.actions) == "table" and #kb.actions > 0 then
        for _, st in ipairs(kb.actions) do st.slot = tonumber(st.slot) end
        return kb
    end
    local act = kb.action or "attack"
    local s1, s2 = tonumber(kb.slot), tonumber(kb.slot2)
    local steps
    if act == "jump" or act == "glide" then
        steps = {{action = act}}
    elseif act == "attack" or act == "use" then
        steps = {{slot = s1, action = act}}
    elseif act == "slot+attack" then
        steps = {{slot = s2, action = "attack"}}
    elseif act == "slot+use" then
        steps = {{slot = s2, action = "use"}}
    else
        local a1, a2 = act:match("^(%a+)%+(%a+)$")
        if a1 then steps = {{slot = s1, action = a1}, {slot = s2, action = a2}} end
    end
    kb.actions = steps or {{slot = s1, action = "attack"}}
    kb.action, kb.slot, kb.slot2 = nil, nil, nil
    return kb
end

local function copyKb(kb)
    local steps = {}
    for _, st in ipairs(kb.actions or {}) do
        table.insert(steps, {slot = st.slot, action = st.action})
    end
    return {
        name = kb.name, actions = steps,
        posXS = kb.posXS, posXO = kb.posXO, posYS = kb.posYS, posYO = kb.posYO,
        scale = kb.scale, rot = kb.rot,
    }
end

-- one job step per K.KB_STEP_DELAY: Hands consumes queued actions on the next tick, so steps closer
-- together than a tick would run their action under the wrong slot
K.KB_STEP_DELAY = 0.1

local function runKeybind(kb)
    if kb.running then return end
    kb.running = true
    local prevSlot = Hands.inv.selected
    local swapped = false
    local steps = kb.actions or {}
    pcall(function()
        for i, step in ipairs(steps) do
            local slot = tonumber(step.slot)
            if slot then
                Hands.select(slot)
                swapped = true
            end
            local act = step.action
            if act == "attack" then
                Input.setVirtual("attack", true)
                Input.setVirtual("attack", false)
            elseif act == "use" then
                Input.setVirtual("use", true)
                task.wait(0.0001)
                Input.setVirtual("use", false)
            elseif act == "jump" then
                Input.setVirtual("jump", true)
                task.wait(0.1)
                Input.setVirtual("jump", false)
            elseif act == "glide" then
                -- double jump to start gliding
                Input.setVirtual("jump", true)
                task.wait(0.08)
                Input.setVirtual("jump", false)
                task.wait(0.1)
                Input.setVirtual("jump", true)
                task.wait(0.08)
                Input.setVirtual("jump", false)
            end
            if i < #steps then task.wait(K.KB_STEP_DELAY) end
        end
        if swapped and prevSlot and Hands.inv.selected ~= prevSlot then
            task.wait(0.06)
            Hands.select(prevSlot)
        end
    end)
    kb.running = false
end

-- floating keybind button factory
local function spawnKeybindButton(kb)
    if kb.gui then kb.gui:Destroy() end
    local gui = Instance.new("ScreenGui")
    gui.ResetOnSpawn = false
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    gui.Parent = LP:WaitForChild("PlayerGui")

    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(0, 72, 0, 72)
    btn.Position = UDim2.new(kb.posXS or 1, kb.posXO or -170, kb.posYS or 0.5, kb.posYO or 0)
    btn.BackgroundColor3 = Color3.fromRGB(13,13,17)
    btn.BackgroundTransparency = 0.1
    btn.TextColor3 = Color3.fromRGB(210,210,210)
    btn.Text = kb.name or "BTN"
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 11
    btn.BorderSizePixel = 0
    btn.Parent = gui
    local c = Instance.new("UICorner") c.CornerRadius = UDim.new(0,10) c.Parent = btn
    local s = Instance.new("UIStroke") s.Color = Color3.fromRGB(50,50,80) s.Thickness = 1 s.Parent = btn

    K.ctlWire(btn, gui, {
        scale = kb.scale, rot = kb.rot, firePress = true,
        onTap = function() runKeybind(kb) end,
        onChange = function(it)
            local pp = btn.Position
            kb.posXS, kb.posXO, kb.posYS, kb.posYO = pp.X.Scale, pp.X.Offset, pp.Y.Scale, pp.Y.Offset
            kb.scale, kb.rot = it.scale, it.rot
        end,
    })
    kb.gui = gui
end

-- restore saved keybind buttons on load
K.savedKbs = loadFromFile("keybinds")
if K.savedKbs then
    for _, kb in ipairs(K.savedKbs) do
        kb.gui = nil
        normalizeKb(kb)
        table.insert(keybindData, kb)
        spawnKeybindButton(kb)
    end
end

local function persistKeybinds()
    local clean = {}
    for _, kb in ipairs(keybindData) do
        table.insert(clean, copyKb(kb))
    end
    saveToFile("keybinds", clean)
end

-- KEYBINDS TAB

LuaUI.newSection(KeybindsTab, "New Button")

local builder = {name = "", steps = {{slot = 1, action = "attack"}}}
local builderRoot = mk("Frame", {
    Name = "KeybindBuilder",
    Size = UDim2.new(1, 0, 0, 0),
    AutomaticSize = Enum.AutomaticSize.Y,
    BackgroundTransparency = 1,
    Parent = KeybindsTab.UIElements.ContainerFrame,
}, {
    mk("UIListLayout", {SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 6)}),
})
local builderHosts = {}

local function renderBuilder()
    for _, h in ipairs(builderHosts) do h.destroy() end
    builderHosts = {}

    for i, step in ipairs(builder.steps) do
        local host = newHost(builderRoot)
        host.frame.LayoutOrder = i
        table.insert(builderHosts, host)

        -- name: input on the first row, plain label on the rest
        if i == 1 then
            local box = mk("TextBox", {
                Text = builder.name,
                PlaceholderText = "Button name",
                PlaceholderColor3 = KIT.muted,
                ClearTextOnFocus = false,
                Font = KIT.font,
                TextSize = 12,
                TextColor3 = KIT.text,
                TextXAlignment = Enum.TextXAlignment.Left,
                Size = UDim2.new(0, 112, 0, KIT.h),
                BackgroundColor3 = KIT.fill,
                BackgroundTransparency = 0.9,
                BorderSizePixel = 0,
                LayoutOrder = 1,
                Parent = host.bar,
            }, {kitCorner(8), kitStroke(0.88), kitPad(10, 10, 0, 0)})
            box:GetPropertyChangedSignal("Text"):Connect(function() builder.name = box.Text end)
        else
            mk("TextLabel", {
                Text = "Action " .. i,
                Font = KIT.font,
                TextSize = 12,
                TextColor3 = KIT.muted,
                TextXAlignment = Enum.TextXAlignment.Left,
                BackgroundTransparency = 1,
                Size = UDim2.new(0, 112, 0, KIT.h),
                LayoutOrder = 1,
                Parent = host.bar,
            }, {kitPad(10, 0, 0, 0)})
        end

        host.addTrigger({
            label = "Slot:", width = 62, order = 2, values = SLOT_VALUES,
            get = function() return step.slot end,
            set = function(v) step.slot = v end,
        })

        host.addTrigger({
            label = "Action:", width = 96, order = 3, values = ACTION_VALUES,
            get = function() return step.action end,
            set = function(v) step.action = v end,
        })

        if i == #builder.steps and #builder.steps < K.MAX_STEPS then
            host.addGhost(i == 1 and "+ Add Second Action" or "+ Add Another Action", 4, function()
                table.insert(builder.steps, {})
                renderBuilder()
            end)
        end

        if i > 1 then
            host.addGhost("x", 5, function()
                table.remove(builder.steps, i)
                renderBuilder()
            end)
        end
    end
end

renderBuilder()

LuaUI.createButton(KeybindsTab, "Add Button", function()
    local steps = {}
    for _, st in ipairs(builder.steps) do
        if st.slot or st.action then
            table.insert(steps, {slot = st.slot, action = st.action})
        end
    end
    if #steps == 0 then steps[1] = {slot = 1, action = "attack"} end
    local kb = {
        name    = builder.name ~= "" and builder.name or "BTN",
        actions = steps,
        posXS = 1, posXO = -170, posYS = 0.5, posYO = 0,
    }
    table.insert(keybindData, kb)
    spawnKeybindButton(kb)
    persistKeybinds()
end, false, true, "Spawns a draggable floating button with the settings above.", "plus")

LuaUI.newSection(KeybindsTab, "Active Buttons")

LuaUI.createButton(KeybindsTab, "Remove Last Button", function()
    if #keybindData == 0 then return end
    local kb = table.remove(keybindData)
    if kb.gui then kb.gui:Destroy() end
    persistKeybinds()
end, false, true, "Removes the most recently added floating button.", "trash")

LuaUI.createButton(KeybindsTab, "Remove All Buttons", function()
    for _, kb in ipairs(keybindData) do if kb.gui then kb.gui:Destroy() end end
    keybindData = {}
    persistKeybinds()
end, false, true, "Clears all floating buttons.", "trash")

local potionEnabled
local potionHost
K.pendingConfigName = ""
local slotButtons = {}

local function slotDesc(idx)
    return configs[idx] and ("Load: " .. configs[idx].name) or "Empty"
end

local function refreshSlots()
    for idx, btn in pairs(slotButtons) do
        pcall(function() btn:SetDesc(slotDesc(idx)) end)
    end
end

LuaUI.newSection(ConfigTab, "Save Config")

LuaUI.createTextInput(ConfigTab, "e.g. PVP Setup", "Config Name", "Name for this config (max 5 configs)", "", function(v) K.pendingConfigName = v end)

LuaUI.createButton(ConfigTab, "Save Config", function()
    if #configs >= K.MAX_CONFIGS then
        notify("Config", "All " .. K.MAX_CONFIGS .. " slots are full, delete one first")
        return
    end
    local name = K.pendingConfigName ~= "" and K.pendingConfigName or ("Config " .. (#configs + 1))
    local kbCopy = {}
    for _, kb in ipairs(keybindData) do
        table.insert(kbCopy, copyKb(kb))
    end
    table.insert(configs, {
        name       = name,
        keybinds   = kbCopy,
        autoMace   = Cfg.AutoMace,
        lungeSpeed = K.lunge_speed,
        lungeEquip = K.windcharge_id,
        potions    = {
            swiftness       = potionEnabled.swiftness == true,
            strength        = potionEnabled.strength == true,
            fire_resistance = potionEnabled.fire_resistance == true,
        },
    })
    saveToFile("configs", configs)
    refreshSlots()
    notify("Config", "Saved " .. name)
end, false, true, "Saves keybinds, Auto Mace, lunge speed and potion selection.", "save")

LuaUI.newSection(ConfigTab, "Load / Delete Config")

for i = 1, K.MAX_CONFIGS do
    local idx = i
    slotButtons[idx] = LuaUI.createButton(ConfigTab, "Slot " .. i, function()
        local cfg = configs[idx]
        if not cfg then return end
        for _, kb in ipairs(keybindData) do if kb.gui then kb.gui:Destroy() end end
        keybindData = {}
        for _, kb in ipairs(cfg.keybinds or {}) do
            local newKb = copyKb(normalizeKb(kb))
            table.insert(keybindData, newKb)
            spawnKeybindButton(newKb)
        end
        Cfg.AutoMace = cfg.autoMace or false
        pcall(function() autoMaceToggle:Set(Cfg.AutoMace) end)
        K.lunge_speed = cfg.lungeSpeed or 0.1
        K.windcharge_id = K.normalizeItemId(cfg.lungeEquip or "wind_charge")
        pcall(function() lungeEquipInput:Set(K.windcharge_id) end)
        if cfg.potions and potionEnabled then
            for potionType in pairs(potionEnabled) do
                potionEnabled[potionType] = cfg.potions[potionType] == true
            end
            if potionHost then
                for _, tr in ipairs(potionHost.triggers) do tr.refresh() end
            end
        end
        persistKeybinds()
        notify("Config", "Loaded " .. cfg.name)
    end, false, true, slotDesc(idx), "folder")
end

LuaUI.createButton(ConfigTab, "Delete Last Config", function()
    if #configs == 0 then return end
    local removed = table.remove(configs)
    saveToFile("configs", configs)
    refreshSlots()
    notify("Config", "Deleted " .. removed.name)
end, false, true, "Removes the most recently saved config.", "trash")

-- AUTO POTION TAB

-- potion type IDs match inventory dump exactly
local POTION_TYPES = {
    strength       = "strength",
    swiftness      = "swiftness",
    fire_resistance = "fire_resistance",
}
potionEnabled = {
    strength        = false,
    swiftness       = false,
    fire_resistance = false,
}
local lastPotionThrow = {
    strength        = 0,
    swiftness       = 0,
    fire_resistance = 0,
}
local potionBusy = false

local function findPotionInHotbar(potionType)
    for i = 1, 9 do
        local item = Hands.inv.hotbar[i]
        if item and item.id == "splash_potion" and item.potion == potionType then
            return i
        end
    end
    return nil
end

local function findPotionInInventory(potionType)
    for k, item in pairs(Hands.inv.inventory) do
        if type(k) == "number" and item and item.id == "splash_potion" and item.potion == potionType then
            return k
        end
    end
    return nil
end

-- polls until cond() holds or the timeout runs out; the server confirms every inv packet with an "inv" event
local function waitFor(cond, timeout)
    local t0 = os.clock()
    while os.clock() - t0 < timeout do
        if cond() then return true end
        task.wait(0.03)
    end
    return cond() and true or false
end

local function isPotion(stack, potionType)
    return stack ~= nil and stack.id == "splash_potion" and stack.potion == potionType
end

K.POTION_STEP  = 0.06   -- one tick plus margin: Hands runs a queued use on the next tick
K.POTION_ORDER = {"swiftness", "strength", "fire_resistance"}
K.POTION_NAMES = {swiftness = "Speed", strength = "Strength", fire_resistance = "Fire Resistance"}
K.potionWarn = {}

-- the Effects attribute sits on the Player (not the character), the game's StatusEffects.decode turns it into
-- {name = {ticks = ...}}, exactly what its own effect HUD reads
K.POTION_EFFECT = {swiftness = {"speed", "swiftness"}, strength = {"strength"}, fire_resistance = {"fire_resistance"}}
K.potionRetry = {}
do
    local ok, m = pcall(resolveModule, Shared, "Systems.StatusEffects")
    if ok and type(m) == "table" and type(m.decode) == "function" then K.statusEffects = m end
end

local function potionEffectActive(potionType)
    local raw = LP:GetAttribute("Effects")
    if type(raw) ~= "string" or raw == "" then return false end
    local names = K.POTION_EFFECT[potionType] or {potionType}
    if K.statusEffects then
        local ok, fx = pcall(K.statusEffects.decode, raw)
        if ok and type(fx) == "table" then
            for _, name in ipairs(names) do
                local e = fx[name]
                if e and (type(e) ~= "table" or (e.ticks or 1) > 0) then return true end
            end
            return false
        end
    end
    for _, name in ipairs(names) do
        if raw:find(name, 1, true) then return true end
    end
    return false
end

local function enabledPotionTypes(dueOnly)
    local list = {}
    for _, potionType in ipairs(K.POTION_ORDER) do
        if potionEnabled[potionType] then
            if not dueOnly or (not potionEffectActive(potionType)
                and tick() - lastPotionThrow[potionType] >= 3
                and tick() >= (K.potionRetry[potionType] or 0)) then
                table.insert(list, potionType)
            end
        end
    end
    return list
end

-- inventory slots: hotbar 1-9, offhand 10, main inventory 11-37 (index + 10), armor 101-104
-- [slot map | build 2026-11-29 dump c27578 InventoryScreen.stackAt | read from dump, not confirmed live]
local function invClick(slot)
    Net.send({a = "inv", op = "click", slot = slot, shift = false, right = false})
end

-- hotbar slots to park potions in: empty ones first, then the selected slot and the rest;
-- slots that already hold a wanted potion are never touched
local function pickParkingSlots(count, reserved, prevSlot)
    local slots = {}
    for i = 1, 9 do
        if not reserved[i] and Hands.inv.hotbar[i] == nil then table.insert(slots, i) end
    end
    local order = {prevSlot}
    for i = 1, 9 do
        if i ~= prevSlot then table.insert(order, i) end
    end
    for _, i in ipairs(order) do
        if #slots >= count then break end
        if not reserved[i] and Hands.inv.hotbar[i] ~= nil then table.insert(slots, i) end
    end
    while #slots > count do table.remove(slots) end
    return slots
end

-- aim down once, then per potion: select it, hold use until the game has taken the use, release, and confirm the stack
-- went down. A failed one is retried once. About 0.1s per potion.
-- silent aim straight down for the whole run: this tick hook sets it before the game reads your look on every tick, and the
-- normal post-tick restore gives your real look back afterwards
K.potionAimUntil = 0

function K.potionAimTick(state)
    if os.clock() < K.potionAimUntil and isAlive() then
        silentLook(Controller.yaw, -math.rad(85))
    end
end

-- per potion: select it, hold use until the game has taken the use, release, confirm the stack went down, up to 3 tries
function K.lobPotions(list)
    for _, entry in ipairs(list) do
        K.potionAimUntil = os.clock() + 1.5
        local startStack = Hands.inv.hotbar[entry.slot]
        local startCount = startStack and (startStack.count or 1) or 1
        local function consumed()
            local it = Hands.inv.hotbar[entry.slot]
            return it == nil or it.id ~= "splash_potion" or it.potion ~= entry.type or (it.count or 1) < startCount
        end
        for attempt = 1, 3 do
            Hands.select(entry.slot)
            task.wait(0.05)
            Input.setVirtual("use", true)
            if u116_queue then
                waitFor(function() return u116_queue.uses == 0 end, 0.4)
            end
            task.wait(0.03)
            Input.setVirtual("use", false)
            if waitFor(consumed, 0.5) then break end
            K.potionAimUntil = os.clock() + 1.5
        end
        entry.done = consumed()
    end
    K.potionAimUntil = 0
end

-- one potion from the inventory onto a hotbar slot: the hotbar-number swap first, then the cursor clicks the game's own
-- inventory screen uses if the swap did not land. Never leaves an item on the cursor.
-- what potion-like stacks the hub can see, so a "not found" is never a mystery
function K.potionSummary()
    local seen = {}
    local function add(st, where)
        if st and tostring(st.id):find("potion") then
            table.insert(seen, where .. " " .. tostring(st.id) .. ":" .. tostring(st.potion) .. " x" .. tostring(st.count or 1))
        end
    end
    for i = 1, 9 do add(Hands.inv.hotbar[i], "hotbar") end
    for k, st in pairs(Hands.inv.inventory) do
        if type(k) == "number" then add(st, "inv") end
    end
    if #seen == 0 then return "no potion items at all" end
    return table.concat(seen, ", ", 1, math.min(#seen, 6))
end

function K.parkPotion(mv, hbSlot)
    local function landed() return isPotion(Hands.inv.hotbar[hbSlot], mv.type) end
    local function dropCursor()
        if Hands.inv.cursor ~= nil then
            invClick(mv.invSlot)
            waitFor(function() return Hands.inv.cursor == nil end, 0.6)
        end
    end
    Net.send({a = "inv", op = "key", slot = mv.invSlot, target = hbSlot})
    if waitFor(landed, 0.35) then return true end
    invClick(mv.invSlot)
    if waitFor(function() return isPotion(Hands.inv.cursor, mv.type) end, 0.6) then
        invClick(hbSlot)
        waitFor(landed, 0.6)
    end
    dropCursor()
    return landed()
end

-- the reverse: what the potion displaced goes back to its hotbar slot, and leftover potions go back to the inventory
function K.unparkPotion(p)
    local function restored()
        local now = Hands.inv.hotbar[p.slot]
        if p.displaced then return now ~= nil and now.id == p.displaced.id end
        return not (now ~= nil and now.id == "splash_potion")
    end
    if restored() then return true end
    Net.send({a = "inv", op = "key", slot = p.invSlot, target = p.slot})
    if waitFor(restored, 0.35) then return true end
    invClick(p.invSlot)
    if waitFor(function() return Hands.inv.cursor ~= nil end, 0.6) then
        invClick(p.slot)
        waitFor(restored, 0.6)
    end
    if Hands.inv.cursor ~= nil then
        invClick(p.invSlot)
        waitFor(function() return Hands.inv.cursor == nil end, 0.6)
    end
    return restored()
end

-- Potions | one tap: park every wanted potion on the hotbar with hotbar-number swaps (no cursor), splash them all,
-- then swap everything back
local function throwPotions(types)
    if potionBusy or not isAlive() then return end
    potionBusy = true
    local prevSlot = Hands.inv.selected
    local order = {}
    for i, t in ipairs(K.POTION_ORDER) do order[t] = i end
    local list, pending, reserved, missing, parked, stuck = {}, {}, {}, {}, {}, {}
    local why = {}

    local ok, err = pcall(function()
        -- 1. what is on the hotbar already, and what has to come out of the inventory
        for _, potionType in ipairs(types) do
            local hb = findPotionInHotbar(potionType)
            if hb then
                table.insert(list, {slot = hb, type = potionType})
                reserved[hb] = true
            else
                local idx = findPotionInInventory(potionType)
                if idx then
                    table.insert(pending, {type = potionType, invSlot = idx + 10})
                else
                    table.insert(missing, potionType)
                    why[potionType] = "no splash_potion:" .. potionType .. " in the hotbar or inventory. I can see: " .. K.potionSummary()
                end
            end
        end

        -- 2. every missing potion goes onto the hotbar in one inventory session
        if #pending > 0 then
            local targets = pickParkingSlots(#pending, reserved, prevSlot)
            Net.send({a = "inv", op = "open"})
            task.wait(0.08)
            for i, mv in ipairs(pending) do
                local hb = targets[i]
                if hb then
                    local displaced = Hands.inv.hotbar[hb]
                    if K.parkPotion(mv, hb) then
                        table.insert(parked, {slot = hb, invSlot = mv.invSlot, displaced = displaced})
                        table.insert(list, {slot = hb, type = mv.type})
                    else
                        table.insert(missing, mv.type)
                        why[mv.type] = "found in the inventory but moving it to the hotbar failed (swap and clicks)"
                    end
                else
                    table.insert(missing, mv.type)
                    why[mv.type] = "no hotbar slot was free to put it in"
                end
            end
            Net.send({a = "inv", op = "close"})
            task.wait(0.12) -- a throw is ignored while the server still has the inventory open
        end

        -- 3. splash them all, aimed straight down
        if #list > 0 then
            table.sort(list, function(a, b) return order[a.type] < order[b.type] end)
            K.lobPotions(list)
            for _, e in ipairs(list) do
                if e.done then
                    lastPotionThrow[e.type] = tick()
                else
                    table.insert(missing, e.type)
                    why[e.type] = "it was on the hotbar but the game did not take the throw"
                end
            end
        end

        -- 4. put back what the potions displaced
        if #parked > 0 then
            Net.send({a = "inv", op = "open"})
            task.wait(0.08)
            for _, p in ipairs(parked) do
                if not K.unparkPotion(p) then table.insert(stuck, p) end
            end
            Net.send({a = "inv", op = "close"})
            task.wait(0.1)
        end
        pcall(Hands.select, prevSlot)
    end)
    K.potionAimUntil = 0
    if not ok then warn("[maneclient] potions: " .. tostring(err)) end

    for _, potionType in ipairs(missing) do
        K.potionRetry[potionType] = tick() + 10
        if tick() - (K.potionWarn[potionType] or -100) > 30 then
            K.potionWarn[potionType] = tick()
            notify("Potions", (K.POTION_NAMES[potionType] or potionType) .. " was not thrown: " .. (why[potionType] or "unknown reason"))
        end
    end
    if #stuck > 0 then notify("Potions", "Could not put every hotbar item back, check your hotbar") end
    potionBusy = false
end

_G.ManeAutoPotion = false

K.autoPotionClock = 0
track(RunService.Heartbeat:Connect(function(dt)
    if not _G.ManeAutoPotion then return end
    K.autoPotionClock = K.autoPotionClock + dt
    if K.autoPotionClock < 0.25 then return end
    K.autoPotionClock = 0
    if potionBusy or not isAlive() then return end
    local due = enabledPotionTypes(true)
    if #due > 0 then task.spawn(throwPotions, due) end
end))

-- floating potion button
local potionFloatGui = Instance.new("ScreenGui")
potionFloatGui.ResetOnSpawn = false
potionFloatGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
potionFloatGui.Parent = LP:WaitForChild("PlayerGui")
potionFloatGui.Enabled = false

local potionFloatBtn = Instance.new("TextButton")
potionFloatBtn.Size = UDim2.new(0, 72, 0, 72)
potionFloatBtn.Position = UDim2.new(1, -260, 0.5, 0)
potionFloatBtn.BackgroundColor3 = Color3.fromRGB(13,13,17)
potionFloatBtn.BackgroundTransparency = 0.1
potionFloatBtn.TextColor3 = Color3.fromRGB(210,210,210)
potionFloatBtn.Text = "POTION"
potionFloatBtn.Font = Enum.Font.GothamBold
potionFloatBtn.TextSize = 11
potionFloatBtn.BorderSizePixel = 0
potionFloatBtn.Parent = potionFloatGui
local pfc = Instance.new("UICorner") pfc.CornerRadius = UDim.new(0,10) pfc.Parent = potionFloatBtn
local pfs = Instance.new("UIStroke") pfs.Color = Color3.fromRGB(50,50,80) pfs.Thickness = 1 pfs.Parent = potionFloatBtn

K.potionItem = K.ctlWire(potionFloatBtn, potionFloatGui, {onTap = function()
    local list = enabledPotionTypes(false)
    if #list == 0 then
        notify("Potions", "Pick a potion in the Potion tab first")
        return
    end
    throwPotions(list)
end})

LuaUI.newSection(PotionTab, "Auto Splash Potion")

LuaUI.createToggle(PotionTab, nil, "Show Potion Button", "Shows a floating button that throws all selected potions at once.", false, function(val)
    potionFloatGui.Enabled = val
end)

LuaUI.newSection(PotionTab, "Select Potions")

potionHost = newHost(PotionTab.UIElements.ContainerFrame)
potionHost.addTrigger({
    label = "Potions:", width = 200, order = 1, multi = true,
    values = {
        {text = "Speed",           value = "swiftness"},
        {text = "Strength",        value = "strength"},
        {text = "Fire Resistance", value = "fire_resistance"},
    },
    get = function() return potionEnabled end,
    set = function(v, on) potionEnabled[v] = on end,
})

LuaUI.newSection(PotionTab, "Auto Throw")

LuaUI.createToggle(PotionTab, nil, "Auto Throw", "Throws an enabled potion again the moment its effect runs out.", false, function(val)
    -- reset timers so it throws immediately on enable
    if val then
        for k in pairs(lastPotionThrow) do lastPotionThrow[k] = 0 end
    end
    -- store in a flag
    _G.ManeAutoPotion = val
end)

LuaUI.createButton(PotionTab, "Throw Now", function()
    task.spawn(function()
        local list = enabledPotionTypes(false)
        for _, potionType in ipairs(list) do lastPotionThrow[potionType] = 0 end
        throwPotions(list)
    end)
end, false, true, "Immediately throws all selected potions.", "flask")

K.XBOW_REACH = 4.5
K.XBOW_STEP_TICKS = 1
K.XBOW_FIRE_TICKS = 2
local xbowJob = nil

local function hotbarKindSlot(kind)
    return (findHotbarSlot(function(it)
        local def = Items.def(it)
        return def and def.kind == kind
    end))
end

local lastCartSlot = nil
local restocking = false

local function isCartStack(stack)
    if not stack then return false end
    local def = Items.def(stack)
    return def ~= nil and def.kind == "tntcart"
end

local function ensureCartStock(force)
    if restocking or xbowJob or potionBusy or not isAlive() then return end
    if not force and not lastCartSlot then return end
    if hotbarKindSlot("tntcart") then return end
    local invIndex = nil
    for k, item in pairs(Hands.inv.inventory) do
        if type(k) == "number" and isCartStack(item) then
            invIndex = k
            break
        end
    end
    if not invIndex then return end
    local targetSlot = lastCartSlot
    if not (targetSlot and Hands.inv.hotbar[targetSlot] == nil) then
        targetSlot = nil
        for i = 1, 9 do
            if Hands.inv.hotbar[i] == nil then
                targetSlot = i
                break
            end
        end
    end
    if not targetSlot then return end
    restocking = true
    local invSlot = invIndex + 10
    pcall(function()
        Net.send({a = "inv", op = "open"})
        task.wait(0.1)
        invClick(invSlot)
        if waitFor(function() return isCartStack(Hands.inv.cursor) end, 0.8) then
            invClick(targetSlot)
            waitFor(function() return isCartStack(Hands.inv.hotbar[targetSlot]) end, 0.8)
            if Hands.inv.cursor ~= nil then
                invClick(invSlot)
                waitFor(function() return Hands.inv.cursor == nil end, 0.8)
            end
        end
        Net.send({a = "inv", op = "close"})
        task.wait(0.1)
    end)
    restocking = false
end

K.restockClock = 0
track(RunService.Heartbeat:Connect(function(dt)
    K.restockClock = K.restockClock + dt
    if K.restockClock < 1 then return end
    K.restockClock = 0
    if lastCartSlot and not restocking then task.spawn(ensureCartStock, false) end
end))

local function xbowAimPoint(base, eye, filter)
    local delta = base - eye
    if delta.Magnitude < 1e-4 then return base end
    local hit = World.blockRay(eye, delta.Unit, 8, filter)
    return hit and hit.pos or base
end

-- the real TNT cart entity, found the way the game's own pickCart does: a Model with a CartId attribute under
-- World.folder.Carts, its pivot in studs, divided by Config.BLOCK for block units. Returns the middle of the cart box.
function K.findCart(near, maxDist)
    local folder = World.folder
    local carts = folder and folder:FindFirstChild("Carts")
    if not carts then return nil end
    local best, bestD = nil, maxDist
    for _, m in ipairs(carts:GetChildren()) do
        if m:IsA("Model") and m:GetAttribute("CartId") then
            local pos = m:GetPivot().Position / Config.BLOCK
            local d = (pos - near).Magnitude
            if d <= bestD then best, bestD = pos + Vector3.new(0, 0.35, 0), d end
        end
    end
    return best
end

-- is there fire in the block cell centred on cellCenter (block units)
function K.fireAt(cellCenter)
    local folder = World.folder
    local fire = folder and folder:FindFirstChild("Fire")
    if not fire then return false end
    for _, part in ipairs(fire:GetChildren()) do
        if part:IsA("BasePart") and (part.Position / Config.BLOCK - cellCenter).Magnitude < 0.3 then return true end
    end
    return false
end

function K.rayHitsBox(origin, dir, maxT, center, half)
    local tmin, tmax = 0, maxT
    for _, axis in ipairs({"X", "Y", "Z"}) do
        local o, d = origin[axis], dir[axis]
        local lo, hi = center[axis] - half, center[axis] + half
        if math.abs(d) < 1e-9 then
            if o < lo or o > hi then return false end
        else
            local t1, t2 = (lo - o) / d, (hi - o) / d
            if t1 > t2 then t1, t2 = t2, t1 end
            tmin = math.max(tmin, t1)
            tmax = math.min(tmax, t2)
            if tmin > tmax then return false end
        end
    end
    return true
end

-- aim point on the cart whose line from the eye crosses no fire cell and no solid block, the arrow cannot clip the fire
function K.cartAimPoint(eye, center)
    local cells = {}
    local fire = World.folder and World.folder:FindFirstChild("Fire")
    if fire then
        for _, part in ipairs(fire:GetChildren()) do
            if part:IsA("BasePart") then table.insert(cells, part.Position / Config.BLOCK) end
        end
    end
    -- the cart box is 0.98 wide and 0.7 tall; center is its middle, offsets are tried from the middle outwards
    local candidates = {center}
    for _, off in ipairs({
        {0, 0.3, 0}, {0.3, 0, 0}, {-0.3, 0, 0}, {0, 0, 0.3}, {0, 0, -0.3},
        {0.3, 0.3, 0}, {-0.3, 0.3, 0}, {0, 0.3, 0.3}, {0, 0.3, -0.3},
        {0.4, 0.2, 0.4}, {-0.4, 0.2, 0.4}, {0.4, 0.2, -0.4}, {-0.4, 0.2, -0.4},
        {0, -0.25, 0}, {0.4, 0, 0}, {-0.4, 0, 0}, {0, 0, 0.4}, {0, 0, -0.4},
    }) do
        table.insert(candidates, center + Vector3.new(off[1], off[2], off[3]))
    end
    for _, point in ipairs(candidates) do
        local delta = point - eye
        local dist = delta.Magnitude
        if dist > 1e-4 then
            local dir = delta.Unit
            local clear = true
            for _, cell in ipairs(cells) do
                if K.rayHitsBox(eye, dir, dist, cell, 0.5) then clear = false break end
            end
            if clear then
                local wall = World.blockRay(eye, dir, dist, {"Solid"})
                if not wall or wall.dist >= dist - 0.05 then return point end
            end
        end
    end
    return center
end

local function finishXbow(job)
    Input.setVirtual("use", false)
    if Hands.using and (Hands.using.kind == "crossbow" or Hands.using.kind == "bow") then pcall(Hands.stopUsing, false) end
    if u116_queue and Hands.inv.selected ~= job.prevSlot then u116_queue.select = job.prevSlot end
    xbowJob = nil
    task.delay(0.15, ensureCartStock)
end

local function onXbowTick(state)
    local job = xbowJob
    if not job then return end
    if not state or not isAlive() or not u116_queue then
        finishXbow(job)
        return
    end
    local tick = Controller.tickCount
    local step = job.steps[job.idx]
    local eye = Controller.eye()
    local function aimAt(point)
        local delta = point - eye
        if delta.Magnitude > 1e-4 then
            local unit = delta.Unit
            silentLook(math.atan2(-unit.X, -unit.Z), math.asin(math.clamp(unit.Y, -0.999, 0.999)))
        end
    end
    if eye then
        if step and step.kind == "use" then
            if step.rail then
                aimAt(xbowAimPoint(job.floor, eye, {"Solid"}))
            elseif step.fire then
                aimAt(K.fireClickPoint(eye, job.fireCell) or xbowAimPoint(job.fireFloor, eye, {"Solid"}))
            elseif step.cart then
                aimAt(xbowAimPoint(job.floor, eye, {"Solid", "Rails"}))
            else
                -- the crossbow shot: straight at the real TNT cart
                local cart = K.findCart(job.floor, 2.5)
                aimAt(cart and K.cartAimPoint(eye, cart) or (job.floor + Vector3.new(0, 0.35, 0)))
            end
        end
    end
    if tick < job.nextTick then return end
    if not step then
        finishXbow(job)
        return
    end
    if step.kind == "railcart" then
        K.placeRailCart(job.floorCell + Vector3.new(0, 1, 0), step.railSlot, step.cartSlot, true)
        job.idx = job.idx + 1
        job.nextTick = tick + K.XBOW_STEP_TICKS
        return
    end
    if step.kind == "use" and step.cart then
        local ready = false
        if eye then
            local delta = job.floor - eye
            if delta.Magnitude > 1e-4 then
                local rh = World.blockRay(eye, delta.Unit, 8, {"Solid", "Rails"})
                ready = rh ~= nil and rh.part ~= nil and rh.part:GetAttribute("Block") == "Rail"
            end
        end
        if not ready then
            job.waited = (job.waited or 0) + 1
            if job.waited > 20 then
                notify("Xbow Cart", "The rail did not place")
                finishXbow(job)
            end
            return
        end
    end
    if step.kind == "use" and job.fireFloor and not step.rail and not step.cart and not step.fire then
        -- the shot goes the tick the fire shows up, K.XBOW_FIRE_TICKS after the fire step is only the give-up time
        local seen = K.fireAt(job.fireFloor + Vector3.new(0, 0.5, 0)) or K.fireAt(job.fireFloor)
        if not seen and tick - (job.fireStepTick or tick) < K.XBOW_FIRE_TICKS then return end
    end
    if step.kind == "use" then
        if Hands.using then pcall(Hands.stopUsing, false) end
        if Hands.inv.selected ~= step.slot then u116_queue.select = step.slot end
        u116_queue.uses = (u116_queue.uses or 0) + 1
        job.idx = job.idx + 1
        job.waited = 0
        -- the fire needs a moment to appear before the shot goes, every other step keeps the delay from the slider
        if step.fire then job.fireStepTick = tick end
        job.nextTick = tick + K.XBOW_STEP_TICKS
    else
        local held = Hands.inv.hotbar[step.slot]
        if held and held.loaded then
            Input.setVirtual("use", false)
            job.charging = nil
            job.idx = job.idx + 1
            job.nextTick = tick + K.XBOW_STEP_TICKS
        elseif not job.charging then
            if Hands.using then pcall(Hands.stopUsing, false) end
            if Hands.inv.selected ~= step.slot then u116_queue.select = step.slot end
            job.charging = tick
            job.nextTick = tick + 1
        elseif tick - job.charging > 45 then
            Input.setVirtual("use", false)
            job.charging = nil
            job.idx = job.idx + 1
            job.nextTick = tick + K.XBOW_STEP_TICKS
        else
            Input.setVirtual("use", true)
        end
    end
end

table.insert(Controller.beforeTick, 4, onXbowTick)

-- Anti-Knockback | on while Cfg.AntiKB is set, or only for the length of an xbow cart job when Cfg.XbowAntiKB is set
function K.akActive()
    return Cfg.AntiKB or (Cfg.XbowAntiKB and xbowJob ~= nil)
end

-- hits reach the client as the net events "kb" and "kbSet", which the controller queues and applies to your own state.
-- Net.emit is looked up on the module table for every event, so wrapping it drops those two before they are queued.
-- "push" (wind charges, explosions) is left alone so your own boosts keep working.
do
    local originalEmit = Net.emit
    if type(originalEmit) == "function" then
        Net.emit = function(name, data)
            if (name == "kb" or name == "kbSet") and K.akActive() then return end
            if name == "proj" and K.instaOn then pcall(K.instaProj, data) end
            return originalEmit(name, data)
        end
        K.akRestore = function() Net.emit = originalEmit end
    else
        warn("[maneclient] anti-knockback: Net.emit not found, feature disabled")
    end
end

-- Cobweb button: one tap queues one cobweb under the nearest enemy, AUTO.web resolves it within about half a second
K.webGui, K.webBtn = makeFloatBtn("WEB", function()
    K.webOnce = true
    K.webOnceUntil = nil
end, -590)
K.webGui.Enabled = false
K.webBtn.TextSize = 12

-- Pearl Catching button: one tap runs the sequence once
K.catchGui, K.catchBtn = makeFloatBtn("CATCH", function()
    K.catchStart()
end, -670)
K.catchGui.Enabled = false
K.catchBtn.TextSize = 12

-- aim points tried on the cart, middle first
K.XBOW_AIM_OFFS = {
    {0, 0, 0}, {0, 0.3, 0}, {0.3, 0, 0}, {-0.3, 0, 0}, {0, 0, 0.3}, {0, 0, -0.3},
    {0.3, 0.3, 0}, {-0.3, 0.3, 0}, {0, 0.3, 0.3}, {0, 0.3, -0.3},
    {0.4, 0.2, 0.4}, {-0.4, 0.2, 0.4}, {0.4, 0.2, -0.4}, {-0.4, 0.2, -0.4},
    {0, -0.25, 0}, {0.4, 0, 0}, {-0.4, 0, 0}, {0, 0, 0.4}, {0, 0, -0.4},
}

-- a point on the top face of the floor block under the fire cell where the click from the eye really lands on that top face
-- (not on a neighbouring block's side, which puts the fire in the wrong cell)
function K.fireClickPoint(eye, floorCell)
    for _, off in ipairs({{0.5, 0.5}, {0.3, 0.5}, {0.7, 0.5}, {0.5, 0.3}, {0.5, 0.7}, {0.3, 0.3}, {0.7, 0.7}, {0.3, 0.7}, {0.7, 0.3}}) do
        local point = Vector3.new(floorCell.X + off[1], floorCell.Y + 1, floorCell.Z + off[2])
        local delta = point - eye
        local dist = delta.Magnitude
        if dist > 1e-4 and dist <= K.XBOW_REACH + 0.4 then
            local hit = World.blockRay(eye, delta.Unit, dist + 0.3, {"Solid"})
            if hit and hit.cell == floorCell and hit.normal.Y >= 0.5 then return hit.pos end
        end
    end
    return nil
end

-- fire cell for the xbow cart. Every placeable side (floor under it, nothing solid between it and the cart) is scored by how many
-- cart aim points still have a clear line from the eye past the fire cell box. Straight on or diagonal, the side with the
-- most clear lines wins, ties go to the player side.
function K.xbowPickSide(eye, hit, state)
    local cartCenter = Vector3.new(hit.cell.X + 0.5, hit.cell.Y + 1.35, hit.cell.Z + 0.5)
    local toPlayer = Vector3.new(state.pos.X - cartCenter.X, 0, state.pos.Z - cartCenter.Z)
    local playerSide
    if math.abs(toPlayer.X) >= math.abs(toPlayer.Z) then
        playerSide = Vector3.new(toPlayer.X >= 0 and 1 or -1, 0, 0)
    else
        playerSide = Vector3.new(0, 0, toPlayer.Z >= 0 and 1 or -1)
    end
    local best, bestScore = nil, -1
    for ci, cand in ipairs({playerSide, Vector3.new(1, 0, 0), Vector3.new(-1, 0, 0), Vector3.new(0, 0, 1), Vector3.new(0, 0, -1)}) do
        local fireCenter = Vector3.new(cartCenter.X + cand.X, hit.cell.Y + 1.5, cartCenter.Z + cand.Z)
        local ground = World.blockRay(fireCenter, Vector3.new(0, -1, 0), 1.2, {"Solid"})
        local wall = World.blockRay(Vector3.new(cartCenter.X, hit.cell.Y + 1.5, cartCenter.Z), cand, 0.9, {"Solid"})
        if ground and not wall and K.fireClickPoint(eye, hit.cell + cand) then
            local clear = 0
            for _, off in ipairs(K.XBOW_AIM_OFFS) do
                local point = cartCenter + Vector3.new(off[1], off[2], off[3])
                local delta = point - eye
                local dist = delta.Magnitude
                if dist > 1e-4 then
                    local dir = delta.Unit
                    if not K.rayHitsBox(eye, dir, dist, fireCenter, 0.5) then
                        local blocked = World.blockRay(eye, dir, dist, {"Solid"})
                        if not blocked or blocked.dist >= dist - 0.05 then clear = clear + 1 end
                    end
                end
            end
            -- the fire goes on the side facing you whenever that cell can be clicked; the other sides are only the fallback
            if ci == 1 and K.xbowFireFront then return cand end
            if clear > bestScore then best, bestScore = cand, clear end
        end
    end
    return best or playerSide
end

K.xbowFast = true
K.xbowFireFront = true

local function startXbowCart()
    if xbowJob or not isAlive() then return end
    local state = Controller.state
    local eye = Controller.eye()
    if not state or not eye then return end
    local hit = World.blockRay(eye, Controller.look(), K.XBOW_REACH, {"Solid"})
    if not hit or hit.normal.Y < 0.5 then
        notify("Xbow Cart", "Look at the floor within 4 blocks")
        return
    end
    if not hotbarKindSlot("tntcart") then ensureCartStock(true) end
    local railSlot = hotbarKindSlot("rail")
    local cartSlot = hotbarKindSlot("tntcart")
    local fireSlot = hotbarKindSlot("igniter")
    local bowSlot = hotbarKindSlot("crossbow")
    local missing = {}
    if not railSlot then table.insert(missing, "rail") end
    if not cartSlot then table.insert(missing, "TNT minecart") end
    if not fireSlot then table.insert(missing, "flint and steel") end
    if not bowSlot then table.insert(missing, "crossbow") end
    if #missing > 0 then
        notify("Xbow Cart", "Missing in hotbar: " .. table.concat(missing, ", "))
        return
    end
    if Hands.hasItem and not Hands.hasItem("arrow") then
        notify("Xbow Cart", "No arrows for the crossbow")
        return
    end
    local steps = {}
    local bow = Hands.inv.hotbar[bowSlot]
    if not (bow and bow.loaded) then table.insert(steps, {kind = "charge", slot = bowSlot}) end
    if K.xbowFast then
        table.insert(steps, {kind = "railcart", railSlot = railSlot, cartSlot = cartSlot})
    else
        table.insert(steps, {kind = "use", slot = railSlot, rail = true})
        table.insert(steps, {kind = "use", slot = cartSlot, cart = true})
    end
    table.insert(steps, {kind = "use", slot = fireSlot, fire = true})
    table.insert(steps, {kind = "use", slot = bowSlot})
    local side = K.xbowPickSide(eye, hit, state)
    lastCartSlot = cartSlot
    xbowJob = {
        steps = steps,
        idx = 1,
        nextTick = Controller.tickCount,
        prevSlot = Hands.inv.selected,
        floor = hit.pos,
        floorCell = hit.cell,
        fireCell = hit.cell + side,
        fireFloor = hit.cell + side + Vector3.new(0.5, 1, 0.5),
    }
end

-- Insta Cart | normal bow only, the crossbow is skipped. The server sends every arrow as a "proj" event with its pos, vel, g
-- and drag in studs per tick, and the FX module steps it as pos = pos + vel, vel = vel * drag - (0, g, 0). The same step is run
-- here until the segment hits a solid block, then the rail goes on the floor cell at that spot and the TNT minecart on the rail.
K.instaOn = false
K.INSTA_MAX_TICKS = 200
K.lastBowUse, K.lastXbowUse, K.instaLast = nil, nil, 0

-- which weapon the next arrow comes from: a bow is seen while it is drawn, a crossbow while it is held loaded
-- Arrow numbers the server sends with every arrow (speed per unit of bow power, gravity, drag). The first shot of a session teaches
-- them, from then on the landing spot is worked out at the moment the bow is released, before the server has answered.
K.arrowCal = {speedPerPower = 3 * Config.BLOCK, g = 0.05 * Config.BLOCK, drag = 0.99, learned = false}
K.bowDraw = nil
K.instaPending = nil

function K.instaWatch()
    local now = os.clock()
    local using = Hands.using
    if using and using.kind == "bow" then
        K.lastBowUse = now
        K.bowDraw = {start = using.start, slot = Hands.inv.selected}
    elseif K.bowDraw then
        local draw = K.bowDraw
        K.bowDraw = nil
        if Hands.inv.selected == draw.slot then
            local power = Combat.bowPower(Controller.tickCount - draw.start)
            if power >= 0.1 then
                K.lastBowPower = power
                K.lastBowRelease = now
                if K.instaOn then pcall(K.instaRelease, power) end
            end
        end
    end
    local held = Hands.inv and Hands.inv.hotbar and Hands.inv.hotbar[Hands.inv.selected]
    local def = held and Items.def(held)
    if def and def.kind == "crossbow" and (held.loaded or (using and using.kind == "crossbow")) then K.lastXbowUse = now end
end
table.insert(Controller.beforeTick, K.instaWatch)

function K.instaTrace(d)
    local B = Config.BLOCK
    local pos, vel, g, drag = d.pos, d.vel, d.g, d.drag
    for _ = 1, K.INSTA_MAX_TICKS do
        local nxt = pos + vel
        local delta = (nxt - pos) / B
        local dist = delta.Magnitude
        if dist > 1e-6 then
            local hit = World.blockRay(pos / B, delta.Unit, dist, {"Solid"})
            if hit then return hit end
        end
        pos = nxt
        vel = vel * drag - Vector3.new(0, g, 0)
        if pos.Y / B < -30 then return nil end
    end
    return nil
end

-- rail and cart in one go: each is a "use" packet carrying the rail cell, sent right after its select packet, so the cart does
-- not wait for the rail to show up on this client. The server reads them in order.
function K.placeRailCart(railCell, railSlot, cartSlot, keepSelection)
    local prev = Hands.inv.selected
    local look = Controller.look()
    local function useSlot(slot)
        local it = Hands.inv.hotbar[slot]
        if not it then return end
        if Hands.inv.selected ~= slot then Hands.select(slot) end
        Net.send({a = "use", hand = "main", look = look, item = it.id, cell = railCell})
    end
    if Hands.using then pcall(Hands.stopUsing, false) end
    useSlot(railSlot)
    useSlot(cartSlot)
    if not keepSelection and Hands.inv.selected ~= prev then Hands.select(prev) end
    lastCartSlot = cartSlot
end

function K.instaPlace(railCell)
    local railSlot = hotbarKindSlot("rail")
    local cartSlot = hotbarKindSlot("tntcart")
    if not railSlot or not cartSlot then
        notify("Insta Cart", "Missing in hotbar: " .. (not railSlot and "rail " or "") .. (not cartSlot and "TNT minecart" or ""))
        return
    end
    K.placeRailCart(railCell, railSlot, cartSlot, false)
    task.delay(0.15, ensureCartStock)
    -- the server decides reach, so check that the rail really showed up
    task.delay(0.6, function()
        local rh = World.blockRay(Vector3.new(railCell.X + 0.5, railCell.Y + 1.5, railCell.Z + 0.5), Vector3.new(0, -1, 0), 1.2, {"Solid", "Rails"})
        if not (rh and rh.part and rh.part:GetAttribute("Block") == "Rail") then
            notify("Insta Cart", "Rail did not appear at the landing spot, it may be out of the server's placement reach")
        end
    end)
end

-- the rail cell for an arrow landing: on top of the block it hit, or on the floor below a wall it hit
function K.instaRailCell(hit)
    local floorCell
    if hit.normal.Y >= 0.5 then
        floorCell = hit.cell
    else
        local fh = World.blockRay(hit.pos + hit.normal * 0.1, Vector3.new(0, -1, 0), 6, {"Solid"})
        if not fh or fh.normal.Y < 0.5 then return nil end
        floorCell = fh.cell
    end
    return floorCell + Vector3.new(0, 1, 0)
end

-- bow released: aim and power are known right now, the arrow's speed, gravity and drag are the learned ones
function K.instaRelease(power)
    local cal = K.arrowCal
    if not cal.learned or not isAlive() or xbowJob then return end
    local eye = Controller.eye()
    if not eye then return end
    local B = Config.BLOCK
    local hit = K.instaTrace({pos = eye * B, vel = Controller.look() * (cal.speedPerPower * power), g = cal.g, drag = cal.drag})
    local cell = hit and K.instaRailCell(hit)
    if not cell then return end
    K.instaPending = {cell = cell, at = os.clock()}
    K.instaLast = os.clock()
    K.instaPlace(cell)
end

-- the server's real arrow data: exact landing. If the release-time cart is already on that cell nothing more happens.
function K.instaRun(d)
    local hit = K.instaTrace(d)
    local cell = hit and K.instaRailCell(hit)
    if not cell then return end
    local pending = K.instaPending
    K.instaPending = nil
    if pending and os.clock() - pending.at < 3 then
        if pending.cell == cell then return end
        notify("Insta Cart", "Release guess was off, cart moved to the exact landing spot")
    end
    K.instaPlace(cell)
end

function K.instaProj(d)
    if type(d) ~= "table" or d.kind ~= "arrow" or d.owner ~= LP.UserId then return end
    if not (d.pos and d.vel and d.g and d.drag) then return end
    if not isAlive() or xbowJob then return end
    local now = os.clock()
    local bowAt, xAt = K.lastBowUse, K.lastXbowUse
    if not bowAt or now - bowAt > 1.5 or (xAt and xAt > bowAt) then return end
    -- learn the arrow numbers from this shot
    if K.lastBowPower and K.lastBowPower > 0.2 and now - (K.lastBowRelease or 0) < 1.5 then
        K.arrowCal.speedPerPower = d.vel.Magnitude / K.lastBowPower
        K.arrowCal.g, K.arrowCal.drag = d.g, d.drag
        K.arrowCal.learned = true
    end
    if K.instaPending and now - K.instaPending.at < 3 then
        task.spawn(K.instaRun, d)
        return
    end
    if now - K.instaLast < 0.4 then return end
    K.instaLast = now
    task.spawn(K.instaRun, d)
end

-- Freecam and Freelook | both ride the game's own Controller.cameraOverride(cf, dt) hook, which is only set while one of them is on.
-- Input.takeLook is wrapped so the mouse and touch look goes into K.cam.yaw/pitch and never reaches Controller.yaw/pitch, and
-- Controller.frozen stops the pad look, so the body keeps its facing, its aim and its attack direction.
-- Freelook: camera turns on its own, the body stays as it is. Freecam: the camera flies (movement keys or the thumbstick, jump
-- is up, sneak is down) and the body stands still: Input.isDown for the movement actions reads false and Input.stick/padMove read zero.
K.cam = {mode = nil, dLook = Vector2.new(0, 0), yaw = 0, pitch = 0, pos = nil, ready = false, syncing = false}
K.CAM_BLOCK = {forward = true, back = true, left = true, right = true, jump = true, sneak = true, sprint = true}
K.FC_SPEED = 40

function K.camInstall()
    local c = K.cam
    if c.installed then return end
    c.installed = true
    local origDown, origTake = Input.isDown, Input.takeLook
    c.origDown = origDown
    Input.isDown = function(action, ...)
        if c.mode == "cam" and K.CAM_BLOCK[action] then return false end
        return origDown(action, ...)
    end
    Input.takeLook = function(...)
        local v = origTake(...)
        if c.mode then
            c.dLook = c.dLook + v
            return Vector2.new(0, 0)
        end
        return v
    end
    K.camRestore = function()
        if K.cam.mode then K.camStop() end
        Input.isDown = origDown
        Input.takeLook = origTake
        c.installed = false
    end
end

-- Input.stick and Input.padMove are plain fields the touch and pad code keep writing. While Freecam is on they are moved out of the
-- table: the game reads zero, the real values land in proxy.real for the camera to use.
function K.camProxyOn()
    local c = K.cam
    if c.proxy then return end
    local oldMt = getmetatable(Input)
    local real = {stick = rawget(Input, "stick") or Vector2.new(0, 0), padMove = rawget(Input, "padMove") or Vector2.new(0, 0)}
    local mt = {}
    mt.__index = function(t, key)
        if key == "stick" or key == "padMove" then return Vector2.new(0, 0) end
        local old = oldMt and oldMt.__index
        if type(old) == "function" then return old(t, key) end
        if type(old) == "table" then return old[key] end
        return nil
    end
    mt.__newindex = function(t, key, value)
        if key == "stick" or key == "padMove" then real[key] = value return end
        local old = oldMt and oldMt.__newindex
        if type(old) == "function" then return old(t, key, value) end
        rawset(t, key, value)
    end
    rawset(Input, "stick", nil)
    rawset(Input, "padMove", nil)
    if pcall(setmetatable, Input, mt) then
        c.proxy = {real = real, oldMt = oldMt}
    else
        rawset(Input, "stick", real.stick)
        rawset(Input, "padMove", real.padMove)
    end
end

function K.camProxyOff()
    local c = K.cam
    local px = c.proxy
    if not px then return end
    pcall(setmetatable, Input, px.oldMt)
    rawset(Input, "stick", px.real.stick)
    rawset(Input, "padMove", px.real.padMove)
    c.proxy = nil
end

function K.camOverride(cf, dt)
    local c = K.cam
    if not c.mode then return cf end
    local okS, GS = pcall(resolveModule, Client, "Core.Settings")
    local opt = okS and GS and GS.options or {}
    local sens = (opt.sensitivity or 100) / 100
    local inv = opt.invertMouse and -1 or 1
    local d = c.dLook
    c.dLook = Vector2.new(0, 0)
    local k = 0.004886921905584123 * sens
    c.yaw = c.yaw - d.X * k
    c.pitch = c.pitch - d.Y * k * inv
    -- desktop mouse: the game reads GetMouseDelta itself in updateLook, which Controller.frozen skips, so it is read here
    local lastType = K.UIS:GetLastInputType()
    if not Input.mouseFree and lastType ~= Enum.UserInputType.Touch and lastType.Name:sub(1, 7) ~= "Gamepad" then
        local md = K.UIS:GetMouseDelta()
        if md.Magnitude > 0 then
            local base = sens * 0.6 / 2 + 0.2
            local km = math.rad(base * base * base * 8 * 0.15)
            c.yaw = c.yaw - md.X * km
            c.pitch = c.pitch - md.Y * km * inv
        end
    end
    local pl = Input.enabled and Input.padLook or nil
    if pl and pl.Magnitude > 0 then
        local kp = 4.537856055185257 * sens * dt
        c.yaw = c.yaw - pl.X * kp
        c.pitch = c.pitch + pl.Y * kp * inv
    end
    c.pitch = math.clamp(c.pitch, -1.5707963267948966, 1.5707963267948966)
    local B = Config.BLOCK

    if c.mode == "look" then
        local persp = Controller.perspective or 0
        if persp == 0 then
            return CFrame.new(cf.Position) * CFrame.fromEulerAnglesYXZ(c.pitch, c.yaw, 0)
        end
        local eye = Controller.eye()
        if not eye then return cf end
        local rot = CFrame.fromEulerAnglesYXZ(c.pitch, c.yaw, 0)
        local dir = persp == 1 and -rot.LookVector or rot.LookVector
        local dist = 4
        local hit = World.blockRay(eye, dir, dist, {"Solid"})
        if hit then dist = math.max(0.5, hit.dist - 0.1) end
        local faceRot = persp == 1 and rot or CFrame.fromEulerAnglesYXZ(-c.pitch, c.yaw + math.pi, 0)
        return CFrame.new((eye + dir * dist) * B) * faceRot
    end

    -- freecam
    if not c.pos then c.pos = cf.Position end
    local rot = CFrame.fromEulerAnglesYXZ(c.pitch, c.yaw, 0)
    local down = c.origDown
    local f = (down("forward") and 1 or 0) - (down("back") and 1 or 0)
    local r = (down("right") and 1 or 0) - (down("left") and 1 or 0)
    local u = (down("jump") and 1 or 0) - (down("sneak") and 1 or 0)
    local stick = c.proxy and c.proxy.real.stick or Vector2.new(0, 0)
    if stick.Magnitude <= 0.08 and c.proxy then stick = c.proxy.real.padMove or stick end
    if stick.Magnitude > 0.08 then f = stick.Y; r = stick.X end
    if Input.enabled == false then f, r, u = 0, 0, 0 end
    local move = rot.LookVector * f + rot.RightVector * r + Vector3.new(0, 1, 0) * u
    c.pos = c.pos + move * (K.FC_SPEED * dt)
    return CFrame.new(c.pos) * rot
end

function K.camStop()
    local c = K.cam
    if not c.mode then return end
    if c.mode == "cam" then K.camProxyOff() end
    Controller.cameraOverride = c.prevOverride
    Controller.frozen = c.prevFrozen
    c.mode = nil
end

function K.camSync()
    local c = K.cam
    c.syncing = true
    if K.fcToggle then pcall(function() K.fcToggle:Set(c.mode == "cam") end) end
    if K.flToggle then pcall(function() K.flToggle:Set(c.mode == "look") end) end
    c.syncing = false
end

function K.camSet(mode)
    local c = K.cam
    if c.mode == mode then return end
    if c.mode then K.camStop() end
    if mode then
        if not Controller.state then
            notify("Camera", "Spawn in first")
            K.camSync()
            return
        end
        K.camInstall()
        c.yaw, c.pitch = Controller.yaw, Controller.pitch
        c.pos = nil
        c.dLook = Vector2.new(0, 0)
        c.prevFrozen = Controller.frozen
        c.prevOverride = Controller.cameraOverride
        Controller.frozen = true
        Controller.cameraOverride = K.camOverride
        c.mode = mode
        if mode == "cam" then K.camProxyOn() end
    end
    K.camSync()
end

track(RunService.Heartbeat:Connect(function()
    if K.cam.mode and not Controller.state then K.camSet(nil) end
end))

-- Fix Game Chat | the game draws its own chat (GameChat gui + the Chat module) over Roblox's TextChatService. This resets every state
-- that leaves it dead: Roblox's own windows back on, the chat hidden by flag or by the chatVisible option, an input box that stays
-- open with the controls locked, an orphaned or unparented gui. It ends with a line so the message list rebuilds.
function K.chatFix()
    local fixed, problems = {}, {}
    local okC, Chat = pcall(resolveModule, Client, "UI.InGame.Chat")
    if not okC or type(Chat) ~= "table" then
        notify("Fix Game Chat", "The chat module could not be loaded")
        return
    end
    local okS, GS = pcall(resolveModule, Client, "Core.Settings")
    local TCS = game:GetService("TextChatService")
    local playerGui = LP:FindFirstChildOfClass("PlayerGui")

    for _, name in ipairs({"ChatWindowConfiguration", "ChatInputBarConfiguration"}) do
        local cfg = TCS:FindFirstChild(name)
        if cfg and cfg.Enabled then
            cfg.Enabled = false
            table.insert(fixed, "Roblox's own chat window turned off again")
        end
    end
    if Chat.hidden then
        Chat.hidden = false
        table.insert(fixed, "chat unhidden")
    end
    if okS and GS and GS.options and GS.options.chatVisible == false then
        GS.options.chatVisible = true
        table.insert(fixed, "chat visibility option turned on")
    end

    local gui = playerGui and playerGui:FindFirstChild("GameChat", true)
    if Chat.open then
        pcall(Chat.close)
        table.insert(fixed, "stuck input box closed, controls released")
    elseif gui then
        for _, box in ipairs(gui:GetDescendants()) do
            if box:IsA("TextBox") and box:IsFocused() then
                box:ReleaseFocus()
                table.insert(fixed, "stuck text focus released")
            end
        end
        local input = gui:FindFirstChild("Input", true)
        if input and input:IsA("GuiObject") and input.Visible then
            input.Visible = false
            table.insert(fixed, "orphaned input bar hidden")
        end
    end
    if not gui then
        table.insert(problems, "the GameChat gui is gone, rejoining is the only fix")
    else
        if playerGui and gui.Parent ~= playerGui and not gui:IsDescendantOf(playerGui) then
            gui.Parent = playerGui
            table.insert(fixed, "chat gui put back")
        end
        gui.Enabled = true
    end

    local channels = TCS:FindFirstChild("TextChannels")
    local general = channels and channels:FindFirstChild("RBXGeneral")
    if not general then
        table.insert(problems, "the RBXGeneral channel does not exist, sending cannot work")
    else
        local src = general:FindFirstChild(LP.Name)
        if src and src.CanSend == false then
            table.insert(problems, "Roblox is not letting your account send messages")
        end
    end

    pcall(Chat.add, "Chat reset by ManeClient", Color3.fromRGB(170, 170, 170))
    local msg
    if #fixed > 0 then msg = "Fixed: " .. table.concat(fixed, ", ") else msg = "Nothing was broken on the client side" end
    if #problems > 0 then msg = msg .. ". Still wrong: " .. table.concat(problems, ", ") end
    notify("Fix Game Chat", msg)
end

local xbowBtn
xbowGui, xbowBtn = makeFloatBtn("XBOW CART", startXbowCart, -350)
xbowGui.Enabled = false
xbowBtn.TextSize = 11
xbowBtn.TextWrapped = true

local TT = {busy = false, last = -100}

local function isTotemStack(stack)
    if not stack then return false end
    local def = Items.def(stack)
    return def ~= nil and def.kind == "totem"
end

local function onTotemTick(state)
    if not Cfg.AutoTotem or not state or not isAlive() or not u116_queue or TT.busy then return end
    if isTotemStack(Hands.inv.offhand) then return end
    local tick = Controller.tickCount
    if tick - TT.last < 5 then return end
    if u116_queue.select or u116_queue.swaps > 0 or u116_queue.attacks > 0 or u116_queue.uses > 0 then return end
    local slot = hotbarKindSlot("totem")
    if slot then
        local prev = Hands.inv.selected
        if prev ~= slot then
            u116_queue.select = slot
            pendingRestoreSlot = prev
            pendingRestoreTick = tick + 1
        end
        u116_queue.swaps = u116_queue.swaps + 1
        TT.last = tick
        return
    end
    local invIndex = nil
    for k, item in pairs(Hands.inv.inventory) do
        if type(k) == "number" and isTotemStack(item) then
            invIndex = k
            break
        end
    end
    if not invIndex or potionBusy or restocking then return end
    TT.last = tick
    TT.busy = true
    task.spawn(function()
        pcall(function()
            local invSlot = invIndex + 10
            Net.send({a = "inv", op = "open"})
            task.wait(0.1)
            invClick(invSlot)
            if waitFor(function() return isTotemStack(Hands.inv.cursor) end, 0.8) then
                invClick(10)
                waitFor(function() return isTotemStack(Hands.inv.offhand) end, 0.8)
                if Hands.inv.cursor ~= nil then
                    invClick(invSlot)
                    waitFor(function() return Hands.inv.cursor == nil end, 0.8)
                end
            end
            Net.send({a = "inv", op = "close"})
            task.wait(0.1)
        end)
        TT.busy = false
    end)
end

table.insert(Controller.beforeTick, 5, onTotemTick)

local AUTO = {
    gappleHp = 10,
    pearlHp = 6,
    webRange = 4.3,
    ga = {phase = 0, prev = nil, start = 0, last = -1000},
    pearlLast = -1000,
}

function AUTO.busy()
    return u116_queue.select ~= nil or u116_queue.swaps > 0 or u116_queue.attacks > 0 or u116_queue.uses > 0
end

function AUTO.slotById(id)
    return (findHotbarSlot(function(it) return it.id == id end))
end

function AUTO.nearest(state, radius)
    local best, bestD = nil, radius
    for _, t in ipairs(World.targets()) do
        local d = (t.feet - state.pos).Magnitude
        if d <= bestD then best, bestD = t, d end
    end
    return best, bestD
end

function AUTO.pearl(state)
    if not Cfg.AutoPearl or not state or not isAlive() or not u116_queue then return end
    local tick = Controller.tickCount
    if tick - AUTO.pearlLast < 30 or AUTO.busy() then return end
    local hp = LP.Character and LP.Character:GetAttribute("Health")
    if type(hp) ~= "number" or hp > AUTO.pearlHp then return end
    local enemy = AUTO.nearest(state, 10)
    if not enemy then return end
    local slot = AUTO.slotById("ender_pearl")
    if not slot or (Hands.cooldownFraction("ender_pearl") or 0) > 0 then return end
    local eye = Controller.eye()
    if not eye then return end
    local away = Vector3.new(state.pos.X - enemy.feet.X, 0, state.pos.Z - enemy.feet.Z)
    if away.Magnitude < 1e-3 then away = Vector3.new(1, 0, 0) end
    away = away.Unit
    local bestYaw, bestClear = nil, nil
    for _, off in ipairs({0, 35, -35, 70, -70}) do
        local a = math.rad(off)
        local d = Vector3.new(away.X * math.cos(a) - away.Z * math.sin(a), 0, away.X * math.sin(a) + away.Z * math.cos(a))
        local hit = World.blockRay(eye, (d + Vector3.new(0, 0.45, 0)).Unit, 40, {"Solid"})
        local clear = hit and hit.dist or 40
        if not bestClear or clear > bestClear then
            bestClear = clear
            bestYaw = math.atan2(-d.X, -d.Z)
        end
    end
    local prev = Hands.inv.selected
    if prev ~= slot then
        u116_queue.select = slot
        pendingRestoreSlot = prev
        pendingRestoreTick = tick + 1
    end
    silentLook(bestYaw, math.rad(25))
    u116_queue.uses = u116_queue.uses + 1
    AUTO.pearlLast = tick
end

function AUTO.gapple(state)
    local ga = AUTO.ga
    if not state or not isAlive() or not u116_queue then return end
    local tick = Controller.tickCount
    if ga.phase == 1 then
        Input.setVirtual("use", true)
        ga.phase = 2
        return
    end
    if ga.phase == 2 then
        if (Hands.using == nil and tick - ga.start > 8) or tick - ga.start > 70 then
            Input.setVirtual("use", false)
            if ga.prev and Hands.inv.selected ~= ga.prev then u116_queue.select = ga.prev end
            ga.phase = 0
            ga.last = tick
        end
        return
    end
    if not Cfg.SmartGapple or tick - ga.last < 40 or AUTO.busy() or Hands.using then return end
    local char = LP.Character
    local hp = char and char:GetAttribute("Health")
    local absorb = (char and char:GetAttribute("Absorption")) or 0
    if type(hp) ~= "number" or hp > AUTO.gappleHp or absorb >= 3 then return end
    local enemy = AUTO.nearest(state, 20)
    if not enemy and hp > 6 then return end
    local slot
    if hp <= 6 then
        slot = AUTO.slotById("enchanted_golden_apple") or AUTO.slotById("golden_apple")
    else
        slot = AUTO.slotById("golden_apple") or AUTO.slotById("enchanted_golden_apple")
    end
    if not slot then return end
    ga.prev = Hands.inv.selected
    if ga.prev ~= slot then u116_queue.select = slot end
    ga.phase = 1
    ga.start = tick
end

-- one placement attempt, returns true when a cobweb use was queued
function AUTO.webTry(state)
    if not state or not isAlive() or not u116_queue or AUTO.busy() then return end
    local eye = Controller.eye()
    if not eye then return end
    local slot = AUTO.slotById("cobweb")
    if not slot then return end
    local tick = Controller.tickCount
    local best, bestD = nil, AUTO.webRange
    for _, t in ipairs(World.targets()) do
        local d = (t.feet - state.pos).Magnitude
        if d <= bestD then best, bestD = t, d end
    end
    if not best then return end
    local delta = Vector3.new(best.feet.X, best.feet.Y - 0.05, best.feet.Z) - eye
    if delta.Magnitude < 1e-4 then return end
    local hit = World.blockRay(eye, delta.Unit, 4.5, {"Solid"})
    if not hit or hit.normal.Y < 0.5 then return end
    if math.abs(hit.pos.X - best.feet.X) > 0.9 or math.abs(hit.pos.Z - best.feet.Z) > 0.9 then return end
    local prev = Hands.inv.selected
    if prev ~= slot then
        u116_queue.select = slot
        pendingRestoreSlot = prev
        pendingRestoreTick = tick + 1
    end
    local look = (hit.pos - eye).Unit
    silentLook(math.atan2(-look.X, -look.Z), math.asin(math.clamp(look.Y, -0.999, 0.999)))
    u116_queue.uses = u116_queue.uses + 1
    return true
end

-- Cfg.AutoCobweb keeps the old always-on behaviour, K.webOnce is the WEB button: one tap, one cobweb at the nearest enemy
function AUTO.web(state)
    local once = K.webOnce
    if not (Cfg.AutoCobweb or once) then return end
    if once and not K.webOnceUntil then K.webOnceUntil = Controller.tickCount + 10 end
    local placed = AUTO.webTry(state)
    if once then
        if placed then
            K.webOnce, K.webOnceUntil = nil, nil
        elseif Controller.tickCount >= K.webOnceUntil then
            K.webOnce, K.webOnceUntil = nil, nil
            if K.notifyFn then K.notifyFn("Cobweb", "No enemy within range, or no cobweb in the hotbar") end
        end
    end
end

-- Pearl Catching | silent aim straight up, pearl first, then a wind charge K.catchTicks later.
-- Tick-exact: the wind charge is selected in the gap tick and thrown on tick (pearl throw + K.catchTicks). Both cooldowns are
-- checked before the pearl leaves the hand, every throw is checked against its item cooldown and retried, a busy queue waits
-- instead of cancelling.
K.catchTicks = 2
K.CATCH_TIMEOUT = 3
K.CATCH_RETRIES = 2
K.catchJob = nil

function K.catchStart()
    if K.catchJob then return end
    K.catchJob = {stage = "pearl", started = os.clock(), tries = 0, prev = nil, throwTick = 0, windTick = 0}
end

function K.catchFinish(job, msg)
    if job.prev and u116_queue then
        pendingRestoreSlot = job.prev
        pendingRestoreTick = Controller.tickCount + 1
    end
    K.catchJob = nil
    if msg and K.notifyFn then K.notifyFn("Pearl Catching", msg) end
end

function AUTO.catch(state)
    local job = K.catchJob
    if not job then return end
    if not state or not isAlive() or not u116_queue then
        K.catchJob = nil
        return
    end
    if os.clock() - job.started > K.CATCH_TIMEOUT then
        K.catchFinish(job, "Timed out, sequence cancelled")
        return
    end
    local tick = Controller.tickCount
    local pearlSlot = AUTO.slotById("ender_pearl")
    local windSlot = AUTO.slotById("wind_charge")
    if not pearlSlot or not windSlot then
        K.catchFinish(job, "Hotbar needs ender_pearl and wind_charge")
        return
    end

    if job.stage == "pearl" then
        if job.prev == nil then
            if (Hands.cooldownFraction("ender_pearl") or 0) > 0 or (Hands.cooldownFraction("wind_charge") or 0) > 0 then
                K.catchFinish(job, "ender_pearl or wind_charge is on cooldown")
                return
            end
            job.prev = Hands.inv.selected
        end
        if AUTO.busy() then return end
        if Hands.inv.selected ~= pearlSlot then
            u116_queue.select = pearlSlot
            return
        end
        silentLook(Controller.yaw, math.rad(89))
        u116_queue.uses = u116_queue.uses + 1
        job.throwTick = tick
        job.stage = "pearlCheck"
    end

    if job.stage == "pearlCheck" then
        if tick <= job.throwTick then return end
        if (Hands.cooldownFraction("ender_pearl") or 0) > 0 then
            job.tries = 0
            job.stage = "wind"
        else
            job.tries = job.tries + 1
            if job.tries > K.CATCH_RETRIES then
                K.catchFinish(job, "Pearl throw did not register")
                return
            end
            job.stage = "pearl"
            return
        end
    end

    if job.stage == "wind" then
        if AUTO.busy() then return end
        if Hands.inv.selected ~= windSlot then
            u116_queue.select = windSlot
            return
        end
        if tick < job.throwTick + K.catchTicks then return end
        silentLook(Controller.yaw, math.rad(89))
        u116_queue.uses = u116_queue.uses + 1
        job.windTick = tick
        job.stage = "windCheck"
        return
    end

    if job.stage == "windCheck" then
        if tick <= job.windTick then return end
        if (Hands.cooldownFraction("wind_charge") or 0) > 0 then
            K.catchFinish(job, nil)
            return
        end
        job.tries = job.tries + 1
        if job.tries > K.CATCH_RETRIES then
            K.catchFinish(job, "Wind charge throw did not register")
            return
        end
        job.stage = "wind"
    end
end

-- Breach Swap | your own attack tap arms it. After the delay from the scale (5 is 0.5s, 10 is about 4s, never under 0.2s)
-- and only while you are in the air, a jump is enough and no height is needed, it hits with the Breach mace, then swaps to
-- the sword and lands a crit.
K.breachScale = 5
K.breachJob = nil

function K.breachDelay()
    return math.max(0.2, 0.5 * 2 ^ ((K.breachScale - 5) * 0.6))
end

-- runs first in every tick, so an attack already queued at that point is your own tap
function K.breachArm(state)
    if not Cfg.BreachSwap or K.breachJob or not u116_queue then return end
    if (u116_queue.attacks or 0) <= 0 then return end
    K.breachJob = {stage = "wait", at = os.clock() + K.breachDelay(), started = os.clock()}
end

function K.breachTick(state)
    local job = K.breachJob
    if not job then return end
    if os.clock() - job.started > 12 then K.breachJob = nil return end
    if os.clock() < job.at then return end
    if not state or not isAlive() or not u116_queue or AUTO.busy() then return end
    local eye = Controller.eye()
    if not eye then K.breachJob = nil return end

    if job.stage == "wait" then
        if state.onGround then K.breachJob = nil return end
        local maceSlot = K.breachMaceSlot()
        local target = getClosestTarget(Config.REACH, 360)
        if not maceSlot or not target then K.breachJob = nil return end
        local _, aimYaw, aimPitch = getBestAimPointAndAngles(eye, target)
        if Hands.inv.selected ~= maceSlot then u116_queue.select = maceSlot end
        silentLook(aimYaw, aimPitch)
        u116_queue.attacks = 1
        if u224_targets then
            table.clear(u224_targets)
            table.insert(u224_targets, {look = Controller.look(), target = target})
        end
        job.stage = "sword"
        job.at = os.clock() + 0.05
        job.id = target.id
        return
    end

    local swordSlot = K.slotForId(Cfg.AuraWeapon) or getBestSwordSlot()
    local target = nil
    for _, t in ipairs(World.targets()) do
        if t.id == job.id then target = t break end
    end
    K.breachJob = nil
    if not swordSlot or not target then return end
    local _, aimYaw, aimPitch = getBestAimPointAndAngles(eye, target)
    if Hands.inv.selected ~= swordSlot then u116_queue.select = swordSlot end
    K.critSpoof(state)
    silentLook(aimYaw, aimPitch)
    u116_queue.attacks = 1
    if u224_targets then
        table.clear(u224_targets)
        table.insert(u224_targets, {look = Controller.look(), target = target})
    end
end

-- Auto Escape Cobweb | stuck in a web: find a water bucket, park it on the hotbar if it is in the inventory, aim at your
-- own feet and place the water in the cell with the web
K.escapeLast = -100
K.escapeBusy = false

function K.findPhysics()
    local function isPhysics(m)
        return type(m) == "table" and type(rawget(m, "webAt")) == "function" and type(rawget(m, "knockbackVelocity")) == "function"
    end
    if getloadedmodules then
        for _, inst in ipairs(getloadedmodules()) do
            local ok, m = pcall(require, inst)
            if ok and isPhysics(m) then return m end
        end
    end
    for _, inst in ipairs(Shared:GetDescendants()) do
        if inst:IsA("ModuleScript") then
            local ok, m = pcall(require, inst)
            if ok and isPhysics(m) then return m end
        end
    end
    return nil
end
K.physics = K.findPhysics()
if not K.physics then warn("[maneclient] auto escape cobweb: physics module not found, feature disabled") end

function K.fetchItemToHotbar(itemId)
    if K.escapeBusy then return end
    K.escapeBusy = true
    task.spawn(function()
        pcall(function()
            local invIndex = nil
            for k, item in pairs(Hands.inv.inventory) do
                if type(k) == "number" and item and item.id == itemId then invIndex = k break end
            end
            if not invIndex then
                if K.notifyFn then K.notifyFn("Auto Escape Cobweb", "No " .. itemId .. " in the inventory") end
                return
            end
            local targets = pickParkingSlots(1, {}, Hands.inv.selected)
            local hb = targets[1]
            if not hb then return end
            Net.send({a = "inv", op = "open"})
            task.wait(0.08)
            Net.send({a = "inv", op = "key", slot = invIndex + 10, target = hb})
            waitFor(function()
                local st = Hands.inv.hotbar[hb]
                return st ~= nil and st.id == itemId
            end, 1.0)
            Net.send({a = "inv", op = "close"})
        end)
        K.escapeBusy = false
    end)
end

-- water does not break the cobweb, so the way out is a pearl to a nearby spot that has no web
function AUTO.escape(state)
    if not Cfg.AutoEscapeWeb or not K.physics or not state or not isAlive() or not u116_queue then return end
    if K.escapeBusy or AUTO.busy() then return end
    local tick = Controller.tickCount
    if tick - K.escapeLast < 10 then return end
    local inWeb = K.physics.webAt(state.pos) or K.physics.webAt(state.pos + Vector3.new(0, 0.9, 0))
    if not inWeb then return end
    local slot = AUTO.slotById("ender_pearl")
    if not slot then
        K.escapeLast = tick
        K.fetchItemToHotbar("ender_pearl")
        return
    end
    if (Hands.cooldownFraction("ender_pearl") or 0) > 0 then return end
    local eye = Controller.eye()
    if not eye then return end
    -- eight directions: the spot 6 blocks out must not be a web, and the line to it must be open; the longest open line wins
    local bestYaw, bestClear = nil, nil
    for step = 0, 7 do
        local a = math.rad(step * 45)
        local d = Vector3.new(math.cos(a), 0, math.sin(a))
        local spot = state.pos + d * 6
        if not K.physics.webAt(spot) and not K.physics.webAt(spot + Vector3.new(0, 0.9, 0)) then
            local hit = World.blockRay(eye, (d + Vector3.new(0, 0.3, 0)).Unit, 30, {"Solid"})
            local clear = hit and hit.dist or 30
            if clear >= 8 and (not bestClear or clear > bestClear) then
                bestClear = clear
                bestYaw = math.atan2(-d.X, -d.Z)
            end
        end
    end
    if not bestYaw then
        K.escapeLast = tick
        if K.notifyFn then K.notifyFn("Auto Escape Cobweb", "No open web-free spot to pearl to") end
        return
    end
    local prev = Hands.inv.selected
    if prev ~= slot then
        u116_queue.select = slot
        pendingRestoreSlot = prev
        pendingRestoreTick = tick + 1
    end
    silentLook(bestYaw, math.rad(20))
    u116_queue.uses = u116_queue.uses + 1
    K.escapeLast = tick
end

table.insert(Controller.beforeTick, 6, AUTO.pearl)
table.insert(Controller.beforeTick, 7, AUTO.gapple)
table.insert(Controller.beforeTick, 8, AUTO.web)
table.insert(Controller.beforeTick, 9, AUTO.catch)
table.insert(Controller.beforeTick, 9, K.breachTick)
table.insert(Controller.beforeTick, 1, K.breachArm)
table.insert(Controller.beforeTick, 9, K.potionAimTick)
table.insert(Controller.beforeTick, 9, AUTO.escape)

local AURA = {}

function AURA.pick(eye)
    local best, bestScore = nil, nil
    local reach = Config.REACH
    for _, t in ipairs(World.targets()) do
        local aimDir = getBestAimPointAndAngles(eye, t)
        local hitDist = World.rayBox(eye, aimDir, t.feet, t.height, 0, t.width)
        if hitDist and hitDist <= reach then
            local wall = World.blockRay(eye, aimDir, hitDist, {"Solid"})
            if not wall or wall.dist >= hitDist then
                local hp = t.model and t.model:GetAttribute("Health")
                local score = (type(hp) == "number" and hp or 20) * 100 + hitDist
                if not bestScore or score < bestScore then best, bestScore = t, score end
            end
        end
    end
    return best
end

-- enemy inside reach: the aura is about to hit, so a sword may be equipped
-- what a crit needs in the attack snapshot: falling, off the ground, not sprinting, moving down
function K.critSpoof(state)
    state.fallDistance = math.max(state.fallDistance, 0.3)
    state.onGround = false
    state.sprinting = false
    local v = state.vel
    if v and v.Y > -0.1 then state.vel = Vector3.new(v.X, -0.1, v.Z) end
end

-- Breach Swap | the mace that carries the Breach enchant goes first, then straight to the sword with a crit
function K.breachMaceSlot()
    for i = 1, 9 do
        local st = Hands.inv.hotbar[i]
        if st and tostring(st.id):find("mace") and st.ench and st.ench.breach then return i end
    end
    return nil
end

function K.slotForId(id)
    for i = 1, 9 do
        local st = Hands.inv.hotbar[i]
        if st and st.id == id then return i end
    end
    return nil
end

-- reach: Config.REACH is the base, the game's own REACH_LENIENCY is the most the server forgives, a spear reaches def.maxReach.
K.extraReach = 0
K.REACH_CAP = Config.REACH + Config.REACH_LENIENCY

function K.reach(base)
    return math.min((base or Config.REACH) + K.extraReach, K.REACH_CAP)
end

function K.maceMode()
    return Cfg.AutoMace or elytraTargetId ~= nil
end

-- Hitbox Expander | separate from Kill Aura, it only acts on your own taps. When your look misses every real hitbox but
-- crosses an enlarged one inside reach, the swing is silent-aimed at that player's real body so the hit lands on them.
K.hitboxOn = false
K.hitboxSize = math.min(0.5, 1.25)

function K.hitboxAssist(state)
    if not K.hitboxOn or not u116_queue or (u116_queue.attacks or 0) <= 0 or not isAlive() then return end
    local eye = Controller.eye()
    if not eye then return end
    local held = Hands.held()
    local def = held and Items.def(held)
    local reach = K.reach((def and def.kind == "spear" and def.maxReach) or Config.REACH)
    local look = Controller.look()
    local targets = World.targets()
    for _, t in ipairs(targets) do
        local d = World.rayBox(eye, look, t.feet, t.height, 0, t.width)
        if d and d <= reach then return end
    end
    local best, bestDist = nil, nil
    for _, t in ipairs(targets) do
        local d = World.rayBox(eye, look, t.feet, t.height, math.min(K.hitboxSize, 1.25), t.width)
        if d then
            local aimDir = getBestAimPointAndAngles(eye, t)
            local realDist = World.rayBox(eye, aimDir, t.feet, t.height, 0, t.width)
            if realDist and realDist <= reach then
                local wall = World.blockRay(eye, aimDir, realDist, {"Solid"})
                if (not wall or wall.dist >= realDist) and (not bestDist or d < bestDist) then
                    best, bestDist = t, d
                end
            end
        end
    end
    if not best then return end
    local _, aimYaw, aimPitch = getBestAimPointAndAngles(eye, best)
    silentLook(aimYaw, aimPitch)
    if u224_targets then
        table.clear(u224_targets)
        table.insert(u224_targets, {look = Controller.look(), target = best})
    end
end

function AURA.enemyClose()
    return getClosestTarget(Config.REACH, 360)
end

function AURA.tick(state)
    if not Cfg.KillAura or not state or not isAlive() or not u116_queue then return end
    local tick = Controller.tickCount
    if lastMaceSmashTick == tick or AUTO.busy() then return end
    if Cfg.AutoMace and state.fallDistance > Cfg.MaceMinFall and not state.gliding then return end
    local eye = Controller.eye()
    if not eye then return end
    local held = Hands.held()
    local def = held and Items.def(held)
    local weapon = def and (def.kind == "sword" or def.kind == "axe" or def.kind == "spear" or def.kind == "mace" or def.kind == "trident")
    if not weapon then
        if Cfg.AuraRequireWeapon then return end
        local near = AURA.enemyClose()
        if near then
            local sw = K.slotForId(Cfg.AuraWeapon) or getBestSwordSlot()
            if sw and Hands.inv.selected ~= sw then u116_queue.select = sw end
        end
        return
    end
    if Hands.strength(0) < 0.95 then return end
    local target = AURA.pick(eye)
    if not target then return end
    local critReady = state.fallDistance > 0 and not state.onGround and not state.inWater and not state.sprinting
    if not critReady then
        if Cfg.AuraAutoCrit then
            state.fallDistance = math.max(state.fallDistance, 0.3)
            state.onGround = false
            state.sprinting = false
            -- the attack snapshot also sends vel, a hit from the ground has no downward speed
            local v = state.vel
            if v and v.Y > -0.1 then state.vel = Vector3.new(v.X, -0.1, v.Z) end
        elseif Cfg.AuraCritOnly then
            return
        end
    end
    local _, aimYaw, aimPitch = getBestAimPointAndAngles(eye, target)
    if Hands.using and Hands.using.kind == "shield" then pcall(Hands.stopUsing, false) end
    silentLook(aimYaw, aimPitch)
    u116_queue.attacks = 1
    if u224_targets then
        table.clear(u224_targets)
        table.insert(u224_targets, {look = Controller.look(), target = target})
    end
end

table.insert(Controller.beforeTick, 9, AURA.tick)
table.insert(Controller.beforeTick, 1, K.hitboxAssist)

-- Triggerbot | queues your swing when the crosshair is on a target inside reach with a clear line. With the Hitbox Expander on
-- it fires on the enlarged box and hitboxAssist (next in the tick order) silent-aims the swing onto the real body.
K.trigOn = false
K.trigDelay = 0
K.trigSince = nil

function K.triggerPick(eye, look, reach, grow)
    local best, bestD = nil, reach
    for _, t in ipairs(World.targets()) do
        local d = World.rayBox(eye, look, t.feet, t.height, grow, t.width)
        if d and d <= bestD then
            local wall = World.blockRay(eye, look, d, {"Solid"})
            if not wall or wall.dist >= d then best, bestD = t, d end
        end
    end
    return best
end

function K.triggerTick(state)
    if not K.trigOn or not state or not isAlive() or not u116_queue then
        K.trigSince = nil
        return
    end
    if AUTO.busy() or lastMaceSmashTick == Controller.tickCount or Hands.using then return end
    local held = Hands.held()
    local def = held and Items.def(held)
    local weapon = def and (def.kind == "sword" or def.kind == "axe" or def.kind == "spear" or def.kind == "mace" or def.kind == "trident")
    if not weapon then
        K.trigSince = nil
        return
    end
    local eye = Controller.eye()
    if not eye then return end
    local reach = K.reach((def.kind == "spear" and def.maxReach) or Config.REACH)
    local grow = K.hitboxOn and math.min(K.hitboxSize, 1.25) or 0
    local look = Controller.look()
    local target = K.triggerPick(eye, look, reach, grow)
    if not target then
        K.trigSince = nil
        return
    end
    local now = os.clock()
    K.trigSince = K.trigSince or now
    if now - K.trigSince < K.trigDelay then return end
    if Hands.strength(0) < 0.95 then return end
    u116_queue.attacks = 1
    if u224_targets then
        table.clear(u224_targets)
        table.insert(u224_targets, {look = look, target = target})
    end
end

table.insert(Controller.beforeTick, 1, K.triggerTick)

-- Mace Wind Boost | holding a mace, a use press (mouse, touch button or pad, through the game's own Input) switches to
-- wind_charge, throws it aimed at your feet, then goes back to the mace. Select and use are two separate ticks.
K.mwcOn = false
K.mwcDown = true
K.mwcRespectGP = false
K.mwcPending = nil
K.mwcJob = nil
K.mwcLast = -100

function K.mwcHeldIsMace()
    local held = Hands.held()
    local def = held and Items.def(held)
    return def ~= nil and def.kind == "mace"
end

function K.mwcPress()
    if K.unloaded or not K.mwcOn then return end
    if K.esTarget or K.triTargetId or K.mwcJob then return end
    if not K.mwcHeldIsMace() then return end
    K.mwcPending = os.clock()
end

Input.onPressed("use", K.mwcPress)

track(K.UIS.InputBegan:Connect(function(input, gp)
    if input.UserInputType ~= Enum.UserInputType.MouseButton2 then return end
    if gp and K.mwcRespectGP then return end
    if K.UIS:GetFocusedTextBox() then return end
    K.mwcPress()
end))

function K.mwcTick(state)
    local tick = Controller.tickCount
    local job = K.mwcJob
    if not job then
        if not K.mwcPending then return end
        if not K.mwcOn or not state or not isAlive() or not u116_queue or os.clock() - K.mwcPending > 0.4 then
            K.mwcPending = nil
            return
        end
        if AUTO.busy() then return end
        if tick - K.mwcLast < 6 then
            K.mwcPending = nil
            return
        end
        local slot = AUTO.slotById("wind_charge")
        if not slot then
            K.mwcPending = nil
            notify("Mace Wind Boost", "Hotbar needs wind_charge")
            return
        end
        if (Hands.cooldownFraction("wind_charge") or 0) > 0 then
            K.mwcPending = nil
            return
        end
        job = {slot = slot, prev = Hands.inv.selected, start = tick, used = false, useTick = 0}
        K.mwcJob = job
        K.mwcPending = nil
        K.mwcLast = tick
    end
    if not state or not isAlive() or not u116_queue or tick - job.start > 14 then
        if job.prev and job.prev ~= Hands.inv.selected then
            pendingRestoreSlot = job.prev
            pendingRestoreTick = tick + 1
        end
        K.mwcJob = nil
        return
    end
    silentLook(Controller.yaw, K.mwcDown and -math.rad(89) or Controller.pitch)
    if not job.used then
        if Hands.inv.selected ~= job.slot then
            if not AUTO.busy() then u116_queue.select = job.slot end
            return
        end
        if AUTO.busy() then return end
        u116_queue.uses = u116_queue.uses + 1
        job.used = true
        job.useTick = tick
        return
    end
    if tick > job.useTick then
        if job.prev ~= job.slot then
            pendingRestoreSlot = job.prev
            pendingRestoreTick = tick + 1
        end
        K.mwcJob = nil
    end
end

table.insert(Controller.beforeTick, 9, K.mwcTick)

-- Whitelist | names in K.WL are dropped from World.targets, so Kill Aura, Auto Mace, Elytra Mace, Elytra Spear, Trident Smash,
-- the Triggerbot and the hitbox assist never see them. Matches the model name or its DisplayName attribute, lower case.
K.WL = {}
K.unloaded = false
K.targetsOrig = World.targets
K.targetsHook = function(...)
    local list = K.targetsOrig(...)
    if K.unloaded or next(K.WL) == nil then return list end
    local out = {}
    for _, t in ipairs(list) do
        local m = t.model
        local a = m and m.Name:lower() or ""
        local b = m and tostring(m:GetAttribute("DisplayName") or ""):lower() or ""
        if not (K.WL[a] or K.WL[b]) then table.insert(out, t) end
    end
    return out
end
World.targets = K.targetsHook

function K.wlCount()
    local n = 0
    for _ in pairs(K.WL) do n = n + 1 end
    return n
end

function K.wlToggle(name)
    name = tostring(name or ""):lower():gsub("^%s+", "")
    name = name:gsub("%s+$", "")
    if name == "" then return end
    if K.WL[name] then
        K.WL[name] = nil
        notify("Whitelist", name .. " removed (" .. K.wlCount() .. " listed)")
    else
        K.WL[name] = true
        notify("Whitelist", name .. " added (" .. K.wlCount() .. " listed)")
    end
end

LuaUI.newSection(CombatTab, "Whitelist")

LuaUI.createTextInput(CombatTab, "player name", "Whitelist Player", "Type a player name and press enter to add them. Type it again to remove. Whitelisted players are never targeted.", "", function(text)
    K.wlToggle(text)
end)

LuaUI.createButton(CombatTab, "Whitelist Player I'm Looking At", function()
    local t = getClosestTarget(EL.pickRange, EL.pickCone)
    if not t or not t.model then
        notify("Whitelist", "Look at a player first")
        return
    end
    K.WL[t.model.Name:lower()] = true
    notify("Whitelist", t.model.Name .. " added (" .. K.wlCount() .. " listed)")
end, false, true, nil, nil)

LuaUI.createButton(CombatTab, "Clear Whitelist", function()
    K.WL = {}
    notify("Whitelist", "Cleared")
end, false, true, nil, nil)

-- Whitelist picker | lists everyone on the server, tap a name to whitelist or un-whitelist them. Whitelisted names are green
-- here and carry a green WL tag on the name ESP. The list is saved with the rest of the settings.
function K.isWL(player)
    return K.WL[player.Name:lower()] == true or K.WL[player.DisplayName:lower()] == true
end

function K.wlSetPlayer(player, on)
    local a, b = player.Name:lower(), player.DisplayName:lower()
    if on then
        K.WL[a] = true
    else
        K.WL[a] = nil
        K.WL[b] = nil
    end
    K.autosaveDirty = true
end

function K.wlRefresh()
    if not K.wlGui then return end
    for _, ch in ipairs(K.wlScroll:GetChildren()) do
        if ch:IsA("TextButton") then ch:Destroy() end
    end
    local list = {}
    for _, pl in ipairs(Players:GetPlayers()) do
        if pl ~= LP then table.insert(list, pl) end
    end
    table.sort(list, function(a, b)
        local wa, wb = K.isWL(a), K.isWL(b)
        if wa ~= wb then return wa end
        return a.Name:lower() < b.Name:lower()
    end)
    for i, pl in ipairs(list) do
        local on = K.isWL(pl)
        local row = Instance.new("TextButton")
        row.Size = UDim2.new(1, -6, 0, 38)
        row.LayoutOrder = i
        row.BackgroundColor3 = on and Color3.fromRGB(24, 70, 36) or Color3.fromRGB(26, 26, 32)
        row.BorderSizePixel = 0
        row.AutoButtonColor = true
        row.Font = Enum.Font.GothamBold
        row.TextSize = 13
        row.TextColor3 = on and Color3.fromRGB(120, 255, 140) or Color3.fromRGB(220, 220, 220)
        row.TextXAlignment = Enum.TextXAlignment.Left
        local shown = pl.DisplayName
        if pl.DisplayName ~= pl.Name then shown = pl.DisplayName .. "  (@" .. pl.Name .. ")" end
        row.Text = "  " .. shown .. (on and "   WHITELISTED" or "")
        row.TextTruncate = Enum.TextTruncate.AtEnd
        row.Parent = K.wlScroll
        local c = Instance.new("UICorner")
        c.CornerRadius = UDim.new(0, 8)
        c.Parent = row
        row.Activated:Connect(function()
            K.wlSetPlayer(pl, not K.isWL(pl))
            K.wlRefresh()
        end)
    end
    K.wlCountLbl.Text = K.wlCount() .. " whitelisted, tap a name to toggle"
end

function K.wlBuild()
    local gui = Instance.new("ScreenGui")
    gui.Name = "ManeWhitelist"
    gui.ResetOnSpawn = false
    gui.DisplayOrder = 900
    gui.Enabled = false
    gui.Parent = LP:WaitForChild("PlayerGui")
    local frame = Instance.new("Frame")
    frame.Size = UDim2.new(0, 330, 0, 400)
    frame.AnchorPoint = Vector2.new(0.5, 0.5)
    frame.Position = UDim2.new(0.5, 0, 0.5, 0)
    frame.BackgroundColor3 = Color3.fromRGB(13, 13, 17)
    frame.BorderSizePixel = 0
    frame.Parent = gui
    local fc = Instance.new("UICorner")
    fc.CornerRadius = UDim.new(0, 14)
    fc.Parent = frame
    local fs = Instance.new("UIStroke")
    fs.Color = Color3.fromRGB(70, 130, 255)
    fs.Thickness = 1.5
    fs.Parent = frame
    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, -20, 0, 24)
    title.Position = UDim2.new(0, 12, 0, 8)
    title.BackgroundTransparency = 1
    title.Text = "Whitelist"
    title.Font = Enum.Font.GothamBold
    title.TextSize = 16
    title.TextColor3 = Color3.fromRGB(235, 235, 235)
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.Parent = frame
    local count = Instance.new("TextLabel")
    count.Size = UDim2.new(1, -20, 0, 16)
    count.Position = UDim2.new(0, 12, 0, 32)
    count.BackgroundTransparency = 1
    count.Text = ""
    count.Font = Enum.Font.Gotham
    count.TextSize = 11
    count.TextColor3 = Color3.fromRGB(150, 150, 150)
    count.TextXAlignment = Enum.TextXAlignment.Left
    count.Parent = frame
    local scroll = Instance.new("ScrollingFrame")
    scroll.Size = UDim2.new(1, -20, 1, -102)
    scroll.Position = UDim2.new(0, 10, 0, 56)
    scroll.BackgroundTransparency = 1
    scroll.BorderSizePixel = 0
    scroll.ScrollBarThickness = 4
    scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
    scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
    scroll.Parent = frame
    local layout = Instance.new("UIListLayout")
    layout.Padding = UDim.new(0, 6)
    layout.SortOrder = Enum.SortOrder.LayoutOrder
    layout.Parent = scroll
    local close = Instance.new("TextButton")
    close.Size = UDim2.new(1, -20, 0, 32)
    close.Position = UDim2.new(0, 10, 1, -40)
    close.BackgroundColor3 = Color3.fromRGB(70, 130, 255)
    close.BorderSizePixel = 0
    close.Text = "Close"
    close.Font = Enum.Font.GothamBold
    close.TextSize = 13
    close.TextColor3 = Color3.new(1, 1, 1)
    close.Parent = frame
    local cc = Instance.new("UICorner")
    cc.CornerRadius = UDim.new(0, 8)
    cc.Parent = close
    close.Activated:Connect(function() gui.Enabled = false end)
    K.wlGui, K.wlScroll, K.wlCountLbl = gui, scroll, count
    track(Players.PlayerAdded:Connect(function() if gui.Enabled then K.wlRefresh() end end))
    track(Players.PlayerRemoving:Connect(function() task.defer(function() if gui.Enabled then K.wlRefresh() end end) end))
end

function K.wlOpen()
    if not K.wlGui then K.wlBuild() end
    K.wlGui.Enabled = true
    K.wlRefresh()
end

LuaUI.createButton(CombatTab, "Pick Players to Whitelist", function()
    K.wlOpen()
end, false, true, "Opens the server player list. Tap a name to whitelist them, green means whitelisted.", nil)


-- Auto Farm | teleports to the nearest enemy and kills them with the chosen method, then moves on to the next. Whitelisted players
-- are never picked (World.targets is filtered). The teleport copies what the game's own "teleport" handler does to the state:
-- pos and prev set, fallDistance zero, velocity zero. Whether the server accepts a client teleport is not in the files.
-- Mace: rise K.farm.rise blocks above them, fall, smash with queueMaceSmash, wait the cycle delay, rise again.
-- Sword: stand next to them and swing every time the cooldown is full.
K.farm = {on = false, ready = false, method = "Mace", range = 80, rise = 5, gap = 10, target = nil, phase = "idle", phaseTick = 0, smashTick = -100}

-- the game's own "teleport" net event does exactly this to the state (pos, prev, zero velocity, zero fall), so this is the same
-- shape of write the game makes on its own fall-reset teleports. What is not in the files is whether the server runs its own
-- position check against your last reported spot: if it does, a jump this size still gets flagged there, and nothing done on
-- the client can rule that out.
function K.farmTp(state, pos)
    state.pos = pos
    state.prev = pos
    state.vel = Vector3.new(0, 0, 0)
    state.fallDistance = 0
    state.gliding = false
end

function K.farmPick(state)
    local best, bestD = nil, K.farm.range
    for _, t in ipairs(World.targets()) do
        if t.model and t.feet and t.model:GetAttribute("Alive") ~= false then
            local d = (t.feet - state.pos).Magnitude
            if d <= bestD then best, bestD = t, d end
        end
    end
    return best
end

function K.farmStop(reason)
    K.farm.on = false
    K.farm.target = nil
    K.farm.phase = "idle"
    if K.farmToggle then pcall(function() K.farmToggle:Set(false) end) end
    if reason then notify("Auto Farm", reason) end
end

function K.farmSwing(t)
    local eye = Controller.eye()
    if not eye then return end
    local _, ay, ap = getBestAimPointAndAngles(eye, t)
    if savedYaw == nil then
        savedYaw = Controller.yaw
        savedPitch = Controller.pitch
    end
    Controller.yaw = ay
    Controller.pitch = ap
    K.headNote(ay, ap)
    u116_queue.attacks = 1
    if u224_targets then
        table.clear(u224_targets)
        table.insert(u224_targets, {look = Controller.look(), target = t})
    end
end

function K.farmTick(state)
    local f = K.farm
    if not f.on then return end
    if not state or not isAlive() or not u116_queue then return end
    if (u116_queue.attacks or 0) > 0 or u116_queue.select then return end
    local tick = Controller.tickCount
    local t = f.target and findTargetById(f.target)
    if t and (t.feet - state.pos).Magnitude > f.range + 20 then t = nil end
    if not t then
        t = K.farmPick(state)
        f.target = t and t.id or nil
        f.phase = "idle"
        if not t then return end
    end
    local reach = K.reach and K.reach(Config.REACH) or Config.REACH

    if f.method == "Sword" then
        local swordSlot = getBestSwordSlot()
        if not swordSlot then
            K.farmStop("No sword in the hotbar")
            return
        end
        local dx, dz = t.feet.X - state.pos.X, t.feet.Z - state.pos.Z
        local horiz = math.sqrt(dx * dx + dz * dz)
        if horiz > 2.4 or math.abs(state.pos.Y - t.feet.Y) > 1.2 then
            local ux, uz = 0, 1
            if horiz > 1e-3 then ux, uz = dx / horiz, dz / horiz end
            K.farmTp(state, Vector3.new(t.feet.X - ux * 1.6, t.feet.Y, t.feet.Z - uz * 1.6))
        end
        if Hands.inv.selected ~= swordSlot then
            u116_queue.select = swordSlot
            return
        end
        if Hands.strength(0) >= 0.95 then K.farmSwing(t) end
        return
    end

    -- mace
    local maceSlot = getBestMaceSlot(f.rise + 2)
    if not maceSlot then
        K.farmStop("No mace in the hotbar")
        return
    end
    if f.phase == "idle" then
        if tick - f.smashTick < f.gap then return end
        local up = f.rise
        local ceil = World.blockRay(t.feet + Vector3.new(0, t.height or 1.8, 0), Vector3.new(0, 1, 0), f.rise + 1, {"Solid"})
        if ceil then up = math.max(2.5, ceil.dist - 1) end
        K.farmTp(state, Vector3.new(t.feet.X, t.feet.Y + up, t.feet.Z))
        f.phase = "fall"
        f.phaseTick = tick
        return
    end
    -- falling: stay above them, smash when they are in reach
    if state.onGround and tick - f.phaseTick > 2 then
        f.phase = "idle"
        return
    end
    if tick - f.phaseTick > 40 then
        f.phase = "idle"
        return
    end
    local ox, oz = t.feet.X - state.pos.X, t.feet.Z - state.pos.Z
    if math.sqrt(ox * ox + oz * oz) > 0.6 then
        state.pos = Vector3.new(t.feet.X, state.pos.Y, t.feet.Z)
        state.prev = state.pos
    end
    if state.fallDistance > Combat.SMASH_MIN_FALL then
        local near = getClosestTarget(reach, 360)
        if near and near.id == t.id and queueMaceSmash(near) then
            f.smashTick = tick
            f.phase = "idle"
        end
    end
end
table.insert(Controller.beforeTick, 9, K.farmTick)

LuaUI.newSection(FarmTab, "Auto Farm")

K.farmToggle = LuaUI.createToggle(FarmTab, nil, "Auto Farm", "Teleports to the nearest player (not whitelisted) and kills them with the chosen method, then moves on to the next. Needs a mace or a sword in the hotbar. The server may or may not accept the teleport.", false, function(val)
    if not K.farm.ready then return end
    K.farm.on = val
    K.farm.target = nil
    K.farm.phase = "idle"
end)

LuaUI.createDropdown(FarmTab, nil, "Method", {"Mace", "Sword"}, "Mace", function(val)
    K.farm.method = val
    K.farm.phase = "idle"
end, "Mace: teleport above them, fall, smash, repeat. Sword: teleport next to them and keep swinging.")

LuaUI.createSlider(FarmTab, nil, "Search Range (blocks)", 10, 200, 80, "", function(val)
    K.farm.range = val
end, 5, "How far away a player can be and still get picked.")

LuaUI.createSlider(FarmTab, nil, "Mace Rise (blocks)", 3, 8, 5, "", function(val)
    K.farm.rise = val
end, 1, "How far above them the mace teleport puts you before the fall. It is lowered when a ceiling is in the way.")

LuaUI.createSlider(FarmTab, nil, "Mace Cycle Delay (ticks)", 0, 40, 10, "", function(val)
    K.farm.gap = math.floor(val)
end, 1, "Ticks to wait after a smash before the next rise. The mace cooldown is about 33 ticks, raise this if hits land weak.")

LuaUI.createButton(FarmTab, "Whitelist Players", function()
    K.wlOpen()
end, false, true, "Opens the player list so you can pick who is never targeted.", nil)


-- Elytra Spear | elytra in to about K.ES_RING blocks from the target, then dive at them with the spear in hand and use held.
-- After the pass it breaks away back to the ring and goes again until the target is dead or the button is pressed.
K.ES_RING = 15
K.ES_BAND = 3
K.ES_CHARGE_TICKS = 30
K.ES_CLIMB = 18
K.esTarget = nil
K.es = {phase = "launch", lastJump = -100, holding = false, chargeTick = 0, minDist = nil, startY = 0, climbRockets = 0}
K.esGlow = nil

function K.spearSlot()
    return (findHotbarSlot(function(it)
        local def = Items.def(it)
        return def and def.kind == "spear"
    end))
end

function K.esRelease()
    if K.es.holding then
        Input.setVirtual("use", false)
        K.es.holding = false
    end
end

function K.esStop(msg)
    K.esRelease()
    K.esTarget = nil
    if K.esGlow then
        K.esGlow:Destroy()
        K.esGlow = nil
    end
    if K.esBtn then K.esBtn.Text = "ELY SPEAR" end
    if msg then notify("Elytra Spear", msg) end
end

function K.esStart(forced)
    if not isAlive() then return end
    local target = forced or getClosestTarget(EL.pickRange, EL.pickCone)
    if not target or not target.model then
        notify("Elytra Spear", "Look at a player first")
        return
    end
    local missing = {}
    if not K.spearSlot() then table.insert(missing, "spear (hotbar)") end
    if not getFireworkSlot() and not (K.boostInstead or K.boostWhenOut) then table.insert(missing, "fireworks (hotbar)") end
    local worn = Hands.inv.armor and Hands.inv.armor.chest
    if not (worn and worn.id == "elytra") and not findAnySlot(function(it) return it.id == "elytra" end) then
        table.insert(missing, "elytra")
    end
    if #missing > 0 then
        notify("Elytra Spear", "Missing: " .. table.concat(missing, ", "))
        return
    end
    K.esStop(nil)
    K.esTarget = target.id
    K.es = {phase = "launch", lastJump = -100, holding = false, chargeTick = 0, minDist = nil, startY = 0, climbRockets = 0}
    local glow = Instance.new("Highlight")
    glow.Name = "ManeEsGlow"
    glow.Adornee = target.model
    glow.FillColor = Color3.fromRGB(80, 160, 255)
    glow.FillTransparency = 0.45
    glow.OutlineColor = Color3.fromRGB(255, 255, 255)
    glow.OutlineTransparency = 0
    glow.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
    glow.Parent = target.model
    K.esGlow = glow
    if K.esBtn then K.esBtn.Text = "SPEAR: ON" end
end

function K.esToggle()
    if K.esTarget then K.esStop(nil) else K.esStart() end
end

function K.esTick(state)
    if not K.esTarget then return end
    if not state or not isAlive() or not u116_queue then
        K.esStop(nil)
        return
    end
    local target = findTargetById(K.esTarget)
    if not target then
        K.esStop("Target down")
        return
    end
    local spearSlot = K.spearSlot()
    if not spearSlot then
        K.esStop("The spear left the hotbar")
        return
    end
    local es = K.es
    local tick = Controller.tickCount
    local dx, dz = target.feet.X - state.pos.X, target.feet.Z - state.pos.Z
    local hdist = math.sqrt(dx * dx + dz * dz)
    local height = state.pos.Y - target.feet.Y
    local dist3 = math.sqrt(hdist * hdist + height * height)
    local headYaw = math.atan2(-dx, -dz)
    local aimYaw, aimPitch = headYaw, 0
    local eye = Controller.eye()
    if eye then
        local _, ay, ap = getBestAimPointAndAngles(eye, target)
        aimYaw, aimPitch = ay, ap
    end
    -- level flight: pitch just enough to hold the target's height, never a climb to altitude
    local levelPitch = math.clamp(math.atan2(target.feet.Y + 1 - state.pos.Y, math.max(hdist, 8)), -0.6, 0.6)
    local chest = Hands.inv.armor and Hands.inv.armor.chest
    local wearing = chest ~= nil and chest.id == "elytra"
    local rocketActive = (state.rocketTicks or 0) > 0

    if es.phase == "launch" then
        K.esRelease()
        if not wearing then
            if not state.gliding then swapChestArmor(true, false) end
            return
        end
        chainLook(headYaw, math.rad(20))
        if state.gliding then
            es.phase = "ring"
            return
        end
        if tick - es.lastJump >= 6 then
            pulseJump()
            es.lastJump = tick
        end
        return
    end

    if not state.gliding or not wearing then
        K.esRelease()
        es.phase = "launch"
        return
    end

    if es.phase == "ring" then
        K.esRelease()
        local lo, hi = K.ES_RING - K.ES_BAND, K.ES_RING + K.ES_BAND
        if dist3 >= lo and dist3 <= hi then
            es.phase = "charge"
            es.chargeTick = tick
            es.minDist = nil
            return
        end
        local away = dist3 < lo
        chainLook(away and (headYaw + math.pi) or aimYaw, levelPitch)
        if not rocketActive and tick - EL.lastFirework >= 8 then chainFire(tick) end
        return
    end

    -- charge: spear in hand, use held, aimed at the target
    chainLook(aimYaw, aimPitch)
    K.govern(state, K.SPEAR_CAP)
    if pendingRestoreSlot ~= nil or AUTO.busy() then return end
    if Hands.inv.selected ~= spearSlot then
        u116_queue.select = spearSlot
        return
    end
    Input.setVirtual("use", true)
    es.holding = true
    es.minDist = math.min(es.minDist or dist3, dist3)
    if tick - es.chargeTick >= K.ES_CHARGE_TICKS or dist3 > es.minDist + 6 then
        K.esRelease()
        es.phase = "ring"
    end
end

table.insert(Controller.beforeTick, 3, K.esTick)

K.esGui, K.esBtn = makeFloatBtn("ELY SPEAR", K.esToggle, -260)
K.esGui.Enabled = false
K.esBtn.TextSize = 11

LuaUI.newSection(CombatTab, "Elytra Spear")

LuaUI.createToggle(CombatTab, nil, "Elytra Spear Button", "Shows the floating ELY SPEAR button. Look at a player and tap it: elytra to about 15 blocks out, then dive at them with the spear and use held, again and again until they die.", false, function(val)
    if K.esGui then K.esGui.Enabled = val end
    if not val then K.esStop(nil) end
end)

LuaUI.newSection(SettingsTab, "Buttons")

-- Hide All Buttons | every floating button goes fully transparent but stays exactly where it is, so a tap or drag on its spot
-- still works. Nothing is moved or reset. Turning it off puts the look back.
K.btnHidden = false
K.btnVis = setmetatable({}, {__mode = "k"})

function K.allBtns()
    local list = {potionFloatBtn}
    for _, reg in pairs(K.floatReg) do table.insert(list, reg.btn) end
    for _, kb in ipairs(keybindData) do
        if kb.gui then
            local b = kb.gui:FindFirstChildOfClass("TextButton")
            if b then table.insert(list, b) end
        end
    end
    return list
end

-- puts every floating button back at the spot it was created at. Locks and on/off states are left alone.
function K.btnResetPositions()
    for _, reg in pairs(K.floatReg) do
        if reg.def and reg.btn then reg.btn.Position = reg.def end
        if reg.item then reg.item.setScale(1, false); reg.item.setRot(0); reg.item.setShape(2) end
    end
    potionFloatBtn.Position = UDim2.new(1, -260, 0.5, 0)
    if K.potionItem then K.potionItem.setScale(1, false); K.potionItem.setRot(0); K.potionItem.setShape(2) end
    for _, kb in ipairs(keybindData) do
        kb.posXS, kb.posXO, kb.posYS, kb.posYO = nil, nil, nil, nil
        kb.scale, kb.rot = nil, nil
        if kb.gui then
            local b = kb.gui:FindFirstChildOfClass("TextButton")
            if b then
                b.Position = UDim2.new(1, -170, 0.5, 0)
                b.Size = UDim2.new(0, 72, 0, 72)
                b.Rotation = 0
                b.TextSize = 11
            end
        end
    end
    pcall(persistKeybinds)
    pcall(K.btnClampAll)
    K.autosaveDirty = true
end

function K.btnVisSet(btn, hide)
    if not btn or not btn.Parent then return end
    local items = {btn}
    for _, d in ipairs(btn:GetDescendants()) do table.insert(items, d) end
    for _, o in ipairs(items) do
        local props
        if o:IsA("TextButton") or o:IsA("TextLabel") then
            props = {"BackgroundTransparency", "TextTransparency", "TextStrokeTransparency"}
        elseif o:IsA("ImageLabel") or o:IsA("ImageButton") then
            props = {"BackgroundTransparency", "ImageTransparency"}
        elseif o:IsA("Frame") then
            props = {"BackgroundTransparency"}
        elseif o:IsA("UIStroke") then
            props = {"Transparency"}
        end
        if props then
            local saved = K.btnVis[o]
            if hide then
                if not saved then
                    saved = {}
                    for _, pr in ipairs(props) do saved[pr] = o[pr] end
                    K.btnVis[o] = saved
                end
                for _, pr in ipairs(props) do o[pr] = 1 end
            elseif saved then
                for pr, v in pairs(saved) do o[pr] = v end
                K.btnVis[o] = nil
            end
        end
    end
end

function K.btnHideSet(on)
    K.btnHidden = on
    for _, b in ipairs(K.allBtns()) do pcall(K.btnVisSet, b, on) end
end

task.spawn(function()
    while not K.unloaded do
        task.wait(0.2)
        if K.btnHidden then
            for _, b in ipairs(K.allBtns()) do pcall(K.btnVisSet, b, true) end
        end
    end
end)

LuaUI.createToggle(SettingsTab, nil, "Hide All Buttons", "Makes every floating button invisible but leaves it where you put it, so you can still tap and drag it. Turning it off shows them again. Nothing is reset.", false, function(val)
    K.btnHideSet(val)
end)

LuaUI.createToggle(SettingsTab, nil, "Hide Island Bar", "Removes the top bar (name, fps and ping, menu buttons) while the menu is closed. It comes back whenever the menu is open. Open the menu with the round M button.", false, function(val)
    K.islandHidden = val
    if K.islandApply then K.islandApply() end
end)

K.ctlToggle = LuaUI.createToggle(SettingsTab, nil, "Customize Controls", "Unlocks every visible floating button: drag to move, the + corner scales it, R rotates it, O cycles its shape between square, rounded and circle. Turning this off saves the layout and locks the buttons again.", false, function(val)
    if K.ctl.syncing then return end
    K.ctl.syncing = true
    K.ctlSet(val)
    if val then notify("Customize Controls", "Drag to move, + to scale, R to rotate, O to change shape.") end
    K.ctl.syncing = false
end)

LuaUI.createButton(SettingsTab, "Reset All Buttons", function()
    K.btnResetPositions()
    notify("Buttons", "Every button is back at its default spot")
end, false, true, nil, nil)

LuaUI.newSection(SettingsTab, "Elytra Spear")

LuaUI.createSlider(SettingsTab, nil, "Spear Ring Distance", 8, 30, 15, "", function(val)
    K.ES_RING = math.floor(val)
end, 1, "Blocks from the target where each dive starts. The band is plus or minus 3 around it.")

LuaUI.createSlider(SettingsTab, nil, "Spear Charge Ticks", 10, 60, 30, "", function(val)
    K.ES_CHARGE_TICKS = math.floor(val)
end, 1, "Longest a dive holds use before it breaks away and goes round again.")

-- Trident Smash | riptide trident up and over the target, the second riptide charges while you fly and fires the moment you are
-- above them (K.TRI_ALIGN blocks across, K.TRI_MINH up), straight down at them, then the mace smash (Auto Mace logic
-- runs while this is on). Loops until the target dies or the button is pressed. Riptide works anywhere on this build
-- (Config riptideWater is false). Charge and peak values are uncalibrated.
K.TRI_CHARGE_TICKS = 10
K.TRI_PEAK_VEL = 0.2
K.TRI_ALIGN = 6
K.TRI_HEIGHT = 14
K.TRI_MINH = 8
K.TRI_ALIGN_TICKS = 30
K.triTargetId = nil
K.tri = {phase = "up", holding = false, holdTick = 0, phaseTick = 0, launched = false, tries = 0, mark = nil}
K.triGlow = nil

function K.tridentSlot()
    return (findHotbarSlot(function(it)
        local def = Items.def(it)
        return def and def.kind == "trident"
    end))
end

function K.triRelease()
    if K.tri.holding then
        Input.setVirtual("use", false)
        K.tri.holding = false
    end
end

function K.triStop(msg)
    K.triRelease()
    K.triTargetId = nil
    if K.triGlow then
        K.triGlow:Destroy()
        K.triGlow = nil
    end
    if K.triBtn then K.triBtn.Text = "TRI SMASH" end
    if msg then notify("Trident Smash", msg) end
end

function K.triStart(forced)
    if not isAlive() then return end
    local target = forced or getClosestTarget(EL.pickRange, EL.pickCone)
    if not target or not target.model then
        notify("Trident Smash", "Look at a player first")
        return
    end
    local missing = {}
    if not K.tridentSlot() then table.insert(missing, "trident (hotbar)") end
    if getBestMaceSlot(0) == nil then table.insert(missing, "mace (hotbar)") end
    if #missing > 0 then
        notify("Trident Smash", "Missing: " .. table.concat(missing, ", "))
        return
    end
    K.triStop(nil)
    K.triTargetId = target.id
    K.tri = {phase = "up", holding = false, holdTick = 0, phaseTick = 0, launched = false, tries = 0, mark = lastMaceSmashTick}
    local glow = Instance.new("Highlight")
    glow.Name = "ManeTriGlow"
    glow.Adornee = target.model
    glow.FillColor = Color3.fromRGB(60, 220, 200)
    glow.FillTransparency = 0.45
    glow.OutlineColor = Color3.fromRGB(255, 255, 255)
    glow.OutlineTransparency = 0
    glow.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
    glow.Parent = target.model
    K.triGlow = glow
    if K.triBtn then K.triBtn.Text = "TRI: ON" end
end

function K.triToggle()
    if K.triTargetId then K.triStop(nil) else K.triStart() end
end

-- hold use on the trident for K.TRI_CHARGE_TICKS then release; true once released
function K.triHoldRelease(tick, tSlot)
    local tri = K.tri
    if not tri.holding then
        if Hands.inv.selected ~= tSlot then
            if not AUTO.busy() then u116_queue.select = tSlot end
            return false
        end
        Input.setVirtual("use", true)
        tri.holding = true
        tri.holdTick = tick
        return false
    end
    if tick - tri.holdTick >= K.TRI_CHARGE_TICKS then
        Input.setVirtual("use", false)
        tri.holding = false
        return true
    end
    return false
end

function K.triTick(state)
    if not K.triTargetId then return end
    if not state or not isAlive() or not u116_queue then
        K.triStop(nil)
        return
    end
    local target = findTargetById(K.triTargetId)
    if not target then
        K.triStop("Target down")
        return
    end
    local tSlot = K.tridentSlot()
    if not tSlot then
        K.triStop("The trident left the hotbar")
        return
    end
    local tri = K.tri
    local tick = Controller.tickCount
    local dx, dz = target.feet.X - state.pos.X, target.feet.Z - state.pos.Z
    local hdist = math.sqrt(dx * dx + dz * dz)
    local above = state.pos.Y - target.feet.Y
    local headYaw = math.atan2(-dx, -dz)
    local aimYaw, aimPitch = headYaw, 0
    local eye = Controller.eye()
    if eye then
        local _, ay, ap = getBestAimPointAndAngles(eye, target)
        aimYaw, aimPitch = ay, ap
    end
    -- launch aim: up and toward a point K.TRI_HEIGHT above the target, so the first riptide carries you over them
    local launchPitch = math.clamp(math.atan2(target.feet.Y + K.TRI_HEIGHT - state.pos.Y, math.max(hdist, 4)), math.rad(35), math.rad(80))

    -- a smash just landed: reset the cycle
    if tri.mark ~= lastMaceSmashTick then
        tri.mark = lastMaceSmashTick
        K.triRelease()
        tri.phase, tri.launched, tri.tries = "up", false, 0
        return
    end
    if tick - lastMaceSmashTick < 4 then return end

    if tri.phase == "up" then
        chainLook(headYaw, launchPitch)
        if K.triHoldRelease(tick, tSlot) then
            tri.phase = "align"
            tri.phaseTick = tick
            tri.launched = false
        end
        return
    end

    if tri.phase == "align" then
        if not tri.launched then
            chainLook(headYaw, launchPitch)
            if (state.spinTicks or 0) > 0 or state.vel.Y > 0.5 then
                tri.launched = true
                tri.phaseTick = tick
            elseif tick - tri.phaseTick > 25 then
                tri.tries = tri.tries + 1
                if tri.tries >= 3 then
                    K.triStop("The riptide launch did not register")
                    return
                end
                tri.phase = "up"
            end
            return
        end
        -- flying: aim at the target, charge the second riptide while you go, release it when you are over them
        chainLook(aimYaw, aimPitch)
        if tri.holding and not Hands.using and tick - tri.holdTick > 3 then
            Input.setVirtual("use", false)
            tri.holding = false
        end
        if not tri.holding then
            if Hands.inv.selected == tSlot and not AUTO.busy() then
                Input.setVirtual("use", true)
                tri.holding = true
                tri.holdTick = tick
            end
            return
        end
        local aligned = hdist <= K.TRI_ALIGN and above >= K.TRI_MINH
        if (aligned or tick - tri.phaseTick > K.TRI_ALIGN_TICKS) and tick - tri.holdTick >= K.TRI_CHARGE_TICKS then
            Input.setVirtual("use", false)
            tri.holding = false
            tri.phase = "dive"
            tri.phaseTick = tick
        end
        return
    end

    -- dive: keep the aim on the target, the mace logic picks the mace and swings once the target is in reach
    chainLook(aimYaw, aimPitch)
    if state.onGround and tick - tri.phaseTick > 10 then
        tri.phase, tri.launched = "up", false
    end
end

table.insert(Controller.beforeTick, 3, K.triTick)

K.triGui, K.triBtn = makeFloatBtn("TRI SMASH", K.triToggle, -510)
K.triGui.Enabled = false
K.triBtn.TextSize = 11

LuaUI.newSection(CombatTab, "Trident Smash")

LuaUI.createToggle(CombatTab, nil, "Trident Smash Button", "Shows the floating TRI SMASH button. Look at a player and tap it: riptide trident up, riptide again down at them, then the mace smash. Repeats until they die.", false, function(val)
    if K.triGui then K.triGui.Enabled = val end
    if not val then K.triStop(nil) end
end)

LuaUI.newSection(SettingsTab, "Trident Smash")

LuaUI.createSlider(SettingsTab, nil, "Trident Align Radius", 3, 12, 6, "", function(val)
    K.TRI_ALIGN = math.floor(val)
end, 1, "How close across, in blocks, you must be to the target before the downward riptide fires. You must also be 8 blocks above them.")

LuaUI.createSlider(SettingsTab, nil, "Trident Charge Ticks", 6, 30, 10, "", function(val)
    K.TRI_CHARGE_TICKS = math.floor(val)
end, 1, "Ticks use is held on the trident before each release. Lower is faster. Uncalibrated: raise it if the riptide does not fire.")

-- Fly | the game's own creative flight. Sets your Gamemode attribute to creative on this client and keeps state.flying on, so
-- the movement code runs flyTick: jump goes up, sneak goes down, sprint doubles the speed. Turning it off puts the attribute back.
-- Whether the server tolerates the flight is not something the dump can say.
K.flyOn = false
K.flyOrig = nil
K.flySaved = false

function K.flySet(on)
    if on == K.flyOn then return end
    K.flyOn = on
    if on then
        if not K.flySaved then
            K.flyOrig = LP:GetAttribute("Gamemode")
            K.flySaved = true
        end
        LP:SetAttribute("Gamemode", "creative")
        if K.boostOn then K.boostSet(false) end
        if K.flyBtn then K.flyBtn.Text = "FLY: ON" end
    else
        if K.flySaved then
            LP:SetAttribute("Gamemode", K.flyOrig)
            K.flySaved = false
        end
        local st = Controller.state
        if st then st.flying = false end
        if K.flyBtn then K.flyBtn.Text = "FLY" end
    end
end

function K.flyTick(state)
    if not K.flyOn or not state or not isAlive() then return end
    if LP:GetAttribute("Gamemode") ~= "creative" then LP:SetAttribute("Gamemode", "creative") end
    state.flying = true
    state.gliding = false
end

table.insert(Controller.beforeTick, 4, K.flyTick)

-- Elytra Boost | while you glide, rocketTicks is kept topped up, so the firework thrust (up to 1.5 blocks a tick along your look)
-- never runs out and no firework is used. Jump in the air and it wears the elytra, starts the glide, and after K.boostGround
-- ticks on the ground it swaps the chestplate back. Steer with the camera.
K.boostOn = false
K.boostSwapBack = true
K.boostGround = 0
K.boostLastJump = -100
K.boostPct = 100
K.BOOST_MAX = 4

function K.boostSet(on)
    if on == K.boostOn then return end
    K.boostOn = on
    K.boostGround = 0
    if on and K.flyOn then K.flySet(false) end
    if K.boostBtn then K.boostBtn.Text = on and "BOOST: ON" or "ELY BOOST" end
end

function K.boostTick(state)
    if not K.boostOn or K.flyOn or not state or not isAlive() or not u116_queue then return end
    if elytraTargetId or K.esTarget then return end
    local tick = Controller.tickCount
    local chest = Hands.inv.armor and Hands.inv.armor.chest
    local wearing = chest ~= nil and chest.id == "elytra"
    if state.onGround then
        K.boostGround = K.boostGround + 1
        if wearing and K.boostSwapBack and K.boostGround >= 4 and not state.gliding then
            swapChestArmor(false, false)
        end
        return
    end
    K.boostGround = 0
    if state.gliding then
        if K.govOn and Cfg.AutoMace and getClosestTarget(K.STRIKE_RANGE, 360) then return end
        state.rocketTicks = math.max(state.rocketTicks or 0, 2)
        if K.boostPct > 100 then
            local extra = (K.boostPct - 100) / 100 * 0.15
            local nv = state.vel + Controller.look() * extra
            if nv.Magnitude <= K.BOOST_MAX then state.vel = nv end
        end
        return
    end
    if not wearing then
        swapChestArmor(true, false)
        return
    end
    if tick - K.boostLastJump >= 8 and state.vel.Y < 0 then
        pulseJump()
        K.boostLastJump = tick
    end
end

table.insert(Controller.beforeTick, 5, K.boostTick)

K.flyGui, K.flyBtn = makeFloatBtn("FLY", function() K.flySet(not K.flyOn) end, -830)
K.flyGui.Enabled = false
K.boostGui, K.boostBtn = makeFloatBtn("ELY BOOST", function() K.boostSet(not K.boostOn) end, -910)
K.boostGui.Enabled = false
K.boostBtn.TextSize = 11

LuaUI.newSection(MainTab, "Fly and Elytra Boost")

LuaUI.createToggle(MainTab, nil, "Fly Button", "Shows the floating FLY button. On: free flight, jump goes up, sneak goes down, sprint is faster.", false, function(val)
    K.flyGui.Enabled = val
    if not val then K.flySet(false) end
end)

LuaUI.createToggle(MainTab, nil, "Elytra Boost Button", "Shows the floating ELY BOOST button. On: jump in the air and you glide with endless firework thrust along your camera.", false, function(val)
    K.boostGui.Enabled = val
    if not val then K.boostSet(false) end
end)

LuaUI.createSlider(MainTab, nil, "Elytra Boost Speed (percent)", 100, 300, 100, "", function(val)
    K.boostPct = val
end, 5, "100 is the plain firework thrust, 1.5 blocks a tick. Above that adds extra forward speed along your camera while you glide, capped at 4 blocks a tick.")

LuaUI.createToggle(MainTab, nil, "Boost Swaps Chestplate Back", "After a few ticks on the ground (about 0.2s), Elytra Boost puts your chestplate back on.", true, function(val)
    K.boostSwapBack = val
end)

-- Elytra Boost as fireworks | chainFire (Elytra Mace, Elytra Spear) asks here first. "Instead" always uses boost thrust,
-- "when out" only when the hotbar has no firework. Thrust is rocketTicks topped up to K.BOOST_TICKS, so it needs a glide.
K.boostInstead = false
K.boostWhenOut = false
K.BOOST_TICKS = 20

function K.boostThrust()
    local st = Controller.state
    if st and st.gliding then
        st.rocketTicks = math.max(st.rocketTicks or 0, K.BOOST_TICKS)
        return true
    end
    return false
end

function K.boostForFireworks(fwSlot)
    return K.boostInstead == true or (K.boostWhenOut == true and not fwSlot)
end

LuaUI.newSection(SettingsTab, "Elytra Boost As Fireworks")

LuaUI.createToggle(SettingsTab, nil, "Use Elytra Boost Instead Of Fireworks", "Elytra Mace and Elytra Spear thrust with Elytra Boost and never use a firework, even if you have some.", false, function(val)
    K.boostInstead = val
end)

LuaUI.createToggle(SettingsTab, nil, "Use Elytra Boost When Fireworks Run Out", "Uses fireworks while the hotbar has them, then switches to Elytra Boost thrust. Those features also start with no fireworks at all.", false, function(val)
    K.boostWhenOut = val
end)

-- Button placement | the old defaults (-510, -830, -910 pixels from the right edge) sat off the screen on narrow viewports, that is
-- why FLY did not show for some players. Anything off screen is moved into rows above the main row, and so is its default.
function K.btnClampAll()
    local cam = workspace.CurrentCamera
    local vx = cam and cam.ViewportSize.X or 800
    local cols = math.max(1, math.floor((vx - 100) / 80))
    local names = {}
    for name in pairs(K.floatReg) do table.insert(names, name) end
    table.sort(names)
    local n = 0
    local function off(pos)
        return pos.X.Scale == 1 and (vx + pos.X.Offset) < 8
    end
    for _, name in ipairs(names) do
        local reg = K.floatReg[name]
        local defOff = reg.def and off(reg.def)
        local curOff = off(reg.btn.Position)
        if defOff or curOff then
            local col, row = n % cols, math.floor(n / cols) + 1
            local fresh = UDim2.new(1, -90 - col * 80, 0.5, -row * 80)
            if defOff then reg.def = fresh end
            if curOff then reg.btn.Position = fresh end
            n = n + 1
        end
    end
    if n > 0 then K.autosaveDirty = true end
end

-- Target Whole Server | picks a random one of the three closest players (bounty players first), runs the chosen method on them
-- until they are dead, then moves on to the next. Whitelisted players are never picked.
K.srvOn = false
K.srvMethod = "Elytra Spear"
K.srvLast = 0
K.srvFails = 0
K.srvMethods = {"Elytra Spear", "Trident Mace", "Elytra Mace"}

function K.srvActive()
    return K.esTarget ~= nil or K.triTargetId ~= nil or elytraTargetId ~= nil
end

function K.srvPick()
    local st = Controller.state
    if not st then return nil end
    local list = {}
    for _, t in ipairs(World.targets()) do
        if t.model and t.feet then table.insert(list, {t = t, d = (t.feet - st.pos).Magnitude}) end
    end
    if #list == 0 then return nil end
    table.sort(list, function(x, y) return x.d < y.d end)
    for _, e in ipairs(list) do
        if K.bountyOfModel and K.bountyOfModel(e.t.model) then return e.t end
    end
    return list[math.random(1, math.min(3, #list))].t
end

function K.srvStart(t)
    if K.srvMethod == "Trident Mace" then
        K.triStart(t)
    elseif K.srvMethod == "Elytra Mace" then
        startElytraChain(t)
    else
        K.esStart(t)
    end
end

task.spawn(function()
    while not K.unloaded do
        task.wait(0.5)
        if K.srvOn and isAlive() and not K.srvActive() and os.clock() - K.srvLast >= 1 then
            local t = K.srvPick()
            if t then
                K.srvLast = os.clock()
                pcall(K.srvStart, t)
                if K.srvActive() then
                    K.srvFails = 0
                else
                    K.srvFails = K.srvFails + 1
                    K.srvLast = os.clock() + 3
                    if K.srvFails >= 3 then
                        K.srvOn = false
                        notify("Target Whole Server", "Stopped, the method could not start. Check the hotbar for it.")
                    end
                end
            end
        end
    end
end)

LuaUI.newSection(CombatTab, "Target Whole Server")

LuaUI.createToggle(CombatTab, nil, "Target Whole Server", "Picks a random one of the closest players and goes at them with the method below until they die, then the next one. Turn it off before using a method button by hand.", false, function(val)
    K.srvOn = val
    K.srvFails = 0
    if not val then
        if K.esTarget then K.esStop(nil) end
        if K.triTargetId then K.triStop(nil) end
        if elytraTargetId then stopElytraChain() end
    end
end)

LuaUI.createDropdown(CombatTab, nil, "Server Target Method", K.srvMethods, "Elytra Spear", function(val)
    if type(val) == "string" then K.srvMethod = val end
end, "Elytra Spear, Trident Mace or Elytra Mace.")

-- Bounty | only the owner role can place one. Entries live in the owner's saved file; a hosted JSON list (Bounty List URL)
-- is how everyone else gets them. A player on the list who is in the server triggers a notification once.
K.bounties = {}
K.bountyRemote = {}
K.bountyUrl = ""
K.bountySeen = {}
K.bountyForm = {who = "", reason = "", price = ""}

do
    local saved = loadFromFile("bounties")
    if type(saved) == "table" then K.bounties = saved end
    local savedUrl = loadFromFile("bountyurl")
    if type(savedUrl) == "table" and type(savedUrl.url) == "string" then K.bountyUrl = savedUrl.url end
end

function K.bountyList()
    local out = {}
    for _, b in ipairs(K.bounties) do table.insert(out, b) end
    for _, b in ipairs(K.bountyRemote) do table.insert(out, b) end
    return out
end

function K.bountyMatchPlayer(b, plr)
    if b.id and plr.UserId == b.id then return true end
    if b.user then
        local u = tostring(b.user):lower()
        return plr.Name:lower() == u or plr.DisplayName:lower() == u
    end
    return false
end

function K.bountyOfModel(model)
    if not model then return nil end
    local n = model.Name:lower()
    local dn = tostring(model:GetAttribute("DisplayName") or ""):lower()
    for _, b in ipairs(K.bountyList()) do
        if b.user then
            local u = tostring(b.user):lower()
            if u == n or u == dn then return b end
        end
        if b.id then
            local plr = Players:GetPlayerByUserId(b.id)
            if plr and plr.Name:lower() == n then return b end
        end
    end
    return nil
end

function K.bountyFetch()
    if K.bountyUrl == "" then return end
    local ok, body = pcall(function() return game:HttpGet(K.bountyUrl, true) end)
    if not ok or type(body) ~= "string" then return end
    local okJ, data = pcall(EspHttp.JSONDecode, EspHttp, body)
    if not okJ or type(data) ~= "table" then return end
    local list = {}
    for _, b in ipairs(data) do
        if type(b) == "table" and (b.user or b.id) then
            table.insert(list, {user = b.user, id = tonumber(b.id), reason = tostring(b.reason or ""), price = b.price ~= nil and tostring(b.price) or ""})
        end
    end
    K.bountyRemote = list
end

task.spawn(function()
    while not K.unloaded do
        pcall(K.bountyFetch)
        task.wait(60)
    end
end)

task.spawn(function()
    while not K.unloaded do
        for _, plr in ipairs(Players:GetPlayers()) do
            if plr ~= LP and not K.bountySeen[plr.UserId] then
                for _, b in ipairs(K.bountyList()) do
                    if K.bountyMatchPlayer(b, plr) then
                        K.bountySeen[plr.UserId] = true
                        notify("Bounty", plr.Name .. " is in the server. " .. tostring(b.price) .. " for: " .. tostring(b.reason) .. ". Attack him.")
                        break
                    end
                end
            end
        end
        task.wait(3)
    end
end)

track(Players.PlayerRemoving:Connect(function(plr)
    K.bountySeen[plr.UserId] = nil
end))

K.BountyTab = LuaUI.createTab("Bounty", "target")

LuaUI.newSection(K.BountyTab, "Bounty List")

LuaUI.createButton(K.BountyTab, "Show Bounties", function()
    local list = K.bountyList()
    if #list == 0 then
        notify("Bounty", "No bounties")
        return
    end
    for i = 1, math.min(#list, 8) do
        local b = list[i]
        notify("Bounty " .. i, tostring(b.user or b.id) .. " | " .. tostring(b.price) .. " | " .. tostring(b.reason))
    end
end, false, true, nil, nil)

LuaUI.createButton(K.BountyTab, "Attack Bounty Target", function()
    local best, bestD = nil, math.huge
    local st = Controller.state
    for _, t in ipairs(World.targets()) do
        if t.model and st and K.bountyOfModel(t.model) then
            local d = (t.feet - st.pos).Magnitude
            if d < bestD then best, bestD = t, d end
        end
    end
    if not best then
        notify("Bounty", "No bounty player in range")
        return
    end
    K.srvStart(best)
end, false, true, "Starts the Server Target Method on the nearest bounty player in the server.", nil)

LuaUI.createTextInput(K.BountyTab, "https://...", "Bounty List URL", "A link to a JSON list the owner hosts, so every player gets the same bounties. Format: [{\"user\":\"name\",\"id\":123,\"reason\":\"why\",\"price\":5000}]", K.bountyUrl, function(text)
    K.bountyUrl = tostring(text or "")
    saveToFile("bountyurl", {url = K.bountyUrl})
    task.spawn(function() pcall(K.bountyFetch) end)
end)

if ROLE.isOwner() then
    LuaUI.newSection(K.BountyTab, "Place Bounty (owner)")

    LuaUI.createTextInput(K.BountyTab, "username or id", "Player", "Username or user id.", "", function(text)
        K.bountyForm.who = tostring(text or "")
    end)

    LuaUI.createTextInput(K.BountyTab, "reason", "Reason", nil, "", function(text)
        K.bountyForm.reason = tostring(text or "")
    end)

    LuaUI.createTextInput(K.BountyTab, "5000 or a Netherite set", "Price", nil, "", function(text)
        K.bountyForm.price = tostring(text or "")
    end)

    LuaUI.createButton(K.BountyTab, "Place Bounty", function()
        local f = K.bountyForm
        local who = f.who:gsub("^%s+", "")
        who = who:gsub("%s+$", "")
        if who == "" or f.price:gsub("%s", "") == "" then
            notify("Bounty", "Player and a price are needed")
            return
        end
        local entry = {reason = f.reason, price = f.price}
        if who:match("^%d+$") then entry.id = tonumber(who) else entry.user = who end
        table.insert(K.bounties, entry)
        saveToFile("bounties", K.bounties)
        notify("Bounty", "Placed on " .. who .. " for " .. tostring(f.price))
    end, false, true, nil, nil)

    LuaUI.createButton(K.BountyTab, "Remove Last Bounty", function()
        local removed = table.remove(K.bounties)
        saveToFile("bounties", K.bounties)
        notify("Bounty", removed and "Removed the last bounty" or "No bounties to remove")
    end, false, true, nil, nil)

    LuaUI.createButton(K.BountyTab, "Copy Bounty JSON", function()
        local json = EspHttp:JSONEncode(K.bounties)
        if setclipboard then
            setclipboard(json)
            notify("Bounty", "Copied")
        else
            notify("Bounty", "setclipboard is not available here")
        end
    end, false, true, "Copies the list in the format the Bounty List URL expects, to paste into the file you host.", nil)
else
    LuaUI.newSection(K.BountyTab, "Place Bounty")
    LuaUI.createButton(K.BountyTab, "Owner Only", function()
        notify("Bounty", "Only the owner can place bounties")
    end, false, true, "Only the owner can place bounties.", nil)
end

-- Optimization | No Fog, No Rain, Potato Mode. Everything changed is remembered and put back when the toggle goes off.
K.LIGHT = game:GetService("Lighting")
K.fogOn, K.rainOn, K.potatoOn = false, false, false
K.fogSaved = nil
K.rainSaved = setmetatable({}, {__mode = "k"})
K.potato = {on = false, fx = setmetatable({}, {__mode = "k"}), emit = setmetatable({}, {__mode = "k"}), shadow = setmetatable({}, {__mode = "k"})}

function K.fogApply(on)
    local L = K.LIGHT
    if on then
        if not K.fogSaved then
            K.fogSaved = {start = L.FogStart, finish = L.FogEnd, atm = {}}
            for _, a in ipairs(L:GetChildren()) do
                if a:IsA("Atmosphere") then K.fogSaved.atm[a] = {a.Density, a.Haze} end
            end
        end
        L.FogStart = 9e8
        L.FogEnd = 1e9
        for a in pairs(K.fogSaved.atm) do
            a.Density = 0
            a.Haze = 0
        end
    elseif K.fogSaved then
        L.FogStart = K.fogSaved.start
        L.FogEnd = K.fogSaved.finish
        for a, v in pairs(K.fogSaved.atm) do
            if a.Parent then
                a.Density = v[1]
                a.Haze = v[2]
            end
        end
        K.fogSaved = nil
    end
end

function K.rainMatch(name)
    local l = tostring(name):lower()
    return l:find("rain", 1, true) ~= nil and not l:find("terrain", 1, true) and not l:find("rainbow", 1, true)
end

function K.rainOff(d)
    if K.rainSaved[d] ~= nil then return end
    if d:IsA("PostEffect") or d:IsA("ParticleEmitter") or d:IsA("Beam") then
        K.rainSaved[d] = d.Enabled
        d.Enabled = false
    elseif d:IsA("Sound") then
        K.rainSaved[d] = d.Volume
        d.Volume = 0
    end
end

function K.rainApply(on)
    if on then
        for _, d in ipairs(K.LIGHT:GetChildren()) do
            if d:IsA("PostEffect") and K.rainMatch(d.Name) then K.rainOff(d) end
        end
        for _, d in ipairs(workspace:GetDescendants()) do
            if (d:IsA("ParticleEmitter") or d:IsA("Beam") or d:IsA("Sound")) and (K.rainMatch(d.Name) or (d.Parent and K.rainMatch(d.Parent.Name))) then
                K.rainOff(d)
            end
        end
    else
        for d, v in pairs(K.rainSaved) do
            if d.Parent then
                if d:IsA("Sound") then d.Volume = v else d.Enabled = v end
            end
            K.rainSaved[d] = nil
        end
    end
end

K.EMIT = {"ParticleEmitter", "Trail", "Beam", "Smoke", "Fire", "Sparkles"}

function K.isEmitter(d)
    for _, c in ipairs(K.EMIT) do
        if d:IsA(c) then return true end
    end
    return false
end

function K.potatoApply(on)
    local L, P = K.LIGHT, K.potato
    if on then
        if not P.on then
            P.on = true
            P.shadows = L.GlobalShadows
            pcall(function() P.quality = settings().Rendering.QualityLevel end)
            pcall(function()
                local t = workspace.Terrain
                P.terrain = {t.Decoration, t.WaterReflectance, t.WaterWaveSize}
            end)
        end
        L.GlobalShadows = false
        pcall(function() settings().Rendering.QualityLevel = Enum.QualityLevel.Level01 end)
        pcall(function()
            local t = workspace.Terrain
            t.Decoration = false
            t.WaterReflectance = 0
            t.WaterWaveSize = 0
        end)
        for _, e in ipairs(L:GetChildren()) do
            if e:IsA("PostEffect") and P.fx[e] == nil then
                P.fx[e] = e.Enabled
                e.Enabled = false
            end
        end
        task.spawn(function()
            local n = 0
            for _, d in ipairs(workspace:GetDescendants()) do
                if not K.potatoOn then return end
                if K.isEmitter(d) then
                    if P.emit[d] == nil then
                        P.emit[d] = d.Enabled
                        d.Enabled = false
                    end
                elseif d:IsA("BasePart") and d.CastShadow and P.shadow[d] == nil then
                    P.shadow[d] = true
                    d.CastShadow = false
                end
                n = n + 1
                if n % 400 == 0 then task.wait() end
            end
        end)
    elseif P.on then
        P.on = false
        L.GlobalShadows = P.shadows
        if P.quality then pcall(function() settings().Rendering.QualityLevel = P.quality end) end
        if P.terrain then
            pcall(function()
                local t = workspace.Terrain
                t.Decoration, t.WaterReflectance, t.WaterWaveSize = P.terrain[1], P.terrain[2], P.terrain[3]
            end)
        end
        for e, v in pairs(P.fx) do
            if e.Parent then e.Enabled = v end
            P.fx[e] = nil
        end
        for d, v in pairs(P.emit) do
            if d.Parent then d.Enabled = v end
            P.emit[d] = nil
        end
        for d in pairs(P.shadow) do
            if d.Parent then d.CastShadow = true end
            P.shadow[d] = nil
        end
    end
end

track(workspace.DescendantAdded:Connect(function(d)
    if K.unloaded then return end
    if K.potatoOn then
        if K.isEmitter(d) then
            if K.potato.emit[d] == nil then
                K.potato.emit[d] = d.Enabled
                d.Enabled = false
            end
        elseif d:IsA("BasePart") and d.CastShadow and K.potato.shadow[d] == nil then
            K.potato.shadow[d] = true
            d.CastShadow = false
        end
    end
    if K.rainOn and (d:IsA("ParticleEmitter") or d:IsA("Beam") or d:IsA("Sound")) and (K.rainMatch(d.Name) or (d.Parent and K.rainMatch(d.Parent.Name))) then
        K.rainOff(d)
    end
end))

task.spawn(function()
    while not K.unloaded do
        task.wait(1)
        if K.fogOn then pcall(K.fogApply, true) end
        if K.rainOn then
            for _, d in ipairs(K.LIGHT:GetChildren()) do
                if d:IsA("PostEffect") and K.rainMatch(d.Name) then K.rainOff(d) end
            end
        end
        if K.potatoOn then
            pcall(function() K.LIGHT.GlobalShadows = false end)
            for _, e in ipairs(K.LIGHT:GetChildren()) do
                if e:IsA("PostEffect") and K.potato.fx[e] == nil then
                    K.potato.fx[e] = e.Enabled
                    e.Enabled = false
                end
            end
        end
    end
end)

LuaUI.newSection(MiscTab, "Optimization")

LuaUI.createToggle(MiscTab, nil, "No Fog", "Pushes the fog out of range and zeroes the atmosphere haze. Put back when turned off.", false, function(val)
    K.fogOn = val
    pcall(K.fogApply, val)
end)

LuaUI.createToggle(MiscTab, nil, "No Rain", "Switches off the rain tint (GameRainLight) and any rain particles, beams and sounds. Put back when turned off.", false, function(val)
    K.rainOn = val
    pcall(K.rainApply, val)
end)

LuaUI.createToggle(MiscTab, nil, "Potato Mode", "Lowest render quality, no shadows, no post effects, no particles, trails or beams, plain terrain. Put back when turned off.", false, function(val)
    K.potatoOn = val
    pcall(K.potatoApply, val)
end)

task.delay(1.5, function()
    if not K.unloaded then pcall(K.btnClampAll) end
end)
pcall(K.btnClampAll)

-- Hit fixes | closing in at rocket speed (1.5 blocks a tick) is why the mace and spear swings went past the target: the server sees you
-- late and far. Inside K.STRIKE_RANGE blocks the sideways speed is capped (the rocket tops out at 1.5) and the thrust stops.
-- The Elytra Mace chain, the spear charge and Auto Mace while gliding all use it. Up and down speed is left alone.
K.govOn = false
K.STRIKE_RANGE = 16
K.STRIKE_CAP = 0.9
K.SPEAR_CAP = 1.1
K.DIVE_LEAD = 6

function K.govern(state, cap)
    if not K.govOn then return end
    local v = state.vel
    local h = math.sqrt(v.X * v.X + v.Z * v.Z)
    if h > cap then
        local k = cap / h
        state.vel = Vector3.new(v.X * k, v.Y, v.Z * k)
    end
    state.rocketTicks = 0
end

function K.governTick(state)
    if not Cfg.AutoMace or elytraTargetId or K.triTargetId or K.esTarget then return end
    if not state or not isAlive() or not state.gliding then return end
    if getClosestTarget(K.STRIKE_RANGE, 360) then K.govern(state, K.STRIKE_CAP) end
end

table.insert(Controller.beforeTick, 6, K.governTick)

LuaUI.newSection(SettingsTab, "Mace and Spear Hits")

LuaUI.createToggle(SettingsTab, nil, "Slow Down Near Target", "Caps your sideways speed and stops the boost thrust close to the target, so mace and spear swings land instead of flying past. Off by default because it makes the elytra slower. Turn it on if your hits miss.", false, function(val)
    K.govOn = val
end)

LuaUI.createSlider(SettingsTab, nil, "Slowdown Range", 8, 30, 16, "", function(val)
    K.STRIKE_RANGE = math.floor(val)
end, 1, "Blocks from the target where your sideways speed is capped and the boost thrust stops. Elytra Mace, spear charge and Auto Mace while gliding.")

LuaUI.createSlider(SettingsTab, nil, "Mace Speed Cap (tenths of a block per tick)", 4, 15, 9, "", function(val)
    K.STRIKE_CAP = val / 10
end, 1, "9 is 0.9 blocks a tick. Higher is faster but misses more.")

LuaUI.createSlider(SettingsTab, nil, "Spear Speed Cap (tenths of a block per tick)", 4, 15, 11, "", function(val)
    K.SPEAR_CAP = val / 10
end, 1, "11 is 1.1 blocks a tick, used while the spear charge is held.")

LuaUI.createSlider(SettingsTab, nil, "Elytra Mace Height", 8, 40, 14, "", function(val)
    EL.height = math.floor(val)
end, 1, "Blocks above the target the chain climbs to before it dives. Higher is more mace damage.")

LuaUI.createSlider(SettingsTab, nil, "Auto Mace Dive Lead", 2, 12, 6, "", function(val)
    K.DIVE_LEAD = math.floor(val)
end, 1, "Blocks past reach where a gliding Auto Mace starts the dive that takes the elytra off.")

-- Aimbot | moves the real camera (yaw and pitch) toward the best aim point of the player closest to your crosshair, inside the
-- radius and the angle. Speed is the share of the gap closed each tick. Not used while a chain feature is running.
K.aimOn = false
K.aimRadius = 30
K.aimSpeed = 30
K.aimAngle = 45

function K.aimTick(state)
    if not K.aimOn or not state or not isAlive() then return end
    if elytraTargetId or K.esTarget or K.triTargetId then return end
    local eye = Controller.eye()
    if not eye then return end
    local look = Controller.look()
    local bestAng, bestYaw, bestPitch = math.rad(K.aimAngle), nil, nil
    for _, t in ipairs(World.targets()) do
        if t.model and t.feet then
            local d = (t.feet - state.pos).Magnitude
            if d <= K.aimRadius then
                local _, ay, ap = getBestAimPointAndAngles(eye, t)
                local dir = CFrame.fromEulerAnglesYXZ(ap, ay, 0).LookVector
                local ang = math.acos(math.clamp(look:Dot(dir), -1, 1))
                if ang <= bestAng then
                    local wall = World.blockRay(eye, dir, d, {"Solid"})
                    if not wall or wall.dist >= d - 1.5 then
                        bestAng, bestYaw, bestPitch = ang, ay, ap
                    end
                end
            end
        end
    end
    if not bestYaw then return end
    local a = math.clamp(K.aimSpeed / 100, 0.02, 1)
    Controller.yaw = Controller.yaw + K.headAngle(Controller.yaw, bestYaw) * a
    Controller.pitch = math.clamp(Controller.pitch + (bestPitch - Controller.pitch) * a, -1.5, 1.5)
end

table.insert(Controller.beforeTick, 1, K.aimTick)

LuaUI.newSection(CombatTab, "Aimbot")

LuaUI.createToggle(CombatTab, nil, "Aimbot", "Turns your camera toward the player closest to your crosshair, inside the radius and angle below.", false, function(val)
    K.aimOn = val
end)

LuaUI.createSlider(CombatTab, nil, "Aimbot Radius", 5, 120, 30, "", function(val)
    K.aimRadius = math.floor(val)
end, 1, "Blocks. Players farther than this are ignored.")

LuaUI.createSlider(CombatTab, nil, "Aimbot Speed", 1, 100, 30, "", function(val)
    K.aimSpeed = math.floor(val)
end, 1, "How much of the gap to the player is closed each tick. 100 snaps, low is smooth.")

LuaUI.createSlider(CombatTab, nil, "Aimbot Angle", 5, 180, 45, "", function(val)
    K.aimAngle = math.floor(val)
end, 1, "Degrees. A player must be within this angle of your crosshair to be targeted.")

-- Lunge FX | the game's own lunge sound plays when the LUNGE button fires, and K.lungeBoost adds sideways speed along your look
K.lungeSoundOn = true
K.lungeSoundId = 140365441301368
K.lungeBoost = 0

function K.lungeFx()
    if K.lungeSoundOn then
        local snd = Instance.new("Sound")
        snd.SoundId = "rbxassetid://" .. K.lungeSoundId
        snd.Volume = 1
        snd.Parent = game:GetService("SoundService")
        snd:Play()
        game:GetService("Debris"):AddItem(snd, 4)
    end
    if K.lungeBoost > 0 then
        local st = Controller.state
        if st then
            local yaw = Controller.yaw
            st.vel = st.vel + Vector3.new(-math.sin(yaw), 0, -math.cos(yaw)) * K.lungeBoost
        end
    end
end

LuaUI.newSection(SettingsTab, "Lunge Sound and Speed")

LuaUI.createToggle(SettingsTab, nil, "Lunge Sound", "Plays the whoosh when the LUNGE button fires.", true, function(val)
    K.lungeSoundOn = val
end)

LuaUI.createSlider(SettingsTab, nil, "Lunge Speed Boost (tenths of a block per tick)", 0, 20, 0, "", function(val)
    K.lungeBoost = val / 10
end, 1, "Extra forward speed on top of the game's own lunge. 0 is off, 10 adds a full block a tick.")

-- Small Hitbox | the state packet carries spin, and the shared Physics.height uses the short glide height whenever spin is above
-- zero, so you walk normally while the hitbox stays the glide size. Only the packet is changed, your own camera and eye are not.
K.smallHit = false

LuaUI.newSection(SettingsTab, "Small Hitbox")

LuaUI.createToggle(SettingsTab, nil, "Small Hitbox", "Keeps your hitbox at the short glide size while you walk normally. Others may see the spin pose.", false, function(val)
    K.smallHit = val
end)

-- Wanted on ESP | a player on the bounty list gets a red WANTED line under their ESP name with the price and reason
function K.bountyOfPlayer(plr)
    for _, b in ipairs(K.bountyList()) do
        if K.bountyMatchPlayer(b, plr) then return b end
    end
    return nil
end

function K.richSafe(text)
    text = tostring(text):gsub("&", "&amp;")
    text = text:gsub("<", "&lt;")
    return (text:gsub(">", "&gt;"))
end

task.spawn(function()
    while not K.unloaded do
        for plr, parts in pairs(espParts) do
            local label = parts.wantedLabel
            if label and label.Parent then
                local b = K.bountyOfPlayer(plr)
                local text = ""
                if b then
                    text = '<font color="#ff3030">WANTED</font> ' .. K.richSafe(b.price) .. ' | ' .. K.richSafe(b.reason)
                end
                if label.Text ~= text then label.Text = text end
            end
        end
        task.wait(1)
    end
end)

-- Walk Speed | scales your sideways speed a little each tick while you walk on the ground, tuned for the usual ground friction so
-- 200 percent lands near double the normal pace. Capped at K.WALK_CAP blocks a tick. 100 is off.
K.walkPct = 100
K.WALK_CAP = 0.9

function K.walkTick(state)
    if K.walkPct <= 100 or not state or not isAlive() then return end
    if not state.onGround or state.flying or state.gliding or (state.spinTicks or 0) > 0 then return end
    local v = state.vel
    local h = math.sqrt(v.X * v.X + v.Z * v.Z)
    if h < 0.02 then return end
    local g = (1 - 0.454 / (K.walkPct / 100)) / 0.546
    local nh = math.min(h * g, K.WALK_CAP)
    if nh > h then
        local k = nh / h
        state.vel = Vector3.new(v.X * k, v.Y, v.Z * k)
    end
end

table.insert(Controller.beforeTick, 7, K.walkTick)

LuaUI.createSlider(MainTab, nil, "Walk Speed (percent)", 100, 300, 100, "", function(val)
    K.walkPct = val
end, 5, "Faster walking on the ground. 100 is normal and off, 200 is about double. The server may pull you back if it is set too high.")

-- Armor HUD | moves the game's own ArmorStatus frame (the durability numbers) into a gui of its own, so it stays up
-- even with the rest of the HUD hidden. Turning it off puts the frame back where it was.
K.armorOn = false
K.armorFrame = nil
K.armorHome = nil
K.armorGui = nil

function K.armorApply()
    local pg = LP:FindFirstChild("PlayerGui")
    if not pg then return end
    if K.armorOn then
        local frame = K.armorFrame
        if not frame or not frame.Parent then
            K.armorFrame, K.armorHome = nil, nil
            frame = pg:FindFirstChild("ArmorStatus", true)
        end
        if not frame then return end
        if not K.armorGui or not K.armorGui.Parent then
            K.armorGui = Instance.new("ScreenGui")
            K.armorGui.Name = "ManeArmorHud"
            K.armorGui.ResetOnSpawn = false
            K.armorGui.DisplayOrder = 50
            K.armorGui.Parent = pg
        end
        if frame.Parent ~= K.armorGui then
            if not K.armorHome then
                K.armorHome = {parent = frame.Parent, pos = frame.Position, anchor = frame.AnchorPoint}
            end
            K.armorFrame = frame
            frame.AnchorPoint = Vector2.new(1, 0)
            frame.Position = UDim2.new(1, -12, 0, 12)
            frame.Parent = K.armorGui
        end
    elseif K.armorFrame and K.armorHome then
        local frame, home = K.armorFrame, K.armorHome
        if frame.Parent and home.parent and home.parent.Parent then
            frame.AnchorPoint = home.anchor
            frame.Position = home.pos
            frame.Parent = home.parent
        end
        K.armorFrame, K.armorHome = nil, nil
    end
end

-- Kill effects | the game's own KillEffects.play, run locally when your kill lands ("killed" event), so only you see it
K.kfxOn = false
K.kfxName = "lightning"
K.kfxEffects = {"lightning", "rainbow_burst", "soul_pyre", "gust_tornado", "sculk_shriek", "ender_rift", "meteor", "dragon_breath", "amethyst"}
K.kfxSeen = {}

function K.kfxPlay(effect, studPos, id, model)
    local ok, KF = pcall(resolveModule, Client, "Effects.KillEffects")
    if not ok or type(KF) ~= "table" or type(KF.play) ~= "function" then
        notify("Kill Effects", "KillEffects module not found")
        return false
    end
    if model and not model.Parent then model = nil end
    local ok2, err = pcall(KF.play, effect, studPos, id, model)
    if not ok2 then
        notify("Kill Effects", tostring(err):sub(1, 90))
        return false
    end
    return true
end

function K.kfxTick(state)
    if K.unloaded or not K.kfxOn then return end
    for _, t in ipairs(K.targetsOrig()) do
        local m = t.model
        if m then
            local rec = {feet = t.feet, height = t.height, id = t.id, model = m, t = Controller.tickCount}
            K.kfxSeen[m.Name:lower()] = rec
            local dn = m:GetAttribute("DisplayName")
            if dn then K.kfxSeen[tostring(dn):lower()] = rec end
        end
    end
end

table.insert(Controller.beforeTick, 9, K.kfxTick)

Net.on("killed", function(p)
    if K.unloaded or not K.kfxOn then return end
    local victim = type(p) == "table" and tostring(p.victim or ""):lower() or ""
    local rec = K.kfxSeen[victim]
    if not rec then
        local newest = -1
        for _, r in pairs(K.kfxSeen) do
            if r.t > newest then rec, newest = r, r.t end
        end
        if rec and Controller.tickCount - rec.t > 100 then rec = nil end
    end
    local pos
    if rec then
        pos = (rec.feet + Vector3.new(0, rec.height * 0.5, 0)) * Config.BLOCK
    else
        local eye = Controller.eye()
        if not eye then return end
        pos = (eye + Controller.look() * 4 - Vector3.new(0, 1.5, 0)) * Config.BLOCK
    end
    K.kfxPlay(K.kfxName, pos, rec and rec.id, rec and rec.model)
end)

-- Weapon skins | sets the WSkins attribute the game's WeaponSkinFX reads from your character. The attribute is local to your
-- client, so only you see it. Re-applied twice a second in case the server writes it back.
K.wskinOn = false
K.wskinWeapons = "none"
K.wskinArmor = "none"
K.wskinSaved = false
K.wskinOrig = nil

function K.wskinApply()
    local char = LP.Character
    if not char then return end
    if K.wskinOn and (K.wskinWeapons ~= "none" or K.wskinArmor ~= "none") then
        if not K.wskinSaved then
            K.wskinOrig = char:GetAttribute("WSkins")
            K.wskinSaved = true
        end
        local set = {}
        if K.wskinWeapons ~= "none" then
            for _, kind in ipairs({"sword", "axe", "spear", "mace"}) do set[kind] = K.wskinWeapons end
        end
        if K.wskinArmor ~= "none" then
            set.armor = K.wskinArmor
            set.elytra = K.wskinArmor
        end
        local json = game:GetService("HttpService"):JSONEncode(set)
        if char:GetAttribute("WSkins") ~= json then char:SetAttribute("WSkins", json) end
    elseif K.wskinSaved then
        char:SetAttribute("WSkins", K.wskinOrig)
        K.wskinSaved = false
    end
end

-- Skin changer | clones the game's own SurfaceAppearance for the skin (Assets.Skins.SkinLooks or BotLooks) into your Skin_ mesh
-- parts, the way the game skins a rig, and sets the Skin attribute the first person arm reads. Client only. A TextureID on
-- those meshes came out black, the game paints them with a SurfaceAppearance.
K.skinOn = false
K.skinSA = nil
K.skinKey = nil
K.skinAttr = nil
K.skinSlim = false
K.skinStore = setmetatable({}, {__mode = "k"})
K.skinAttrSaved = false
K.skinAttrOrig = nil
K.skinSlimOrig = nil

function K.skinRestore(char)
    for part, saved in pairs(K.skinStore) do
        if part.Parent then
            for _, c in ipairs(part:GetChildren()) do
                if c:IsA("SurfaceAppearance") and c:GetAttribute("ManeSkin") then c:Destroy() end
            end
            if saved.sa and not saved.sa.Parent then saved.sa.Parent = part end
        end
        K.skinStore[part] = nil
    end
    if K.skinAttrSaved and char then
        char:SetAttribute("Skin", K.skinAttrOrig)
        char:SetAttribute("SkinSlim", K.skinSlimOrig)
    end
    K.skinAttrSaved = false
end

function K.skinApply()
    local char = LP.Character
    if not char then return end
    if not (K.skinOn and K.skinSA) then
        if next(K.skinStore) ~= nil or K.skinAttrSaved then K.skinRestore(char) end
        return
    end
    if K.skinAttr then
        if not K.skinAttrSaved then
            K.skinAttrOrig = char:GetAttribute("Skin")
            K.skinSlimOrig = char:GetAttribute("SkinSlim")
            K.skinAttrSaved = true
        end
        if char:GetAttribute("Skin") ~= K.skinAttr then char:SetAttribute("Skin", K.skinAttr) end
        if char:GetAttribute("SkinSlim") ~= K.skinSlim then char:SetAttribute("SkinSlim", K.skinSlim) end
    end
    for _, d in ipairs(char:GetDescendants()) do
        if d:IsA("MeshPart") and d.Name:match("^Skin_") then
            local saved = K.skinStore[d]
            if not saved then
                saved = {}
                K.skinStore[d] = saved
            end
            local cur = d:FindFirstChildOfClass("SurfaceAppearance")
            if not (cur and cur:GetAttribute("ManeSkin") == K.skinKey) then
                if cur then
                    if cur:GetAttribute("ManeSkin") then
                        cur:Destroy()
                    else
                        saved.sa = cur
                        cur.Parent = nil
                    end
                end
                local clone = K.skinSA:Clone()
                clone:SetAttribute("ManeSkin", K.skinKey)
                clone.Parent = d
            end
        end
    end
end

function K.slowTick()
    K.wskinApply()
    if K.armorOn or K.armorFrame then K.armorApply() end
end

task.spawn(function()
    while not K.unloaded do
        pcall(K.slowTick)
        task.wait(0.5)
    end
end)

task.spawn(function()
    while not K.unloaded do
        pcall(K.skinApply)
        task.wait(0.1)
    end
end)

LuaUI.newSection(VisualTab, "Armor HUD")

LuaUI.createToggle(VisualTab, nil, "Armor HUD", "Keeps the armor durability HUD on screen even when the rest of the HUD is hidden.", false, function(val)
    K.armorOn = val
    pcall(K.armorApply)
end)

LuaUI.newSection(VisualTab, "Kill Effects (only you see them)")

LuaUI.createToggle(VisualTab, nil, "Kill Effects", "Plays the chosen game kill effect on the spot where your kill lands. Local only.", false, function(val)
    K.kfxOn = val
end)

LuaUI.createDropdown(VisualTab, nil, "Kill Effect", K.kfxEffects, "lightning", function(val)
    if type(val) == "string" then K.kfxName = val end
end, "lightning, rainbow_burst, soul_pyre, gust_tornado, sculk_shriek, ender_rift, meteor, dragon_breath or amethyst.")

LuaUI.createButton(VisualTab, "Preview Kill Effect", function()
    local eye = Controller.eye()
    if not eye then return end
    local pos = eye + Controller.look() * 6 - Vector3.new(0, 1.5, 0)
    K.kfxPlay(K.kfxName, pos * Config.BLOCK, nil, nil)
end, false, true, nil, nil)

LuaUI.newSection(VisualTab, "Weapon Skins (only you see them)")

LuaUI.createToggle(VisualTab, nil, "Weapon Skins", "Shows the chosen weapon and armor skin sets on your own gear. Local only.", false, function(val)
    K.wskinOn = val
    pcall(K.wskinApply)
end)

LuaUI.createDropdown(VisualTab, nil, "Weapon Skin Set", {"none", "frost", "inferno", "void", "celestial"}, "none", function(val)
    if type(val) == "string" then K.wskinWeapons = val end
end, "Sword, axe, spear and mace.")

LuaUI.createDropdown(VisualTab, nil, "Armor + Elytra Skin Set", {"none", "frost", "inferno", "void", "celestial"}, "none", function(val)
    if type(val) == "string" then K.wskinArmor = val end
end, "Armor and elytra.")

LuaUI.newSection(VisualTab, "Skin Changer (only you see it)")

K.skinNames = {}
K.skinSource = {}
K.skinData = nil
do
    local okSk, SkinsMod = pcall(resolveModule, Shared, "Data.Cosmetics.Skins")
    if okSk and type(SkinsMod) == "table" then K.skinData = SkinsMod end
    local assets = Shared:FindFirstChild("Assets")
    local skins = assets and assets:FindFirstChild("Skins")
    if skins then
        for _, folderName in ipairs({"SkinLooks", "BotLooks"}) do
            local f = skins:FindFirstChild(folderName)
            if f then
                for _, sa in ipairs(f:GetChildren()) do
                    if sa:IsA("SurfaceAppearance") and not K.skinSource[sa.Name] then
                        K.skinSource[sa.Name] = sa
                        table.insert(K.skinNames, sa.Name)
                    end
                end
            end
        end
    end
    table.sort(K.skinNames, function(x, y) return x:lower() < y:lower() end)
end

LuaUI.createToggle(VisualTab, nil, "Skin Changer", "Wears the skin picked below (or the custom texture). Local only.", false, function(val)
    K.skinOn = val
    pcall(K.skinApply)
end)

if #K.skinNames > 0 then
    LuaUI.createDropdown(VisualTab, nil, "Skin", K.skinNames, K.skinNames[1], function(val)
        local sa = K.skinSource[val]
        if not sa then return end
        K.skinSA = sa
        K.skinKey = val
        local d = K.skinData and K.skinData[val]
        K.skinAttr = type(d) == "table" and val or nil
        K.skinSlim = type(d) == "table" and d.slim == true
        pcall(K.skinApply)
    end, "Every skin the game ships, player and bot skins.")
end

LuaUI.createTextInput(VisualTab, "rbxassetid://123456789", "Custom Skin Texture ID", "Any Roblox image asset id for a 64x64 skin texture. Overrides the skin picked above.", "", function(text)
    local digits = tostring(text or ""):match("%d+")
    if digits then
        local sa = Instance.new("SurfaceAppearance")
        sa.ColorMap = "rbxassetid://" .. digits
        K.skinSA = sa
        K.skinKey = "custom:" .. digits
        K.skinAttr = nil
        pcall(K.skinApply)
    end
end)


function MINI.stackAt(n)
    if n <= 9 then return Hands.inv.hotbar[n] end
    return Hands.inv.inventory[n - 10]
end

function MINI.refresh()
    if not MINI.slots then return end
    for n, data in pairs(MINI.slots) do
        setSlot(data, MINI.stackAt(n))
        data.slot.BackgroundTransparency = (MINI.sel == n) and 0.55 or 1
    end
end

function MINI.move(src, dst)
    MINI.moving = true
    pcall(function()
        Net.send({a = "inv", op = "open"})
        task.wait(0.1)
        invClick(src)
        if waitFor(function() return Hands.inv.cursor ~= nil end, 0.8) then
            invClick(dst)
            waitFor(function() return MINI.stackAt(dst) ~= nil end, 0.8)
            if Hands.inv.cursor ~= nil then
                invClick(src)
                waitFor(function() return Hands.inv.cursor == nil end, 0.8)
            end
        end
        Net.send({a = "inv", op = "close"})
        task.wait(0.1)
    end)
    MINI.moving = false
    MINI.refresh()
end

function MINI.click(n)
    if MINI.moving or potionBusy or restocking or TT.busy then return end
    if not MINI.sel then
        if MINI.stackAt(n) then MINI.sel = n end
        MINI.refresh()
        return
    end
    if MINI.sel == n then
        MINI.sel = nil
        MINI.refresh()
        return
    end
    local src = MINI.sel
    MINI.sel = nil
    MINI.refresh()
    task.spawn(MINI.move, src, n)
end

MINI.slots = {}
MINI.sel = nil
MINI.moving = false

MINI.gui = Instance.new("ScreenGui")
MINI.gui.Name = "ManeMiniInv"
MINI.gui.ResetOnSpawn = false
MINI.gui.Enabled = false
MINI.gui.DisplayOrder = 6
MINI.gui.Parent = LP:WaitForChild("PlayerGui")

MINI.ok, MINI.err = pcall(function()
local miniFrame = Instance.new("Frame")
miniFrame.Size = UDim2.new(0, 284, 0, 190)
miniFrame.Position = UDim2.new(1, -300, 0.5, -95)
miniFrame.BackgroundColor3 = Color3.fromRGB(13, 13, 17)
miniFrame.BackgroundTransparency = 0.1
miniFrame.BorderSizePixel = 0
miniFrame.Parent = MINI.gui
local miniCorner = Instance.new("UICorner")
miniCorner.CornerRadius = UDim.new(0, 10)
miniCorner.Parent = miniFrame
local miniStroke = Instance.new("UIStroke")
miniStroke.Color = Color3.fromRGB(50, 50, 80)
miniStroke.Thickness = 1
miniStroke.Parent = miniFrame

local miniHeader = Instance.new("TextLabel")
miniHeader.Size = UDim2.new(1, 0, 0, 22)
miniHeader.BackgroundTransparency = 1
miniHeader.Font = Enum.Font.GothamBold
miniHeader.TextSize = 12
miniHeader.TextColor3 = Color3.fromRGB(235, 235, 240)
miniHeader.Text = "Inventory"
miniHeader.Parent = miniFrame

local miniHotbar = Instance.new("Frame")
miniHotbar.Position = UDim2.new(0, 13, 0, 26)
miniHotbar.Size = UDim2.new(1, -26, 0, 32)
miniHotbar.BackgroundTransparency = 1
miniHotbar.Parent = miniFrame
local hotLayout = Instance.new("UIListLayout")
hotLayout.FillDirection = Enum.FillDirection.Horizontal
hotLayout.SortOrder = Enum.SortOrder.LayoutOrder
hotLayout.Padding = UDim.new(0, 3)
hotLayout.Parent = miniHotbar

local miniGrid = Instance.new("Frame")
miniGrid.Position = UDim2.new(0, 13, 0, 66)
miniGrid.Size = UDim2.new(1, -26, 0, 108)
miniGrid.BackgroundTransparency = 1
miniGrid.Parent = miniFrame
local gridLayout = Instance.new("UIGridLayout")
gridLayout.CellSize = UDim2.new(0, 26, 0, 32)
gridLayout.CellPadding = UDim2.new(0, 3, 0, 3)
gridLayout.SortOrder = Enum.SortOrder.LayoutOrder
gridLayout.Parent = miniGrid

local function miniSlot(parent, order, n)
    local data = makeSlot(parent, order, 26, true)
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(1, 0, 1, 0)
    btn.BackgroundTransparency = 1
    btn.Text = ""
    btn.ZIndex = 20
    btn.Parent = data.slot
    btn.Activated:Connect(function() MINI.click(n) end)
    MINI.slots[n] = data
end

for i = 1, 9 do miniSlot(miniHotbar, i, i) end
for k = 1, 27 do miniSlot(miniGrid, k, k + 10) end

local miniDragging, miniDragStart, miniDragPos = false, nil, nil
K.miniFrame = miniFrame
miniHeader.InputBegan:Connect(function(i)
    if not K.ctl.on then return end
    if i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseButton1 then
        miniDragging = true
        miniDragStart = i.Position
        miniDragPos = miniFrame.Position
    end
end)
miniHeader.InputChanged:Connect(function(i)
    if miniDragging and (i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseMovement) then
        local d = i.Position - miniDragStart
        miniFrame.Position = UDim2.new(miniDragPos.X.Scale, miniDragPos.X.Offset + d.X, miniDragPos.Y.Scale, miniDragPos.Y.Offset + d.Y)
    end
end)
miniHeader.InputEnded:Connect(function(i)
    if i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseButton1 then
        miniDragging = false
    end
end)
miniHeader.Active = true

if type(Hands.onChanged) == "table" then table.insert(Hands.onChanged, MINI.refresh) end
MINI.clock = 0
track(RunService.Heartbeat:Connect(function(dt)
    if not MINI.gui.Enabled then return end
    MINI.clock = MINI.clock + dt
    if MINI.clock < 0.5 then return end
    MINI.clock = 0
    MINI.refresh()
end))
end)
if not MINI.ok then warn("[maneclient] mini inventory: " .. tostring(MINI.err)) end

do
    local savedRole = loadFromFile("rolecolor")
    if type(savedRole) == "table" then ROLE.apply(savedRole) end
end

if ROLE.url ~= "" then
    task.spawn(function()
        while ROLE.alive do
            local ok, body = pcall(function() return game:HttpGet(ROLE.url, true) end)
            if ok and type(body) == "string" then
                local okJ, data = pcall(EspHttp.JSONDecode, EspHttp, body)
                if okJ and type(data) == "table" then
                    if ROLE.isOwner() then data.owner = nil end
                    ROLE.apply(data)
                end
            end
            task.wait(60)
        end
    end)
end

if ROLE.isOwner() then
    local okOwner, errOwner = pcall(function()
    LuaUI.newSection(SettingsTab, "Owner")
    LuaUI.createColorpicker(SettingsTab, "Owner Tag Color", "Sets the color of your Owner tag.", ROLE.colors.owner, function(color)
        ROLE.colors.owner = color
        saveToFile("rolecolor", {owner = "#" .. color:ToHex()})
    end)
    LuaUI.createButton(SettingsTab, "Copy Color JSON", function()
        local ok = pcall(setclipboard, '{"owner":"#' .. ROLE.colors.owner:ToHex() .. '"}')
        notify("Owner", ok and "Color JSON copied" or "Clipboard is not available on this executor")
    end, false, true, "Copies the owner color as JSON for the shared color file.", "copy")
    end)
    if not okOwner then warn("[maneclient] owner color picker: " .. tostring(errOwner)) end
end

ROLE.gui = Instance.new("ScreenGui")
ROLE.gui.Name = "ManeRoleGui"
ROLE.gui.ResetOnSpawn = false
ROLE.gui.IgnoreGuiInset = true
ROLE.gui.DisplayOrder = 4
ROLE.gui.Parent = LP:WaitForChild("PlayerGui")

track(Players.PlayerRemoving:Connect(function(p)
    local t = ROLE.tags[p]
    if t then
        t:Destroy()
        ROLE.tags[p] = nil
    end
end))

track(RunService.RenderStepped:Connect(function()
    local cam = workspace.CurrentCamera
    if not cam then return end
    for _, player in ipairs(Players:GetPlayers()) do
        local role = player ~= LP and ROLE.of(player)
        local tag = ROLE.tags[player]
        local char = player.Character
        local head = char and char:FindFirstChild("Head")
        local holder = activeESP[player]
        local viaEsp = espEnabled and holder ~= nil and holder.Visible
        if role and head and not viaEsp then
            if not tag then
                tag = ROLE.pill(ROLE.gui, role, 0)
                tag.AnchorPoint = Vector2.new(0.5, 1)
                ROLE.tags[player] = tag
            end
            tag.BackgroundColor3 = ROLE.colors[role.key]
            local screen, visible = cam:WorldToViewportPoint(head.Position + Vector3.new(0, 1.6, 0))
            local near = (head.Position - cam.CFrame.Position).Magnitude <= 500
            tag.Visible = visible and screen.Z > 0 and near
            if tag.Visible then tag.Position = UDim2.fromOffset(screen.X, screen.Y) end
        elseif tag then
            tag.Visible = false
        end
    end
end))


-- ManeClient user tag | the owner sees a gray "ManeClient User" tag above every player on the server who runs this script.
-- Clients cannot talk to each other inside the game, so this needs a small endpoint of yours in K.PRESENCE_URL:
--   POST <url>/ping   body {"userId":123,"name":"x","jobId":"..."}   remembers the user for this server for about a minute
--   GET  <url>/users?job=<jobId>   returns {"userIds":[123,456]}
-- With K.PRESENCE_URL empty nothing is sent and nothing is shown.
K.PRESENCE_URL = ""
K.presenceOn = true
K.presenceUsers = {}
K.USER_ROLE = {key = "user", text = "ManeClient User"}
ROLE.colors.user = Color3.fromRGB(130, 130, 130)

function K.presenceRequest(method, url, body)
    local req = request or http_request or (syn and syn.request) or (http and http.request)
    if not req then return nil end
    local ok, res = pcall(req, {
        Url = url,
        Method = method,
        Headers = {["Content-Type"] = "application/json"},
        Body = body,
    })
    if ok and type(res) == "table" and (res.Success == true or res.StatusCode == 200) then return res.Body end
    return nil
end

task.spawn(function()
    while not K.unloaded do
        if K.PRESENCE_URL ~= "" then
            if K.presenceOn then
                K.presenceRequest("POST", K.PRESENCE_URL .. "/ping", EspHttp:JSONEncode({userId = LP.UserId, name = LP.Name, jobId = game.JobId}))
            end
            if ROLE.isOwner() then
                local body = K.presenceRequest("GET", K.PRESENCE_URL .. "/users?job=" .. game.JobId)
                if body then
                    local okJ, data = pcall(EspHttp.JSONDecode, EspHttp, body)
                    if okJ and type(data) == "table" and type(data.userIds) == "table" then
                        local set = {}
                        for _, id in ipairs(data.userIds) do set[id] = true end
                        K.presenceUsers = set
                    end
                end
            end
        end
        task.wait(15)
    end
end)

LuaUI.createToggle(SettingsTab, nil, "Show Me As ManeClient User", "Lets the script owner see that you run ManeClient: a gray ManeClient User tag above your head on his screen. It sends your user id and the server id to his presence endpoint every 15 seconds. Turn it off to stop sending.", true, function(val)
    K.presenceOn = val
end)

unloadManeClient = function()
    K.unloaded = true
    pcall(K.headVisualRestore)
    pcall(function() game:GetService("RunService"):UnbindFromRenderStep("ManeHeadSet") end)
    pcall(function() game:GetService("RunService"):UnbindFromRenderStep("ManeHeadRestore") end)
    if K.btnHidden then pcall(K.btnHideSet, false) end
    if World.targets == K.targetsHook then World.targets = K.targetsOrig end
    if K.esStop then K.esStop(nil) end
    if K.triStop then K.triStop(nil) end
    K.aimOn = false
    K.smallHit = false
    K.srvOn = false
    pcall(K.fogApply, false)
    pcall(K.rainApply, false)
    pcall(K.potatoApply, false)
    if K.flyOn then pcall(K.flySet, false) end
    K.boostOn = false
    if K.flyGui then K.flyGui:Destroy() end
    if K.boostGui then K.boostGui:Destroy() end
    K.armorOn = false
    pcall(K.armorApply)
    K.wskinOn = false
    pcall(K.wskinApply)
    K.skinOn = false
    pcall(K.skinApply)
    if K.armorGui then K.armorGui:Destroy() end
    if K.esGui then K.esGui:Destroy() end
    if K.triGui then K.triGui:Destroy() end
    K.headDead = true
    K.head = nil
    if Net.state == K.netStateHook then Net.state = K.netStateOrig end
    if K.autosaveSave then pcall(K.autosaveSave) end
    for _, conn in ipairs(connections) do pcall(function() conn:Disconnect() end) end
    connections = {}
    for _, list in ipairs({Controller.beforeTick, Controller.onTick}) do
        for i = #list, 1, -1 do
            if list[i] == onPreTick or list[i] == onPostTick or list[i] == onShieldTick or list[i] == onElytraChainTick or list[i] == onXbowTick or list[i] == onTotemTick or list[i] == AUTO.pearl or list[i] == AUTO.gapple or list[i] == AUTO.web or list[i] == AUTO.catch or list[i] == K.breachTick or list[i] == K.breachArm or list[i] == K.potionAimTick or list[i] == K.hitboxAssist or list[i] == K.triggerTick or list[i] == K.mwcTick or list[i] == K.esTick or list[i] == K.walkTick or list[i] == K.aimTick or list[i] == K.governTick or list[i] == K.flyTick or list[i] == K.boostTick or list[i] == K.triTick or list[i] == K.kfxTick or list[i] == AUTO.escape or list[i] == AURA.tick or list[i] == K.instaWatch or list[i] == K.dtapWatch or list[i] == K.farmTick then table.remove(list, i) end
        end
    end
    stopElytraChain()
    if xbowJob then finishXbow(xbowJob) end
    lastCartSlot = nil
    if AUTO.ga.phase ~= 0 then Input.setVirtual("use", false) end
    for i = #Hands.onChanged, 1, -1 do
        if Hands.onChanged[i] == MINI.refresh then table.remove(Hands.onChanged, i) end
    end
    if MINI.gui then MINI.gui:Destroy() end
    ROLE.alive = false
    if ROLE.gui then ROLE.gui:Destroy() end
    onPostTick()
    _G.ManeAutoPotion = false
    espEnabled = false
    for player in pairs(activeESP) do removeESP(player) end
    K.espDrawClear()
    K.esp.box, K.esp.tracers = false, false
    for _, kb in ipairs(keybindData) do
        if kb.gui then kb.gui:Destroy() end
    end
    if lungeGui then lungeGui:Destroy() end
    if potionFloatGui then potionFloatGui:Destroy() end
    if espGui then espGui:Destroy() end
    if elyGui then elyGui:Destroy() end
    if xbowGui then xbowGui:Destroy() end
    if K.miniGui then K.miniGui:Destroy() end
    if K.webGui then K.webGui:Destroy() end
    if K.catchGui then K.catchGui:Destroy() end
    if K.maceSound then K.maceSound:Destroy() end
    if K.music then K.music:Destroy() end
    if K.vizClear then K.vizClear() end
    K.ctl.on = false
    if K.ctlBanner then K.ctlBanner:Destroy() end
    if K.akRestore then pcall(K.akRestore) end
    if K.camRestore then pcall(K.camRestore) end
    pcall(function() LuaUI.Unload() end)
    env.ManeClientUnload = nil
end
env.ManeClientUnload = unloadManeClient

-- Impact frames | when a mace hit takes 10 or more health off the target, the star flashes on screen for 0.2s
K.IMPACT_FOLDER = "Maneclient_images"
K.IMPACT_FILE = "Maneclient_images/impact_star.png"
K.IMPACT_B64 = "iVBORw0KGgoAAAANSUhEUgAAAQAAAAEACAMAAABrrFhUAAAAhFBMVEX///8AAAD39/e/v79kZGRAQEDk5OQbGxs4ODi4uLgICAiXl5dqamr29vabm5vHx8cSEhJHR0eRkZHo6OiNjY1vb28lJSVnZ2fh4eEXFxfb29t2dnYRERHu7u42NjYhISErKytbW1tKSkqCgoLOzs6urq6lpaVQUFAvLy/U1NR9fX1XV1eSsRWdAAAJhUlEQVR4nO2d63qiMBCGGwE5qChHkYOACmp7//e3OYGguOo+28Yyef/s1lqd+QiTZDIJHx8SiUjMvWgLBGOXoi0QTK2KtkAw9Vq0BYLZawvRJoiltDzRJohFTaELsAIuwFcaiTZBKJ6OatE2CGW6QrZoG4QCXgBvA/wWOFgI9mzIRciZiDZCJEQA0GNhKYAUAO1Ax4BPhLaZaCNEYiCElqKNEIkUQAogBZACHEQbIZBsiwUwRVshkAT7j06As4JrIkAOOCs4JwKEU9FmiEMKAF2AgAhQwA2CtBdEKdx+cJoSAdBMtB3C8FZUALgrA1IA6ALELAa4ou0Qxoz6Dzgt6jMBNCmAaENEIQWQAkgBYAvgMgHgVggkTIAT1NXBicYEsKCuDEgBpABSANgCfDhcAKirg1HIBABbLGpy/xHUfUNKI8BctCWCAC/AshEgEG2JIOpGgC+gs6F1I0AItEJACiAFgC2A1wwEkVWJtkUI0aoRAOjq4HQDXADwLaAdB+GRkGhbhOBfBNBE2yIE8AKUxPUN7Qv1WLQxAljQjGBJI4GliLZGAOAFONACodKmQQDiDmqWD+ICQMwJsQqpZGmRf3YA98+qVIA6owNigJsm+LKQzQRI4S0OTfWuAADXRpS0J0Ai2p4fh5fH2NkK6GA4YLkgZWLQ/4DbNsI2iyA9Y/uGkAVt28g5bQRg3SG4sSDPhlwEgJYTKa8F2MAaCnkFd9trpEBvlxr/1upFxeKpoEmbGHq3JeKJ8p3zk/Litcm1AJUV4uPgngCgRsNtRrwrAKAzppsCQZoIaQUAVC3X+kyGP4d2gQhOsdi8cZmeILNtfsihlM0rq54ARvvTp2jLfog2AlwLACQKVFZfgO3lRxAdQdZxmF5yp/MzhEnxJQLikTAZbXYWSVEx/inRvuMu2pFXZt1XjLH3BIrVddchL/UEGHt2VNHRAwHGnRoy+/6zW8BGVwqMt3J4v7r2lby6TK9e3Y10Yhx/oWtodVicX79cvF126D8wqW/85KeHnDc3r1vB6JYJKu3WfV4i650GfpXvx3TCWFY5Az4itGGdfjn4y9AfiwTLfTjoYXt8zOzOr1eq+evrJuJqr12H/ssdwEujFsbddxRBff61Y8NDvT5urHu+YY7NO+u/vAmlxnqv/C4R4nhpf263t8F9uAHgGDEUIXtvPZ1U24zP7z1EmkwWiqkkapnrd1t9h02ns48eKUBVyHVHVWvFjCaTt1Iixlfcde3yZJws629Nvku67mV/Mr948g+RZYXGVvNnrhnFwuLDAnNWlGWlquoxz/NnrnjHhdTwb5Jf0/qoP6se/5g81w1VLf0ltiTDFn2721EcRwfXnc0CQ9M0/bGJNyaHoa4FibkctvW89OdlnoePgsfQJ2OLjONsRttFHP+vO2TCr7SiJCWWOnz5WqPUohRYMM2vzSiKH12nKIoOdX0kDrE/Tl9rFwgbSWJFWVZNy3i1aXhRNI1nLuaIzXZeuR56rhM2x2BOsZdEPcX8t5E9+2PFTOhnBSr7cD1/RRHSVrU99sZfYr/uJNywRhNvhq8xoyAuPPpgenVS+vGasZvZlDqaUr4pseexT5+a7OtqlX29llNbHllsEf2+1szHMoknTdM4fzr4Og9NSK7Ri6IId58JZkavzpuUd8YmMaZKKEaIrXyoBu6FsdeaSrri/eM3c9ZVVdXvvnah1NjKZ4YVlC1uBJmZBEFSPnNjkW4+J8ppKgkR/izyGGJ8XUzpl2eVT6z5ZPfDCj03GNGw14HdyT0tcffG+HKcnfZcoElXhFRX52tCUJmMbwkCeJzJ2Kvs27bs65/smE47x3H2NvPRrR70lJMlYT/HbcMgkfe572gJNYMS0M4ER2ASu15xNsPvZz2RO/P5h21f7A9X2O4QexAEJnHmn5vpgjSzGrcP/4ibxvbxFw9gbTBl4OPLd37gOX5LPZ8Xq83mxSEHRycXOsHX2D1n+Pb4V68HwXOQSYa1xPNcLKuWhy+P2fDdqeNxvD2ogle55bZ4fjrRfmgY5gW2aL0/YONibOTPpFFwy8jOuDve43ZxN6Nxh9XRvjZSWT89HeLkO0eb2/ZMyYSFYcaCtouDr87VIryX/bph2ysKOzzVCxH0MDzO1UCh1/rtMmbTaFrZ7s55Kl516kGUJ6KsFTpaUtvn7xpn/kdwizhU87nxKEK0bSAaWDLo+V6Ua/cQv1ca5DHZod5rf5u5GE0L9u+/B62269r8xQny2Azu95y8CUzvNoC8rA9vd5+/TGYe79ziW9am78xGLM0dzSppnAxKwJ88f7toSjiOq14oToZCIl0djoa6zpG5Tzjsbt1kq8O3rSMc5akqE/+mR2D1ATcCfD2YMPxaquu8E90lolzpkn7+sv7+BaKrScNQkVQ6xvKQlqs1sAEBxu0/VkB/IMAow1+Xbqn0QJmcKtq+78ftuEufO/7ZbRLjjX8Xjhd/rf5+AbQZa//Xo1sYebVfAMiWkbIvwKUFbH7xtPcVOoP/vgCj7wEaLmEPT3kW7fDwBCECUi5RIOmOhIFEAEIbBbo7RyHtnm7Ple/uHX63/fPfSVYMCDDySUCf5PYWgHWQzoGHwdOi7RJGvVfohoz3fZ0zRMaXBPwrfPvk5RSZENQd0D5h5iIAgHlwj3hzJQC0B5CzM2UvAsB73BYP/tWiaLoDYPBMYHOeoCPanh+Hn53SnCjpi7bnx/HyngCQTlHisNQgP1YXRjKwz7wbA0IgybAubK/cnI2IoB2nSAB/tjhbFecCQBsHEtiJamoNcxz40QyGv1ywArBugJVGQ5sLMzqrpPAO1iaAf8xOp1IAzlGKXTzoD1uTT5tLgQtwOVgwBZYSb2hPFiwAzgUJ0B+62iTE4QoQtLcAyJFwuzoEb1WooVsmAZJWAIj5IIIUALoATZUEiPOkB+G7J4CcqX5L86AJmBnBDymAFAC8AB98L2kKNQg228YNcOUxDXxlAMROqUH4yoAmBRBtiCikAFIAKQAVAGw3yM8UL8G2gGkKeGGM4K2kAFIA0AKAjwELOh/egE0H8NVBqCuDBFohALFSvEEKAF0AWiKhAy2PINDz5Xa/6yFC/xdygArYnDCBCAB4GCAFkAKAF2ALXQAHcHkExYecEiW4kFcGCUQA8C0AtAA+dAFshI6gY0CcsgPWweJtAOeECdMVcAGiFOTRAReyENY5ireoKeBVAQJ4AUopAHABZkfRFgimhrpnsAG8ADbEQ7S6LAGeoyeRSCQSiUQikbwDfwDrQpOuPquotAAAAABJRU5ErkJggg=="
K.impactOn = false
K.impactWatch = nil
K.impactBusy = false

function K.ensureImpactImage()
    if not (makefolder and isfolder and isfile and writefile) then return nil end
    pcall(function()
        if not isfolder(K.IMPACT_FOLDER) then makefolder(K.IMPACT_FOLDER) end
    end)
    if not isfile(K.IMPACT_FILE) then
        pcall(function() writefile(K.IMPACT_FILE, K.b64decode(K.IMPACT_B64)) end)
    end
    return isfile(K.IMPACT_FILE) and K.IMPACT_FILE or nil
end

function K.noteMaceHit(target)
    if not K.impactOn or not target or not target.model then return end
    local hp = target.model:GetAttribute("Health")
    if type(hp) ~= "number" then return end
    K.impactWatch = {model = target.model, hp = hp, at = os.clock()}
end

function K.showImpact()
    if K.impactBusy then return end
    K.impactBusy = true
    task.spawn(function()
        pcall(function()
            local path = K.ensureImpactImage()
            local gui = Instance.new("ScreenGui")
            gui.Name = "ManeImpact"
            gui.IgnoreGuiInset = true
            gui.ResetOnSpawn = false
            gui.DisplayOrder = 999
            gui.Parent = LP:WaitForChild("PlayerGui")
            local flash = Instance.new("Frame")
            flash.Size = UDim2.fromScale(1, 1)
            flash.BackgroundColor3 = Color3.new(0, 0, 0)
            flash.BackgroundTransparency = 0.45
            flash.BorderSizePixel = 0
            flash.Parent = gui
            local star = Instance.new("ImageLabel")
            star.AnchorPoint = Vector2.new(0.5, 0.5)
            star.Position = UDim2.fromScale(0.5, 0.5)
            star.SizeConstraint = Enum.SizeConstraint.RelativeYY
            star.Size = UDim2.fromScale(0.45, 0.45)
            star.BackgroundTransparency = 1
            star.ImageColor3 = Color3.new(1, 1, 1)
            if path and getcustomasset then star.Image = getcustomasset(path) end
            star.Parent = gui
            local info = TweenInfo.new(0.2, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
            local TweenService = game:GetService("TweenService")
            TweenService:Create(star, info, {Size = UDim2.fromScale(1.1, 1.1), Rotation = 25, ImageTransparency = 1}):Play()
            TweenService:Create(flash, info, {BackgroundTransparency = 1}):Play()
            task.wait(0.22)
            gui:Destroy()
        end)
        K.impactBusy = false
    end)
end

track(RunService.Heartbeat:Connect(function()
    local watch = K.impactWatch
    if not watch then return end
    if os.clock() - watch.at > 0.8 then
        K.impactWatch = nil
        return
    end
    local now = watch.model.Parent and watch.model:GetAttribute("Health") or nil
    if type(now) == "number" then
        if watch.hp - now >= 10 then
            K.impactWatch = nil
            K.showImpact()
        end
    elseif not watch.model.Parent and watch.hp >= 10 then
        K.impactWatch = nil
        K.showImpact()
    end
end))

LuaUI.createToggle(VisualTab, nil, "Impact Frames", "A mace hit that takes 10 or more health flashes a star on screen for 0.2s.", false, function(val)
    K.impactOn = val
    if val then task.spawn(K.ensureImpactImage) else K.impactWatch = nil end
end)

-- Texture packs | the same two on/off switches the game's own Texture Packs card flips: Settings.options[key] plus Settings.save().
-- They only change what you see and hear.
do
    local okSettings, gameSettings = pcall(resolveModule, Client, "Core.Settings")
    if okSettings and type(gameSettings) == "table" and type(gameSettings.options) == "table"
        and type(gameSettings.save) == "function" then
        local function packToggle(title, desc, key)
            LuaUI.createToggle(VisualTab, nil, title, desc, gameSettings.options[key] == true, function(val)
                if gameSettings.options[key] ~= val then
                    gameSettings.options[key] = val
                    pcall(gameSettings.save)
                end
            end)
        end
        packToggle("Owner's Pack", "Dark hotbar, inventory and buttons, purple hearts, selection and particles, and the pack's item images. Only you see it.", "indozePack")
        packToggle("Enhanced Hit Sounds", "Replaces the sound you hear when a player gets hurt. Only you hear it.", "hitSoundPack")
    else
        warn("[maneclient] texture packs: the game's Settings module was not found")
    end
end

-- Hitbox boxes | white is the real hitbox, red is the enlarged one while the Hitbox Expander is on
K.vizOn = false
K.vizBoxes = {}

function K.vizClear()
    for id, entry in pairs(K.vizBoxes) do
        entry.real:Destroy()
        entry.big:Destroy()
        K.vizBoxes[id] = nil
    end
end

function K.vizMake(color, transparency)
    local box = Instance.new("BoxHandleAdornment")
    box.Adornee = workspace.Terrain
    box.AlwaysOnTop = true
    box.ZIndex = 1
    box.Color3 = color
    box.Transparency = transparency
    box.Parent = workspace.Terrain
    return box
end

track(RunService.Heartbeat:Connect(function()
    if not K.vizOn then
        if next(K.vizBoxes) then K.vizClear() end
        return
    end
    local seen = {}
    local grow = K.hitboxOn and math.min(K.hitboxSize, 1.25) or 0
    local ok = pcall(function()
        for _, t in ipairs(World.targets()) do
            seen[t.id] = true
            local entry = K.vizBoxes[t.id]
            if not entry then
                entry = {real = K.vizMake(Color3.new(1, 1, 1), 0.65), big = K.vizMake(Color3.fromRGB(255, 60, 60), 0.8)}
                K.vizBoxes[t.id] = entry
            end
            local w, h = t.width, t.height
            local center = (t.feet + Vector3.new(0, h / 2, 0)) * Config.BLOCK
            entry.real.CFrame = CFrame.new(center)
            entry.real.Size = Vector3.new(w, h, w) * Config.BLOCK
            entry.big.Visible = grow > 0
            entry.big.CFrame = CFrame.new(center)
            entry.big.Size = Vector3.new(w + 2 * grow, h + 2 * grow, w + 2 * grow) * Config.BLOCK
        end
    end)
    for id, entry in pairs(K.vizBoxes) do
        if not seen[id] or not ok then
            entry.real:Destroy()
            entry.big:Destroy()
            K.vizBoxes[id] = nil
        end
    end
end))

LuaUI.createToggle(VisualTab, nil, "Show Hitboxes", "Draws a box around every enemy. White is the real hitbox, red is the enlarged one while the Hitbox Expander is on.", false, function(val)
    K.vizOn = val
end)

-- Music | drop mp3 or ogg files into the manemusic folder of your executor workspace, pick one, play it, loop it
K.MUSIC_FOLDER = "manemusic"
K.music = nil
K.musicLoop = false
K.musicVolume = 0.5
K.musicChoice = nil

if makefolder and isfolder then
    pcall(function()
        if not isfolder(K.MUSIC_FOLDER) then makefolder(K.MUSIC_FOLDER) end
    end)
end

function K.musicFiles()
    local names = {}
    if listfiles and isfolder and isfolder(K.MUSIC_FOLDER) then
        local ok, paths = pcall(listfiles, K.MUSIC_FOLDER)
        if ok then
            for _, path in ipairs(paths) do
                local name = tostring(path):match("([^/\\]+)$")
                local lower = name and name:lower()
                if lower and (lower:match("%.mp3$") or lower:match("%.ogg$") or lower:match("%.mp4$")
                    or lower:match("%.wav$") or lower:match("%.m4a$")) then
                    table.insert(names, name)
                end
            end
        end
    end
    table.sort(names)
    if #names == 0 then names = {"(no files in manemusic)"} end
    return names
end

function K.stopMusic()
    if K.music then
        K.music:Destroy()
        K.music = nil
    end
end

function K.playMusic()
    local name = K.musicChoice
    if not name or name:sub(1, 1) == "(" then
        notify("Music", "Put an mp3 or ogg file in the manemusic folder, then press Refresh")
        return
    end
    if not (getcustomasset and isfile) then
        notify("Music", "This executor cannot load custom files")
        return
    end
    local path = K.MUSIC_FOLDER .. "/" .. name
    if not isfile(path) then
        notify("Music", "File not found: " .. name)
        return
    end
    K.stopMusic()
    task.spawn(function()
        local snd = Instance.new("Sound")
        snd.Name = "ManeMusic"
        snd.SoundId = getcustomasset(path)
        snd.Volume = K.musicVolume
        snd.Looped = K.musicLoop
        snd.Parent = game:GetService("SoundService")
        K.music = snd
        snd:Play()
        -- a custom file can report IsLoaded late or never, TimeLength rises above 0 once it has decoded
        local waited = 0
        while K.music == snd and not (snd.IsLoaded or snd.TimeLength > 0 or snd.IsPlaying) and waited < 6 do
            task.wait(0.1)
            waited = waited + 0.1
        end
        if K.music ~= snd then return end
        if not (snd.IsLoaded or snd.TimeLength > 0 or snd.IsPlaying) then
            local ext = name:lower():match("%.(%w+)$") or "file"
            notify("Music", "Roblox could not decode " .. name .. " (." .. ext .. "). Check that the file is a real mp3 or ogg and not empty or renamed")
            K.stopMusic()
        end
    end)
end

LuaUI.createParagraph(MusicTab, "manemusic", "Put mp3 or ogg files in the manemusic folder of your executor workspace. Roblox cannot play mp4, so convert it to mp3 first.")

K.musicDropdown = LuaUI.createDropdown(MusicTab, nil, "Track", K.musicFiles(), K.musicFiles()[1], function(name)
    if type(name) == "string" then K.musicChoice = name end
end, "Files found in the manemusic folder.")
K.musicChoice = K.musicFiles()[1]

LuaUI.createButton(MusicTab, "Play", function() K.playMusic() end, false, true, nil, nil)

LuaUI.createButton(MusicTab, "Stop", function() K.stopMusic() end, false, true, nil, nil)

LuaUI.createToggle(MusicTab, nil, "Loop", "Plays the song again when it ends.", false, function(val)
    K.musicLoop = val
    if K.music then K.music.Looped = val end
end)

LuaUI.createSlider(MusicTab, nil, "Volume", 0, 100, 50, "", function(val)
    K.musicVolume = val / 100
    if K.music then K.music.Volume = K.musicVolume end
end, 1, nil)

LuaUI.createButton(MusicTab, "Refresh List", function()
    pcall(function() K.musicDropdown:Refresh(K.musicFiles()) end)
end, false, true, nil, nil)


-- Autosave | always on, no toggle: every switch, slider, dropdown and input by tab and title, the potion picks and
-- the position of every floating button go to ManeClient/autosave.json and come back on the next launch
function K.autosaveCollect()
    local data = {ui = {}, pos = {}, potions = {}, lunge = K.lunge_speed}
    for key, entry in pairs(K.ui) do
        local v = entry.value
        if v ~= nil and type(v) ~= "table" and type(v) ~= "function" then data.ui[key] = v end
    end
    data.wl = {}
    for name in pairs(K.WL) do table.insert(data.wl, name) end
    table.sort(data.wl)
    data.xf = {}
    for name, reg in pairs(K.floatReg) do
        local pos = reg.btn.Position
        data.pos[name] = {pos.X.Scale, pos.X.Offset, pos.Y.Scale, pos.Y.Offset}
        if reg.item then data.xf[name] = {reg.item.scale, reg.item.rot, reg.item.shape} end
    end
    if K.potionItem then
        local pp = potionFloatBtn.Position
        data.potionBtn = {pp.X.Scale, pp.X.Offset, pp.Y.Scale, pp.Y.Offset, K.potionItem.scale, K.potionItem.rot}
    end
    if K.miniFrame then
        local mp = K.miniFrame.Position
        data.mini = {mp.X.Scale, mp.X.Offset, mp.Y.Scale, mp.Y.Offset}
    end
    if potionEnabled then
        for potionType, on in pairs(potionEnabled) do data.potions[potionType] = on == true end
    end
    return data
end

function K.autosaveSignature(data)
    local parts = {}
    for key, v in pairs(data.ui) do table.insert(parts, key .. "=" .. tostring(v)) end
    for name, p in pairs(data.pos) do table.insert(parts, name .. "@" .. table.concat(p, ",")) end
    for name, x in pairs(data.xf or {}) do table.insert(parts, name .. "#" .. table.concat(x, ",")) end
    if data.potionBtn then table.insert(parts, "potionBtn@" .. table.concat(data.potionBtn, ",")) end
    if data.mini then table.insert(parts, "mini@" .. table.concat(data.mini, ",")) end
    for name, on in pairs(data.potions) do table.insert(parts, name .. ":" .. tostring(on)) end
    table.insert(parts, "lunge=" .. tostring(data.lunge))
    table.insert(parts, "wl=" .. table.concat(data.wl or {}, ","))
    table.sort(parts)
    return table.concat(parts, "|")
end

function K.autosaveSave()
    local data = K.autosaveCollect()
    local sig = K.autosaveSignature(data)
    if sig == K.autosaveLastSig then return end
    saveToFile("autosave", data)
    K.autosaveLastSig = sig
    K.autosaveDirty = false
end

function K.autosaveLoad()
    local data = loadFromFile("autosave")
    if type(data) ~= "table" then return end
    for key, value in pairs(data.ui or {}) do
        local entry = K.ui[key]
        if entry and entry.el then
            entry.value = value
            pcall(function()
                if entry.kind == "Dropdown" then entry.el:Select(value) else entry.el:Set(value) end
            end)
            if entry.cb then pcall(entry.cb, value) end
        end
    end
    for name, p in pairs(data.pos or {}) do
        local reg = K.floatReg[name]
        if reg and type(p) == "table" and #p == 4 then
            reg.btn.Position = UDim2.new(p[1], p[2], p[3], p[4])
        end
    end
    if type(data.wl) == "table" then
        K.WL = {}
        for _, name in ipairs(data.wl) do
            if type(name) == "string" then K.WL[name] = true end
        end
    end
    for name, x in pairs(data.xf or {}) do
        local reg = K.floatReg[name]
        if reg and reg.item and type(x) == "table" and type(x[1]) == "number" and type(x[2]) == "number" then
            reg.item.setScale(x[1], false)
            reg.item.setRot(x[2])
            if type(x[3]) == "number" then reg.item.setShape(x[3]) end
        end
    end
    local pb = data.potionBtn
    if K.potionItem and type(pb) == "table" and #pb == 6 then
        potionFloatBtn.Position = UDim2.new(pb[1], pb[2], pb[3], pb[4])
        K.potionItem.setScale(pb[5], false)
        K.potionItem.setRot(pb[6])
    end
    local mn = data.mini
    if K.miniFrame and type(mn) == "table" and #mn == 4 then
        K.miniFrame.Position = UDim2.new(mn[1], mn[2], mn[3], mn[4])
    end
    if potionEnabled and type(data.potions) == "table" then
        for potionType in pairs(potionEnabled) do potionEnabled[potionType] = data.potions[potionType] == true end
        if potionHost then
            for _, tr in ipairs(potionHost.triggers) do pcall(tr.refresh) end
        end
    end
    if type(data.lunge) == "number" then K.lunge_speed = data.lunge end
    K.autosaveLastSig = K.autosaveSignature(K.autosaveCollect())
    K.autosaveDirty = false
end

-- Customize Controls exit: keybind buttons and the autosave file both get the new layout right away
function K.ctlSave()
    pcall(persistKeybinds)
    K.autosaveLastSig = nil
    pcall(K.autosaveSave)
    notify("Customize Controls", "Layout saved. All buttons are locked.")
end

pcall(K.autosaveLoad)

-- a saved "on" must not start a camera mode at launch, the toggles are reset before the callbacks may act
if K.fcToggle then pcall(function() K.fcToggle:Set(false) end) end
if K.flToggle then pcall(function() K.flToggle:Set(false) end) end
K.cam.ready = true
if K.farmToggle then pcall(function() K.farmToggle:Set(false) end) end
K.farm.on = false
K.farm.ready = true

do
    local acc = 0
    track(RunService.Heartbeat:Connect(function(dt)
        acc = acc + dt
        if acc >= 3 then
            acc = 0
            pcall(K.autosaveSave)
        end
    end))
end
