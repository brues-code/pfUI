-- load pfUI environment
setfenv(1, pfUI:GetEnvironment())

pfUI.uf = CreateFrame("Frame", nil, UIParent)
pfUI.uf.frames = {}

-- Reusable buffer for C_UnitAuras.GetAuraSlots slot ids (filled by
-- ScanAuraSlots, api.lua). Each aura scan in RefreshUnit fills it once, then
-- reads every aura by slot id: one array walk per scan instead of one per index.
-- Scans run back to back and consume the buffer before the next refill.
local auraSlots = {}

-- ============================================================================
-- Frame state: health and power, dead, connected, combat, marks and auras, as a
-- frame shows them. Every read of these goes through here, so a preview frame
-- in the config window can carry a `sample` that answers in place of its
-- unit: health and power as fractions of the unit's own, the flags, and its
-- own buff and debuff lists.
-- ============================================================================
local SAMPLE_DEBUFF_SLOT = 100

local function FrameStats(frame)
  local hp, hpmax, power, powermax, powerType = pfUI.api.GetUnitStats(frame.label .. frame.id)
  local sample = frame.sample
  if sample then
    hp, power = floor(hpmax * sample.health), floor(powermax * sample.power)
  end
  return hp, hpmax, power, powermax, powerType
end

local function FrameIsDead(frame)
  local sample = frame.sample
  if sample then return sample.dead end
  return UnitIsDead(frame.label .. frame.id)
end

local function FrameIsConnected(frame)
  local sample = frame.sample
  if sample then return not sample.offline end
  return UnitIsConnected(frame.label .. frame.id)
end

local function FrameInCombat(frame)
  local sample = frame.sample
  if sample then return sample.combat end
  return UnitAffectingCombat(frame.label .. frame.id)
end

local function FrameHasAggro(frame)
  local sample = frame.sample
  if sample then return sample.combat end
  return pfUI.api.UnitHasAggro(frame.label .. frame.id) > 0
end

-- the marks on the unit: group leader, master looter, PvP flag, a pending
-- resurrection and its raid target icon
local function FrameIsLeader(frame)
  local sample = frame.sample
  if sample then return sample.leader end
  return UnitIsPartyLeader(frame.label .. frame.id) and IsInGroup()
end

local function FrameIsLooter(frame)
  local sample = frame.sample
  if sample then return sample.looter end
  local _, group, raid = GetLootMethod()
  local name = group and UnitName(group == 0 and "player" or "party"..group) or raid and UnitName("raid"..raid) or nil
  return name and name == UnitName(frame.label .. frame.id)
end

local function FrameIsPVP(frame)
  local sample = frame.sample
  if sample then return sample.pvp end
  return UnitIsPVP(frame.label .. frame.id)
end

local function FrameHasResurrection(frame)
  local sample = frame.sample
  if sample then return sample.ress end
  return libpredict:UnitHasResurrection(frame.label .. frame.id)
end

local function FrameRaidIcon(frame)
  local sample = frame.sample
  if sample then return sample.raidicon end
  local unitstr = frame.label .. frame.id
  return UnitName(unitstr) and GetRaidTargetIndex(unitstr)
end

-- ScanAuraSlots for the frame. A sample's slots are its list indices, the
-- debuffs' offset past the buffs'.
local function ScanFrameAuras(frame, filter, buf, max)
  local sample = frame.sample
  if not sample then return ScanAuraSlots(frame.label .. frame.id, filter, buf, max) end

  local harmful = strfind(filter, "HARMFUL")
  local list = harmful and sample.debuffs or sample.buffs
  local base = harmful and SAMPLE_DEBUFF_SLOT or 0
  local mine = strfind(filter, "PLAYER")
  -- the limits come from the config, as strings
  max = tonumber(max)
  local n = 0
  for i, aura in ipairs(list) do
    if (not mine or aura.mine) and (not max or n < max) then
      n = n + 1
      buf[n] = base + i
    end
  end
  local i = n + 1
  while buf[i] do
    buf[i] = nil
    i = i + 1
  end
  buf.n = n
  return n
end

-- C_UnitAuras.UnitAuraBySlot for the frame: name, icon, count, dispelType,
-- duration, expirationTime, and the rest of its values for a real unit, the
-- 16th being the auraInstanceID. A sample stops at the sixth.
local function FrameAura(frame, slot)
  local sample = frame.sample
  if not sample then return C_UnitAuras.UnitAuraBySlot(frame.label .. frame.id, slot) end
  if not slot then return end

  local aura
  if slot > SAMPLE_DEBUFF_SLOT then
    aura = sample.debuffs[slot - SAMPLE_DEBUFF_SLOT]
  else
    aura = sample.buffs[slot]
  end
  if not aura then return end
  return aura.name, aura.icon, aura.count, aura.dispelType, aura.duration, aura.expirationTime
end

-- An aura block's Filter Mode, as the nameplates have it: "whitelist" shows
-- only the listed names, "blacklist" every aura but them. UpdateConfig stores
-- the list as a set of lowercased names on the block, so names match
-- case-blind; no set means every aura shows.
local function SetAuraFilter(icons, mode, list)
  icons.whitelist = mode == "whitelist"
  if mode == "none" then
    icons.filter = nil
    return
  end

  icons.filter = {}
  for _, name in pairs({strsplit("#", list)}) do
    if name ~= "" then icons.filter[strlower(name)] = true end
  end
end

local function AuraPassesFilter(icons, name)
  local set = icons.filter
  if not set then return true end
  return (set[strlower(name)] or false) == icons.whitelist
end

-- Aura block corner -> { icon anchor point, x direction, y direction, below frame }
local auraCorners = {
  TOPLEFT     = { "BOTTOMLEFT",   1,  1 },
  BOTTOMLEFT  = { "TOPLEFT",      1, -1, true },
  TOPRIGHT    = { "BOTTOMRIGHT", -1,  1 },
  BOTTOMRIGHT = { "TOPRIGHT",    -1, -1, true },
}

-- Flows the shown icons of an aura block outward from the frame edge, starting
-- `offset` away from it (its own row gap when nil) and shifted on screen by
-- `offx`/`offy`: `perrow` icons per row, each row as tall as its largest icon.
-- The first `icons.own` icons are the player's (C_UnitAuras lists them first)
-- and use `icons.ownsize`. Returns the offset just past the block's last
-- shifted row, where a block sharing the same corner continues.
local function LayoutAuraBlock(unit, icons, offset)
  local corner = auraCorners[icons.pos]
  local anchor = unit.config.portraitheight ~= "-1" and unit.hp or unit
  if anchor == unit.hp and corner[4] then anchor = unit.power end

  offset = offset or icons.gapy

  local x, rowsize, col = 0, 0, 0
  local i = 1
  while icons[i] and icons[i]:IsShown() do
    if col == icons.perrow then
      offset = offset + rowsize + icons.gapy
      x, rowsize, col = 0, 0, 0
    end

    local size = i <= icons.own and icons.ownsize or icons.size
    icons[i]:SetSize(size, size)
    icons[i]:ClearAllPoints()
    icons[i]:SetPoint(corner[1], anchor, icons.pos, icons.offx + corner[2] * x, icons.offy + corner[3] * offset)

    x = x + size + icons.gapx
    if size > rowsize then rowsize = size end
    col = col + 1
    i = i + 1
  end

  if col > 0 then offset = offset + rowsize + icons.gapy + corner[3] * icons.offy end
  return offset
end

-- Buffs and debuffs sharing a corner stack in one column: buffs first on
-- friendly units, debuffs first on neutral and hostile ones.
local function LayoutAuras(unit, unitstr)
  local first, second = unit.buffs, unit.debuffs
  if not UnitIsFriend("player", unitstr) then first, second = second, first end

  if not first then first, second = second, nil end
  if not first then return end

  local offset = LayoutAuraBlock(unit, first)
  if second then
    LayoutAuraBlock(unit, second, second.pos == first.pos and offset or nil)
  end
end

-- Starts the timers RefreshUnit stored on the shown icons of an aura block.
local function StartAuraTimers(icons)
  if not icons then return end

  local i = 1
  while icons[i] and icons[i]:IsShown() do
    local dur = icons[i].auraDuration
    CooldownFrame_SetTimer(icons[i].cd, icons[i].auraStart, dur, dur > 0 and 1 or 0)
    i = i + 1
  end
end

-- Fills an aura block's icons with the unit's auras under `filter` ("HELPFUL"
-- or "HARMFUL", optionally "|PLAYER"), skipping those the block's Filter Mode
-- hides, up to `limit` icons, and hides the rest. One GetAuraSlots enumeration,
-- then a positional read per slot id: allocates nothing and never re-walks the
-- aura array per icon. A Filter Mode can skip auras, so the scan then reads
-- past the limit.
--
-- An icon keeps the aura's index in the `filter` list as its id, the tooltip's
-- and cancel click's fallback (C_UnitAuras lists the player's own auras first,
-- so the HARMFUL|PLAYER list is a prefix of the HARMFUL list: same index), and
-- its slot id for RetimeAuras. Own auras leading the list lead the shown icons
-- too; when they're drawn larger, `icons.own` counts the ones shown.
local function FillAuraBlock(unit, icons, filter, limit)
  local harmful = strfind(filter, "HARMFUL")
  limit = tonumber(limit)

  local owntotal = 0
  if icons.ownsize ~= icons.size then
    owntotal = ScanFrameAuras(unit, harmful and "HARMFUL|PLAYER" or "HELPFUL|PLAYER", auraSlots)
  end

  local n = ScanFrameAuras(unit, filter, auraSlots, not icons.filter and limit or nil)
  local shown, own = 0, 0
  for k=1, n do
    if shown == limit or not icons[shown + 1] then break end

    local name, icon, count, dispelType, duration, expirationTime, _, _, _, _, _, _, _, _, _, auraInstanceID = FrameAura(unit, auraSlots[k])
    if name and AuraPassesFilter(icons, name) then
      shown = shown + 1
      if k <= owntotal then own = own + 1 end

      local button = icons[shown]
      button.id = k
      button.slot = auraSlots[k]
      button.auraInstanceID = auraInstanceID
      button.texture:SetTexture(icon)
      button.stacks:SetText(count > 1 and count or "")
      button.auraStart, button.auraDuration = GetAuraTimer(duration, expirationTime)
      if harmful then
        button.backdrop:SetBackdropBorderColor(GetDispelColor(dispelType):GetRGBA())
      end
      button:Show()
    end
  end
  icons.own = own

  local i = shown + 1
  while icons[i] do
    icons[i]:Hide()
    i = i + 1
  end
end

-- Re-reads the stacks and timer of each shown icon of an aura block from the
-- slot RefreshUnit filled it from, then restarts the timers. For auras that
-- refreshed or restacked in place, which leaves every aura in its slot.
local function RetimeAuras(unit, icons)
  if not icons then return end

  local i = 1
  while icons[i] and icons[i]:IsShown() do
    local _, _, count, _, duration, expirationTime = FrameAura(unit, icons[i].slot)
    if count then
      icons[i].stacks:SetText(count > 1 and count or "")
      icons[i].auraStart, icons[i].auraDuration = GetAuraTimer(duration, expirationTime)
    end
    i = i + 1
  end

  StartAuraTimers(icons)
end

-- ============================================================================
-- GUID-based Roster Tracking for Smart Updates
-- Only updates frames where the unit actually changed, not ALL 40 frames
-- ============================================================================
pfUI.uf.guidTracker = {
  -- Maps frame to its last known GUID: frame -> guid
  frameToGuid = {},
}

-- Clear all GUID tracking (forces full update next time)
function pfUI.uf.ClearGuidTracking()
  pfUI.uf.guidTracker.frameToGuid = {}
end

-- slash command to toggle unitframe test mode
pfUI.api.RegisterSlashCommand("PFTEST", { "/pftest", "/pfuftest" }, function()
  pfUI.uf.showall = not pfUI.uf.showall
  if pfUI.uf.raid and pfUI.uf.raid.LayoutPets then pfUI.uf.raid:LayoutPets() end
  pfUI.uf:UpdateAllVisibility()
end, true)

-- Buff indicators are identified by a spell id, resolved once into the aura's
-- localized name plus its icon. A match needs both to agree.
--
-- Icon alone is ambiguous: Spell.dbc reuses icons across unrelated spells, so
-- an icon-only filter lights the indicator for the wrong buff (Blessing of
-- Sanctuary shares its icon with Lightning Shield and Shadowguard, Blessing of
-- Kings with Mage Armor and Commanding Shout, Totemic Power with the Blessed
-- Sunfruit food buff). Name alone is ambiguous too -- creature and item auras
-- reuse player spell names ("Renew", "Rejuvenation", "Fire Resistance").
--
-- Every rank of a spell carries the same name and icon, so one id per buff
-- covers the whole rank ladder. Ids missing from this client resolve to nil and
-- drop out of the list. 'predict' names the libpredict key of a HoT.
--
-- Both fields are stored raw, and RefreshUnit compares them raw. The aura's
-- name and icon and these come out of the same DBC records byte for byte --
-- Spell.dbc's localized name, SpellIcon.dbc's path -- so case folding either
-- side would only burn a string per aura per scan. Feed this ids, never
-- hand-written names or icon paths, or that equality quietly stops holding.
local indicator_cache = {}
local function AddIndicator(indicators, spellId, predict)
  local record = indicator_cache[spellId]
  if record == nil then
    local name = C_Spell.GetSpellName(spellId)
    local icon = name and C_Spell.GetSpellTexture(spellId)
    -- cache misses as false, so an absent spell is only looked up once
    record = icon and { name = name, icon = icon, predict = predict } or false
    indicator_cache[spellId] = record
  end

  if record then table.insert(indicators, record) end
end

local glow = {
  edgeFile = pfUI.media["img:glow"], edgeSize = 8,
  insets = {left = 0, right = 0, top = 0, bottom = 0},
}

local glow2 = {
  edgeFile = pfUI.media["img:glow2"], edgeSize = 8,
  insets = {left = 0, right = 0, top = 0, bottom = 0},
}

local function BuffOnEnter()
  local parent = this:GetParent()
  if not parent.label then return end

  local unit = parent.label .. parent.id
  GameTooltip:SetOwner(this, "ANCHOR_BOTTOMRIGHT")
  -- by index for an out-of-range member, whose auras have no instance ID, and
  -- for every aura until pfUI requires the ClassicAPI release whose
  -- UnitAuraBySlot returns it
  if this.auraInstanceID then
    GameTooltip:SetUnitAuraByAuraInstanceID(unit, this.auraInstanceID)
  else
    GameTooltip:SetUnitAura(unit, this.id, "HELPFUL")
  end

  if IsShiftKeyDown() then
    local aura = C_UnitAuras.GetAuraDataByIndex(unit, this.id, "HELPFUL")
    local playerlist = aura and GetUnbuffedRoster(aura.name) or ""
    if strlen(playerlist) > 0 then
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine(T["Unbuffed"] .. ":", .3, 1, .8)
      GameTooltip:AddLine(playerlist,1,1,1,1)
      GameTooltip:Show()
    end
  end
end

local function BuffOnLeave()
  GameTooltip:Hide()
end

local function BuffOnClick()
  if this:GetParent().label == "player" then
    local aura = C_UnitAuras.GetAuraDataByIndex("player", this.id, "HELPFUL")
    if aura and aura.spellId then C_Spell.CancelSpellByID(aura.spellId) end
  end
end

local function DebuffOnEnter()
  if not this:GetParent().label then return end

  local unitstr = this:GetParent().label .. this:GetParent().id
  GameTooltip:SetOwner(this, "ANCHOR_BOTTOMRIGHT")

  -- by index as for the buffs. C_UnitAuras lists the player's own auras
  -- first, so the selfdebuff (HARMFUL|PLAYER) list is a prefix of the HARMFUL
  -- list: same index.
  if this.auraInstanceID then
    GameTooltip:SetUnitAuraByAuraInstanceID(unitstr, this.auraInstanceID)
  else
    GameTooltip:SetUnitAura(unitstr, this.id, "HARMFUL")
  end
end

local function DebuffOnLeave()
  GameTooltip:Hide()
end

local function DebuffOnClick()
  if this:GetParent().label == "player" then
    local aura = C_UnitAuras.GetAuraDataByIndex("player", this.id, "HARMFUL")
    if aura and aura.spellId then C_Spell.CancelSpellByID(aura.spellId) end
  end
end

-- Every enabled unit frame. Group, target and pet events re-check a frame's
-- visibility in OnEvent, UNIT_TARGET does for a chained unit (another unit's
-- target), and UNIT_VISIBILITY_CHANGED does when its unit, or a link of its
-- chain, comes into sight or leaves it (RegisterSightEvents).
local visibilityframes = {}

-- Re-check every unit frame, for the changes no event reports: unlock mode
-- and /pftest, which also lift the range and offline fade.
function pfUI.uf:UpdateAllVisibility()
  for frame in pairs(visibilityframes) do
    frame:UpdateVisibility()
    if frame.label then pfUI.uf:RefreshUnitState(frame) end
  end
end

-- the events that can bring a frame's unit into or out of existence
local VISIBILITY_EVENTS = {
  PLAYER_ENTERING_WORLD = true,
  PARTY_MEMBERS_CHANGED = true,
  RAID_ROSTER_UPDATE = true,
  PLAYER_TARGET_CHANGED = true,
  UNIT_PET = true,
  UNIT_TARGET = true, -- a link of a chained frame's unit retargeted
  UNIT_VISIBILITY_CHANGED = true, -- the unit or a link came into sight or left
}


function pfUI.api.IsUnitCharmed(unitstr)
    return UnitIsCharmed(unitstr)
end
    

-- The units of a chain that unit events name by token: the focus, and the
-- targets of your target, your focus and your pet, whose unit events
-- ClassicAPI fires as "targettarget", "focustarget" and "pettarget" from the
-- unit's own fields. A frame for any other chained unit follows its GUID.
local CHAIN_TOKENS = { focus = true, targettarget = true, focustarget = true, pettarget = true }

-- The events a frame hears hidden or not: the visibility events that concern
-- the unit it was created for (raid.lua remaps a raid frame's label, so this is
-- decided once, at creation), and the logout guard. UNIT_TARGET belongs to
-- RegisterChainEvents, and focus.lua drives the focus frames itself.
local function GetIdleEvents(label, fname)
  local events = { PLAYER_ENTERING_WORLD = true, PLAYER_LOGOUT = true }
  if label:find("^party") or label:find("^raid")
  or fname == "Group0" or fname == "PartyPet0" or fname == "Party0Target" then
    events.PARTY_MEMBERS_CHANGED = true
    events.RAID_ROSTER_UPDATE = true
  end
  if label:find("^target") then events.PLAYER_TARGET_CHANGED = true end
  if label:find("pet") then events.UNIT_PET = true end
  return events
end

-- The events that only redraw what a frame shows. A hidden frame drops them,
-- and OnShow's full refresh catches up on whatever it missed.
local SHOWN_EVENTS = {
  "PLAYER_AURAS_CHANGED", -- label=player && frame=buff
  "PLAYER_EQUIPMENT_CHANGED", -- label=player && frame=buff (ClassicAPI: weapon-enchant buffs)
  "PARTY_MEMBERS_CHANGED", -- frame=leaderIcon
  "PARTY_LEADER_CHANGED", -- frame=leaderIcon
  "RAID_ROSTER_UPDATE", -- frame=raidIcon
  "PLAYER_UPDATE_RESTING", -- frame=restIcon
  "PARTY_LOOT_METHOD_CHANGED", -- frame=lootIcon
  "RAID_TARGET_UPDATE", -- frame=raidIcon
}

local function RegisterShownEvents(frame)
  for i = 1, table.getn(SHOWN_EVENTS) do
    frame:RegisterEvent(SHOWN_EVENTS[i])
  end
end

-- ============================================================================
-- GetUnitStats - health + power for a unit token.
-- Returns: hp, maxHp, power, maxPower, powerType
-- ============================================================================
function pfUI.api.GetUnitStats(unitstr)
  local powerType = UnitPowerType(unitstr) or 0
  return UnitHealth(unitstr) or 0,
         UnitHealthMax(unitstr) or 1,
         UnitPower(unitstr, powerType) or 0,
         UnitPowerMax(unitstr, powerType) or 1,
         powerType
end

-- Who each hostile unit attacks, by the attacker's GUID. UNIT_TARGET fires for
-- every unit in view (ClassicAPI gives each one unit events), so this
-- sees every attacker, not only the ones some token reaches. The server
-- clears a unit's target when it dies or stops attacking. A unit that comes
-- into view mid-fight fires nothing until it retargets, so it is noted when a
-- token first reaches it. One that leaves view is let go at once: the
-- attackers' GUIDs are registered for UNIT_VISIBILITY_CHANGED.
local attacking = {}

