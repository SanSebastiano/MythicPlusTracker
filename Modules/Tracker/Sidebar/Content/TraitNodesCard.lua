local addonName, addon = ...

-- Omnium Folio / Runes of Power trait system (Midnight, system ID 48)
local TRAIT_SYSTEM_ID = 48

local BUTTON_SIZE  = 32
local BUTTON_GAP   = 6
local ROW_GAP      = 4      -- vertical gap between icon rows
-- Gap after the previous card (WeeklyVault). Deliberately tight: the Sidebar's
-- height is fixed at 550px and the second icon row costs ~24px it doesn't have,
-- so this gap and CurrencyCard's pay for it. The 46px section banners still
-- separate the cards visually.
local TRAITNODES_GAP = 6
local HEADER_TO_CONTENT_GAP = MPT_Sidebar.LAYOUT.HEADER_TO_CONTENT_GAP

-- How many buttons fit across the sidebar's content width. The tree grew from
-- 5 to 7 nodes in 12.1.7, and a single row ran off both edges of the panel.
local MAX_PER_ROW = math.max(1, math.floor(
    (MPT_Sidebar.LAYOUT.CONTENT_W + BUTTON_GAP) / (BUTTON_SIZE + BUTTON_GAP)))

local POPUP_MIN_W   = 190
local POPUP_MAX_W   = MPT_Sidebar.LAYOUT.WIDTH  -- a sensible cap for a floating popup
local POPUP_ROW_H   = 28
local POPUP_PAD     = 6
local POPUP_ICON    = 22
local POPUP_LABEL_GAP = 6

local ARTIFACT_R, ARTIFACT_G, ARTIFACT_B = addon.colorToRGB("ARTIFACT")

-- Highlight for nodes that are purchasable but not yet chosen ("available").
-- Shown as a background tint (row/button), not an icon tint — icons for this
-- state stay desaturated like the locked state, just at a higher alpha.
local AVAILABLE_R, AVAILABLE_G, AVAILABLE_B, AVAILABLE_A = 0.2, 0.85, 0.3, 0.3

-- Nodes whose gate is open but whose cost exceeds the currency on hand: a
-- neutral tint instead of the green one, so green keeps meaning "affordable now".
local UNAFFORDABLE_R, UNAFFORDABLE_G, UNAFFORDABLE_B, UNAFFORDABLE_A = 0.45, 0.5, 0.6, 0.28

local STATE_LOCKED       = 0
local STATE_PURCHASED    = 1
local STATE_AVAILABLE    = 2
local STATE_UNAFFORDABLE = 3

-- The config/tree the buttons were built for. Kept module-wide because the
-- currency lookup needs the treeID, and both the popup and the refresh path
-- run long after loadTraitNodes returned.
local activeConfigID
local activeTreeID

local function getConfigAndTree()
    if not (C_Traits and C_Traits.GetConfigIDBySystemID) then return nil, nil end
    local configID = C_Traits.GetConfigIDBySystemID(TRAIT_SYSTEM_ID)
    if not configID then return nil, nil end
    local configInfo = C_Traits.GetConfigInfo(configID)
    if not configInfo or not configInfo.treeIDs or not configInfo.treeIDs[1] then
        return nil, nil
    end
    return configID, configInfo.treeIDs[1]
end

local function getEntrySpellInfo(configID, entryID)
    local entryInfo = C_Traits.GetEntryInfo(configID, entryID)
    if not entryInfo or not entryInfo.definitionID then return nil, nil end
    local defInfo = C_Traits.GetDefinitionInfo(entryInfo.definitionID)
    if not defInfo then return nil, nil end
    local spellID = defInfo.spellID
    local icon    = spellID and C_Spell.GetSpellTexture(spellID)
    local name    = spellID and C_Spell.GetSpellName(spellID)
    return spellID, icon, name
end

