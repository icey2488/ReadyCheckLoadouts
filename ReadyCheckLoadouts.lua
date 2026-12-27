-- ReadyCheckLoadouts.lua
local addonName, RCL = ...

-- ============================================================
-- Settings & Database
-- ============================================================
local DEFAULT_SETTINGS = {
    showInRaid       = true,
    showInDungeon    = true,
    sayLoadout       = true,
    sayRunes         = false,
    showLootSpec     = true,
    showDurability   = true,     -- NEW: show gear durability on the frame
    sayDurability    = false,    -- NEW: announce durability in chat
    showPoisons      = true,     -- warn Rogues when a weapon poison is missing
    outputChannel    = "SAY",    -- NEW: chat channel for announcements
    showConsumables    = true,    -- show tracked consumables on the ready-check frame
    consumablesLowOnly = false,   -- only list consumables that are low or missing
    autoSwitch       = false,
    dungeonPresets   = {},       -- [DungeonID] = ConfigID
    retiredDungeonPresets = {},  -- [DungeonID] = ConfigID, from seasons no longer in the pool
    trackedConsumables = {},     -- list of { id = <number>, threshold = <number> }
    frameScale       = 1.0,      -- NEW
    frameOpacity     = 1.0,      -- NEW
    lockFrame        = false,    -- NEW
    -- framePoint is added dynamically when the user drags the window
}

local settings = CopyTable(DEFAULT_SETTINGS)
local myCharKey  -- "Name - Realm"; set at PLAYER_LOGIN by InitConsumableStore

-- Default low-supply warning threshold applied to a newly tracked consumable.
local DEFAULT_CONSUMABLE_THRESHOLD = 10