-- Point the attackers' UNIT_VISIBILITY_CHANGED at the GUIDs `attacking` holds
-- now, at most once a frame however many attackers come and go.
local sight = CreateFrame("Frame")
local sightguids = {}
local sightqueued
local function RegisterSight()
  sightqueued = nil
  local n = 0
  for attacker in pairs(attacking) do
    n = n + 1
    sightguids[n] = attacker
  end
  for i = table.getn(sightguids), n + 1, -1 do sightguids[i] = nil end
  if n > 0 then
    sight:RegisterGUIDEvent("UNIT_VISIBILITY_CHANGED", unpack(sightguids))
  else
    sight:UnregisterGUIDEvent("UNIT_VISIBILITY_CHANGED")
  end
end
local function QueueSight()
  if sightqueued then return end
  sightqueued = true
  RunNextFrame(RegisterSight)
end

-- note what `unit` attacks now, and tell the old and the new victim. The
-- target is reached through the GUID: not every token takes a "target"
-- suffix (UNIT_TARGET fires for "npc", and "npctarget" is no unit).
local function NoteAttacker(unit)
  local attacker = UnitGUID(unit)
  if not attacker then return end
  local old = attacking[attacker]
  -- a unit that cannot attack the player attacks no friendly unit either
  -- (a mind-controlled or dueling one can attack the player); most
  -- UNIT_TARGET in a raid are the raid's own
  if not old and not UnitCanAttack(attacker, "player") then return end
  local victim = attacker .. "target"
  victim = UnitCanAttack(attacker, victim) and UnitIsFriend(victim, "player") and UnitGUID(victim) or nil
  if victim == old then return end
  attacking[attacker] = victim
  if not old or not victim then QueueSight() end
  pfUI.events:TriggerEvent("aggro:changed", old, victim)
end

-- an attacker that left view attacks no one in it; one that comes back is
-- noted again when a token reaches it
sight:SetScript("OnEvent", function()
  local old = not arg2 and attacking[arg1]
  if not old then return end
  attacking[arg1] = nil
  QueueSight()
  pfUI.events:TriggerEvent("aggro:changed", old, nil)
end)

-- the number of hostile units attacking the friendly `unit`
function pfUI.api.UnitHasAggro(unit)
  local guid = UnitGUID(unit)
  if not guid or not UnitIsFriend(unit, "player") then return 0 end

  local count = 0
  for attacker, victim in pairs(attacking) do
    if victim == guid and UnitGUID(attacker .. "target") == guid then
      count = count + 1
    end
  end
  return count
end

pfUI.events:RegisterFrameEventAndCallback("UNIT_TARGET", function(_, unit)
  NoteAttacker(unit)
  -- the new target may have come into view mid-fight
  local guid = UnitGUID(unit)
  if guid then NoteAttacker(guid .. "target") end
end)
pfUI.events:RegisterFrameEventAndCallback("PLAYER_TARGET_CHANGED", function() NoteAttacker("target") end)
pfUI.events:RegisterFrameEventAndCallback("PLAYER_FOCUS_CHANGED", function() NoteAttacker("focus") end)
pfUI.events:RegisterFrameEventAndCallback("UPDATE_MOUSEOVER_UNIT", function() NoteAttacker("mouseover") end)
pfUI.events:RegisterFrameEventAndCallback("NAME_PLATE_UNIT_ADDED", function(_, unit) NoteAttacker(unit) end)

-- a loading screen leaves every attacker behind
pfUI.events:RegisterFrameEventAndCallback("PLAYER_ENTERING_WORLD", function()
  attacking = {}
  QueueSight()
end)

-- a frame showing the old or the new victim redraws its aggro
pfUI.events:RegisterCallback("aggro:changed", function(_, old, new)
  for frame in pairs(visibilityframes) do
    if frame.aggro then
      local guid = UnitGUID(frame.label .. frame.id)
      if guid and (guid == old or guid == new) then
        pfUI.uf:QueueUpdate(frame, "combat")
      end
    end
  end
end, "unitframes")

function pfUI.uf:GetRaidFrameId()
    local self = self or this
    -- cache result of strsub to avoid repeating calls
    if not self.cache_raid then
        if strsub(self:GetName(),0,6) == "pfRaid" then
            self.cache_raid = tonumber(strsub(self:GetName(),7,8))
        else
            self.cache_raid = 0
        end
    end
    
    return self.cache_raid
end

function pfUI.uf:CanAssist(unit, unitstr)
    -- Raid frame can always assist raid frames
    if unit:GetRaidFrameId() > 0 then
        return true
    end

    return UnitCanAssist("player", unitstr)
end
    
-- An aura icon takes a click only for the right-click that cancels one of the
-- player's own auras. Every other click goes through to what is under it: the
-- unit frame (target, menu, click-casting) or the world (camera drag). The
-- icons keep their tooltips either way.
local function PassAuraClicks(auras, player)
  if not auras then return end
  for i = 1, 32 do
    local icon = auras[i]
    if not icon then return end
    if player then
      icon:SetPassThroughButtons("LeftButton", "MiddleButton", "Button4", "Button5")
    else
      icon:SetPassThroughButtons("LeftButton", "RightButton", "MiddleButton", "Button4", "Button5")
    end
  end
end

local function UpdateAuraClicks(f)
  local player = f.label == "player"
  PassAuraClicks(f.buffs, player)
  PassAuraClicks(f.debuffs, player)
end

function pfUI.uf:UpdateVisibility()
  local self = self or this

  -- cache result of strsub to avoid repeating calls
  if not self.cache_raid then
    -- a preview frame has no name
    local name = self:GetName() or ""
    if strsub(name,0,9) == "pfRaidPet" then
      -- pet grid slot (pfRaidPet1..40); used to mirror party pets below
      self.cache_raid = 0
      self.cache_raidpet = tonumber(strsub(name,10)) or 0
    elseif strsub(name,0,6) == "pfRaid" then
      self.cache_raid = tonumber(strsub(name,7,8)) or 0
    else
      self.cache_raid = 0
    end
  end

  -- show groupframes as raid
  if self.cache_raid > 0 then
    local id = self.cache_raid

    -- always show self in raidframes
    if not IsInGroup() and C.unitframes.selfinraid == "1" and id == 1 then
      self.id = ""
      self.label = "player"

    -- use raidframes for groups
    elseif not IsInRaid() and IsInGroup() and C.unitframes.raidforgroup == "1" then
      if id == 1 then
        self.id = ""
        self.label = "player"
      elseif id <= 5 then
        self.id = id - 1
        self.label = "party"
      end

    -- reset to regular raid unitstrings
    elseif self.label == "party" or self.label == "player" then
      self.id = id
      self.label = "raid"
    end
  end

  -- show raidpet frames as party pets when a party is shown as a raid grid
  if self.cache_raidpet then
    if not IsInRaid() and IsInGroup() and C.unitframes.raidforgroup == "1" then
      local id = self.cache_raidpet
      if id == 1 then
        -- grid slot 1 mirrors the player, so its pet is the player's pet
        self.id = ""
        self.label = "pet"
      elseif id <= 5 then
        self.id = id - 1
        self.label = "partypet"
      end

    -- reset to regular raidpet unitstrings after leaving party mode
    elseif self.label == "pet" or self.label == "partypet" then
      self.id = self.cache_raidpet
      self.label = "raidpet"
    end
  end

  -- display every unit as player while pfUI.uf.showall is set
  if pfUI.uf.showall then
    self._label = self._label or self.label
    self._id = self._id or self.id
    self.label, self.id = "player", ""
  elseif not pfUI.uf.showall and self._label and self._id then
    self.label, self.id = self._label, self._id
    self._label, self._id = nil, nil
  end

  -- this runs on every refresh, so only touch the attribute when the unit
  -- actually changed
  local unitstr = self.label .. self.id
  if unitstr ~= self.unitstr then
    self.unitstr = unitstr
    self:SetAttribute("unit", unitstr)
    UpdateAuraClicks(self)
  end
  -- anything but "show"/"hide" means "show if the unit exists"
  local visibility = "exists"

  -- Group frames are redundant when the group is already shown as a raid grid:
  -- either an actual raid, or a party promoted to the raid grid via
  -- raidforgroup. hide_in_raid gates whether we hide them in that case.
  local hide_group = C["unitframes"]["group"]["hide_in_raid"] == "1"
    and (IsInRaid() or (C.unitframes.raidforgroup == "1" and IsInGroup()))

  if self.preview then
    -- a preview shows until its config window parks it (previewHidden)
    visibility = self.previewHidden and "hide" or "show"
    self.visible = not self.previewHidden or nil
  elseif pfUI.unlock and pfUI.unlock:IsShown() then
    -- display during unlock mode
    visibility = "show"
    self.visible = true
  elseif self.config.visible == "0" then
    -- frame shall not be visible
    visibility = "hide"
    self.visible = nil
  elseif hide_group and self.cache_raid == 0 and not self.cache_raidpet and self.label and strsub(self.label,0,5) == "party" then
    -- hide group while shown as a raid grid and option is set (raid player
    -- frames carry label "party" and raid pet frames carry label "partypet"
    -- under raidforgroup, so exclude them by cache_raid / cache_raidpet)
    visibility = "hide"
    self.visible = nil
  elseif ( self.fname == "Group0" or self.fname == "PartyPet0" or self.fname == "Party0Target" )
  and (not IsInGroup() or hide_group) then
     -- hide self in group if solo or shown as a raid grid
     visibility = "hide"
     self.visible = nil
  end

  -- This is the single place a frame's unit is ever assigned, so it is also the
  -- place its subscriptions follow it to: the engine then delivers only this
  -- unit's events, and OnEvent compares against the cached string instead of
  -- rebuilding label..id -- and calling UnitGUID -- for every unit event fired
  -- by anything, anywhere. A frame that is not in use drops them entirely; the
  -- VISIBILITY_EVENTS that bring it back are registered plainly.
  --
  -- A chained unit -- another unit's target, "targettarget" or "party1target"
  -- -- is named by unit events only when it is one of CHAIN_TOKENS; that frame
  -- follows its token. Any other chained unit has no token, so its frame
  -- follows the unit's GUID (ClassicAPI's RegisterGUIDEvent). Either follows
  -- the unit only while the client has it: a link's target can be out of sight,
  -- and its coming back is then a new unit too. The unit changes with no event
  -- of its own whenever a link of the chain retargets; UNIT_TARGET on every
  -- link reports that (RegisterChainEvents), and the GUID compare turns it
  -- into the full refresh a new unit needs.
  --
  -- An empty raid or raid pet slot (id 0) follows nothing: "raid0" is no unit
  -- token, and RegisterUnitEvent with no token it knows registers plainly, so
  -- the slot would hear every unit's events.
  local inuse = visibility ~= "hide" and self.id ~= 0
  self.chain = inuse and unitstr:match("^(.+)target$") or nil
  if self.chain then
    local guid = UnitName(unitstr) and UnitGUID(unitstr)
    if guid ~= self.unitguid then pfUI.uf:QueueUpdate(self, "full") end
    self.unitguid = guid
    local token = guid and CHAIN_TOKENS[unitstr] and unitstr or nil
    self:RegisterUnitEvents(token or guid, not token)
  else
    -- A pet frame's token gets the pet's unit events, but a new pet behind it
    -- (summoned, or remapped by raid.lua) comes with none of its own; UNIT_PET
    -- or raid.lua runs this, and the GUID compare turns it into the full
    -- refresh.
    if self.tick then
      local guid = UnitGUID(unitstr)
      if guid ~= self.unitguid then pfUI.uf:QueueUpdate(self, "full") end
      self.unitguid = guid
    end
    self:RegisterUnitEvents(inuse and unitstr or nil)
  end
  self:RegisterChainEvents(self.chain)
  self:RegisterSightEvents(inuse and unitstr or nil)

  -- vanilla visibility
  if visibility == "hide" then
    self:Hide()
  elseif visibility == "show" then
    self:Show()
  else
    if UnitName(unitstr) then
      -- hide existing but too far away pet and pets of old group members
      if self.label == "partypet" then
        if not UnitIsVisible(unitstr) or not UnitExists("party" .. self.id) then
          self:Hide()
          return
        end
      elseif self.label == "raidpet" then
        if not UnitIsVisible(unitstr) or not UnitExists("raid" .. self.id) then
          self:Hide()
          return
        end
      elseif self.label == "pettarget" then
        if not UnitIsVisible(unitstr) or not UnitExists("pet") then
          self:Hide()
          return
        end
      end
      self:Show()
    else
      self:Hide()
    end
  end
end

-- A thin bar along the bottom of a party or raid frame's health bar shows the
-- member's cast or channel. Its timer fills it natively, so Lua runs only on
-- the cast events, which follow the frame's unit (SetUnit, called from
-- RegisterUnitEvents). The player's own casts fire as "player" alone, so that
-- token rides along for the frame that shows the player.
--
-- The label reads "Spell » Target". UnitSpellTargetName knows a member's
-- target from the start of a cast it saw, but the player's own only after the
-- server confirms it, so the player's frame takes it from SENT meanwhile.
local CAST_EVENTS = {
  "UNIT_SPELLCAST_SENT",
  "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_STOP", "UNIT_SPELLCAST_DELAYED",
  "UNIT_SPELLCAST_FAILED", "UNIT_SPELLCAST_INTERRUPTED",
  "UNIT_SPELLCAST_CHANNEL_START", "UNIT_SPELLCAST_CHANNEL_STOP", "UNIT_SPELLCAST_CHANNEL_UPDATE",
}

local GroupCastbarMixin = {}

function GroupCastbarMixin:Clear()
  self.expires, self.isChannel = nil, nil
  self:Hide()
end

function GroupCastbarMixin:UpdateText(castGUID)
  local unit = self.unit
  local name, _, _, _, _, _, _, _, spellID = C_Spell.UnitCastingInfo(unit)
  if not name then
    name, _, _, _, _, _, _, spellID = C_Spell.UnitChannelInfo(unit)
  end
  local target = UnitSpellTargetName(unit)
  if not target and castGUID and castGUID == self.sentGUID then
    target = self.sentTarget
  end

  -- the icon sized to the text (0 = line height)
  local icon = spellID and C_Spell.GetSpellTexture(spellID)
  local label = name or ""
  if icon then label = CreateSimpleTextureMarkup(icon, 0) .. " " .. label end
  if target and target ~= "" and target ~= UnitName(unit) then
    label = label .. " » " .. target
  end
  self.text:SetText(label)
end

-- castGUID comes with the cast events and names the player's SENT target
function GroupCastbarMixin:Refresh(castGUID)
  local unit = self.unit
  local duration = unit and UnitCastingDuration(unit)
  local isChannel
  if unit and not duration then
    duration = UnitChannelDuration(unit)
    isChannel = duration and true
  end
  if not duration then return self:Clear() end

  if self.showtext then self:UpdateText(castGUID) end
  self.isChannel = isChannel
  local castbar = C.appearance.castbar
  self:SetStatusBarColor(GetStringColor(isChannel and castbar.channelcolor or castbar.castbarcolor))
  self:SetTimerDuration(duration, Enum.StatusBarInterpolation.Immediate,
    isChannel and Enum.StatusBarTimerDirection.RemainingTime or Enum.StatusBarTimerDirection.ElapsedTime)

  -- a member out of range can miss its STOP, so the bar also clears at its end
  ArmExpiry(self, duration:GetRemainingDuration())
  self:Show()
end

function GroupCastbarMixin:SetUnit(unit)
  self.unit = unit
  for i = 1, table.getn(CAST_EVENTS) do
    if unit then
      self:RegisterUnitEvent(CAST_EVENTS[i], unit, "player")
    else
      self:UnregisterEvent(CAST_EVENTS[i])
    end
  end
  self:Refresh()
end

function GroupCastbarMixin:OnEvent(event, unit, castGUID, sentCastGUID)
  if unit ~= self.unit and not (unit == "player" and UnitIsUnit(self.unit, "player")) then return end

  if event == "UNIT_SPELLCAST_SENT" then
    -- SENT puts the target before the castGUID: unit, target, castGUID
    self.sentTarget, self.sentGUID = castGUID, sentCastGUID
  elseif event == "UNIT_SPELLCAST_STOP" then
    -- a channel's STOP can trail the cast that followed it, and the other way round
    if not self.isChannel then self:Clear() end
  elseif event == "UNIT_SPELLCAST_CHANNEL_STOP" then
    if self.isChannel then self:Clear() end
  elseif event == "UNIT_SPELLCAST_FAILED" or event == "UNIT_SPELLCAST_INTERRUPTED" then
    self:Clear()
  else
    self:Refresh(castGUID)
  end
end

local function CreateGroupCastbar(f)
  local bar = Mixin(CreateFrame("StatusBar", nil, f.hp), GroupCastbarMixin)
  bar.bg = bar:CreateTexture(nil, "BACKGROUND")
  bar.bg:SetAllPoints()
  bar.bg:SetColorTexture(0, 0, 0, .6)
  bar.text = bar:CreateFontString(nil, "OVERLAY")
  bar.text:SetNonSpaceWrap(false)
  bar.text:SetJustifyH("CENTER")
  bar.onExpire = function() bar:Clear() end
  bar:SetScript("OnEvent", bar.OnEvent)
  bar:Hide()
  return bar
end

function pfUI.uf:UpdateFrameSize()
  local rawborder, default_border = GetBorderSize("unitframes")
  local spacing = self.config.pspace * GetPerfectPixel()
  local width = self.config.width
  local height = self.config.height
  local pheight = self.config.pheight
  local ptwidth = self.config.portraitwidth
  local ptheight = self.config.portraitheight

  local real_height = height + spacing + pheight + 2*default_border
  if spacing ~= abs(spacing) and abs(spacing) > tonumber(pheight) then
    real_height = height
    spacing = 0
  end

  local portrait = 0

  if self.config.portrait == "left" or self.config.portrait == "right" then
    if ptwidth == "-1" and ptheight == "-1" then
      -- align portrait size to frame
      self.portrait:SetSize(real_height, real_height)
      portrait = real_height + spacing + 2*default_border
    else
      -- use custom portrait size
      self.portrait:SetSize(ptwidth, ptheight)
      portrait = ptwidth + spacing + 2*default_border
    end
  end

  self:SetSize(width + portrait, real_height)
end