local function getSortedNodeIDs(configID, treeID)
    local treeNodes = C_Traits.GetTreeNodes(treeID)
    if not treeNodes then return {} end

    local nodeIDs = {}
    local nodePos = {}
    for _, nodeID in ipairs(treeNodes) do
        local nodeInfo = C_Traits.GetNodeInfo(configID, nodeID)
        if nodeInfo then
            nodePos[nodeID] = { nodeInfo.posX, nodeInfo.posY }
            table.insert(nodeIDs, nodeID)
        end
    end

    table.sort(nodeIDs, function(a, b)
        if nodePos[a][2] ~= nodePos[b][2] then return nodePos[a][2] < nodePos[b][2] end
        if nodePos[a][1] ~= nodePos[b][1] then return nodePos[a][1] < nodePos[b][1] end
        return a < b
    end)

    return nodeIDs
end

local function getActiveEntryID(nodeInfo)
    if nodeInfo.entryIDsWithCommittedRanks and #nodeInfo.entryIDsWithCommittedRanks > 0 then
        return nodeInfo.entryIDsWithCommittedRanks[1]
    end
    return nil
end

---How much of each trait currency the tree has available, keyed by currency ID.
local function getTreeCurrencies(configID, treeID)
    if not (configID and treeID and C_Traits and C_Traits.GetTreeCurrencyInfo) then return nil end
    local currencyInfo = C_Traits.GetTreeCurrencyInfo(configID, treeID, false)
    if not currencyInfo then return nil end

    local quantities = {}
    for _, currency in ipairs(currencyInfo) do
        quantities[currency.traitCurrencyID] = currency.quantity or 0
    end
    return quantities
end

---`CanPurchaseRank` only answers "is this node unlocked and below max rank" — it
---ignores whether the currency is actually on hand, which is why nodes used to
---light up green with zero Omnium research particles. Falls back to "affordable"
---when the cost can't be read, so a missing API never mislabels every node.
local function canAfford(configID, nodeID, quantities)
    if not (quantities and C_Traits.GetNodeCost) then return true end
    local costs = C_Traits.GetNodeCost(configID, nodeID)
    if not costs then return true end

    for _, cost in ipairs(costs) do
        if (quantities[cost.ID] or 0) < (cost.amount or 0) then return false end
    end
    return true
end

local function getVisualState(configID, nodeID, quantities)
    local nodeInfo = C_Traits.GetNodeInfo(configID, nodeID)
    if not nodeInfo then return STATE_LOCKED end
    if (nodeInfo.currentRank or 0) > 0 then return STATE_PURCHASED end
    if nodeInfo.entryIDs then
        for _, entryID in ipairs(nodeInfo.entryIDs) do
            if C_Traits.CanPurchaseRank and C_Traits.CanPurchaseRank(configID, nodeID, entryID) then
                return canAfford(configID, nodeID, quantities) and STATE_AVAILABLE or STATE_UNAFFORDABLE
            end
        end
    end
    return STATE_LOCKED
end

local function applyVisualState(btn, state, currentRank)
    btn.stateHighlight:Hide()
    if state == STATE_LOCKED then
        btn.icon:SetDesaturated(true)
        btn.icon:SetAlpha(0.4)
        btn.icon:SetVertexColor(1, 1, 1)
        btn.rankText:SetText("")
    elseif state == STATE_PURCHASED then
        btn.icon:SetDesaturated(false)
        btn.icon:SetAlpha(1.0)
        btn.icon:SetVertexColor(1, 1, 1)
        btn.rankText:SetText(addon.colors.ARTIFACT .. currentRank .. addon.colors.RESET)
    elseif state == STATE_AVAILABLE then
        btn.icon:SetDesaturated(true)
        btn.icon:SetAlpha(0.6)
        btn.icon:SetVertexColor(1, 1, 1)
        btn.rankText:SetText("")
        btn.stateHighlight:SetColorTexture(AVAILABLE_R, AVAILABLE_G, AVAILABLE_B, AVAILABLE_A)
        btn.stateHighlight:Show()
    elseif state == STATE_UNAFFORDABLE then
        btn.icon:SetDesaturated(true)
        btn.icon:SetAlpha(0.5)
        btn.icon:SetVertexColor(1, 1, 1)
        btn.rankText:SetText("")
        btn.stateHighlight:SetColorTexture(UNAFFORDABLE_R, UNAFFORDABLE_G, UNAFFORDABLE_B, UNAFFORDABLE_A)
        btn.stateHighlight:Show()
    end
