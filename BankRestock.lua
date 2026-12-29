-- Bank Restock
-- You list the consumables you want to carry and the least you want of each.
-- When you open the bank, anything you're short on is taken out to top your
-- bags up to that number. Each character has its own list.
-- An item can also have an "alert below" number: when the bank holds fewer than
-- that after restocking, a popup reminds you to buy more.
--
-- Items move one stack at a time: the server has to confirm a move before the
-- next one starts, so counts are always read fresh from the bags.

local ADDON_NAME, ns = ...
local PREFIX = "|cffffc740Bank Restock:|r "
local ICON = "Interface\\Icons\\INV_Potion_54"
local T = ns.Theme
local C = T.C

local DEFAULTS = {
    auto = true,   -- restock when the bank opens
    chat = true,   -- say what was taken
    alert = true,  -- popup when the bank runs low on something
}

local START_DELAY = 0.5   -- let the bank's contents arrive first
local TICK = 0.1
local MOVE_TIMEOUT = 3    -- seconds to wait for one move before trying again
local MAX_TRIES = 3       -- failed moves before an item is given up on

local db, list            -- list: this character's items, { { id = , min = , low = (or nil) }, ... }
local bankOpen = false
local visit = 0           -- counts bank openings, so a late timer can't act on the wrong one
local RefreshWindow       -- set with the window

local function Print(msg)
    print(PREFIX .. msg)
end

---------------------------------------------------------------------------
-- Items
---------------------------------------------------------------------------
local asked = {}   -- items already requested from the server, so each is asked for once
local function ItemName(id)
    local name = C_Item.GetItemInfo(id)
    if not name and not asked[id] then
        asked[id] = true
        C_Item.RequestLoadItemDataByID(id)
    end
    return name or ("Item " .. id)
end

local function ItemLink(id)
    local _, link = C_Item.GetItemInfo(id)
    return link or ItemName(id)
end

local function FindEntry(id)
    for i, e in ipairs(list) do
        if e.id == id then return e, i end
    end
end