function pfUI.uf:UpdateConfig()
  local f = self
  local C = pfUI_config
  local rawborder, default_border = GetBorderSize("unitframes")
  local spacing = f.config.pspace * GetPerfectPixel()
  -- aura icon backdrops sit outside the icon, so gaps clear both borders
  local aura_border = (C.appearance.border.force_blizz == "1" and 1 or 2) * default_border

  local relative_point = "BOTTOM"
  if f.config.panchor == "TOPLEFT" then
     relative_point = "BOTTOMLEFT"
  elseif f.config.panchor == "TOPRIGHT" then
     relative_point = "BOTTOMRIGHT"
  end

  f.dispellable = nil
  f.indicators = nil
  f.indicator_custom = nil
  f.isInRange = nil

  f.alpha_visible = tonumber(f.config.alpha_visible)
  f.alpha_outrange = tonumber(f.config.alpha_outrange)
  f.alpha_offline = tonumber(f.config.alpha_offline)

  -- Everything layered on the frame counts its level from the frame's own: a
  -- preview sits in the config window and a raid frame in its cluster, and
  -- SetParent lifts the bars to the parent's level along with the frame.
  local base = f:GetFrameLevel()
  f:SetFrameStrata(f.strata)

  f.glow:SetFrameStrata(f.backstrata)
  f.glow:SetFrameLevel(base)
  f.glow:SetBackdrop(glow2)
  f.glow:SetPoint("TOPLEFT", f, "TOPLEFT", -6 - default_border,6 + default_border)
  f.glow:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", 6 + default_border,-6 - default_border)
  f.glow:Hide()

  local hr, hg, hb, ha = GetStringColor(f.config.hovercolor)
  hr, hg, hb, ha = tonumber(hr), tonumber(hg), tonumber(hb), tonumber(ha)
  f.hover:ClearAllPoints()
  if f.config.hoverhighlight == "glow" then
    f.hover:SetFrameLevel(base)
    f.hover:SetBackdrop(glow2)
    f.hover:SetPoint("TOPLEFT", f, "TOPLEFT", -6 - default_border, 6 + default_border)
    f.hover:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", 6 + default_border, -6 - default_border)
  else
    -- over the bars' backdrops, under the texts
    local edge = 2 * GetPerfectPixel()
    f.hover:SetFrameLevel(base + 15)
    f.hover:SetBackdrop({ edgeFile = "Interface\\BUTTONS\\WHITE8X8", edgeSize = edge })
    f.hover:SetPoint("TOPLEFT", f, "TOPLEFT", -default_border - edge, default_border + edge)
    f.hover:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", default_border + edge, -default_border - edge)
  end
  f.hover:SetBackdropBorderColor(hr, hg, hb, ha)
  f.hover.hp:SetColorTexture(hr, hg, hb, ha)
  f.hover.power:SetColorTexture(hr, hg, hb, ha)
  pfUI.uf.SetHover(f, false)

  f.combat:SetSize(tonumber(f.config.squaresize), tonumber(f.config.squaresize))
  f.combat:ClearAllPoints()
  f.combat:SetPoint(f.config.squarepos, 0, 0)
  f.combat:Hide()

  f.hp:ClearAllPoints()
  f.hp:SetPoint("TOP", 0, 0)

  f.hp:SetSize(f.config.width, f.config.height)
  -- a height under 0 means no bar; a later one shows it again
  f.hp:SetShown(tonumber(f.config.height) >= 0)
  pfUI.api.CreateBackdrop(f.hp, default_border)

  -- one level above the backdrop for the bar's background, one more for its fill
  f.hp.bar:SetFrameLevel(f.hp.backdrop:GetFrameLevel() + 2)
  f.hp.bar:SetStatusBarTexture(pfUI.media[f.config.bartexture])
  f.hp.bar:SetAllPoints(f.hp)
  if f.config.verticalbar == "1" then
    f.hp.bar:SetOrientation("VERTICAL")
  else
    f.hp.bar:SetOrientation("HORIZONTAL")
  end

  local custombg = f.config.defcolor == "0" and f.config.custombg or C.unitframes.custombg
  local custombgcolor = f.config.defcolor == "0" and f.config.custombgcolor or C.unitframes.custombgcolor

  if custombg == "1" then
    local cr, cg, cb, ca = GetStringColor(custombgcolor)
    cr, cg, cb, ca = tonumber(cr), tonumber(cg), tonumber(cb), tonumber(ca)
    f.hp.bar:SetStatusBarBackgroundColor(cr,cg,cb,ca)
  end

  f.power:ClearAllPoints()
  f.power:SetPoint(f.config.panchor, f.hp, relative_point, f.config.poffx, -2 * default_border - spacing + f.config.poffy * GetPerfectPixel())
  f.power:SetSize((f.config.pwidth ~= "-1" and f.config.pwidth or f.config.width), f.config.pheight)
  f.power:SetShown(tonumber(f.config.pheight) >= 0)

  pfUI.api.CreateBackdrop(f.power, default_border)
  f.power.bar:SetFrameLevel(f.power.backdrop:GetFrameLevel() + 2)
  f.power.bar:SetStatusBarTexture(pfUI.media[f.config.pbartexture])
  f.power.bar:SetAllPoints(f.power)

  local custompbg = f.config.defcolor == "0" and f.config.custompbg or C.unitframes.custompbg
  local custompbgcolor = f.config.defcolor == "0" and f.config.custompbgcolor or C.unitframes.custompbgcolor

  if custompbg == "1" then
    local cr, cg, cb, ca = GetStringColor(custompbgcolor)
    cr, cg, cb, ca = tonumber(cr), tonumber(cg), tonumber(cb), tonumber(ca)
    f.power.bar:SetStatusBarBackgroundColor(cr,cg,cb,ca)
  end

  local fontname, fontsize, fontstyle
  if f.config.customfont == "1" then
    fontname = pfUI.media[f.config.customfont_name]
    fontsize = tonumber(f.config.customfont_size)
    fontstyle = f.config.customfont_style
  else
    fontname = pfUI.font_unit
    fontsize = tonumber(C.global.font_unit_size)
    fontstyle = C.global.font_unit_style
  end

  -- Druid secondary mana bar: texture/color/size/position below the power bar,
  -- using its own C.unitframes.druidmana* config. Values are read in
  -- UpdateDruidMana; here we only lay it out.
  if f.druidmana then
    local DC = C.unitframes
    local dmTexture = DC.druidmanatexture or "Interface\\AddOns\\pfUI\\img\\bar"
    f.druidmana:SetStatusBarTexture(pfUI.media[dmTexture] or dmTexture)
    f.druidmana:SetFrameLevel(f:GetFrameLevel() + 5)

    local manacolor = f.config.defcolor == "0" and f.config.manacolor or C.unitframes.manacolor
    f.druidmana:SetStatusBarColor(GetStringColor(manacolor))

    local dmHeight = tonumber(DC.druidmanaheight) or 10
    local dmWidth  = DC.druidmanawidth or "-1"
    local dmOffX   = tonumber(DC.druidmanaoffx) or 0
    local dmOffY   = tonumber(DC.druidmanaoffy) or 0
    local dmSpace  = tonumber(DC.druidmanaspace) or -3
    local dmSpacing = -2 * default_border - dmSpace

    f.druidmana:SetHeight(dmHeight)
    f.druidmana:ClearAllPoints()
    local w = dmWidth ~= "-1" and tonumber(dmWidth) or nil
    if w then
      f.druidmana:SetWidth(w)
      f.druidmana:SetPoint("TOP", f.power, "BOTTOM", dmOffX, dmSpacing + dmOffY)
    else
      f.druidmana:SetPoint("TOPLEFT", f.power, "BOTTOMLEFT", dmOffX, dmSpacing + dmOffY)
      f.druidmana:SetPoint("TOPRIGHT", f.power, "BOTTOMRIGHT", dmOffX, dmSpacing + dmOffY)
    end

    if not f.druidmana._hasbd then
      CreateBackdrop(f.druidmana, default_border)
      CreateBackdropShadow(f.druidmana)
      f.druidmana._hasbd = true
    end

    local tr, tg, tb = ManaBarColor[Enum.PowerType.Mana].r, ManaBarColor[Enum.PowerType.Mana].g, ManaBarColor[Enum.PowerType.Mana].b
    if C.unitframes.pastel == "1" then
      tr, tg, tb = (tr + .75) * .5, (tg + .75) * .5, (tb + .75) * .5
    end
    f.druidmana.text:SetFont(fontname, fontsize, fontstyle)
    f.druidmana.text:SetTextColor(tr, tg, tb, 1)
  end

  f.portrait.tex:SetAllPoints(f.portrait)
  f.portrait.model:SetAllPoints(f.portrait)

  if f.config.portrait == "bar" then
    f.portrait:SetParent(f.hp.bar)
    f.portrait:SetAllPoints(f.hp.bar)

    f.portrait:SetAlpha(C.unitframes.portraitalpha)
    if f.portrait.backdrop then f.portrait.backdrop:Hide() end

    -- place portrait below fonts
    f.portrait.model:SetFrameLevel(base + 3)

    f.portrait:Show()
  elseif f.config.portrait == "left" then
    f.portrait:SetParent(f)
    f.portrait:ClearAllPoints()
    f.portrait:SetPoint("LEFT", f, "LEFT", 0, 0)

    f.hp:ClearAllPoints()
    f.hp:SetPoint("TOPRIGHT", f, "TOPRIGHT", 0, 0)

    f.portrait:SetAlpha(f:GetAlpha())

    -- make sure incHeal is above
    f.portrait:SetFrameStrata(f.backstrata)
    f.portrait.model:SetFrameStrata(f.backstrata)
    f.portrait.model:SetFrameLevel(base + 1)

    pfUI.api.CreateBackdrop(f.portrait, default_border)
    f.portrait.backdrop:Show()
    f.portrait:Show()
  elseif f.config.portrait == "right" then
    f.portrait:SetParent(f)
    f.portrait:ClearAllPoints()
    f.portrait:SetPoint("RIGHT", f, "RIGHT", 0, 0)

    f.hp:ClearAllPoints()
    f.hp:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)

    f.portrait:SetAlpha(f:GetAlpha())

    -- make sure incHeal is above
    f.portrait:SetFrameStrata(f.backstrata)
    f.portrait.model:SetFrameStrata(f.backstrata)
    f.portrait.model:SetFrameLevel(base + 1)

    pfUI.api.CreateBackdrop(f.portrait, default_border)
    f.portrait.backdrop:Show()
    f.portrait:Show()
  else
    f.portrait:Hide()
  end

  if f.group then
    f.group:SetShown(f.config.raidgrouplabel == "1")

    local xoff = tonumber(f.config.grouplabelxoff) or 0
    local yoff = tonumber(f.config.grouplabelyoff) or 8
    f.group:SetPoint("TOPLEFT", f, "BOTTOMLEFT", xoff, yoff)
    f.group:SetPoint("TOPRIGHT", f, "BOTTOMRIGHT", xoff, yoff)
  end

  if f.config.hitindicator == "1" then
    f.feedbackText:SetFont(pfUI.media[f.config.hitindicatorfont], f.config.hitindicatorsize, "OUTLINE")
    f.feedbackFontHeight = f.config.hitindicatorsize
    if f.config.portrait == "bar" or f.config.portrait == "off" then
      f.feedbackText:SetParent(f.texts)
      f.feedbackText:ClearAllPoints()
      f.feedbackText:SetPoint("CENTER", f.hp.bar, "CENTER")
    else
      f.feedbackText:SetParent(f.portrait)
      f.feedbackText:ClearAllPoints()
      f.feedbackText:SetPoint("CENTER", f.portrait, "CENTER")
    end
    f.combatfeedback = true
  else
    f.feedback:Stop()
    f.feedbackText:Hide()
    f.combatfeedback = nil
  end

  -- range fade: UnitInRange's answer comes as an event, a UnitXP threshold
  -- has none and is polled. With the 40y check off a frame fades by sight,
  -- which UNIT_VISIBILITY_CHANGED reports.
  local fade = f.config.faderange == "1" and C.unitframes.rangecheck == "1"
  local unitxp = C.unitframes.rangecheck_mode == "unitxp" and _G.UnitXP
  f.rangeevent = fade and not unitxp or nil
  f.rangepoll = fade and unitxp and true or nil
  -- For LOS and heal indicator polling is needed for frames that are in range
  f.inragepoll = not f.rangepoll and (f.config.los_ind or f.config.heal_ind_20yd or f.config.heal_ind_10yd)

  -- aggro:changed reaches only the frames that show aggro
  f.aggro = (f.config.squareaggro == "1" or f.config.glowaggro == "1") or nil

  -- RegisterUnitEvents owns UNIT_COMBAT and UNIT_IN_RANGE_UPDATE; clearing the
  -- cached unit makes the next UpdateVisibility re-run it against the new state.
  f.eventunit = nil

  f.hpLeftText:SetFontObject(GameFontWhite)
  f.hpLeftText:SetFont(fontname, fontsize + tonumber(f.config.txthpleftsizedelta), fontstyle)
  f.hpLeftText:SetJustifyH("LEFT")
  f.hpLeftText:ClearAllPoints()
  f.hpLeftText:SetPoint("TOPLEFT",f.hp.bar, "TOPLEFT", 2*(default_border + f.config.txthpleftoffx), 1 + tonumber(f.config.txthpleftoffy))
  f.hpLeftText:SetPoint("BOTTOMRIGHT",f.hp.bar, "BOTTOMRIGHT", -2*(default_border + f.config.txthpleftoffx), f.config.txthpleftoffy)

  f.hpRightText:SetFontObject(GameFontWhite)
  f.hpRightText:SetFont(fontname, fontsize + tonumber(f.config.txthprightsizedelta), fontstyle)
  f.hpRightText:SetJustifyH("RIGHT")
  f.hpRightText:ClearAllPoints()
  f.hpRightText:SetPoint("TOPLEFT",f.hp.bar, "TOPLEFT", 2*(default_border + f.config.txthprightoffx), 1 + tonumber(f.config.txthprightoffy))
  f.hpRightText:SetPoint("BOTTOMRIGHT",f.hp.bar, "BOTTOMRIGHT", -2*(default_border + f.config.txthprightoffx), f.config.txthprightoffy)

  f.hpCenterText:SetFontObject(GameFontWhite)
  f.hpCenterText:SetFont(fontname, fontsize + tonumber(f.config.txthpcentersizedelta), fontstyle)
  f.hpCenterText:SetJustifyH("CENTER")
  f.hpCenterText:ClearAllPoints()
  f.hpCenterText:SetPoint("TOPLEFT",f.hp.bar, "TOPLEFT", f.config.txthpcenteroffx, 1 + tonumber(f.config.txthpcenteroffy))
  f.hpCenterText:SetPoint("BOTTOMRIGHT",f.hp.bar, "BOTTOMRIGHT", f.config.txthpcenteroffx, f.config.txthpcenteroffy)

  f.powerLeftText:SetFontObject(GameFontWhite)
  f.powerLeftText:SetFont(fontname, fontsize, fontstyle)
  f.powerLeftText:SetJustifyH("LEFT")
  f.powerLeftText:ClearAllPoints()
  f.powerLeftText:SetPoint("TOPLEFT",f.power.bar, "TOPLEFT", 2*(default_border + f.config.txtpowerleftoffx), 1 + tonumber(f.config.txtpowerleftoffy))
  f.powerLeftText:SetPoint("BOTTOMRIGHT",f.power.bar, "BOTTOMRIGHT", -2*(default_border + f.config.txtpowerleftoffx), f.config.txtpowerleftoffy)

  f.powerRightText:SetFontObject(GameFontWhite)
  f.powerRightText:SetFont(fontname, fontsize, fontstyle)
  f.powerRightText:SetJustifyH("RIGHT")
  f.powerRightText:ClearAllPoints()
  f.powerRightText:SetPoint("TOPLEFT",f.power.bar, "TOPLEFT", 2*(default_border + f.config.txtpowerrightoffx), 1 + tonumber(f.config.txtpowerrightoffy))
  f.powerRightText:SetPoint("BOTTOMRIGHT",f.power.bar, "BOTTOMRIGHT", -2*(default_border + f.config.txtpowerrightoffx), f.config.txtpowerrightoffy)

  f.powerCenterText:SetFontObject(GameFontWhite)
  f.powerCenterText:SetFont(fontname, fontsize, fontstyle)
  f.powerCenterText:SetJustifyH("CENTER")
  f.powerCenterText:ClearAllPoints()
  f.powerCenterText:SetPoint("TOPLEFT",f.power.bar, "TOPLEFT", f.config.txtpowercenteroffx, 1 + tonumber(f.config.txtpowercenteroffy))
  f.powerCenterText:SetPoint("BOTTOMRIGHT",f.power.bar, "BOTTOMRIGHT", f.config.txtpowercenteroffx, f.config.txtpowercenteroffy)

  f.incHeal:SetSize(f.config.width, f.config.height)
  f.incHeal.texture:SetTexture(pfUI.media["img:bar"])
  local cr, cg, cb, ca = GetStringColor(f.config.healcolor)
  cr, cg, cb, ca = tonumber(cr), tonumber(cg), tonumber(cb), tonumber(ca)
  f.incHeal.texture:SetVertexColor(cr, cg, cb, ca)
  f.incHeal:Hide()

  -- the bar texture covers only the fill, so a prediction anchored to it
  -- starts at the edge of the health and follows it as the bar animates.
  -- An inverted bar fills with the missing health, so it starts at the bar.
  f.incHeal:ClearAllPoints()
  if f.config.invert_healthbar == "1" then
    f.incHeal:SetPoint(f.config.verticalbar == "0" and "TOPLEFT" or "BOTTOM", f.hp.bar)
  elseif f.config.verticalbar == "0" then
    f.incHeal:SetPoint("TOPLEFT", f.hp.bar:GetStatusBarTexture(), "TOPRIGHT")
  else
    f.incHeal:SetPoint("BOTTOMLEFT", f.hp.bar:GetStatusBarTexture(), "TOPLEFT")
  end

  -- party and raid cast bar; the eventunit reset above makes RegisterUnitEvents
  -- hand it the unit, or none while the option is off
  if f.config.castbar == "1" then
    f.castbar = f.castbar or CreateGroupCastbar(f)
    f.castbar:SetFrameLevel(f.hp.bar:GetFrameLevel() + 2)
    f.castbar:SetStatusBarTexture(pfUI.media[C.appearance.castbar.texture])
    f.castbar:ClearAllPoints()
    f.castbar:SetPoint("BOTTOMLEFT", f.hp.bar, "BOTTOMLEFT")
    f.castbar:SetPoint("BOTTOMRIGHT", f.hp.bar, "BOTTOMRIGHT")
    f.castbar:SetHeight(tonumber(f.config.castbarheight) * GetPerfectPixel())

    -- the label sits in the health bar just above the cast bar
    f.castbar.showtext = f.config.castbartext == "1" or nil
    f.castbar.text:SetShown(f.castbar.showtext)
    f.castbar.text:SetFont(fontname, math.max(fontsize - 2, 8), fontstyle)
    f.castbar.text:ClearAllPoints()
    f.castbar.text:SetPoint("BOTTOMLEFT", f.castbar, "TOPLEFT", 2, 1)
    f.castbar.text:SetPoint("BOTTOMRIGHT", f.castbar, "TOPRIGHT", -2, 1)
  end

  -- over the bars and aura icons, under the texts: the name stays readable
  f.ressIcon:SetFrameLevel(base + 15)
  f.ressIcon:SetSize(32, 32)
  f.ressIcon:SetPoint("CENTER", f, "CENTER", 0, 4)
  f.ressIcon.texture:SetTexture(pfUI.media["img:ress"])
  f.ressIcon.texture:SetAllPoints(f.ressIcon)
  f.ressIcon:Hide()

  f.leaderIcon:SetSize(10, 10)
  f.leaderIcon:SetPoint("CENTER", f, "TOPLEFT", 0, 0)
  f.leaderIcon.texture:SetTexture("Interface\\GROUPFRAME\\UI-Group-LeaderIcon")
  f.leaderIcon.texture:SetAllPoints(f.leaderIcon)
  f.leaderIcon:Hide()

  f.lootIcon:SetSize(10, 10)
  f.lootIcon:SetPoint("CENTER", f, "LEFT", 0, 0)
  f.lootIcon.texture:SetTexture("Interface\\GROUPFRAME\\UI-Group-MasterLooter")
  f.lootIcon.texture:SetAllPoints(f.lootIcon)
  f.lootIcon:Hide()

  f.pvpIcon:SetSize(f.config.pvpiconsize, f.config.pvpiconsize)
  f.pvpIcon:SetPoint(f.config.pvpiconalign, f, f.config.pvpiconalign, f.config.pvpiconoffx, f.config.pvpiconoffy)
  f.pvpIcon.texture:SetTexture(pfUI.media["img:pvp"])
  f.pvpIcon.texture:SetAllPoints(f.pvpIcon)
  f.pvpIcon.texture:SetVertexColor(1,1,1,.5)
  f.pvpIcon:Hide()

  f.raidIcon:SetSize(f.config.raidiconsize, f.config.raidiconsize)
  f.raidIcon:SetPoint("CENTER", f, f.config.raidiconalign, f.config.raidiconoffx, f.config.raidiconoffy)
  local raidIconTex = C.unitframes.blizzard_raidicons == "1" and "Interface\\TargetingFrame\\UI-RaidTargetingIcons" or pfUI.media["img:raidicons"]
  f.raidIcon.texture:SetTexture(raidIconTex)
  f.raidIcon.texture:SetAllPoints(f.raidIcon)
  f.raidIcon:Hide()

  f.restIcon:SetSize(16, 16)
  f.restIcon:SetPoint("TOP", f, "TOPLEFT", 0, -1)
  f.restIcon.texture:SetTexture("Interface\\CharacterFrame\\UI-StateIcon", true)
  f.restIcon.texture:SetTexCoord(0, .5, 0, .421875)
  f.restIcon.texture:SetAllPoints(f.restIcon)
  f.restIcon:Hide()

  f.happinessIcon:SetSize(tonumber(C.unitframes.pet.happinesssize), tonumber(C.unitframes.pet.happinesssize))
  f.happinessIcon:SetPoint("CENTER", f, "TOPLEFT", default_border, -default_border)
  f.happinessIcon.texture:SetTexture(pfUI.media["img:neutral"])
  f.happinessIcon.texture:SetAllPoints(f.happinessIcon)
  f.happinessIcon.texture:SetVertexColor(1, 1, 0, 1)
  f.happinessIcon:Hide()

  if f.config.buffs == "off" then
    for i=1, 32 do
      if f.buffs and f.buffs[i] then
        f.buffs[i]:Hide()
        f.buffs[i] = nil
      end
    end
    f.buffs = nil
  else
    f.buffs = f.buffs or {}
    f.buffs.pos = f.config.buffs
    f.buffs.size = tonumber(f.config.buffsize)
    f.buffs.ownsize = f.config.ownbuffsize == "-1" and f.buffs.size or tonumber(f.config.ownbuffsize)
    f.buffs.perrow = tonumber(f.config.buffperrow)
    f.buffs.offx = tonumber(f.config.buffoffx)
    f.buffs.offy = tonumber(f.config.buffoffy)
    f.buffs.gapx = aura_border + tonumber(f.config.buffspacingx)
    f.buffs.gapy = aura_border + tonumber(f.config.buffspacingy)
    f.buffs.own = 0
    SetAuraFilter(f.buffs, f.config.bufffilter, f.config["buff" .. f.config.bufffilter])

    for i=1, 32 do
      if i > tonumber(f.config.bufflimit) then break end

      f.buffs[i] = f.buffs[i] or CreateFrame("Button", "pfUI" .. f.fname .. "Buff" .. i, f)
      f.buffs[i].texture = f.buffs[i].texture or f.buffs[i]:CreateTexture()
      f.buffs[i].texture:SetTexCoord(.08, .92, .08, .92)
      f.buffs[i].texture:SetAllPoints()
      f.buffs[i].stacks = f.buffs[i].stacks or f.buffs[i]:CreateFontString(nil, "OVERLAY", f.buffs[i])
      f.buffs[i].stacks:SetFont(pfUI.font_unit, C.global.font_unit_size, "OUTLINE")
      f.buffs[i].stacks:SetPoint("BOTTOMRIGHT", f.buffs[i], 2, -2)
      f.buffs[i].stacks:SetJustifyH("LEFT")
      f.buffs[i].stacks:SetShadowColor(0, 0, 0)
      f.buffs[i].stacks:SetShadowOffset(0.8, -0.8)
      f.buffs[i].stacks:SetTextColor(1,1,.5)

      f.buffs[i]:SetFrameLevel(base + 12)
      f.buffs[i]:RegisterForClicks("RightButtonUp")

      f.buffs[i].cd = f.buffs[i].cd or CreateCooldown(f.buffs[i], "aura", f.config, "aura_timers", f.buffs[i]:GetName() .. "Cooldown")
      f.buffs[i].cd:SetFrameLevel(base + 14)

      f.buffs[i]:Hide()

      CreateBackdrop(f.buffs[i], default_border)

      f.buffs[i]:SetScript("OnEnter", BuffOnEnter)
      f.buffs[i]:SetScript("OnLeave", BuffOnLeave)
      f.buffs[i]:SetScript("OnClick", BuffOnClick)
    end
  end

  if f.config.debuffs == "off" then
    for i=1, 32 do
      if f.debuffs and f.debuffs[i] then
        f.debuffs[i]:Hide()
        f.debuffs[i] = nil
      end
    end
    f.debuffs = nil
  else
    f.debuffs = f.debuffs or {}
    f.debuffs.pos = f.config.debuffs
    f.debuffs.size = tonumber(f.config.debuffsize)
    f.debuffs.ownsize = f.config.owndebuffsize == "-1" and f.debuffs.size or tonumber(f.config.owndebuffsize)
    f.debuffs.perrow = tonumber(f.config.debuffperrow)
    f.debuffs.offx = tonumber(f.config.debuffoffx)
    f.debuffs.offy = tonumber(f.config.debuffoffy)
    f.debuffs.gapx = aura_border + tonumber(f.config.debuffspacingx)
    f.debuffs.gapy = aura_border + tonumber(f.config.debuffspacingy)
    f.debuffs.own = 0
    SetAuraFilter(f.debuffs, f.config.debufffilter, f.config["debuff" .. f.config.debufffilter])

    for i=1, 32 do
      if i > tonumber(f.config.debufflimit) then break end

      f.debuffs[i] = f.debuffs[i] or CreateFrame("Button", "pfUI" .. f.fname .. "Debuff" .. i, f)
      f.debuffs[i].texture = f.debuffs[i].texture or f.debuffs[i]:CreateTexture()
      f.debuffs[i].texture:SetTexCoord(.08, .92, .08, .92)
      f.debuffs[i].texture:SetAllPoints()
      f.debuffs[i].stacks = f.debuffs[i].stacks or f.debuffs[i]:CreateFontString(nil, "OVERLAY", f.debuffs[i])
      f.debuffs[i].stacks:SetFont(pfUI.font_unit, C.global.font_unit_size, "OUTLINE")
      f.debuffs[i].stacks:SetPoint("BOTTOMRIGHT", f.debuffs[i], 2, -2)
      f.debuffs[i].stacks:SetJustifyH("LEFT")
      f.debuffs[i].stacks:SetShadowColor(0, 0, 0)
      f.debuffs[i].stacks:SetShadowOffset(0.8, -0.8)
      f.debuffs[i].stacks:SetTextColor(1,1,.5)

      f.debuffs[i]:SetFrameLevel(base + 12)
      f.debuffs[i]:RegisterForClicks("RightButtonUp")
      f.debuffs[i]:SetNormalTexture(nil)
      
      f.debuffs[i].cd = f.debuffs[i].cd or CreateCooldown(f.debuffs[i], "aura", f.config, "aura_timers", f.debuffs[i]:GetName() .. "Cooldown")
      f.debuffs[i].cd:SetFrameLevel(base + 14)

      f.debuffs[i]:Hide()

      CreateBackdrop(f.debuffs[i], default_border)

      f.debuffs[i]:SetScript("OnEnter", DebuffOnEnter)
      f.debuffs[i]:SetScript("OnLeave", DebuffOnLeave)
      f.debuffs[i]:SetScript("OnClick", DebuffOnClick)
    end
  end

  UpdateAuraClicks(f)

  if f.config.visible == "1" then
    pfUI.uf:RefreshUnit(f, "all")
    f:EnableScripts()
    f:EnableEvents()
    f:UpdateFrameSize()
  else
    f:UnregisterAllEvents()
    -- that dropped the unit filters along with the registrations, so the
    -- caches have to go too or the next UpdateVisibility believes they are
    -- still set
    f.eventunit, f.chainkey, f.sightkey = nil, nil, nil
    f:Hide()
  end