end

local popup      = nil
local hideTimer  = nil

local function cancelHideTimer()
    if hideTimer then hideTimer:Cancel(); hideTimer = nil end
end

local function scheduleHidePopup()
    cancelHideTimer()
    hideTimer = C_Timer.NewTimer(0.15, function()
        if popup then popup:Hide() end
        hideTimer = nil
    end)
end

local function createPopupIfNeeded()
    if popup then return end

    popup = CreateFrame("Frame", "MPT_TraitSelectionPopup", UIParent)
    popup:SetFrameStrata("TOOLTIP")
    popup:SetFrameLevel(200)
    popup:Hide()

    local bg = popup:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(popup)
    bg:SetColorTexture(0.05, 0.05, 0.08, 0.92)

    -- A manually-drawn thin border (rather than a stretched atlas texture)
    -- stays pixel-accurate against the popup's true edges even though its
    -- width/height change per node (see showSelectionPopup).
    addon.createThinBorder(popup, 1, ARTIFACT_R, ARTIFACT_G, ARTIFACT_B, 0.7)

    popup._rows = {}

    popup:SetScript("OnEnter", cancelHideTimer)
    popup:SetScript("OnLeave", scheduleHidePopup)
    popup:EnableMouse(true)
end

local function showSelectionPopup(ownerBtn, configID, nodeID)
    createPopupIfNeeded()
    cancelHideTimer()

    local nodeInfo = C_Traits.GetNodeInfo(configID, nodeID)
    if not nodeInfo or not nodeInfo.entryIDs then return end

    local activeEntryID = getActiveEntryID(nodeInfo)
    local numEntries    = #nodeInfo.entryIDs
    local nodeState     = getVisualState(configID, nodeID, getTreeCurrencies(configID, activeTreeID))
    local popupH        = numEntries * POPUP_ROW_H + POPUP_PAD * 2

    for i = #popup._rows + 1, numEntries do
        local row = CreateFrame("Button", nil, popup)
        row:SetSize(POPUP_MIN_W - POPUP_PAD * 2, POPUP_ROW_H)
        row:EnableMouse(true)
        row:RegisterForClicks("LeftButtonUp")

        local rowBg = row:CreateTexture(nil, "BACKGROUND")
        rowBg:SetAllPoints(row)
        rowBg:SetColorTexture(1, 1, 1, 0)
        row._bg = rowBg

        local hl = row:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints(row)
        hl:SetColorTexture(1, 1, 1, 0.12)

        local ico = row:CreateTexture(nil, "ARTWORK")
        ico:SetSize(POPUP_ICON, POPUP_ICON)
        ico:SetPoint("LEFT", row, "LEFT", 0, 0)
        ico:SetTexCoord(5/64, 59/64, 5/64, 59/64)
        row._ico = ico

        local lbl = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        lbl:SetPoint("LEFT", ico, "RIGHT", POPUP_LABEL_GAP, 0)
        lbl:SetPoint("RIGHT", row, "RIGHT", 0, 0)
        lbl:SetJustifyH("LEFT")
        lbl:SetMaxLines(1)
        row._lbl = lbl

        row:SetScript("OnEnter", function(self)
            cancelHideTimer()
            if self._spellID then
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:SetSpellByID(self._spellID)
                GameTooltip:Show()
            end
        end)
        row:SetScript("OnLeave", function()
            scheduleHidePopup()
            GameTooltip:Hide()
        end)

        table.insert(popup._rows, row)
    end

    local maxLabelWidth = 0

    for i, entryID in ipairs(nodeInfo.entryIDs) do
        local row = popup._rows[i]
        local spellID, icon, name = getEntrySpellInfo(configID, entryID)

        row._spellID = spellID
        row._ico:SetTexture(icon or "Interface\\Icons\\INV_Misc_QuestionMark")
        local isActive = (entryID == activeEntryID)

        if nodeState == STATE_LOCKED then
            row._bg:SetColorTexture(1, 1, 1, 0)
            row._ico:SetDesaturated(true)
            row._ico:SetAlpha(0.4)
            row._ico:SetVertexColor(1, 1, 1)
            row._lbl:SetTextColor(0.5, 0.5, 0.5)
            row._lbl:SetText(name or "?")
        elseif nodeState == STATE_PURCHASED then
            row._bg:SetColorTexture(1, 1, 1, 0)
            if isActive then
                row._ico:SetDesaturated(false)
                row._ico:SetAlpha(1.0)
                row._ico:SetVertexColor(1, 1, 1)
                row._lbl:SetTextColor(ARTIFACT_R, ARTIFACT_G, ARTIFACT_B)
                row._lbl:SetText((name or "?") .. " *")
            else
                row._ico:SetDesaturated(true)
                row._ico:SetAlpha(0.55)
                row._ico:SetVertexColor(1, 1, 1)
                row._lbl:SetTextColor(1, 1, 1)
                row._lbl:SetText(name or "?")
            end
        else
            -- Purchasable but not yet chosen: gray icon (like the locked
            -- state, just a bit brighter) + a visible row background, instead
            -- of the old barely-noticeable green icon tint. Green stays
            -- reserved for "the cost is covered right now".
            row._ico:SetDesaturated(true)
            row._ico:SetVertexColor(1, 1, 1)
            row._lbl:SetTextColor(1, 1, 1)
            row._lbl:SetText(name or "?")
            if nodeState == STATE_AVAILABLE then
                row._ico:SetAlpha(0.6)
                row._bg:SetColorTexture(AVAILABLE_R, AVAILABLE_G, AVAILABLE_B, AVAILABLE_A)
            else
                row._ico:SetAlpha(0.5)
                row._bg:SetColorTexture(UNAFFORDABLE_R, UNAFFORDABLE_G, UNAFFORDABLE_B, UNAFFORDABLE_A)
            end
        end

        row:SetPoint("TOPLEFT", popup, "TOPLEFT", POPUP_PAD, -(POPUP_PAD + (i - 1) * POPUP_ROW_H))
        row:Show()

        maxLabelWidth = math.max(maxLabelWidth, row._lbl:GetStringWidth())

        local capturedEntryID = entryID
        row:SetScript("OnClick", function()
            if InCombatLockdown() then return end
            C_Traits.SetSelection(configID, nodeID, capturedEntryID)
            C_Traits.CommitConfig(configID)
            popup:Hide()
        end)
    end

    for i = numEntries + 1, #popup._rows do
        popup._rows[i]:Hide()
    end

    -- Size the popup to fit the widest entry name for this node instead of a
    -- fixed width, so localized (often longer) spell names aren't truncated.
    local popupW = math.min(POPUP_MAX_W, math.max(POPUP_MIN_W,
        POPUP_PAD * 2 + POPUP_ICON + POPUP_LABEL_GAP + maxLabelWidth))

    popup:SetSize(popupW, popupH)
    for i = 1, numEntries do
        popup._rows[i]:SetWidth(popupW - POPUP_PAD * 2)
    end

    popup:ClearAllPoints()
    popup:SetPoint("BOTTOM", ownerBtn, "TOP", 0, 4)
    popup:Show()
