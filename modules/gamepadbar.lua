pfUI:RegisterModule("gamepadbar", function ()
  -- The action bar of the gamepad interface style, a crossbar: holding a
  -- trigger picks a set, and the D-pad and the face buttons then fire that
  -- set's buttons. With no trigger held, the D-pad keys go to the no-trigger
  -- set's buttons, and an empty one runs the key's binding. The face
  -- diamond is not bindable then, as on Blizzard's gamepad bars: A jumps, B
  -- goes back, X interacts and Y opens the target's menu.
  if not InputUtil.IsGamepadUIEnabled() or not pfUI.bars then return end

  local _, border = GetBorderSize("actionbars")

  local SET_SIZE = 8

  -- The sets in the order they show, each picked by the held triggers (LT 1,
  -- RT 2) and placed in ClassicAPI's gamepad action storage, which
  -- Blizzard's gamepad bars use too: client-side slots 181 to 360.
  local setinfo = {
    { name = "None", mask = 0, slot = 205 },
    { name = "LT",   mask = 1, slot = 181 },
    { name = "RT",   mask = 2, slot = 189 },
    { name = "Both", mask = 3, slot = 197 },
  }

  -- the pad keys of a set's buttons: the D-pad diamond, then the face
  -- diamond, each top, right, bottom, left
  local padkeys = { "PADDUP", "PADDRIGHT", "PADDDOWN", "PADDLEFT", "PAD4", "PAD2", "PAD1", "PAD3" }
  local keyindex = {}
  for index, key in ipairs(padkeys) do keyindex[key] = index end

  -- a diamond position: top, right, bottom, left
  local diamond = { { 0, 1 }, { 1, 0 }, { 0, -1 }, { -1, 0 } }

  -- the bit each trigger adds to the held mask
  local triggers = { PADLTRIGGER = 1, PADRTRIGGER = 2 }

  -- A button that emulates a modifier never reaches frames, so a trigger
  -- that is Shift, Ctrl or Alt holds a set instead, for this session only.
  for _, cvar in ipairs({ "GamePadEmulateShift", "GamePadEmulateCtrl", "GamePadEmulateAlt" }) do
    if triggers[GetCVar(cvar)] then
      C_CVar.SetTempCVar(cvar, "none")
    end
  end

  local bar = CreateFrame("Frame", "pfGamepadBar", UIParent)
  bar.sets = {}   -- in the order they show
  bar.bymask = {} -- held mask -> set

  -- A jumps, or swims up in water. Addon code may not jump, so the press
  -- goes on to this binding (no set takes A with no trigger held), and the
  -- binding system runs it. A held trigger keeps A for the set's button.
  SetOverrideBinding(bar, true, "PAD1", "JUMPORASCEND")

  local held = 0     -- the mask of the held triggers
  local pressed = {} -- pad key -> the button its press went to

  -- What the X button does, in order: the soft interact in range, the
  -- target, then an enemy to attack. Returns the action, the unit it acts
  -- on and whether the icon should show it as loot.
  local function ResolveInteract()
    local soft = UnitExists("softinteract") or UnitIsGameObject("softinteract")
    if soft and UnitIsInInteractRange("softinteract") then
      return "interact", "softinteract", UnitHasLootInteraction("softinteract")
    elseif UnitHasLootInteraction("target") then
      return "interact", "target", true
    elseif UnitIsInteractable("target") then
      return "interact", "target"
    elseif UnitCanAttack("player", "target") and not UnitIsDead("target") then
      return "attack"
    elseif UnitCanAttack("player", "mouseover") and not UnitIsDead("mouseover") then
      return "attack", "mouseover"
    elseif UnitCanAttack("player", "softenemy") and not UnitIsDead("softenemy") then
      return "attack", "softenemy"
    end
  end

  -- The actions of the no-trigger face diamond: a press and a release each.
  -- A is not here: it goes on to its override binding above.
  local faceactions = {
    PAD2 = { -- B
      down = function()
        if not SpellStopCasting() and not SpellStopTargeting() then ClearTarget() end
      end,
    },
    PAD3 = { -- X
      down = function()
        local action, unit = ResolveInteract()
        if action == "interact" then
          C_PlayerInteractionManager.InteractUnit(unit)
        elseif action == "attack" then
          if unit then TargetUnit(unit) end
          AttackTarget()
        else
          UIErrorsFrame:AddMessage(ERR_NO_ATTACK_TARGET, 1, .1, .1, 1)
        end
      end,
    },
    PAD4 = { -- Y
      up = function()
        if UnitExists("target") then ClassicAPI_ToggleUnitMenu("target") end
      end,
    },
  }

  local QueueInteract -- defined with the X button's icon below

  -- the set the held triggers pick, shown at full alpha
  local function UpdateActive()
    bar.active = bar.bymask[held]
    if QueueInteract then QueueInteract() end
    for _, set in ipairs(bar.sets) do
      set:SetAlpha(set == bar.active and 1 or tonumber(C.bars.gamepad.dimalpha))
    end
  end

  -- Each press asks whether the bar takes it: a trigger, or a key of the
  -- active set. The rest goes on to the bindings. The bar gets the release
  -- of every press it takes, also when the trigger went up first.
  bar:SetScript("OnGamePadButtonDown", function(self, key)
    local trigger = triggers[key]
    if trigger then
      self:SetPropagateKeyboardInput(false)
      held = bit.bor(held, trigger)
      UpdateActive()
      return
    end

    local face = held == 0 and faceactions[key]
    if face then
      self:SetPropagateKeyboardInput(false)
      pressed[key] = face.up or nop
      if face.down then face.down() end
      return
    end

    local set = bar.active
    local button = set and keyindex[key] and set[keyindex[key]]
    if button and (set.mask ~= 0 or C_ActionBar.HasAction(button.slot)) then
      self:SetPropagateKeyboardInput(false)
      pressed[key] = function() pfUI.bars.Press(button, "up") end
      pfUI.bars.Press(button, "down")
      return
    end

    self:SetPropagateKeyboardInput(true)
  end)

  bar:SetScript("OnGamePadButtonUp", function(_, key)
    local trigger = triggers[key]
    if trigger then
      held = bit.band(held, bit.bnot(trigger))
      UpdateActive()
    elseif pressed[key] then
      pressed[key]()
      pressed[key] = nil
    end
  end)

  local size

  -- the icons of the fixed face buttons
  -- in the order of the face diamond: Y, B, A, X
  local faceicons = {
    "Interface\\Icons\\INV_Misc_Spyglass_02", -- inspect
    "Interface\\Icons\\Spell_Nature_Sleep",   -- back
    "Interface\\Icons\\Ability_Rogue_Sprint", -- jump
    "Interface\\Cursor\\Interact",            -- interact
  }

  -- the fixed button of a face key: a plain frame with an icon, since the
  -- key runs its action and is no slot
  local function CreateFace(set, n)
    local button = CreateFrame("Frame", set:GetName() .. "Face" .. n, set)
    button.icon = button:CreateTexture(nil, "BACKGROUND")
    button.icon:SetTexCoord(.08, .92, .08, .92)
    button.icon:SetAllPoints()
    button.icon:SetTexture(faceicons[n])
    CreateBackdrop(button, border)
    return button
  end

  -- a set's frame, whose array part holds its buttons
  local function CreateSet(info)
    local set = CreateFrame("Frame", "pfGamepadBarSet" .. info.name, bar)
    -- the face diamond of the no-trigger set is no action buttons
    set.count = info.mask == 0 and 4 or SET_SIZE
    set.mask = info.mask
    set.face = {}
    set.firstslot = info.slot
    bar.bymask[info.mask] = set
    pfUI.bars:RegisterGroup(set)
    return set
  end

  -- Names the unit the X button acts on, which ClassicAPI marks with the
  -- face button glyph in the world, and shows the action's icon on the button.
  local function UpdateInteract()
    local button = bar.sets[1] and bar.sets[1].face[4]
    if not button then return end

    local action, unit, loot = ResolveInteract()
    local target = held == 0 and action == "interact" and unit or nil
    SetPreferredGamepadInteractTarget(target)

    if target and SetUnitCursorTexture(button.icon, target, nil, nil, false) then return end
    if loot then
      button.icon:SetTexture("Interface\\Cursor\\LootAll")
    elseif action then
      button.icon:SetTexture(action == "attack" and "Interface\\Cursor\\Attack" or "Interface\\Cursor\\Interact")
    else
      button.icon:SetTexture("Interface\\Cursor\\UnableInteract")
    end
  end

  QueueInteract = function() RunNextFrame(UpdateInteract) end

  for _, event in ipairs({ "PLAYER_SOFT_INTERACT_CHANGED", "PLAYER_SOFT_ENEMY_CHANGED", "PLAYER_TARGET_CHANGED",
    "PLAYER_EQUIPMENT_CHANGED", "PLAYER_ENTERING_WORLD", "PLAYER_ENTER_COMBAT", "PLAYER_LEAVE_COMBAT" }) do
    pfUI.events:RegisterFrameEventAndCallback(event, QueueInteract)
  end

  bar.UpdateConfig = function(self)
    size = tonumber(C.bars.gamepad.icon_size)
    local cell = size + 2 * border + tonumber(C.bars.gamepad.spacing)
    local gap = tonumber(C.bars.gamepad.setgap)

    -- a set is a D-pad diamond and a face diamond, each three cells wide
    local width, height = 7 * cell, 3 * cell

    for index, info in ipairs(setinfo) do
      local set = self.sets[index] or CreateSet(info)
      self.sets[index] = set

      set:SetSize(width, height)
      set:ClearAllPoints()
      set:SetPoint("BOTTOMLEFT", (index - 1) * (width + gap), 0)

      for i = 1, SET_SIZE do
        local button
        if set.mask == 0 and i > 4 then
          button = set.face[i - 4] or CreateFace(set, i - 4)
          button:SetSize(size, size)
          set.face[i - 4] = button
        else
          -- creates the button, or applies the current config to it
          local slot = set.firstslot + i - 1
          button = pfUI.bars.CreateButton(set, set:GetName() .. "Button" .. i, slot, "action", C.bars.gamepad)
          button.padkey = padkeys[i]
          button.binding = GetBindingText(button.padkey, "KEY_", 1)
          set[i] = button
        end

        local x, y = unpack(diamond[(i - 1) % 4 + 1])
        local center = i <= 4 and 1.5 or 5.5
        button:ClearAllPoints()
        button:SetPoint("CENTER", set, "BOTTOMLEFT", (center + x) * cell, (1.5 + y) * cell)
        button:Show()
        if button.slot then pfUI.bars.QueueSlot(button.slot) end
      end
    end

    self:SetSize(#setinfo * width + (#setinfo - 1) * gap, height)
    self:ClearAllPoints()
    self:SetPoint("BOTTOM", 0, 2 * border)
    UpdateMovable(self, true)

    UpdateActive()
  end

  bar:UpdateConfig()

  pfUI.gamepadbar = bar
end)