end

function pfUI.uf.OnShow()
  RegisterShownEvents(this)
  pfUI.uf:RefreshUnit(this, "all")
  -- flags left from while the frame was off screen, and the portrait's model
  pfUI.uf:QueueUpdate(this)
end

function pfUI.uf.OnHide()
  for i = 1, table.getn(SHOWN_EVENTS) do
    if not this.idleevents[SHOWN_EVENTS[i]] then
      this:UnregisterEvent(SHOWN_EVENTS[i])
    end
  end
  -- a frame hidden under the cursor gets no OnLeave
  pfUI.uf.SetHover(this, false)
end

-- The mouseover highlight in the style the frame's `hoverhighlight` picks:
-- "tint" washes its bars, "border" and "glow" frame it.
function pfUI.uf.SetHover(f, shown)
  local mode = shown and f.config.hoverhighlight or "0"
  f.hover:SetShown(mode == "border" or mode == "glow")
  f.hover.hp:SetShown(mode == "tint")
  f.hover.power:SetShown(mode == "tint")
end

function pfUI.uf.OnEnter()
  pfUI.uf.SetHover(this, true)
end

function pfUI.uf.OnLeave()
  pfUI.uf.SetHover(this, false)
end

function pfUI.uf.OnEvent()
  -- Handle shutdown to prevent crash 132
  if event == "PLAYER_LOGOUT" then
    this:UnregisterAllEvents()
    this:SetScript("OnEvent", nil)
    -- UpdateAllVisibility walks this list, so leaving this frame on it would
    -- have UpdateVisibility re-register the unit events we just dropped --
    -- straight back into the crash 132 this branch prevents
    visibilityframes[this] = nil
    return
  end
  
  -- update indicators
  if event == "PARTY_LEADER_CHANGED" or
     event == "PARTY_LOOT_METHOD_CHANGED" or
     event == "PARTY_MEMBERS_CHANGED" or
     event == "RAID_TARGET_UPDATE" or
     event == "RAID_ROSTER_UPDATE" or
     event == "PLAYER_UPDATE_RESTING"
  then
    pfUI.uf:QueueUpdate(this, "indicators")
  end

  -- abort on broken unitframes (e.g focus)
  if not this.label then return end

  -- a hidden frame does not refresh, so its unit coming into existence has to
  -- show it from here
  if VISIBILITY_EVENTS[event] then
    this:UpdateVisibility()
  end

  -- update regular frames
  if event == "PLAYER_ENTERING_WORLD" then
    pfUI.uf:QueueUpdate(this, "full")
    -- Clear GUID tracking on zone change for full rebuild
    if pfUI.uf.ClearGuidTracking then pfUI.uf.ClearGuidTracking() end
  elseif this.label == "target" and event == "PLAYER_TARGET_CHANGED" then
    pfUI.uf:QueueUpdate(this, "full")
    -- immediately update raid icon to avoid delay on target swap
    if this.raidIcon and this.config and this.config.raidicon == "1" then
      local raidIcon = UnitName("target") and GetRaidTargetIndex("target")
      if raidIcon then
        SetRaidTargetIconTexture(this.raidIcon.texture, raidIcon)
        this.raidIcon:Show()
      else
        this.raidIcon:Hide()
      end
    end
  elseif ( this.label == "raid" or this.label == "party" or this.label == "player" ) and event == "PARTY_MEMBERS_CHANGED" then
    -- Smart update: check if THIS frame's unit actually changed
    if pfUI.uf.guidTracker and this.id then
      local unit = this.label == "player" and "player" or (this.label .. this.id)
      local newGuid = UnitGUID(unit)
      local oldGuid = pfUI.uf.guidTracker.frameToGuid[this]
      if newGuid ~= oldGuid then
        pfUI.uf.guidTracker.frameToGuid[this] = newGuid
        pfUI.uf:QueueUpdate(this, "full")
      end
    else
      pfUI.uf:QueueUpdate(this, "full")
    end
  elseif ( this.label == "raid" or this.label == "party" ) and event == "RAID_ROSTER_UPDATE" then
    -- Note: Smart GUID-based updates are handled in raid.lua UpdateRoster
    -- after frame IDs are reassigned. We don't set update_full here anymore
    -- for raid frames to avoid the freeze.
    if this.label == "party" then
      -- Party frames still need the old logic (no smart tracking yet)
      pfUI.uf:QueueUpdate(this, "full")
    end
    -- Raid frames: update_full is set by raid.lua GUID tracker
  elseif this.label == "pet" and event == "UNIT_PET" then
    pfUI.uf:QueueUpdate(this, "full")
  elseif this.label == "player" and (event == "PLAYER_AURAS_CHANGED" or event == "PLAYER_EQUIPMENT_CHANGED") then
    pfUI.uf:QueueUpdate(this, "aura")
  elseif event == "UNIT_IN_RANGE_UPDATE" then
    -- registered for the frame's unit alone, and fired in the filter's lower
    -- case spelling, which a GUID's compare below would miss
    pfUI.uf:RefreshUnitState(this)
  -- UNIT_XXX Events. RegisterUnitEvents means arg1 can only be the unit this
  -- frame follows -- its token, or a chained unit's GUID; the compare is kept
  -- for the case the filter sits out, which is when arg1 is not a string.
  -- nampower's raw-GUID events reach neither kind of registration, so no
  -- event wakes a frame twice.
  elseif arg1 and arg1 == this.eventunit then
    if event == "UNIT_PORTRAIT_UPDATE" or event == "UNIT_MODEL_CHANGED" then
      pfUI.uf:QueueUpdate(this, "portrait")
    elseif event == "UNIT_AURA" then
      pfUI.uf:QueueUpdate(this, "aura")
    elseif event == "UNIT_AURA_DELTA" then
      -- an aura that only refreshed or restacked leaves every aura in its
      -- slot, so the icons need their timers and stacks, not a rebuild
      if arg2.isFullUpdate or arg2.addedAuraInstanceIDs or arg2.removedAuraInstanceIDs then
        pfUI.uf:QueueUpdate(this, "aura")
      else
        pfUI.uf:QueueUpdate(this, "auratime")
      end
    elseif event == "UNIT_POWER_UPDATE" or event == "UNIT_MAXPOWER" then
      -- every power of the unit reports, a cat druid's mana regen too; redraw
      -- for the one the bar shows, for mana under a druid mana bar, and for
      -- the player's pet's happiness, which the icon and the pet colours show
      local _, shown = UnitPowerType(arg1)
      if arg2 == "HAPPINESS" then
        if this.label == "pet" then
          pfUI.uf:QueueUpdate(this, "indicators")
          pfUI.uf:QueueUpdate(this, "base")
        end
      elseif arg2 == shown or (arg2 == "MANA" and this.druidmana) then
        pfUI.uf:QueueUpdate(this, "base")
      end
    elseif event == "UNIT_FACTION" then
      -- the PvP flag, the reaction colour and the tapped grey
      pfUI.uf:QueueUpdate(this, "indicators")
      pfUI.uf:QueueUpdate(this, "base")
    elseif event == "UNIT_FLAGS" then
      pfUI.uf:QueueUpdate(this, "combat")
    elseif event == "UNIT_VISIBILITY_CHANGED" then
      -- the portrait trades the question mark for the model, the frame fades
      -- by sight, and an attacker that left with the member is let go
      pfUI.uf:QueueUpdate(this, "portrait")
      pfUI.uf:QueueUpdate(this, "combat")
    elseif event == "UNIT_CONNECTION" then
      pfUI.uf:QueueUpdate(this, "full")
    elseif event == "UNIT_COMBAT" then
      -- every hit starts the fade over
      this.feedback:Stop()
      CombatFeedback_OnCombatEvent(arg2, arg3, arg4, arg5)
      this.feedback:Play()
    elseif event == "INCOMING_RESURRECT_CHANGED" then
      pfUI.uf:QueueUpdate(this, "indicators")
    else
      pfUI.uf:QueueUpdate(this, "base")
    end
  end
end

-- 3D portraits a drain may still load: SetUnit reads the model from disk on
-- the spot, and a roster change or a pull asks for many at once
local modelbudget = 0

-- Drains run so far: a hidden model that RefreshUnit found in sight is shown
-- from a later drain than the one that asked (model.showdrain).
local drains = 0

-- Drain the update flags the events set, then hand a 3D portrait its unit.
-- A frame that is not on screen keeps its flags; OnShow flushes them.
local function Flush(frame)
  frame.queued = nil
  if not frame:IsVisible() then return end

  if frame.update_full then
    -- process full updates, indicators and combat state included
    pfUI.uf:RefreshUnit(frame, "all")

    -- clear update caches
    frame.update_full = nil
    frame.update_base = nil
    frame.update_aura = nil
    frame.update_auratime = nil
    frame.update_portrait = nil
    frame.update_indicators = nil
    frame.update_combat = nil
  else
    if frame.update_indicators then
      pfUI.uf:RefreshIndicators(frame)
      frame.update_indicators = nil
    end

    if frame.update_combat then
      pfUI.uf:RefreshCombat(frame)
      frame.update_combat = nil
    end

    -- process individual events; a rebuild re-times the icons as well
    if frame.update_aura then
      pfUI.uf:RefreshUnit(frame, "aura")
      frame.update_aura = nil
      frame.update_auratime = nil
      frame.update_base = true
    elseif frame.update_auratime then
      pfUI.uf:RefreshUnit(frame, "auratime")
      frame.update_auratime = nil
    end

    if frame.update_portrait then
      pfUI.uf:RefreshUnit(frame, "portrait")
      frame.update_portrait = nil
      frame.update_base = true
    end

    if frame.update_base then
      pfUI.uf:RefreshUnit(frame, "base")
      frame.update_base = nil
    end
  end

  -- a model takes its unit only once it is on screen, so it waits for this;
  -- one loads per frame, and the others wait for the next. A hidden model
  -- RefreshUnit found in sight is shown here too, from the drain after the
  -- one that asked: not in the frame where the client created the unit.
  local model = frame.portrait and frame.portrait.model
  if model and (model.update or model.showdrain) then
    if modelbudget > 0 and model.showdrain ~= drains then
      modelbudget = modelbudget - 1
      if model.showdrain then
        model.showdrain = nil
        frame.portrait.tex:Hide()
        model:Show()
      end
      if model.update then
        model.guid = UnitGUID(model.update)
        model:SetUnit(model.update)
        model:SetCamera(0)
        model.update = nil
      end
    else
      pfUI.uf:QueueUpdate(frame)
    end
  end
end

-- The frames waiting for their flush on the next frame, which merges the
-- events a unit fires together into one refresh. The first frame queued
-- schedules the drain, the rest join its list; queueing a frame used to make
-- a closure and a timer, one of each for nearly every unit event in a raid.
local pending, spare, npending = {}, {}, 0

-- A drain stops once FLUSH_BUDGET ms have passed (one flush always runs): a
-- raid's event burst flushed in one frame took 9-11 ms. debugprofilestop is
-- 1.12's millisecond clock; only differences of it are read.
local FLUSH_BUDGET = 2

local function Drain()
  -- swapped out first: a flush may queue its frame again, which then lands
  -- in the fresh list for the next frame
  local list, count = pending, npending
  pending, spare, npending = spare, list, 0
  modelbudget = 1
  drains = drains + 1
  local deadline = debugprofilestop() + FLUSH_BUDGET
  for i = 1, count do
    local frame = list[i]
    list[i] = nil
    -- one frame's error must not strand the rest of the list as queued
    securecallfunction(Flush, frame)

    -- over the budget: the frames not flushed yet (still `queued`) go to the
    -- front of the pending list, in their order, ahead of the ones queued
    -- meanwhile, and a drain is scheduled unless one already is
    if i < count and debugprofilestop() >= deadline then
      local left = count - i
      for j = npending, 1, -1 do pending[j + left] = pending[j] end
      for j = 1, left do
        pending[j] = list[i + j]
        list[i + j] = nil
      end
      if npending == 0 then RunNextFrame(Drain) end
      npending = npending + left
      return
    end
  end
end

local UPDATE_FLAGS = {
  full = "update_full", base = "update_base", aura = "update_aura",
  auratime = "update_auratime", portrait = "update_portrait",
  indicators = "update_indicators", combat = "update_combat",
}

-- Flag `kind` ("full", "base", "aura", "auratime", "portrait", "indicators",
-- "combat", or nil for none) for the frame's next flush, and schedule that
-- flush.
function pfUI.uf:QueueUpdate(frame, kind)
  if kind then frame[UPDATE_FLAGS[kind]] = true end
  if frame.queued then return end
  frame.queued = true
  npending = npending + 1
  pending[npending] = frame
  if npending == 1 then RunNextFrame(Drain) end
end

-- Size the incoming-heal overlay from libpredict's heals and the unit's
-- health. Runs with the bars (RefreshUnit "base") and when libpredict reports
-- the heals on the unit changed.
function pfUI.uf:RefreshIncomingHeal(frame)
  local unit = frame.label .. frame.id
  local heal = libpredict:UnitGetIncomingHeals(unit)
  local health, maxHealth = FrameStats(frame)

  if heal - health - maxHealth == frame.predictstate then return end
  frame.predictstate = heal - health - maxHealth

  local overhealperc = tonumber(frame.config.overhealperc)
  if heal > 0 and (health < maxHealth or overhealperc > 0 ) then
    local width = frame.config.width
    local height = frame.config.height

    if frame.config.verticalbar == "0" then
      local healthWidth = width * (health / maxHealth)
      local incWidth = width * heal / maxHealth
      if healthWidth + incWidth > width * (1+(overhealperc/100)) then
        incWidth = width * (1+overhealperc/100) - healthWidth
      end
      frame.incHeal:SetWidth(incWidth)
    else
      local healthHeight = height * (health / maxHealth)
      local incHeight = height * heal / maxHealth
      if healthHeight + incHeight > height * (1+(overhealperc/100)) then
        incHeight = height * (1+overhealperc/100) - healthHeight
      end
      frame.incHeal:SetHeight(incHeight)
    end

    frame.incHeal:Show()
  else
    frame.incHeal:Hide()
  end
end

pfUI.events:RegisterCallback("libpredict:heals", function(_, target)
  for frame in pairs(visibilityframes) do
    if frame.namecache == target and frame:IsVisible() then
      pfUI.uf:RefreshIncomingHeal(frame)
    end
  end
end, "unitframes")

-- A UnitXP range threshold has no event, so the frames fading by it poll.
C_Timer.NewTicker(.5, function()
  for frame in pairs(visibilityframes) do
    local doRangePoll = frame.rangepoll or frame.inragepoll and (frame.isInRange and true or nil) 
    if doRangePoll and frame:IsVisible() then pfUI.uf:RefreshUnitState(frame) end
  end
end)

-- The unit events whose arg1 is the frame's OWN unit -- everything the OnEvent
-- routes through its "UNIT_XXX Events" branch. These are not registered here:
-- UpdateVisibility owns them, because it owns the frame's unit (below).
--
-- UNIT_PET is deliberately absent. Its branch keys on the frame's label, and
-- its arg1 is the pet's OWNER ("player" for a "pet" frame), so filtering it by
-- the frame's own unit would drop it.
local UNIT_EVENTS = {
  "UNIT_DISPLAYPOWER",
  "UNIT_HEALTH", "UNIT_MAXHEALTH",
  "UNIT_PORTRAIT_UPDATE", "UNIT_MODEL_CHANGED",
  "UNIT_FACTION",
  "UNIT_FLAGS", -- frame=combat, frame=glow
  "INCOMING_RESURRECT_CHANGED", -- frame=ressIcon
}