end

local function createNodeButton(parent, configID, nodeID, x, y, quantities)
    local nodeInfo = C_Traits.GetNodeInfo(configID, nodeID)
    if not nodeInfo then return end

    local activeEntryID = getActiveEntryID(nodeInfo)
    local iconEntryID   = activeEntryID or (nodeInfo.entryIDs and nodeInfo.entryIDs[1])
    local spellID, iconTex
    if iconEntryID then
        spellID, iconTex = getEntrySpellInfo(configID, iconEntryID)
    end
    iconTex  = iconTex or "Interface\\Icons\\INV_Misc_QuestionMark"
    local isChoice = nodeInfo.entryIDs and #nodeInfo.entryIDs > 1

    local btn = CreateFrame("Button", nil, parent)
    btn:SetSize(BUTTON_SIZE, BUTTON_SIZE)
    btn:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")

    local bg = btn:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(btn)
    bg:SetAtlas(addon.theme.CARD_ICON_BACKGROUND, true)
    bg:SetAlpha(0.6)

    -- Tinted and shown per state by applyVisualState: green while the node can
    -- be bought right now, neutral while it is unlocked but unaffordable.
    local stateHighlight = btn:CreateTexture(nil, "BORDER")
    stateHighlight:SetAllPoints(btn)
    stateHighlight:Hide()
    btn.stateHighlight = stateHighlight

    local icon = btn:CreateTexture(nil, "ARTWORK")
    icon:SetSize(24, 24)
    icon:SetPoint("CENTER", btn, "CENTER", 0, 0)
    icon:SetTexture(iconTex)
    icon:SetTexCoord(5/64, 59/64, 5/64, 59/64)
    btn.icon = icon

    local hl = btn:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints(btn)
    hl:SetColorTexture(1, 1, 1, 0.15)

    local rankText = btn:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    rankText:SetPoint("BOTTOMRIGHT", btn, "BOTTOMRIGHT", 2, -2)
    rankText:SetJustifyH("RIGHT")
    btn.rankText = rankText

    local state       = getVisualState(configID, nodeID, quantities)
    local currentRank = nodeInfo.currentRank or 0
    applyVisualState(btn, state, currentRank)

    btn._configID = configID
    btn._nodeID   = nodeID
    btn._isChoice = isChoice

    if isChoice then
        btn:SetScript("OnEnter", function(self)
            cancelHideTimer()
            showSelectionPopup(self, self._configID, self._nodeID)
        end)
        btn:SetScript("OnLeave", scheduleHidePopup)
        btn:SetScript("OnClick", function(self, mouseButton)
            if InCombatLockdown() then return end
            if mouseButton == "RightButton" then
                local ni = C_Traits.GetNodeInfo(self._configID, self._nodeID)
                if ni and (ni.currentRank or 0) > 0 then
                    C_Traits.RefundRank(self._configID, self._nodeID)
                    C_Traits.CommitConfig(self._configID)
                end
            end
        end)
    else
        btn:SetScript("OnEnter", function(self)
            if spellID then
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:SetSpellByID(spellID)
                GameTooltip:Show()
            end
        end)
        btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
        btn:SetScript("OnClick", function(self, mouseButton)
            if InCombatLockdown() then return end
            local ni = C_Traits.GetNodeInfo(self._configID, self._nodeID)
            if not ni then return end
            if mouseButton == "LeftButton" then
                C_Traits.PurchaseRank(self._configID, self._nodeID)
                C_Traits.CommitConfig(self._configID)
            elseif mouseButton == "RightButton" and (ni.currentRank or 0) > 0 then
                C_Traits.RefundRank(self._configID, self._nodeID)
                C_Traits.CommitConfig(self._configID)
            end
        end)
    end

    return btn
