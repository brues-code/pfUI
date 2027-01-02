pfUI:RegisterModule("framescroll", function ()
  -- turns the pages of a window with the mouse wheel, through its page buttons
  local function EnablePageScroll(frame, prevButton, nextButton)
    frame:EnableMouseWheel(true)
    frame:SetScript("OnMouseWheel", function(self, delta)
      local button = delta > 0 and prevButton or nextButton
      if button:IsShown() and button:IsEnabled() == 1 then
        button:Click()
      end
    end)
  end

  EnablePageScroll(MerchantFrame, MerchantPrevPageButton, MerchantNextPageButton)
  EnablePageScroll(SpellBookFrame, SpellBookPrevPageButton, SpellBookNextPageButton)
end)