-- Auras and power. ClassicAPI's UNIT_AURA_DELTA also reports refreshes and new
-- durations and says what changed; its generic power events name the power, so
-- a frame skips the ones it does not draw. Both fire for tokens only, and not
-- as "focustarget", so a chained unit keeps 1.12's events instead. A group
-- member's connection comes with them, and a chained unit has no such event.
-- Sight is RegisterSightEvents': UNIT_VISIBILITY_CHANGED fires for a member's
-- token too, so UNIT_DISTANCE_CHECK_UPDATE would only report it twice.
local TOKEN_EVENTS = {
  "UNIT_AURA_DELTA", "UNIT_POWER_UPDATE", "UNIT_MAXPOWER",
  "UNIT_CONNECTION",
}
local GUID_EVENTS = {
  "UNIT_AURA",
  "UNIT_MANA", "UNIT_MAXMANA",
  "UNIT_RAGE", "UNIT_MAXRAGE",
  "UNIT_ENERGY", "UNIT_MAXENERGY",
  "UNIT_FOCUS",
}

-- Subscribe the frame to `event` for `unit`: a token (RegisterUnitEvent), or
-- with `byguid` a GUID (RegisterGUIDEvent), dropping the other kind; or drop
-- both for no unit.
local function SetUnitEvent(frame, event, unit, byguid)
  if not unit then
    frame:UnregisterEvent(event)
    frame:UnregisterGUIDEvent(event)
  elseif byguid then
    frame:UnregisterEvent(event)
    frame:RegisterGUIDEvent(event, unit)
  else
    frame:UnregisterGUIDEvent(event)
    frame:RegisterUnitEvent(event, unit)
  end
end

-- Point this frame's unit-event subscriptions at `unit` -- a token, or with
-- `byguid` the GUID of a chained unit that no token names -- or drop them when
-- the frame has no unit. Cheap to call repeatedly: it no-ops unless the unit
-- actually changed, which matters because every refresh runs UpdateVisibility.
function pfUI.uf:RegisterUnitEvents(unit, byguid)
  byguid = unit and byguid or nil
  if self.eventunit == unit and self.eventbyguid == byguid then return end
  self.eventunit, self.eventbyguid = unit, byguid

  for i = 1, table.getn(UNIT_EVENTS) do
    SetUnitEvent(self, UNIT_EVENTS[i], unit, byguid)
  end

  local events, other = TOKEN_EVENTS, GUID_EVENTS
  if self.chain then events, other = other, events end
  for i = 1, table.getn(other) do
    SetUnitEvent(self, other[i], nil)
  end
  for i = 1, table.getn(events) do
    SetUnitEvent(self, events[i], unit, byguid)
  end

  -- UNIT_COMBAT rides along only while the frame draws combat feedback text,
  -- and UNIT_IN_RANGE_UPDATE only while it fades by UnitInRange, since
  -- ClassicAPI checks each unit registered for it every frame. UpdateConfig
  -- clears eventunit when it toggles either, so the next UpdateVisibility
  -- re-runs this.
  SetUnitEvent(self, "UNIT_COMBAT", self.combatfeedback and unit, byguid)
  SetUnitEvent(self, "UNIT_IN_RANGE_UPDATE", self.rangeevent and unit, byguid)

  -- the group cast bar follows a token
  if self.castbar then
    self.castbar:SetUnit(self.config.castbar == "1" and not byguid and unit or nil)
  end
end

-- Point this frame's UNIT_TARGET subscription at every link of its chained
-- unit, whose `owner` is the unit it is the target of -- for
-- "targettargettarget" the links are "targettarget" and "target" -- or drop it
-- when `owner` is nil. By token for a link that is no chain ("target",
-- "party1", "pet") or one of CHAIN_TOKENS, by GUID for any other link the
-- client has. Cheap to call repeatedly: it re-registers only when the links
-- changed.
local chainlinks, chainguids = {}, {}
function pfUI.uf:RegisterChainEvents(owner)
  local n, g, key = 0, 0, nil
  while owner do
    local inner = owner:match("^(.+)target$")
    local link
    if CHAIN_TOKENS[owner] or not inner then
      link = owner
      n = n + 1
      chainlinks[n] = link
    else
      link = UnitGUID(owner)
      if link then
        g = g + 1
        chainguids[g] = link
      end
    end
    if link then key = key and key .. "," .. link or link end
    owner = inner
  end

  if key == self.chainkey then return end
  self.chainkey = key

  for i = table.getn(chainlinks), n + 1, -1 do chainlinks[i] = nil end
  for i = table.getn(chainguids), g + 1, -1 do chainguids[i] = nil end
  if n > 0 then
    self:RegisterUnitEvent("UNIT_TARGET", unpack(chainlinks))
  else
    self:UnregisterEvent("UNIT_TARGET")
  end
  if g > 0 then
    self:RegisterGUIDEvent("UNIT_TARGET", unpack(chainguids))
  else
    self:UnregisterGUIDEvent("UNIT_TARGET")
  end
end

-- Point this frame's UNIT_VISIBILITY_CHANGED subscription at the units whose
-- coming into sight or leaving it changes what the frame shows, or drop it for
-- nil: a unit that is no chain by its token, which names it out of sight too
-- ("party1", "partypet2"); a chained unit and every link of its chain by GUID,
-- since a chain token stops naming a unit that left, and the inner links can
-- leave sight while the unit stays. Cheap to call repeatedly: it re-registers
-- only when the units changed.
local sightguids = {}
function pfUI.uf:RegisterSightEvents(unitstr)
  local n, key = 0, nil
  if unitstr and unitstr:match("^(.+)target$") then
    local unit = unitstr
    while unit do
      local guid = UnitGUID(unit)
      if guid then
        n = n + 1
        sightguids[n] = guid
        key = key and key .. "," .. guid or guid
      end
      unit = unit:match("^(.+)target$")
    end
  else
    key = unitstr
  end

  if key == self.sightkey then return end
  self.sightkey = key

  for i = table.getn(sightguids), n + 1, -1 do sightguids[i] = nil end
  if n > 0 then
    self:UnregisterEvent("UNIT_VISIBILITY_CHANGED")
    self:RegisterGUIDEvent("UNIT_VISIBILITY_CHANGED", unpack(sightguids))
  elseif key then
    self:UnregisterGUIDEvent("UNIT_VISIBILITY_CHANGED")
    self:RegisterUnitEvent("UNIT_VISIBILITY_CHANGED", key)
  else
    self:UnregisterEvent("UNIT_VISIBILITY_CHANGED")
    self:UnregisterGUIDEvent("UNIT_VISIBILITY_CHANGED")
  end
end

function pfUI.uf:EnableEvents()
  local f = self

  for event in pairs(f.idleevents) do
    f:RegisterEvent(event)
  end
  if f:IsShown() then RegisterShownEvents(f) end

  f:RegisterForClicks('LeftButtonUp', 'RightButtonUp',
    'MiddleButtonUp', 'Button4Up', 'Button5Up')
end

-- ============================================================
-- Clique compatibility
-- Clique's pfUI plugin replaces pfUI.uf.ClickAction and expects an
-- OnClick script to call it (with `this` = frame, `arg1` = button). The
-- secure attribute path replaced that dispatch, so when Clique is loaded
-- EnableScripts routes clicks through this legacy Lua path instead. The
-- secure path is skipped there because type1="target" switches the target
-- before Clique can cast.
-- ============================================================

function pfUI.uf.OnClick()
  pfUI.uf:ClickAction(arg1)
end

function pfUI.uf:ClickAction(button)
  local label = this.label or ""
  local id = this.id or ""
  local unitstr = label .. id

  if SpellIsTargeting() and button == "RightButton" then
    SpellStopTargeting()
    return
  end

  if SpellIsTargeting() and button == "LeftButton" then
    SpellTargetUnit(unitstr)
  elseif CursorHasItem() then
    DropItemOnUnit(unitstr)
  end

  -- right-click opens the standard unit menu (ClassicAPI resolves the type)
  if button == "RightButton" then
    ClassicAPI_ToggleUnitMenu(unitstr)
    return
  end

  -- drop food on petframe
  if label == "pet" and CursorHasItem() then
    if UnitClassBase("player") == "HUNTER" then
      DropItemOnUnit("pet")
      return
    end
  end

  -- default click
  TargetUnit(unitstr)
end

function pfUI.uf:EnableScripts()
  local f = self

  if IsAddOnLoaded("Clique") then
    f:SetScript("OnClick", pfUI.uf.OnClick)
  else
    f:SetAttribute("type1", "target")
    f:SetAttribute("type2", "menu")
    f:EnableClickCast()
  end

  f:SetScript("OnShow", pfUI.uf.OnShow)
  f:SetScript("OnHide", pfUI.uf.OnHide)
  f:SetScript("OnEnter", pfUI.uf.OnEnter)
  f:SetScript("OnLeave", pfUI.uf.OnLeave)
  f:SetScript("OnEvent", pfUI.uf.OnEvent)

  visibilityframes[f] = true
end

-- A frame made with `preview`, the frame to show it in, previews its unit in
-- the config window: it has no name, shows unless its `previewHidden` is
-- set, takes no clicks and stays out of pfUI.uf.frames and Clique. It is made in that frame, as a
-- frame moved there later would leave its parts on the wrong levels.
function pfUI.uf:CreateUnitFrame(unit, id, config, tick, preview)
  local fname = (( unit == "Party" ) and "Group" or (unit or "")) .. (id or "")
  -- the names of a preview's aura buttons stay apart from the real frame's
  if preview then fname = "Preview" .. fname end
  local unit = strlower(unit or "")
  local id = strlower(id or "")

  -- fake party0 units as self
  if unit == "party" and id == "0" then
    unit, id = "player", ""
  end

  if unit == "partypet" and id == "0" then
    unit, id = "pet", ""
  end

  if unit == "pettarget" and id == "0" then
    unit, id = "pettarget", ""
  end

  if unit == "party0target" then
    unit, id = "target", ""
  end

  local f = CreateFrame("Button", not preview and "pf" .. fname or nil, preview or UIParent)
  if preview then f:SetFrameLevel(preview:GetFrameLevel() + 2) end
  f.preview = preview and true
  f.strata = preview and "DIALOG" or "MEDIUM"
  f.backstrata = preview and "DIALOG" or "BACKGROUND"

  -- add unitframe functions
  f.UpdateFrameSize  = pfUI.uf.UpdateFrameSize
  f.UpdateVisibility = pfUI.uf.UpdateVisibility
  f.UpdateConfig     = pfUI.uf.UpdateConfig
  f.EnableScripts    = pfUI.uf.EnableScripts
  f.EnableEvents     = pfUI.uf.EnableEvents
  f.RegisterUnitEvents = pfUI.uf.RegisterUnitEvents
  f.RegisterChainEvents = pfUI.uf.RegisterChainEvents
  f.RegisterSightEvents = pfUI.uf.RegisterSightEvents
  f.EnableClickCast  = pfUI.uf.EnableClickCast
  f.GetColor         = pfUI.uf.GetColor
  f.GetRaidFrameId   = pfUI.uf.GetRaidFrameId

  -- cache values to the frame
  f.label = strlower(unit)
  f.fname = fname
  f.id = id
  f.config = config or pfUI_config.unitframes.fallback
  f.tick = tick
  f.idleevents = GetIdleEvents(f.label, fname)

  CreateBackdropShadow(f)

  f.hp = CreateFrame("Frame",nil, f)
  f.hp.bar = CreateStatusBar(nil, f.hp)

  f.power = CreateFrame("Frame",nil, f)
  f.power.bar = CreateStatusBar(nil, f.power)

  -- Druid secondary mana bar: shows base mana (read via ClassicAPI
  -- UnitPower(unit, Enum.PowerType.Mana), which works regardless of the active
  -- power) while shapeshifted into a form that uses energy/rage. Player +
  -- target only;
  -- styled/positioned in UpdateConfig, driven in UpdateDruidMana.
  if C.unitframes.druidmanabar == "1" and (f.label == "player" or f.label == "target") then
    f.druidmana = CreateFrame("StatusBar", "pfDruidMana_" .. f.label .. f.id, f)
    f.druidmana.text = f.druidmana:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    f.druidmana.text:SetPoint("CENTER", f.druidmana, "CENTER", 0, 0)
    f.druidmana.text:SetJustifyH("CENTER")
    f.druidmana:Hide()
  end

  f.glow = CreateFrame("Frame", nil, f)
  -- Pulse between .8 and .4 for good. The group only advances while the glow
  -- is shown, so a hidden glow costs nothing.
  f.glow.pulse = f.glow:CreateAnimationGroup()
  f.glow.pulse:SetLooping("BOUNCE")
  local fade = f.glow.pulse:CreateAnimation("Alpha")
  fade:SetFromAlpha(.8)
  fade:SetToAlpha(.4)
  fade:SetDuration(1.3)
  fade:SetSmoothing("IN_OUT")
  f.glow.pulse:Play()

  -- the mouseover highlight: a frame for the border and glow, and a wash over
  -- each bar's fill that stays under the icons on it
  f.hover = CreateFrame("Frame", nil, f)
  f.hover.hp = f.hp.bar:CreateTexture(nil, "OVERLAY")
  f.hover.hp:SetAllPoints()
  f.hover.power = f.power.bar:CreateTexture(nil, "OVERLAY")
  f.hover.power:SetAllPoints()

  f.combat =CreateFrame("Frame", nil, f.hp.bar)
  f.combat.tex = f.combat:CreateTexture(nil, "OVERLAY")
  f.combat.tex:SetAllPoints()

  f.texts = CreateFrame("Frame", nil, f)
  f.texts:SetFrameLevel(f:GetFrameLevel() + 16)
  f.texts:SetAllPoints()

  f.hpLeftText = f.texts:CreateFontString("Status", "OVERLAY", "GameFontNormalSmall")
  f.hpRightText = f.texts:CreateFontString("Status", "OVERLAY", "GameFontNormalSmall")
  f.hpCenterText = f.texts:CreateFontString("Status", "OVERLAY", "GameFontNormalSmall")
  f.powerLeftText = f.texts:CreateFontString("Status", "OVERLAY", "GameFontNormalSmall")
  f.powerRightText = f.texts:CreateFontString("Status", "OVERLAY", "GameFontNormalSmall")
  f.powerCenterText = f.texts:CreateFontString("Status", "OVERLAY", "GameFontNormalSmall")

  f.incHeal = CreateFrame("Frame", nil, f.hp)
  -- Texture lives on hp.bar for correct draw order:
  -- hp.bar.bg (a level below) < incHeal (BORDER) < hp.bar's fill (ARTWORK)
  f.incHeal.texture = f.hp.bar:CreateTexture(nil, "BORDER")
  f.incHeal.texture:SetAllPoints(f.incHeal)
  -- Override Show/Hide since texture lives on hp.bar, not incHeal
  f.incHeal._Show = f.incHeal.Show
  f.incHeal._Hide = f.incHeal.Hide
  f.incHeal.Show = function(self) self:_Show() self.texture:Show() end
  f.incHeal.Hide = function(self) self:_Hide() self.texture:Hide() end
  f.incHeal.texture:Hide()

  f.ressIcon = CreateFrame("Frame", nil, f.hp.bar)
  f.ressIcon.texture = f.ressIcon:CreateTexture(nil,"BACKGROUND")

  f.leaderIcon = CreateFrame("Frame", nil, f.hp.bar)
  f.leaderIcon.texture = f.leaderIcon:CreateTexture(nil,"BACKGROUND")

  f.lootIcon = CreateFrame("Frame",nil, f.hp.bar)
  f.lootIcon.texture = f.lootIcon:CreateTexture(nil,"BACKGROUND")

  f.pvpIcon = CreateFrame("Frame", nil, f.hp.bar)
  f.pvpIcon.texture = f.pvpIcon:CreateTexture(nil,"BACKGROUND")

  f.raidIcon = CreateFrame("Frame", nil, f.hp.bar)
  f.raidIcon.texture = f.raidIcon:CreateTexture(nil,"ARTWORK")

  f.restIcon = CreateFrame("Frame", nil, f.hp.bar)
  f.restIcon.texture = f.restIcon:CreateTexture(nil, "BACKGROUND")

  f.happinessIcon = CreateFrame("Frame", nil, f.hp.bar)
  f.happinessIcon.texture = f.happinessIcon:CreateTexture(nil, "BACKGROUND")

  f.portrait = CreateFrame("Frame", "pfPortrait" .. f.label .. f.id, f)
  f.portrait.tex = f.portrait:CreateTexture("pfPortraitTexture" .. f.label .. f.id, "OVERLAY")
  f.portrait.model = CreateFrame("PlayerModel", "pfPortraitModel" .. f.label .. f.id, f.portrait)
  -- a model that drops its model on hide reloads it from disk on every show
  f.portrait.model:SetKeepModelOnHide(true)
  f.feedbackText = f:CreateFontString("pfHitIndicator" .. f.label .. f.id, "OVERLAY", "NumberFontNormalHuge")

  -- Fade the combat feedback text in, hold it, and fade it out -- the timing
  -- of CombatFeedback_OnUpdate -- then hide it.
  f.feedback = f.feedbackText:CreateAnimationGroup()
  local fadein = f.feedback:CreateAnimation("Alpha")
  fadein:SetOrder(1)
  fadein:SetDuration(COMBATFEEDBACK_FADEINTIME)
  fadein:SetToAlpha(1)
  local fadeout = f.feedback:CreateAnimation("Alpha")
  fadeout:SetOrder(2)
  fadeout:SetStartDelay(COMBATFEEDBACK_HOLDTIME)
  fadeout:SetDuration(COMBATFEEDBACK_FADEOUTTIME)
  fadeout:SetFromAlpha(1)
  fadeout:SetToAlpha(0)
  f.feedback:SetScript("OnFinished", function() f.feedbackText:Hide() end)

  if f.label == "raid" and mod(f.id, 5) == 1 then
    local group = math.ceil(f.id/5)
    f.group = f.group or f.hp.bar:CreateFontString("Status", "OVERLAY", "GameFontNormalSmall")
    f.group:SetFont(pfUI.font_unit, 8, "OUTLINE")
    f.group:SetTextColor(1,1,1,.8)
    f.group:SetHeight(16)
    f.group:SetText(GROUP .. " " .. group)
    f.group:Hide()
  end

  f:Hide()
  f:UpdateConfig()
  f:UpdateFrameSize()
  f:EnableScripts()
  f:EnableEvents()

  if f.config.visible == "1" then
    pfUI.uf:RefreshUnit(f, "all")
    f:EnableScripts()
    f:EnableEvents()
    f:UpdateFrameSize()
  else
    f:UnregisterAllEvents()
    -- that dropped the unit filters along with the registrations, so the
    -- caches have to go too or the next UpdateVisibility believes they are
    -- still set
    f.eventunit, f.chainkey, f.sightkey = nil, nil, nil
    f:Hide()
  end

  f:SetAttribute("unit", f.label .. f.id)

  if preview then
    f:EnableMouse(false)
    return f
  end

  -- register frame for clique
  _G.ClickCastFrames = ClickCastFrames or {}
  ClickCastFrames[f] = true

  table.insert(pfUI.uf.frames, f)
  return f
end

-- animates a health or power bar to its new value, or sets it at once
local function SetBarValue(bar, value)
  if C.unitframes.animatebars == "1" then
    bar:SetSmoothedValue(value)
  else
    bar:ResetSmoothedValue(value)
  end
end

function pfUI.uf:RefreshNoLosIndicator(unit, unitstr)
    if not unit.config.los_ind then
        if unit.hp.bar.noLosIndicator then
            unit.hp.bar.noLosIndicator:Hide()
        end
        return true -- not checking, assume LOS
    end
    
    -- No LOS indicator
    unit.hp.bar.noLosIndicator = unit.hp.bar.noLosIndicator or CreateFrame("Frame", nil, unit.hp.bar)
    local indicator = unit.hp.bar.noLosIndicator
        
    local size = unit.hp.bar:GetHeight() * tonumber(unit.config.los_ind_size)
    indicator.tex = indicator.tex or indicator:CreateTexture(nil)
    indicator.tex:SetAllPoints(indicator)
    
    local pos = unit.config.los_ind_pos
    
    if pos ~= indicator.pos then
        indicator:ClearAllPoints()
        indicator:SetPoint(pos, 0, 0)
        indicator:SetBackdrop(nil)
        indicator.pos = pos
    end
    
    if size ~= indicator.size then
        indicator:SetHeight(size)
        indicator:SetWidth(size)
        indicator.size = size
    end
    
    local hasLos = UnitInLineOfSight(unitstr)
    if not hasLos then
        indicator.tex:SetTexture(pfUI.media["img:NoLos"])
        indicator.tex:SetVertexColor(0.85, 0.0, 0.0, 1.0)
        indicator.tex:Show()
          
        indicator:Show()
        indicator:SetAlpha(1)
        return false -- No LOS
    end
    
    indicator:Hide()
    return true -- has LOS
end

