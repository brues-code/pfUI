pfUI:RegisterModule("talentplanner", function ()
  -- Talent previews in the talent frame, on ClassicAPI's preview API
  -- (AddPreviewTalentPoints, LearnPreviewTalents). A "Preview Talent Changes"
  -- checkbox, off by default, switches the frame from learning on click to
  -- planning: left click plans a point, right click takes one back, and Learn
  -- learns the whole plan. A loadout menu saves builds, imports them and
  -- copies them as talent calculator links (octowow.st on Turtle, Wowhead
  -- elsewhere); the chosen loadout fills the plan again
  -- whenever new talent points come, so a levelling build is one Learn a level.
  --
  -- Blizzard's TalentFrame_Update still draws the frame: in preview it runs
  -- with the talent getters it calls answering with the planned ranks.
  --
  -- Loadouts are saved as inklab build codes: "<classID>-<body>", one base62
  -- char per point in the order taken, each the 1-based place of its talent
  -- in the class's list (tabs in order, then tier, then column) minus one.
  --
  -- Shared links go to the client's talent calculator, octowow.st on Turtle
  -- and Wowhead elsewhere: both sites place ranks by where a talent sits in
  -- its tab, so a link only means something for that client's trees.
  -- octowow.st (Turtle; turtlecraft.gg links are the same):
  --   "/talents/<class>/?points=<tab>-<tab>-<tab>": 28 rank slots per tab,
  --   (tier - 1) * 4 + column - 1, at 3 bits each in base64, so one char
  --   holds two slots; trailing "A"s are cut. The old form is one "="-ended
  --   base64 string of all three tabs.
  -- Wowhead Classic (stock):
  --   "/talent-calc/<class>/<tab>-<tab>-<tab>/<order>": a rank digit per
  --   talent of the tab in code order, trailing zeros and dashes cut. The
  --   optional order is a tab number (from 0) where the tab changes, then a
  --   char per point, or one char for every rank of the talent at once.

  -- the modern GlobalStrings the 1.12 client lacks
  for name, text in pairs(L["talents"]) do
    _G[name] = text
  end

  _G.pfUI_talents = _G.pfUI_talents or {}

  local OCTOWOW_URL = "https://octowow.st/talents/"
  local WOWHEAD_URL = "https://www.wowhead.com/classic/talent-calc/"
  -- Wowhead's order chars, by place in the tab: one point, or every rank
  local WOWHEAD_ONE = "abcdefghjkmnpqrstvwzxyilou468-~!"
  local WOWHEAD_ALL = "ABCDEFGHJKMNPQRSTVWZXYILOU579_^."
  local B62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local LINK_TABS = 3
  local LINK_SLOTS = 28
  local BAR_HEIGHT = 26
  local PLANNED_R, PLANNED_G, PLANNED_B = .2, 1, .8

  local classToken, classID = UnitClassBase("player")

  -- the client's getters: the preview frame update swaps the globals
  local GetTalentTabInfo = GetTalentTabInfo
  local GetTalentInfo = GetTalentInfo
  local GetTalentPrereqs = GetTalentPrereqs
  local UnitCharacterPoints = UnitCharacterPoints

  local query = {}
  local function PlannedInfo(tab, index)
    query.specializationIndex = tab
    query.talentIndex = index
    return C_SpecializationInfo.GetTalentInfo(query)
  end

  local function IsPreview()
    return C.talentplanner.preview == "1"
  end

  local function Trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
  end

  -- [ Talents ]
  -- The class's talents in code order, and the same talents in an order
  -- that learns any set of ranks: a talent another in its tier needs first.
  local talents, learnOrder
  local function Talents()
    if talents then return talents, learnOrder end

    local list, needed = {}, {}
    for tab = 1, GetNumTalentTabs() do
      for index = 1, GetNumTalents(tab) do
        local _, _, tier, column, _, maxRank = GetTalentInfo(tab, index)
        tinsert(list, { tab = tab, index = index, tier = tier, column = column, maxRank = maxRank })
        local needTier, needColumn = GetTalentPrereqs(tab, index)
        if needTier then needed[tab .. ":" .. needTier .. ":" .. needColumn] = true end
      end
    end

    table.sort(list, function(a, b)
      if a.tab ~= b.tab then return a.tab < b.tab end
      if a.tier ~= b.tier then return a.tier < b.tier end
      return a.column < b.column
    end)

    local order = {}
    for k, talent in ipairs(list) do
      talent.needed = needed[talent.tab .. ":" .. talent.tier .. ":" .. talent.column] and 0 or 1
      -- its place in its tab, from 0
      talent.place = k > 1 and list[k - 1].tab == talent.tab and list[k - 1].place + 1 or 0
      order[k] = k
    end
    table.sort(order, function(a, b)
      a, b = list[a], list[b]
      if a.tab ~= b.tab then return a.tab < b.tab end
      if a.tier ~= b.tier then return a.tier < b.tier end
      if a.needed ~= b.needed then return a.needed < b.needed end
      return a.column < b.column
    end)

    -- the talent data can be missing this early in a session
    if table.getn(list) > 0 then talents, learnOrder = list, order end
    return list, order
  end

  -- [ Builds ]
  -- A build is a list of talents (their places in code order), one per point.
  local function BuildRanks(build)
    local ranks = {}
    for _, k in ipairs(build) do ranks[k] = (ranks[k] or 0) + 1 end
    return ranks
  end

  local function RanksBuild(ranks)
    local list, order = Talents()
    local build = {}
    for _, k in ipairs(order) do
      for _ = 1, math.min(ranks[k] or 0, list[k].maxRank) do
        tinsert(build, k)
      end
    end
    return build
  end

  -- what the frame shows: the learned ranks and the plan
  local function CurrentBuild()
    local ranks = {}
    for k, talent in ipairs((Talents())) do
      ranks[k] = PlannedInfo(talent.tab, talent.index).previewRank
    end
    return RanksBuild(ranks)
  end

  local function EncodeBuild(build)
    local chars = {}
    for _, k in ipairs(build) do tinsert(chars, B62:sub(k, k)) end
    return classID .. "-" .. table.concat(chars)
  end

  local function DecodeBody(body)
    local list = Talents()
    local build = {}
    for i = 1, body:len() do
      local k = B62:find(body:sub(i, i), 1, true)
      if not k or not list[k] then return end
      tinsert(build, k)
    end
    return build
  end

  local function LinkSlot(talent)
    return (talent.tier - 1) * 4 + talent.column - 1
  end

  local function OctowowLink(build)
    local list = Talents()
    local slots = {}
    for tab = 1, LINK_TABS do slots[tab] = {} end
    for k, rank in pairs(BuildRanks(build)) do
      slots[list[k].tab][LinkSlot(list[k])] = rank
    end

    local trees = {}
    for tab = 1, LINK_TABS do
      local chars = {}
      for slot = 0, LINK_SLOTS - 1, 2 do
        local value = (slots[tab][slot] or 0) * 8 + (slots[tab][slot + 1] or 0) + 1
        tinsert(chars, B64:sub(value, value))
      end
      trees[tab] = (table.concat(chars):gsub("A+$", ""))
    end

    local link = OCTOWOW_URL .. classToken:lower() .. "/"
    if table.getn(build) > 0 then
      link = link .. "?points=" .. table.concat(trees, "-")
    end
    return link
  end

  local function DecodePoints(points)
    local trees = {}
    if points:sub(-1) == "=" then
      for tab = 1, LINK_TABS do
        trees[tab] = points:sub((tab - 1) * LINK_SLOTS / 2 + 1, tab * LINK_SLOTS / 2)
      end
    else
      for tree in (points .. "-"):gfind("([^-]*)-") do tinsert(trees, tree) end
      if table.getn(trees) ~= LINK_TABS then return end
    end

    local ranks = {}
    for k, talent in ipairs((Talents())) do
      local slot = LinkSlot(talent)
      local at = math.floor(slot / 2) + 1
      local char = trees[talent.tab] and trees[talent.tab]:sub(at, at) or ""
      local value = 0
      if char ~= "" then
        local at64 = B64:find(char, 1, true)
        if not at64 then return end
        value = at64 - 1
      end
      ranks[k] = slot % 2 == 0 and math.floor(value / 8) or value % 8
    end
    return RanksBuild(ranks)
  end

  local function ParseOctowow(text)
    local _, _, points = text:find("points=([^&#%s]+)")
    local _, _, class = text:find("/(%a+)/?%?")
    if not points or not class then return nil, LOADOUT_ERROR_BAD_STRING end
    if class:upper() ~= classToken then return nil, LOADOUT_ERROR_WRONG_SPEC end
    local build = DecodePoints(points)
    if not build then return nil, LOADOUT_ERROR_BAD_STRING end
    return build
  end

  local function WowheadLink(build)
    local list = Talents()
    local ranks = BuildRanks(build)
    local trees = {}
    for tab = 1, GetNumTalentTabs() do trees[tab] = {} end
    for k, talent in ipairs(list) do
      trees[talent.tab][talent.place + 1] = ranks[k] or 0
    end
    for tab, tree in ipairs(trees) do
      trees[tab] = (table.concat(tree):gsub("0+$", ""))
    end

    local link = WOWHEAD_URL .. classToken:lower()
    if table.getn(build) == 0 then return link end

    local order, tab = "", nil
    for _, k in ipairs(build) do
      local talent = list[k]
      if talent.tab ~= tab then
        tab = talent.tab
        order = order .. (tab - 1)
      end
      local at = talent.place + 1
      local one = WOWHEAD_ONE:sub(at, at)
      order = order .. one
      -- a run of every rank of the talent becomes its one "all" char
      if talent.maxRank > 1 and order:sub(-talent.maxRank) == one:rep(talent.maxRank) then
        order = order:sub(1, -talent.maxRank - 1) .. WOWHEAD_ALL:sub(at, at)
      end
    end
    return link .. "/" .. (table.concat(trees, "-"):gsub("%-+$", "")) .. "/" .. order
  end

  -- the talent at a place in a tab
  local function TabTalent(tab, place)
    for k, talent in ipairs((Talents())) do
      if talent.tab == tab and talent.place == place then return k end
    end
  end

  local function ParseWowhead(text)
    text = text:gsub("talent%-calc/embed/", "talent-calc/")
    -- after the ranks may come "_"-led extras (level, race, runes)
    local _, _, class, points, extra, order = text:find("talent%-calc/(%a+)/([%d%-]*)([^/?#%s]*)/?([^/?#%s]*)")
    if not class or (extra ~= "" and extra:sub(1, 1) ~= "_") then return nil, LOADOUT_ERROR_BAD_STRING end
    if class:upper() ~= classToken then return nil, LOADOUT_ERROR_WRONG_SPEC end

    local trees = {}
    for tree in (points .. "-"):gfind("([^-]*)-") do tinsert(trees, tree) end
    if table.getn(trees) > GetNumTalentTabs() then return nil, LOADOUT_ERROR_BAD_STRING end

    local list = Talents()
    local ranks, sizes = {}, {}
    for k, talent in ipairs(list) do
      local at = talent.place + 1
      ranks[k] = tonumber((trees[talent.tab] or ""):sub(at, at)) or 0
      if ranks[k] > talent.maxRank then return nil, LOADOUT_ERROR_BAD_STRING end
      sizes[talent.tab] = at
    end
    for tab, tree in ipairs(trees) do
      if tree:len() > (sizes[tab] or 0) then return nil, LOADOUT_ERROR_BAD_STRING end
    end

    -- the order, if the link has one that adds up to its ranks
    local build, tab = {}, nil
    for i = 1, order:len() do
      local char = order:sub(i, i)
      local number = tonumber(char)
      if number and number < GetNumTalentTabs() then
        tab = number + 1
      elseif tab then
        local count, k = 1, nil
        local at = WOWHEAD_ONE:find(char, 1, true)
        if at then
          k = TabTalent(tab, at - 1)
        else
          at = WOWHEAD_ALL:find(char, 1, true)
          k = at and TabTalent(tab, at - 1)
          if k then count = list[k].maxRank end
        end
        if k then
          for _ = 1, count do tinsert(build, k) end
        end
      end
    end
    local taken = BuildRanks(build)
    for k in ipairs(list) do
      if (taken[k] or 0) ~= ranks[k] then return RanksBuild(ranks) end
    end
    return build
  end

  -- the client's talent calculator
  local ShareLink, ParseLink = WowheadLink, ParseWowhead
  if TURTLE_WOW_VERSION then
    ShareLink, ParseLink = OctowowLink, ParseOctowow
  end

  -- a link from the client's talent calculator, or an inklab code; returns
  -- the build, or nil and the error to show
  local function ParseBuild(text)
    text = Trim(text):gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)

    local _, _, id, body = text:find("^(%d+)%-(%w*)$")
    if not id then return ParseLink(text) end
    if tonumber(id) ~= classID then return nil, LOADOUT_ERROR_WRONG_SPEC end
    local build = DecodeBody(body)
    if not build then return nil, LOADOUT_ERROR_BAD_STRING end
    return build
  end

  -- [ Loadouts ]
  -- saved per class for the account: { name = ..., code = <inklab code> }
  local function Loadouts()
    pfUI_talents[classToken] = pfUI_talents[classToken] or {}
    return pfUI_talents[classToken]
  end

  local function FindLoadout(name)
    for i, loadout in ipairs(Loadouts()) do
      if loadout.name == name then return loadout, i end
    end
  end

  -- [ Plan ]
  local Refresh = nop  -- redraws the talent frame once it has loaded
  local filling

  -- Plans the build's points that are not learned yet, in build order, for
  -- as many points as are free. A point the talent rules refuse is skipped.
  local function FillPlan(build)
    local list = Talents()
    local taken = {}
    filling = true
    ResetGroupPreviewTalentPoints()
    for _, k in ipairs(build) do
      if UnitCharacterPoints("player") - GetGroupPreviewTalentPointsSpent() <= 0 then break end
      local talent = list[k]
      local _, _, _, _, rank = GetTalentInfo(talent.tab, talent.index)
      taken[k] = (taken[k] or 0) + 1
      if taken[k] > rank then
        AddPreviewTalentPoints(talent.tab, talent.index, 1)
      end
    end
    filling = nil
    Refresh()
  end

  local function ApplyLoadout()
    local loadout = IsPreview() and FindLoadout(C.talentplanner.loadout)
    if not loadout then return end
    local build = ParseBuild(loadout.code)
    if build then FillPlan(build) end
  end

  -- The client drops the plan when the free points change: a level, a learned
  -- talent (each of Learn's requests), a reset. Plan the loadout again.
  local refillQueued
  pfUI.events:RegisterFrameEventAndCallback("CHARACTER_POINTS_CHANGED", function()
    if refillQueued then return end
    refillQueued = true
    RunNextFrame(function()
      refillQueued = nil
      ApplyLoadout()
    end)
  end)

  StaticPopupDialogs["PFUI_LEARN_PREVIEW_TALENTS"] = {
    text = CONFIRM_LEARN_PREVIEW_TALENTS,
    button1 = YES,
    button2 = NO,
    OnAccept = function() LearnPreviewTalents() end,
    timeout = 0, whileDead = 1, hideOnEscape = 1,
  }

  HookAddon("Blizzard_TalentUI", function()
    local TalentFrame_Update_stock = TalentFrame_Update
    local TalentFrameTalent_OnClick_stock = TalentFrameTalent_OnClick
    local scrollHeight = TalentFrameScrollFrame:GetHeight()

    -- [ Frame update ]
    -- the getters TalentFrame_Update calls, answering with the plan
    local planned = {
      GetTalentTabInfo = function(tab)
        local name, icon, spent, background = GetTalentTabInfo(tab)
        return name, icon, spent + GetPreviewTalentPointsSpent(tab), background
      end,
      GetTalentInfo = function(tab, index)
        local name, icon, tier, column, _, maxRank, isExceptional, meetsPrereq = GetTalentInfo(tab, index)
        return name, icon, tier, column, PlannedInfo(tab, index).previewRank, maxRank, isExceptional, meetsPrereq
      end,
      -- (tier, column, met) for each talent this one needs; nothing for none
      GetTalentPrereqs = function(tab, index)
        local t1, c1, _, p1, t2, c2, _, p2, t3, c3, _, p3 = C_SpecializationInfo.GetTalentPrereqs(tab, index)
        if not t1 then return end
        if not t2 then return t1, c1, p1 end
        if not t3 then return t1, c1, p1, t2, c2, p2 end
        return t1, c1, p1, t2, c2, p2, t3, c3, p3
      end,
      UnitCharacterPoints = function(unit)
        local points, spent = UnitCharacterPoints(unit)
        return points - GetGroupPreviewTalentPointsSpent(), spent
      end,
    }
    local stock = {
      GetTalentTabInfo = GetTalentTabInfo,
      GetTalentInfo = GetTalentInfo,
      GetTalentPrereqs = GetTalentPrereqs,
      UnitCharacterPoints = UnitCharacterPoints,
    }

    local function UpdatePlanned()
      for name, func in pairs(planned) do _G[name] = func end
      local ok, err = pcall(TalentFrame_Update_stock)
      for name, func in pairs(stock) do _G[name] = func end
      if not ok then error(err, 0) end

      -- planned ranks in their own color
      local tab = PanelTemplates_GetSelectedTab(TalentFrame)
      for index = 1, GetNumTalents(tab) do
        local info = PlannedInfo(tab, index)
        local rank = _G["TalentFrameTalent" .. index .. "Rank"]
        if rank and info.previewRank > info.rank then
          rank:SetTextColor(PLANNED_R, PLANNED_G, PLANNED_B)
        end
      end
    end

    -- [ Controls ]
    local check = CreateFrame("CheckButton", "pfTalentPlannerPreview", TalentFrame, "UICheckButtonTemplate")
    SkinCheckbox(check, 14)
    check:SetPoint("BOTTOMLEFT", TalentFrame, "BOTTOMLEFT", 24, 82)
    check.label = check:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    check.label:SetFont(pfUI.font_default, C.global.font_size, "OUTLINE")
    check.label:SetPoint("LEFT", check, "RIGHT", 4, 0)
    check.label:SetText(PREVIEW_TALENT_CHANGES)
    check:SetHitRectInsets(0, -check.label:GetStringWidth() - 4, 0, 0)

    -- under the talents, which give up its height while preview is on
    local bar = CreateFrame("Frame", nil, TalentFrame)
    bar:SetPoint("TOPLEFT", TalentFrameScrollFrame, "BOTTOMLEFT", 0, -4)
    bar:SetPoint("TOPRIGHT", TalentFrameScrollFrame, "BOTTOMRIGHT", 0, -4)
    bar:SetHeight(20)

    local learn = CreateFrame("Button", "pfTalentPlannerLearn", bar, "UIPanelButtonTemplate")
    learn:SetSize(70, 20)
    learn:SetPoint("RIGHT", bar, "RIGHT", 0, 0)
    learn:SetText(LEARN)
    SkinButton(learn)

    local reset = CreateFrame("Button", "pfTalentPlannerReset", bar, "UIPanelButtonTemplate")
    reset:SetSize(70, 20)
    reset:SetPoint("RIGHT", learn, "LEFT", -4, 0)
    reset:SetText(RESET)
    SkinButton(reset)

    local dropdown = CreateFrame("DropdownButton", nil, bar, "pfUIDropdownTemplate")
    dropdown:SetPoint("LEFT", bar, "LEFT", 0, 0)
    dropdown:SetPoint("RIGHT", reset, "LEFT", -8, 0)
    dropdown:SetDefaultText(NONE)
    CreateBackdrop(dropdown, nil, true)

    local function UpdateControls()
      local preview = IsPreview()
      check:SetChecked(preview and 1 or nil)
      TalentFrameScrollFrame:SetHeight(preview and scrollHeight - BAR_HEIGHT or scrollHeight)
      if not preview then
        bar:Hide()
        return
      end
      bar:Show()
      if GetGroupPreviewTalentPointsSpent() > 0 then
        learn:Enable()
        reset:Enable()
      else
        learn:Disable()
        reset:Disable()
      end
    end

    _G.TalentFrame_Update = function()
      UpdateControls()
      if IsPreview() then UpdatePlanned() else TalentFrame_Update_stock() end
    end

    -- drops the plan and the chosen loadout
    local function ClearPlan()
      C.talentplanner.loadout = ""
      filling = true
      ResetGroupPreviewTalentPoints()
      filling = nil
      dropdown:GenerateMenu()
      Refresh()
    end

    check:SetScript("OnClick", function()
      C.talentplanner.preview = this:GetChecked() and "1" or "0"
      PlaySound(this:GetChecked() and SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON or SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_OFF)
      if IsPreview() then Refresh() else ClearPlan() end
    end)

    learn:SetScript("OnClick", function()
      StaticPopup_Show("PFUI_LEARN_PREVIEW_TALENTS")
    end)

    reset:SetScript("OnClick", ClearPlan)

    -- [ Talent buttons ]
    _G.TalentFrameTalent_OnClick = function()
      if IsPreview() then
        AddPreviewTalentPoints(PanelTemplates_GetSelectedTab(TalentFrame), this:GetID(), arg1 == "RightButton" and -1 or 1)
      elseif arg1 == "LeftButton" then
        TalentFrameTalent_OnClick_stock()
      end
    end

    local function PlannedTooltip(button)
      local tab = PanelTemplates_GetSelectedTab(TalentFrame)
      GameTooltip:SetTalent(tab, button:GetID(), nil, nil, nil, true)
      local info = PlannedInfo(tab, button:GetID())
      if info and info.previewRank > info.rank then
        GameTooltip:AddLine(GAMEPAD_TALENT_REMOVE_POINT, GREEN_FONT_COLOR.r, GREEN_FONT_COLOR.g, GREEN_FONT_COLOR.b)
        GameTooltip:Show()
      end
    end

    -- after Blizzard's own tooltip on enter and on CHARACTER_POINTS_CHANGED
    local function Retooltip()
      if IsPreview() and GameTooltip:IsOwned(this) then PlannedTooltip(this) end
    end

    local buttons = {}
    for i = 1, MAX_NUM_TALENTS do
      local button = _G["TalentFrameTalent" .. i]
      if button then
        button:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        button:HookScript("OnEnter", Retooltip)
        button:HookScript("OnEvent", Retooltip)
        tinsert(buttons, button)
      end
    end

    Refresh = function()
      if not TalentFrame:IsVisible() then return end
      TalentFrame_Update()
      if not IsPreview() then return end
      for _, button in ipairs(buttons) do
        if GameTooltip:IsOwned(button) then PlannedTooltip(button) end
      end
    end

    pfUI.events:RegisterFrameEventAndCallback("PREVIEW_TALENT_POINTS_CHANGED", function()
      if not filling then Refresh() end
    end)

    -- the plan is gone after a login: plan the loadout when the frame opens
    TalentFrame:HookScript("OnShow", function()
      if GetGroupPreviewTalentPointsSpent() == 0 then ApplyLoadout() end
    end)

    -- [ Loadout menu ]
    local function SelectLoadout(name)
      C.talentplanner.loadout = name
      ApplyLoadout()
    end

    local function IsSelectedLoadout(name)
      return C.talentplanner.loadout == name
    end

    local function SaveLoadout(name, code)
      name = Trim(name)
      if name == "" then return end
      local loadout = FindLoadout(name)
      if loadout then
        loadout.code = code
      else
        tinsert(Loadouts(), { name = name, code = code })
      end
      SelectLoadout(name)
      dropdown:GenerateMenu()
    end

    StaticPopupDialogs["PFUI_TALENT_LOADOUT_NAME"] = {
      text = "%s",
      button1 = SAVE,
      button2 = CANCEL,
      hasEditBox = 1,
      maxLetters = 32,
      OnAccept = function(code)
        SaveLoadout(_G[this:GetParent():GetName() .. "EditBox"]:GetText(), code)
      end,
      EditBoxOnEnterPressed = function(code)
        local dialog = this:GetParent()
        SaveLoadout(this:GetText(), code)
        dialog:Hide()
      end,
      EditBoxOnEscapePressed = function() this:GetParent():Hide() end,
      timeout = 0, whileDead = 1, hideOnEscape = 1,
    }

    local function AskName(prompt, build)
      local dialog = StaticPopup_Show("PFUI_TALENT_LOADOUT_NAME", prompt, nil, EncodeBuild(build))
      if not dialog then return end
      local editbox = _G[dialog:GetName() .. "EditBox"]
      editbox:SetText("")
      editbox:SetFocus()
    end

    local function ImportText(text)
      local build, err = ParseBuild(text)
      if not build then
        UIErrorsFrame:AddMessage(err, 1, .1, .1, 1)
        return
      end
      -- once the import box has closed
      RunNextFrame(function()
        AskName(HUD_CLASS_TALENTS_IMPORT_DIALOG_NAME_LABEL, build)
      end)
    end

    StaticPopupDialogs["PFUI_TALENT_LOADOUT_IMPORT"] = {
      text = HUD_CLASS_TALENTS_IMPORT_INSTRUCTIONS,
      button1 = HUD_CLASS_TALENTS_IMPORT_LOADOUT_ACCEPT_BUTTON,
      button2 = CANCEL,
      hasEditBox = 1,
      maxLetters = 255,
      OnAccept = function()
        ImportText(_G[this:GetParent():GetName() .. "EditBox"]:GetText())
      end,
      EditBoxOnEnterPressed = function()
        local dialog = this:GetParent()
        ImportText(this:GetText())
        dialog:Hide()
      end,
      EditBoxOnEscapePressed = function() this:GetParent():Hide() end,
      timeout = 0, whileDead = 1, hideOnEscape = 1,
    }

    StaticPopupDialogs["PFUI_TALENT_LOADOUT_DELETE"] = {
      text = HUD_ClASS_TALENTS_EDIT_LOADOUT_CONFIRM_DELETE,
      button1 = YES,
      button2 = NO,
      OnAccept = function(name)
        local _, i = FindLoadout(name)
        if i then table.remove(Loadouts(), i) end
        if C.talentplanner.loadout == name then C.talentplanner.loadout = "" end
        dropdown:GenerateMenu()
        Refresh()
      end,
      timeout = 0, whileDead = 1, hideOnEscape = 1,
    }

    local function NewLoadout()
      AskName(TALENT_FRAME_DROP_DOWN_NEW_LOADOUT_PROMPT, CurrentBuild())
    end

    local function ImportLoadout()
      local dialog = StaticPopup_Show("PFUI_TALENT_LOADOUT_IMPORT")
      if not dialog then return end
      local editbox = _G[dialog:GetName() .. "EditBox"]
      editbox:SetText("")
      editbox:SetFocus()
    end

    local function ShareCurrent()
      CopyText(ShareLink(CurrentBuild()))
    end

    local function ShareLoadout(name)
      local loadout = FindLoadout(name)
      local build = loadout and ParseBuild(loadout.code)
      if build then CopyText(ShareLink(build)) end
    end

    local function DeleteLoadout(name)
      StaticPopup_Show("PFUI_TALENT_LOADOUT_DELETE", name, nil, name)
    end

    dropdown:SetupMenu(function(_, rootDescription)
      local loadouts = Loadouts()
      -- "None" stops following a loadout
      if table.getn(loadouts) > 0 then rootDescription:CreateRadio(NONE, IsSelectedLoadout, SelectLoadout, "") end
      for _, loadout in ipairs(loadouts) do
        rootDescription:CreateRadio(loadout.name, IsSelectedLoadout, SelectLoadout, loadout.name)
      end
      if table.getn(loadouts) > 0 then rootDescription:CreateDivider() end

      rootDescription:CreateButton(TALENT_FRAME_DROP_DOWN_NEW_LOADOUT, NewLoadout)
      rootDescription:CreateButton(TALENT_FRAME_DROP_DOWN_IMPORT, ImportLoadout)

      -- the build on screen, under the player's name, then each loadout
      local share = rootDescription:CreateButton(TALENT_FRAME_DROP_DOWN_EXPORT)
      share:CreateButton(UnitName("player"), ShareCurrent)
      for _, loadout in ipairs(loadouts) do
        share:CreateButton(loadout.name, ShareLoadout, loadout.name)
      end

      if table.getn(loadouts) > 0 then
        local delete = rootDescription:CreateButton(DELETE)
        for _, loadout in ipairs(loadouts) do
          delete:CreateButton(loadout.name, DeleteLoadout, loadout.name)
        end
      end
    end)

    UpdateControls()
  end)
end)