end

local nodeButtons = {}
local eventFrame

local function refreshButtons()
    -- One currency lookup for the whole pass; every node is measured against
    -- the same balance anyway.
    local quantities = getTreeCurrencies(activeConfigID, activeTreeID)

    for _, btn in ipairs(nodeButtons) do
        local nodeInfo = C_Traits.GetNodeInfo(btn._configID, btn._nodeID)
        if nodeInfo then
            local state       = getVisualState(btn._configID, btn._nodeID, quantities)
            local currentRank = nodeInfo.currentRank or 0
            applyVisualState(btn, state, currentRank)

            if btn._isChoice then
                local activeEntryID = getActiveEntryID(nodeInfo)
                local entryID = activeEntryID or (nodeInfo.entryIDs and nodeInfo.entryIDs[1])
                if entryID then
                    local _, icon = getEntrySpellInfo(btn._configID, entryID)
                    if icon then btn.icon:SetTexture(icon) end
                end
            end
        end
    end
    if popup and popup:IsShown() then
        popup:Hide()
    end
end

function MPT_Sidebar:loadTraitNodes(sidebar, cursor)
    addon.debugMessage("Loading sidebar: trait nodes...")

    -- The nodes are read before the cursor moves, because the height reserved
    -- below now depends on how many rows they wrap into.
    local configID, treeID = getConfigAndTree()
    local nodeIDs = (configID and treeID) and getSortedNodeIDs(configID, treeID) or {}

    -- With no nodes at all, space for a single row is still reserved, so the
    -- card below sits exactly where it did before.
    local rowCount = math.max(1, math.ceil(#nodeIDs / MAX_PER_ROW))
    local perRow   = math.max(1, math.ceil(#nodeIDs / rowCount))
    local contentH = rowCount * BUTTON_SIZE + (rowCount - 1) * ROW_GAP

    local headerY = cursor:current() - TRAITNODES_GAP
    local contentY = headerY - addon.SIDEBAR_SECTION_HEADER_HEIGHT - HEADER_TO_CONTENT_GAP
    cursor:advance(TRAITNODES_GAP + addon.SIDEBAR_SECTION_HEADER_HEIGHT + HEADER_TO_CONTENT_GAP + contentH)

    addon.createSidebarSectionHeader(sidebar, headerY, MPT_Sidebar.LAYOUT.CONTENT_W, addon.locale["SIDEBAR_TRAITNODES_HEADER"])

    if not configID or not treeID then
        addon.debugMessage("TraitNodes: trait system not available (system ID " .. TRAIT_SYSTEM_ID .. ")")
        return
    end
    if #nodeIDs == 0 then return end

    activeConfigID = configID
    activeTreeID   = treeID

    local totalW = perRow * BUTTON_SIZE + (perRow - 1) * BUTTON_GAP

    local frame = CreateFrame("Frame", nil, sidebar)
    frame:SetSize(totalW, contentH)
    frame:SetPoint("TOP", sidebar, "TOP", 0, contentY)

    local quantities = getTreeCurrencies(configID, treeID)

    wipe(nodeButtons)
    for i, nodeID in ipairs(nodeIDs) do
        -- Rows are centered individually, so a short last row sits under the
        -- middle of the one above it rather than flush left.
        local row       = math.floor((i - 1) / perRow)
        local col       = (i - 1) % perRow
        local inThisRow = math.min(perRow, #nodeIDs - row * perRow)
        local rowW      = inThisRow * BUTTON_SIZE + (inThisRow - 1) * BUTTON_GAP
        local x = math.floor((totalW - rowW) / 2) + col * (BUTTON_SIZE + BUTTON_GAP)
        local y = -row * (BUTTON_SIZE + ROW_GAP)

        local btn = createNodeButton(frame, configID, nodeID, x, y, quantities)
        if btn then table.insert(nodeButtons, btn) end
    end

    if not eventFrame then
        eventFrame = CreateFrame("Frame")
        eventFrame:RegisterEvent("TRAIT_CONFIG_UPDATED")
        eventFrame:RegisterEvent("TRAIT_TREE_CURRENCY_INFO_UPDATED")
        eventFrame:SetScript("OnEvent", function() refreshButtons() end)
    end
end