function pfUI.uf:RefreshHealIndicator(unit, unitstr)
    -- Are they even enabled?
    if not unit.config.heal_ind_20yd and not unit.config.heal_ind_10yd then
        if unit.hp.bar.healIndicator then
            unit.hp.bar.healIndicator:Hide()
        end
        return
    end
    
    
    if not pfUI.uf:CanAssist(unit, unitstr) or UnitIsDeadOrGhost(unitstr) then
        if unit.hp.bar.healIndicator then
            unit.hp.bar.healIndicator:Hide()
        end
        return
    end
    -- Heal indicator LOS
    unit.hp.bar.healIndicator = unit.hp.bar.healIndicator or CreateFrame("Frame", nil, unit.hp.bar)
    local indicator = unit.hp.bar.healIndicator
    
    local size = unit.hp.bar:GetHeight() * tonumber(unit.config.heal_ind_size)
    local healPos = unit.config.heal_ind_pos
    
    if healPos ~= indicator.pos then
        indicator:ClearAllPoints()
        indicator:SetPoint(healPos, 0, 0)
        indicator.pos = healPos
    end
    
    if size ~= indicator.size then
        indicator:SetHeight(size)
        indicator:SetWidth(size)
        indicator.size = size
    end
    
    local healthMissing = UnitHealthMissing(unitstr)
            
    -- 1: 20yd, 2: 10yd AOE
    indicator.type = nil
    local type20yd = 1
    local type10yd = 2
    local show10yd = unit.config.heal_ind_10yd
    local show20yd = unit.config.heal_ind_20yd
    local minHealthMissing10yd = tonumber(unit.config.heal_ind_10yd_hp)
    local minHealthMissing20yd = tonumber(unit.config.heal_ind_20yd_hp)
    local alpha = tonumber(unit.config.heal_ind_alpha)
    
    if show10yd and healthMissing >= minHealthMissing10yd and pfUI.api.UnitIn10ydRange(unitstr) then 
        indicator[type10yd] = indicator[type10yd] or CreateFrame("Frame", nil, indicator)
        subIndicator = indicator[type10yd]
        subIndicator:SetParent(indicator)
        subIndicator.tex = subIndicator.tex or subIndicator:CreateTexture(nil)
        subIndicator.tex:SetAllPoints(subIndicator)
        if size ~= subIndicator.size then
            subIndicator.tex:SetTexture(pfUI.media["img:Heal10"])
            subIndicator.tex:SetVertexColor(1.0, 1.0, 1.0, 1.0)
            subIndicator.tex:Show()
            subIndicator:ClearAllPoints()
            subIndicator:SetHeight(size)
            subIndicator:SetWidth(size)
            subIndicator:SetBackdrop(nil)
            subIndicator:SetPoint("LEFT", indicator, "LEFT", 0, 0)
            subIndicator.size = size
        end
        subIndicator:Show()
        subIndicator:SetAlpha(alpha)
        indicator:Show()
        indicator:SetAlpha(1)
    elseif indicator[type10yd] then
        indicator[type10yd]:Hide()
    end
    if show20yd and healthMissing >= minHealthMissing20yd and pfUI.api.UnitIn20ydRange(unitstr) then 
        indicator[type20yd] = indicator[type20yd] or CreateFrame("Frame", nil, indicator)
        subIndicator = indicator[type20yd]
        subIndicator:SetParent(indicator)
        subIndicator.tex = subIndicator.tex or subIndicator:CreateTexture(nil)
        subIndicator.tex:SetAllPoints(subIndicator)
        if size ~= subIndicator.size then
            subIndicator.tex:SetTexture(pfUI.media["img:Heal20"])
            subIndicator.tex:SetVertexColor(1.0, 1.0, 1.0, 1.0)
            subIndicator.tex:Show()
            subIndicator:ClearAllPoints()
            subIndicator:SetHeight(size)
            subIndicator:SetWidth(size)
            subIndicator:SetBackdrop(nil)
            subIndicator:SetPoint("LEFT", indicator, "LEFT", 0, 0)
            subIndicator.size = size
        end
        subIndicator:Show()
        subIndicator:SetAlpha(alpha)
        indicator:Show()
        indicator:SetAlpha(1)
    elseif indicator[type20yd] then
        indicator[type20yd]:Hide()
    end
end

function pfUI.uf:RefreshCharmIndicator(unit, unitstr, canAssist)
    local isRaidFrame = unit:GetRaidFrameId() > 0
    local isCharmedFriend = (isRaidFrame or not canAssist) and pfUI.api.IsUnitCharmed(unitstr)
    
    if not isCharmedFriend then
        if unit.hp.bar.mcIndicator then
            unit.hp.bar.mcIndicator:Hide()
        end
        return
    end

    unit.hp.bar.mcIndicator = unit.hp.bar.mcIndicator or CreateFrame("Frame", nil, unit.hp.bar)
    local indicator = unit.hp.bar.mcIndicator
    local indipos = unit.config.charm_ind_pos
    local size = unit.hp.bar:GetHeight() * tonumber(unit.config.charm_ind_size)
    
    indicator.tex = indicator.tex or indicator:CreateTexture(nil)
    indicator.tex:SetAllPoints(indicator)
    
    if size ~= indicator.size or indipos ~= indicator.ipos then
        indicator.tex:SetTexture(pfUI.media["img:Mindcontrol"])
        indicator.tex:SetVertexColor(0.5, 0.0, 0.0, 1)
        indicator.tex:Show()
        indicator:ClearAllPoints()
        indicator:SetHeight(size)
        indicator:SetWidth(size)
        indicator:SetPoint(indipos, 0, 0)
        indicator:SetBackdrop(nil)
        
        indicator.size = size
        indicator.ipos = indipos
    end
    
    indicator:Show()
    indicator:SetAlpha(1)
end

function pfUI.uf:RefreshUnitState(unit)
  local alpha = unit.alpha_visible
  local unlock = pfUI.unlock and pfUI.unlock:IsShown() or nil
  
  
  if not unlock then
      local unitstr = unit.label .. unit.id
      if not FrameIsConnected(unit) then
        -- offline
        alpha = unit.alpha_offline
        unit.hp.bar:SetMinMaxValues(0, 100)
        unit.power.bar:SetMinMaxValues(0, 100)
        SetBarValue(unit.hp.bar, 0)
        SetBarValue(unit.power.bar, 0)
      elseif unit.config.faderange == "1" then
        unit.isInRange = pfUI.api.UnitInRange(unitstr)
        if not unit.isInRange then
            alpha = unit.alpha_outrange
            if unit.hp.bar.healIndicator then
                unit.hp.bar.healIndicator:Hide()
            end
            if unit.hp.bar.noLosIndicator then
                unit.hp.bar.noLosIndicator:Hide()
            end
        else
            local hasLos = pfUI.uf:RefreshNoLosIndicator(unit, unitstr)
            if hasLos then
                pfUI.uf:RefreshHealIndicator(unit, unitstr)
            elseif unit.hp.bar.healIndicator then
                unit.hp.bar.healIndicator:Hide()
            end
        end
      end
  end

  -- skip if alpha is already correct
  if floor(unit:GetAlpha()*10+.5) == floor(alpha*10+.5) then return end

  -- set unitframe alpha
  unit:SetAlpha(alpha)

  -- refresh portrait alpha
  if unit.config.portrait == "bar" then
    unit.portrait:SetAlpha(pfUI_config.unitframes.portraitalpha)
  end

  -- refresh debuff indicator alpha
  local disptype = unit.config.debuff_indicator
  local indicator = unit.hp.bar.debuffindicators
  if indicator then
    indicator:SetAlpha(0)
    if ( disptype == "4" or disptype == "3" ) then
      indicator:SetAlpha(1)
    elseif disptype == "2" then
      indicator:SetAlpha(.4)
    elseif disptype == "1" then
      indicator:SetAlpha(.2)
    end
  end
end

-- the combat square and glow, where aggro shows over combat
function pfUI.uf:RefreshCombat(unit)
  local config = unit.config
  local aggro = unit.aggro and FrameHasAggro(unit)
  local combat = FrameInCombat(unit)

  if config.squareaggro == "1" and aggro then
    unit.combat.tex:SetColorTexture(1,.2,0)
    unit.combat:Show()
  elseif config.squarecombat == "1" and combat then
    unit.combat.tex:SetColorTexture(1,1,.2)
    unit.combat:Show()
  else
    unit.combat:Hide()
  end

  if config.glowaggro == "1" and aggro then
    unit.glow:SetBackdropBorderColor(1,.2,0)
    unit.glow:Show()
  elseif config.glowcombat == "1" and combat then
    unit.glow:SetBackdropBorderColor(1,1,.2)
    unit.glow:Show()
  else
    unit.glow:Hide()
  end
end

function pfUI.uf:RefreshIndicators(unit)
  if not unit.label or not unit.id then return end
  local unitstr = unit.label .. unit.id

  if unit.leaderIcon then -- Leader Icon
    unit.leaderIcon:SetShown(unit.config.leadericon == "1" and FrameIsLeader(unit))
  end

  if unit.lootIcon then -- Loot Icon
    unit.lootIcon:SetShown(unit.config.looticon ~= "0" and FrameIsLooter(unit))
  end

  if unit.pvpIcon then -- PvP Icon
    unit.pvpIcon:SetShown(unit.config.showPVP == "1" and FrameIsPVP(unit))
  end

  if unit.ressIcon then -- Resurrection Icon
    unit.ressIcon:SetShown(FrameHasResurrection(unit))
  end

  if unit.restIcon and unit:GetName() == "pfPlayer" then -- Rest Icon
    unit.restIcon:SetShown(C.unitframes.player.showRest == "1" and UnitIsUnit(unitstr, "player") and IsResting())
  end

  if unit.happinessIcon and unit:GetName() == "pfPet" then -- Happiness Icon
    local pclass = UnitClassBase("player")
    if unit.config.happinessicon == "0" or pclass ~= "HUNTER" then
      unit.happinessIcon:Hide()
    else
      if UnitIsVisible("pet") then
        local happiness = GetPetHappiness()
        if happiness == 1 then
          unit.happinessIcon.texture:SetTexture(pfUI.media["img:sad"..unit.config.happinessicon])
          unit.happinessIcon.texture:SetVertexColor(1, 0, 0, 1)
        elseif happiness == 2 then
          unit.happinessIcon.texture:SetTexture(pfUI.media["img:neutral"..unit.config.happinessicon])
          unit.happinessIcon.texture:SetVertexColor(1, 1, 0, 1)
        else
          unit.happinessIcon.texture:SetTexture(pfUI.media["img:happy"..unit.config.happinessicon])
          unit.happinessIcon.texture:SetVertexColor(0, 1, 0, 1)
        end
        unit.happinessIcon:Show()
      else
        unit.happinessIcon:Hide()
      end
    end
  end

  if unit.raidIcon then -- Raid Icon
    local raidIcon = FrameRaidIcon(unit)
    if unit.config.raidicon == "1" and raidIcon then
      SetRaidTargetIconTexture(unit.raidIcon.texture, raidIcon)
      unit.raidIcon:Show()
    else
      unit.raidIcon:Hide()
    end
  end
end

-- Druid secondary mana bar update. Reads base mana with ClassicAPI
-- UnitPower/UnitPowerMax(unit, Enum.PowerType.Mana), which return the mana
-- slot regardless of the unit's active power -- so it works while shapeshifted,
-- with no nampower/GetUnitField dependency. Shown only while off mana
-- (Cat=energy, Bear=rage); non-player frames only for druid units.
function pfUI.uf:UpdateDruidMana(unit)
  local bar = unit.druidmana
  local unitstr = unit.label .. unit.id
  if not UnitExists(unitstr) then bar:Hide() return end
  if unit.label ~= "player" then
    local cls = UnitClassBase(unitstr)
    if cls ~= "DRUID" then bar:Hide() return end
  end
  if UnitPowerType(unitstr) == Enum.PowerType.Mana then bar:Hide() return end
  local mana, maxmana = UnitPower(unitstr, Enum.PowerType.Mana), UnitPowerMax(unitstr, Enum.PowerType.Mana)
  if not maxmana or maxmana == 0 then bar:Hide() return end
  bar:SetMinMaxValues(0, maxmana)
  bar:SetValue(mana)
  if C.unitframes.druidmanatext == "1" then
    bar.text:SetText(pfUI.api.Abbreviate(mana) .. "/" .. pfUI.api.Abbreviate(maxmana))
  else
    bar.text:SetText("")
  end
  bar:Show()
end

-- the class icon sheets of the class portrait styles, both laid out by
-- CLASS_ICON_TCOORDS: pfUI's round icons and the stock character creation ones
local classicons = {
  ["classround"] = "img:classicons",
  ["classsquare"] = "Interface\\Glues\\CharacterCreate\\UI-CharacterCreate-Classes",
}

-- shows the portrait as a texture: a player's class icon with a class style,
-- the 2D portrait otherwise
local function ShowPortraitTexture(portrait, unitstr)
  local _, class = UnitClass(unitstr)
  local sheet = classicons[C.unitframes.portraitstyle]
  local coords = sheet and UnitIsPlayer(unitstr) and CLASS_ICON_TCOORDS[class]

  if coords then
    -- crop the icon's rim the way the 2D portrait is cropped
    local left, right, top, bottom = unpack(coords)
    local x, y = (right - left) * .1, (bottom - top) * .1
    portrait.tex:SetTexture(pfUI.media[sheet])
    portrait.tex:SetTexCoord(left + x, right - x, top + y, bottom - y)
  else
    portrait.tex:SetTexCoord(.1, .9, .1, .9)
    SetPortraitTexture(portrait.tex, unitstr)
  end

  portrait.tex:Show()
  portrait.model:Hide()
  portrait.model.showdrain = nil
end

-- Animated health bar colors. Each theme is a "Health Bar Color" choice,
-- stored by its id. The bar's color moves through `colors` (RRGGBB) and back
-- to the first one in `period` seconds. A second color, `spread` of a loop
-- ahead, fades in toward the far end of the bar. Bars with the same theme
-- stay in step. The color follows a smooth curve through `colors` at an even
-- speed. Colors of one lightness keep the bar from going brighter and darker
-- as it changes.
pfUI.uf.colorthemes = {
  -- 12 hues at OKLCH lightness 0.72, each as saturated as sRGB allows
  { id = "rainbow", name = "Rainbow", period = 6, spread = 67 / 360,
    colors = { "ff7362", "f08503", "ca9e01", "9ab201", "01c556", "05bfa6",
               "01b9ce", "01b0fe", "809fff", "b489ff", "ff3efb", "ff67a2" } },
}

