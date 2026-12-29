-- Stock clients only: loaded from init\stock.xml, which only pfUI_ClassicAPI.toc pulls in.
-- The stock panel manager anchors every panel at a fixed spot and ignores the
-- xoffset and yoffset a UIPanelWindows entry can carry. Turtle's adds them to
-- the anchor, and the skins rely on that. Do the same here.
local LEFT_OFFSET, CENTER_OFFSET, TOP_OFFSET = 0, 384, -104

local function ApplyOffset(frame, left)
  local info = frame and UIPanelWindows[frame:GetName()]
  if not info or not (info.xoffset or info.yoffset) then return end

  frame:ClearAllPoints()
  frame:SetPoint("TOPLEFT", UIParent, "TOPLEFT", left + (info.xoffset or 0), TOP_OFFSET + (info.yoffset or 0))
end

hooksecurefunc("SetDoublewideFrame", function(frame) ApplyOffset(frame, LEFT_OFFSET) end)
hooksecurefunc("SetLeftFrame", function(frame) ApplyOffset(frame, LEFT_OFFSET) end)
hooksecurefunc("SetCenterFrame", function(frame, skipSetPoint)
  if not skipSetPoint then ApplyOffset(frame, CENTER_OFFSET) end
end)
hooksecurefunc("MovePanelToLeft", function() ApplyOffset(UIParent.left, LEFT_OFFSET) end)
hooksecurefunc("MovePanelToCenter", function() ApplyOffset(UIParent.center, CENTER_OFFSET) end)
