pfUI:RegisterModule("gamepadbar", function ()
  -- The action bar of the gamepad interface style, a crossbar: holding a
  -- trigger picks a set, and the D-pad and the face buttons then fire that
  -- set's buttons. With no trigger held, the no-trigger set takes the keys
  -- whose buttons hold an action; an empty one runs the key's binding.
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

  local held = 0     -- the mask of the held triggers
  local pressed = {} -- pad key -> the button its press went to

  -- the set the held triggers pick, shown at full alpha
  local function UpdateActive()
    bar.active = bar.bymask[held]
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

    local set = bar.active
    local button = set and keyindex[key] and set[keyindex[key]]
    if button and (set.mask ~= 0 or C_ActionBar.HasAction(button.slot)) then
      self:SetPropagateKeyboardInput(false)
      pressed[key] = button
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
      pfUI.bars.Press(pressed[key], "up")
      pressed[key] = nil
    end
  end)

  -- a set's frame, whose array part holds its buttons
  local function CreateSet(info)
    local set = CreateFrame("Frame", "pfGamepadBarSet" .. info.name, bar)
    set.count = SET_SIZE
    set.mask = info.mask
    set.firstslot = info.slot
    bar.bymask[info.mask] = set
    pfUI.bars:RegisterGroup(set)
    return set
  end

  bar.UpdateConfig = function(self)
    local size = tonumber(C.bars.gamepad.icon_size)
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
        -- creates the button, or applies the current config to it
        local slot = set.firstslot + i - 1
        local button = pfUI.bars.CreateButton(set, set:GetName() .. "Button" .. i, slot, "action", C.bars.gamepad)
        button.padkey = padkeys[i]
        button.binding = GetBindingText(button.padkey, "KEY_", 1)
        set[i] = button

        local x, y = unpack(diamond[(i - 1) % 4 + 1])
        local center = i <= 4 and 1.5 or 5.5
        button:ClearAllPoints()
        button:SetPoint("CENTER", set, "BOTTOMLEFT", (center + x) * cell, (1.5 + y) * cell)
        button:Show()
        pfUI.bars.QueueSlot(button.slot)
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
