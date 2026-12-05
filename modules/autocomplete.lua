pfUI:RegisterModule("autocomplete", function ()
  -- Name suggestions for the edit boxes that take a player name, from
  -- ClassicAPI's C_AutoComplete. Tab and Shift-Tab move the selection, Enter
  -- or a click takes the selected name, and Escape closes the list.
  local MAX_BUTTONS = 5
  local PADDING = 4

  local flag = Enum.AutoCompleteEntryFlag
  local priority = Enum.AutoCompletePriority

  -- { includeFlags, excludeFlags } for GetAutoCompleteResults
  local ANY = bit.bor(flag.InGroup, flag.InGuild, flag.Friend, flag.InteractedWith,
    flag.Online, flag.InAOI, flag.AccountCharacter)
  local filter = {
    any = { ANY, 0 },
    online = { flag.Online, 0 },
    online_not_group = { flag.Online, flag.InGroup },
    online_not_guild = { flag.Online, flag.InGuild },
    group = { flag.InGroup, 0 },
    guild = { flag.InGuild, 0 },
    friend = { flag.Friend, 0 },
    not_friend = { ANY, bit.bor(flag.Friend, flag.AccountCharacter) },
  }

  -- the slash commands that take a player name, by their SLASH_ key
  local commands = {
    WHISPER = filter.online,
    WHO = filter.any,
    INVITE = filter.online_not_group,
    UNINVITE = filter.group,
    PROMOTE = filter.group,
    LOOT_MASTER = filter.group,
    GUILD_INVITE = filter.online_not_guild,
    GUILD_UNINVITE = filter.guild,
    GUILD_PROMOTE = filter.guild,
    GUILD_DEMOTE = filter.guild,
    GUILD_LEADER = filter.guild,
    FRIENDS = filter.not_friend,
    REMOVEFRIEND = filter.friend,
    IGNORE = filter.not_friend,
  }

  -- the filter of each slash command that takes a name, as "/w", in lower case
  local command_filter = {}
  for key, f in pairs(commands) do
    local i, slash = 1, _G["SLASH_" .. key .. 1]
    while slash do
      command_filter[strlower(slash)] = f
      i = i + 1
      slash = _G["SLASH_" .. key .. i]
    end
  end

  -- a command typed in lower case, as it mostly is, makes no new string
  local function GetCommandFilter(command)
    return command_filter[command] or command_filter[strlower(command)]
  end

  -- a name takes the color of the closest tie to the player, as in the chat
  local friend_color = { r = 0, g = 1, b = .96 }
  local priority_color = {
    [priority.Interacted] = ChatTypeInfo.WHISPER,
    [priority.InGroup] = ChatTypeInfo.PARTY,
    [priority.Guild] = ChatTypeInfo.GUILD,
    [priority.Friend] = friend_color,
  }

  local font_size = tonumber(C.global.font_size)
  local row_height = font_size + 4

  local list = CreateFrame("Frame", "pfAutoComplete", UIParent)
  list:SetFrameStrata("TOOLTIP")
  list:SetClampedToScreen(true)
  list:Hide()
  CreateBackdrop(list, nil, true)

  list.hint = list:CreateFontString(nil, "OVERLAY")
  list.hint:SetFont(pfUI.font_default, font_size - 2, "OUTLINE")
  list.hint:SetTextColor(.7, .7, .7)
  list.hint:SetPoint("BOTTOMLEFT", PADDING + 4, PADDING + 1)
  list.hint:SetText(T["Press Tab"])

  -- the state of the shown list
  local owner      -- the edit box it suggests names for
  local source     -- the source of that edit box
  local typed      -- the text the names complete
  local command    -- the slash command before that text, in the chat
  local names = {} -- the names in the rows
  local count = 0  -- the rows that take a click
  local selected

  local function Select(index)
    selected = index
    for i = 1, MAX_BUTTONS do
      list.buttons[i].selection:SetShown(i == index)
    end
  end

  local function Hide()
    owner, source = nil, nil
    list:Hide()
  end

  local function Accept(index)
    local box, src, name = owner, source, names[index]
    Hide()
    local text = src.Complete(name, command)
    box:SetText(text)
    box:SetCursorPosition(strlen(text))
  end

  list.buttons = {}
  for i = 1, MAX_BUTTONS do
    local button = CreateFrame("Button", nil, list)
    button:SetHeight(row_height)
    button:SetPoint("TOPLEFT", PADDING, -PADDING - (i - 1) * row_height)
    button:SetPoint("RIGHT", list, "RIGHT", -PADDING, 0)

    button.selection = button:CreateTexture(nil, "BACKGROUND")
    button.selection:SetAllPoints()
    button.selection:SetColorTexture(1, 1, 1, .15)
    button.selection:Hide()

    button.text = button:CreateFontString(nil, "OVERLAY")
    button.text:SetFont(pfUI.font_default, font_size, "OUTLINE")
    button.text:SetPoint("LEFT", 4, 0)

    button:SetScript("OnEnter", function() if i <= count then Select(i) end end)
    button:SetScript("OnClick", function() Accept(i) end)
    list.buttons[i] = button
  end

  local function Step(box, step)
    if owner ~= box then return end
    local index = selected + step
    if index > count then index = 1 elseif index < 1 then index = count end
    Select(index)
    return true
  end

  -- the keys of the list: a handler that returns true keeps the key from the
  -- box's own script
  local keys = {
    -- Tab moves through the names, and takes the name when there is only one
    OnTabPressed = function(box)
      if owner ~= box then return end
      if count == 1 then
        Accept(1)
        return true
      end
      return Step(box, IsShiftKeyDown() and -1 or 1)
    end,
    OnEnterPressed = function(box)
      if owner ~= box then return end
      -- Enter on a name typed out in full goes on as Enter does
      if strlower(names[selected]) == strlower(typed) then
        Hide()
        return
      end
      Accept(selected)
      return true
    end,
    OnEscapePressed = function(box)
      if owner ~= box then return end
      Hide()
      return true
    end,
  }

  -- Other addons set these scripts after pfUI loads: AceTab wraps the chat's
  -- Tab, TurtleMail replaces the mail's keys. So each time the list shows, it
  -- wraps whatever script the box has then, to see the keys first. A wrapper
  -- that is no longer the box's script passes every key on.
  local function Claim(box)
    local wrappers = box.pfAutoCompleteKeys
    for script, handler in pairs(keys) do
      local own = box:GetScript(script)
      if own ~= wrappers[script] then
        local wrapper
        wrapper = function(self, a1)
          if wrappers[script] == wrapper and handler(self) then return end
          if own then own(self, a1) end
        end
        wrappers[script] = wrapper
        box:SetScript(script, wrapper)
      end
    end
  end

  -- shows the names that complete the text of the edit box, or hides the list
  local function Refresh(box)
    local src = box.pfAutoComplete
    local text, cursor, f, cmd = src.Parse(box)
    if not text or text == "" or strsub(text, 1, 1) == "|" or cursor < 0 then
      if owner == box then Hide() end
      return
    end

    -- one more than fits tells whether there are more names than rows
    local results = C_AutoComplete.GetAutoCompleteResults(text, MAX_BUTTONS + 1, cursor, true, f[1], f[2])
    local n = #results
    -- a name that is the whole text needs no list
    if n == 0 or n == 1 and results[1].name == text then
      if owner == box then Hide() end
      return
    end

    owner, source, typed, command = box, src, text, cmd

    local more = n > MAX_BUTTONS
    local rows = more and MAX_BUTTONS or n
    local width = list.hint:GetStringWidth()
    for i = 1, MAX_BUTTONS do
      local button = list.buttons[i]
      if i > rows then
        button:Hide()
      else
        if more and i == MAX_BUTTONS then
          button.text:SetText("...")
          button.text:SetTextColor(.5, .5, .5)
          button:Disable()
        else
          local result = results[i]
          local color = priority_color[result.priority] or NORMAL_FONT_COLOR
          names[i] = result.name
          button.text:SetText(result.name)
          button.text:SetTextColor(color.r, color.g, color.b)
          button:Enable()
        end
        button:Show()
        width = math.max(width, button.text:GetStringWidth())
      end
    end
    count = more and MAX_BUTTONS - 1 or rows

    local height = rows * row_height + font_size + PADDING * 3
    list:SetWidth(math.max(120, width + PADDING * 2 + 16))
    list:SetHeight(height)

    -- over the box when there is no room under it
    local x = src.Offset and src.Offset(box) or 0
    list:ClearAllPoints()
    if box:GetBottom() * box:GetEffectiveScale() - height * list:GetEffectiveScale() < 20 then
      list:SetPoint("BOTTOMLEFT", box, "TOPLEFT", x, 4)
    else
      list:SetPoint("TOPLEFT", box, "BOTTOMLEFT", x, -4)
    end

    Claim(box)
    Select(1)
    list:Show()
  end

  -- source: Parse(box) gives the text to complete, the cursor in it, the
  -- filter and the slash command; Complete(name, command) gives the text of
  -- the box with the name taken; Offset(box) the x offset of the list.
  -- The hooks are postcall scripts, which a later SetScript leaves in place.
  local POSTCALL = LE_SCRIPT_BINDING_TYPE_INTRINSIC_POSTCALL
  local function Attach(box, src, arrows)
    box.pfAutoComplete = src
    box.pfAutoCompleteKeys = {}

    box:HookScript("OnTextChanged", function(self, userInput)
      if userInput then
        Refresh(self)
      elseif owner == self then
        Hide()
      end
    end, POSTCALL)
    box:HookScript("OnEditFocusLost", function(self) if owner == self then Hide() end end, POSTCALL)
    box:HookScript("OnHide", function(self) if owner == self then Hide() end end, POSTCALL)

    if arrows then
      box:HookScript("OnArrowPressed", function(self, key)
        if key == "UP" then Step(self, -1) elseif key == "DOWN" then Step(self, 1) end
      end)
    end
  end

  -- the chat: the name after a slash command that takes one, as "/w Bo"
  Attach(ChatFrameEditBox, {
    Parse = function(box)
      local _, _, prefix, cmd, text = strfind(box:GetText(), "^((/%S+)%s+)(.*)$")
      if not cmd then return end
      local f = GetCommandFilter(cmd)
      if not f then return end
      return text, box:GetUTF8CursorPosition() - strlenutf8(prefix), f, cmd
    end,
    -- the space makes the chat take "/w Name " as a whisper to the name
    Complete = function(name, cmd) return cmd .. " " .. name .. " " end,
    -- the list starts where the text does, after the "Say:" header
    Offset = function(box) return ChatFrameEditBoxHeader:GetRight() - box:GetLeft() end,
  })

  -- the mail: any known name, the player's other characters too
  Attach(SendMailNameEditBox, {
    Parse = function(box)
      return box:GetText(), box:GetUTF8CursorPosition(), filter.any
    end,
    Complete = function(name) return name end,
  }, true)

  -- the popups that ask for a name; the other popups share their edit boxes
  local popup_filter = {
    ADD_FRIEND = filter.not_friend,
    ADD_IGNORE = filter.not_friend,
    ADD_GUILDMEMBER = filter.online_not_guild,
    ADD_RAIDMEMBER = filter.online_not_group,
  }
  local popup = {
    Parse = function(box)
      local f = popup_filter[box:GetParent().which]
      if not f then return end
      return box:GetText(), box:GetUTF8CursorPosition(), f
    end,
    Complete = function(name) return name end,
  }
  for i = 1, STATICPOPUP_NUMDIALOGS do
    Attach(_G["StaticPopup" .. i .. "EditBox"], popup)
  end

  -- TurtleMail suggests names of its own: a second list, and its first match
  -- set as the text on each key, which closes this list. Its suggestions all
  -- come from its global GetSuggestions.
  HookAddon("TurtleMail", function()
    _G.GetSuggestions = nop
  end)

  -- the guild members are known names once the client has the roster
  C_Timer.After(5, function()
    if IsInGuild() then GuildRoster() end
  end)
end)