local function LoadSettings()
    ReadyCheckLoadoutsDB = ReadyCheckLoadoutsDB or {}
    for k in pairs(DEFAULT_SETTINGS) do
        if ReadyCheckLoadoutsDB[k] ~= nil then
            settings[k] = ReadyCheckLoadoutsDB[k]
        end
    end
    -- framePoint is not in DEFAULT_SETTINGS (nil values aren't iterable),
    -- so pull it explicitly when present.
    if type(ReadyCheckLoadoutsDB.framePoint) == "table" then
        settings.framePoint = ReadyCheckLoadoutsDB.framePoint
    end
    -- One live reference; SavedVariables serializes this at logout.
    ReadyCheckLoadoutsDB = settings
end

-- Account-wide consumable store, keyed by character ("Name - Realm").
-- Each character's tracked list is its profile; this is what enables
-- "Copy from <character>" across the account.
local function InitConsumableStore()
    ReadyCheckLoadoutsAccountDB = ReadyCheckLoadoutsAccountDB or {}
    ReadyCheckLoadoutsAccountDB.consumablesByCharacter = ReadyCheckLoadoutsAccountDB.consumablesByCharacter or {}
    local store = ReadyCheckLoadoutsAccountDB.consumablesByCharacter
    myCharKey = (UnitName("player") or "Unknown") .. " - " .. (GetRealmName() or "Unknown")
    if store[myCharKey] == nil then
        -- Migrate this character's existing per-character list (or start empty).
        store[myCharKey] = settings.trackedConsumables or {}
    end
    -- Point the live working list at the account-backed entry, so all
    -- existing code (manager, bag scan, ready-check block) stays unchanged.
    settings.trackedConsumables = store[myCharKey]
end

-- ============================================================
-- Data Constants
-- ============================================================
-- The Mythic+ pool is read live from the client rather than hardcoded per season.
-- C_ChallengeMode.GetMapTable() returns this season's challenge map ids, and
-- GetMapUIInfo returns the instance mapID as its sixth value (added in patch 11.2.0).
-- That mapID is the same number GetInstanceInfo reports as its eighth return, which is
-- the key dungeonPresets is stored under, so no id translation is needed. Verified in
-- 12.1: Ruby Life Pools 2521 and Murder Row 2813 sit alongside the previously
-- client-verified Algeth'ar Academy 2526 and Magisters' Terrace 2811.
--
-- May return an empty list: GetMapTable is not populated until CHALLENGE_MODE_MAPS_UPDATE
-- fires after login. Both callers build lazily (menu open, tooltip show), so an early
-- empty result resolves itself, but callers must still handle it.
local function GetSeasonalDungeons()
    local list, seen = {}, {}
    for _, mapChallengeModeID in ipairs(C_ChallengeMode.GetMapTable() or {}) do
        local name, _, _, _, _, instanceID = C_ChallengeMode.GetMapUIInfo(mapChallengeModeID)
        -- Megadungeon wings are two challenge maps sharing one instanceID. Keep the first
        -- so a single preset key never gets two rows in the dropdown.
        if name and instanceID and not seen[instanceID] then
            seen[instanceID] = true
            list[#list + 1] = { name = name, id = instanceID }
        end
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

-- Presets assigned in an earlier season are keyed by instance ids no longer in the pool,
-- so the dropdown can never reach them again. Move them aside once per session rather
-- than deleting them, so nothing the user configured is destroyed silently.
local retiredPresetsChecked = false
local function RetireStalePresets(currentList)
    if retiredPresetsChecked or #currentList == 0 then return end
    retiredPresetsChecked = true

    local active = {}
    for _, dungeon in ipairs(currentList) do active[dungeon.id] = true end

    settings.retiredDungeonPresets = settings.retiredDungeonPresets or {}
    local moved = 0
    for instanceID, configID in pairs(settings.dungeonPresets) do
        if not active[instanceID] then
            settings.retiredDungeonPresets[instanceID] = configID
            settings.dungeonPresets[instanceID] = nil
            moved = moved + 1
        end
    end
    if moved > 0 then
        print(("|cff00ccff[RCL]|r Retired %d dungeon preset%s from a previous season."):format(
            moved, moved == 1 and "" or "s"))
    end
end

local MPLUS_DIFFICULTY  = DifficultyUtil.ID.MythicKeystone
local MYTHIC_DIFFICULTY = DifficultyUtil.ID.DungeonMythic
local function IsMythicDifficulty(diffID)
    return diffID == MPLUS_DIFFICULTY or diffID == MYTHIC_DIFFICULTY
end

local CHANNEL_OPTIONS = {
    { value = "GROUP",         label = "Smart (auto)" },
    { value = "SAY",           label = "/say" },
    { value = "YELL",          label = "/yell" },
    { value = "PARTY",         label = "/party" },
    { value = "RAID",          label = "/raid" },
    { value = "INSTANCE_CHAT", label = "/instance" },
    { value = "EMOTE",         label = "/emote" },
}

local function GetActiveChannel()
    local ch = settings.outputChannel or "SAY"
    if ch == "GROUP" then
        if IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then return "INSTANCE_CHAT" end
        if IsInRaid() then return "RAID" end
        if IsInGroup() then return "PARTY" end
        return "SAY"
    end
    return ch
end

local function StripColor(s)
    return (s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
end

local function Announce(text)
    if not text or text == "" then return end
    SendChatMessage(StripColor(text), GetActiveChannel())
end

-- ============================================================
-- Theme
-- ============================================================
-- The look is shared with icey2488's other addons (Libs/IcehunterTheme-1.0). The choice is
-- account-wide, so every character sees the same window. Until SavedVariables load it reads as
-- "auto"; the ADDON_LOADED handler repaints with the saved choice.
local Theme = LibStub("IcehunterTheme-1.0")
local skin = Theme:NewSkin("ReadyCheck Loadouts", {
    get = function() return ReadyCheckLoadoutsAccountDB and ReadyCheckLoadoutsAccountDB.theme end,
    set = function(choice)
        ReadyCheckLoadoutsAccountDB = ReadyCheckLoadoutsAccountDB or {}
        ReadyCheckLoadoutsAccountDB.theme = choice
    end,
})

-- ============================================================
-- Main Display Frame
-- ============================================================
local FRAME_WIDTH = 420
local ROW_GAP     = 6

local frame = skin:CreatePanel({
    name = "RCLMainFrame", eyebrow = "Ready check", title = "Your loadouts",
    width = FRAME_WIDTH, height = 150,
    onMoved = function(self)
        local point, _, relPoint, x, y = self:GetPoint()
        settings.framePoint = { point = point, relPoint = relPoint, x = x, y = y }
    end,
})
frame:SetScript("OnDragStart", function(self)
    if not settings.lockFrame then self:StartMoving() end
end)

local specIcon = frame:CreateTexture(nil, "ARTWORK")
specIcon:SetSize(40, 40)
specIcon:SetTexCoord(0.08, 0.92, 0.08, 0.92)   -- trims the icon's built-in border

local specLabel = skin:Text(frame, "title", "text")
local talentLabel = skin:Text(frame, "body", "text")

-- Badge plus words under the talent line: wrong loadout, or what auto-switch did.
local noticeBadge = skin:CreateBadge(frame, 18)
local noticeLabel = skin:Text(frame, "strong", "text")

-- The rows under the spec. Each is a muted name, an optional status badge and a value, so a
-- problem always shows an icon and a word as well as a color.
local rows, rowOrder = {}, {}
local function CreateRow(key)
    local row = { label = skin:Text(frame, "body", "textMuted"), badge = skin:CreateBadge(frame, 16), value = skin:Text(frame, "body", "text") }
    rows[key] = row
    rowOrder[#rowOrder + 1] = row
    -- status is "good", "warn", "bad" or nil for a plain row; value nil hides the row.
    function row:Set(label, value, status)
        self.shown, self.status = value ~= nil, status
        if value ~= nil then
            self.label:SetText(label)
            self.value:SetText(value)
            if status then self.badge:SetStatus(status) end
        end
    end
    return row
end
CreateRow("gear")
CreateRow("lootSpec")
CreateRow("durability")
CreateRow("mainHand")
CreateRow("offHand")
CreateRow("lethal")
CreateRow("nonlethal")

local consumablesHeader = skin:Text(frame, "eyebrow", "textMuted")
consumablesHeader:SetText("CONSUMABLES")
local consumableRows = {}      -- pooled; grown on demand
local consumablesShown = 0

local function AcquireConsumableRow(i)
    local row = consumableRows[i]
    if not row then
        row = { badge = skin:CreateBadge(frame, 16), name = skin:Text(frame, "body", "text"), count = skin:Text(frame, "body", "text", "RIGHT") }
        row.name:SetWordWrap(false)
        consumableRows[i] = row
    end
    return row
end

-- Stacks whatever is showing and sizes the window to fit, at any text size.
local function LayoutLoadoutWindow()
    local left, right = 20, 20
    local width = math.floor(FRAME_WIDTH * math.max(1, (Theme:TextScale() + 1) / 2))
    frame:SetWidth(width)
    local y = frame.LayoutHead() + 16

    specIcon:ClearAllPoints()
    specIcon:SetPoint("TOPLEFT", frame, "TOPLEFT", left, -y)
    local textLeft = left + 40 + 12
    specLabel:ClearAllPoints()
    specLabel:SetPoint("TOPLEFT", frame, "TOPLEFT", textLeft, -y)
    specLabel:SetWidth(width - textLeft - right)
    talentLabel:ClearAllPoints()
    talentLabel:SetPoint("TOPLEFT", specLabel, "BOTTOMLEFT", 0, -3)
    talentLabel:SetWidth(width - textLeft - right)
    local headHeight = specLabel:GetStringHeight() + 3 + talentLabel:GetStringHeight()
    noticeBadge:SetShown(noticeLabel.shown or false)
    noticeLabel:SetShown(noticeLabel.shown or false)
    if noticeLabel.shown then
        noticeBadge:ClearAllPoints()
        noticeBadge:SetPoint("TOPLEFT", frame, "TOPLEFT", textLeft, -(y + headHeight + 6))
        noticeLabel:ClearAllPoints()
        noticeLabel:SetPoint("TOPLEFT", noticeBadge, "TOPRIGHT", 7, -1)
        noticeLabel:SetWidth(width - textLeft - right - 25)
        headHeight = headHeight + 6 + math.max(18, noticeLabel:GetStringHeight() + 1)
    end
    y = y + math.max(40, headHeight) + 14

    local labelWidth = 0
    for _, row in ipairs(rowOrder) do
        if row.shown then labelWidth = math.max(labelWidth, row.label:GetUnboundedStringWidth()) end
    end
    local valueLeft = left + math.ceil(labelWidth) + 16 + 24
    for _, row in ipairs(rowOrder) do
        row.label:SetShown(row.shown)
        row.value:SetShown(row.shown)
        row.badge:SetShown(row.shown and row.status ~= nil)
        if row.shown then
            row.label:ClearAllPoints()
            row.label:SetPoint("TOPLEFT", frame, "TOPLEFT", left, -y)
            row.badge:ClearAllPoints()
            row.badge:SetPoint("LEFT", row.label, "LEFT", valueLeft - left - 24, 0)
            row.value:ClearAllPoints()
            row.value:SetPoint("TOPLEFT", frame, "TOPLEFT", valueLeft, -y)
            row.value:SetWidth(width - valueLeft - right)
            y = y + math.ceil(math.max(16, row.value:GetStringHeight())) + ROW_GAP
        end
    end

    consumablesHeader:SetShown(consumablesShown > 0)
    if consumablesShown > 0 then
        y = y + 8
        consumablesHeader:ClearAllPoints()
        consumablesHeader:SetPoint("TOPLEFT", frame, "TOPLEFT", left, -y)
        y = y + math.ceil(consumablesHeader:GetStringHeight()) + 8
    end
    for i, row in ipairs(consumableRows) do
        local shown = i <= consumablesShown
        row.badge:SetShown(shown)
        row.name:SetShown(shown)
        row.count:SetShown(shown)
        if shown then
            row.badge:ClearAllPoints()
            row.badge:SetPoint("TOPLEFT", frame, "TOPLEFT", left, -y)
            row.count:ClearAllPoints()
            row.count:SetPoint("RIGHT", row.badge, "LEFT", width - right - left, 0)
            row.name:ClearAllPoints()
            row.name:SetPoint("LEFT", row.badge, "RIGHT", 8, 0)
            row.name:SetPoint("RIGHT", row.count, "LEFT", -8, 0)
            y = y + math.ceil(math.max(16, row.count:GetStringHeight())) + ROW_GAP
        end
    end

    frame:SetHeight(y - ROW_GAP + 18)
end

-- Apply scale/opacity/position from saved settings. Called after LoadSettings()
-- because the frame is created at file-parse time before SavedVariables exist.
local function ApplyFrameAppearance()
    frame:SetScale(settings.frameScale or 1.0)
    frame:SetAlpha(settings.frameOpacity or 1.0)
    local fp = settings.framePoint
    if type(fp) == "table" and fp.point then
        frame:ClearAllPoints()
        frame:SetPoint(fp.point, UIParent, fp.relPoint or fp.point, fp.x or 0, fp.y or 0)
    end
end

local function ResetFramePosition()
    frame:ClearAllPoints()
    frame:SetPoint("CENTER")
    settings.framePoint = nil
end

-- ============================================================
-- API Scanners
-- ============================================================
local function GetWeaponEnchantText(slotID)
    local tooltipData = C_TooltipInfo.GetInventoryItem("player", slotID)
    if tooltipData then
        for _, line in ipairs(tooltipData.lines) do
            if line.type == Enum.TooltipDataLineType.ItemEnchantmentPermanent then
                if line.leftText then
                    return (line.leftText:gsub("Enchanted: ", ""))
                end
            end
        end
    end
    -- Returns nil when no permanent enchant is present (DK runes are permanent enchants;
    -- GetWeaponEnchantInfo() only sees temporary enchants and must NOT be used as the gate.)
    return nil
end

local function GetLootSpecText()
    local lootSpecID = GetLootSpecialization()
    if lootSpecID == 0 then
        return "Active Spec"
    end
    local _, name = GetSpecializationInfoByID(lootSpecID)
    return name or "Unknown"
end

-- Inventory slots that can have durability (armor + weapons).
-- Used by GetGearDurability for iteration and by the equipment-change event handler
-- to filter out swaps to slots that can't affect durability (rings, trinkets, neck, shirt, tabard).
local DURABILITY_SLOTS = {
    [1]  = true, -- head
    [3]  = true, -- shoulder
    [5]  = true, -- chest
    [6]  = true, -- waist
    [7]  = true, -- legs
    [8]  = true, -- feet
    [9]  = true, -- wrist
    [10] = true, -- hands
    [15] = true, -- back
    [16] = true, -- main hand
    [17] = true, -- off hand
}

-- Returns averagePct, lowestPct -- or nil if the character has no durable items equipped.
local function GetGearDurability()
    local totalCur, totalMax = 0, 0
    local minPct = 100
    local count = 0
    for slot in pairs(DURABILITY_SLOTS) do
        local cur, max = GetInventoryItemDurability(slot)
        if cur and max and max > 0 then
            totalCur = totalCur + cur
            totalMax = totalMax + max
            local pct = (cur / max) * 100
            if pct < minPct then minPct = pct end
            count = count + 1
        end
    end
    if count == 0 then return nil end
    return (totalCur / totalMax) * 100, minPct
end

local function DurabilityStatus(pct)
    if pct > 75 then
        return "good"
    elseif pct > 25 then
        return "warn"
    else
        return "bad"
    end
end

-- Fills the durability row and returns the plain line for chat, or nil if the character has no
-- durable items. Centralised so both ShowLoadoutWindow and the live-refresh event handler stay in
-- sync. The badge follows the lowest item, since one broken piece is what matters on a pull.
local function UpdateDurabilityRow()
    local avgPct, lowPct = GetGearDurability()
    if not avgPct then
        rows.durability:Set("Durability", nil)
        return nil
    end
    local avg, low = math.floor(avgPct + 0.5), math.floor(lowPct + 0.5)
    local status = DurabilityStatus(lowPct)
    rows.durability:Set("Durability", string.format("%s average, %s lowest",
        skin:Wrap(DurabilityStatus(avgPct), avg .. "%"), skin:Wrap(status, low .. "%")), status)
    return string.format("Durability: %d%% (lowest: %d%%)", avg, low)
end

-- ============================================================
-- Display Logic
-- ============================================================
local function GetLoadoutInfo()
    local specIndex = C_SpecializationInfo.GetSpecialization()
    if not specIndex then return "No Spec", nil, "No Set", "Unknown", nil end

    local specID, specName, _, specIconID = C_SpecializationInfo.GetSpecializationInfo(specIndex)

    local talentName = "Unknown"
    if specID and C_ClassTalents.GetLastSelectedSavedConfigID then
        local configID = C_ClassTalents.GetLastSelectedSavedConfigID(specID)
        if configID then
            local info = C_Traits.GetConfigInfo(configID)
            if info then talentName = info.name end
        else
            talentName = "Unsaved / Starter Build"
        end
    end

    local gearName = "No Set"
    if C_EquipmentSet then
        for _, id in ipairs(C_EquipmentSet.GetEquipmentSetIDs()) do
            local name, _, _, isEquipped = C_EquipmentSet.GetEquipmentSetInfo(id)
            if isEquipped then gearName = name break end
        end
    end

    return specName, specIconID, gearName, talentName, specID
end

-- Assigned below the consumable engine, which it reads.
local UpdateConsumableRows

-- ============================================================
-- Rogue Weapon Poisons
-- ============================================================
-- Aura spell ids for every current weapon poison, split by category because a Rogue
-- runs one lethal and one non-lethal at a time (Dragon-Tempered Blades permits a
-- second of each; this display names whichever it finds first per category). The
-- ability and its hour-long self-buff share one spell id. 381664/381637 are confirmed
-- against the Warcraft Wiki 12.0.1 trackable-aura list; the five older ids predate
-- Dragonflight and have been stable for years. A wrong id here produces a false
-- "Missing!" warning, so every id must be scan-verified in-client before release.
local LETHAL_POISON_IDS    = { 2823, 315584, 8679, 381664 } -- Deadly, Instant, Wound, Amplifying
local NONLETHAL_POISON_IDS = { 3408, 5761, 381637 }         -- Crippling, Numbing, Atrophic

-- Returns the localized name of the first active poison in the list (nil if none is
-- active), plus whether the player knows at least one poison in the list at all.
-- Knowledge gates the warning: a spec or build without a poison category should not
-- warn about it, and non-Rogues are filtered before this is ever called.
local function GetActivePoison(spellIDs)
    local known = false
    for _, spellID in ipairs(spellIDs) do
        if IsPlayerSpell(spellID) then
            known = true
            local aura = C_UnitAuras.GetPlayerAuraBySpellID(spellID)
            if aura and aura.name then
                return aura.name, true
            end
        end
    end
    return nil, known
end

-- Fills the poison rows. A category the character does not know hides itself, so builds
-- without a non-lethal poison are never nagged.
local function UpdatePoisonRows(show)
    local function Fill(row, label, spellIDs)
        local name, known
        if show then name, known = GetActivePoison(spellIDs) end
        if known then
            row:Set(label, name or skin:Wrap("bad", "Missing"), name and "good" or "bad")
        else
            row:Set(label, nil)
        end
    end
    Fill(rows.lethal, "Lethal poison", LETHAL_POISON_IDS)
    Fill(rows.nonlethal, "Non-lethal poison", NONLETHAL_POISON_IDS)
end

-- Fills the rune rows (Death Knights only) and returns the plain line for chat.
-- GetWeaponEnchantText returns nil when no permanent enchant is found, and its return value both
-- detects and names the rune; GetWeaponEnchantInfo() is intentionally not used here because it
-- only reports temporary enchants.
local function UpdateRuneRows(show)
    rows.mainHand:Set("Rune", nil)
    rows.offHand:Set("Rune", nil)
    if not show then return "" end

    local function Fill(row, label, rune)
        row:Set(label, rune or skin:Wrap("bad", "Missing"), rune and "good" or "bad")
        return rune or "Missing!"
    end
    if GetInventoryItemID("player", 17) then
        local mainHand = Fill(rows.mainHand, "Main hand rune", GetWeaponEnchantText(16))
        local offHand  = Fill(rows.offHand, "Off hand rune", GetWeaponEnchantText(17))
        return "Runes: " .. mainHand .. " / " .. offHand
    end
    return "Rune: " .. Fill(rows.mainHand, "Rune", GetWeaponEnchantText(16))
end

local function SetNotice(status, text)
    noticeLabel.shown = text ~= nil
    if text then
        noticeBadge:SetStatus(status)
        noticeLabel:SetText(text)
    end
end

-- Re-reads the rows that can change while the window is open, without announcing anything.
local lastSwitch, lastDiffID, lastInstID
local function UpdateLoadoutWindow()
    local specName, specIconID, gearName, talentName, specID = GetLoadoutInfo()

    local presetID = settings.dungeonPresets[lastInstID]
    if lastSwitch then
        SetNotice(lastSwitch.ok and "good" or "bad", lastSwitch.text)
    elseif IsMythicDifficulty(lastDiffID) and presetID and specID
        and C_ClassTalents.GetLastSelectedSavedConfigID(specID) ~= presetID then
        local pInfo = C_Traits.GetConfigInfo(presetID)
        SetNotice("bad", "Wrong loadout. Need: " .. (pInfo and pInfo.name or "Unknown"))
    else
        SetNotice(nil)
    end

    if specIconID then specIcon:SetTexture(specIconID) end
    specLabel:SetText(specName)
    talentLabel:SetText(skin:Wrap("textMuted", "Talents: ") .. talentName)
    rows.gear:Set("Gear", gearName)
    rows.lootSpec:Set("Loot spec", settings.showLootSpec and GetLootSpecText() or nil)

    local durabilityLine
    if settings.showDurability then
        durabilityLine = UpdateDurabilityRow()
    else
        rows.durability:Set("Durability", nil)
    end

    local _, classFilename = UnitClass("player")
    local runeLine = UpdateRuneRows(classFilename == "DEATHKNIGHT")
    UpdatePoisonRows(settings.showPoisons and classFilename == "ROGUE")
    UpdateConsumableRows()
    LayoutLoadoutWindow()

    return talentName, durabilityLine or "", runeLine
end

-- Colors inside the text come from the theme, so rebuild the open window when it changes.
skin:OnChange(function()
    if frame:IsShown() then UpdateLoadoutWindow() end
end)

-- switched is nil, or { ok = bool, name = loadout, text = what happened } from auto-switch.
local function ShowLoadoutWindow(switched, cachedDiffID, cachedInstID)
    lastSwitch, lastDiffID, lastInstID = switched, cachedDiffID, cachedInstID
    if not lastDiffID then
        local _, _, d, _, _, _, _, i = GetInstanceInfo()
        lastDiffID, lastInstID = d, i
    end

    local talentName, durabilityLine, runeLine = UpdateLoadoutWindow()

    if settings.sayLoadout then
        Announce("Talents: " .. (switched and switched.ok and switched.name or talentName))
    end

    if settings.sayDurability and durabilityLine ~= "" then
        Announce(durabilityLine)
    end

    if settings.sayRunes and runeLine ~= "" then
        Announce(runeLine)
    end

    -- (Phase 4: announce low consumables here, gated on settings.sayConsumables)

    frame:Show()
end

-- ============================================================
-- Options Window (lazy-built on first /rcl)
-- ============================================================
local optionsFrame

-- Forward declarations for the Tracked Consumables manager (Phase 2 UI). The options page and the
-- /rcl handler need these names in scope, but the actual bodies live AFTER the consumable engine
-- (they call ConsumableName/ConsumableCount/ConsumableStatus/UntrackConsumable, which aren't
-- lexically visible until then). Declared here, assigned later.
local EnsureConsumablesFrame, UpdateConsumablesDisplay

local function OpenConsumables()
    EnsureConsumablesFrame()
    UpdateConsumablesDisplay()
    RCLConsumablesFrame:Show()
end

-- One on/off row bound to a key in settings.
local function Toggle(page, key, label, help, disabled)
    page:Switch({
        label = label, help = help, disabled = disabled,
        get = function() return settings[key] end,
        set = function(on) settings[key] = on end,
    })
end

local function BuildReadyCheckPage(page)
    page:Section("When to show the window")
    Toggle(page, "showInRaid", "In raids", "Shows your loadouts when a ready check fires inside a raid.")
    Toggle(page, "showInDungeon", "In dungeons", "Shows your loadouts when a ready check fires inside a dungeon.")

    page:Section("What to show on it")
    Toggle(page, "showLootSpec", "Loot specialization", "Reads \"Active Spec\" when you haven't set a separate loot spec.")
    Toggle(page, "showDurability", "Gear durability", "Your average, and the lowest single item.")
    Toggle(page, "showPoisons", "Missing poisons (Rogue only)", "Your lethal and non-lethal poisons, with a warning when one is missing. Other classes never see it.")
    Toggle(page, "showConsumables", "Tracked consumables", "The items you track and how many you carry.")
    Toggle(page, "consumablesLowOnly", "Only list low or missing consumables", "Hides the ones you have enough of.",
        function() return not settings.showConsumables end)
    page:Buttons({ { text = "Manage consumables...", onClick = OpenConsumables } })
end

local function BuildAnnouncementsPage(page)
    page:Section("Post to chat on a ready check")
    Toggle(page, "sayLoadout", "Talent loadout", "Tells your group which talent loadout you're using.")
    Toggle(page, "sayRunes", "Runes (Death Knight only)", "Your active Runeforge enchants.")
    Toggle(page, "sayDurability", "Gear durability", "Your average durability, and the lowest single item.")

    page:Section("Where to post")
    page:Choice({
        label = "Chat channel", name = "RCLChannelDropdown", width = 160,
        help = "Smart picks /instance, /raid or /party from your current group, and /say when you're alone.",
        options = CHANNEL_OPTIONS,
        get = function() return settings.outputChannel end,
        set = function(value) settings.outputChannel = value end,
    })
end

local function BuildAutoSwitchPage(page)
    page:Section("Mythic+")
    Toggle(page, "autoSwitch", "Switch talents on a ready check", "Changes to the loadout you picked below for the Mythic or Mythic+ dungeon you're in.")

    page:Section("Loadout for each dungeon")

    -- The dungeon pool and the saved loadouts are read each time the page refreshes, so a new
    -- season or a spec change shows up without a reload.
    local dungeons, configs, problem = {}, {}, nil
    local dungeonRows = {}
    local message = page:Text(function() return problem or "" end)
    message.hidden = function() return problem == nil end

    local function PresetName(dungeon)
        local configID = dungeon and settings.dungeonPresets[dungeon.id]
        if not configID then return "None" end
        local info = C_Traits.GetConfigInfo(configID)
        return info and info.name or "Unknown"
    end

    local function AddDungeonRow(i)
        dungeonRows[i] = page:Control({
            label = "", controls = { function(card)
                return skin:CreateDropdown(card, {
                    width = 190,
                    text = function() return PresetName(dungeons[i]) end,
                    menu = function(menu)
                        local dungeon = dungeons[i]
                        if not dungeon then return end
                        menu:Radio("None",
                            function() return settings.dungeonPresets[dungeon.id] == nil end,
                            function() settings.dungeonPresets[dungeon.id] = nil end)
                        if #configs == 0 then menu:Title("No saved loadouts") end
                        for _, configID in ipairs(configs) do
                            local info = C_Traits.GetConfigInfo(configID)
                            menu:Radio(info and info.name or "Unnamed",
                                function() return settings.dungeonPresets[dungeon.id] == configID end,
                                function() settings.dungeonPresets[dungeon.id] = configID end)
                        end
                    end,
                })
            end },
        })
        dungeonRows[i].hidden = function() return problem ~= nil or dungeons[i] == nil end
        dungeonRows[i].gap = 4
    end

    function page.BeforeRefresh()
        local specIndex = C_SpecializationInfo.GetSpecialization()
        dungeons = GetSeasonalDungeons()
        RetireStalePresets(dungeons)
        problem, configs = nil, {}
        if not specIndex then
            problem = "Pick a specialization to choose loadouts."
        elseif #dungeons == 0 then
            problem = "The game hasn't sent this season's dungeon list yet. Close this window and open it again in a moment."
        else
            configs = C_ClassTalents.GetConfigIDsBySpecID((C_SpecializationInfo.GetSpecializationInfo(specIndex))) or {}
        end
        for i = #dungeonRows + 1, #dungeons do AddDungeonRow(i) end
        for i, row in ipairs(dungeonRows) do
            if dungeons[i] then row.frame.label:SetText(dungeons[i].name) end
        end
    end

    page:Buttons({ {
        text = "Clear all presets",
        onClick = function()
            wipe(settings.dungeonPresets)
            if settings.retiredDungeonPresets then wipe(settings.retiredDungeonPresets) end
            print("|cff00ccff[RCL]|r All dungeon presets cleared.")
            page:Refresh()
        end,
    } })
    page:PinLast()
end

local function BuildAppearancePage(page)
    page:ThemePicker()

    page:Section("Ready check window")
    page:Slider({
        label = "Scale", help = "1.00 is the normal size.", min = 0.5, max = 2.0, step = 0.05,
        format = function(v) return string.format("%.2f", v) end,
        get = function() return settings.frameScale or 1.0 end,
        set = function(v)
            settings.frameScale = v
            frame:SetScale(v)
        end,
    })
    page:Slider({
        label = "Opacity", help = "100% is fully solid.", min = 0.1, max = 1.0, step = 0.05,
        format = function(v) return string.format("%d%%", math.floor(v * 100 + 0.5)) end,
        get = function() return settings.frameOpacity or 1.0 end,
        set = function(v)
            settings.frameOpacity = v
            frame:SetAlpha(v)
        end,
    })
    Toggle(page, "lockFrame", "Lock position", "Stops the ready check window from being dragged.")
    page:Buttons({ {
        text = "Reset position",
        onClick = function()
            ResetFramePosition()
            print("|cff00ccff[RCL]|r Frame position reset to center.")
        end,
    } })
end

local function EnsureOptionsFrame()
    if optionsFrame then return end
    optionsFrame = skin:CreateWindow({
        name = "RCLOptionsFrame", title = "ReadyCheck Loadouts", addon = addonName,
        width = 760, height = 560, minWidth = 640, minHeight = 420,
        hint = "Changes save as you go. /rcl opens this window.",
        buttons = { {
            text = "Test window",
            onClick = function()
                optionsFrame:Hide()
                ShowLoadoutWindow()
            end,
        } },
        pages = {
            { title = "Ready check",   build = BuildReadyCheckPage },
            { title = "Announcements", build = BuildAnnouncementsPage },
            { title = "Auto-switch",   build = BuildAutoSwitchPage },
            { title = "Appearance",    build = BuildAppearancePage },
        },
    })
end

-- ============================================================
-- Events & Controller
-- ============================================================
local eFrame = CreateFrame("Frame")
eFrame:RegisterEvent("ADDON_LOADED")
eFrame:RegisterEvent("READY_CHECK")
eFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
eFrame:RegisterEvent("UPDATE_INVENTORY_DURABILITY")
eFrame:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
eFrame:RegisterEvent("PLAYER_LOGIN")
eFrame:SetScript("OnEvent", function(self, event, arg1)
    if event == "ADDON_LOADED" and arg1 == addonName then
        LoadSettings()
        skin:Apply()
        ApplyFrameAppearance()

    elseif event == "PLAYER_LOGIN" then
        InitConsumableStore()

    elseif event == "UPDATE_INVENTORY_DURABILITY" or event == "PLAYER_EQUIPMENT_CHANGED" then
        -- Live-refresh the durability label so it stays accurate if gear takes damage,
        -- gets repaired, or is swapped while the ready check window is open.
        -- PLAYER_EQUIPMENT_CHANGED passes (slot, hasItem); skip slots that can't have durability
        -- to avoid redundant rebuilds during tier/trinket/ring swaps.
        -- UPDATE_INVENTORY_DURABILITY has no slot arg and always indicates a relevant change.
        if event == "PLAYER_EQUIPMENT_CHANGED" and not DURABILITY_SLOTS[arg1] then return end
        if frame:IsShown() and settings.showDurability then
            UpdateDurabilityRow()
            LayoutLoadoutWindow()
        end

    elseif event == "READY_CHECK" then
        local inInst, instType = IsInInstance()
        local _, _, diffID, _, _, _, _, instID = GetInstanceInfo()
        local isMythic = IsMythicDifficulty(diffID)

        local switched
        if isMythic and settings.autoSwitch and not InCombatLockdown() then
            local presetID = settings.dungeonPresets[instID]
            local specIndex = C_SpecializationInfo.GetSpecialization()
            if presetID and specIndex then
                local specID = C_SpecializationInfo.GetSpecializationInfo(specIndex)
                local currentID = C_ClassTalents.GetLastSelectedSavedConfigID(specID)
                if currentID ~= presetID and C_ClassTalents.CanChangeTalents() then
                    local ok = C_ClassTalents.LoadConfig(presetID, true)
                    local pInfo = C_Traits.GetConfigInfo(presetID)
                    local pName = pInfo and pInfo.name or "Preset"
                    if ok then
                        switched = { ok = true, name = pName, text = "Auto-switched to " .. pName }
                    else
                        switched = { ok = false, text = "Auto-switch failed. Load " .. pName .. " yourself." }
                        print("|cff00ccff[RCL]|r LoadConfig returned false for preset:", pName)
                    end
                end
            end
        end

        local shouldShow = false
        if instType == "raid"  and settings.showInRaid    then shouldShow = true end
        if instType == "party" and settings.showInDungeon then shouldShow = true end
        if not inInst then shouldShow = true end

        if shouldShow then
            ShowLoadoutWindow(switched, diffID, instID)
        end

    elseif event == "PLAYER_REGEN_DISABLED" then
        frame:Hide()
        if optionsFrame then optionsFrame:Hide() end
    end
end)

-- ============================================================
-- Consumable Tracking (Phase 1: data + counting engine, no UI)
-- ============================================================

-- Lazy reverse index of itemID -> { label = <category label>, name = <item name>, ids = <set> },
-- built once from RCL.CONSUMABLE_CATALOG and cached in this upvalue. A catalog item now carries an
-- `ids` set (two itemIDs for Midnight crafted Silver+Gold tiers, one for non-crafted/legacy items);
-- EVERY id in that set is mapped to the SAME shared info table, so any tier resolves to the same
-- label, name, and the complete id set.
local catalogIndex
local function GetCatalogInfo(id)
    if not catalogIndex then
        catalogIndex = {}
        for _, category in ipairs(RCL.CONSUMABLE_CATALOG or {}) do
            for _, item in ipairs(category.items or {}) do
                local info = { label = category.label, name = item.name, ids = item.ids }
                for _, tierID in ipairs(item.ids or {}) do
                    catalogIndex[tierID] = info
                end
            end
        end
    end
    local info = catalogIndex[id]
    if info then
        return info.label, info.name, info.ids
    end
    return nil
end

-- Collapse an itemID to a stable identity for deduping. A catalogued item maps to its set's first id
-- (all of its quality tiers share one id set, so every tier collapses to the same key); an
-- uncatalogued id maps to itself. Used by BOTH the bag scan and the tracker so they group the tiers
-- of a catalog item identically.
local function CatalogKey(id)
    local _, _, ids = GetCatalogInfo(id)
    return (ids and ids[1]) or id
end

-- Display name: prefer the curated catalog name, then the live item cache, then a placeholder.
local function ConsumableName(id)
    local _, name = GetCatalogInfo(id)
    if name then return name end
    C_Item.RequestLoadItemDataByID(id)
    local itemName = C_Item.GetItemInfo(id)
    if itemName then return itemName end
    -- Name still unavailable (item not cached on this character, common right after an import). The
    -- load requested above will fire GET_ITEM_INFO_RECEIVED and trigger a redraw once the data
    -- arrives; until then keep showing the "item:id" placeholder.
    return "item:" .. id
end

-- Single source of truth for counts: carried bags only (no bank, no charges, no reagent bank).
-- When the id belongs to a catalog item, sum GetItemCount across EVERY id in its set so a stack
-- split across the Silver and Gold quality tiers is counted once, in full. Uncatalogued ids fall
-- back to a single GetItemCount. The bags-only flags (false, false, false) are identical in both
-- paths.
local function ConsumableCount(id)
    local _, _, ids = GetCatalogInfo(id)
    if ids then
        local total = 0
        for _, tierID in ipairs(ids) do
            total = total + C_Item.GetItemCount(tierID, false, false, false)
        end
        return total
    end
    return C_Item.GetItemCount(id, false, false, false)
end

-- Colors for the game's own chat window. Returns (colorEscape, statusWord).
local function ConsumableColor(count, threshold)
    if count == 0 then
        return "|cffff0000", "out"
    elseif count < threshold then
        return "|cffffff00", "low"
    else
        return "|cff00ff00", "ok"
    end
end

-- The same rule for the themed windows. Returns a badge status and the word next to it.
local STATUS_OF = { out = { "bad", "Out" }, low = { "warn", "Low" }, ok = { "good", "OK" } }
local function ConsumableStatus(count, threshold)
    local _, word = ConsumableColor(count, threshold)
    return STATUS_OF[word][1], STATUS_OF[word][2]
end

-- Index in settings.trackedConsumables that represents the same item as `id`, or nil. Matching is
-- by CatalogKey, so tracking either quality tier of a catalog item resolves to the single existing
-- entry no matter which tier id it was stored under -- no duplicate per catalog item. Uncatalogued
-- ids still match only their exact id. (Storage stays id-based; we do not rewrite saved entries.)
local function FindTrackedIndex(id)
    local key = CatalogKey(id)
    for i, entry in ipairs(settings.trackedConsumables) do
        if CatalogKey(entry.id) == key then return i end
    end
    return nil
end

-- Add or update a tracked consumable, then warm the item cache for its name.
local function TrackConsumable(id, threshold)
    local index = FindTrackedIndex(id)
    if index then
        settings.trackedConsumables[index].threshold = threshold or settings.trackedConsumables[index].threshold or DEFAULT_CONSUMABLE_THRESHOLD
    else
        table.insert(settings.trackedConsumables, {
            id        = id,
            threshold = threshold or DEFAULT_CONSUMABLE_THRESHOLD,
        })
    end
    C_Item.RequestLoadItemDataByID(id)
end

-- Remove a tracked consumable if present. Returns true when something was removed.
local function UntrackConsumable(id)
    local index = FindTrackedIndex(id)
    if index then
        table.remove(settings.trackedConsumables, index)
        return true
    end
    return false
end

-- Shared output for /rcl tracklist and /rcldebug so the two can never drift.
local function PrintTrackedList()
    if #settings.trackedConsumables == 0 then
        print("|cff00ccff[RCL]|r No consumables tracked.")
        return
    end
    for _, entry in ipairs(settings.trackedConsumables) do
        local count = ConsumableCount(entry.id)
        local color, status = ConsumableColor(count, entry.threshold)
        print(string.format("|cff00ccff[RCL]|r %s%s|r: %d / %d (%s)",
            color, ConsumableName(entry.id), count, entry.threshold, status))
    end
end

-- Scan carried bags for consumables (and optionally everything else). Returns a sorted list of
-- { id, count, label }. Discovery only; counts come from ConsumableCount so this and the tracker
-- always agree. includeOther=true also surfaces non-consumable items (e.g. Auto-Hammer).
local function ScanBags(includeOther)
    local seen, found = {}, {}
    local containers = {}
    for bag = 0, NUM_BAG_SLOTS do
        table.insert(containers, bag)
    end
    table.insert(containers, Enum.BagIndex.ReagentBag)
    for _, bag in ipairs(containers) do
        local slots = C_Container.GetContainerNumSlots(bag) or 0
        for slot = 1, slots do
            local id = C_Container.GetContainerItemID(bag, slot)
            -- Collapse all quality tiers of a catalog item onto ONE row: dedupe by CatalogKey (the
            -- item's first tier id) rather than the raw id, and report the summed ConsumableCount.
            -- A flask carried at both Silver and Gold thus appears once with the combined count;
            -- uncatalogued ids key on themselves and stay individual.
            local key = id and CatalogKey(id)
            if id and not seen[key] then
                local _, _, _, _, _, classID = C_Item.GetItemInfoInstant(id)
                if includeOther or classID == Enum.ItemClass.Consumable then
                    seen[key] = true
                    table.insert(found, {
                        id    = key,
                        count = ConsumableCount(key),
                        label = GetCatalogInfo(key) or "Uncatalogued",
                    })
                end
            end
        end
    end
    table.sort(found, function(a, b)
        if a.label ~= b.label then return a.label < b.label end
        return ConsumableName(a.id) < ConsumableName(b.id)
    end)
    return found
end

-- Fills the consumables block of the ready check window. Assigned to the local forward-declared
-- above ShowLoadoutWindow (depends on ConsumableCount/ConsumableStatus/ConsumableName/
-- DEFAULT_CONSUMABLE_THRESHOLD, which aren't in scope until here).
function UpdateConsumableRows()
    consumablesShown = 0
    if not settings.showConsumables then return end
    for _, entry in ipairs(settings.trackedConsumables or {}) do
        local count = ConsumableCount(entry.id)
        local status, word = ConsumableStatus(count, entry.threshold or DEFAULT_CONSUMABLE_THRESHOLD)
        if (not settings.consumablesLowOnly) or status ~= "good" then
            consumablesShown = consumablesShown + 1
            local row = AcquireConsumableRow(consumablesShown)
            row.badge:SetStatus(status)
            row.name:SetText(ConsumableName(entry.id))
            row.count:SetText(status == "good" and tostring(count) or (count .. "  " .. skin:Wrap(status, word)))
        end
    end
end

-- ============================================================
-- Consumable Tracking (Phase 2: tracked-consumables manager UI)
-- ============================================================
-- These assign the locals forward-declared above BuildReadyCheckPage. They sit HERE, after the
-- consumable engine, because their bodies call ConsumableName/ConsumableCount/ConsumableStatus/
-- UntrackConsumable -- locals not in lexical scope until this point. (Plain `function Name` rather
-- than `local function Name`, so we populate the existing upvalues instead of shadowing them.)

local MANAGER_PAD = 20

-- Build the manager frame once; no-op on subsequent calls.
function EnsureConsumablesFrame()
    if RCLConsumablesFrame then return end

    local f = skin:CreatePanel({
        name = "RCLConsumablesFrame", eyebrow = "ReadyCheck Loadouts", title = "Tracked consumables",
        width = 480, height = 500, minWidth = 440, minHeight = 320, strata = "DIALOG", escape = true,
    })

    -- "Add from Bags" dropdown: lists carried consumables that aren't tracked yet; picking one
    -- tracks it.
    f.addBags = skin:CreateDropdown(f, {
        name = "RCLAddBagsDropdown", text = "Add from bags",
        menu = function(menu)
            local addedAny = false
            for _, entry in ipairs(ScanBags(false)) do
                if FindTrackedIndex(entry.id) == nil then
                    menu:Button(ConsumableName(entry.id) .. "  x" .. entry.count, function()
                        TrackConsumable(entry.id)
                        UpdateConsumablesDisplay()
                    end)
                    addedAny = true
                end
            end
            if not addedAny then menu:Title("Nothing new to add") end
        end,
    })

    -- "Add from Catalog" dropdown: the curated quick-add source. Each catalog category becomes a
    -- submenu, each item a leaf that tracks its canonical id.
    f.addCatalog = skin:CreateDropdown(f, {
        name = "RCLAddCatalogDropdown", text = "Add from catalog",
        menu = function(menu)
            for _, category in ipairs(RCL.CONSUMABLE_CATALOG or {}) do
                local submenu = menu:Button(category.label)
                for _, item in ipairs(category.items) do
                    submenu:Button(item.name, function()
                        TrackConsumable(item.ids[1])
                        UpdateConsumablesDisplay()
                    end)
                end
            end
        end,
    })

    -- "Copy from..." dropdown: lists every other character with a non-empty saved list; picking one
    -- opens a confirm popup that replaces this character's tracked list with a copy of theirs.
    f.copyFrom = skin:CreateDropdown(f, {
        name = "RCLCopyFromDropdown", text = "Copy from...",
        menu = function(menu)
            local store = ReadyCheckLoadoutsAccountDB and ReadyCheckLoadoutsAccountDB.consumablesByCharacter
            local addedAny = false
            for key, value in pairs(store or {}) do
                if key ~= myCharKey and type(value) == "table" and #value > 0 then
                    menu:Button(key, function()
                        StaticPopup_Show("RCL_COPY_CONSUMABLES", key, nil, { sourceKey = key })
                    end)
                    addedAny = true
                end
            end
            if not addedAny then menu:Title("No other characters with a saved list") end
        end,
    })

    -- Quick-add search: an as-you-type box that lists untracked matches from BOTH the bags scan and
    -- the catalog (the exact two sources the Add dropdowns use), so an item can be added without
    -- opening the long dropdowns.
    local UpdateSearchResults
    f.search = skin:CreateInput(f, {
        name = "RCLAddSearchBox", placeholder = "Search bags and catalog", icon = "search",
        onChange = function() if UpdateSearchResults then UpdateSearchResults() end end,
    })
    -- Enter in this box shouldn't clear the results, so it only drops the cursor.
    f.search:SetScript("OnEnterPressed", f.search.ClearFocus)

    -- Results sit over the list, opaque, and grow downward with the number of matches.
    local results = CreateFrame("Frame", "RCLSearchResults", f)
    results:SetFrameLevel(f:GetFrameLevel() + 30)
    results:EnableMouse(true)
    skin:Box(results, 8, { fill = "surface", border = "control" })
    results:Hide()
    f.results = results

    -- Pool of up to 8 result buttons. Each shows an item icon, a name and a quantity (bag count) or
    -- blank. OnClick tracks the item via the same TrackConsumable + UpdateConsumablesDisplay path the
    -- Add dropdowns use, then re-runs the search so the just-added item drops out of the list.
    results.buttons = {}
    for i = 1, 8 do
        local btn = CreateFrame("Button", nil, results)
        btn.hover = skin:Box(btn, 6, { fill = false, border = false })
        btn.icon = btn:CreateTexture(nil, "ARTWORK")
        btn.icon:SetSize(18, 18)
        btn.icon:SetPoint("LEFT", btn, "LEFT", 6, 0)
        btn.qty = skin:Text(btn, "mono", "textMuted", "RIGHT")
        btn.qty:SetPoint("RIGHT", btn, "RIGHT", -8, 0)
        btn.name = skin:Text(btn, "body", "text")
        btn.name:SetWordWrap(false)
        btn.name:SetPoint("LEFT", btn.icon, "RIGHT", 8, 0)
        btn.name:SetPoint("RIGHT", btn.qty, "LEFT", -6, 0)
        btn:SetScript("OnEnter", function() btn.hover:Set({ fill = "surfaceHi" }) end)
        btn:SetScript("OnLeave", function() btn.hover:Set({ fill = false }) end)
        btn:SetScript("OnClick", function(self)
            if self.matchId then
                TrackConsumable(self.matchId)
                UpdateConsumablesDisplay()
                UpdateSearchResults()
            end
        end)
        btn:Hide()
        results.buttons[i] = btn
    end

    local function LayoutResults()
        local height = math.max(26, Theme:FontSize("body") + 12)
        for i, btn in ipairs(results.buttons) do
            btn:SetHeight(height)
            btn:ClearAllPoints()
            btn:SetPoint("TOPLEFT", results, "TOPLEFT", 5, -(5 + (i - 1) * height))
            btn:SetPoint("RIGHT", results, "RIGHT", -5, 0)
        end
        results:SetHeight((results.shown or 0) * height + 10)
    end

    -- Rebuild the result list from the current query. Sources and the tracked-skip check mirror the
    -- two Add dropdowns exactly; de-dupe is by CatalogKey, preferring the bag entry so its count shows.
    function UpdateSearchResults()
        local query = strtrim(f.search:GetText() or ""):lower()
        if query == "" then
            results:Hide()
            return
        end

        local byKey, candidates = {}, {}

        -- Untracked bag consumables, exactly like "Add from Bags": ScanBags returns entries whose .id
        -- is already the CatalogKey, with a summed .count we can surface as the quantity.
        for _, entry in ipairs(ScanBags(false)) do
            if FindTrackedIndex(entry.id) == nil then
                local key = CatalogKey(entry.id)
                if not byKey[key] then
                    local cand = { id = entry.id, name = ConsumableName(entry.id), count = entry.count }
                    byKey[key] = cand
                    candidates[#candidates + 1] = cand
                end
            end
        end

        -- Untracked catalog entries, exactly like "Add from Catalog": walk each category's items and
        -- track item.ids[1]. Only add when the CatalogKey is new, so a bag entry (with its count) wins.
        for _, category in ipairs(RCL.CONSUMABLE_CATALOG or {}) do
            for _, item in ipairs(category.items) do
                local id = item.ids[1]
                if FindTrackedIndex(id) == nil then
                    local key = CatalogKey(id)
                    if not byKey[key] then
                        local cand = { id = id, name = item.name, count = nil }
                        byKey[key] = cand
                        candidates[#candidates + 1] = cand
                    end
                end
            end
        end

        -- Plain-substring name match (1, true => no pattern interpretation).
        local matches = {}
        for _, cand in ipairs(candidates) do
            local nameLower = (cand.name or ""):lower()
            if string.find(nameLower, query, 1, true) then
                matches[#matches + 1] = cand
            end
        end
        table.sort(matches, function(a, b) return (a.name or "") < (b.name or "") end)

        results.shown = 0
        for i, btn in ipairs(results.buttons) do
            local cand = matches[i]
            if cand then
                local _, _, _, _, iconID = C_Item.GetItemInfoInstant(cand.id)
                btn.icon:SetTexture(iconID or 134400)
                btn.name:SetText(cand.name)
                btn.qty:SetText(cand.count and ("x" .. cand.count) or "")
                btn.matchId = cand.id
                btn:Show()
                results.shown = i
            else
                btn.matchId = nil
                btn:Hide()
            end
        end

        LayoutResults()
        results:SetShown(results.shown > 0)
    end

    -- Column headers. Quantity and threshold explain themselves on hover.
    local function Header(text, justify, tip)
        local h = CreateFrame("Frame", nil, f)
        h.text = skin:Text(h, "eyebrow", "textMuted", justify)
        h.text:SetAllPoints(h)
        h.text:SetText(text:upper())
        h:EnableMouse(true)
        skin:Tooltip(h, text, tip)
        return h
    end
    f.hItem = Header("Item", "LEFT", "The consumable being tracked. Hover a row's icon or name for its full in-game tooltip.")
    f.hQty = Header("Carrying", "LEFT", "How many you carry, summed across both quality tiers. OK means at or above your threshold, Low means below it, Out means none.")
    f.hThreshold = Header("Warn below", "CENTER", "The low-water mark. Your count reads Low below this number and Out at zero. Adjust it with the - and + buttons or type a value.")

    f.list = skin:CreateScroll(f)
    f.holder = CreateFrame("Frame", nil, f)
    f.holder:SetSize(10, 10)
    f.list.scroll:SetScrollChild(f.holder)
    f.rows = {}

    f.emptyText = skin:Text(f, "body", "textMuted", "CENTER")
    f.emptyText:SetPoint("CENTER", f.list.scroll, "CENTER", 0, 0)
    f.emptyText:SetText("No consumables tracked yet. Add some from your bags or the catalog above, or type /rcl track <itemID>.")

    function f.Layout()
        local width = f:GetWidth()
        local inner = width - MANAGER_PAD * 2
        local y = f.LayoutHead() + 14
        local half = math.floor((inner - 8) / 2)
        for i, control in ipairs({ f.addBags, f.addCatalog, f.copyFrom, f.search }) do
            local column, line = (i - 1) % 2, math.floor((i - 1) / 2)
            control:ClearAllPoints()
            control:SetWidth(half)
            control:SetHeight(f.addBags:GetHeight())
            control:SetPoint("TOPLEFT", f, "TOPLEFT", MANAGER_PAD + column * (half + 8), -(y + line * (f.addBags:GetHeight() + 8)))
        end
        y = y + 2 * f.addBags:GetHeight() + 8
        results:ClearAllPoints()
        results:SetPoint("TOPLEFT", f, "TOPLEFT", MANAGER_PAD, -(y + 6))
        results:SetWidth(inner)
        LayoutResults()
        y = y + 16

        -- Columns, right to left: + box - | carrying | name
        local scale = math.max(1, (Theme:TextScale() + 1) / 2)
        f.boxWidth = math.floor(46 * scale)
        f.stepWidth = f.boxWidth + 2 * 26 + 12
        f.qtyWidth = math.floor(84 * scale)
        local headHeight = Theme:FontSize("eyebrow") + 4
        f.hItem:ClearAllPoints()
        f.hItem:SetPoint("TOPLEFT", f, "TOPLEFT", MANAGER_PAD + 64, -y)
        f.hItem:SetSize(math.max(40, inner - 64 - f.stepWidth - f.qtyWidth - 24), headHeight)
        f.hThreshold:ClearAllPoints()
        f.hThreshold:SetPoint("TOPRIGHT", f, "TOPRIGHT", -(MANAGER_PAD + 12), -y)
        f.hThreshold:SetSize(f.stepWidth, headHeight)
        f.hQty:ClearAllPoints()
        f.hQty:SetPoint("RIGHT", f.hThreshold, "LEFT", -12, 0)
        f.hQty:SetSize(f.qtyWidth, headHeight)
        y = y + headHeight + 8

        f.list.scroll:ClearAllPoints()
        f.list.scroll:SetPoint("TOPLEFT", f, "TOPLEFT", MANAGER_PAD, -y)
        f.list.scroll:SetSize(inner, math.max(20, f:GetHeight() - y - 18))
        f.list.bar:ClearAllPoints()
        f.list.bar:SetPoint("TOPRIGHT", f, "TOPRIGHT", -7, -y)
        f.list.bar:SetHeight(math.max(20, f:GetHeight() - y - 30))
        f.emptyText:SetWidth(inner - 40)
        f.rowHeight = math.max(34, Theme:FontSize("body") + 20)
    end

    f:SetScript("OnSizeChanged", function() UpdateConsumablesDisplay() end)
    f:SetScript("OnHide", function() f.search:SetText("") end)
    skin:OnChange(function() if f:IsShown() then UpdateConsumablesDisplay() end end)
end

-- One row of the list: remove, icon, name, how many you carry, and the warning threshold.
local function CreateManagerRow(f)
    local row = CreateFrame("Frame", nil, f.holder)
    row.line = skin:Fill(row, "border", "BACKGROUND", 1)
    row.line:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 0, 0)
    row.line:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", 0, 0)

    -- Hovering anywhere on the row (icon, name, or count) shows the item tooltip.
    row:EnableMouse(true)
    row:SetScript("OnEnter", function(self)
        if self.entry then
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(self.entry.id)
            GameTooltip:Show()
        end
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)

    -- The pooled handlers read row.entry, so they always act on whatever item this row shows now.
    row.remove = skin:CreateButton(row, {
        icon = "cross", height = 24, iconSize = 10, tooltip = "Stop tracking",
        onClick = function()
            if row.entry then
                UntrackConsumable(row.entry.id)
                UpdateConsumablesDisplay()
            end
        end,
    })
    row.remove:SetPoint("LEFT", row, "LEFT", 0, 0)

    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(22, 22)
    row.icon:SetPoint("LEFT", row.remove, "RIGHT", 10, 0)

    row.name = skin:Text(row, "body", "text")
    row.name:SetWordWrap(false)

    local function Step(by)
        row.thresholdBox:ClearFocus()   -- saves a half-typed number first
        local e = row.entry
        if e then
            e.threshold = math.max(1, (e.threshold or DEFAULT_CONSUMABLE_THRESHOLD) + by)
            UpdateConsumablesDisplay()
        end
    end
    row.plus = skin:CreateButton(row, { icon = "plus", height = 26, iconSize = 10, onClick = function() Step(1) end })
    row.plus:SetPoint("RIGHT", row, "RIGHT", -12, 0)
    row.thresholdBox = skin:CreateInput(row, {
        numeric = true, maxLetters = 5, justify = "CENTER", commitOnBlur = true,
        get = function() return row.entry and row.entry.threshold or DEFAULT_CONSUMABLE_THRESHOLD end,
        onCommit = function(text, box)
            local v = tonumber(text)
            if v and v >= 1 and row.entry then row.entry.threshold = v end
            box:Sync()   -- puts the old number back if that one wasn't usable
            UpdateConsumablesDisplay()
        end,
    })
    row.thresholdBox:SetPoint("RIGHT", row.plus, "LEFT", -6, 0)
    row.minus = skin:CreateButton(row, { icon = "minus", height = 26, iconSize = 10, onClick = function() Step(-1) end })
    row.minus:SetPoint("RIGHT", row.thresholdBox, "LEFT", -6, 0)

    row.badge = skin:CreateBadge(row, 16)
    row.count = skin:Text(row, "body", "text")
    row.count:SetWordWrap(false)
    row.count:SetPoint("LEFT", row.badge, "RIGHT", 6, 0)
    row.name:SetPoint("LEFT", row.icon, "RIGHT", 8, 0)
    row.name:SetPoint("RIGHT", row.badge, "LEFT", -8, 0)
    return row
end

-- Render settings.trackedConsumables into a reusable row pool so repeated refreshes show/hide rows
-- instead of leaking new frames. Safe to call any time.
function UpdateConsumablesDisplay()
    local f = RCLConsumablesFrame
    if not f then return end
    f.Layout()

    local tracked = settings.trackedConsumables
    local width = f.list.scroll:GetWidth()
    f.emptyText:SetShown(#tracked == 0)
    f.holder:SetSize(width, math.max(1, #tracked * f.rowHeight))

    for i, entry in ipairs(tracked) do
        local row = f.rows[i]
        if not row then
            row = CreateManagerRow(f)
            f.rows[i] = row
        end
        -- Save a half-typed threshold to its own item before this row shows another one.
        if row.entry ~= entry and row.thresholdBox:HasFocus() then row.thresholdBox:ClearFocus() end
        row.entry = entry
        row:ClearAllPoints()
        row:SetPoint("TOPLEFT", f.holder, "TOPLEFT", 0, -(i - 1) * f.rowHeight)
        row:SetSize(width, f.rowHeight)
        row.line:SetHeight(Theme.Pixels(row, 1))
        row.thresholdBox:SetWidth(f.boxWidth)
        row.badge:ClearAllPoints()
        row.badge:SetPoint("LEFT", row, "RIGHT", -(12 + f.stepWidth + 12 + f.qtyWidth), 0)

        local count = ConsumableCount(entry.id)
        local status, word = ConsumableStatus(count, entry.threshold or DEFAULT_CONSUMABLE_THRESHOLD)
        local _, _, _, _, iconID = C_Item.GetItemInfoInstant(entry.id)
        row.icon:SetTexture(iconID or 134400)
        row.name:SetText(ConsumableName(entry.id))
        if not row.thresholdBox:HasFocus() then row.thresholdBox:Sync() end
        row.badge:SetStatus(status)
        row.count:SetText(count .. "  " .. skin:Wrap(status, word))
        row:Show()
    end

    -- Park any pooled rows left over from a previously longer list.
    for i = #tracked + 1, #f.rows do
        f.rows[i].entry = nil
        f.rows[i]:Hide()
    end
    f.list:SetContentHeight(#tracked * f.rowHeight)
end

-- Confirm + apply copying this character's tracked consumables from another character.
StaticPopupDialogs["RCL_COPY_CONSUMABLES"] = {
    text = "Copy consumables from %s?\nThis replaces this character's tracked list.",
    button1 = YES,
    button2 = NO,
    OnAccept = function(self, data)
        local store = ReadyCheckLoadoutsAccountDB and ReadyCheckLoadoutsAccountDB.consumablesByCharacter
        if not (store and data and data.sourceKey and store[data.sourceKey]) then return end
        store[myCharKey] = CopyTable(store[data.sourceKey])
        settings.trackedConsumables = store[myCharKey]   -- repoint the live list at the fresh copy
        if RCLConsumablesFrame and RCLConsumablesFrame:IsShown() then
            UpdateConsumablesDisplay()
        end
        if frame:IsShown() then
            UpdateConsumableRows()
            LayoutLoadoutWindow()
        end
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    showAlert = true,
}

-- When an item's info finishes loading, re-resolve any tracked rows / ready-check text still
-- showing the "item:id" placeholder (common right after copying a list of items this character
-- has not cached yet).
local itemInfoFrame = CreateFrame("Frame")
itemInfoFrame:RegisterEvent("GET_ITEM_INFO_RECEIVED")
itemInfoFrame:SetScript("OnEvent", function(_, _, itemID)
    if not itemID then return end
    local managerShown = RCLConsumablesFrame and RCLConsumablesFrame:IsShown()
    local displayShown = frame and frame:IsShown() and settings.showConsumables
    if not (managerShown or displayShown) then return end
    if not FindTrackedIndex(itemID) then return end
    if managerShown then UpdateConsumablesDisplay() end
    if displayShown then
        UpdateConsumableRows()
        LayoutLoadoutWindow()
    end
end)

-- ============================================================
-- Slash Commands
-- ============================================================
SLASH_RCLLOADOUTS1 = "/rcl"
SlashCmdList["RCLLOADOUTS"] = function(msg)
    local cmd, rest = (msg or ""):match("^(%S*)%s*(.-)$")
    cmd = cmd:lower()

    if cmd == "" then
        -- Preserve original behavior: bare/whitespace-only /rcl toggles the options frame.
        EnsureOptionsFrame()
        if optionsFrame:IsShown() then
            optionsFrame:Hide()
        else
            optionsFrame:Show()
        end

    elseif cmd == "track" then
        local idStr, threshStr = rest:match("^(%S*)%s*(.-)$")
        local id = tonumber(idStr)
        if not id then
            print("|cff00ccff[RCL]|r Usage: /rcl track <itemID> [threshold]")
            return
        end
        TrackConsumable(id, tonumber(threshStr))
        local th = settings.trackedConsumables[FindTrackedIndex(id)].threshold
        print(string.format("|cff00ccff[RCL]|r Tracking %s (id %d), warn below %d.",
            ConsumableName(id), id, th))

    elseif cmd == "untrack" then
        local id = tonumber(rest)
        if not id then
            print("|cff00ccff[RCL]|r Usage: /rcl untrack <itemID>")
            return
        end
        if UntrackConsumable(id) then
            print(string.format("|cff00ccff[RCL]|r Stopped tracking %s.", ConsumableName(id)))
        else
            print(string.format("|cff00ccff[RCL]|r %d was not tracked.", id))
        end

    elseif cmd == "tracklist" then
        PrintTrackedList()

    elseif cmd == "scan" then
        local includeOther = (rest:lower() == "other")
        local results = ScanBags(includeOther)
        if #results == 0 then
            print("|cff00ccff[RCL]|r Bag scan found nothing"
                .. (includeOther and "." or " (consumables only; try '/rcl scan other')."))
            return
        end
        print(string.format("|cff00ccff[RCL]|r Bag scan (%d item%s):",
            #results, #results == 1 and "" or "s"))
        for _, e in ipairs(results) do
            print(string.format("  %s | %s (id %d): %d",
                e.label, ConsumableName(e.id), e.id, e.count))
        end

    elseif cmd == "consumables" or cmd == "cons" then
        EnsureConsumablesFrame()
        UpdateConsumablesDisplay()
        RCLConsumablesFrame:Show()

    else
        print("|cff00ccff[RCL]|r Usage: /rcl track / untrack / tracklist / scan / consumables")
    end
end

SLASH_RCLDEBUG1 = "/rcldebug"
SlashCmdList["RCLDEBUG"] = function()
    local _, _, diffID, _, _, _, _, instID = GetInstanceInfo()
    local presetID  = settings.dungeonPresets[instID]
    local specIndex = C_SpecializationInfo.GetSpecialization()
    local specID    = specIndex and C_SpecializationInfo.GetSpecializationInfo(specIndex) or nil
    local currentID = specID and C_ClassTalents.GetLastSelectedSavedConfigID(specID) or nil

    print("|cff00ccff[RCL Debug]|r ------------------")
    print("Location ID:", instID, "| Difficulty:", diffID, "| isMythic:", IsMythicDifficulty(diffID))
    print("Auto-Switch Enabled:", settings.autoSwitch)
    print("Output Channel:", settings.outputChannel, "(resolves to:", GetActiveChannel() .. ")")
    print("Frame Scale:", settings.frameScale, "| Opacity:", settings.frameOpacity, "| Locked:", settings.lockFrame)
    print("Assigned Preset ID:", presetID or "None")
    print("Current Talent ID:", currentID)
    print("Can Change Talents API:", C_ClassTalents.CanChangeTalents())
    if presetID and currentID and presetID == currentID then
        print("Status: Correct talents already equipped.")
    elseif presetID and currentID and presetID ~= currentID then
        print("Status: Ready to switch on next /readycheck.")
    end

    local catalogCategories, catalogItems = 0, 0
    for _, category in ipairs(RCL.CONSUMABLE_CATALOG or {}) do
        catalogCategories = catalogCategories + 1
        catalogItems = catalogItems + #(category.items or {})
    end
    print(string.format("Catalog: %d categories, %d items.", catalogCategories, catalogItems))
    print(string.format("Tracked: %d consumables.", #settings.trackedConsumables))
    PrintTrackedList()
end
