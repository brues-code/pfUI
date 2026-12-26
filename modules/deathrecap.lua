pfUI:RegisterModule("deathrecap", function ()
  -- Retail's Blizzard_DeathRecap window. ClassicAPI's C_DeathRecap keeps the
  -- last hits before each of the player's deaths, and its death links (the
  -- main chat and the combat log print one for the player's death) and the
  -- damage meter's Deaths mode open a recap through OpenDeathRecapUI.
  local strings = L["combatlog"]

  -- C_DeathRecap keeps up to 10 hits per death
  local ROWS = 10
  local ROW_HEIGHT = 32
  local ROW_SPACING = 2

  -- 1.12's Attack: the icon and tooltip of a melee swing
  local SWING_SPELL_ID = 6603

  local ENVIRONMENTAL_ICONS = {
    DROWNING = "Interface\\Icons\\Spell_Shadow_DemonBreath",
    FALLING = "Interface\\Icons\\Spell_Magic_FeatherFall",
    FIRE = "Interface\\Icons\\Spell_Fire_Fire",
    LAVA = "Interface\\Icons\\Spell_Fire_Fire",
    SLIME = "Interface\\Icons\\INV_Misc_Slime_01",
  }
  local DEFAULT_ENVIRONMENTAL_ICON = "Interface\\Icons\\Ability_Creature_Cursed_05"

  local frame = CreateFrame("Frame", "pfDeathRecap", UIParent)
  frame:SetWidth(410)
  frame:SetPoint("CENTER", 0, 0)
  frame:SetFrameStrata("HIGH")
  frame:SetMovable(true)
  frame:EnableMouse(true)
  frame:SetClampedToScreen(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", function() this:StartMoving() end)
  frame:SetScript("OnDragStop", function() this:StopMovingOrSizing() end)
  frame:SetScript("OnHide", function() this.recapID = nil end)
  CreateBackdrop(frame, nil, nil, .9)
  CreateBackdropShadow(frame)
  tinsert(UISpecialFrames, "pfDeathRecap")
  frame:Hide()

  frame.title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  frame.title:SetPoint("TOP", frame, "TOP", 0, -10)
  frame.title:SetText(strings.DEATH_RECAP_TITLE)

  local closeButton = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
  closeButton:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -4, -4)
  SkinCloseButton(closeButton, frame.backdrop or frame, -6, -6)

  frame.unavailable = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  frame.unavailable:SetPoint("CENTER", frame, "CENTER", 0, -10)
  frame.unavailable:SetText(strings.DEATH_RECAP_UNAVAILABLE)

  local function DamageInfo_OnEnter()
    local row = this:GetParent()
    GameTooltip:SetOwner(this, "ANCHOR_LEFT")
    GameTooltip:ClearLines()

    if row.amount then
      local value = row.amount
      if row.school then
        value = format(strings.TEXT_MODE_A_STRING_VALUE_SCHOOL, value, C_Spell.GetSchoolString(row.school))
      end
      GameTooltip:AddLine(format(strings.DEATH_RECAP_DAMAGE_TT, value, row.dmgExtraStr), 1, 0, 0, false)
    end

    if row.spellName then
      if row.caster and row.caster ~= "" then
        GameTooltip:AddLine(format(strings.DEATH_RECAP_CAST_BY_TT, row.spellName, row.caster), 1, 1, 1, true)
      else
        GameTooltip:AddLine(row.spellName, 1, 1, 1, true)
      end
    end

    if row.healthPercent then
      if row.timeBeforeDeath > 0 then
        GameTooltip:AddLine(format(strings.DEATH_RECAP_CURR_HP_TT, format("%.1f", row.timeBeforeDeath), row.healthPercent), 1, .824, 0, true)
      else
        GameTooltip:AddLine(format(strings.DEATH_RECAP_DEATH_TT, row.healthPercent), 1, .824, 0, true)
      end
    end

    GameTooltip:Show()
  end

  local function SpellInfo_OnEnter()
    local row = this:GetParent()
    if not row.spellId then return end
    GameTooltip:SetOwner(this, "ANCHOR_RIGHT")
    GameTooltip:SetSpellByID(row.spellId)
    GameTooltip:Show()
  end

  local function Tooltip_OnLeave()
    GameTooltip:Hide()
  end

  frame.rows = {}
  for i = 1, ROWS do
    local row = CreateFrame("Frame", nil, frame)
    row:SetHeight(ROW_HEIGHT)
    row:SetPoint("TOPLEFT", frame, "TOPLEFT", 20, -36 - (i - 1) * (ROW_HEIGHT + ROW_SPACING))
    row:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -20, -36 - (i - 1) * (ROW_HEIGHT + ROW_SPACING))

    local damage = CreateFrame("Frame", nil, row)
    damage:SetWidth(140)
    damage:SetPoint("TOPLEFT", row, "TOPLEFT", 0, 0)
    damage:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 0, 0)
    damage:EnableMouse(true)
    damage:SetScript("OnEnter", DamageInfo_OnEnter)
    damage:SetScript("OnLeave", Tooltip_OnLeave)

    -- marks the killing blow, as retail's tombstone does
    damage.tombstone = damage:CreateTexture(nil, "ARTWORK")
    damage.tombstone:SetTexture("Interface\\TargetingFrame\\UI-TargetingFrame-Skull")
    damage.tombstone:SetSize(16, 16)
    damage.tombstone:SetPoint("LEFT", damage, "LEFT", 0, 0)

    damage.amount = damage:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    damage.amount:SetPoint("RIGHT", damage, "RIGHT", 0, 0)
    damage.amount:SetJustifyH("RIGHT")
    damage.amount:SetTextColor(.75, .05, .05)

    -- the biggest hit of the recap
    damage.amountLarge = damage:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    damage.amountLarge:SetPoint("RIGHT", damage, "RIGHT", 0, 0)
    damage.amountLarge:SetJustifyH("RIGHT")
    damage.amountLarge:SetTextColor(1, .07, .07)

    local spell = CreateFrame("Frame", nil, row)
    spell:SetPoint("TOPLEFT", damage, "TOPRIGHT", 16, 0)
    spell:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", 0, 0)
    spell:EnableMouse(true)
    spell:SetScript("OnEnter", SpellInfo_OnEnter)
    spell:SetScript("OnLeave", Tooltip_OnLeave)

    spell.icon = CreateFrame("Frame", nil, spell)
    spell.icon:SetSize(ROW_HEIGHT, ROW_HEIGHT)
    spell.icon:SetPoint("LEFT", spell, "LEFT", 0, 0)
    CreateBackdrop(spell.icon, nil, true)
    spell.icon.tex = spell.icon:CreateTexture(nil, "ARTWORK")
    HandleIcon(spell.icon, spell.icon.tex)

    spell.name = spell:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    spell.name:SetPoint("BOTTOMLEFT", spell.icon, "RIGHT", 8, 1)
    spell.name:SetPoint("RIGHT", spell, "RIGHT", 0, 0)
    spell.name:SetJustifyH("LEFT")

    spell.caster = spell:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    spell.caster:SetPoint("TOPLEFT", spell.icon, "RIGHT", 8, -2)
    spell.caster:SetPoint("RIGHT", spell, "RIGHT", 0, 0)
    spell.caster:SetJustifyH("LEFT")
    spell.caster:SetTextColor(.5, .5, .5)

    row.damage, row.spell = damage, spell
    frame.rows[i] = row
  end

  -- DeathRecapEntryMixin:GetEventInfo: the hit's spell, name and icon
  local function GetEventInfo(hit)
    local event, spellId, spellName, texture = hit.event, hit.spellId, hit.spellName, nil

    if event == "SWING_DAMAGE" then
      spellId = SWING_SPELL_ID
      spellName = strings.ACTION_SWING
    elseif event == "ENVIRONMENTAL_DAMAGE" then
      local environmentalType = hit.environmentalType:upper()
      spellName = strings["ACTION_ENVIRONMENTAL_DAMAGE_" .. environmentalType]
      texture = ENVIRONMENTAL_ICONS[environmentalType] or DEFAULT_ENVIRONMENTAL_ICON
    end

    if spellId and not texture then
      texture = C_Spell.GetSpellTexture(spellId)
    end

    return spellId, spellName, texture
  end

  -- DeathRecapEntryMixin:Init
  local function SetRow(row, hit)
    row.spellId, row.spellName, row.texture = GetEventInfo(hit)

    -- a SPELL_INSTAKILL has no amount
    if hit.amount then
      local amountStr = BreakUpLargeNumbers(-hit.amount)
      row.damage.amount:SetText(amountStr)
      row.damage.amountLarge:SetText(amountStr)

      -- the tooltip names what the hit actually took, after each reduction
      local amount, extra = hit.amount, ""
      if hit.overkill and hit.overkill > 0 then
        extra = format(strings.TEXT_MODE_A_STRING_RESULT_OVERKILLING, hit.overkill)
        amount = hit.amount - hit.overkill
      end
      if hit.absorbed and hit.absorbed > 0 then
        extra = extra .. " " .. format(strings.TEXT_MODE_A_STRING_RESULT_ABSORB, hit.absorbed)
        amount = hit.amount - hit.absorbed
      end
      if hit.resisted and hit.resisted > 0 then
        extra = extra .. " " .. format(strings.TEXT_MODE_A_STRING_RESULT_RESIST, hit.resisted)
        amount = hit.amount - hit.resisted
      end
      if hit.blocked and hit.blocked > 0 then
        extra = extra .. " " .. format(strings.TEXT_MODE_A_STRING_RESULT_BLOCK, hit.blocked)
        amount = hit.amount - hit.blocked
      end
      row.amount = BreakUpLargeNumbers(amount)
      row.dmgExtraStr = extra
    else
      row.damage.amount:SetText("")
      row.damage.amountLarge:SetText("")
      row.amount = nil
      row.dmgExtraStr = nil
    end
    row.damage.amount:SetShown(not hit.highestDamage)
    row.damage.amountLarge:SetShown(hit.highestDamage)
    row.damage.tombstone:SetShown(hit.causedDeath)
    row.school = hit.school

    row.timeBeforeDeath = hit.timeBeforeDeath
    -- a currentHP of 0 means the client did not know the health
    if hit.maxHealth > 0 and hit.currentHP > 0 then
      row.healthPercent = floor(hit.currentHP / hit.maxHealth * 100)
    else
      row.healthPercent = nil
    end

    if not hit.hideCaster then
      row.caster = hit.sourceName or strings.COMBATLOG_UNKNOWN_UNIT
    else
      row.caster = nil
    end

    row.spell.name:SetText(row.spellName)
    row.spell.caster:SetText(row.caster)
    row.spell.icon.tex:SetTexture(row.texture)
    row:Show()
  end

  -- DeathRecapMixin:BuildDataProvider and OpenRecap
  local function Refresh()
    local hits = C_DeathRecap.GetRecapEvents(frame.recapID) or {}
    local maxHealth = C_DeathRecap.GetRecapMaxHealth(frame.recapID)

    local highestDamageIndex, highestDamageAmount = 1, 0
    local deathTimestamp = 0
    for i, hit in ipairs(hits) do
      if hit.amount and hit.amount > highestDamageAmount then
        highestDamageIndex, highestDamageAmount = i, hit.amount
      end
      if hit.timestamp > deathTimestamp then
        deathTimestamp = hit.timestamp
      end
    end

    for i, row in ipairs(frame.rows) do
      local hit = hits[i]
      if hit then
        hit.highestDamage = i == highestDamageIndex
        hit.maxHealth = maxHealth
        hit.timeBeforeDeath = deathTimestamp - hit.timestamp
        hit.causedDeath = i == 1
        SetRow(row, hit)
      else
        row:Hide()
      end
    end

    -- as tall as its hits; the unavailable text takes the room of one
    frame:SetHeight(36 + max(#hits, 1) * (ROW_HEIGHT + ROW_SPACING) - ROW_SPACING + 12)
    frame.unavailable:SetShown(#hits == 0)
  end

  -- recapID nil opens the last death; opening the recap that is already
  -- shown closes it
  _G.OpenDeathRecapUI = function(recapID)
    if frame:IsShown() and recapID == frame.recapID then
      frame:Hide()
      return
    end

    frame.recapID = recapID
    frame:Show()
    Refresh()
  end

  -- the player's death links its recap in the main chat too, whatever the
  -- combat log's filter shows
  pfUI.events:RegisterFrameEventAndCallback("COMBAT_LOG_EVENT_UNFILTERED", function(_, _, subevent, _, _, _, _, _, destGUID, _, _, _, recapID)
    if subevent == "UNIT_DIED" and IsPlayerGuid(destGUID) then
      DEFAULT_CHAT_FRAME:AddMessage(C_DeathRecap.GetRecapLink(recapID))
    end
  end)
end)
