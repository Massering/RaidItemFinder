-- ============================================================
-- Raid Item Finder
-- World of Warcraft 3.3.5a
-- ============================================================

RaidItemFinderDB = RaidItemFinderDB or {}

local REQUEST_COOLDOWN = 1
local RESPONSE_TIMEOUT = 10
local CACHE_MAX_AGE = 60
local COLLECT_IDLE = 1.5
local HOVER_COOLDOWN = 2
local FRAME_SCAN_INTERVAL = 0.5
local VISIBLE_TOOLTIP_SCAN_INTERVAL = 0.2
local INVALID_LINE_GRACE = 0.75

local lastRequestTime = 0
local pendingRequest = nil
local deferredRequest = nil
local collectingPlayers = nil
local lastMessageTime = 0
local headerSeen = false
local debugEnabled = false
local lastHoverRequest = 0
local lastFrameScan = 0
local lastVisibleTooltipScan = 0

local hooked = {}
local tooltipStates = {}
local tooltipMethodHooks = {}
local globalFunctionHooks = {}

local driver = CreateFrame("Frame")

local function dprint(...)
    if debugEnabled then
        print("|cffff0000[RIF]|r", ...)
    end
end

local function StripColors(text)
    return (text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
end

local function GetItemID(link)
    if not link then
        return nil
    end
    return tonumber(link:match("item:(%d+)"))
end

local function ExtractNick(line)
    line = StripColors(line)

    local display = line:match("|h%[(.-)%]")
    if display and display ~= "" and not display:find("|") then
        return display
    end

    line = line:gsub("|H.-|h", ""):gsub("|h", ""):gsub("[%[%]]", "")
    line = line:gsub("%s*<<<.*$", "")
    line = line:gsub("%s*%([^%)]*%)%s*$", "")
    line = line:match("^%s*(.-)%s*$") or line

    local nick = line:match("^([^:]+)%s*:%s*%d+")
    if nick then
        nick = nick:match("^%s*(.-)%s*$")
    end

    if not nick and line ~= "" and not line:find(":") and not line:find("%[") then
        if line:match("^[^%s]+$") then
            nick = line
        end
    end

    if nick and nick ~= "" and not nick:find("|") then
        return nick
    end

    return nil
end

local function IsTrackableItem(link)
    if not link then
        return false
    end

    local name, _, quality, _, _, _, _, _, equipSlot = GetItemInfo(link)
    return name ~= nil and quality == 4 and equipSlot ~= nil and equipSlot ~= ""
end

local function GetSendChannel()
    if IsInRaid() then
        return "RAID"
    end
    if IsInGroup() then
        return "PARTY"
    end
    return nil
end

local function IsPlayerInGroup(name)
    if not name or name == "" then
        return false
    end

    if UnitName("player") == name then
        return true
    end

    local count = GetNumRaidMembers()
    if count > 0 then
        for i = 1, count do
            if UnitName("raid" .. i) == name then
                return true
            end
        end
    else
        count = GetNumPartyMembers()
        for i = 1, count do
            if UnitName("party" .. i) == name then
                return true
            end
        end
    end

    return false
end

local function IsIgnoredTooltip(tooltip)
    return tooltip == ShoppingTooltip1
        or tooltip == ShoppingTooltip2
        or tooltip == ItemRefShoppingTooltip1
        or tooltip == ItemRefShoppingTooltip2
end

-- Возвращает FontString строки GameTooltip по её индексу.
local function GetTooltipLine(tooltip, index, side)
    local name = tooltip:GetName()
    if name then
        local line = _G[name .. "Text" .. side .. index]
        if line then
            return line
        end
    end

    return nil
end

local function FindTooltipLine(tooltip, lineIndex, expectedText)
    local line = GetTooltipLine(tooltip, lineIndex, "Left")
    if line then
        return line
    end

    local found
    local regions = { tooltip:GetRegions() }
    for i = 1, #regions do
        local region = regions[i]
        if region and region:IsObjectType("FontString")
            and region:GetText() == expectedText then
            found = region
        end
    end

    return found
end

local function IsTooltipLineValid(tooltip, state)
    if not state or not state.line or not state.lineIndex then
        return false
    end

    if state.lineIndex > tooltip:NumLines() then
        return false
    end

    local current = GetTooltipLine(tooltip, state.lineIndex, "Left")
    if current and current ~= state.line then
        return false
    end

    return state.line:GetText() == state.lastText
end

local function CapturePoints(region)
    local points = {}
    for i = 1, region:GetNumPoints() do
        local point, relativeTo, relativePoint, x, y = region:GetPoint(i)
        points[i] = {
            point = point,
            relativeTo = relativeTo,
            relativePoint = relativePoint,
            x = x,
            y = y
        }
    end
    return points
end

-- Show() вызывается только когда строка добавляется в уже открытый тултип.
-- Сохраняем все точки привязки и не меняем owner/anchor type.
local function ResizeTooltipInPlace(tooltip)
    if not tooltip:IsShown() then
        return
    end

    local points = CapturePoints(tooltip)
    tooltip:Show()

    local changed = tooltip:GetNumPoints() ~= #points
    if not changed then
        for i = 1, #points do
            local old = points[i]
            local point, relativeTo, relativePoint, x, y = tooltip:GetPoint(i)
            if old.point ~= point or old.relativeTo ~= relativeTo
                or old.relativePoint ~= relativePoint or old.x ~= x or old.y ~= y then
                changed = true
                break
            end
        end
    end

    if changed then
        tooltip:ClearAllPoints()
        for i = 1, #points do
            local old = points[i]
            tooltip:SetPoint(old.point, old.relativeTo, old.relativePoint, old.x, old.y)
        end
    end
end

local function SetTooltipStatus(tooltip, state, message, color, resize)
    if not tooltip or not state or not message or message == "" then
        return
    end

    if state.line and IsTooltipLineValid(tooltip, state) then
        if state.lastText ~= message then
            state.line:SetText(message)
            state.line:Show()
            if color then
                state.line:SetTextColor(color[1], color[2], color[3])
            else
                state.line:SetTextColor(1, 1, 1)
            end
            state.lastText = message
            if resize then
                ResizeTooltipInPlace(tooltip)
            end
        elseif not state.line:IsShown() then
            state.line:Show()
        end
        return
    end

    -- Строка добавляется один раз в текущем проходе построения тултипа.
    -- Мы намеренно не перемещаем её вслед за строками других аддонов:
    -- её положение остаётся постоянным, без перестановки якорей и задержек.
    tooltip:AddLine(message, color and color[1] or 1,
        color and color[2] or 1, color and color[3] or 1, true)

    local lineIndex = tooltip:NumLines()
    state.line = FindTooltipLine(tooltip, lineIndex, message)
    state.lineIndex = lineIndex
    state.lastText = message

    if state.line then
        if color then
            state.line:SetTextColor(color[1], color[2], color[3])
        else
            state.line:SetTextColor(1, 1, 1)
        end
    else
        dprint("could not find tooltip line", tooltip:GetName() or "<unnamed>")
    end

    if resize then
        ResizeTooltipInPlace(tooltip)
    end
end

local function ClearTooltipStatus(tooltip, state)
    if not tooltip or not state or not state.line then
        return
    end

    if IsTooltipLineValid(tooltip, state) and state.lastText ~= "" then
        state.line:SetText("")
        state.line:Hide()
        state.lastText = ""
    end
end

local function GetTooltipStatus(itemID, link, ctrlHeld)
    local data = RaidItemFinderDB[itemID]
    local channel = GetSendChannel()

    if pendingRequest and pendingRequest.itemID == itemID then
        return "|cffffff00Запрос серверу...|r", { 1, 0.82, 0 }
    end

    if not channel then
        if ctrlHeld and IsTrackableItem(link) then
            return "|cffff4444Вы не в группе и не в рейде|r", { 1, 0.27, 0.27 }
        end
        return nil
    end

    if not data then
        return nil
    end

    local players = {}
    for player in pairs(data.players or {}) do
        if IsPlayerInGroup(player) then
            table.insert(players, player)
        end
    end
    table.sort(players)

    if #players > 0 then
        return "|cffffff00У игроков:|r " .. table.concat(players, ", "), { 1, 1, 1 }
    end

    return "|cff888888Нет ни у кого в группе|r", { 0.53, 0.53, 0.53 }
end

local function GetOrCreateTooltipState(tooltip, itemID, name, link)
    local state = tooltipStates[tooltip]
    if not state or state.itemID ~= itemID then
        state = {
            itemID = itemID,
            itemName = name,
            link = link,
            line = nil,
            lineIndex = nil,
            lastText = nil,
            invalidSince = nil,
            lastInvalidLog = 0
        }
        tooltipStates[tooltip] = state
    else
        state.itemName = name or state.itemName
        state.link = link or state.link
    end

    return state
end

local function UpdateOneTooltip(tooltip, itemID, overrideText, overrideColor)
    if not tooltip or not tooltip.IsShown or not tooltip:IsShown() or not tooltip.GetItem then
        return
    end

    local name, link = tooltip:GetItem()
    if GetItemID(link) ~= itemID then
        return
    end

    local state = GetOrCreateTooltipState(tooltip, itemID, name, link)
    local message, color

    if overrideText then
        message = overrideText
        color = overrideColor
    else
        message, color = GetTooltipStatus(itemID, link, IsControlKeyDown())
    end

    if message then
        SetTooltipStatus(tooltip, state, message, color, true)
    end
end

local function UpdateVisibleTooltips(itemID, overrideText, overrideColor)
    for tooltip in pairs(hooked) do
        if not IsIgnoredTooltip(tooltip) then
            UpdateOneTooltip(tooltip, itemID, overrideText, overrideColor)
        end
    end
end

local function ClearItemCache(itemID)
    RaidItemFinderDB[itemID] = nil
end

local function SendRequest(itemID, itemName)
    if not itemID or not itemName then
        return false
    end

    local channel = GetSendChannel()
    if not channel then
        dprint("solo: request skipped")
        return false
    end

    if pendingRequest then
        if pendingRequest.itemID == itemID then
            return false
        end
        return false
    end

    local now = GetTime()
    if now - lastRequestTime < REQUEST_COOLDOWN then
        return false
    end

    lastRequestTime = now
    ClearItemCache(itemID)

    pendingRequest = {
        itemID = itemID,
        itemName = itemName,
        startTime = now
    }
    collectingPlayers = nil
    headerSeen = false
    lastMessageTime = now

    dprint("REQUEST", channel, itemID, itemName)
    SendChatMessage(".raiditemall " .. itemID, channel)
    if deferredRequest and deferredRequest.itemID == itemID then
        deferredRequest = nil
    end
    return true
end

local function TryRequestFromTooltip(tooltip, name, link, now)
    if not IsControlKeyDown() or not IsTrackableItem(link) then
        return false
    end

    if not GetSendChannel() then
        return false
    end

    local itemID = GetItemID(link)
    if not itemID then
        return false
    end

    if pendingRequest and pendingRequest.itemID == itemID then
        return false
    end

    local data = RaidItemFinderDB[itemID]
    local stale = not data or (time() - (data.lastUpdate or 0) > CACHE_MAX_AGE)
    if not stale then
        return false
    end

    if now - lastHoverRequest < HOVER_COOLDOWN or now - lastRequestTime < REQUEST_COOLDOWN then
        return true
    end

    if SendRequest(itemID, name or GetItemInfo(link)) then
        lastHoverRequest = now
        return false
    end

    return true
end

local function FinalizeCollection()
    if not pendingRequest then
        return
    end

    local itemID = pendingRequest.itemID
    local itemName = pendingRequest.itemName
    pendingRequest = nil

    if headerSeen then
        collectingPlayers = collectingPlayers or {}
        local data = RaidItemFinderDB[itemID] or {}
        data.name = itemName
        data.players = collectingPlayers
        data.lastUpdate = time()
        RaidItemFinderDB[itemID] = data
        dprint("finalized", itemID)
        UpdateVisibleTooltips(itemID)
    else
        dprint("response timeout", itemID)
        UpdateVisibleTooltips(itemID, "|cffffaa00Ответ от сервера не получен|r", { 1, 0.67, 0 })
    end

    collectingPlayers = nil
    headerSeen = false
end

-- ------------------------------------------------------------
-- Хук чата: парсит ответы сервера и скрывает служебные сообщения.
-- ------------------------------------------------------------
local originalChatFrameOnEvent = ChatFrame_OnEvent
ChatFrame_OnEvent = function(self, event, ...)
    if pendingRequest and type(event) == "string" then
        local message = ...
        local isRelevantEvent = event == "CHAT_MSG_SYSTEM"
            or event:find("CHAT_MSG_PARTY", 1, true)
            or event:find("CHAT_MSG_RAID", 1, true)

        if message and isRelevantEvent then
            local text = StripColors(message)

            if text:find("%[.-%]") then
                if text:match(":%s*$") then
                    headerSeen = true
                    collectingPlayers = collectingPlayers or {}
                    lastMessageTime = GetTime()
                    dprint("HEADER:", text)
                    return
                elseif text:match("%.%s*$") and not headerSeen then
                    local itemID = pendingRequest.itemID
                    local data = RaidItemFinderDB[itemID] or {}
                    data.name = pendingRequest.itemName
                    data.players = {}
                    data.lastUpdate = time()
                    RaidItemFinderDB[itemID] = data

                    pendingRequest = nil
                    collectingPlayers = nil
                    headerSeen = false
                    dprint("NOT FOUND:", text)
                    UpdateVisibleTooltips(itemID)
                    return
                end
            end

            if headerSeen then
                local nick = ExtractNick(message)
                if nick then
                    collectingPlayers[nick] = true
                    lastMessageTime = GetTime()
                    dprint("NICK:", nick)
                    return
                end
            end
        end
    end

    return originalChatFrameOnEvent(self, event, ...)
end

-- ------------------------------------------------------------
-- Обработка уже полностью собранного тултипа.
-- Вызывается после метода, который заполняет окно, а не из
-- OnTooltipSetItem: другие аддоны успевают добавить свои строки.
-- ------------------------------------------------------------
local function UpdateTooltipContents(tooltip, now, completedBuild)
    if not tooltip or IsIgnoredTooltip(tooltip)
        or not tooltip.IsShown or not tooltip:IsShown()
        or not tooltip.GetItem then
        return
    end

    local name, link = tooltip:GetItem()
    local itemID = GetItemID(link)
    if not itemID then
        -- GetItem() can briefly return nil while another addon rebuilds the
        -- same tooltip. Do not discard our line state during that transition.
        return
    end

    local state = GetOrCreateTooltipState(tooltip, itemID, name, link)
    if state.line and not IsTooltipLineValid(tooltip, state) then
        if not completedBuild then
            state.invalidSince = state.invalidSince or now
            if debugEnabled and now - (state.lastInvalidLog or 0) >= 1 then
                local currentLine = GetTooltipLine(tooltip, state.lineIndex or 0, "Left")
                dprint("tooltip line temporarily invalid",
                    tooltip:GetName() or "<unnamed>",
                    "item", itemID,
                    "line", state.lineIndex or "?",
                    "count", tooltip:NumLines(),
                    "expected", state.lastText or "<nil>",
                    "actual", state.line:GetText() or "<nil>",
                    "current", currentLine and currentLine:GetText() or "<nil>")
                state.lastInvalidLog = now
            end

            -- Avoid adding the line in the middle of another addon's tooltip
            -- rebuild. A completed Set* / OnEnter hook repairs it immediately;
            -- the scan is only a fallback after the rebuild has settled.
            if now - state.invalidSince < INVALID_LINE_GRACE then
                return
            end
        end

        dprint("repairing tooltip line", tooltip:GetName() or "<unnamed>", "item", itemID)
        state.line = nil
        state.lineIndex = nil
        state.lastText = nil
        state.invalidSince = nil
    else
        state.invalidSince = nil
    end

    local waiting = TryRequestFromTooltip(tooltip, name, link, now)
    local message, color = GetTooltipStatus(itemID, link, IsControlKeyDown())

    if not message and waiting then
        message = "|cffaaaaaaПодождите перед запросом...|r"
        color = { 0.67, 0.67, 0.67 }

        -- Keep only the most recently displayed deferred request.
        -- It will be sent when the current request and cooldown finish,
        -- even if Ctrl has already been released.
        if state.lastText ~= message then
            deferredRequest = {
                itemID = itemID,
                itemName = name or GetItemInfo(link),
                link = link,
                tooltip = tooltip
            }
        end
    end

    if message then
        SetTooltipStatus(tooltip, state, message, color, true)
    else
        ClearTooltipStatus(tooltip, state)
    end
end

-- AtlasLoot builds its item tooltip through SetHyperlink and then runs
-- its own tooltip-extension code inside the same call. Hooking this method
-- after the current wrapper returns places the RIF line after AtlasLoot's rows.
-- Equipped-item tooltips are also updated after SetInventoryItem returns,
-- including repeated rebuilds performed by other addons.
-- Bag and bank tooltips are handled by their complete OnEnter handlers below;
-- hooking SetBagItem itself would be too early (repair-cost lines come later).
local TOOLTIP_BUILD_METHODS = {
    "SetHyperlink",
    "SetInventoryItem",
    "SetMerchantItem",
    "SetBuybackItem",
    "SetAuctionItem",
    "SetLootItem",
    "SetQuestItem",
    "SetTradeSkillItem",
    "SetTradePlayerItem",
    "SetTradeTargetItem"
}

local function HookTooltipBuildMethods(tooltip)
    local hooks = tooltipMethodHooks[tooltip]
    if not hooks then
        hooks = {}
        tooltipMethodHooks[tooltip] = hooks
    end

    for i = 1, #TOOLTIP_BUILD_METHODS do
        local methodName = TOOLTIP_BUILD_METHODS[i]
        local currentFunction = tooltip[methodName]

        if type(currentFunction) == "function"
            and not (tooltip == ItemRefTooltip and methodName == "SetHyperlink")
            and hooks[methodName] ~= currentFunction then
            local installedFunction
            local ok, err = pcall(hooksecurefunc, tooltip, methodName, function(self)
                -- Addon may wrap this method later. In that case this old
                -- inner hook must not add the RIF line before the wrapper
                -- has finished adding its own tooltip lines.
                if self[methodName] ~= installedFunction then
                    return
                end
                UpdateTooltipContents(self, GetTime(), true)
            end)

            if ok then
                installedFunction = tooltip[methodName]
                hooks[methodName] = installedFunction
                dprint("hooked method", tooltip:GetName() or "<unnamed>", methodName)
            else
                dprint("method hook failed", methodName, err)
            end
        end
    end
end

local function HookGlobalPostFunction(functionName, callback)
    local currentFunction = _G[functionName]
    if type(currentFunction) ~= "function"
        or globalFunctionHooks[functionName] == currentFunction then
        return
    end

    local installedFunction
    local ok, err = pcall(hooksecurefunc, functionName, function(...)
        -- Ignore an old hook if another addon replaced the global function.
        if _G[functionName] ~= installedFunction then
            return
        end
        callback(...)
    end)

    if ok then
        installedFunction = _G[functionName]
        globalFunctionHooks[functionName] = installedFunction
        dprint("hooked global", functionName)
    else
        dprint("global hook failed", functionName, err)
    end
end

local function ApplyHook(tooltip)
    if not tooltip or not tooltip.IsObjectType then
        return
    end

    local ok, isTooltip = pcall(tooltip.IsObjectType, tooltip, "GameTooltip")
    if not ok or not isTooltip then
        return
    end

    hooked[tooltip] = true
    HookTooltipBuildMethods(tooltip)
end

local function ScanAndHookTooltips()
    local frame = EnumerateFrames()
    while frame do
        ApplyHook(frame)
        frame = EnumerateFrames(frame)
    end

    -- These handlers run after the complete Blizzard UI hover routine.
    -- In particular, ContainerFrameItemButton_OnEnter adds repair-cost
    -- lines after GameTooltip:SetBagItem returns.
    HookGlobalPostFunction("ContainerFrameItemButton_OnEnter", function()
        UpdateTooltipContents(GameTooltip, GetTime(), true)
    end)
    HookGlobalPostFunction("BankFrameItemButton_OnEnter", function()
        UpdateTooltipContents(GameTooltip, GetTime(), true)
    end)
    HookGlobalPostFunction("PaperDollItemSlotButton_OnEnter", function()
        UpdateTooltipContents(GameTooltip, GetTime(), true)
    end)
    HookGlobalPostFunction("CharacterFrameItemButton_OnEnter", function()
        UpdateTooltipContents(GameTooltip, GetTime(), true)
    end)
    HookGlobalPostFunction("MerchantItemButton_OnEnter", function()
        UpdateTooltipContents(GameTooltip, GetTime(), true)
    end)
    HookGlobalPostFunction("BuybackItemButton_OnEnter", function()
        UpdateTooltipContents(GameTooltip, GetTime(), true)
    end)
    HookGlobalPostFunction("SetItemRef", function(link, text, button)
        if button == "LeftButton" and IsControlKeyDown() then
            local itemID = GetItemID(link)
            if itemID and IsTrackableItem(link) then
                if not (pendingRequest and pendingRequest.itemID == itemID) then
                    SendRequest(itemID, GetItemInfo(link))
                end
                UpdateVisibleTooltips(itemID)
            end
        end
        UpdateTooltipContents(ItemRefTooltip, GetTime(), true)
    end)
end

local function ScanVisibleTooltips(now)
    -- A short fallback scan catches Ctrl being pressed after a tooltip has
    -- already appeared, while avoiding frame-by-frame writes during redraws.
    for tooltip in pairs(hooked) do
        UpdateTooltipContents(tooltip, now)
    end
end

-- SetItemRef is post-hooked from ScanAndHookTooltips. This lets the hook
-- run after AtlasLoot and other addons have wrapped the original function.

-- ------------------------------------------------------------
-- Таймеры запросов и поиск Ctrl-наведения.
-- Сканирование тултипов ограничено небольшим интервалом, чтобы не
-- вмешиваться в промежуточные стадии их перерисовки.
-- ------------------------------------------------------------
driver:SetScript("OnUpdate", function()
    local now = GetTime()

    if pendingRequest then
        if now - pendingRequest.startTime > RESPONSE_TIMEOUT then
            FinalizeCollection()
        elseif headerSeen and now - lastMessageTime > COLLECT_IDLE then
            FinalizeCollection()
        end
    end

    -- Send the single most recently deferred tooltip request. This is not
    -- a queue: a newer tooltip replaces the previous candidate. Ctrl is not
    -- required anymore because the user already requested it by showing
    -- the "Подождите перед запросом..." status.
    if deferredRequest and not pendingRequest
        and now - lastRequestTime >= REQUEST_COOLDOWN then
        local request = deferredRequest
        deferredRequest = nil

        local tooltip = request.tooltip
        local stillRelevant = tooltip and tooltip.IsShown and tooltip:IsShown()
            and tooltip.GetItem
        if stillRelevant then
            local _, currentLink = tooltip:GetItem()
            stillRelevant = GetItemID(currentLink) == request.itemID
        end

        local data = RaidItemFinderDB[request.itemID]
        local stale = not data or (time() - (data.lastUpdate or 0) > CACHE_MAX_AGE)
        if stillRelevant and stale and IsTrackableItem(request.link) and GetSendChannel() then
            if not SendRequest(request.itemID, request.itemName) then
                -- A transient refusal (for example another request started
                -- during this frame) keeps only this latest candidate.
                deferredRequest = request
            end
        end
    end

    if now - lastFrameScan >= FRAME_SCAN_INTERVAL then
        lastFrameScan = now
        ScanAndHookTooltips()
    end

    if now - lastVisibleTooltipScan >= VISIBLE_TOOLTIP_SCAN_INTERVAL then
        lastVisibleTooltipScan = now
        ScanVisibleTooltips(now)
    end
end)

driver:RegisterEvent("ADDON_LOADED")
driver:SetScript("OnEvent", function(self, event)
    if event == "ADDON_LOADED" then
        -- Re-hook methods after addons such as AtlasLoot have installed
        -- their wrappers around GameTooltip:SetHyperlink.
        ScanAndHookTooltips()
    end
end)

-- Стандартные тултипы, существующие к моменту загрузки аддона.
ApplyHook(GameTooltip)
ApplyHook(ItemRefTooltip)
ApplyHook(ItemRefShoppingTooltip1)
ApplyHook(ItemRefShoppingTooltip2)
ApplyHook(ShoppingTooltip1)
ApplyHook(ShoppingTooltip2)
ScanAndHookTooltips()

-- ------------------------------------------------------------
-- Служебные команды
-- ------------------------------------------------------------
SLASH_RIF1 = "/rif"
SlashCmdList["RIF"] = function(message)
    if message == "clear" then
        for itemID in pairs(RaidItemFinderDB) do
            RaidItemFinderDB[itemID] = nil
        end
        print("RaidItemFinder: кеш очищен")
    elseif message == "debug" then
        debugEnabled = not debugEnabled
        print("RaidItemFinder: debug =", debugEnabled)
    else
        local count = 0
        for _ in pairs(RaidItemFinderDB) do
            count = count + 1
        end
        print("RaidItemFinder: предметов в кеше:", count, "| debug:", debugEnabled)
    end
end