---------------------------------------------------------------------------
-- Bags and bank
---------------------------------------------------------------------------
local BI = Enum.BagIndex
local BAGS = { BI.Backpack, BI.Bag_1, BI.Bag_2, BI.Bag_3, BI.Bag_4 }
if BI.ReagentBag then BAGS[#BAGS + 1] = BI.ReagentBag end

-- WoW Forever's bank slots are "character bank tabs"
local BANK = {}
for i = 1, 9 do
    local id = BI["CharacterBankTab_" .. i]
    if id then BANK[#BANK + 1] = id end
end

-- Calls fn(info, bag, slot) for every item; stops when fn returns true
local function EachItem(bags, fn)
    for _, bag in ipairs(bags) do
        for slot = 1, C_Container.GetContainerNumSlots(bag) or 0 do
            local info = C_Container.GetContainerItemInfo(bag, slot)
            if info and info.itemID and fn(info, bag, slot) then return end
        end
    end
end

local function CountIn(bags, id)
    local n, locked = 0, false
    EachItem(bags, function(info)
        if info.itemID == id then
            n = n + (info.stackCount or 1)
            locked = locked or info.isLocked
        end
    end)
    return n, locked
end

-- Smallest stack first, so half-used stacks in the bank get cleared out
local function FindInBank(id)
    local best
    EachItem(BANK, function(info, bag, slot)
        if info.itemID == id and not info.isLocked then
            local n = info.stackCount or 1
            if not best or n < best.count then
                best = { bag = bag, slot = slot, count = n }
            end
        end
    end)
    return best
end

-- Where to put an item: a part-full stack, or an empty slot in a normal bag.
-- Returns bag, slot, room (room is nil for an empty slot).
local function FindSpace(id)
    local maxStack = C_Item.GetItemMaxStackSizeByID(id)
    if maxStack then
        local toBag, toSlot, room
        EachItem(BAGS, function(info, bag, slot)
            local n = info.stackCount or 1
            if info.itemID == id and not info.isLocked and n < maxStack then
                toBag, toSlot, room = bag, slot, maxStack - n
                return true
            end
        end)
        if toBag then return toBag, toSlot, room end
    end
    for _, bag in ipairs(BAGS) do
        if bag ~= BI.ReagentBag then
            local free, family = C_Container.GetContainerNumFreeSlots(bag)
            if (free or 0) > 0 and (family or 0) == 0 then
                for slot = 1, C_Container.GetContainerNumSlots(bag) do
                    if not C_Container.GetContainerItemInfo(bag, slot) then return bag, slot end
                end
            end
        end
    end
end

---------------------------------------------------------------------------
-- Low bank stock alert
---------------------------------------------------------------------------
local popup

local function ShowPopup(lines)
    if not popup then
        popup = T.MakeWindow("BankRestockAlert", 340, 140, "Time to buy more", ICON)
        popup.sub:SetText("Your bank is running low")
        T.MakeMovable(popup, function(self)
            local point, _, rel, x, y = self:GetPoint()
            db.alertPos = { point, rel, x, y }
        end)
        local p = db.alertPos
        if p then
            popup:SetPoint(p[1], UIParent, p[2], p[3], p[4])
        else
            popup:SetPoint("TOP", 0, -140)
        end
        popup.text = T.FS(popup, 12)
        popup.text:SetPoint("TOPLEFT", 16, -78)
        popup.text:SetWidth(308)
        popup.text:SetJustifyH("LEFT")
        popup.text:SetSpacing(5)
    end
    popup.text:SetText(table.concat(lines, "\n"))
    popup:SetHeight(94 + popup.text:GetStringHeight())
    popup:Show()
    PlaySound(SOUNDKIT.TELL_MESSAGE)
end

-- Compares the bank with each item's "alert below" number. Waits a moment
-- first, so items that were just taken out are counted.
local function CheckStock()
    if not db.alert then return end
    local this = visit
    C_Timer.After(START_DELAY, function()
        if not bankOpen or visit ~= this then return end
        local lines = {}
        for _, e in ipairs(list) do
            local n = e.low and CountIn(BANK, e.id)
            if n and n < e.low then
                lines[#lines + 1] = ItemLink(e.id) .. "  " .. T.BAD .. n .. " left|r " .. T.DIM .. "(alert below " .. e.low .. ")|r"
            end
        end
        if #lines > 0 then
            ShowPopup(lines)
        elseif popup then
            popup:Hide()
        end
    end)
end

---------------------------------------------------------------------------
-- Restocking
---------------------------------------------------------------------------
local run   -- the restock in progress, or nil

local function Report(r)
    local took, short = {}, {}
    for _, e in ipairs(r.items) do
        local have = CountIn(BAGS, e.id)
        local gained = have - e.startCount
        if gained > 0 then took[#took + 1] = gained .. "x " .. ItemLink(e.id) end
        if have < e.min then
            short[#short + 1] = ItemLink(e.id) .. " (" .. have .. "/" .. e.min .. ")"
        end
    end
    if db.chat or r.manual then
        if #took > 0 then Print("took " .. table.concat(took, ", ")) end
        if #took == 0 and #short == 0 and r.manual then Print("you already have everything on your list.") end
    end
    if r.bagsFull then
        Print(T.WARN .. "your bags are full.|r Still short on: " .. table.concat(short, ", "))
    elseif #short > 0 and (db.chat or r.manual) then
        Print(T.WARN .. (r.stopped and "stopped early.|r" or "not enough in the bank.|r") .. " Still short on: " .. table.concat(short, ", "))
    end
end

local function Finish(stopped)
    local r = run
    if not r then return end
    run = nil
    r.stopped = stopped
    Report(r)
    if bankOpen then CheckStock() end
    if RefreshWindow then RefreshWindow() end
end

-- Moves up to `need` of an item. Returns true if a move was started.
local function StartMove(e, need, src)
    local toBag, toSlot, room = FindSpace(e.id)
    if not toBag then
        run.bagsFull = true
        return false
    end
    local amount = math.min(need, src.count, room or need)
    if amount < src.count then
        C_Container.SplitContainerItem(src.bag, src.slot, amount)
    else
        C_Container.PickupContainerItem(src.bag, src.slot)
    end
    if CursorHasItem() then
        C_Container.PickupContainerItem(toBag, toSlot)
    end
    ClearCursor()   -- anything that couldn't be placed goes back to the bank
    return true
end

local function Step()
    local r = run
    if InCombatLockdown() then Finish(true) return end

    -- Waiting for the last move to arrive
    if r.move then
        local m = r.move
        local have, locked = CountIn(BAGS, m.entry.id)
        if have > m.before and not locked then
            m.entry.tries = 0
            r.move = nil
        elseif GetTime() - m.started > MOVE_TIMEOUT then
            m.entry.tries = m.entry.tries + 1
            r.move = nil
        else
            return
        end
    end

    -- Don't touch something you're holding on the cursor
    if GetCursorInfo() then
        if GetTime() - r.lastAction > 10 then Finish(true) end
        return
    end

    for _, e in ipairs(r.items) do
        if e.tries < MAX_TRIES then
            local have = CountIn(BAGS, e.id)
            if have < e.min then
                local src = FindInBank(e.id)
                if src and StartMove(e, e.min - have, src) then
                    r.move = { entry = e, before = have, started = GetTime() }
                    r.lastAction = GetTime()
                    return
                end
                -- The stack we just took from can stay locked for a moment
                if not src and select(2, CountIn(BANK, e.id)) and GetTime() - r.lastAction < MOVE_TIMEOUT then
                    return
                end
            end
        end
    end
    Finish(false)
end

-- Returns true if a restock was started
local function Restock(manual)
    if run then return end
    if not bankOpen then
        if manual then Print("open your bank first.") end
        return
    end
    if #list == 0 then
        if manual then Print("your list is empty. Add some items first.") end
        return
    end
    if InCombatLockdown() then
        Print("can't move items in combat.")
        return
    end
    -- Work from a copy, so editing the list mid-restock is safe
    run = { items = {}, manual = manual, lastAction = GetTime() }
    for _, e in ipairs(list) do
        run.items[#run.items + 1] = { id = e.id, min = e.min, tries = 0, startCount = (CountIn(BAGS, e.id)) }
    end
    local this = run
    local function Tick()
        if run ~= this then return end
        Step()
        if run == this then C_Timer.After(TICK, Tick) end
    end
    Tick()
    return true
end

---------------------------------------------------------------------------
-- Changing the list
---------------------------------------------------------------------------
local function AddItem(id, min)
    if not min or min < 1 then
        min = C_Item.GetItemMaxStackSizeByID(id) or 1   -- one full stack
    end
    local e = FindEntry(id)
    if e then
        e.min = min
    else
        list[#list + 1] = { id = id, min = min }
    end
    if RefreshWindow then RefreshWindow() end
end

-- Turns a link, an item ID or a name into an item ID.
-- Returns nil and a reason when it can't.
local function ParseItem(text)
    text = strtrim(text or "")
    if text == "" then return nil, "type an item name or ID, or drag an item in." end
    local id = tonumber(text:match("item:(%d+)") or text:match("^%d+$"))
    if id then
        if C_Item.GetItemInfoInstant(id) then return id end
        return nil, "there's no item with ID " .. id .. "."
    end
    id = C_Item.GetItemInfoInstant(text)
    if id then return id end

    -- Part of a name: look through what you're carrying (and the bank if it's open)
    local want, found, several = text:lower(), nil, false
    local function Check(info)
        local name = C_Item.GetItemInfo(info.itemID)
        name = name and name:lower()
        if name == want then
            found, several = info.itemID, false
            return true
        elseif name and name:find(want, 1, true) and info.itemID ~= found then
            several = several or found ~= nil
            found = found or info.itemID
        end
    end
    EachItem(BAGS, Check)
    if bankOpen then EachItem(BANK, Check) end
    if several then return nil, "more than one item matches \"" .. text .. "\". Type more of the name." end
    if found then return found end
    return nil, "can't find \"" .. text .. "\". Drag the item in, or use its item ID."
end

---------------------------------------------------------------------------
-- Window
---------------------------------------------------------------------------
local ROW_H = 34
local WIDTH = 500
local window

local function MakeNumberInput(parent, width)
    local box, e = T.MakeInput(parent, 24)
    box:SetWidth(width)
    e:SetNumeric(true)
    e:SetMaxLetters(4)
    e:SetJustifyH("CENTER")
    return box, e
end

local function BuildWindow()
    local w = T.MakeWindow("BankRestockWindow", WIDTH, 492, "Bank Restock", ICON)
    window = w
    w:SetPoint("CENTER")
    T.MakeMovable(w)

    -- Drop an item anywhere on the window to add it
    local itemEdit, minEdit
    local function DropItem()
        local kind, id = GetCursorInfo()
        if kind ~= "item" then return false end
        ClearCursor()
        AddItem(id, tonumber(minEdit:GetText()))
        minEdit:SetText("")
        return true
    end
    local function AcceptDrops(f)
        f:EnableMouse(true)
        f:HookScript("OnReceiveDrag", DropItem)
        f:HookScript("OnMouseUp", DropItem)
    end
    AcceptDrops(w)

    local auto = T.MakeCheck(w, "Restock when I open the bank")
    auto:SetPoint("TOPLEFT", 16, -78)
    auto.onClick = function(_, on) db.auto = on end
    T.Tip(auto, "Restock when I open the bank", "Hold Shift while opening the bank to skip it once.")
    local chat = T.MakeCheck(w, "Report in chat")
    chat:SetPoint("TOPLEFT", 270, -78)
    chat.onClick = function(_, on) db.chat = on end

    local alert = T.MakeCheck(w, "Alert me when the bank runs low")
    alert:SetPoint("TOPLEFT", 16, -101)
    alert.onClick = function(_, on) db.alert = on end
    T.Tip(alert, "Alert me when the bank runs low", "Set a number under \"Alert below\" for each item you want to be told about.")

    -- Add row
    local itemBox
    itemBox, itemEdit = T.MakeInput(w, 26)
    itemBox:SetPoint("TOPLEFT", 16, -128)
    itemBox:SetWidth(330)
    local hint = T.FS(itemBox, 11, C.dim)
    hint:SetPoint("LEFT", 9, 0)
    hint:SetText("Drag an item here, or type a name or ID")
    itemEdit:HookScript("OnTextChanged", function(self) hint:SetShown(self:GetText() == "") end)
    AcceptDrops(itemEdit)
    w.itemEdit = itemEdit

    local minBox
    minBox, minEdit = MakeNumberInput(w, 56)
    minBox:SetHeight(26)
    minBox:SetPoint("LEFT", itemBox, "RIGHT", 8, 0)
    local minHint = T.FS(minBox, 11, C.dim)
    minHint:SetPoint("CENTER")
    minHint:SetText("Min")
    minEdit:HookScript("OnTextChanged", function(self) minHint:SetShown(self:GetText() == "") end)
    T.Tip(minEdit, "Minimum", "The least you want in your bags. Leave it empty for one full stack.")

    local function AddTyped()
        local id, why = ParseItem(itemEdit:GetText())
        if not id then Print(why) return end
        AddItem(id, tonumber(minEdit:GetText()))
        itemEdit:SetText("")
        minEdit:SetText("")
        itemEdit:ClearFocus()
        minEdit:ClearFocus()
    end
    itemEdit:SetScript("OnEnterPressed", AddTyped)
    minEdit:SetScript("OnEnterPressed", AddTyped)
    itemEdit:SetScript("OnTabPressed", function() minEdit:SetFocus() end)
    minEdit:SetScript("OnTabPressed", function() itemEdit:SetFocus() end)
    local add = T.TextButton(w, "Add")
    add:SetSize(66, 26)
    add:SetPoint("LEFT", minBox, "RIGHT", 8, 0)
    add:SetScript("OnClick", AddTyped)

    -- Column titles
    local function Head(text, x)
        local fs = T.FS(w, 10, C.dim)
        fs:SetPoint("TOP", w, "TOPLEFT", x, -166)
        fs:SetText(text)
    end
    local itemHead = T.FS(w, 10, C.dim)
    itemHead:SetPoint("TOPLEFT", 24, -166)
    itemHead:SetText("Item")
    Head("Bags", 264)
    Head("Bank", 308)
    Head("Minimum", 358)
    Head("Alert below", 420)

    -- List
    local panel = T.Panel(w)
    panel:SetPoint("TOPLEFT", 16, -182)
    panel:SetPoint("BOTTOMRIGHT", -16, 48)
    local sf, content = T.MakeScroll(panel, WIDTH - 50)
    sf:SetPoint("TOPLEFT", 4, -4)
    sf:SetPoint("BOTTOMRIGHT", -14, 4)
    AcceptDrops(sf)
    local empty = T.FS(panel, 12, C.dim)
    empty:SetPoint("CENTER")
    empty:SetText("Nothing here yet.\nDrag a potion or food from your bags onto this window.")

    local rows = {}
    local function MakeRow(i)
        local r = CreateFrame("Frame", nil, content)
        r:SetSize(WIDTH - 50, ROW_H)
        r:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
        AcceptDrops(r)
        r:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            GameTooltip:SetItemByID(self.entry.id)
            GameTooltip:Show()
        end)
        r:SetScript("OnLeave", function() GameTooltip:Hide() end)
        r.icon = r:CreateTexture(nil, "ARTWORK")
        r.icon:SetSize(24, 24)
        r.icon:SetPoint("LEFT", 4, 0)
        r.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        r.name = T.FS(r, 12)
        r.name:SetPoint("LEFT", 36, 0)
        r.name:SetWidth(186)
        r.name:SetJustifyH("LEFT")
        r.name:SetWordWrap(false)
        r.bags = T.FS(r, 12)
        r.bags:SetPoint("CENTER", r, "LEFT", 244, 0)
        r.bank = T.FS(r, 12, C.dim)
        r.bank:SetPoint("CENTER", r, "LEFT", 288, 0)

        -- A number box; save(entry, value) gets nil when it was left empty
        local function NumberField(x, save)
            local box, e = MakeNumberInput(r, 48)
            box:SetPoint("CENTER", r, "LEFT", x, 0)
            e:HookScript("OnEditFocusGained", function(self)
                self.editing = r.entry
                self:HighlightText()
            end)
            e:HookScript("OnEditFocusLost", function(self)
                local entry = self.editing
                self.editing = nil
                self:HighlightText(0, 0)
                if entry then save(entry, tonumber(self:GetText())) end
                RefreshWindow()
            end)
            e:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
            e:SetScript("OnEscapePressed", function(self)
                self.editing = nil   -- keep the old number
                self:ClearFocus()
            end)
            return e
        end
        r.min = NumberField(338, function(entry, v) if v then entry.min = v end end)
        T.Tip(r.min, "Minimum", "The least you want in your bags. 0 only watches the bank.")
        r.low = NumberField(400, function(entry, v) entry.low = v and v > 0 and v or nil end)
        T.Tip(r.low, "Alert below", "Alerts you when the bank has fewer than this after restocking. Leave it empty for no alert.")

        local x = T.TextButton(r, "x", 12)
        x:SetSize(20, 20)
        x:SetPoint("RIGHT", -2, 0)
        T.Tip(x, "Remove from the list")
        x:SetScript("OnClick", function()
            local entry = r.entry
            for _, other in ipairs(rows) do
                other.min:ClearFocus()
                other.low:ClearFocus()
            end
            local _, at = FindEntry(entry.id)
            if at then table.remove(list, at) end
            RefreshWindow()
        end)
        rows[i] = r
        return r
    end

    local now = T.TextButton(w, "Restock now")
    now:SetWidth(110)
    now:SetPoint("BOTTOMLEFT", 16, 14)
    now:SetScript("OnClick", function() Restock(true) end)
    local done = T.TextButton(w, "Done")
    done:SetWidth(80)
    done:SetPoint("BOTTOMRIGHT", -16, 14)
    done:SetScript("OnClick", function() w:Hide() end)

    RefreshWindow = function()
        if not w:IsShown() then return end
        w.sub:SetText("Keeps " .. UnitName("player") .. "'s bags stocked from the bank")
        auto:SetChecked(db.auto)
        chat:SetChecked(db.chat)
        alert:SetChecked(db.alert)
        now:SetEnabled(bankOpen)
        empty:SetShown(#list == 0)
        for i, entry in ipairs(list) do
            local r = rows[i] or MakeRow(i)
            r.entry = entry
            local have = CountIn(BAGS, entry.id)
            -- The game remembers bank counts while you're away from it
            local inBank = bankOpen and CountIn(BANK, entry.id)
                or math.max(0, (C_Item.GetItemCount(entry.id, true) or 0) - (C_Item.GetItemCount(entry.id) or 0))
            r.icon:SetTexture(C_Item.GetItemIconByID(entry.id) or "Interface\\Icons\\INV_Misc_QuestionMark")
            r.name:SetText(ItemName(entry.id))
            r.bags:SetText(have)
            local c = have >= entry.min and C.good or C.bad
            r.bags:SetTextColor(c[1], c[2], c[3])
            r.bank:SetText(inBank)
            c = entry.low and (inBank < entry.low and C.bad or C.good) or C.dim
            r.bank:SetTextColor(c[1], c[2], c[3])
            if not r.min:HasFocus() then r.min:SetText(entry.min) end
            if not r.low:HasFocus() then r.low:SetText(entry.low or "") end
            r:Show()
        end
        for i = #list + 1, #rows do rows[i]:Hide() end
        content:SetHeight(math.max(1, #list * ROW_H))
    end
    w:SetScript("OnShow", function() RefreshWindow() end)
    w:Hide()
end

local function ToggleWindow()
    if not list then return end
    if not window then BuildWindow() end
    window:SetShown(not window:IsShown())
end

-- Shift-clicking an item puts its link in the item box while you're typing there
local function LinkClicked(link)
    if window and window:IsShown() and window.itemEdit:HasFocus() and type(link) == "string" and link:find("item:", 1, true) then
        window.itemEdit:SetText(link)
    end
end
if ChatFrameUtil and ChatFrameUtil.InsertLink then hooksecurefunc(ChatFrameUtil, "InsertLink", LinkClicked) end
if ChatEdit_InsertLink then hooksecurefunc("ChatEdit_InsertLink", LinkClicked) end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local frame = CreateFrame("Frame")
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_LOGIN", "BANKFRAME_OPENED", "BANKFRAME_CLOSED", "BAG_UPDATE_DELAYED", "GET_ITEM_INFO_RECEIVED" }) do
    frame:RegisterEvent(e)
end
frame:SetScript("OnEvent", function(self, event, name)
    if event == "ADDON_LOADED" then
        if name ~= ADDON_NAME then return end
        BankRestockDB = BankRestockDB or {}
        db = BankRestockDB
        for k, v in pairs(DEFAULTS) do
            if db[k] == nil then db[k] = v end
        end
        db.chars = db.chars or {}
        self:UnregisterEvent("ADDON_LOADED")
    elseif event == "PLAYER_LOGIN" then
        local key = UnitName("player") .. "-" .. GetRealmName()
        db.chars[key] = db.chars[key] or {}
        list = db.chars[key]
    elseif event == "BANKFRAME_OPENED" then
        bankOpen = true
        visit = visit + 1
        local this = visit
        local skip = IsShiftKeyDown()
        C_Timer.After(START_DELAY, function()
            if not bankOpen or visit ~= this then return end
            -- A restock checks the bank's stock itself when it's done
            if not (db.auto and not skip and Restock(false)) and not run then CheckStock() end
        end)
        if RefreshWindow then RefreshWindow() end
    elseif event == "BANKFRAME_CLOSED" then
        bankOpen = false
        Finish(true)
        if RefreshWindow then RefreshWindow() end
    elseif RefreshWindow then
        RefreshWindow()
    end
end)

---------------------------------------------------------------------------
-- Slash commands and minimap button
---------------------------------------------------------------------------
SLASH_BANKRESTOCK1 = "/bankrestock"
SLASH_BANKRESTOCK2 = "/restock"
SlashCmdList.BANKRESTOCK = function(msg)
    local cmd = (msg or ""):lower():match("^%s*(%S*)")
    if cmd == "" or cmd == "config" then
        ToggleWindow()
    elseif cmd == "now" then
        Restock(true)
    elseif cmd == "on" or cmd == "off" then
        db.auto = (cmd == "on")
        Print(db.auto and "restocks when you open the bank." or "only restocks when you press Restock now.")
        if RefreshWindow then RefreshWindow() end
    else
        Print("/restock (open the list) | now | on | off")
    end
end

T.AddLauncher({
    name = "Bank Restock",
    icon = ICON,
    desc = "Tops up your consumables from the bank",
    onClick = ToggleWindow,
})