do
  local themes = {}
  for _, theme in ipairs(pfUI.uf.colorthemes) do
    themes[theme.id] = theme
  end

  -- OKLab: two colors that are the same distance apart look the same
  -- amount different, and a curve through it has no muddy middles
  local function ToOKLab(hex)
    local color = CreateColorFromRGBHexString(hex)
    local function linear(c)
      return c <= 0.04045 and c / 12.92 or ((c + 0.055) / 1.055) ^ 2.4
    end
    local r, g, b = linear(color.r), linear(color.g), linear(color.b)
    local l = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b) ^ (1 / 3)
    local m = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b) ^ (1 / 3)
    local s = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b) ^ (1 / 3)
    return 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
           1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
           0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
  end

  local function FromOKLab(L, a, b)
    local l = (L + 0.3963377774 * a + 0.2158037573 * b) ^ 3
    local m = (L - 0.1055613458 * a - 0.0638541728 * b) ^ 3
    local s = (L - 0.0894841775 * a - 1.2914855480 * b) ^ 3
    local function encode(c)
      c = Clamp(c, 0, 1)
      return c <= 0.0031308 and c * 12.92 or 1.055 * c ^ (1 / 2.4) - 0.055
    end
    return CreateColor(
      encode( 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
      encode(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
      encode(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s), 1)
  end

  local STEPS = 48 -- straight steps in a loop; a group holds 99 orders

  -- The steps of a theme's loop, made once: points on a closed Catmull-Rom
  -- curve through the colors in OKLab, each step timed by how far the color
  -- moves, so the color changes at an even speed with no corners.
  local function GetSteps(theme)
    if theme.steps then return theme.steps end

    local count = #theme.colors
    local curves = {}
    for i = 1, 3 do
      curves[i] = C_CurveUtil.CreateCurve()
      curves[i]:SetType(Enum.LuaCurveType.Cubic)
    end
    -- the colors at 0 to count-1, and the ones around the ends at -1, count
    -- and count+1, so the curve closes smoothly
    for x = -1, count + 1 do
      local L, a, b = ToOKLab(theme.colors[(x + count) % count + 1])
      curves[1]:AddPoint(x, L)
      curves[2]:AddPoint(x, a)
      curves[3]:AddPoint(x, b)
    end

    local points, distances, total = {}, {}, 0
    for i = 0, STEPS do
      local x = count * i / STEPS
      points[i] = { curves[1]:Evaluate(x), curves[2]:Evaluate(x), curves[3]:Evaluate(x) }
      if i > 0 then
        local p, q = points[i - 1], points[i]
        distances[i] = math.sqrt((q[1] - p[1]) ^ 2 + (q[2] - p[2]) ^ 2 + (q[3] - p[3]) ^ 2)
        total = total + distances[i]
      end
    end

    theme.steps = {}
    for i = 1, STEPS do
      theme.steps[i] = {
        from = FromOKLab(unpack(points[i - 1])),
        to = FromOKLab(unpack(points[i])),
        duration = total > 0 and theme.period * distances[i] / total or theme.period / STEPS,
      }
    end
    return theme.steps
  end

  -- fills a group with a loop of VertexColor animations through the steps
  local function BuildLoop(group, theme)
    group:RemoveAnimations()
    for i, data in ipairs(GetSteps(theme)) do
      local step = group:CreateAnimation("VertexColor")
      step:SetOrder(i)
      step:SetDuration(data.duration)
      step:SetStartColor(data.from)
      step:SetEndColor(data.to)
    end
    group:SetLooping("REPEAT")
    -- a throttled group steps 30 times a second, which shows on a slow fade
    group:SetIgnoreFramerateThrottle(true)
  end

  -- plays both loops at the position that the clock gives, so that all bars
  -- of a theme show the same colors
  local function Sync(state)
    local theme = state.theme
    local now = GetTime()
    state.fill:Restart(false, now % theme.period)
    state.second:Restart(false, (now + theme.spread * theme.period) % theme.period)
  end

  -- the second color is clear where the bar starts to fill and full at
  -- the far end of the bar
  local function UpdateFade(bar, state)
    local vertical = bar:GetOrientation() == "VERTICAL"
    local edge = vertical ~= (bar:GetReverseFill() and true or false) and 1 or 0
    local length = vertical and bar:GetHeight() or bar:GetWidth()
    if state.edge == edge and state.vertical == vertical and state.length == length then return end
    state.edge, state.vertical, state.length = edge, vertical, length

    state.clip:ClearAlphaGradient()
    state.clip:SetAlphaGradient(edge, vertical and CreateVector2D(0, length) or CreateVector2D(length, 0))
  end

  -- The second color is a copy of the bar texture over the fill. The
  -- texture covers the whole bar, and the frame around it cuts it to the
  -- fill, so it has the same pixels as the fill.
  local function CreateState(bar)
    local fill = bar:GetStatusBarTexture()
    local state = { fill = fill:CreateAnimationGroup() }

    state.clip = CreateFrame("Frame", nil, bar)
    state.clip:SetFrameLevel(bar:GetFrameLevel())
    state.clip:SetClipsChildren(true)
    state.clip:SetAllPoints(fill)

    state.tex = state.clip:CreateTexture(nil, "ARTWORK")
    state.tex:SetAllPoints(bar)
    state.second = state.tex:CreateAnimationGroup()

    bar:HookScript("OnSizeChanged", function()
      if state.theme then UpdateFade(bar, state) end
    end)
    bar:HookScript("OnShow", function()
      if state.theme then Sync(state) end
    end)

    return state
  end

  -- Gives a status bar the theme with this id, or no theme for an id that
  -- is not one. Without a theme, the bar keeps its last color until the
  -- next SetStatusBarColor. Returns whether the bar has a theme.
  function pfUI.uf:SetColorTheme(bar, id)
    local theme = themes[id]
    local state = bar.colortheme
    if not state then
      if not theme then return false end
      state = CreateState(bar)
      bar.colortheme = state
    end

    if not theme then
      if state.theme then
        state.theme = nil
        state.fill:Stop()
        state.second:Stop()
        state.clip:Hide()
      end
      return false
    end

    -- the bar texture and the fill direction can change with the config
    state.tex:SetTexture(bar:GetStatusBarTexture():GetTexture())
    UpdateFade(bar, state)

    if state.theme ~= theme then
      state.theme = theme
      BuildLoop(state.fill, theme)
      BuildLoop(state.second, theme)
      state.clip:Show()
      Sync(state)
    end
    return true
  end
end

function pfUI.uf:RefreshUnit(unit, component)
  -- break early on misconfigured UF's
  if not unit.label then return end
  if not unit.hp then return end
  if not unit.power then return end
  if not unit.id then unit.id = "" end
  component = component or ""

  -- hide unused and invalid frames
  unit:UpdateVisibility()

  -- return on invisible unit frames
  if not unit:IsShown() and not unit.visible then return end

  -- create required fields
  local unitstr = unit.label..unit.id
  local rawborder, default_border = GetBorderSize("unitframes")

  -- save current values
  unit.namecache = UnitName(unitstr)

  -- a full refresh can mean someone else behind the same token
  if component == "all" and unit.castbar and unit.castbar.unit then
    unit.castbar:Refresh()
  end

  -- buffs
  if unit.buffs and ( component == "all" or component == "aura" ) then
    FillAuraBlock(unit, unit.buffs, "HELPFUL", unit.config.bufflimit)
  end

  -- debuffs
  if unit.debuffs and ( component == "all" or component == "aura" ) then
    -- selfdebuff narrows to player-cast harmful auras via the PLAYER filter.
    -- Player-frame debuffs aren't gated on it (it'd hide most party-applied
    -- effects on you).
    local filter = (unit.label ~= "player" and unit.config.selfdebuff == "1") and "HARMFUL|PLAYER" or "HARMFUL"
    FillAuraBlock(unit, unit.debuffs, filter, unit.config.debufflimit)
  end

  -- timers start after the layout so each cooldown text is sized to its icon
  if component == "all" or component == "aura" then
    LayoutAuras(unit, unitstr)
    StartAuraTimers(unit.buffs)
    StartAuraTimers(unit.debuffs)
    pfUI.events:TriggerEvent("unitframe:auras", unit)
  elseif component == "auratime" then
    RetimeAuras(unit, unit.buffs)
    RetimeAuras(unit, unit.debuffs)
  end

  -- indicators
  if component == "all" or component == "aura" then
    if not unit.dispellable and unit.config.debuff_indicator ~= "0" then
      unit.dispellable = pfUI.uf:SetupDebuffFilter((unit.config.debuff_ind_class == "0" and true or nil))
    elseif not unit.dispellable then
      unit.dispellable = {}
    end
    
    local canAssist = pfUI.uf:CanAssist(unit, unitstr)
    if canAssist and table.getn(unit.dispellable) > 0 then
        
      unit.hp.bar.debuffindicators = unit.hp.bar.debuffindicators or CreateFrame("Frame", nil, unit.hp.bar)

      -- 0 = OFF, 1 = Legacy, 2 = Glow, 3 = Square, 4 = Icons
      local disptype = unit.config.debuff_indicator
      local indicator = unit.hp.bar.debuffindicators
      local indipos = unit.config.debuff_ind_pos
      local count = 0
      local size

      if disptype == "4" or disptype == "3" then
        size = unit.hp.bar:GetUnscaledHeight() * tonumber(unit.config.debuff_ind_size)
        if size ~= indicator.size or disptype ~= indicator.disp or indipos ~= indicator.ipos then
          indicator:ClearAllPoints()
          indicator:SetPoint(indipos, 0, 0)
          indicator:SetSize(size, size)
          indicator.size = size
          indicator.disp = disptype
          indicator.ipos  = indipos
        end
      elseif disptype == "2" or disptype == "1" then
        size = "FULL"
        if size ~= indicator.size or disptype ~= indicator.disp or indipos ~= indicator.ipos then
          indicator:ClearAllPoints()
          indicator:SetAllPoints(unit.hp.bar)
          indicator.size = size
          indicator.disp = disptype
          indicator.ipos = indipos
        end
      end

      -- Scan the 16 harmful slots once into a reusable set, instead of
      -- re-scanning all 16 for every dispellable type below. Reused across
      -- frames (populated and consumed within this single RefreshUnit call).
      local present = pfUI.uf.dispelPresent or {}
      pfUI.uf.dispelPresent = present
      for k in pairs(present) do present[k] = nil end
      local n = ScanFrameAuras(unit, "HARMFUL", auraSlots)
      for i=1,n do
        local name, _, _, dispelType = FrameAura(unit, auraSlots[i])
        if name and dispelType and dispelType ~= "" then present[dispelType] = true end
      end

      for _, debuff in pairs(unit.dispellable) do
        indicator[debuff] = indicator[debuff] or CreateFrame("Frame", nil, indicator)
        indicator[debuff]:SetParent(indicator)
        indicator[debuff].tex = indicator[debuff].tex or indicator[debuff]:CreateTexture(nil)
        indicator[debuff].tex:SetAllPoints(indicator[debuff])

        if indicator.size ~= indicator[debuff].size or disptype ~= indicator[debuff].disp then
          local dispelColor = GetDispelColor(debuff)
          if disptype == "4" then
            indicator[debuff].tex:SetTexture(pfUI.media["img:"..debuff])
            indicator[debuff].tex:SetVertexColor(dispelColor:GetRGBA())
            indicator[debuff].tex:Show()
            indicator[debuff]:ClearAllPoints()
            indicator[debuff]:SetSize(size, size)
            indicator[debuff]:SetBackdrop(nil)
          elseif disptype == "3" then
            indicator[debuff].tex:SetColorTexture(dispelColor:GetRGBA())
            indicator[debuff].tex:SetVertexColor(1,1,1,1)
            indicator[debuff].tex:Show()
            indicator[debuff]:ClearAllPoints()
            indicator[debuff]:SetSize(size, size)
            indicator[debuff]:SetBackdrop(nil)
          elseif disptype == "2" then
            indicator[debuff].tex:Hide()
            indicator[debuff]:SetAllPoints(unit.hp.bar)
            indicator[debuff]:SetBackdrop(glow)
            indicator[debuff]:SetBackdropBorderColor(dispelColor:GetRGBA())
          elseif disptype == "1" then
            indicator[debuff].tex:SetColorTexture(dispelColor:GetRGBA())
            indicator[debuff].tex:SetVertexColor(1,1,1,1)
            indicator[debuff].tex:Show()
            indicator[debuff]:SetAllPoints(unit.hp.bar)
            indicator[debuff]:SetBackdrop(nil)
          end

          indicator[debuff].size = indicator.size
          indicator[debuff].disp = indicator.disp
        end
        indicator[debuff].visible = present[debuff]

        if indicator[debuff].visible then
          indicator[debuff]:Show()
          indicator:Show()
          indicator:SetAlpha(0)
          if disptype == "4" or disptype == "3" then
            indicator:SetAlpha(1)
          elseif disptype == "2" then
            indicator:SetAlpha(.4)
          elseif disptype == "1" then
            indicator:SetAlpha(.2)
          end

          if disptype == "4" or disptype == "3" then
            indicator[debuff]:SetPoint("LEFT", indicator, "LEFT", count*(size+1), 0)
            count = count + 1
          end
        else
          indicator[debuff]:Hide()
        end
      end

      if disptype == "4" or disptype == "3" then
        indicator:SetWidth(count*(size+1))
      end
    elseif unit.hp.bar.debuffindicators then
      unit.hp.bar.debuffindicators:Hide()
    end
    
    if unit.config.charm_ind then
      pfUI.uf:RefreshCharmIndicator(unit, unitstr, canAssist)
    elseif unit.hp.bar.mcIndicator then
      unit.hp.bar.mcIndicator:Hide()
    end
  end

  -- buff indicators carry timers and stacks, so a re-time redraws them too
  if component == "all" or component == "aura" or component == "auratime" then
    if not unit.indicators and unit.config.buff_indicator == "1" then
      unit.indicators = pfUI.uf:SetupBuffIndicators(unit.config)
    elseif not unit.indicators then
      unit.indicators = {}
    end

    if not unit.indicator_custom and unit.config.buff_indicator == "1" then
      unit.indicator_custom = {}
      for _, v in pairs({strsplit("#", unit.config.custom_indicator)}) do
        if v ~= "" then table.insert(unit.indicator_custom, v:lower()) end
      end
    elseif not unit.indicator_custom then
      unit.indicator_custom = {}
    end

    local pos = 1
    if table.getn(unit.indicators) > 0 then
      local n = ScanFrameAuras(unit, "HELPFUL", auraSlots)
      for i=1,n do
        local name, icon, count, _, duration, expirationTime = FrameAura(unit, auraSlots[i])
        if not name then break end
        local timeleft = expirationTime > 0 and (expirationTime - GetTime()) or nil

        for _, filter in pairs(unit.indicators) do
          if filter.icon == icon and filter.name == name then
            if filter.predict then
              local start, duration, prediction = libpredict:GetHotDuration(unitstr, filter.predict)
              pfUI.uf:AddIcon(unit, pos, icon, timeleft or prediction, count, tonumber(start), tonumber(duration))
            else
              pfUI.uf:AddIcon(unit, pos, icon, timeleft, count, GetAuraTimer(duration, expirationTime))
            end
            pos = pos + 1
            break
          end
        end
      end
    end

    if table.getn(unit.indicator_custom) > 0 then
      local n = ScanFrameAuras(unit, "HELPFUL", auraSlots)
      for i=1,n do
        local name, icon, count, _, duration, expirationTime = FrameAura(unit, auraSlots[i])
        if not name then break end
        local timeleft = expirationTime > 0 and (expirationTime - GetTime()) or nil
        local lowerName = name:lower()
        for _, filter in pairs(unit.indicator_custom) do
          if filter == lowerName then
            pfUI.uf:AddIcon(unit, pos, icon, timeleft, count, GetAuraTimer(duration, expirationTime))
            pos = pos + 1
            break
          end
        end
      end

      local debuffFilter = unit.config.selfdebuff == "1" and "HARMFUL|PLAYER" or "HARMFUL"
      n = ScanFrameAuras(unit, debuffFilter, auraSlots)
      for i=1,n do -- scan for custom debuffs
        local name, icon, count, _, duration, expirationTime = FrameAura(unit, auraSlots[i])
        if name then
          local timeleft = expirationTime > 0 and (expirationTime - GetTime()) or nil
          for _, filter in pairs(unit.indicator_custom) do
            if filter == name:lower() then
              pfUI.uf:AddIcon(unit, pos, icon, timeleft, count, GetAuraTimer(duration, expirationTime))
              pos = pos + 1
              break
            end
          end
        end
      end
    end

    -- hide unused icon slots
    for pos=pos, 6 do pfUI.uf:HideIcon(unit, pos) end
  end

  -- portrait
  if unit.portrait and ( component == "all" or component == "portrait" ) then
    if C.unitframes.portraitstyle ~= "3d" then
      ShowPortraitTexture(unit.portrait, unitstr)
    elseif not UnitIsVisible(unitstr) or not FrameIsConnected(unit) then
      unit.portrait.model.showdrain = nil
      if unit.config.portrait == "bar" then
        unit.portrait.tex:Hide()
        unit.portrait.model:Hide()
      elseif C.unitframes.portraittexture == "1" then
        ShowPortraitTexture(unit.portrait, unitstr)
      else
        unit.portrait.tex:Hide()
        unit.portrait.model:Show()
        unit.portrait.model:SetModelScale(4.25)
        unit.portrait.model:SetPosition(0, 0, -1)
        unit.portrait.model:SetModel("Interface\\Buttons\\talktomequestionmark.mdx")
        -- the unit is off the model: it loads again once in sight
        unit.portrait.model.guid = nil
      end
    else
      if unit.config.portrait == "bar" then
        unit.portrait:SetAlpha(C.unitframes.portraitalpha)
      else
        unit.portrait:SetAlpha(1)
      end
      -- Showing a hidden model draws the one it kept (~40 ms), and this often
      -- runs in the frame where the client creates the unit that came into
      -- sight (150-500 ms of its own): the flush shows the model on a later
      -- frame, within its one-model budget, and the texture stays until then.
      local model = unit.portrait.model
      if model:IsShown() then
        unit.portrait.tex:Hide()
      elseif not model.showdrain then
        model.showdrain = drains
      end

      -- A model loads only for another unit, or after UNIT_PORTRAIT_UPDATE or
      -- UNIT_MODEL_CHANGED (a shapeshift, a mount), which bring "portrait".
      -- Checking for a change by loading the unit into a second model read it
      -- from disk on every full refresh.
      if component == "portrait" or model.guid ~= UnitGUID(unitstr) then
        model.update = unitstr
      end
      if model.update or model.showdrain then pfUI.uf:QueueUpdate(unit) end
    end
  end

  -- a new unit brings its own icons and combat state
  if component == "all" then
    pfUI.uf:RefreshIndicators(unit)
    pfUI.uf:RefreshCombat(unit)
  end

  -- base frame
  if component == "all" or component == "base" then
    -- Unit HP/MP with Nampower Integration
    local hp, hpmax, power, powermax, powerType = FrameStats(unit)
    
    -- Store original values for color calculations (before invert_healthbar modifies hp)
    local hp_orig, hpmax_orig = hp, hpmax

    if unit.config.invert_healthbar == "1" then
      hp = hpmax - hp
    end

    unit.hp.bar:SetMinMaxValues(0, hpmax)
    SetBarValue(unit.hp.bar, hp)

    unit.power.bar:SetMinMaxValues(0, powermax)
    SetBarValue(unit.power.bar, power)

    -- Hide power bar text for NPCs without real power (power == 0)
    local isNPC = not UnitIsPlayer(unitstr) and not UnitPlayerControlled(unitstr)
    local npcNoPower = isNPC and (not power or power == 0)

    -- set healthbar color
    local custom_active = nil
    local customfullhp = unit.config.defcolor == "0" and unit.config.customfullhp or C.unitframes.customfullhp
    local customcolor = unit.config.defcolor == "0" and unit.config.customcolor or C.unitframes.customcolor
    local customfade = unit.config.defcolor == "0" and unit.config.customfade or C.unitframes.customfade
    local custom = unit.config.defcolor == "0" and unit.config.custom or C.unitframes.custom

    local r, g, b, a = .2, .2, .2, 1
    -- O(1) optimization: use cached hp/hpmax instead of UnitHealth()/UnitHealthMax() API calls
    if customfullhp == "1" and hp_orig == hpmax_orig then
      r, g, b, a = GetStringColor(customcolor)
      custom_active = true
    elseif custom == "0" then
      if UnitIsPlayer(unitstr) then
        _, r, g, b = GetUnitColor(unitstr)
      elseif unit.label == "pet" then
        local happiness = GetPetHappiness()
        if happiness == 1 then
          r, g, b = 1, 0, 0
        elseif happiness == 2 then
          r, g, b = 1, 1, 0
        else
          r, g, b = 0, 1, 0
        end
      else
        local color = UnitReactionColor[UnitReaction(unitstr, "player")]
        if color then r, g, b = color.r, color.g, color.b end
      end
    elseif custom == "1"  then
      r, g, b, a = GetStringColor(customcolor)
      custom_active = true
    elseif custom == "2" then
      -- O(1) optimization: use cached hp/hpmax instead of UnitHealth()/UnitHealthMax() API calls
      if hpmax_orig > 0 then
        r, g, b = GetColorGradient(hp_orig / hpmax_orig)
      else
        r, g, b = 0, 0, 0
      end
    end

    if C.unitframes.pastel == "1" and not custom_active then
      r, g, b = (r + .5) * .5, (g + .5) * .5, (b + .5) * .5
    end

    if customfade == "1" then
      -- fade custom color into default color
      -- O(1) optimization: use cached hp/hpmax instead of UnitHealth()/UnitHealthMax() API calls
      local perc = hpmax_orig > 0 and (hp_orig / hpmax_orig) or 0
      local cr, cg, cb, ca = GetStringColor(customcolor)

      r = (cr*perc) + (r*(1-perc))
      g = (cg*perc) + (g*(1-perc))
      b = (cb*perc) + (b*(1-perc))
    end

    -- a tapped unit keeps its grey bar
    local tapped = UnitIsTapped(unitstr) and not UnitIsTappedByPlayer(unitstr)
    local theme = not custom_active and not tapped and custom
    if not pfUI.uf:SetColorTheme(unit.hp.bar, theme) then
      unit.hp.bar:SetStatusBarColor(r, g, b, a)
    end

    -- set powerbar color
    local mana = unit.config.defcolor == "0" and unit.config.manacolor or C.unitframes.manacolor
    local rage = unit.config.defcolor == "0" and unit.config.ragecolor or C.unitframes.ragecolor
    local energy = unit.config.defcolor == "0" and unit.config.energycolor or C.unitframes.energycolor
    local focus = unit.config.defcolor == "0" and unit.config.focuscolor or C.unitframes.focuscolor

    local r, g, b, a = .5, .5, .5, 1
    local utype = UnitPowerType(unitstr)
    if utype == Enum.PowerType.Mana then
      r, g, b, a = GetStringColor(mana)
    elseif utype == Enum.PowerType.Rage then
      r, g, b, a = GetStringColor(rage)
    elseif utype == Enum.PowerType.Focus then
      r, g, b, a = GetStringColor(focus)
    elseif utype == Enum.PowerType.Energy then
      r, g, b, a = GetStringColor(energy)
    end

    unit.power.bar:SetStatusBarColor(r, g, b, a)

    if UnitName(unitstr) then
      unit.hpLeftText:SetText(pfUI.uf:GetStatusValue(unit, "hpleft"))
      unit.hpCenterText:SetText(pfUI.uf:GetStatusValue(unit, "hpcenter"))
      unit.hpRightText:SetText(pfUI.uf:GetStatusValue(unit, "hpright"))

      -- Hide power text for NPCs without a real power system
      local cfgLeft = unit.config.txtpowerleft
      local cfgCenter = unit.config.txtpowercenter
      local cfgRight = unit.config.txtpowerright
      if npcNoPower and cfgLeft and strfind(cfgLeft, "power") then
        unit.powerLeftText:SetText("")
      else
        unit.powerLeftText:SetText(pfUI.uf:GetStatusValue(unit, "powerleft"))
      end
      if npcNoPower and cfgCenter and strfind(cfgCenter, "power") then
        unit.powerCenterText:SetText("")
      else
        unit.powerCenterText:SetText(pfUI.uf:GetStatusValue(unit, "powercenter"))
      end
      if npcNoPower and cfgRight and strfind(cfgRight, "power") then
        unit.powerRightText:SetText("")
      else
        unit.powerRightText:SetText(pfUI.uf:GetStatusValue(unit, "powerright"))
      end

      if UnitIsTapped(unitstr) and not UnitIsTappedByPlayer(unitstr) then
        unit.hp.bar:SetStatusBarColor(.5,.5,.5,.5)
      end
    end

    if unit.druidmana then pfUI.uf:UpdateDruidMana(unit) end

    pfUI.uf:RefreshIncomingHeal(unit)
    pfUI.uf:RefreshUnitState(unit)
  end
end

local modifiers = {
  [""] = "",
  ["alt"] = "_alt",
  ["ctrl"] = "_ctrl",
  ["shift"] = "_shift",
}

function pfUI.uf:EnableClickCast()
  if self.config.clickcast ~= "1" then return end
  for bid = 1, 5 do -- LeftButton, RightButton, MiddleButton, Button4, Button5
    for modifier, mconf in pairs(modifiers) do
      local bconf = bid == 1 and "" or bid
      local action = pfUI_config.unitframes["clickcast"..bconf..mconf]
      if action and action ~= "" then
        local prefix = modifier ~= "" and (modifier .. "-") or ""
        local low = action:lower()
        if low == "menu" then
          self:SetAttribute(prefix .. "type" .. bid, "menu")
        elseif low == "target" then
          self:SetAttribute(prefix .. "type" .. bid, "target")
        elseif low == "focus" then
          self:SetAttribute(prefix .. "type" .. bid, "focus")
        elseif low:find("^macro:") then
          self:SetAttribute(prefix .. "type" .. bid, "macro")
          self:SetAttribute(prefix .. "macro" .. bid, action:sub(7):gsub("^%s+", ""))
        elseif action:find("^/") then
          self:SetAttribute(prefix .. "type" .. bid, "macro")
          self:SetAttribute(prefix .. "macrotext" .. bid, action)
        else
          self:SetAttribute(prefix .. "type" .. bid, "spell")
          self:SetAttribute(prefix .. "spell" .. bid, action)
        end
      end
    end
  end
end

function pfUI.uf:AddIcon(frame, pos, icon, timeleft, stacks, start, duration)
  local showstacks = frame.config.indicator_stacks == "1" and true or nil
  local position = frame.config.indicator_pos or "TOPLEFT"
  local iconsize = tonumber(frame.config.indicator_size)
  local spacing = tonumber(frame.config.indicator_spacing)
  local config = frame.config

  if not frame.hp then return end
  local frame = frame.hp.bar
  if pos > 6 or pos > ceil(frame:GetUnscaledWidth() / iconsize) then return end

  frame.icon = frame.icon or CreateFrame("Frame", nil, frame)

  if not frame.icon[pos] then
    frame.icon[pos] = CreateFrame("Frame", nil, frame.icon)
    frame.icon[pos]:SetParent(frame)
    frame.icon[pos].tex = frame.icon[pos]:CreateTexture(nil, "OVERLAY")
    frame.icon[pos].tex:SetAllPoints(frame.icon[pos])
    frame.icon[pos].tex:SetTexCoord(.08, .92, .08, .92)
    frame.icon[pos].stacks = frame.icon[pos]:CreateFontString(nil, "OVERLAY")
    frame.icon[pos].stacks:SetPoint("BOTTOMRIGHT", 0, 0)
    frame.icon[pos].stacks:SetJustifyH("RIGHT")
    frame.icon[pos].stacks:SetJustifyV("BOTTOM")

    frame.icon[pos].cd = CreateCooldown(frame.icon[pos], "aura", config, "indicator_timers")
    frame.icon[pos].cd:SetFrameLevel(48)
  end

  -- update icon configuration
  if frame.icon[pos].iconsize ~= iconsize or frame.icon[pos].spacing ~= spacing then
    frame.icon[pos]:SetSize(iconsize, iconsize)
    frame.icon[pos]:SetPoint("TOPLEFT", frame.icon, "TOPLEFT", (pos-1)*(iconsize + spacing), 0)
    frame.icon[pos].stacks:SetFont(pfUI.font_unit, math.max(iconsize/3, 10), "OUTLINE")
    frame.icon[pos].iconsize = iconsize
    frame.icon[pos].spacing = spacing
  end

  -- update icon
  if frame.icon[pos].icon ~= icon then
    frame.icon[pos].tex:SetTexture(icon)
    frame.icon[pos].icon = icon
  end

  -- start the timer from the aura's duration, or from its time left alone
  -- when a prediction has no duration; icons this small have no room for it
  if iconsize > 9 and duration and duration > 0 then
    CooldownFrame_SetTimer(frame.icon[pos].cd, start, duration, 1)
  elseif iconsize > 9 and timeleft and timeleft > 0 then
    SetCooldownTimeLeft(frame.icon[pos].cd, timeleft)
  else
    CooldownFrame_SetTimer(frame.icon[pos].cd, GetTime(), 0, 1)
  end

  -- show stacks if config is set
  if showstacks and stacks and stacks > 1 and iconsize > 9 then
    frame.icon[pos].stacks:SetText(stacks)
  else
    frame.icon[pos].stacks:SetText("")
  end

  -- update parent icon size
  if frame.icon.iconsize ~= iconsize then
    frame.icon:SetHeight(iconsize)
    frame.icon.iconsize = iconsize
  end

  -- update parent position
  if frame.icon.position ~= position then
    frame.icon:ClearAllPoints()
    frame.icon:SetPoint(position, frame, position, 0, 0)
    frame.icon.position = position
  end

  frame.icon[pos]:Show()
  frame.icon:SetWidth((pos-1)*(iconsize+spacing)+iconsize)
end

function pfUI.uf:HideIcon(frame, pos)
  if not frame or not frame.hp or not frame.hp.bar then return end

  local frame = frame.hp.bar
  if frame.icon and frame.icon[pos] then
    frame.icon[pos]:Hide()
  end
end

function pfUI.uf:SetupDebuffFilter(allclasses)
  local myclass = UnitClassBase("player")
  local debuffs = {}

  if myclass == "PALADIN" or myclass == "PRIEST" or myclass == "WARLOCK" or allclasses then
    table.insert(debuffs, "Magic")
  end

  if myclass == "DRUID" or myclass == "PALADIN" or myclass == "SHAMAN" or allclasses then
    table.insert(debuffs, "Poison")
  end

  if myclass == "PRIEST" or myclass == "PALADIN" or myclass == "SHAMAN" or allclasses then
    table.insert(debuffs, "Disease")
  end

  if myclass == "DRUID" or myclass == "MAGE" or allclasses then
    table.insert(debuffs, "Curse")
  end

  return debuffs
end

function pfUI.uf:SetupBuffIndicators(config)
  local myclass = UnitClassBase("player")
  local indicators = {}

  if config.show_buffs == "1" then -- buffs
    if myclass == "DRUID" then
      AddIndicator(indicators, 1126)   -- Mark of the Wild
      AddIndicator(indicators, 21849)  -- Gift of the Wild
      AddIndicator(indicators, 467)    -- Thorns
    end

    if myclass == "PRIEST" then
      AddIndicator(indicators, 1243)   -- Power Word: Fortitude
      AddIndicator(indicators, 21562)  -- Prayer of Fortitude
      AddIndicator(indicators, 6386)   -- Divine Spirit
      AddIndicator(indicators, 27681)  -- Prayer of Spirit
      AddIndicator(indicators, 976)    -- Shadow Protection
      AddIndicator(indicators, 27683)  -- Prayer of Shadow Protection
      AddIndicator(indicators, 6346)   -- Fear Ward
    end

    if myclass == "PALADIN" then
      AddIndicator(indicators, 1038)   -- Blessing of Salvation
      AddIndicator(indicators, 25895)  -- Greater Blessing of Salvation
      AddIndicator(indicators, 19742)  -- Blessing of Wisdom
      AddIndicator(indicators, 25894)  -- Greater Blessing of Wisdom
      AddIndicator(indicators, 20204)  -- Blessing of Sanctuary
      AddIndicator(indicators, 25899)  -- Greater Blessing of Sanctuary
      AddIndicator(indicators, 20217)  -- Blessing of Kings
      AddIndicator(indicators, 25898)  -- Greater Blessing of Kings
      AddIndicator(indicators, 19740)  -- Blessing of Might
      AddIndicator(indicators, 25782)  -- Greater Blessing of Might
      AddIndicator(indicators, 19977)  -- Blessing of Light
      AddIndicator(indicators, 25890)  -- Greater Blessing of Light
      AddIndicator(indicators, 6940)   -- Hand of Sacrifice
      AddIndicator(indicators, 45801)  -- Greater Blessing of Sacrifice
      AddIndicator(indicators, 1044)   -- Hand of Freedom
      AddIndicator(indicators, 1022)   -- Hand of Protection
    end

    if myclass == "WARLOCK" then
      AddIndicator(indicators, 1167)   -- Fire Shield
      AddIndicator(indicators, 6307)   -- Blood Pact
      AddIndicator(indicators, 20707)  -- Soulstone Resurrection
      AddIndicator(indicators, 5697)   -- Unending Breath
      AddIndicator(indicators, 2970)   -- Detect Invisibility
      AddIndicator(indicators, 11743)  -- Detect Greater Invisibility
      AddIndicator(indicators, 132)    -- Detect Lesser Invisibility
      AddIndicator(indicators, 19480)  -- Paranoia
    end

    if myclass == "WARRIOR" then
      AddIndicator(indicators, 5242)   -- Battle Shout
      AddIndicator(indicators, 45580)  -- Commanding Shout
    end

    if myclass == "MAGE" then
      AddIndicator(indicators, 1459)   -- Arcane Intellect
      AddIndicator(indicators, 23028)  -- Arcane Brilliance
      AddIndicator(indicators, 604)    -- Dampen Magic
      AddIndicator(indicators, 1008)   -- Amplify Magic
    end

    if myclass == "HUNTER" then
      AddIndicator(indicators, 20043)  -- Aspect of the Wild
      AddIndicator(indicators, 13159)  -- Aspect of the Pack
    end

    if myclass == "SHAMAN" then
      AddIndicator(indicators, 45525)  -- Earth Shield
    end
  end

  if config.show_procs == "1" then -- procs
    if myclass == "SHAMAN" or config.all_procs == "1" then
      AddIndicator(indicators, 16177)  -- Ancestral Fortitude
      AddIndicator(indicators, 29202)  -- Healing Way
      -- Totemic Power is four auras, one per totem school, each with its own icon
      AddIndicator(indicators, 28824)
      AddIndicator(indicators, 28825)
      AddIndicator(indicators, 28826)
      AddIndicator(indicators, 28827)
    end

    if myclass == "PRIEST" or config.all_procs == "1" then
      AddIndicator(indicators, 14893)  -- Inspiration
    end
  end

  if config.show_hots == "1" then -- hots
    if myclass == "PRIEST" or config.all_hots == "1" then
      AddIndicator(indicators, 139, "Renew")   -- Renew
      AddIndicator(indicators, 17)             -- Power Word: Shield
    end

    if myclass == "DRUID" or config.all_hots == "1" then
      AddIndicator(indicators, 8936, "Regr")   -- Regrowth
      AddIndicator(indicators, 774, "Reju")    -- Rejuvenation
    end
  end

  if config.show_totems == "1" and myclass == "SHAMAN" then -- totems
    -- the aura each totem applies, not the cast that drops it: they share an
    -- icon but the totem's own name carries a " Totem" suffix the aura lacks
    AddIndicator(indicators, 8076)   -- Strength of Earth
    AddIndicator(indicators, 8072)   -- Stoneskin
    AddIndicator(indicators, 5677)   -- Mana Spring
    AddIndicator(indicators, 16191)  -- Mana Tide
    AddIndicator(indicators, 5672)   -- Healing Stream
    AddIndicator(indicators, 25909)  -- Tranquil Air
    AddIndicator(indicators, 8836)   -- Grace of Air
    AddIndicator(indicators, 8177)   -- Grounding Totem
    AddIndicator(indicators, 10596)  -- Nature Resistance
    AddIndicator(indicators, 8185)   -- Fire Resistance
    AddIndicator(indicators, 8182)   -- Frost Resistance
  end

  return indicators
end

local function abbrevname(t)
  return t:sub(1,1)..". "
end

function pfUI.uf:GetNameString(unitstr)
  local name = UnitName(unitstr)
  local abbrev = pfUI_config.unitframes.abbrevname == "1" or nil
  local size = 20

  -- first try to only abbreviate the first word
  if abbrev and name and strlen(name) > size then
    name = name:gsub("^(%S+) ", abbrevname)
  end

  -- abbreviate all if it still doesn't fit
  if abbrev and name and strlen(name) > size then
    name = name:gsub("(%S+) ", abbrevname)
  end

  return name
end

function pfUI.uf:GetLevelString(unitstr)
  local level = UnitLevel(unitstr)
  if level == -1 then level = "??" end

  local elite = UnitClassification(unitstr)
  if elite == "worldboss" then
    level = level .. "B"
  elseif elite == "rareelite" then
    level = level .. "R+"
  elseif elite == "elite" then
    level = level .. "+"
  elseif elite == "rare" then
    level = level .. "R"
  end

  return level
end

function pfUI.uf:GetStatusValue(unit, pos)
  if not pos or not unit then return end
  local config = unit.config["txt"..pos]
  local unitstr = unit.label .. unit.id
  local frame = unit[pos .. "Text"]

  -- as a fallback, draw the name
  if pos == "center" and not config then
    config = "unit"
  end

  -- Get stats with Nampower Integration
  local hp, hpmax, mp, mpmax, powerType = FrameStats(unit)
  local rhp, rhpmax = hp, hpmax

  -- Use libhealth for mob health estimation (overrides Nampower/Standard)
  if pfUI.libhealth and pfUI.libhealth.enabled and not unit.sample then
    rhp, rhpmax = pfUI.libhealth:GetUnitHealth(unitstr)
  end

  if config == "unit" then
    local name = unit:GetColor("unit") .. pfUI.uf:GetNameString(unitstr)
    local level = unit:GetColor("level") .. pfUI.uf:GetLevelString(unitstr)

    return level .. "  " .. name
  elseif config == "unitrev" then
    local name = unit:GetColor("unit") .. pfUI.uf:GetNameString(unitstr)
    local level = unit:GetColor("level") .. pfUI.uf:GetLevelString(unitstr)

    return name .. "  " .. level
  elseif config == "name" then
    return unit:GetColor("unit") .. pfUI.uf:GetNameString(unitstr)
  elseif config == "nameshort" then
    local length = tonumber(unit.config.txthpshortnamelen)
    return unit:GetColor("unit") .. strsub(UnitName(unitstr), 0, length)
  elseif config == "level" then
    return unit:GetColor("level") .. pfUI.uf:GetLevelString(unitstr)
  elseif config == "class" then
    if UnitIsPlayer(unitstr) then
      return unit:GetColor("class") .. (UnitClass(unitstr) or UNKNOWN)
    else
      return ""
    end
  elseif config == "ownername" then
    local owner
    if unit.label == "raidpet" then owner = "raid" .. unit.id
    elseif unit.label == "partypet" then owner = "party" .. unit.id
    elseif unit.label == "pet" then owner = "player" end
    if not (owner and UnitExists(owner)) then return "" end
    local color = ""
    if unit.config["classcolor"] == "1" and UnitIsPlayer(owner) then
      local _, r, g, b = GetUnitColor(owner)
      if C.unitframes.pastel == "1" then r, g, b = (r+.75)*.5, (g+.75)*.5, (b+.75)*.5 end
      color = rgbhex(r, g, b)
    end
    return color .. pfUI.uf:GetNameString(owner)

  -- health
  elseif config == "health" then
    return unit:GetColor("health") .. pfUI.api.Abbreviate(rhp)
  elseif config == "healthmax" then
    return unit:GetColor("health") .. pfUI.api.Abbreviate(rhpmax)
  elseif config == "healthperc" then
    return unit:GetColor("health") .. ceil(hp / hpmax * 100) .. "%"
  elseif config == "healthmiss" then
    local health = ceil(rhp - rhpmax)
    if FrameIsDead(unit) then
      return unit:GetColor("health") .. DEAD
    elseif health == 0 then
      return unit:GetColor("health") .. "0"
    else
      return unit:GetColor("health") .. pfUI.api.Abbreviate(health)
    end
  elseif config == "healthdyn" then
    if hp ~= hpmax then
      return unit:GetColor("health") .. pfUI.api.Abbreviate(rhp) .. " - " .. ceil(hp / hpmax * 100) .. "%"
    else
      return unit:GetColor("health") .. pfUI.api.Abbreviate(rhp)
    end
  elseif config == "namehealth" then
    local health = ceil(rhp - rhpmax)
    if FrameIsDead(unit) then
      return unit:GetColor("health") .. DEAD
    elseif health == 0 then
      return unit:GetColor("unit") .. pfUI.uf:GetNameString(unitstr)
    else
      return unit:GetColor("health") .. pfUI.api.Abbreviate(health)
    end
  elseif config == "namehealthbreak" then
    local health = ceil(rhp - rhpmax)
    if FrameIsDead(unit) then
      return unit:GetColor("unit") .. pfUI.uf:GetNameString(unitstr) .. "\n" .. unit:GetColor("health") .. DEAD
    elseif health == 0 then
      return unit:GetColor("unit") .. pfUI.uf:GetNameString(unitstr)
    else
      return unit:GetColor("unit") .. pfUI.uf:GetNameString(unitstr) .. "\n" .. unit:GetColor("health") .. pfUI.api.Abbreviate(-health)
    end
  elseif config == "shortnamehealth" then
    local health = ceil(rhp - rhpmax)
    if FrameIsDead(unit) then
      return unit:GetColor("health") .. DEAD
    elseif health == 0 then
      return unit:GetColor("unit") .. strsub(UnitName(unitstr), 0, 3)
    else
      return unit:GetColor("health") .. pfUI.api.Abbreviate(health)
    end
  elseif config == "healthminmax" then
    return unit:GetColor("health") .. pfUI.api.Abbreviate(rhp) .. "/" .. pfUI.api.Abbreviate(rhpmax)

  -- mana/power/focus
  elseif config == "power" then
    return unit:GetColor("power") .. pfUI.api.Abbreviate(mp)
  elseif config == "powermax" then
    return unit:GetColor("power") .. pfUI.api.Abbreviate(mpmax)
  elseif config == "powerperc" then
    local perc = mpmax > 0 and ceil(mp / mpmax * 100) or 0
    return unit:GetColor("power") .. perc .. "%"
  elseif config == "powermiss" then
    local power = ceil(mp - mpmax)
    if power == 0 then
      return unit:GetColor("power") .. "0"
    else
      return unit:GetColor("power") .. pfUI.api.Abbreviate(power)
    end
  elseif config == "powerdyn" then
    -- show percentage when only mana is less than 100%
    if mp ~= mpmax and UnitPowerType(unitstr) == Enum.PowerType.Mana then
      return unit:GetColor("power") .. pfUI.api.Abbreviate(mp) .. " - " .. ceil(mp / mpmax * 100) .. "%"
    else
      return unit:GetColor("power") .. pfUI.api.Abbreviate(mp)
    end
  elseif config == "powerminmax" then
    return unit:GetColor("power") .. pfUI.api.Abbreviate(mp) .. "/" .. pfUI.api.Abbreviate(mpmax)
  else
    return ""
  end
end

-- [ Raid grid ]
-- The grid a raid or raid pet `config` lays its frames on: `raidlayout`
-- columns x rows, filled by `raidfill`, cells the size of `frame` and
-- `raidpadding` apart. With `raidgrowleft` it mirrors across the columns
-- `count` frames can fill, so a smaller raid stays next to the anchor instead
-- of the far edge of the layout.
function pfUI.uf:GetRaidGrid(config, frame, count)
  local _, default_border = GetBorderSize("unitframes")
  local _, _, x, y = string.find(config.raidlayout, "(.+)x(.+)")
  local grid = {
    fill = config.raidfill, x = tonumber(x), y = tonumber(y),
    pad = tonumber(config.raidpadding) * GetPerfectPixel(),
    w = frame:GetWidth() + 2*default_border,
    h = frame:GetHeight() + 2*default_border,
  }
  if config.raidgrowleft == "1" then
    local isVertical = grid.fill == "VERTICAL" or grid.fill == "VERTICALR"
    grid.mirror = min(grid.x, isVertical and ceil(count / grid.y) or count)
  end
  return grid
end

-- the column and row of the 1-based `slot` on `grid`
function pfUI.uf:GetRaidGridCell(grid, slot)
  slot = slot - 1
  local col, row
  if grid.fill == "VERTICAL" then
    col, row = floor(slot / grid.y) + 1, mod(slot, grid.y) + 1
  elseif grid.fill == "VERTICALR" then
    col, row = floor(slot / grid.y) + 1,  grid.y - mod(slot, grid.y)
  else
    col, row = mod(slot, grid.x) + 1, floor(slot / grid.x) + 1
  end
  if grid.mirror then col = grid.mirror - col + 1 end
  return col, row
end

-- Puts `frame` on its `slot` of `grid`, counted from `anchor`'s bottom left.
-- A step from one cell to the next is a whole number of screen pixels, so
-- the gaps stay even at any scale.
function pfUI.uf:PlaceInRaidGrid(frame, grid, slot, anchor)
  local col, row = pfUI.uf:GetRaidGridCell(grid, slot)
  local scale = frame:GetEffectiveScale()
  local stepx = PixelUtil.GetNearestPixelSize(grid.pad + grid.w, scale)
  local stepy = PixelUtil.GetNearestPixelSize(grid.pad + grid.h, scale)
  frame:ClearAllPoints()
  frame:SetPoint("BOTTOMLEFT", anchor, "BOTTOMLEFT", (col-1)*stepx, (row-1)*stepy)
end

-- [ Group units ]
-- A party frame's target and pet frames, beside it. These are their places
-- until unlock mode moves them.
function pfUI.uf:AttachGroupUnits(frame, target, pet)
  local _, default_border = GetBorderSize("unitframes")
  if target then
    target:SetPoint("TOPLEFT", frame, "TOPRIGHT", 3*default_border, 0)
  end
  if pet then
    pet:SetPoint("BOTTOMLEFT", frame, "BOTTOMRIGHT", 3*default_border, -default_border)
  end
end

function pfUI.uf.GetColor(self, preset)
  local config = self.config

  local unitstr = self.label .. self.id
  local r, g, b = 1, 1, 1

  if preset == "unit" and config["classcolor"] == "1" then
    if UnitIsPlayer(unitstr) then
      _, r, g, b = GetUnitColor(unitstr)
    elseif self.label == "pet" then
      local happiness = GetPetHappiness()
      if happiness == 1 then
        r, g, b = 1, 0, 0
      elseif happiness == 2 then
        r, g, b = 1, 1, 0
      else
        r, g, b = 0, 1, 0
      end
    else
      local color = UnitReactionColor[UnitReaction(unitstr, "player")]
      if color then r, g, b = color.r, color.g, color.b end
    end

  elseif preset == "class" and config["classcolor"] == "1" then
    _, r, g, b = GetUnitColor(unitstr)

  elseif preset == "reaction" and config["classcolor"] == "1" then
    local color = UnitReactionColor[UnitReaction(unitstr, "player")]
    r, g, b = color.r, color.g, color.b

  elseif preset == "health" and config["healthcolor"] == "1" then
    local hp, hpmax = FrameStats(self)
    if hpmax and hpmax > 0 then
      r, g, b = GetColorGradient(hp / hpmax)
    else
      r, g, b = 0, 0, 0
    end

  elseif preset == "power" and config["powercolor"] == "1" then
    local color = ManaBarColor[UnitPowerType(unitstr)]
    r, g, b = color.r, color.g, color.b
  elseif preset == "level" and config["levelcolor"] == "1" then
    local color = GetDifficultyColor(UnitLevel(unitstr))
    r, g, b = color.r, color.g, color.b
  end

  if C.unitframes.pastel == "1" then
    r, g, b = (r + .75) * .5, (g + .75) * .5, (b + .75) * .5
  end

  return rgbhex(r,g,b)
end

