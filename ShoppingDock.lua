---------------------------------------------------------
--  ShoppingDock - the dock (embeddable core)
--  Author: Dranged
---------------------------------------------------------
-- A panel docked to the auction house's right edge that works through an Auctionator shopping
-- list one item at a time. For the current item it searches the AH, shows what buying the rest
-- costs now against what the list expected, and Buy buys it: a commodity in one purchase for
-- the whole amount, separate auctions (items that don't stack) one at a time. Then the next item.
--
-- Lists live in Auctionator's saved lists. The dock reads them and changes one only when asked to
-- here: New makes a list, the Add item box puts an item on it, a right-click on a plan row takes
-- one off (and it writes craft lists itself). What an item was expected to cost comes from the
-- plan the list's maker registered (ShoppingDock.SetListPlan), else from Auctionator's price when
-- the dock first saw the list ("Listed at").
--
-- This file runs on its own: other addons can copy it in. Every copy loads, but only one runs.
-- The newest MINOR takes the global ShoppingDock table (the same MINOR: whichever loaded first),
-- and every handler below checks Active() first, so copies never fight over the dock.
-- Progress and plans live in the SavedVariable ShoppingDockDB, which each host declares.
--
-- Buying needs a click (the game only allows a purchase from one). A commodity is two clicks:
-- Buy now asks the AH for the exact price (StartCommoditiesPurchase), then Confirm buys at it.
--
-- Buying by price: with "Buy all at or under" ticked the amount is everything listed at or under
-- the price typed, whatever the list said. The clicks stay the same: a commodity is one Buy now
-- and one Confirm for the lot, separate auctions are one click each. A spend target caps it: the
-- cheapest of them, until that much has been spent on the item.

local MINOR = 31

local _, NS = ...
NS = type(NS) == "table" and NS or {}

local old = _G.ShoppingDock
if type(old) == "table" and (tonumber(old.MINOR) or 0) >= MINOR then return end

local SD = { MINOR = MINOR, OpenSettings = old and old.OpenSettings }
_G.ShoppingDock = SD
if old and type(old._Retire) == "function" then pcall(old._Retire) end

local function Active() return _G.ShoppingDock == SD end

local CALLER = "ShoppingDock"
-- C_AuctionHouse, looked up when used (not when this file loads)
local AH = setmetatable({}, { __index = function(_, k) return C_AuctionHouse and C_AuctionHouse[k] end })
local W, ROW_H, MAX_ROWS, LIST_TOP, FOOT = 380, 18, 40, 322, 40
local GREY, GREEN, RED, GOLD = "|cff8a8a8a", "|cff40ff40", "|cffff5050", "|cffffd100"
local ICON_DONE = "Interface\\RaidFrame\\ReadyCheck-Ready"
local BUY_TIMEOUT = 8 -- seconds a purchase waits for its answer before the dock checks again
local CHECK_WAIT = 5 -- after an AH error or no answer, seconds more to wait for a success signal
local LATE_WINDOW = 120 -- seconds a success signal still counts a purchase the dock gave up on
local SCAN_TIMEOUT = 5 -- seconds a list rescan waits on one item before moving on
local MORE_MAX = 10 -- times one search asks the AH for more listings under a price limit

local panel
local atAH = false
-- the current item: phase = idle | find (looking up an unknown item's ID) | search | start
-- (a commodity: Buy now asks for the quote) | price (waiting for the quote) | ready | buying |
-- checking (an AH error or no answer: waiting a little longer for a success signal) | none
local state = { phase = "idle" }

local function Print(msg)
  DEFAULT_CHAT_FRAME:AddMessage("|cffffd100ShoppingDock|r: " .. tostring(msg))
end

-- errors inside handlers: the first few go to chat, the rest are dropped
local errors = 0
local function Log(where, err)
  errors = errors + 1
  if errors <= 3 then Print("|cffff5050error in " .. where .. ":|r " .. tostring(err)) end
end

local function Money(copper)
  copper = math.floor((copper or 0) + 0.5)
  if GetMoneyString then return GetMoneyString(copper, true) end
  return tostring(copper) .. "c"
end

local function Tip(frame, title, text)
  frame:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText(title)
    GameTooltip:AddLine(text, 1, 1, 1, true)
    GameTooltip:Show()
  end)
  frame:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

-- The game's own tooltip for an item, with room for the dock's lines after it. Without an ID
-- (an item not looked up yet) it's just the name. The caller shows it.
local function ItemTip(frame, id, name)
  GameTooltip:SetOwner(frame, "ANCHOR_LEFT")
  if not (id and GameTooltip.SetItemByID and pcall(GameTooltip.SetItemByID, GameTooltip, id)) then
    GameTooltip:SetText(name or "")
  end
end

local function Button(parent, text, w, h, onClick)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(w, h)
  b:SetText(text)
  if onClick then b:SetScript("OnClick", onClick) end
  -- the host's house kit skins it, when there is one
  if NS.ThemeRegisterButton then pcall(NS.ThemeRegisterButton, b) end
  return b
end

------------------------------------------------------------------------------------------------
-- Saved data: ShoppingDockDB = { enabled, active = listName, lists = { [listName] = L }, ... }
--   L = { items = { [key] = rec }, plan = { [itemID] = { qty, planned, name } }, forgotten,
--         focus = key of the item picked from the plan rows, source = the addon that made it }
--   rec = { id, bought, spent, base (price each when first seen), want (amount set here), skipped,
--           limit (copper each, typed here), all (buy everything at or under the limit),
--           budget (the spend target typed here: copper in all; 0 = none, over the plan's) }
--   L.craft (a craft list, from SetCraftList) = { id, name, icon, makes, count, sell, reagents =
--     { { id, name, per, have, price, vendor } } }: one craft's reagents and how many crafts; what
--     to buy is per x count - have. count is kept here, so the dock opens on the last one you set.
-- Only touched from PLAYER_LOGIN on: SavedVariables load after this file runs.

function SD.DB()
  local db = _G.ShoppingDockDB
  if type(db) ~= "table" then
    db = {}
    _G.ShoppingDockDB = db
  end
  if type(db.lists) ~= "table" then db.lists = {} end
  return db
end
local Store = SD.DB

local function Track(name, fresh)
  local s = Store()
  if fresh or not s.lists[name] then s.lists[name] = { items = {}, plan = {} } end
  local L = s.lists[name]
  L.items, L.plan = L.items or {}, L.plan or {}
  return L
end

function SD.IsEnabled() return Store().enabled ~= false end

------------------------------------------------------------------------------------------------
-- Auctionator's lists (read only)

local function RawLists()
  local t = AUCTIONATOR_SHOPPING_LISTS
  local out = {}
  if type(t) ~= "table" then return out end
  for _, l in ipairs(t) do
    if type(l) == "table" and type(l.name) == "string" and not l.isTemporary and type(l.items) == "table" then
      out[#out + 1] = l
    end
  end
  return out
end

-- the lists the dock offers: Auctionator's, less the ones you told it to forget
local function DockLists()
  local out, lists = {}, Store().lists
  for _, l in ipairs(RawLists()) do
    local L = lists[l.name]
    if not (L and L.forgotten) then out[#out + 1] = l end
  end
  return out
end

local function FindRaw(name)
  for _, l in ipairs(RawLists()) do
    if l.name == name then return l end
  end
end

-- '"Linen Cloth";;;;;;;;;;;;;20' -> "Linen Cloth", 20 (the amount is nil when the list has none)
local function ParseTerm(str)
  local api = Auctionator and Auctionator.API and Auctionator.API.v1
  if api and api.ConvertFromSearchString then
    local ok, term = pcall(api.ConvertFromSearchString, CALLER, str)
    if ok and type(term) == "table" and type(term.searchString) == "string" then
      local name = term.searchString:gsub('^"(.*)"$', "%1")
      return name, tonumber(term.quantity)
    end
  end
  local name = str:match('^"([^"]+)"') or str:match("^([^;]+)")
  return name, nil
end

-- AuctionatorSync's name book, when it's installed: [itemID] = { name, quality, reqLevel }.
-- Read only. Unknown names fall back to the AH's browse-by-name search.
local function SyncNames()
  local db = _G.AuctionatorSyncDB
  return type(db) == "table" and type(db.names) == "table" and db.names or nil
end

-- item name (lower case) -> item ID: from plans, AuctionatorSync's name book and the item cache
local nameIndex
local function IndexName(name, id)
  if nameIndex and name and id then nameIndex[name:lower()] = id end
end

local function IdForName(name)
  if not name or name == "" then return nil end
  local lower = name:lower()
  if not nameIndex then
    nameIndex = {}
    for id, e in pairs(SyncNames() or {}) do
      local n = type(e) == "table" and (e[1] or e.name)
      if type(n) == "string" and tonumber(id) then nameIndex[n:lower()] = tonumber(id) end
    end
    for _, L in pairs(Store().lists) do
      for id, p in pairs(L.plan or {}) do
        if type(p) == "table" and type(p.name) == "string" then nameIndex[p.name:lower()] = id end
      end
    end
  end
  if nameIndex[lower] then return nameIndex[lower] end
  local info = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
  if info then
    local ok, id = pcall(info, name)
    if ok and type(id) == "number" then
      nameIndex[lower] = id
      return id
    end
  end
end

local function ItemName(id)
  local n = C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)
  if not n and GetItemInfo then n = GetItemInfo(id) end
  if not n then
    local book = SyncNames()
    local e = book and book[id]
    n = type(e) == "table" and e[1] or nil
  end
  return n
end

local function AuctionPrice(id)
  local api = Auctionator and Auctionator.API and Auctionator.API.v1
  if not (id and api and api.GetAuctionPriceByItemID) then return nil end
  local ok, p = pcall(api.GetAuctionPriceByItemID, CALLER, id)
  return ok and tonumber(p) or nil
end

-- The list as the dock works through it: { { key, name, qty, rec, plan }, ... } in list order.
-- Fills in what it can on the way: item IDs, and the price each when the list was first seen.
local function Items(name)
  local raw = name and FindRaw(name)
  if not raw then return nil end
  local L = Track(name)
  local out, byKey = {}, {}
  if L.craft then
    -- a craft list: its reagents, in the recipe's order. Vendor ones aren't bought here (the
    -- craft header lists them); one you have enough of is on the plan, already ticked.
    local c = L.craft
    for _, r in ipairs(c.reagents) do
      if not r.vendor then
        local nm = r.name or ItemName(r.id) or ("item " .. r.id)
        local key = nm:lower()
        local rec = L.items[key]
        if not rec then
          rec = { bought = 0, spent = 0 }
          L.items[key] = rec
        end
        rec.id = r.id
        local x = { key = key, name = nm, rec = rec, craft = r, qty = math.max(0, r.per * c.count - (r.have or 0)) }
        if r.price then x.plan = { qty = 1, planned = r.price } end
        if not rec.base then rec.base = AuctionPrice(r.id) end
        out[#out + 1] = x
      end
    end
    return out, L
  end
  for _, str in ipairs(raw.items) do
    if type(str) == "string" then
      local itemName, qty = ParseTerm(str)
      if itemName and itemName ~= "" then
        local key = itemName:lower()
        local x = byKey[key]
        if x then
          if qty then x.qty = (x.qty or 0) + qty end -- the same item twice: one row, both amounts
        else
          local rec = L.items[key]
          if not rec then
            rec = { bought = 0, spent = 0 }
            L.items[key] = rec
          end
          rec.id = rec.id or IdForName(itemName)
          x = { key = key, name = itemName, qty = qty, rec = rec }
          byKey[key] = x
          out[#out + 1] = x
        end
      end
    end
  end
  for _, x in ipairs(out) do
    local rec = x.rec
    if rec.id then
      x.plan = L.plan[rec.id]
      if not rec.base then rec.base = AuctionPrice(rec.id) end
    end
  end
  return out, L
end

local function Want(x) return x.rec.want or x.qty or 1 end
local function IsDone(x) return x.rec.skipped or x.rec.bought >= Want(x) end

-- What the list expects one of this item to cost: the price from the last Rescan list, else the
-- maker's plan, else the price when the dock first saw the list.
local function Each(x)
  if x.rec.expect then return x.rec.expect end
  local p = x.plan
  if p and p.planned and (p.qty or 0) > 0 then return p.planned / p.qty end
  return x.rec.base
end

local function PlannedFor(x, n)
  local each = Each(x)
  return each and each * n or nil
end

local function Diff(actual, planned)
  if not (actual and planned) then return "" end
  local d = actual - planned
  if math.abs(d) < 1 then return GREY .. "as expected|r" end
  if d > 0 then return RED .. "+" .. Money(d) .. " over|r" end
  return GREEN .. Money(-d) .. " under|r"
end

-- Delete a list from Auctionator (its ListManager, as Auctionator's own Delete button does).
-- True when it's gone.
local function DeleteFromAuctionator(name)
  local lm = Auctionator and Auctionator.Shopping and Auctionator.Shopping.ListManager
  if not (lm and lm.GetIndexForName and lm.Delete) then return false end
  local ok = pcall(function()
    if lm:GetIndexForName(name) then lm:Delete(name) end
  end)
  return ok and not FindRaw(name)
end

-- Lists forgotten before Forget list deleted them (0.5.x), or while Auctionator wasn't ready:
-- delete them now.
local function DeleteForgotten()
  local s = Store()
  for name, L in pairs(s.lists) do
    if type(L) == "table" and L.forgotten and FindRaw(name) and DeleteFromAuctionator(name) then
      s.lists[name] = nil
    end
  end
end

local function ActiveName()
  local s = Store()
  if s.active and FindRaw(s.active) then return s.active end
  s.active = nil
  return nil
end

-- The item the dock is on: the one picked from the plan rows (L.focus) while it has some left,
-- then the next unfinished one after it, wrapping round. Nothing picked: the first unfinished.
local function Current()
  local items, L = Items(ActiveName())
  if not items then return nil end
  local start = 1
  if L and L.focus then
    for i, x in ipairs(items) do
      if x.key == L.focus then start = i break end
    end
  end
  for k = 0, #items - 1 do
    local i = (start - 1 + k) % #items + 1
    if not IsDone(items[i]) then return items[i], i, items end
  end
  return nil, nil, items
end

local function Remaining(x) return Want(x) - x.rec.bought end

-- Buying by price. The limit is copper each: the one typed in the dock, else the one the list's
-- maker put on its plan. With rec.all set the amount is everything listed at or under it. Not for
-- craft lists: their amounts come from the crafts count.
local function LimitOf(x) return x.rec.limit or (x.plan and x.plan.limit) or nil end

local function Limit(x)
  if x.craft or not x.rec.all then return nil end
  return LimitOf(x)
end

-- The spend target for an item bought by price, copper in all: the one typed in the dock, else
-- the one on the maker's plan. A typed 0 means none, over the plan's.
local function BudgetOf(x)
  local b = x.rec.budget
  if b == nil then b = x.plan and x.plan.budget end
  return b and b > 0 and b or nil
end

-- what's left of it (nil: no target)
local function Room(x)
  local b = BudgetOf(x)
  return b and math.max(0, b - x.rec.spent) or nil
end

-- The amount follows what a search found under the limit. Nothing under it: an item with some
-- bought is finished; one with none bought stays open, one short.
local function FollowLimit(x, count)
  local rec = x.rec
  rec.want = rec.bought + ((count == 0 and rec.bought == 0) and 1 or count)
end

-- how many of an item you have: bags and bank
local function Owned(id)
  local f = (C_Item and C_Item.GetItemCount) or GetItemCount
  if not (f and id) then return 0 end
  local ok, n = pcall(f, id, true)
  return ok and tonumber(n) or 0
end

-- A craft list's Auctionator list: every reagent still to buy at the current crafts count
-- (vendor ones left off). The dock writes it, through Auctionator's API, which replaces the list
-- under the same name; its list events for that name are ignored while it does (`writing`), so
-- the rewrite doesn't reset the list's progress.
local writing
local function WriteCraftList(name)
  local api = Auctionator and Auctionator.API and Auctionator.API.v1
  local L = Store().lists[name]
  if not (api and api.CreateShoppingList and api.ConvertToSearchString and L and L.craft) then return false end
  local terms = {}
  for _, r in ipairs(L.craft.reagents) do
    local need = math.max(0, r.per * L.craft.count - (r.have or 0))
    local nm = r.name or ItemName(r.id)
    if not r.vendor and need > 0 and nm then
      local ok, str = pcall(api.ConvertToSearchString, CALLER,
        { searchString = nm, isExact = true, categoryKey = "", quantity = need })
      terms[#terms + 1] = ok and str or ('"' .. nm .. '"')
    end
  end
  writing = name
  local ok, err = pcall(api.CreateShoppingList, CALLER, name, terms)
  writing = nil
  if not ok then Log("craft list", err) end
  return ok
end

-- the Auctionator list is rewritten a moment after the last change, not on every + click
local writeToken
local function QueueCraftWrite(name)
  local token = {}
  writeToken = token
  C_Timer.After(0.6, function()
    if writeToken == token and Active() then
      writeToken = nil
      WriteCraftList(name)
    end
  end)
end

local function FindItem(key)
  for _, x in ipairs(Items(ActiveName()) or {}) do
    if x.key == key then return x end
  end
end

-- what buying the rest of x costs now: total copper and how many the AH could cover.
-- nowFor is the amount it was for; once that changes the price is stale.
local function NoteNow(x, total, covered)
  x.rec.now = covered > 0 and total or nil
  x.rec.nowN = covered
  x.rec.nowFor = Remaining(x)
end

local function FreshNow(x) return x.rec.nowFor ~= nil and x.rec.nowFor == Remaining(x) end

------------------------------------------------------------------------------------------------
-- Searching, quoting and buying

local SORTS
local function Sorts()
  if not SORTS then
    SORTS = { { sortOrder = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0,
      reverseSort = false } }
  end
  return SORTS
end

local function Ready()
  return not AH.IsThrottledMessageSystemReady or AH.IsThrottledMessageSystemReady()
end

-- a quote we asked for and won't use: let the AH drop it
local function CancelQuote()
  if (state.phase == "price" or state.phase == "ready") and state.kind == "commodity" and AH.CancelCommoditiesPurchase then
    pcall(AH.CancelCommoditiesPurchase)
  end
end

local Refresh, UpdateButton, ForgetList, ResetList, NewList, AddItem, RemoveItem
local LinkList -- sharing a list in chat, near the end

local function SendQuery()
  if state.phase == "find" then
    if AH.SendBrowseQuery then
      pcall(AH.SendBrowseQuery, { searchString = state.name, sorts = Sorts(), filters = {}, itemClassFilters = {} })
    end
  elseif state.phase == "search" then
    if AH.SendSearchQuery and AH.MakeItemKey then
      pcall(function() AH.SendSearchQuery(AH.MakeItemKey(state.id), Sorts(), true) end)
    end
  end
end

local function Search()
  CancelQuote()
  local x = Current()
  if not x then
    state = { phase = "idle" }
    Refresh()
    return
  end
  if not (atAH and AH.SendSearchQuery) then
    state = { phase = "idle" }
    Refresh()
    return
  end
  if x.rec.id then
    state = { phase = "search", id = x.rec.id, key = x.key }
  else
    -- a name we can't turn into an item yet: ask the AH for it by name
    state = { phase = "find", name = x.name, key = x.key }
  end
  Refresh()
  if not Ready() then
    state.waiting = true -- sent on AUCTION_HOUSE_THROTTLED_SYSTEM_READY
    return
  end
  SendQuery()
end

local function OnBrowse()
  if state.phase ~= "find" then return end
  local x = Current()
  if not (x and x.key == state.key) then return end
  local results = AH.GetBrowseResults and AH.GetBrowseResults() or {}
  for _, r in ipairs(results) do
    local id = r.itemKey and r.itemKey.itemID
    local keyInfo = id and AH.GetItemKeyInfo and AH.GetItemKeyInfo(r.itemKey)
    local n = (keyInfo and keyInfo.itemName) or (id and ItemName(id))
    if n and n:lower() == x.key then
      x.rec.id = id
      IndexName(n, id)
      Search()
      return
    end
  end
  NoteNow(x, 0, 0)
  state = { phase = "none", key = x.key }
  Refresh()
end

-- What buying `need` costs from the commodity listings now (cheapest first, never your own):
-- total copper, and how many of `need` the AH has.
local function CommodityCover(id, need)
  local total, left = 0, need
  for i = 1, (AH.GetNumCommoditySearchResults(id) or 0) do
    local r = AH.GetCommoditySearchResultInfo(id, i)
    if r and r.unitPrice and r.quantity then
      local qty = r.quantity - (r.containsOwnerItem and (r.numOwnerItems or r.quantity) or 0)
      local take = math.min(qty, left)
      if take > 0 then total, left = total + take * r.unitPrice, left - take end
      if left <= 0 then break end
    end
  end
  return total, need - left
end

-- Separate auctions (items that don't stack). The game groups identical ones into one row:
-- `quantity` of them at buyoutAmount EACH, and a purchase buys one of them. The rows that can be
-- bought out, cheapest first, never your own: { auctionID, buyout (each), up (how many) }.
local function ItemRows(itemKey)
  local rows = {}
  for i = 1, (AH.GetNumItemSearchResults(itemKey) or 0) do
    local r = AH.GetItemSearchResultInfo(itemKey, i)
    if r and r.buyoutAmount and r.buyoutAmount > 0 and not r.containsOwnerItem then
      rows[#rows + 1] = { auctionID = r.auctionID, buyout = r.buyoutAmount, up = math.max(1, r.quantity or 1) }
    end
  end
  table.sort(rows, function(a, b) return a.buyout < b.buyout end)
  return rows
end

-- What buying `need` of them costs now: total copper, and how many of `need` the AH has.
local function ItemCover(itemKey, need)
  local total, left = 0, need
  for _, s in ipairs(ItemRows(itemKey)) do
    local take = math.min(s.up, left)
    if take > 0 then total, left = total + take * s.buyout, left - take end
    if left <= 0 then break end
  end
  return total, need - left
end

-- Commodity listings at or under `limit` each (never your own), cheapest first. With `room`
-- (what's left of a spend target) only as many as that pays for. Returns total copper, how many,
-- whether the AH may hold more under the limit than it has sent so far, and whether the spend
-- target cut the count short.
local function CommodityUnder(id, limit, room)
  local tiers, top = {}, nil
  for i = 1, (AH.GetNumCommoditySearchResults(id) or 0) do
    local r = AH.GetCommoditySearchResultInfo(id, i)
    if r and r.unitPrice and r.quantity then
      top = math.max(top or 0, r.unitPrice)
      if r.unitPrice <= limit then
        local qty = r.quantity - (r.containsOwnerItem and (r.numOwnerItems or r.quantity) or 0)
        if qty > 0 then tiers[#tiers + 1] = { each = r.unitPrice, qty = qty } end
      end
    end
  end
  table.sort(tiers, function(a, b) return a.each < b.each end)
  local total, count, capped = 0, 0, false
  for _, t in ipairs(tiers) do
    local take = t.qty
    if room then
      local can = math.max(0, math.floor((room - total) / t.each))
      if can < take then take, capped = can, true end
    end
    total, count = total + take * t.each, count + take
    if capped then break end
  end
  local more = not capped and top ~= nil and top <= limit and AH.HasFullCommoditySearchResults ~= nil
    and not AH.HasFullCommoditySearchResults(id)
  return total, count, more, capped
end

-- The same for separate auctions: total, how many, the cheapest of them (the one to buy next),
-- and whether the spend target cut the count short.
local function ItemUnder(itemKey, limit, room)
  local total, count, best, capped = 0, 0, nil, false
  for _, s in ipairs(ItemRows(itemKey)) do
    if s.buyout > limit then break end
    local take = s.up
    if room then
      local can = math.max(0, math.floor((room - total) / s.buyout))
      if can < take then take, capped = can, true end
    end
    if take > 0 then
      total, count = total + take * s.buyout, count + take
      best = best or s
    end
    if capped then break end
  end
  return total, count, best, capped
end

-- What a rescan keeps for an item: what buying the rest costs now and how many the AH covers.
-- For an item bought by price the amount is set from what is under the limit first.
local function CommodityNow(x, id)
  local limit = Limit(x)
  if not limit then return CommodityCover(id, Remaining(x)) end
  local total, count = CommodityUnder(id, limit, Room(x))
  FollowLimit(x, count)
  return total, count
end

local function ItemNow(x, itemKey)
  local limit = Limit(x)
  if not limit then return ItemCover(itemKey, Remaining(x)) end
  local total, count = ItemUnder(itemKey, limit, Room(x))
  FollowLimit(x, count)
  return total, count
end

-- A finished item bought by price that the player clicked back onto (its key). It stays open
-- with nothing to buy, so its price or spend target can be changed; anything else moves on.
local held

-- Leaving a held item: unless its search found some to buy, it goes back to finished.
local function Release()
  local key = held
  held = nil
  local x = key and FindItem(key)
  local found = state.key == key and (state.phase == "start" or state.phase == "price" or state.phase == "ready")
  if x and not found and x.rec.bought > 0 and Limit(x) then x.rec.want = x.rec.bought end
end

-- Bought by price, with some bought and nothing more to buy: nothing is left under the limit, or
-- the spend target is used up. The item is finished and the dock moves on, unless it is held.
local function LimitDone(x, limit, capped, kind)
  if held == x.key then
    x.rec.want = x.rec.bought + 1
    NoteNow(x, 0, 0)
    state = { phase = "none", id = x.rec.id, key = x.key, kind = kind, limit = limit, capped = capped }
    Refresh()
    return
  end
  Print(x.name .. ": " .. (capped and ("spend target of " .. Money(BudgetOf(x) or 0) .. " reached.")
    or ("nothing more at or under " .. Money(limit) .. " each.")))
  state = { phase = "idle" }
  Search()
end

-- Commodity listings for what's left of the item: what the cheapest of them would cost.
-- The exact quote waits for the Buy now click (StartCommoditiesPurchase wants one).
local function OnCommodity(id)
  local x = Current()
  if not (x and state.id == id) then return end
  local limit = Limit(x)
  -- bought by price, more listings can come in after the first answer: count again then
  if not (state.phase == "search" or state.phase == "none" or (limit and state.phase == "start")) then return end
  local need, total, covered, capped
  local asked = state.asked or 0
  if limit then
    local more
    total, covered, more, capped = CommodityUnder(id, limit, Room(x))
    if more and asked < MORE_MAX and AH.RequestMoreCommoditySearchResults then
      asked = asked + 1
      pcall(AH.RequestMoreCommoditySearchResults, id) -- answered with COMMODITY_SEARCH_RESULTS_ADDED
    end
    FollowLimit(x, covered)
    if covered == 0 and x.rec.bought > 0 then
      LimitDone(x, limit, capped, "commodity")
      return
    end
    need = covered
  else
    need = Remaining(x)
    total, covered = CommodityCover(id, need)
  end
  NoteNow(x, total, covered)
  if covered == 0 then
    state = { phase = "none", id = id, key = x.key, kind = "commodity", limit = limit, asked = asked,
      capped = capped }
  else
    state = { phase = "start", id = id, key = x.key, kind = "commodity", need = covered, estimate = total,
      short = covered < need, limit = limit, asked = asked, capped = capped }
  end
  Refresh()
end

-- Separate auctions: the cheapest one, one a click (see ItemRows). Bought by price: the cheapest
-- at or under the limit, until none is left or the spend target is used up.
local function OnItem(itemKey)
  local x = Current()
  if not (x and type(itemKey) == "table" and state.id == itemKey.itemID and state.phase == "search") then return end
  local limit = Limit(x)
  local total, count, best, capped
  if limit then
    total, count, best, capped = ItemUnder(itemKey, limit, Room(x))
    FollowLimit(x, count)
    if count == 0 and x.rec.bought > 0 then
      LimitDone(x, limit, capped, "item")
      return
    end
  else
    total, count = ItemCover(itemKey, Remaining(x))
    best = ItemRows(itemKey)[1]
  end
  NoteNow(x, total, count)
  if not best then
    state = { phase = "none", id = itemKey.itemID, key = x.key, kind = "item", limit = limit, capped = capped }
  else
    state = { phase = "ready", id = itemKey.itemID, key = x.key, kind = "item", auction = best, quote = best.buyout,
      need = 1, limit = limit, under = limit and count or nil, capped = capped }
  end
  Refresh()
end

-- The purchase waiting for its answer: { list, key, name, need, paid, kind, auctionID, t }.
-- An AH error or silence doesn't prove a purchase failed (the AH can send an error and still sell
-- it), so the dock never counts one as failed outright. It waits for a success signal: the AH's
-- purchase event, or the "You won an auction for ..." chat line. If none comes it searches again,
-- but keeps the purchase for LATE_WINDOW seconds so a late success still counts it once.
local pending

-- Bought by price: the item whose quote came back over what the search counted, so the dock
-- counted again. Kept so it does that once and not round in circles.
local moved

-- credit the pending purchase to its item, once
local function Settle()
  local p = pending
  pending = nil
  if not p then return end
  moved, held = nil, nil
  for _, x in ipairs(Items(p.list) or {}) do
    if x.key == p.key then
      x.rec.bought = x.rec.bought + p.need
      x.rec.spent = x.rec.spent + (p.paid or 0)
      break
    end
  end
  if state.phase == "buying" or state.phase == "checking" or state.key == p.key then
    state = { phase = "idle" }
    Search()
  else
    Refresh()
  end
  UpdateButton()
end

-- "You won an auction for %s" as a pattern; the item name comes back lower case, without its
-- link colours or a " (x235)" count
local WON_PATTERN
local function WonName(msg)
  if type(msg) ~= "string" then return end
  if not WON_PATTERN then
    local f = type(_G.ERR_AUCTION_WON_S) == "string" and _G.ERR_AUCTION_WON_S or "You won an auction for %s"
    local p = f:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
    p = p:gsub("%%s", "(.+)")
    WON_PATTERN = "^" .. p .. "$"
  end
  local name = msg:match(WON_PATTERN)
  if not name then return end
  name = name:gsub("|H.-|h%[?(.-)%]?|h", "%1"):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
  name = name:gsub("%s*%(x?%d+%)%s*$", "")
  return name:lower()
end

-- does this event say the pending purchase went through?
local function PurchaseSignal(e, a)
  local p = pending
  if GetTime() - p.t > LATE_WINDOW then
    pending = nil
    return false
  end
  if e == "COMMODITY_PURCHASE_SUCCEEDED" then return p.kind == "commodity" end
  if e == "AUCTION_HOUSE_PURCHASE_COMPLETED" then return p.kind == "item" and (a == nil or a == p.auctionID) end
  if e == "CHAT_MSG_SYSTEM" then
    local won = WonName(a)
    return won ~= nil and (won == p.key or won == (p.name or ""):lower())
  end
  return false
end

-- An error, or no answer: wait CHECK_WAIT more for a success signal before searching again.
local function Unsure(why)
  local st = state
  if st.phase ~= "buying" then return end
  st.phase = "checking"
  Refresh()
  C_Timer.After(CHECK_WAIT, function()
    if Active() and state == st and st.phase == "checking" then
      Print(why .. "; searching again. If the auction house says you won it, the dock counts it then.")
      Search()
    end
  end)
end

local function StartPending(x, kind)
  pending = { list = ActiveName(), key = x.key, name = x.name, need = state.need or 0, kind = kind,
    paid = kind == "item" and state.auction.buyout or state.quote,
    auctionID = kind == "item" and state.auction.auctionID or nil, t = GetTime() }
  local st = state
  C_Timer.After(BUY_TIMEOUT, function()
    if Active() and state == st and st.phase == "buying" then Unsure("no answer from the auction house") end
  end)
end

-- Over-price warning: a buy that costs WarnAt() times what the list planned for one, or more,
-- asks first. ShoppingDockDB.warnAt: nil = WARN_DEFAULT, 0 = off.
local WARN_DEFAULT = 1.5
local function WarnAt()
  local v = Store().warnAt
  if v == nil then return WARN_DEFAULT end
  return v
end

-- How many times the planned price one of the current buy costs, when that's at or over the warn
-- line: ratio, price each, planned each. Nil when under it, off, or there's no plan to go by.
-- Bought by price, a price at or under the player's own limit doesn't warn: they chose it.
local function OverBy(x)
  local at = WarnAt()
  if not (x and at and at > 0) then return nil end
  local planned = Each(x)
  if not planned or planned <= 0 then return nil end
  local each
  if state.phase == "ready" and state.kind == "item" and state.auction then
    each = state.auction.buyout
  elseif state.phase == "ready" and state.kind == "commodity" and state.quote and (state.need or 0) > 0 then
    each = state.quote / state.need
  elseif state.phase == "start" and state.estimate and (state.need or 0) > 0 then
    each = state.estimate / state.need
  end
  if not each then return nil end
  local limit = Limit(x)
  if limit and each <= limit then return nil end
  local r = each / planned
  if r >= at then return r, each, planned end
end

-- "(2.3x)" in red after the Buy button's label, when over the warn line
local function OverTag(x)
  local r = OverBy(x)
  return r and ("  " .. RED .. string.format("(%.1fx)", r) .. "|r") or ""
end

-- Buys the player said yes to over the warn line: price each per list and item, for this session.
-- Another at that price or less doesn't ask again; a dearer one does.
local overOK = {}
local function OverKey(x) return tostring(ActiveName()) .. "\1" .. tostring(x.key) end

local BuyClick

-- Ask before a buy over the warn line. Yes runs BuyClick again from the popup's button, which
-- is a click, so the game still allows the purchase.
local function AskOver(x, r, each, planned)
  local st = state
  StaticPopupDialogs["SHOPPINGDOCK_OVER"] = {
    text = tostring(x.name) .. " costs " .. Money(each) .. " each: " .. string.format("%.1f", r)
      .. " times the " .. Money(planned) .. " the list planned.\n\nBuy it anyway?",
    button1 = "Buy anyway",
    button2 = CANCEL or "Cancel",
    OnAccept = function()
      if not Active() or state ~= st or state.phase ~= "ready" then
        Print("the price changed while asking; check it and press Buy again.")
        return
      end
      overOK[OverKey(x)] = each
      BuyClick()
    end,
    timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
  }
  StaticPopup_Show("SHOPPINGDOCK_OVER")
end

-- The Buy button (a click: the game only buys from one).
BuyClick = function()
  if not Active() then return end
  local x = Current()
  if not x then return end
  local ph = state.phase
  if (ph == "start" or ph == "price") and state.kind == "commodity" then
    -- set "price" first: the quote can come back inside the call
    state.phase = "price"
    local ok = AH.StartCommoditiesPurchase and pcall(AH.StartCommoditiesPurchase, state.id, state.need)
    if not ok and state.phase == "price" then state.phase = "start" end
    Refresh()
  elseif ph == "ready" and (state.kind == "commodity" or state.auction) and OverBy(x)
      and select(2, OverBy(x)) > (overOK[OverKey(x)] or 0) then
    AskOver(x, OverBy(x))
  elseif ph == "ready" and state.kind == "commodity" then
    if GetMoney and state.quote and GetMoney() < state.quote then
      Print("not enough gold for that.")
      return
    end
    state.phase = "buying"
    StartPending(x, "commodity")
    pcall(AH.ConfirmCommoditiesPurchase, state.id, state.need)
    Refresh()
  elseif ph == "ready" and state.kind == "item" and state.auction then
    if GetMoney and GetMoney() < state.auction.buyout then
      Print("not enough gold for that.")
      return
    end
    state.phase = "buying"
    StartPending(x, "item")
    pcall(AH.PlaceBid, state.auction.auctionID, state.auction.buyout)
    Refresh()
  elseif ph == "none" or ph == "idle" or ph == "search" or ph == "find" then
    Search()
  end
end

local function Skip()
  if not Active() then return end
  local x = Current()
  if x then
    -- a finished item opened again to look for more: Skip closes it as bought, not as skipped
    if held == x.key and x.rec.bought > 0 then x.rec.want = x.rec.bought else x.rec.skipped = true end
  end
  held = nil
  Search()
end

-- Put the dock on another list.
local function SelectList(name)
  if not (Active() and type(name) == "string" and FindRaw(name)) then return end
  Release()
  Store().active = name
  Track(name).forgotten = nil
  if panel then
    panel.scrolled = false
    panel.offset = 0
  end
  Search()
end

-- A plan row was clicked: work on that item next. A skipped item comes back; a bought one
-- has nothing left to work on. Not while a purchase is waiting for its answer.
local function FocusItem(key)
  local name = ActiveName()
  if not (Active() and name and key) or state.phase == "buying" or state.phase == "checking" then return end
  local x = FindItem(key)
  if not x then return end
  if held ~= key then Release() end
  x.rec.skipped = nil
  if IsDone(x) then
    -- bought by price: look for more under the limit, and stay on it if there is none, so the
    -- price or the spend target can be changed. Anything else bought has nothing left.
    if not Limit(x) then return end
    x.rec.want = x.rec.bought + 1
    held = key
  end
  Track(name).focus = key
  if panel then panel.scrolled = true end
  Search()
end

------------------------------------------------------------------------------------------------
-- Rescanning the whole list: every item not yet bought is searched in turn, and what buying the
-- rest of it would cost now is kept on its row (rec.now). The current item's own search keeps
-- it up to date too. rec.nowFor is the amount that price was for: once the amount changes, the
-- price is stale and isn't shown.

local function ScanSend()
  local S = state.scan
  if S.mode == "find" then
    if AH.SendBrowseQuery then
      pcall(AH.SendBrowseQuery, { searchString = S.name, sorts = Sorts(), filters = {}, itemClassFilters = {} })
    end
  elseif AH.SendSearchQuery and AH.MakeItemKey then
    pcall(function() AH.SendSearchQuery(AH.MakeItemKey(S.id), Sorts(), true) end)
  end
end

local function ScanNext()
  local S = state.scan
  if state.phase ~= "scan" or not S then return end
  while true do
    S.i = S.i + 1
    local key = S.keys[S.i]
    if not key then
      -- done: back to the current item
      state = { phase = "idle" }
      Search()
      return
    end
    local x = FindItem(key)
    if x and not IsDone(x) then
      S.key, S.name, S.id = key, x.name, x.rec.id
      S.mode = x.rec.id and "search" or "find"
      break
    end
  end
  -- an item the AH never answers for doesn't stop the scan
  local token = {}
  S.token = token
  C_Timer.After(SCAN_TIMEOUT, function()
    if Active() and state.scan == S and S.token == token then ScanNext() end
  end)
  if Ready() then ScanSend() else S.waiting = true end
  Refresh()
end

local function StartScan()
  if not (Active() and atAH and AH.SendSearchQuery) then return end
  CancelQuote()
  local keys = {}
  for _, x in ipairs(Items(ActiveName()) or {}) do
    if not IsDone(x) then keys[#keys + 1] = x.key end
  end
  if #keys == 0 then return end
  state = { phase = "scan", scan = { keys = keys, i = 0 } }
  ScanNext()
end

local function StopScan()
  if state.phase == "scan" then
    state = { phase = "idle" }
    Search()
  end
end

-- scan answers; each returns true when it used the event
local function ScanBrowse()
  local S = state.scan
  if not (S and S.mode == "find") then return false end
  local x = FindItem(S.key)
  if x then
    for _, r in ipairs(AH.GetBrowseResults and AH.GetBrowseResults() or {}) do
      local id = r.itemKey and r.itemKey.itemID
      local keyInfo = id and AH.GetItemKeyInfo and AH.GetItemKeyInfo(r.itemKey)
      local n = (keyInfo and keyInfo.itemName) or (id and ItemName(id))
      if n and n:lower() == x.key then
        x.rec.id = id
        IndexName(n, id)
        S.mode, S.id = "search", id
        if Ready() then ScanSend() else S.waiting = true end
        return true
      end
    end
    NoteNow(x, 0, 0)
  end
  ScanNext()
  return true
end

-- Rescan list: what an item costs now becomes what the list expects it to cost, so the expected
-- prices don't go days or weeks stale. Items with none on the AH keep the old price.
local function Rebase(x)
  local now, n = x.rec.now, x.rec.nowN
  if now and n and n > 0 then x.rec.expect = now / n end
end

local function ScanCommodity(id)
  local S = state.scan
  if not (S and S.mode == "search" and S.id == id) then return false end
  local x = FindItem(S.key)
  if x then
    NoteNow(x, CommodityNow(x, id))
    Rebase(x)
  end
  ScanNext()
  return true
end

local function ScanItem(itemKey)
  local S = state.scan
  if not (S and S.mode == "search" and type(itemKey) == "table" and S.id == itemKey.itemID) then return false end
  local x = FindItem(S.key)
  if x then
    NoteNow(x, ItemNow(x, itemKey))
    Rebase(x)
  end
  ScanNext()
  return true
end

------------------------------------------------------------------------------------------------
-- The panel

-- Everything under the list picker hangs off panel.below; a craft list's header pushes it down.
local function SetShift(h)
  if panel.shift == h then return end
  panel.shift = h
  panel.below:ClearAllPoints()
  panel.below:SetPoint("TOPLEFT", panel, "TOPLEFT", 0, -h)
  panel.below:SetPoint("TOPRIGHT", panel, "TOPRIGHT", 0, -h)
end

-- plan rows that fit under the header
local function VisibleRows()
  return math.max(3, (panel.visible or 12) - math.ceil((panel.shift or 0) / ROW_H))
end

local function Signed(v)
  if v >= 0 then return GREEN .. "+" .. Money(v) .. "|r" end
  return RED .. "-" .. Money(-v) .. "|r"
end

-- the craft header: what it makes, the crafts count, what it costs and makes you
local function CraftHeader(c)
  local h = panel.craft
  if not c then
    h:Hide()
    panel.cols:Hide()
    SetShift(0)
    return
  end
  local icon = c.icon or (c.id and C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(c.id))
  h.icon.tex:SetTexture(icon or "Interface\\Icons\\INV_Misc_QuestionMark")
  h.icon.id = c.id
  local q = c.id and C_Item and C_Item.GetItemQualityByID and C_Item.GetItemQualityByID(c.id)
  local qc = q and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
  h.name:SetText((qc and qc.hex or GOLD) .. (c.name or "?") .. "|r")
  if not h.box:HasFocus() then h.box:SetText(tostring(c.count)) end
  local busy = state.phase == "buying" or state.phase == "checking"
  h.minus:SetEnabled(not busy and c.count > 1)
  h.plus:SetEnabled(not busy and c.count < 999)
  h.box:SetEnabled(not busy)
  -- one craft: every reagent at the price the list was made with (vendor ones too)
  local one, unpriced, vend = 0, 0, {}
  for _, r in ipairs(c.reagents) do
    local each = r.price or AuctionPrice(r.id)
    if each then one = one + each * r.per else unpriced = unpriced + 1 end
    if r.vendor then vend[#vend + 1] = (r.per * c.count) .. " " .. (r.name or "?") end
  end
  local n = c.count
  local lines = { "Cost 1: " .. Money(one) .. (n > 1 and ("    Cost " .. n .. ": " .. Money(one * n)) or "")
    .. (unpriced > 0 and (GREY .. "  (" .. unpriced .. " unpriced)|r") or "") }
  if c.sell then
    local p1 = c.sell - one
    lines[#lines + 1] = "Profit 1: " .. Signed(p1) .. (n > 1 and ("    Profit " .. n .. ": " .. Signed(p1 * n)) or "")
  end
  if c.makes > 1 then lines[#lines + 1] = GREY .. "Each craft makes " .. c.makes .. ".|r" end
  if #vend > 0 then lines[#lines + 1] = GREY .. "From a vendor: " .. table.concat(vend, ", ") .. "|r" end
  h.info:SetText(table.concat(lines, "\n"))
  local hh = math.max(40, 24 + math.ceil(h.info:GetStringHeight() or 14))
  h:SetHeight(hh)
  h:Show()
  panel.cols:Show()
  SetShift(hh + 8)
end

-- the crafts count changed (box, + or -): what to buy follows, and the Auctionator list with it
local function SetCraftCount(n)
  local name = ActiveName()
  local L = name and Track(name)
  local c = L and L.craft
  n = math.floor(tonumber(n) or 0)
  if not c or n < 1 or n == c.count then
    if panel then Refresh() end
    return
  end
  c.count = math.min(999, n)
  for _, rec in pairs(L.items) do rec.want = nil end -- amounts typed for the old count
  QueueCraftWrite(name)
  if state.phase == "buying" or state.phase == "checking" or state.phase == "scan" then Refresh() else Search() end
  UpdateButton()
end

Refresh = function()
  if not (panel and panel:IsShown()) then return end
  local name = ActiveName()
  local x, idx, items = Current()
  local count = #DockLists()
  if not items then
    panel.listName:SetText(GREY .. (count > 0 and "Click to pick a list" or "No shopping lists yet") .. "|r")
    panel.progress:SetText("")
    panel.summary:SetText(GREY .. "Press New to make a list here, then add items to it. Lists made in "
      .. "Auctionator's Shopping tab or by an addon (CraftRoute, CrateCost...) open here by themselves.|r")
    panel.item:SetText("") panel.itemInfo:SetText("") panel.icon:Hide() panel.itemHover:Hide()
    panel.buy:Disable() panel.buy:SetText("Buy") panel.buyPrice:SetText("") panel.skip:Disable() panel.amount:Hide()
    panel.limitRow:Hide()
    panel.addRow:Hide()
    panel.rescanItem:Disable() panel.rescanList:Disable() panel.rescanList:SetText("Rescan list")
    CraftHeader(nil)
    for _, r in ipairs(panel.rows) do r:Hide() end
    panel.track:Hide()
    return
  end
  panel.listName:SetText(GOLD .. name .. "|r")
  local craft = Track(name).craft
  CraftHeader(craft)
  panel.addRow:SetShown(not craft)
  -- summary: expected, spent (against what the bought part was expected to cost), left
  local expected, spent, expectedDone, doneN, left, anyPlan, unknown = 0, 0, 0, 0, 0, false, 0
  local rescanned = false
  for _, it in ipairs(items) do
    local want = Want(it)
    if it.plan then anyPlan = true end
    if it.rec.expect then rescanned = true end
    local each = Each(it)
    if each then expected = expected + each * want else unknown = unknown + 1 end
    spent = spent + it.rec.spent
    if it.rec.bought > 0 and each then expectedDone = expectedDone + each * it.rec.bought end
    if IsDone(it) then doneN = doneN + 1 end
    if not it.rec.skipped and each then left = left + each * math.max(0, want - it.rec.bought) end
  end
  -- what the rest costs now, for the items scanned at their current amount
  local nowTotal, nowPlan, scanned, unscanned, short = 0, 0, 0, 0, 0
  for _, it in ipairs(items) do
    if not IsDone(it) then
      if FreshNow(it) then
        scanned = scanned + 1
        nowTotal = nowTotal + (it.rec.now or 0)
        local pl = PlannedFor(it, it.rec.nowN or 0)
        if pl and nowPlan then nowPlan = nowPlan + pl else nowPlan = nil end
        if (it.rec.nowN or 0) < it.rec.nowFor then short = short + 1 end
      else
        unscanned = unscanned + 1
      end
    end
  end
  local nowLine = ""
  if scanned > 0 then
    nowLine = "\nNow " .. Money(nowTotal) .. "  " .. Diff(nowTotal, nowPlan)
      .. (short > 0 and (RED .. "  " .. short .. " short|r") or "")
      .. (unscanned > 0 and (GREY .. "  (" .. unscanned .. " not scanned)|r") or "")
  end
  panel.progress:SetText(GOLD .. doneN .. " / " .. #items .. "|r")
  panel.summary:SetText((rescanned and "Expected " or anyPlan and "Planned " or "Listed at ") .. Money(expected)
    .. (unknown > 0 and (GREY .. "  (" .. unknown .. " unpriced)|r") or "")
    .. "\nSpent " .. Money(spent) .. "  " .. (spent > 0 and Diff(spent, expectedDone) or "")
    .. "\nLeft " .. Money(left) .. nowLine)
  -- the current item
  local ph = state.phase
  if x then
    local icon = x.rec.id and C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(x.rec.id)
    panel.icon:SetTexture(icon or "Interface\\Icons\\INV_Misc_QuestionMark")
    panel.icon:Show()
    local hov = panel.itemHover
    local changed = hov.id ~= x.rec.id or hov.name ~= x.name
    hov.id, hov.name = x.rec.id, x.name
    hov:Show()
    -- the dock moved on to another item with the mouse still there
    if changed and GameTooltip:IsOwned(hov) then
      ItemTip(hov, hov.id, hov.name)
      GameTooltip:Show()
    end
    local need = Want(x) - x.rec.bought
    panel.item:SetText(x.name .. ((x.qty or x.rec.want) and "" or (GREY .. "  (no amount on the list)|r")))
    panel.amount:Show()
    if not panel.amount:HasFocus() then panel.amount:SetText(tostring(need)) end
    local pl = PlannedFor(x, need)
    local lines = { (x.plan and "Planned " or "Listed at ") .. (pl and Money(pl) or "?") }
    if ph == "scan" then
      local S = state.scan
      lines[#lines + 1] = GREY .. "Rescanning the list: " .. S.i .. " / " .. #S.keys .. "  " .. (S.name or "") .. "|r"
    elseif ph == "search" then lines[#lines + 1] = GREY .. "Searching the AH...|r"
    elseif ph == "find" then lines[#lines + 1] = GREY .. "Looking the item up on the AH...|r"
    elseif ph == "start" or ph == "price" then
      lines[#lines + 1] = "Now ~" .. Money(state.estimate) .. "  " .. Diff(state.estimate, PlannedFor(x, state.need))
      if state.limit then
        lines[#lines + 1] = state.capped
          and (state.need .. " at or under " .. Money(state.limit) .. " each fit the spend target.")
          or ("All " .. state.need .. " listed at or under " .. Money(state.limit) .. " each.")
      end
      lines[#lines + 1] = GREY .. (ph == "price" and "Asking the AH for the exact price...|r"
        or "Buy now asks for the exact price, then Confirm buys.|r")
      if state.short then lines[#lines + 1] = RED .. "Only " .. state.need .. " on the AH.|r" end
    elseif ph == "ready" and state.kind == "commodity" then
      lines[#lines + 1] = "Exact " .. Money(state.quote) .. "  " .. Diff(state.quote, PlannedFor(x, state.need))
      lines[#lines + 1] = GREY .. "Confirm to buy " .. state.need .. " at this price.|r"
      if state.over then
        lines[#lines + 1] = RED .. Money(state.over) .. " over the count: some now cost more than your price. "
          .. "Rescan item.|r"
      end
      if state.short then lines[#lines + 1] = RED .. "Only " .. state.need .. " on the AH.|r" end
    elseif ph == "ready" and state.kind == "item" then
      lines[#lines + 1] = "Cheapest: " .. Money(state.quote) .. " each  " .. Diff(state.quote, Each(x))
      if state.limit then
        lines[#lines + 1] = GREY .. state.under .. (state.capped and " at or under " or " listed at or under ")
          .. Money(state.limit) .. (state.capped and " each fit the spend target" or " each")
          .. ": one click an auction.|r"
      else
        lines[#lines + 1] = GREY .. state.auction.up .. " up at this price. One click buys one.|r"
      end
    elseif ph == "buying" then lines[#lines + 1] = GREY .. "Buying...|r"
    elseif ph == "checking" then lines[#lines + 1] = GREY .. "Checking the purchase went through...|r"
    elseif ph == "none" then
      lines[#lines + 1] = RED .. (state.capped and "The spend target doesn't cover one more at this price.|r"
        or state.limit and ("None at or under " .. Money(state.limit) .. " each on the AH.|r")
        or "None on the AH.|r")
    elseif not atAH then lines[#lines + 1] = GREY .. "Open the auction house to buy.|r" end
    if pending and pending.key == x.key and pending.list == name and ph ~= "buying" and ph ~= "checking"
      and GetTime() - pending.t <= LATE_WINDOW then
      lines[#lines + 1] = RED .. "The last purchase of this wasn't confirmed. Check chat for \"You won\" before buying again.|r"
    end
    panel.itemInfo:SetText(table.concat(lines, "\n"))
    -- buy by price: the tick and the price each (not on a craft list)
    panel.limitRow:SetShown(not x.craft)
    if not x.craft then
      local busy = ph == "buying" or ph == "checking" or ph == "scan"
      panel.all.tick:SetShown(x.rec.all and true or false)
      panel.all:SetEnabled(not busy)
      panel.limit:SetEnabled(not busy)
      if not panel.limit:HasFocus() then panel.limit:Set(LimitOf(x)) end
      panel.budget:SetEnabled(not busy)
      if not panel.budget:HasFocus() then panel.budget:Set(BudgetOf(x)) end
    end
  else
    panel.icon:Hide()
    panel.itemHover:Hide()
    panel.amount:Hide()
    panel.limitRow:Hide()
    if #items == 0 then
      panel.item:SetText(GREY .. "Nothing on this list yet.|r")
      panel.itemInfo:SetText(GREY .. "Type an item's name in the Add item box below and press Enter.|r")
    else
      panel.item:SetText(GREEN .. "All bought.|r")
      panel.itemInfo:SetText("")
    end
  end
  -- the button: label on the left, the price right-aligned when there is one
  local function SetBuy(label, price)
    local b, fs = panel.buy, panel.buy:GetFontString()
    b:SetText(label)
    if fs then
      fs:ClearAllPoints()
      if price then
        fs:SetPoint("LEFT", b, "LEFT", 12, 0) fs:SetJustifyH("LEFT")
        local font, size, flags = fs:GetFont()
        if font then panel.buyPrice:SetFont(font, size, flags) end
      else
        fs:SetPoint("CENTER", b, "CENTER", 0, 0) fs:SetJustifyH("CENTER")
      end
    end
    panel.buyPrice:SetText(price or "")
  end
  if not x then
    SetBuy(#items == 0 and "Buy" or "Done") panel.buy:Disable()
  elseif ph == "ready" and state.kind == "commodity" then
    SetBuy("Confirm" .. OverTag(x), Money(state.quote)) panel.buy:Enable()
  elseif ph == "ready" then
    SetBuy("Buy " .. state.need .. OverTag(x), Money(state.quote)) panel.buy:Enable()
  elseif ph == "start" then
    SetBuy("Buy now" .. OverTag(x), "~" .. Money(state.estimate)) panel.buy:Enable()
  elseif ph == "price" then
    SetBuy("Ask again") panel.buy:Enable()
  elseif ph == "scan" then
    SetBuy("Rescanning...") panel.buy:Disable()
  elseif atAH and (ph == "none" or ph == "idle" or ph == "search" or ph == "find") then
    SetBuy("Search again") panel.buy:Enable()
  else
    SetBuy(atAH and "..." or "Buy") panel.buy:Disable()
  end
  panel.skip:SetEnabled(x ~= nil)
  panel.rescanItem:SetEnabled(atAH and x ~= nil and ph ~= "buying" and ph ~= "checking" and ph ~= "scan")
  panel.rescanList:SetText(ph == "scan" and "Stop" or "Rescan list")
  panel.rescanList:SetEnabled(atAH and x ~= nil and ph ~= "buying" and ph ~= "checking")
  -- the list: done, current, to come
  local n = #items
  local rows = VisibleRows()
  if not panel.scrolled and idx then panel.offset = idx - 3 end
  panel.offset = math.max(0, math.min(panel.offset, n - rows))
  -- the scrollbar: only when the plan has more rows than fit
  local over = n - rows
  if over > 0 then
    local trackH = rows * ROW_H
    local th = math.max(16, math.floor(trackH * rows / n))
    panel.track:SetHeight(trackH)
    panel.thumb:SetHeight(th)
    panel.thumb:ClearAllPoints()
    panel.thumb:SetPoint("TOP", panel.track, "TOP", 0, -(trackH - th) * panel.offset / over)
    panel.track:Show()
  else
    panel.track:Hide()
  end
  for i, r in ipairs(panel.rows) do
    local it = i <= rows and items[panel.offset + i]
    if not it then
      r:Hide()
    else
      local rec = it.rec
      local done = rec.bought >= Want(it)
      r.check:SetShown(done)
      local label = it.name .. " x" .. Want(it)
      r.key, r.id, r.label, r.done = it.key, it.rec.id, label, done
      r.more = done and Limit(it) ~= nil
      r.removable = not craft
      -- a craft list's columns: have/need for the crafts count, price each
      r.text:SetPoint("RIGHT", craft and r.mid or r.cost, "LEFT", -6, 0)
      if craft and it.craft then
        local cr = it.craft
        local need = cr.per * craft.count
        local have = (cr.have or 0) + rec.bought
        r.mid:SetText((have >= need and GREEN or "|cffffffff") .. have .. "/" .. need .. "|r")
        local each = Each(it)
        r.each:SetText(each and (GREY .. Money(each) .. "|r") or "")
        r.detail = cr.per .. " per craft x " .. craft.count .. " = " .. need .. ". You had " .. (cr.have or 0)
          .. ", bought " .. rec.bought .. "."
      else
        r.mid:SetText("")
        r.each:SetText("")
        r.detail = nil
      end
      if it == x then
        r.text:SetText(GOLD .. label .. "|r")
        r.bg:SetColorTexture(1, 0.82, 0, 0.08)
      elseif done then
        r.text:SetText(GREY .. label .. "|r")
        r.bg:SetColorTexture(0.1, 0.5, 0.15, 0.08)
      elseif rec.skipped then
        r.text:SetText(GREY .. label .. " (skipped)|r")
        r.bg:SetColorTexture(0, 0, 0, 0)
      else
        r.text:SetText("|cffdddddd" .. label .. "|r")
        r.bg:SetColorTexture(0, 0, 0, 0)
      end
      local exp = PlannedFor(it, Want(it))
      if not done and not rec.skipped and FreshNow(it) then
        if (rec.nowN or 0) == 0 then
          r.cost:SetText(RED .. "none up|r")
        else
          local pl = PlannedFor(it, rec.nowN)
          local c = (pl and rec.now > pl + 1 and RED) or (pl and rec.now < pl - 1 and GREEN) or "|cffffffff"
          r.cost:SetText(c .. Money(rec.now) .. "|r" .. (rec.nowN < rec.nowFor and (RED .. " (" .. rec.nowN .. ")|r") or ""))
        end
      elseif rec.bought > 0 then
        r.cost:SetText(Each(it) and Diff(rec.spent, PlannedFor(it, rec.bought)) or Money(rec.spent))
      else
        r.cost:SetText(exp and (GREY .. Money(exp) .. "|r") or "")
      end
      r:Show()
    end
  end
end

local function SaveAmount(box)
  local n = tonumber(box:GetText())
  local x = Current()
  if x and n and n >= 1 and x.rec.bought + n ~= Want(x) then
    x.rec.want = x.rec.bought + math.floor(n)
    x.rec.all = nil -- an amount typed here is a fixed amount: buying by price goes off
    Search()
  else
    Refresh()
  end
end

local function Busy() return state.phase == "buying" or state.phase == "checking" or state.phase == "scan" end

-- The price boxes: a new price, or Enter on the one shown, turns buying by price on. Emptied, it
-- goes off and the list's own amount is back. price is copper, nil when the boxes are empty.
local function SaveLimit(price, entered)
  local x = Current()
  if not (Active() and x) or x.craft or Busy() then
    Refresh()
    return
  end
  if price then
    if entered or price ~= LimitOf(x) then
      x.rec.limit, x.rec.all = price, true
      Search()
      return
    end
  elseif x.rec.limit or x.rec.all then
    x.rec.limit, x.rec.all, x.rec.want = nil, nil, nil
    Search()
    return
  end
  Refresh()
end

-- The spend target boxes: the most to spend on this item while buying by price. Emptied, there
-- is none (a plan's own target is switched off with 0).
local function SaveBudget(amount)
  local x = Current()
  if not (Active() and x) or x.craft or Busy() or amount == BudgetOf(x) then
    Refresh()
    return
  end
  if amount then
    x.rec.budget = amount
  else
    x.rec.budget = (x.plan and x.plan.budget) and 0 or nil
  end
  if Limit(x) then Search() else Refresh() end
end

-- The tick: on with a price, off back to the list's own amount. No price yet: type one first.
local function ToggleAll()
  local x = Current()
  if not (Active() and x) or x.craft or Busy() then return end
  if x.rec.all then
    x.rec.all, x.rec.want = nil, nil
  elseif LimitOf(x) then
    x.rec.all = true
  else
    panel.limit:SetFocus()
    return
  end
  Search()
end

-- The list picker: a dropdown under the list name with every Auctionator shopping list, grouped
-- under the addon that made it (CraftRoute, CrateCost...; lists made by hand go under "Other
-- lists"), with how far along each is. A click anywhere else closes it; the wheel scrolls it.
local MENU_ROWS, MENU_ROW_H = 18, 20
local OTHER = "Other lists"
local menu

local function CloseMenu()
  if menu then menu.catcher:Hide() end
end

local function AddonLoaded(name)
  local f = (C_AddOns and C_AddOns.IsAddOnLoaded) or IsAddOnLoaded
  if not f then return false end
  local ok, loaded = pcall(f, name)
  return ok and loaded and true or false
end

-- Which addon made a list: the one that called SetListPlan for it, else the name's first word
-- when that's a loaded addon ("CraftRoute: ...", "CrateCost crates ..."), else OTHER.
local function SourceOf(name)
  local L = Store().lists[name]
  if L and type(L.source) == "string" then return L.source end
  local word = name:match("^([%w_%-]+)")
  if word and AddonLoaded(word) then return word end
  return OTHER
end

-- headers and lists in menu order: sources A-Z (OTHER last), each source's lists A-Z
local function MenuEntries()
  local groups, order = {}, {}
  for _, l in ipairs(DockLists()) do
    local src = SourceOf(l.name)
    if not groups[src] then
      groups[src] = {}
      order[#order + 1] = src
    end
    table.insert(groups[src], l.name)
  end
  table.sort(order, function(a, b)
    if (a == OTHER) ~= (b == OTHER) then return b == OTHER end
    return a:lower() < b:lower()
  end)
  local out = {}
  for _, src in ipairs(order) do
    out[#out + 1] = { header = src }
    table.sort(groups[src], function(a, b) return a:lower() < b:lower() end)
    for _, n in ipairs(groups[src]) do out[#out + 1] = { name = n } end
  end
  return out
end

local function FillMenu()
  local entries = menu.entries
  menu.offset = math.max(0, math.min(menu.offset, #entries - MENU_ROWS))
  local cur = ActiveName()
  local shown = math.min(#entries, MENU_ROWS)
  for i, row in ipairs(menu.rows) do
    local e = entries[menu.offset + i]
    if i > shown or not e then
      row:Hide()
    elseif e.header then
      row.text:SetPoint("LEFT", 6, 0)
      row.text:SetText(GOLD .. e.header .. "|r")
      row.sel:Hide()
      row.name = nil
      row:EnableMouse(false)
      row:Show()
    else
      local items = Items(e.name) or {}
      local done = 0
      for _, it in ipairs(items) do
        if IsDone(it) then done = done + 1 end
      end
      row.text:SetPoint("LEFT", 18, 0)
      row.text:SetText((e.name == cur and "|cffffffff" or "|cffcccccc") .. e.name .. "|r"
        .. GREY .. "  " .. done .. " / " .. #items .. "|r")
      row.sel:SetShown(e.name == cur)
      row.name = e.name
      row:EnableMouse(true)
      row:Show()
    end
  end
  menu.bar:SetShown(#entries > MENU_ROWS)
  if #entries > MENU_ROWS then
    local trackH = shown * MENU_ROW_H
    local h = math.max(12, trackH * MENU_ROWS / #entries)
    menu.bar:SetHeight(h)
    menu.bar:SetPoint("TOPRIGHT", -2, -4 - (trackH - h) * menu.offset / (#entries - MENU_ROWS))
  end
  menu:SetHeight(math.max(1, shown) * MENU_ROW_H + 8)
  menu.empty:SetShown(#entries == 0)
end

local function BuildMenu()
  local catcher = CreateFrame("Button", nil, UIParent)
  catcher:SetAllPoints(UIParent)
  catcher:SetFrameStrata("FULLSCREEN_DIALOG")
  catcher:SetScript("OnClick", function(self) self:Hide() end)
  catcher:Hide()
  local m = CreateFrame("Frame", nil, catcher)
  m:SetFrameStrata("FULLSCREEN_DIALOG")
  m:SetFrameLevel(catcher:GetFrameLevel() + 10)
  -- a solid fill and a 1px border, drawn as textures so nothing behind shows through
  local bg = m:CreateTexture(nil, "BACKGROUND", nil, -8)
  bg:SetAllPoints()
  bg:SetColorTexture(0.25, 0.25, 0.28, 1)
  local fill = m:CreateTexture(nil, "BACKGROUND", nil, -7)
  fill:SetPoint("TOPLEFT", 1, -1)
  fill:SetPoint("BOTTOMRIGHT", -1, 1)
  fill:SetColorTexture(0.03, 0.03, 0.035, 1)
  m:EnableMouse(true)
  m:EnableMouseWheel(true)
  m:SetScript("OnMouseWheel", function(_, d)
    m.offset = m.offset - d * 3
    FillMenu()
  end)
  m.catcher, m.offset, m.rows, m.entries = catcher, 0, {}, {}
  m.bar = m:CreateTexture(nil, "ARTWORK")
  m.bar:SetWidth(4)
  m.bar:SetColorTexture(0.55, 0.55, 0.55, 1)
  m.empty = m:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  m.empty:SetPoint("LEFT", 8, 0)
  m.empty:SetText(GREY .. "No shopping lists yet.|r")
  for i = 1, MENU_ROWS do
    local row = CreateFrame("Button", nil, m)
    row:SetHeight(MENU_ROW_H)
    row:SetPoint("TOPLEFT", 4, -4 - (i - 1) * MENU_ROW_H)
    row:SetPoint("RIGHT", m, "RIGHT", -10, 0)
    row.sel = row:CreateTexture(nil, "BACKGROUND")
    row.sel:SetAllPoints()
    row.sel:SetColorTexture(1, 0.82, 0, 0.25)
    local hl = row:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.08)
    row.text = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    row.text:SetPoint("LEFT", 18, 0)
    row.text:SetPoint("RIGHT", -6, 0)
    row.text:SetJustifyH("LEFT")
    row.text:SetWordWrap(false)
    row:SetScript("OnClick", function(self)
      if not self.name then return end
      if IsShiftKeyDown() then
        LinkList(self.name)
        return
      end
      catcher:Hide()
      SelectList(self.name)
    end)
    m.rows[i] = row
  end
  menu = m
end

local function ToggleMenu(anchor)
  if not Active() then return end
  if not menu then BuildMenu() end
  if menu.catcher:IsShown() then
    menu.catcher:Hide()
    return
  end
  menu:ClearAllPoints()
  menu:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, -2)
  menu:SetPoint("TOPRIGHT", anchor, "BOTTOMRIGHT", 0, -2)
  menu.entries = MenuEntries()
  -- start with the current list in view
  menu.offset = 0
  local cur = ActiveName()
  for i, e in ipairs(menu.entries) do
    if e.name == cur then menu.offset = i - 4 end
  end
  FillMenu()
  menu.catcher:Show()
end

-- Delete list: the list goes from Auctionator and the dock, progress and all. If Auctionator
-- won't delete it, the dock still drops it (hidden from the menu) and tries again next login.
-- Reset list: the list's progress back to zero so it can be bought again. The plan, the prices
-- it was listed at and Auctionator's list stay. Every rescan price and the more/less-than-expected
-- marks go too: a running rescan or search is dropped (late answers are ignored while idle) and
-- the dock doesn't search again until Rescan item, Rescan list or Search again.
ResetList = function(name)
  if not (Active() and type(name) == "string") then return end
  local L = Track(name)
  for _, rec in pairs(L.items) do
    rec.bought, rec.spent, rec.skipped, rec.want = 0, 0, nil, nil
    rec.now, rec.nowN, rec.nowFor = nil, nil, nil
  end
  L.focus, L.forgotten = nil, nil
  if pending and pending.list == name then pending = nil end
  if L.craft then
    -- what you have now (bags and bank), so what you bought last time counts
    for _, r in ipairs(L.craft.reagents) do r.have = Owned(r.id) end
    WriteCraftList(name)
  end
  if panel then panel.scrolled = false end
  if name == ActiveName() then
    CancelQuote()
    state = { phase = "idle" }
  end
  Refresh()
  UpdateButton()
end

ForgetList = function(name)
  if not (Active() and type(name) == "string") then return end
  local s = Store()
  if DeleteFromAuctionator(name) then
    s.lists[name] = nil
  else
    local L = Track(name)
    for _, rec in pairs(L.items) do
      rec.bought, rec.spent, rec.skipped, rec.want = 0, 0, nil, nil
    end
    L.focus, L.forgotten = nil, true
  end
  if s.active == name then s.active = nil end
  held = nil
  if panel then panel.scrolled = false end
  Search()
  UpdateButton()
end

-- A price as three boxes: gold, silver, copper. commit(copper or nil, entered) runs on Enter and
-- when the cursor leaves all three (not while it moves between them, and not if the dock has
-- moved to another item meanwhile). Tab goes to the next box; Esc puts the old value back.
local COINS = { { 44, 6, "Interface\\MoneyFrame\\UI-GoldIcon" }, { 24, 2, "Interface\\MoneyFrame\\UI-SilverIcon" },
  { 24, 2, "Interface\\MoneyFrame\\UI-CopperIcon" } }
local function MoneyBoxes(parent, commit)
  local m = CreateFrame("Frame", nil, parent)
  m:SetHeight(20)
  m.boxes = {}
  function m:Get()
    local v = 0
    for i, mult in ipairs({ 10000, 100, 1 }) do v = v + (tonumber(self.boxes[i]:GetText()) or 0) * mult end
    return v > 0 and v or nil
  end
  function m:Set(copper)
    copper = copper and math.floor(copper + 0.5) or 0
    local parts = { math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100 }
    for i, b in ipairs(self.boxes) do b:SetText(parts[i] > 0 and tostring(parts[i]) or "") end
  end
  function m:HasFocus()
    for _, b in ipairs(self.boxes) do
      if b:HasFocus() then return true end
    end
    return false
  end
  function m:SetFocus() self.boxes[1]:SetFocus() end
  function m:SetEnabled(on)
    for _, b in ipairs(self.boxes) do b:SetEnabled(on) end
  end
  -- extra(): one more line worked out when the tooltip opens, or nil
  function m:Tip(title, text, extra)
    for _, b in ipairs(self.boxes) do
      b:SetScript("OnEnter", function(box)
        GameTooltip:SetOwner(box, "ANCHOR_RIGHT")
        GameTooltip:SetText(title)
        GameTooltip:AddLine(text, 1, 1, 1, true)
        local more = extra and extra()
        if more then GameTooltip:AddLine(more, 1, 0.82, 0, true) end
        GameTooltip:Show()
      end)
      b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end
  end
  local function Key()
    local x = Current()
    return x and x.key
  end
  local left = 0
  for i, coin in ipairs(COINS) do
    local b = CreateFrame("EditBox", nil, m, "InputBoxTemplate")
    b:SetSize(coin[1], 20)
    b:SetPoint("LEFT", left + 6, 0)
    b:SetAutoFocus(false)
    b:SetNumeric(true)
    b:SetMaxLetters(coin[2])
    local icon = m:CreateTexture(nil, "ARTWORK")
    icon:SetSize(13, 13)
    icon:SetPoint("LEFT", b, "RIGHT", 1, 0)
    icon:SetTexture(coin[3])
    left = left + 6 + coin[1] + 1 + 13 + 3
    b:SetScript("OnEnterPressed", function(self)
      m.done = true
      self:ClearFocus()
      m.done = nil
      commit(m:Get(), true)
    end)
    b:SetScript("OnEscapePressed", function(self)
      m.done = true
      self:ClearFocus()
      m.done = nil
      Refresh()
    end)
    b:SetScript("OnTabPressed", function() m.boxes[i % #COINS + 1]:SetFocus() end)
    b:SetScript("OnEditFocusGained", function(self)
      m.key = m.key or Key()
      self:HighlightText()
    end)
    b:SetScript("OnEditFocusLost", function()
      if m.done then
        m.key = nil
        return
      end
      -- the cursor may only be moving to the next box: look once this key or click is over
      C_Timer.After(0, function()
        if m:HasFocus() then return end
        local key = m.key
        m.key = nil
        if Active() and key and key == Key() and m:IsVisible() then commit(m:Get(), false) else Refresh() end
      end)
    end)
    m.boxes[i] = b
  end
  m:SetWidth(left)
  return m
end

-- Type-ahead for the Add item box: the items Auctionator has a price for, by name. Names come
-- from AuctionatorSync's name book when it's installed, else from what the client already has
-- cached (the server is asked nothing). Read when the box is typed in, at most once a minute.
local SUGGEST_ROWS, SUGGEST_ROW_H = 8, 18
local suggest = { names = {} }

local function BuildSuggest()
  local now = GetTime()
  if suggest.built and now - suggest.built < 60 then return end
  local out, seen = {}, {}
  local book = SyncNames()
  local cached = C_Item and C_Item.IsItemDataCachedByID
  local nameOf = C_Item and C_Item.GetItemNameByID
  local db = Auctionator and Auctionator.Database and Auctionator.Database.db
  if type(db) == "table" then
    for key in pairs(db) do
      -- "20750", or gear as "g:itemID:..."; pets ("p:...") aren't items
      local id = tonumber(key) or (type(key) == "string" and tonumber(key:match("^g:(%d+)")))
      if id and not seen[id] then
        seen[id] = true
        local e = book and book[id]
        local name = type(e) == "table" and (e[1] or e.name) or nil
        if not name and cached and nameOf then
          local ok, have = pcall(cached, id)
          if ok and have then name = nameOf(id) end
        end
        if type(name) == "string" and name ~= "" then
          out[#out + 1] = { id = id, name = name, lower = name:lower(),
            quality = type(e) == "table" and tonumber(e[2] or e.quality) or nil }
        end
      end
    end
  end
  table.sort(out, function(a, b) return a.lower < b.lower end)
  suggest.names = out
  suggest.built = #out > 0 and now or nil -- nothing found (Auctionator not ready yet): look again next time
end

-- the name part of what's typed: "wizard o x20" -> "wizard o"
local function TypedName(text)
  text = (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
  return text:match("^(.-)%s+x%s*%d*$") or text
end

-- up to SUGGEST_ROWS items whose name holds the text: the name itself first, then names that
-- start with it, then a word that starts with it, then anywhere. A-Z within each.
local function Suggestions(text)
  local q = TypedName(text):lower()
  if #q < 2 or q:find("|", 1, true) or q:match("^%d+$") then return {} end
  BuildSuggest()
  local groups = { {}, {}, {}, {} }
  for _, e in ipairs(suggest.names) do
    local at = e.lower:find(q, 1, true)
    if at then
      local g = (e.lower == q and 1) or (at == 1 and 2) or (e.lower:sub(at - 1, at - 1) == " " and 3) or 4
      if #groups[g] < SUGGEST_ROWS then groups[g][#groups[g] + 1] = e end
    end
  end
  local out = {}
  for _, g in ipairs(groups) do
    for _, e in ipairs(g) do
      if #out < SUGGEST_ROWS then out[#out + 1] = e end
    end
  end
  return out
end

local function Build()
  local p = CreateFrame("Frame", "ShoppingDockPanel", UIParent, "BackdropTemplate")
  panel = p
  p:SetSize(W, 560)
  p:SetFrameStrata("HIGH")
  p:SetClampedToScreen(true)
  p:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
  p:SetBackdropColor(0.06, 0.06, 0.07, 0.95)
  p:SetBackdropBorderColor(0.25, 0.25, 0.28, 1)
  -- a solid fill under the backdrop (or a theme's shell), so the AH never shows through
  local base = p:CreateTexture(nil, "BACKGROUND", nil, -8)
  base:SetPoint("TOPLEFT", 4, -4)
  base:SetPoint("BOTTOMRIGHT", -4, 4)
  base:SetColorTexture(0.04, 0.04, 0.05, 0.97)
  p:EnableMouse(true)
  -- dragging: only while it floats (opened away from the AH); at the AH it stays docked
  p:SetMovable(true)
  p:RegisterForDrag("LeftButton")
  p:SetScript("OnDragStart", function(self)
    if self.floating then self:StartMoving() end
  end)
  p:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if not self.floating then return end
    local point, _, relPoint, x, y = self:GetPoint(1)
    if point then Store().pos = { point, relPoint, math.floor(x + 0.5), math.floor(y + 0.5) } end
    self:SetUserPlaced(false) -- the dock keeps the spot itself, in ShoppingDockDB
  end)
  p.offset = 0
  p.nsTitle = p:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  p.nsTitle:SetPoint("TOPLEFT", 18, -16)
  p.nsTitle:SetText("Shopping list")
  p.progress = p:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  p.progress:SetPoint("TOPRIGHT", -36, -18)
  local close = CreateFrame("Button", nil, p, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", -6, -6)
  close:SetScript("OnClick", function() p:Hide() end)
  -- which list: a dropdown across the top
  p.pick = CreateFrame("Button", nil, p, "BackdropTemplate")
  p.pick:SetHeight(22)
  p.pick:SetPoint("TOPLEFT", 16, -44)
  p.pick:SetPoint("TOPRIGHT", -74, -44)
  p.pick:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
  p.pick:SetBackdropColor(0.1, 0.1, 0.11, 1)
  p.pick:SetBackdropBorderColor(0.25, 0.25, 0.28, 1)
  local hl = p.pick:CreateTexture(nil, "HIGHLIGHT")
  hl:SetAllPoints()
  hl:SetColorTexture(1, 1, 1, 0.08)
  p.listName = p.pick:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
  p.listName:SetPoint("LEFT", 6, 0)
  p.listName:SetPoint("RIGHT", -16, 0)
  p.listName:SetWordWrap(false)
  local arrow = p.pick:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  arrow:SetPoint("RIGHT", -5, 0)
  arrow:SetText("v")
  p.pick:SetScript("OnClick", function(self)
    if IsShiftKeyDown() then
      LinkList(ActiveName())
      return
    end
    ToggleMenu(self)
  end)
  Tip(p.pick, "Shopping lists", "Click to pick which Auctionator shopping list the dock works through.\n"
    .. "Shift-click to link the list in chat.")
  -- New: a list made here. The picker turns into a box for its name: Enter makes the list, Esc or
  -- New again backs out.
  p.nameBox = CreateFrame("EditBox", nil, p, "InputBoxTemplate")
  p.nameBox:SetHeight(22)
  p.nameBox:SetPoint("TOPLEFT", 22, -44)
  p.nameBox:SetPoint("TOPRIGHT", -76, -44)
  p.nameBox:SetAutoFocus(false)
  p.nameBox:SetMaxLetters(60)
  p.nameBox.hint = p.nameBox:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  p.nameBox.hint:SetPoint("LEFT", 2, 0)
  p.nameBox.hint:SetText("Name the list, then press Enter")
  local function NameDone()
    p.nameBox:ClearFocus()
    p.nameBox:Hide()
    p.pick:Show()
  end
  p.nameBox:SetScript("OnTextChanged", function(self) self.hint:SetShown((self:GetText() or "") == "") end)
  p.nameBox:SetScript("OnEnterPressed", function(self)
    local text = self:GetText()
    NameDone()
    -- straight on to its first item
    if NewList(text) and p.addRow:IsShown() then p.addBox:SetFocus() end
  end)
  p.nameBox:SetScript("OnEscapePressed", NameDone)
  p.nameBox:Hide()
  p.new = Button(p, "New", 52, 22, function()
    if p.nameBox:IsShown() then
      NameDone()
      return
    end
    CloseMenu()
    p.pick:Hide()
    p.nameBox:SetText("")
    p.nameBox.hint:Show()
    p.nameBox:Show()
    p.nameBox:SetFocus()
  end)
  p.new:SetPoint("TOPRIGHT", -16, -44)
  Tip(p.new, "New list", "Make a shopping list here: type its name and press Enter, then add items with the "
    .. "Add item box. The list is kept with Auctionator's shopping lists.")
  -- everything under the picker hangs off this; a craft list's header moves it down (SetShift)
  p.below = CreateFrame("Frame", nil, p)
  p.below:SetHeight(1)
  p.below:SetPoint("TOPLEFT", p, "TOPLEFT", 0, 0)
  p.below:SetPoint("TOPRIGHT", p, "TOPRIGHT", 0, 0)
  p.shift = 0
  -- the craft header (craft lists only): icon, name, crafts count, cost and profit
  local ch = CreateFrame("Frame", nil, p)
  p.craft = ch
  ch:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -74)
  ch:SetPoint("TOPRIGHT", p, "TOPRIGHT", -16, -74)
  ch:SetHeight(40)
  ch.icon = CreateFrame("Button", nil, ch)
  ch.icon:SetSize(36, 36)
  ch.icon:SetPoint("TOPLEFT", 2, -2)
  ch.icon.tex = ch.icon:CreateTexture(nil, "ARTWORK")
  ch.icon.tex:SetAllPoints()
  ch.icon.tex:SetTexCoord(0.08, 0.92, 0.08, 0.92)
  ch.icon:SetScript("OnEnter", function(self)
    if not self.id then return end
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:SetItemByID(self.id)
    GameTooltip:Show()
  end)
  ch.icon:SetScript("OnLeave", function() GameTooltip:Hide() end)
  ch.plus = Button(ch, "+", 22, 20, function()
    local L = ActiveName() and Track(ActiveName())
    if L and L.craft then SetCraftCount(L.craft.count + (IsShiftKeyDown() and 10 or 1)) end
  end)
  ch.plus:SetPoint("TOPRIGHT", 0, 0)
  ch.box = CreateFrame("EditBox", nil, ch, "InputBoxTemplate")
  ch.box:SetSize(34, 20)
  ch.box:SetPoint("RIGHT", ch.plus, "LEFT", -4, 0)
  ch.box:SetAutoFocus(false)
  ch.box:SetNumeric(true)
  ch.box:SetMaxLetters(3)
  ch.box:SetJustifyH("CENTER")
  ch.box:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  ch.box:SetScript("OnEscapePressed", function(self) self.cancelled = true self:ClearFocus() end)
  ch.box:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
  ch.box:SetScript("OnEditFocusLost", function(self)
    if self.cancelled then
      self.cancelled = nil
      Refresh()
    else
      SetCraftCount(self:GetText())
    end
  end)
  ch.minus = Button(ch, "-", 22, 20, function()
    local L = ActiveName() and Track(ActiveName())
    if L and L.craft then SetCraftCount(math.max(1, L.craft.count - (IsShiftKeyDown() and 10 or 1))) end
  end)
  ch.minus:SetPoint("RIGHT", ch.box, "LEFT", -8, 0)
  local cl = ch:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  cl:SetPoint("RIGHT", ch.minus, "LEFT", -6, 0)
  cl:SetText("Crafts")
  Tip(ch.box, "Crafts", "How many to make. What to buy is worked out from it, and the Auctionator list follows. "
    .. "+ and - change it by 1 (10 with Shift).")
  ch.name = ch:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  ch.name:SetPoint("TOPLEFT", ch.icon, "TOPRIGHT", 8, -1)
  ch.name:SetPoint("RIGHT", cl, "LEFT", -6, 0)
  ch.name:SetJustifyH("LEFT")
  ch.name:SetWordWrap(false)
  ch.info = ch:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  ch.info:SetPoint("TOPLEFT", ch.name, "BOTTOMLEFT", 0, -4)
  ch.info:SetWidth(W - 32 - 46)
  ch.info:SetJustifyH("LEFT")
  ch.info:SetSpacing(2)
  ch:Hide()
  -- summary
  p.summary = p:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  p.summary:SetPoint("TOPLEFT", p.below, "TOPLEFT", 18, -74)
  -- Rescan list: top right of the summary
  p.rescanList = Button(p, "Rescan list", 96, 20, function()
    if state.phase == "scan" then StopScan() else StartScan() end
  end)
  p.rescanList:SetPoint("TOPRIGHT", p.below, "TOPRIGHT", -16, -72)
  Tip(p.rescanList, "Rescan list", "Search the AH for every item still to buy, one after another, and show what "
    .. "each costs now on its row. That price becomes what the list expects from then on. A number in "
    .. "brackets is all the AH has.")
  p.summary:SetPoint("RIGHT", -18, 0)
  p.summary:SetJustifyH("LEFT")
  p.summary:SetSpacing(3)
  local rule = p:CreateTexture(nil, "ARTWORK")
  rule:SetHeight(1)
  rule:SetPoint("TOPLEFT", p.below, "TOPLEFT", 16, -126)
  rule:SetPoint("TOPRIGHT", p.below, "TOPRIGHT", -16, -126)
  rule:SetColorTexture(1, 0.82, 0, 0.25)
  -- the current item
  p.icon = p:CreateTexture(nil, "ARTWORK")
  p.icon:SetSize(30, 30)
  p.icon:SetPoint("TOPLEFT", p.below, "TOPLEFT", 18, -136)
  p.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
  -- Rescan item: top right of the item area
  p.rescanItem = Button(p, "Rescan item", 96, 20, function() if Active() then Search() end end)
  p.rescanItem:SetPoint("TOPRIGHT", p.below, "TOPRIGHT", -16, -134)
  Tip(p.rescanItem, "Rescan item", "Search the AH again for the item you're on.")
  p.item = p:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  p.item:SetPoint("TOPLEFT", p.icon, "TOPRIGHT", 8, 0)
  p.item:SetPoint("RIGHT", p.rescanItem, "LEFT", -6, 0)
  p.item:SetJustifyH("LEFT")
  p.item:SetWordWrap(false)
  p.itemInfo = p:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  p.itemInfo:SetPoint("TOPLEFT", p.item, "BOTTOMLEFT", 0, -4)
  p.itemInfo:SetPoint("RIGHT", -18, 0)
  p.itemInfo:SetJustifyH("LEFT")
  p.itemInfo:SetSpacing(2)
  -- the item's tooltip, over its icon, name and first lines. Clicks go through to the dock, so it
  -- can still be dragged from here.
  p.itemHover = CreateFrame("Frame", nil, p)
  p.itemHover:SetPoint("TOPLEFT", p.icon, "TOPLEFT", 0, 0)
  p.itemHover:SetPoint("RIGHT", p.rescanItem, "LEFT", -6, 0)
  p.itemHover:SetHeight(44)
  p.itemHover:EnableMouse(true)
  if p.itemHover.SetMouseClickEnabled then p.itemHover:SetMouseClickEnabled(false) end
  p.itemHover:SetScript("OnEnter", function(self)
    if not self.name then return end
    ItemTip(self, self.id, self.name)
    GameTooltip:Show()
  end)
  p.itemHover:SetScript("OnLeave", function() GameTooltip:Hide() end)
  -- Buy, amount, Skip
  p.buy = Button(p, "Buy", W - 152, 24, BuyClick)
  p.buy:SetPoint("TOPLEFT", p.below, "TOPLEFT", 16, -218)
  p.buyPrice = p.buy:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  p.buyPrice:SetPoint("RIGHT", p.buy, "RIGHT", -12, 0)
  p.buyPrice:SetJustifyH("RIGHT")
  p.amount = CreateFrame("EditBox", nil, p, "InputBoxTemplate")
  p.amount:SetSize(40, 22)
  p.amount:SetPoint("LEFT", p.buy, "RIGHT", 10, 0)
  p.amount:SetAutoFocus(false)
  p.amount:SetNumeric(true)
  p.amount:SetMaxLetters(5)
  -- saved on Enter and on focus loss; Esc puts the old amount back
  p.amount:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  p.amount:SetScript("OnEscapePressed", function(self) self.cancelled = true self:ClearFocus() end)
  p.amount:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
  p.amount:SetScript("OnEditFocusLost", function(self)
    if self.cancelled then
      self.cancelled = nil
      Refresh()
    else
      SaveAmount(self)
    end
  end)
  Tip(p.amount, "Amount", "How many more of this item to buy. Type a number and press Enter.")
  p.skip = Button(p, "Skip", 62, 24, Skip)
  p.skip:SetPoint("TOPRIGHT", p.below, "TOPRIGHT", -16, -218)
  Tip(p.skip, "Skip", "Move on without buying this one.")
  -- Buy by price: a tick, and the most to pay for one
  local lr = CreateFrame("Frame", nil, p)
  p.limitRow = lr
  lr:SetHeight(44)
  lr:SetPoint("TOPLEFT", p.below, "TOPLEFT", 16, -247)
  lr:SetPoint("TOPRIGHT", p.below, "TOPRIGHT", -16, -247)
  p.all = CreateFrame("Button", nil, lr, "BackdropTemplate")
  p.all:SetSize(16, 16)
  p.all:SetPoint("TOPLEFT", 2, -2)
  p.all:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
  p.all:SetBackdropColor(0.1, 0.1, 0.11, 1)
  p.all:SetBackdropBorderColor(0.25, 0.25, 0.28, 1)
  p.all:SetHitRectInsets(0, -112, 0, 0) -- the words beside it click too
  p.all.tick = p.all:CreateTexture(nil, "ARTWORK")
  p.all.tick:SetPoint("TOPLEFT", 1, -1)
  p.all.tick:SetPoint("BOTTOMRIGHT", -1, 1)
  p.all.tick:SetTexture(ICON_DONE)
  p.all.tick:Hide()
  p.all:SetScript("OnClick", ToggleAll)
  local al = lr:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  al:SetPoint("LEFT", p.all, "RIGHT", 6, 0)
  al:SetText("Buy all at or under")
  p.limit = MoneyBoxes(lr, SaveLimit)
  p.limit:SetPoint("LEFT", al, "RIGHT", 6, 0)
  local el = lr:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  el:SetPoint("LEFT", p.limit, "RIGHT", 2, 0)
  el:SetText("each")
  local BY_PRICE = "Buys every one listed at or under this price, whatever amount the list has. A commodity is "
    .. "still Buy now and Confirm, for the lot. Separate auctions are one click each."
  Tip(p.all, "Buy all at or under a price", BY_PRICE .. " Untick to go back to the list's amount.")
  p.limit:Tip("Price each", "The most to pay for one: gold, silver, copper. Press Enter. " .. BY_PRICE
    .. " Empty the boxes to turn it off.")
  -- the spend target, under the price
  p.budget = MoneyBoxes(lr, SaveBudget)
  p.budget:SetPoint("TOPLEFT", p.limit, "BOTTOMLEFT", 0, -4)
  local bl = lr:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  bl:SetPoint("RIGHT", p.budget, "LEFT", -6, 0)
  bl:SetText("Spend up to")
  local bn = lr:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  bn:SetPoint("LEFT", p.budget, "RIGHT", 2, 0)
  bn:SetText("in all")
  p.budget:Tip("Spend target", "The most to spend on this item while buying by price: gold, silver, copper. Press "
    .. "Enter. The dock buys the cheapest at or under your price until this much is spent, then the item is "
    .. "finished. Empty the boxes for no target.", function()
    local x = Current()
    return x and x.rec.spent > 0 and ("Spent on it so far: " .. Money(x.rec.spent)) or nil
  end)
  lr:Hide()
  -- the list
  local lt = p:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  lt:SetPoint("TOPLEFT", p.below, "TOPLEFT", 18, -LIST_TOP + 16)
  lt:SetText("The plan")
  -- Add item: on the plan's heading line. Not on a craft list, whose items come from the recipe.
  local ar = CreateFrame("Frame", nil, p)
  p.addRow = ar
  ar:SetHeight(20)
  ar:SetPoint("TOPLEFT", p.below, "TOPLEFT", 84, -LIST_TOP + 23)
  ar:SetPoint("TOPRIGHT", p.below, "TOPRIGHT", -16, -LIST_TOP + 23)
  p.addBox = CreateFrame("EditBox", nil, ar, "InputBoxTemplate")
  -- the type-ahead: a list under the box, the first row lit. Up and Down move, Enter or a click adds.
  local drop = CreateFrame("Frame", nil, p)
  p.drop = drop
  drop:SetFrameStrata("DIALOG")
  drop:SetPoint("TOPLEFT", ar, "BOTTOMLEFT", 0, -2)
  drop:SetPoint("TOPRIGHT", ar, "BOTTOMRIGHT", 0, -2)
  drop:EnableMouse(true)
  local dbg = drop:CreateTexture(nil, "BACKGROUND", nil, -8)
  dbg:SetAllPoints()
  dbg:SetColorTexture(0.25, 0.25, 0.28, 1)
  local dfill = drop:CreateTexture(nil, "BACKGROUND", nil, -7)
  dfill:SetPoint("TOPLEFT", 1, -1)
  dfill:SetPoint("BOTTOMRIGHT", -1, 1)
  dfill:SetColorTexture(0.03, 0.03, 0.035, 1)
  drop.rows, drop.found, drop.sel = {}, {}, 1
  local AddTyped
  local function LightRow()
    for i, row in ipairs(drop.rows) do row.sel:SetShown(i == drop.sel) end
  end
  for i = 1, SUGGEST_ROWS do
    local row = CreateFrame("Button", nil, drop)
    row:SetHeight(SUGGEST_ROW_H)
    row:SetPoint("TOPLEFT", 3, -3 - (i - 1) * SUGGEST_ROW_H)
    row:SetPoint("RIGHT", drop, "RIGHT", -3, 0)
    row.sel = row:CreateTexture(nil, "BACKGROUND")
    row.sel:SetAllPoints()
    row.sel:SetColorTexture(1, 0.82, 0, 0.25)
    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(14, 14)
    row.icon:SetPoint("LEFT", 2, 0)
    row.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    row.price = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    row.price:SetPoint("RIGHT", -3, 0)
    row.text = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    row.text:SetPoint("LEFT", row.icon, "RIGHT", 5, 0)
    row.text:SetPoint("RIGHT", row.price, "LEFT", -6, 0)
    row.text:SetJustifyH("LEFT")
    row.text:SetWordWrap(false)
    row:SetScript("OnEnter", function()
      drop.sel = i
      LightRow()
    end)
    -- on the press, not the release: nothing between the two can take the row away
    row:RegisterForClicks("LeftButtonDown")
    row:SetScript("OnClick", function() AddTyped(drop.found[i]) end)
    drop.rows[i] = row
  end
  drop:Hide()
  local function FillDrop()
    local found = (p.addBox:HasFocus() or drop:IsMouseOver()) and Suggestions(p.addBox:GetText()) or {}
    drop.found = found
    if #found == 0 then
      drop:Hide()
      return
    end
    drop.sel = 1
    for i, row in ipairs(drop.rows) do
      local e = found[i]
      if e then
        local qc = e.quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[e.quality]
        row.text:SetText((qc and qc.hex or "|cffffffff") .. e.name .. "|r")
        row.icon:SetTexture((C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(e.id))
          or "Interface\\Icons\\INV_Misc_QuestionMark")
        local price = AuctionPrice(e.id)
        row.price:SetText(price and (GREY .. Money(price) .. "|r") or "")
        row:Show()
      else
        row:Hide()
      end
    end
    drop:SetHeight(#found * SUGGEST_ROW_H + 6)
    LightRow()
    drop:Show()
  end
  -- Enter and Add take the lit row while the list is up. A whole item name typed out wins over
  -- it, so an item Auctionator has no price for can still be added.
  AddTyped = function(pick)
    local text = p.addBox:GetText()
    if not pick and drop:IsShown() and not IdForName(TypedName(text)) then pick = drop.found[drop.sel] end
    drop:Hide()
    p.addBox:ClearFocus()
    if AddItem(text, pick) then p.addBox:SetText("") end
  end
  p.addBtn = Button(ar, "Add", 46, 20, function() AddTyped() end)
  p.addBtn:SetPoint("RIGHT", 0, 0)
  p.addBox:SetHeight(20)
  p.addBox:SetPoint("LEFT", 6, 0)
  p.addBox:SetPoint("RIGHT", p.addBtn, "LEFT", -6, 0)
  p.addBox:SetAutoFocus(false)
  if p.addBox.SetAltArrowKeyMode then p.addBox:SetAltArrowKeyMode(false) end
  p.addBox.hint = p.addBox:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  p.addBox.hint:SetPoint("LEFT", 2, 0)
  p.addBox.hint:SetText("Add item: type a name")
  p.addBox:SetScript("OnTextChanged", function(self)
    self.hint:SetShown((self:GetText() or "") == "")
    FillDrop()
  end)
  p.addBox:SetScript("OnEnterPressed", function() AddTyped() end)
  p.addBox:SetScript("OnEscapePressed", function(self) self:SetText("") self:ClearFocus() end)
  p.addBox:SetScript("OnEditFocusGained", FillDrop)
  -- The game takes the cursor out of the box as the mouse goes down anywhere else, a row of the
  -- list included. With the pointer on the list it stays up, so that click still lands.
  p.addBox:SetScript("OnEditFocusLost", function()
    if not drop:IsMouseOver() then drop:Hide() end
  end)
  -- Up without the cursor in the box: it goes once the pointer leaves it. (Only runs while shown.)
  drop:SetScript("OnUpdate", function(self)
    if not p.addBox:HasFocus() and not self:IsMouseOver() then self:Hide() end
  end)
  p.addBox:SetScript("OnArrowPressed", function(_, key)
    if not drop:IsShown() then return end
    local n = #drop.found
    if key == "DOWN" then drop.sel = drop.sel % n + 1 elseif key == "UP" then drop.sel = (drop.sel - 2) % n + 1 end
    LightRow()
  end)
  local ADD_TIP = "Start typing an item's name: the items Auctionator has prices for show under the box. Up and "
    .. "Down pick one, Enter or a click adds it. An item ID works too, or click in the box and shift-click the "
    .. "item. Put an amount on the end like this: Wizard Oil x20. Right-click a row of the plan to take an item off."
  Tip(p.addBox, "Add item", ADD_TIP)
  Tip(p.addBtn, "Add item", ADD_TIP)
  -- a shift-clicked item goes into the box while it has the cursor
  local function TakeLink(link)
    if Active() and type(link) == "string" and p.addBox:IsVisible() and p.addBox:HasFocus() then
      p.addBox:SetText(link)
    end
  end
  if hooksecurefunc then
    if ChatFrameUtil and ChatFrameUtil.InsertLink then pcall(hooksecurefunc, ChatFrameUtil, "InsertLink", TakeLink) end
    if ChatEdit_InsertLink then pcall(hooksecurefunc, "ChatEdit_InsertLink", TakeLink) end
  end
  ar:Hide()
  -- column heads for a craft list's rows (lined up with r.mid, r.each, r.cost)
  p.cols = CreateFrame("Frame", nil, p)
  p.cols:SetAllPoints(p.below)
  for _, col in ipairs({ { "have/need", -172 }, { "each", -108 }, { "total", -30 } }) do
    local fs = p.cols:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    fs:SetPoint("TOPRIGHT", p.below, "TOPRIGHT", col[2], -LIST_TOP + 14)
    fs:SetText(col[1])
  end
  p.cols:Hide()
  local function Wheel(_, d)
    p.offset = p.offset - d * 3
    p.scrolled = true
    Refresh()
  end
  p.rows = {}
  for i = 1, MAX_ROWS do
    local r = CreateFrame("Button", nil, p)
    r:SetHeight(ROW_H)
    r:SetPoint("TOPLEFT", p.below, "TOPLEFT", 14, -LIST_TOP - (i - 1) * ROW_H)
    r:SetPoint("RIGHT", p, "RIGHT", -26, 0)
    r.bg = r:CreateTexture(nil, "BACKGROUND")
    r.bg:SetAllPoints()
    r.check = r:CreateTexture(nil, "ARTWORK")
    r.check:SetSize(12, 12)
    r.check:SetPoint("LEFT", 4, 0)
    r.check:SetTexture(ICON_DONE)
    r.cost = r:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    r.cost:SetPoint("RIGHT", -4, 0)
    r.cost:SetJustifyH("RIGHT")
    -- a craft list's columns: price each, and have/need
    r.each = r:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    r.each:SetPoint("RIGHT", -82, 0)
    r.each:SetWidth(60)
    r.each:SetJustifyH("RIGHT")
    r.each:SetWordWrap(false)
    r.mid = r:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    r.mid:SetPoint("RIGHT", -146, 0)
    r.mid:SetWidth(56)
    r.mid:SetJustifyH("RIGHT")
    r.mid:SetWordWrap(false)
    r.text = r:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    r.text:SetPoint("LEFT", 20, 0)
    r.text:SetPoint("RIGHT", r.cost, "LEFT", -6, 0)
    r.text:SetJustifyH("LEFT")
    r.text:SetWordWrap(false)
    local hl = r:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.08)
    if r.RegisterForClicks then r:RegisterForClicks("LeftButtonUp", "RightButtonUp") end
    r:SetScript("OnClick", function(self, button)
      if button == "RightButton" then
        if self.removable then RemoveItem(self.key) end
      else
        FocusItem(self.key)
      end
    end)
    r:SetScript("OnEnter", function(self)
      if not self.key then return end
      ItemTip(self, self.id, self.label)
      if self.id then GameTooltip:AddLine(" ") end
      if self.detail then GameTooltip:AddLine(self.detail, 0.8, 0.8, 0.8, true) end
      GameTooltip:AddLine(self.more and "Bought. Click to look for more at or under your price."
        or self.done and "Bought." or "Click to buy this one next.", 1, 1, 1, true)
      if self.removable then GameTooltip:AddLine("Right-click to take it off the list.", 0.7, 0.7, 0.7, true) end
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    r:EnableMouseWheel(true)
    r:SetScript("OnMouseWheel", Wheel)
    p.rows[i] = r
  end
  -- scrollbar beside the plan: a 6px track, a thumb you can drag
  p.track = CreateFrame("Frame", nil, p)
  p.track:SetWidth(6)
  p.track:SetPoint("TOPRIGHT", p.below, "TOPRIGHT", -14, -LIST_TOP)
  local tbg = p.track:CreateTexture(nil, "BACKGROUND")
  tbg:SetAllPoints()
  tbg:SetColorTexture(0.12, 0.12, 0.12, 1)
  p.track:EnableMouseWheel(true)
  p.track:SetScript("OnMouseWheel", Wheel)
  p.track:Hide()
  p.thumb = CreateFrame("Button", nil, p.track)
  p.thumb:SetWidth(6)
  local tt = p.thumb:CreateTexture(nil, "ARTWORK")
  tt:SetAllPoints()
  tt:SetColorTexture(0.55, 0.55, 0.55, 1)
  local thl = p.thumb:CreateTexture(nil, "HIGHLIGHT")
  thl:SetAllPoints()
  thl:SetColorTexture(1, 1, 1, 0.2)
  local function CursorY() return select(2, GetCursorPosition()) / p:GetEffectiveScale() end
  p.thumb:SetScript("OnMouseDown", function(self)
    self.startY, self.startOff = CursorY(), p.offset
    self:SetScript("OnUpdate", function()
      local items = Items(ActiveName()) or {}
      local rows = VisibleRows()
      local over = #items - rows
      local free = p.track:GetHeight() - self:GetHeight()
      if over <= 0 or free <= 0 then return end
      local off = self.startOff + (self.startY - CursorY()) * over / free
      off = math.max(0, math.min(over, math.floor(off + 0.5)))
      if off ~= p.offset then
        p.offset, p.scrolled = off, true
        Refresh()
      end
    end)
  end)
  p.thumb:SetScript("OnMouseUp", function(self) self:SetScript("OnUpdate", nil) end)
  p.thumb:SetScript("OnHide", function(self) self:SetScript("OnUpdate", nil) end)
  p:EnableMouseWheel(true)
  p:SetScript("OnMouseWheel", Wheel)
  -- Warn at (bottom middle): the over-price warning's multiplier
  p.warn = CreateFrame("EditBox", nil, p, "InputBoxTemplate")
  p.warn:SetSize(34, 20)
  p.warn:SetPoint("BOTTOM", p, "BOTTOM", 14, 15)
  p.warn:SetAutoFocus(false)
  p.warn:SetMaxLetters(4)
  p.warn:SetJustifyH("CENTER")
  local warnLabel = p:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  warnLabel:SetPoint("RIGHT", p.warn, "LEFT", -8, 0)
  warnLabel:SetText("Warn at")
  local warnX = p:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  warnX:SetPoint("LEFT", p.warn, "RIGHT", 2, 0)
  warnX:SetText("x")
  p.ShowWarn = function()
    local v = WarnAt()
    p.warn:SetText(v > 0 and string.format("%g", v) or "")
  end
  p.warn:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  p.warn:SetScript("OnEscapePressed", function(self) self.cancelled = true self:ClearFocus() end)
  p.warn:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
  p.warn:SetScript("OnEditFocusLost", function(self)
    local cancelled = self.cancelled
    self.cancelled = nil
    self:HighlightText(0, 0)
    if not cancelled then
      local text = (self:GetText() or ""):gsub("%s", ""):gsub("[xX]$", "")
      local v = tonumber(text)
      if text == "" or v == 0 then
        Store().warnAt = 0
      elseif v and v >= 1 then
        Store().warnAt = v
      else
        Print("the warning needs a multiplier of 1 or more, like 1.5; empty or 0 turns it off.")
      end
    end
    p.ShowWarn()
    Refresh()
  end)
  p.ShowWarn()
  Tip(p.warn, "Over-price warning", "Before a buy that costs this many times what the list planned for one, "
    .. "or more, the dock asks first. Empty or 0 turns it off. Items bought by price don't warn at or "
    .. "under the price you set.")
  -- Reset list (bottom right): start the list over, to buy it again
  local reset = Button(p, "Reset list", 120, 22, function()
    local name = ActiveName()
    if not name then return end
    ResetList(name)
  end)
  reset:SetPoint("BOTTOMRIGHT", -16, 14)
  Tip(reset, "Reset list", "Start this list over: what's been bought, spent and skipped goes back to zero, so you "
    .. "can buy it all again. The list and its expected prices stay.")
  -- Delete list (bottom left), with Auctionator's own trash icon
  local del = Button(p, "|TInterface\\AddOns\\Auctionator\\Images\\Trash_Icon:14:14|t Delete list", 120, 22, function()
    local name = ActiveName()
    if not name then return end
    -- defined at the click, so it's always the running copy's dialog
    StaticPopupDialogs["SHOPPINGDOCK_FORGET"] = {
      text = "Delete the shopping list \"%s\"?\n\nIt's deleted from Auctionator's shopping lists too.",
      button1 = DELETE or "Delete",
      button2 = CANCEL or "Cancel",
      OnAccept = function(_, listName) ForgetList(listName) end,
      timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
    }
    StaticPopup_Show("SHOPPINGDOCK_FORGET", name, nil, name)
  end)
  del:SetPoint("BOTTOMLEFT", 16, 14)
  Tip(del, "Delete list", "Delete this list: from the dock, with what's been bought on it, and from "
    .. "Auctionator's shopping lists. Asks first.")
  p:SetScript("OnShow", function() UpdateButton() end)
  p:SetScript("OnHide", function()
    UpdateButton()
    CloseMenu()
    NameDone()
    Release()
    if state.phase == "scan" then state = { phase = "idle" } end
    CancelQuote()
    if state.phase == "price" or state.phase == "ready" or state.phase == "start" then state = { phase = "idle" } end
  end)
  p:Hide()
  -- the host's house kit skins the shell and fonts, when there is one
  if NS.ThemeRegisterWindow then pcall(NS.ThemeRegisterWindow, p) end
end

local function Dock()
  local ahf = _G.AuctionHouseFrame
  panel:ClearAllPoints()
  if ahf and ahf:IsShown() then
    panel:SetPoint("TOPLEFT", ahf, "TOPRIGHT", 4, 0)
    local h = tonumber(ahf:GetHeight())
    panel:SetHeight(h and h > 400 and h or 560)
    panel.floating = false
  else
    -- away from the AH it floats: dragged where you like, and opens there next time
    local pos = Store().pos
    if type(pos) == "table" and pos[1] then
      panel:SetPoint(pos[1], UIParent, pos[2] or pos[1], tonumber(pos[3]) or 0, tonumber(pos[4]) or 0)
    else
      panel:SetPoint("CENTER")
    end
    panel:SetHeight(560)
    panel.floating = true
  end
  local h = tonumber(panel:GetHeight()) or 560
  panel.visible = math.max(4, math.min(MAX_ROWS, math.floor((h - LIST_TOP - FOOT) / ROW_H)))
end

local function ShowDock()
  if not Active() then return end
  if not panel then Build() end
  Dock()
  panel.scrolled = false
  panel:Show()
  if NS.ApplyTheme then pcall(NS.ApplyTheme, panel) end
  if atAH and Current() then Search() else Refresh() end
end

function SD.Show() ShowDock() end
function SD.Hide() if panel then panel:Hide() end end
function SD.Toggle()
  if panel and panel:IsShown() then panel:Hide() else ShowDock() end
end

-- The Shopping List button in the auction house window's title bar, left of the close button,
-- the same spot on every tab: bag icon, "Shopping List", how many items are left, and an arrow
-- pointing right to where the dock opens.
-- It's always there (unless the dock is switched off in settings), lists or no lists: with none,
-- the dock it opens is where one is made. Pressed in while the dock is open; a click opens or
-- closes the dock.
local ahButton

-- items still to buy on the dock's list (nil: no list picked)
local function LeftOnActive()
  local name = ActiveName()
  if not name or Track(name).forgotten then return nil end
  local n = 0
  for _, x in ipairs(Items(name) or {}) do
    if not IsDone(x) then n = n + 1 end
  end
  return n
end

local function BuildAHButton(ahf)
  local b = CreateFrame("Button", "ShoppingDockAHButton", ahf)
  b:SetHeight(18)
  b:SetFrameLevel(ahf:GetFrameLevel() + 20)
  -- a dark pill with a thin gold edge, so it reads as a button on the title bar
  b.edge = b:CreateTexture(nil, "BACKGROUND")
  b.edge:SetAllPoints()
  b.fill = b:CreateTexture(nil, "BORDER")
  b.fill:SetPoint("TOPLEFT", 1, -1)
  b.fill:SetPoint("BOTTOMRIGHT", -1, 1)
  -- pressed in (the dock is open): a shadow along the top inside edge
  b.shade = b:CreateTexture(nil, "BORDER", nil, 1)
  b.shade:SetPoint("TOPLEFT", 1, -1)
  b.shade:SetPoint("TOPRIGHT", -1, -1)
  b.shade:SetHeight(3)
  b.shade:SetColorTexture(0, 0, 0, 0.8)
  local hl = b:CreateTexture(nil, "HIGHLIGHT")
  hl:SetPoint("TOPLEFT", 1, -1)
  hl:SetPoint("BOTTOMRIGHT", -1, 1)
  hl:SetColorTexture(1, 0.82, 0, 0.15)
  b.icon = b:CreateTexture(nil, "ARTWORK")
  b.icon:SetSize(14, 14)
  b.icon:SetPoint("LEFT", 3, 0)
  b.icon:SetTexture("Interface\\Icons\\INV_Misc_Bag_10")
  b.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
  b.label = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  b.label:SetPoint("LEFT", b.icon, "RIGHT", 4, 0)
  -- the arrow points right, where the dock opens
  b.arrow = b:CreateTexture(nil, "OVERLAY")
  b.arrow:SetSize(12, 12)
  b.arrow:SetPoint("LEFT", b.label, "RIGHT", 4, 0)
  b.arrow:SetTexture("Interface\\ChatFrame\\ChatFrameExpandArrow")
  -- up: dark with a soft gold edge, arrow pointing right (open). Down: the dock is open, so it
  -- sits pressed in, gold-lit, nudged down a pixel, arrow pointing back left (close).
  function b:SetDown(down)
    self.down = down
    if down then
      self.edge:SetColorTexture(1, 0.82, 0, 1)
      self.fill:SetColorTexture(0.22, 0.17, 0.04, 0.95)
      self.arrow:SetTexCoord(1, 0, 0, 1)
    else
      self.edge:SetColorTexture(0.85, 0.68, 0.2, 0.6)
      self.fill:SetColorTexture(0.05, 0.05, 0.06, 0.9)
      self.arrow:SetTexCoord(0, 1, 0, 1)
    end
    self.shade:SetShown(down and true or false)
    local d = down and 1 or 0
    self.icon:SetPoint("LEFT", 3 + d, -d)
  end
  b:SetScript("OnMouseDown", function(self) self.icon:SetPoint("LEFT", 4, -1) end)
  b:SetScript("OnMouseUp", function(self) self:SetDown(self.down) end)
  b:SetScript("OnClick", function()
    GameTooltip:Hide()
    SD.Toggle()
  end)
  b:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOMLEFT")
    GameTooltip:SetText("Shopping List")
    local name = ActiveName()
    if name then
      local left = LeftOnActive()
      GameTooltip:AddLine(name, 1, 0.82, 0)
      if left then GameTooltip:AddLine(left .. " item" .. (left == 1 and "" or "s") .. " left to buy", 1, 1, 1) end
    end
    local n = #DockLists()
    GameTooltip:AddLine(n == 0 and "No shopping lists yet. Make one in the dock."
      or (n .. " shopping list" .. (n == 1 and "" or "s")), 0.7, 0.7, 0.7)
    GameTooltip:AddLine(self.down and "|cffffd100Click|r to close the dock"
      or "|cffffd100Click|r to open the dock beside the auction house", 1, 1, 1)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  if ahf.CloseButton then
    b:SetPoint("RIGHT", ahf.CloseButton, "LEFT", -6, 0)
  else
    b:SetPoint("TOPRIGHT", ahf, "TOPRIGHT", -30, -3)
  end
  b:SetDown(false)
  b:Hide()
  ahButton = b
end

UpdateButton = function()
  if not Active() then return end
  local ahf = _G.AuctionHouseFrame
  if not ahf then return end
  if not ahButton then BuildAHButton(ahf) end
  -- always shown, lists or no lists; pressed in while the dock is open
  local open = panel and panel:IsShown() and true or false
  local show = open or SD.IsEnabled()
  ahButton:SetShown(show and true or false)
  if not show then return end
  ahButton:SetDown(open)
  local left = LeftOnActive()
  ahButton.label:SetText("Shopping List" .. (left and left > 0 and ("  |cffffffff" .. left .. "|r") or ""))
  local w = 3 + 14 + 4 + (tonumber(ahButton.label:GetStringWidth()) or 80) + 4
    + 12 + 6
  ahButton:SetWidth(math.floor(w + 0.5))
end

-- The "Show shopping list dock" option: off hides the AH button and the dock, and stops the
-- dock opening by itself. The minimap button and slash command still open it.
-- The over-price warning's multiplier (/sdock warn 2): a number of 1 or more; "off" or 0 turns it off.
function SD.SetWarnAt(v)
  if not Active() then return false end
  local text = tostring(v or ""):lower():gsub("%s", ""):gsub("x$", "")
  local n = tonumber(text)
  if text == "" then
    local at = WarnAt()
    Print(at > 0 and ("warns at " .. string.format("%g", at) .. "x the planned price. /sdock warn 2 changes it, "
      .. "/sdock warn off turns it off.") or "the over-price warning is off. /sdock warn 1.5 turns it on.")
    return true
  elseif text == "off" or n == 0 then
    Store().warnAt = 0
    Print("over-price warning off.")
  elseif n and n >= 1 then
    Store().warnAt = n
    Print("warns at " .. string.format("%g", n) .. "x the planned price.")
  else
    Print("the warning needs a multiplier of 1 or more, like 1.5.")
    return false
  end
  if panel then panel.ShowWarn() Refresh() end
  return true
end

-- Shared lists' chat link colour: ShoppingDockDB.linkColor = { r, g, b } (0-1), nil for the
-- default, the system message yellow a little toward orange. Read as each chat line comes in.
local LINK_DEFAULT = { r = 1, g = 0.8, b = 0 }
function SD.LinkColor()
  local c = Store().linkColor
  if type(c) == "table" and tonumber(c.r) and tonumber(c.g) and tonumber(c.b) then
    return math.max(0, math.min(1, c.r)), math.max(0, math.min(1, c.g)), math.max(0, math.min(1, c.b))
  end
  return LINK_DEFAULT.r, LINK_DEFAULT.g, LINK_DEFAULT.b
end
function SD.SetLinkColor(r, g, b)
  if r == nil then
    Store().linkColor = nil
  else
    Store().linkColor = { r = tonumber(r) or 1, g = tonumber(g) or 1, b = tonumber(b) or 1 }
  end
end

function SD.SetEnabled(on)
  Store().enabled = on and true or false
  if not on and panel then panel:Hide() end
  UpdateButton()
end

-- A list was made or changed: the dock follows it, and opens if you're at the AH.
local function Follow(name, fresh)
  if type(name) ~= "string" then return end
  local L = Track(name, fresh)
  L.forgotten = nil
  Store().active = name
  if not fresh and not L.craft then
    -- items the list no longer has drop out of its progress
    local raw = FindRaw(name)
    if raw then
      local keep = {}
      for _, str in ipairs(raw.items) do
        local n = type(str) == "string" and ParseTerm(str)
        if n then keep[n:lower()] = true end
      end
      for key in pairs(L.items) do
        if not keep[key] then L.items[key] = nil end
      end
    end
  end
  Items(name) -- note what each item costs now: the "Listed at" prices
  if not SD.IsEnabled() then return end
  if panel and panel:IsShown() then
    panel.scrolled = false
    Search()
  elseif atAH then
    C_Timer.After(0.2, ShowDock)
  end
end

------------------------------------------------------------------------------------------------
-- Lists made and changed in the dock. Auctionator keeps the list: the dock asks it to make one,
-- add an item or drop one, with the calls its own Shopping tab makes. Its list events bring the
-- change back through Follow; if they don't (the listener never registered) the dock calls Follow.

local function Trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local WAIT = "wait for the purchase or the rescan to finish first."
local NO_AUCTIONATOR = "Auctionator keeps the shopping lists, and it isn't loaded."

NewList = function(text)
  if not Active() then return false end
  local name = Trim(text)
  if name == "" then return false end
  if Busy() then
    Print(WAIT)
    return false
  end
  if FindRaw(name) then
    Print("there's already a list called \"" .. name .. "\". Opened it.")
    SelectList(name)
    return true
  end
  local api = Auctionator and Auctionator.API and Auctionator.API.v1
  if not (api and api.CreateShoppingList) then
    Print(NO_AUCTIONATOR)
    return false
  end
  Release()
  local ok, err = pcall(api.CreateShoppingList, CALLER, name, {})
  if not (ok and FindRaw(name)) then
    Log("new list", ok and "Auctionator didn't make it" or err)
    return false
  end
  local s = Store()
  if s.active ~= name or not s.lists[name] then Follow(name, true) end
  if panel then panel.scrolled, panel.offset = false, 0 end
  Refresh()
  UpdateButton()
  return true
end

-- text: a shift-clicked link, an item ID or a name, with an optional amount on the end ("x20").
-- pick: the type-ahead row chosen for it ({ id, name }); the text then only gives the amount.
AddItem = function(text, pick, toList)
  local list = toList or ActiveName()
  if not (Active() and list and FindRaw(list)) then return false end
  local L = Track(list)
  if L.craft then return false end
  text = Trim(text)
  if text == "" then return false end
  if Busy() then
    Print(WAIT)
    return false
  end
  local qty
  local body, n = text:match("^(.-)%s+x%s*(%d+)$")
  if body and body ~= "" then
    text, qty = body, tonumber(n)
    if qty < 1 then qty = nil end
  end
  local id = tonumber(text:match("item:(%d+)")) or tonumber(text:match("^%d+$"))
  local itemName
  if pick then
    id, itemName = pick.id, pick.name
  elseif id then
    itemName = text:match("%[(.-)%]") or ItemName(id)
    if not itemName then
      if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
      Print("item " .. id .. " isn't loaded yet. Press Enter again in a moment, or type its name.")
      return false
    end
  else
    id = IdForName(text)
    itemName = id and ItemName(id) or text
  end
  local key = itemName:lower()
  if list == ActiveName() then
    if FindItem(key) then
      Print(itemName .. " is already on this list.")
      FocusItem(key)
      return true
    end
  else
    for _, str in ipairs(FindRaw(list).items) do
      local n = type(str) == "string" and ParseTerm(str)
      if n and n:lower() == key then
        Print(itemName .. " is already on " .. list .. ".")
        return true
      end
    end
  end
  local api = Auctionator and Auctionator.API and Auctionator.API.v1
  local lm = Auctionator and Auctionator.Shopping and Auctionator.Shopping.ListManager
  if not (api and api.ConvertToSearchString and lm and lm.GetByName) then
    Print(NO_AUCTIONATOR)
    return false
  end
  local okS, str = pcall(api.ConvertToSearchString, CALLER,
    { searchString = itemName, isExact = true, categoryKey = "", quantity = qty })
  if not (okS and type(str) == "string") then str = '"' .. itemName .. '"' end
  -- the name's ID goes in the index first, so the list's own read of the new item finds it
  if id then
    IdForName(itemName)
    IndexName(itemName, id)
  end
  Release()
  L.focus = key -- the dock goes to the new item
  local ok, err = pcall(function() lm:GetByName(list):InsertItem(str) end)
  if not ok then
    Log("add item", err)
    return false
  end
  -- Auctionator's list event brings it back through Follow, which also makes it the dock's list
  if not L.items[key] or ActiveName() ~= list then Follow(list, false) end
  if toList then Print(itemName .. " added to " .. list .. ".") end
  UpdateButton()
  return true
end

RemoveItem = function(key)
  local list = ActiveName()
  if not (Active() and list and key) then return end
  local L = Track(list)
  if L.craft then return end
  if Busy() then
    Print(WAIT)
    return
  end
  local raw = FindRaw(list)
  local api = Auctionator and Auctionator.API and Auctionator.API.v1
  if not (raw and api and api.DeleteShoppingListItem) then return end
  -- every line of the list that is this item (the same item twice is one row here)
  local drop, label = {}, nil
  for _, str in ipairs(raw.items) do
    local n = type(str) == "string" and ParseTerm(str)
    if n and n:lower() == key then
      drop[#drop + 1] = str
      label = n
    end
  end
  if #drop == 0 then return end
  Release()
  if L.focus == key then L.focus = nil end
  for _, str in ipairs(drop) do
    local ok, err = pcall(api.DeleteShoppingListItem, CALLER, list, str)
    if not ok then Log("remove item", err) end
  end
  if L.items[key] then Follow(list, false) end
  if not FindItem(key) then Print(label .. " taken off " .. list .. ".") end
  UpdateButton()
end

------------------------------------------------------------------------------------------------
-- The public API, for addons that make shopping lists (see README.md):
--
--   ShoppingDock.SetListPlan(listName, plan)
--     Call it right after Auctionator.API.v1.CreateShoppingList. plan is either a list
--     { { id = itemID, name = "Linen Cloth", qty = 20, planned = 12345 }, ... } or a map
--     { [itemID] = { qty = 20, planned = 12345 } }. planned is the total copper you expect
--     those qty to cost. The dock shows spending against it instead of the price when listed.
--     Optional, for buying by price: limit (copper each, offered in the price box) and budget
--     (copper in all, the spend target offered with it).
--
--   ShoppingDock.ShowShoppingList(listName)  opens the dock on that list.

-- The addon that called: the first stack line outside this file names its folder
-- (Interface/AddOns/<folder>/...). Read from the whole stack, so the level doesn't matter.
local function CallerAddon()
  if not debugstack then return nil end
  local ok, st = pcall(debugstack, 1, 12, 0)
  if not (ok and type(st) == "string") then return nil end
  for line in st:gmatch("[^\n]+") do
    if not line:find("ShoppingDock%.lua") then
      local folder = line:match("AddOns[/\\]([^/\\]+)[/\\]")
      if folder then return folder end
    end
  end
end

function SD.SetListPlan(listName, plan, source)
  if not (Active() and type(listName) == "string" and type(plan) == "table") then return false end
  local L = Track(listName)
  L.plan = {}
  -- which addon made the list, for the list picker's groups
  L.source = type(source) == "string" and source ~= "" and source or CallerAddon() or L.source
  local function Add(id, e)
    id = tonumber(id)
    if not (id and type(e) == "table") then return end
    local name = type(e.name) == "string" and e.name or ItemName(id)
    L.plan[id] = { qty = tonumber(e.qty), planned = tonumber(e.planned), name = name, limit = tonumber(e.limit),
      budget = tonumber(e.budget) }
    IndexName(name, id)
    if name then
      local rec = L.items[name:lower()]
      if rec then
        rec.id = id
        rec.expect = nil -- the maker's new price wins over an older rescan
      end
    end
  end
  if plan[1] then
    for _, e in ipairs(plan) do Add(e.id or e.itemID, e) end
  else
    for id, e in pairs(plan) do Add(id, e) end
  end
  local ok, err = pcall(Follow, listName, false)
  if not ok then Log("SetListPlan", err) end
  return true
end

-- A craft list: one craft's reagents and a crafts count the player changes in the dock.
--   craft = { id = itemID made (nil for an enchant), name, icon, makes = items per craft,
--     count = crafts to start on, sell = copper one craft's items sell for (optional),
--     reagents = { { id, name, per = needed per craft, have, price = copper each, vendor = true
--     when a vendor sells it } } }
-- The dock makes (or replaces) the Auctionator list under listName itself, and keeps it in step
-- when the count changes. have defaults to bags + bank.
function SD.SetCraftList(listName, craft, source)
  if not (Active() and type(listName) == "string" and type(craft) == "table" and type(craft.reagents) == "table") then
    return false
  end
  local c = { id = tonumber(craft.id), name = type(craft.name) == "string" and craft.name or nil,
    icon = (type(craft.icon) == "number" or type(craft.icon) == "string") and craft.icon or nil,
    makes = math.max(1, math.floor(tonumber(craft.makes) or 1)),
    count = math.max(1, math.min(999, math.floor(tonumber(craft.count) or 1))),
    sell = tonumber(craft.sell), reagents = {} }
  if not c.name and c.id then c.name = ItemName(c.id) end
  for _, r in ipairs(craft.reagents) do
    local id, per = tonumber(type(r) == "table" and r.id), tonumber(type(r) == "table" and r.per)
    if id and per and per > 0 then
      local nm = type(r.name) == "string" and r.name or ItemName(id)
      c.reagents[#c.reagents + 1] = { id = id, name = nm, per = per,
        have = math.max(0, math.floor(tonumber(r.have) or Owned(id))),
        price = tonumber(r.price), vendor = r.vendor and true or nil }
      IndexName(nm, id)
    end
  end
  if #c.reagents == 0 then return false end
  local L = Track(listName, true)
  L.craft = c
  L.source = type(source) == "string" and source ~= "" and source or CallerAddon()
  if not WriteCraftList(listName) then
    Store().lists[listName] = nil
    return false
  end
  local ok, err = pcall(Follow, listName, false)
  if not ok then Log("SetCraftList", err) end
  UpdateButton()
  return true
end

function SD.ShowShoppingList(listName)
  if not Active() then return end
  if type(listName) == "string" and FindRaw(listName) then
    Store().active = listName
    Track(listName).forgotten = nil
  end
  if SD.IsEnabled() then ShowDock() end
end

-- A newer copy took over: this one hides its frames and goes quiet.
function SD._Retire()
  if panel then panel:Hide() end
  if ahButton then ahButton:Hide() end
end

------------------------------------------------------------------------------------------------
-- Following Auctionator's lists. Its EventBus calls listeners in a plain loop with no error
-- guard, so everything here is wrapped. Runs inside the call on purpose: a maker's
-- SetListPlan right after CreateShoppingList must land after the list is reset, not before.

local listListener = {}
function listListener:ReceiveEvent(event, name)
  if not Active() then return end
  if writing and name == writing then return end -- the dock rewriting a craft list
  local ok, err = pcall(function()
    local ev = Auctionator.Shopping.Events
    if event == ev.ListImportFinished then
      Follow(name, true) -- a new list (or one replaced under the same name)
    elseif event == ev.ListItemChange and type(name) == "string" then
      Follow(name, false)
    elseif event == ev.ListMetaChange and type(name) == "string" and FindRaw(name) and not Store().lists[name] then
      Follow(name, true) -- made in Auctionator's Shopping tab
    end
    if panel and panel:IsShown() then Refresh() end
    UpdateButton()
  end)
  if not ok then Log("list event", err) end
end

local function WatchLists()
  local ev = Auctionator and Auctionator.Shopping and Auctionator.Shopping.Events
  if listListener.on or not (ev and Auctionator.EventBus) then return end
  local names = {}
  for _, k in ipairs({ "ListImportFinished", "ListItemChange", "ListMetaChange" }) do
    if ev[k] then names[#names + 1] = ev[k] end
  end
  listListener.on = pcall(Auctionator.EventBus.Register, Auctionator.EventBus, listListener, names)
end

------------------------------------------------------------------------------------------------
-- Sharing a list in chat. Shift-click a list name and "[ShoppingDock: Raid Consumables]" goes
-- into the chat box as plain text: the server won't carry an addon's own link. Every dock that
-- sees that text in chat turns it into a link. Hovering the link asks the list's owner for the
-- list by hidden addon whisper and shows it in a tooltip; clicking it opens a window with Add to
-- my lists. Players without a dock just see the text.
-- Addon messages (prefix "ShoppingDock", by whisper):
--   Q <rid> <name>             asks for a list
--   D <rid> <i> <n> <part>     answers, in n parts
--   N <rid>                    no such list
-- The list itself: records split by "~", fields by "^", free text escaped with Enc.

local SetupShare, OnShareMessage
-- a function, not a do block: the main chunk is near Lua's 200-locals limit
local function ShareSection()
  local SHARE_PREFIX = "ShoppingDock"
  local SHARE_TAG = "[ShoppingDock: "
  local SHARE_LINK = "addon:ShoppingDock:"
  local SHARE_SOURCE = "Shared lists"
  local SHARE_WAIT = 6 -- seconds to wait for the owner's answer, from the last part heard
  local SHARE_KEEP = 120 -- seconds a fetched list is kept before hovering asks again
  local SHARE_CHUNK = 220 -- bytes of list per addon message (255 with the header)
  local SHARE_ROWS = 25 -- rows shown in the tooltip and the window

  local function Secret(v) return issecretvalue and issecretvalue(v) or false end
  local function Enc(s)
    return (tostring(s or ""):gsub("[%%%^~:|%]\t\n\r]", function(c) return string.format("%%%02X", c:byte()) end))
  end
  local function Dec(s) return (tostring(s or ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)) end

  local function Short(n) return (tostring(n or ""):match("^[^-]+")) end
  local function IsMe(n)
    if type(n) ~= "string" then return false end
    local me = UnitName("player")
    if not n:find("-", 1, true) then return n == me end
    local realm = GetNormalizedRealmName and GetNormalizedRealmName()
    return Short(n) == me and (not realm or n:match("-(.+)$") == realm)
  end
  -- the sender of an addon message against the owner named in chat (either may lack the realm)
  local function SamePlayer(a, b)
    if a == b then return true end
    local ra, rb = a:match("-(.+)$"), b:match("-(.+)$")
    return Short(a) == Short(b) and (not ra or not rb or ra == rb)
  end

  local function ItemIcon(id)
    local t = id and C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(id)
    return t and ("|T" .. t .. ":14:14|t ") or ""
  end

  -- The list as text: the Auctionator search strings, each item with its amount and price each,
  -- or for a craft list the craft and its reagents.
  -- Lists offered by ShareList: not in your lists, only answered from here.
  -- ShoppingDockDB.offered = { [name] = { p = payload, t = time() } }, the newest OFFER_MAX for
  -- OFFER_DAYS, so links already in chat keep working after a reload.
  local OFFER_MAX, OFFER_DAYS = 30, 7
  local function Offered()
    local s = Store()
    if type(s.offered) ~= "table" then s.offered = {} end
    return s.offered
  end
  local function PruneOffered()
    local o, keep, now = Offered(), {}, time()
    for name, e in pairs(o) do
      if type(e) ~= "table" or type(e.p) ~= "string" or now - (tonumber(e.t) or 0) > OFFER_DAYS * 86400 then
        o[name] = nil
      else
        keep[#keep + 1] = name
      end
    end
    table.sort(keep, function(a, b) return o[a].t > o[b].t end)
    for i = OFFER_MAX + 1, #keep do o[keep[i]] = nil end
  end

  local function SharePayload(name)
    local off = Offered()[name]
    if type(off) == "table" and type(off.p) == "string" then return off.p end
    local raw = FindRaw(name)
    local items, L = Items(name)
    if not (raw and items) then return nil end
    local out = { "V^1", "L^" .. Enc(name) }
    local function Row(...)
      local f = { ... }
      for i = 1, select("#", ...) do f[i] = f[i] == nil and "" or tostring(f[i]) end
      out[#out + 1] = table.concat(f, "^")
    end
    local function Copper(v) return v and math.floor(v + 0.5) or nil end
    if L.craft then
      local c = L.craft
      Row("C", c.id, Enc(c.icon), c.makes, c.count, Copper(c.sell), Enc(c.name))
      for _, r in ipairs(c.reagents) do Row("R", r.id, r.per, Copper(r.price), r.vendor and 1 or nil, Enc(r.name)) end
    else
      for _, str in ipairs(raw.items) do
        if type(str) == "string" then Row("S", Enc(str)) end
      end
      for _, x in ipairs(items) do Row("I", x.rec.id, Want(x), Copper(Each(x)), Enc(x.name)) end
    end
    return table.concat(out, "~")
  end

  -- A list for someone else: into chat as a link, without going into your own lists or the dock.
  -- items = { { id, name, qty, each = copper each (optional) } }. True when the link went in.
  function SD.ShareList(name, items)
    if type(name) ~= "string" or name == "" or type(items) ~= "table" then return false end
    if name:find("[%]|]") then
      Print("a list name with ] or | in it can't go in chat.")
      return false
    end
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    if not (api and api.ConvertToSearchString) then
      Print(NO_AUCTIONATOR)
      return false
    end
    local out, rows = { "V^1", "L^" .. Enc(name) }, {}
    for _, it in ipairs(items) do
      local qty = math.floor(tonumber(it.qty) or 0)
      local nm = it.name or ItemName(it.id)
      if qty > 0 and type(nm) == "string" and nm ~= "" then
        local ok, str = pcall(api.ConvertToSearchString, CALLER,
          { searchString = nm, isExact = true, categoryKey = "", quantity = qty })
        if ok and type(str) == "string" then
          out[#out + 1] = "S^" .. Enc(str)
          local each = tonumber(it.each)
          rows[#rows + 1] = table.concat({ "I", tostring(it.id or ""), tostring(qty),
            each and tostring(math.floor(each + 0.5)) or "", Enc(nm) }, "^")
        end
      end
    end
    if #rows == 0 then
      Print("nothing on the list to share.")
      return false
    end
    for _, r in ipairs(rows) do out[#out + 1] = r end
    Offered()[name] = { p = table.concat(out, "~"), t = time() }
    PruneOffered()
    LinkList(name)
    return true
  end

  local function ParsePayload(text)
    local d = { strs = {}, items = {} }
    for line in text:gmatch("[^~]+") do
      local f = {}
      for v in (line .. "^"):gmatch("([^%^]*)%^") do f[#f + 1] = v end
      local k = f[1]
      if k == "L" then
        d.name = Dec(f[2])
      elseif k == "S" then
        d.strs[#d.strs + 1] = Dec(f[2])
      elseif k == "I" then
        d.items[#d.items + 1] = { id = tonumber(f[2]), qty = tonumber(f[3]) or 1, each = tonumber(f[4]), name = Dec(f[5]) }
      elseif k == "C" then
        local icon, nm = Dec(f[3]), Dec(f[7])
        d.craft = { id = tonumber(f[2]), icon = tonumber(icon) or (icon ~= "" and icon or nil),
          makes = tonumber(f[4]) or 1, count = tonumber(f[5]) or 1, sell = tonumber(f[6]),
          name = nm ~= "" and nm or nil, reagents = {} }
      elseif k == "R" and d.craft then
        local nm = Dec(f[6])
        d.craft.reagents[#d.craft.reagents + 1] = { id = tonumber(f[2]), per = tonumber(f[3]), price = tonumber(f[4]),
          vendor = f[5] == "1" or nil, name = nm ~= "" and nm or nil }
      end
    end
    if not d.name or d.name == "" then return nil end
    if d.craft then
      for _, r in ipairs(d.craft.reagents) do
        if r.id and r.per then
          d.items[#d.items + 1] = { id = r.id, qty = r.per * d.craft.count, each = r.price,
            name = r.name or ItemName(r.id) or ("item " .. r.id), vendor = r.vendor, per = r.per }
        end
      end
    end
    return d
  end

  -- Outgoing addon messages, paced under the game's allowance (a burst of about 10, then 1 a second).
  local outQ, pumping = {}, false
  local tokens, filled = 8, 0 -- a burst of 8, refilled at one a second
  local function Pump()
    pumping = false
    local m = outQ[1]
    if not m then return end
    local now = GetTime()
    tokens, filled = math.min(8, tokens + (now - filled)), now
    if tokens >= 1 then
      local ok, r = pcall(C_ChatInfo.SendAddonMessage, SHARE_PREFIX, m.text, "WHISPER", m.to)
      if ok and r ~= false and (type(r) ~= "number" or r == 0) then
        table.remove(outQ, 1)
        tokens = tokens - 1
        if outQ[1] then
          pumping = true
          C_Timer.After(tokens >= 1 and 0.05 or 1, Pump)
        end
        return
      end
      m.tries = (m.tries or 0) + 1
      if m.tries > 5 then table.remove(outQ, 1) end
    end
    if outQ[1] then
      pumping = true
      C_Timer.After(1.1, Pump)
    end
  end
  local function Send(to, text)
    if not (C_ChatInfo and C_ChatInfo.SendAddonMessage) then return end
    outQ[#outQ + 1] = { to = to, text = text }
    if not pumping then Pump() end
  end

  -- Someone asked for one of your lists.
  local answered = {}
  local function Answer(sender, rid, name)
    local key = sender .. "\1" .. name
    if answered[key] and GetTime() - answered[key] < 3 then return end -- hovering on and off
    answered[key] = GetTime()
    local payload = SharePayload(name)
    if not payload then
      Send(sender, "N\t" .. rid)
      return
    end
    local parts, i = {}, 1
    while i <= #payload do
      local j = math.min(#payload, i + SHARE_CHUNK - 1)
      -- don't cut a UTF-8 character in two
      while j < #payload and j > i do
        local b = payload:byte(j + 1)
        if b >= 0x80 and b < 0xC0 then j = j - 1 else break end
      end
      parts[#parts + 1] = payload:sub(i, j)
      i = j + 1
    end
    for k, part in ipairs(parts) do Send(sender, "D\t" .. rid .. "\t" .. k .. "\t" .. #parts .. "\t" .. part) end
  end

  -- Lists asked for: [owner \1 name] = { owner, name, state = asking | ok | none | offline, data,
  -- t, rid, parts, n, open (clicked: the window shows it) }
  local shared = {}
  local hover -- { frame, key }: the link the mouse is on
  local sharedWin
  local FillShared -- below, with its window

  -- A thin rule across the tooltip on a blank line of its own, between one block and the next
  -- (as TooltipExtras does). The textures are hidden again when the tooltip clears.
  local rules = {}
  local function HideRules()
    for _, t in ipairs(rules) do t:Hide() end
  end
  local function Rule(tt)
    tt:AddLine(" ")
    local left = tt:GetName() and _G[tt:GetName() .. "TextLeft" .. tt:NumLines()]
    if not left then return end
    if #rules == 0 then
      tt:HookScript("OnHide", HideRules)
      if tt:HasScript("OnTooltipCleared") then tt:HookScript("OnTooltipCleared", HideRules) end
    end
    local t
    for _, r in ipairs(rules) do
      if not r:IsShown() then t = r break end
    end
    if not t then
      t = tt:CreateTexture(nil, "OVERLAY")
      t:SetColorTexture(1, 1, 1, 0.2)
      t:SetHeight(1)
      rules[#rules + 1] = t
    end
    t:ClearAllPoints()
    t:SetPoint("LEFT", left, "LEFT", 0, 0)
    t:SetPoint("RIGHT", tt, "RIGHT", -10, 0)
    t:Show()
  end

  local function ShowTip(e, frame)
    GameTooltip:SetOwner(frame, "ANCHOR_CURSOR")
    GameTooltip:ClearLines()
    GameTooltip:AddLine("Shopping list: " .. e.name, 1, 0.82, 0)
    GameTooltip:AddLine("from " .. Short(e.owner), 0.6, 0.6, 0.6)
    if e.state == "asking" then
      GameTooltip:AddLine("Asking " .. Short(e.owner) .. " for the list...", 0.6, 0.6, 0.6)
    elseif e.state == "offline" then
      GameTooltip:AddLine(Short(e.owner) .. " didn't answer: offline, or without ShoppingDock.", 1, 0.4, 0.4, true)
    elseif e.state == "none" then
      GameTooltip:AddLine(Short(e.owner) .. " doesn't have this list any more.", 1, 0.4, 0.4, true)
    else
      local d = e.data
      Rule(GameTooltip)
      if d.craft then
        GameTooltip:AddDoubleLine(ItemIcon(d.craft.id) .. (d.craft.name or "Craft"), "Crafts x" .. d.craft.count,
          1, 1, 1, 1, 0.82, 0)
      end
      local total = 0
      for i, it in ipairs(d.items) do
        if i <= SHARE_ROWS then
          GameTooltip:AddDoubleLine(ItemIcon(it.id) .. it.name .. " x" .. it.qty .. (it.vendor and GREY .. " (vendor)|r" or ""),
            it.each and Money(it.each * it.qty) or "?", 1, 1, 1, 1, 1, 1)
        end
        total = total + (it.each or 0) * it.qty
      end
      if #d.items > SHARE_ROWS then GameTooltip:AddLine("+" .. (#d.items - SHARE_ROWS) .. " more", 0.6, 0.6, 0.6) end
      if #d.items == 0 then GameTooltip:AddLine("The list is empty.", 0.6, 0.6, 0.6) end
      Rule(GameTooltip)
      GameTooltip:AddDoubleLine("Total", Money(total), 1, 0.82, 0, 1, 1, 1)
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine("Click to open it and add it to your lists.", 0.6, 0.6, 0.6)
    end
    GameTooltip:Show()
  end

  -- an answer came, or none did
  local function Updated(e)
    local key = e.owner .. "\1" .. e.name
    if hover and hover.key == key and shared[key] == e then pcall(ShowTip, e, hover.frame) end
    if e.open and sharedWin and sharedWin:IsShown() and sharedWin.key == key then FillShared(e) end
  end

  local function Fetch(owner, name)
    local key = owner .. "\1" .. name
    local e = shared[key]
    local now = GetTime()
    if e and ((e.state == "asking" and now - e.t < SHARE_WAIT) or (e.state == "ok" and now - e.t < SHARE_KEEP)) then
      return e, key
    end
    if IsMe(owner) then
      local payload = SharePayload(name)
      local data = payload and ParsePayload(payload)
      e = { owner = owner, name = name, t = now, state = data and "ok" or "none", data = data }
      shared[key] = e
      return e, key
    end
    local old = e
    e = { owner = owner, name = name, t = now, state = "asking", rid = tostring(math.random(100000, 999999)), parts = {},
      data = old and old.data }
    shared[key] = e
    Send(owner, "Q\t" .. e.rid .. "\t" .. name)
    -- gives up SHARE_WAIT seconds after the last thing heard: a long list comes in many parts
    local function Expire()
      if shared[key] ~= e or e.state ~= "asking" then return end
      local left = SHARE_WAIT - (GetTime() - e.t)
      if left > 0.01 then
        C_Timer.After(left, Expire)
        return
      end
      e.state = "offline"
      Updated(e)
    end
    C_Timer.After(SHARE_WAIT, Expire)
    return e, key
  end

  OnShareMessage = function(prefix, text, sender)
    if Secret(prefix) or prefix ~= SHARE_PREFIX then return end
    if Secret(text) or Secret(sender) or type(text) ~= "string" or type(sender) ~= "string" then return end
    local kind = text:sub(1, 1)
    if kind == "Q" then
      local rid, name = text:match("^Q\t(%d+)\t(.+)$")
      if rid then Answer(sender, rid, name) end
      return
    end
    local rid = text:match("^[DN]\t(%d+)")
    if not rid then return end
    for _, e in pairs(shared) do
      if e.state == "asking" and e.rid == rid and SamePlayer(sender, e.owner) then
        if kind == "N" then
          e.state = "none"
          Updated(e)
          return
        end
        local k, n, part = text:match("^D\t%d+\t(%d+)\t(%d+)\t(.*)$")
        k, n = tonumber(k), tonumber(n)
        if not (k and n and n > 0 and k <= n) then return end
        e.parts[k], e.n, e.t = part, n, GetTime()
        for i = 1, n do
          if not e.parts[i] then return end
        end
        e.data = ParsePayload(table.concat(e.parts, "", 1, n))
        e.state, e.t, e.parts = e.data and "ok" or "none", GetTime(), nil
        Updated(e)
        return
      end
    end
  end

  -- the chat link's colour as "ffrrggbb": the player's pick (settings), else amber
  local function LinkHex()
    local r, g, b = SD.LinkColor()
    return string.format("ff%02x%02x%02x", math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5))
  end

  local function ParseLink(link)
    if type(link) ~= "string" or Secret(link) then return nil end
    local owner, name = link:match("^" .. SHARE_LINK .. "([^:]+):(.+)$")
    if owner then return owner, Dec(name) end
  end

  -- The name a shared list starts with in the window: its own, or with the sender's name on when
  -- you already have a list called that.
  local function FreeName(d, owner)
    local name, n = d.name, 2
    if FindRaw(name) then name = d.name .. " (" .. Short(owner) .. ")" end
    while FindRaw(name) do
      name = d.name .. " (" .. Short(owner) .. " " .. n .. ")"
      n = n + 1
    end
    return name
  end

  -- What's typed in the window, kept for one received list: name, amounts by row, crafts count.
  local function Edits(f, e)
    if f.editsFor ~= e.data then
      local d = e.data
      f.editsFor, f.offset = d, 0
      f.edits = { name = d and FreeName(d, e.owner) or "", qty = {}, count = d and d.craft and d.craft.count or 1 }
    end
    return f.edits
  end

  -- a row's amount after edits: a craft list's follow the crafts count
  local function RowQty(f, d, i)
    local it = d.items[i]
    if d.craft then return (it.per or 0) * f.edits.count end
    local q = f.edits.qty[i]
    if q == nil then return it.qty end
    return q
  end

  -- a search string with a new amount, through Auctionator's own converters (nil if they fail)
  local function WithQty(str, qty)
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    if not (api and api.ConvertFromSearchString and api.ConvertToSearchString) then return nil end
    local ok, term = pcall(api.ConvertFromSearchString, CALLER, str)
    if not (ok and type(term) == "table") then return nil end
    term.quantity = qty
    local ok2, out = pcall(api.ConvertToSearchString, CALLER, term)
    return ok2 and type(out) == "string" and out or nil
  end

  -- Add the list in the window to your own lists, under the name and amounts typed there.
  local function AddShared(e)
    local f = sharedWin
    local d = e and e.data
    if not (f and d) then return end
    if Busy() then
      Print(WAIT)
      return
    end
    local name = Trim(f.nameBox:GetText())
    if name == "" then
      Print("give the list a name first.")
      return
    end
    if FindRaw(name) then
      Print("you already have a list called \"" .. name .. "\"; pick another name.")
      return
    end
    local ok
    if d.craft then
      local c = {}
      for k, v in pairs(d.craft) do c[k] = v end
      c.count = f.edits.count
      ok = SD.SetCraftList(name, c, SHARE_SOURCE)
    else
      local api = Auctionator and Auctionator.API and Auctionator.API.v1
      if not (api and api.CreateShoppingList) then
        Print(NO_AUCTIONATOR)
        return
      end
      -- rows by name, for matching the search strings to them
      local rowOf = {}
      for i, it in ipairs(d.items) do rowOf[it.name:lower()] = i end
      local strs, seen, plan = {}, {}, {}
      for _, str in ipairs(d.strs) do
        local nm = ParseTerm(str)
        local i = nm and rowOf[nm:lower()]
        local q = f.edits.qty[i or 0]
        if not i or q == nil then
          strs[#strs + 1] = str -- not changed: as it came
        elseif q > 0 and not seen[i] then
          -- changed: one search string for the item at the new amount
          seen[i] = true
          strs[#strs + 1] = WithQty(str, q) or str
        end
      end
      for i, it in ipairs(d.items) do
        local q = RowQty(f, d, i)
        if it.id and it.each and q > 0 then plan[#plan + 1] = { id = it.id, name = it.name, qty = q, planned = it.each * q } end
      end
      if #strs == 0 then
        Print("every amount is 0: nothing to add.")
        return
      end
      ok = pcall(api.CreateShoppingList, CALLER, name, strs) and FindRaw(name) ~= nil
      if ok then SD.SetListPlan(name, plan, SHARE_SOURCE) end
    end
    if not ok then
      Print("couldn't add the list.")
      return
    end
    Store().active = name
    Track(name).forgotten = nil
    Print("added \"" .. name .. "\" to your shopping lists" .. (atAH and "." or "; the dock opens on it at the auction house."))
    if atAH and SD.IsEnabled() then ShowDock() end
    if panel and panel:IsShown() then Refresh() end
    UpdateButton()
    f:Hide()
  end

  local WIN_W, WIN_ROWS, WIN_ROW_H = 400, 14, 20

  local FillRows
  local function NumberBox(parent, w, onChange)
    local b = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    b:SetSize(w, 18)
    b:SetAutoFocus(false)
    b:SetNumeric(true)
    b:SetMaxLetters(5)
    b:SetJustifyH("CENTER")
    -- typed, not set by the window (which only sets a box without focus): the user-input flag
    -- isn't reliable on Forever
    b:SetScript("OnTextChanged", function(self) if self:HasFocus() then onChange(self, tonumber(self:GetText())) end end)
    b:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    b:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    b:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    b:SetScript("OnEditFocusLost", function(self)
      self:HighlightText(0, 0)
      FillRows() -- puts the amount it settled on back in the box
    end)
    return b
  end

  local function BuildShared()
    local f = CreateFrame("Frame", "ShoppingDockSharedList", UIParent, "BackdropTemplate")
    f:SetSize(WIN_W, 200)
    f:SetPoint("CENTER", 0, 80)
    f:SetFrameStrata("DIALOG")
    f:SetClampedToScreen(true)
    f:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
    f:SetBackdropColor(0.06, 0.06, 0.07, 0.97)
    f:SetBackdropBorderColor(0.25, 0.25, 0.28, 1)
    f:EnableMouse(true)
    f:SetMovable(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f.offset = 0
    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    f.title:SetPoint("TOPLEFT", 16, -14)
    f.title:SetPoint("RIGHT", -34, 0)
    f.title:SetJustifyH("LEFT")
    f.title:SetWordWrap(false)
    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -4, -4)
    close:SetScript("OnClick", function() f:Hide() end)
    -- the list's name, to change before adding it
    local nameLabel = f:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    nameLabel:SetPoint("TOPLEFT", 16, -46)
    nameLabel:SetText("Name")
    f.nameBox = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    f.nameBox:SetHeight(20)
    f.nameBox:SetPoint("LEFT", nameLabel, "RIGHT", 12, 0)
    f.nameBox:SetPoint("RIGHT", f, "RIGHT", -16, 0)
    f.nameBox:SetAutoFocus(false)
    f.nameBox:SetMaxLetters(60)
    f.nameBox:SetScript("OnTextChanged", function(self) if self:HasFocus() and f.edits then f.edits.name = self:GetText() end end)
    f.nameBox:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    f.nameBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    -- a craft list: the craft and its crafts count
    f.craft = CreateFrame("Frame", nil, f)
    f.craft:SetHeight(22)
    f.craft:SetPoint("TOPLEFT", 16, -72)
    f.craft:SetPoint("RIGHT", -16, 0)
    f.craft.text = f.craft:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    f.craft.text:SetPoint("LEFT")
    f.craft.text:SetPoint("RIGHT", -110, 0)
    f.craft.text:SetJustifyH("LEFT")
    f.craft.text:SetWordWrap(false)
    f.countBox = NumberBox(f.craft, 40, function(_, n)
      if n and n >= 1 then
        f.edits.count = math.min(999, n)
        FillRows()
      end
    end)
    f.countBox:SetPoint("RIGHT", 0, 0)
    local countLabel = f.craft:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    countLabel:SetPoint("RIGHT", f.countBox, "LEFT", -10, 0)
    countLabel:SetText("Crafts")
    -- column heads, rows, total
    f.heads = CreateFrame("Frame", nil, f)
    f.heads:SetHeight(14)
    f.heads:SetPoint("LEFT", 16, 0)
    f.heads:SetPoint("RIGHT", -16, 0)
    local function Head(text, point, x)
      local h = f.heads:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
      h:SetPoint(point, x, 0)
      h:SetText(text)
    end
    Head("Item", "LEFT", 0)
    Head("Amount", "RIGHT", -100)
    Head("Price", "RIGHT", 0)
    f.rows = {}
    for i = 1, WIN_ROWS do
      local r = CreateFrame("Frame", nil, f)
      r:SetHeight(WIN_ROW_H)
      r:SetPoint("TOPLEFT", f.heads, "BOTTOMLEFT", 0, -4 - (i - 1) * WIN_ROW_H)
      r:SetPoint("RIGHT", f.heads, "RIGHT", 0, 0)
      r.name = r:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
      r.name:SetPoint("LEFT")
      r.name:SetPoint("RIGHT", -160, 0)
      r.name:SetJustifyH("LEFT")
      r.name:SetWordWrap(false)
      r.qty = NumberBox(r, 40, function(self, n)
        f.edits.qty[self.index] = n or 0
        FillRows()
      end)
      r.qty:SetPoint("RIGHT", -104, 0)
      r.qtyText = r:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
      r.qtyText:SetPoint("CENTER", r.qty, "CENTER")
      r.price = r:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
      r.price:SetPoint("RIGHT")
      r.price:SetJustifyH("RIGHT")
      f.rows[i] = r
    end
    f.status = f:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    f.status:SetPoint("TOPLEFT", 16, -76)
    f.status:SetPoint("RIGHT", -16, 0)
    f.status:SetJustifyH("LEFT")
    f.more = f:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    f.total = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    f.totalMoney = f:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    f:EnableMouseWheel(true)
    f:SetScript("OnMouseWheel", function(_, delta)
      local d = f.edits and f.editsFor
      if not d then return end
      f.offset = math.max(0, math.min(#d.items - WIN_ROWS, f.offset - delta * 3))
      FillRows()
    end)
    f.add = Button(f, "Add to my lists", 140, 22, function() AddShared(shared[f.key]) end)
    f.add:SetPoint("BOTTOMRIGHT", -14, 12)
    local cancel = Button(f, CLOSE or "Close", 90, 22, function() f:Hide() end)
    cancel:SetPoint("BOTTOMLEFT", 14, 12)
    tinsert(UISpecialFrames, "ShoppingDockSharedList") -- Esc closes it
    f:Hide()
    sharedWin = f
  end

  -- the rows, amounts and total from the list and what's typed
  FillRows = function()
    local f = sharedWin
    local d = f and f.editsFor
    if not d then return end
    f.offset = math.max(0, math.min(f.offset, #d.items - WIN_ROWS))
    local total = 0
    for i = 1, #d.items do total = total + (d.items[i].each or 0) * RowQty(f, d, i) end
    for j, r in ipairs(f.rows) do
      local i = f.offset + j
      local it = d.items[i]
      if not it then
        r:Hide()
      else
        local q = RowQty(f, d, i)
        r.name:SetText(ItemIcon(it.id) .. (q > 0 and "" or GREY) .. it.name .. (it.vendor and GREY .. " (vendor)" or "")
          .. ((q > 0 and not it.vendor) and "" or "|r"))
        r.price:SetText(it.each and Money(it.each * q) or GREY .. "?|r")
        r.qty.index = i
        if d.craft then
          r.qty:Hide()
          r.qtyText:SetText(q)
        else
          r.qty:Show()
          r.qtyText:SetText("")
          if not r.qty:HasFocus() then r.qty:SetText(tostring(q)) end
        end
        r:Show()
      end
    end
    local shown = math.min(#d.items, WIN_ROWS)
    local last = f.rows[math.max(1, shown)]
    f.more:ClearAllPoints()
    f.more:SetPoint("TOPLEFT", last, "BOTTOMLEFT", 0, -4)
    f.more:SetText(#d.items > WIN_ROWS and ("Rows " .. (f.offset + 1) .. "-" .. (f.offset + shown) .. " of " .. #d.items
      .. ": scroll for the rest") or "")
    f.total:ClearAllPoints()
    f.total:SetPoint("TOPLEFT", last, "BOTTOMLEFT", 0, #d.items > WIN_ROWS and -22 or -6)
    f.total:SetText("Total")
    f.totalMoney:ClearAllPoints()
    f.totalMoney:SetPoint("RIGHT", f.heads, "RIGHT", 0, 0)
    f.totalMoney:SetPoint("TOP", f.total, "TOP", 0, 0)
    f.totalMoney:SetText(Money(total))
  end

  FillShared = function(e)
    local f = sharedWin
    f.key = e.owner .. "\1" .. e.name
    f.title:SetText("Shopping list from " .. Short(e.owner))
    local ready = e.state == "ok" and e.data ~= nil
    local ed = Edits(f, e)
    f.nameBox:SetShown(ready)
    if ready and not f.nameBox:HasFocus() then f.nameBox:SetText(ed.name) end
    f.status:SetShown(not ready)
    f.heads:SetShown(ready)
    f.more:SetShown(ready)
    f.total:SetShown(ready)
    f.totalMoney:SetShown(ready)
    f.add:SetEnabled(ready)
    for _, r in ipairs(f.rows) do r:Hide() end
    if not ready then
      f.craft:Hide()
      f.status:SetText(e.state == "asking" and (GREY .. "Asking " .. Short(e.owner) .. " for \"" .. e.name .. "\"...|r")
        or e.state == "none" and (RED .. Short(e.owner) .. " doesn't have \"" .. e.name .. "\" any more.|r")
        or (RED .. Short(e.owner) .. " didn't answer: offline, or without ShoppingDock.|r"))
      f:SetHeight(140)
      f:Show()
      return
    end
    local d = e.data
    f.craft:SetShown(d.craft ~= nil)
    f.heads:ClearAllPoints()
    f.heads:SetPoint("LEFT", 16, 0)
    f.heads:SetPoint("RIGHT", -16, 0)
    f.heads:SetPoint("TOP", f, "TOP", 0, d.craft and -104 or -78)
    if d.craft then
      f.craft.text:SetText(ItemIcon(d.craft.id) .. GOLD .. (d.craft.name or "Craft") .. "|r")
      if not f.countBox:HasFocus() then f.countBox:SetText(tostring(ed.count)) end
    end
    FillRows()
    local shown = math.min(#d.items, WIN_ROWS)
    f:SetHeight((d.craft and 104 or 78) + 18 + shown * WIN_ROW_H + (#d.items > WIN_ROWS and 22 or 6) + 70)
    f:Show()
  end

  local function OpenShared(owner, name)
    if not sharedWin then BuildShared() end
    local e = Fetch(owner, name)
    e.open = true
    FillShared(e)
  end

  -- Shift-click on a list name: the chat tag goes in the chat box.
  LinkList = function(name)
    if type(name) ~= "string" or name == "" then return end
    if name:find("[%]|]") then
      Print("a list name with ] or | in it can't go in chat.")
      return
    end
    local text = SHARE_TAG .. name .. "]"
    local util = ChatFrameUtil
    if util and util.InsertLink and util.InsertLink(text) then return end
    if ChatEdit_InsertLink and ChatEdit_InsertLink(text) then return end
    if util and util.OpenChat then
      util.OpenChat(text)
    elseif ChatFrame_OpenChat then
      ChatFrame_OpenChat(text)
    end
  end

  local CHAT_EVENTS = { "CHAT_MSG_SAY", "CHAT_MSG_YELL", "CHAT_MSG_EMOTE", "CHAT_MSG_GUILD", "CHAT_MSG_OFFICER",
    "CHAT_MSG_PARTY", "CHAT_MSG_PARTY_LEADER", "CHAT_MSG_RAID", "CHAT_MSG_RAID_LEADER", "CHAT_MSG_RAID_WARNING",
    "CHAT_MSG_INSTANCE_CHAT", "CHAT_MSG_INSTANCE_CHAT_LEADER", "CHAT_MSG_WHISPER", "CHAT_MSG_WHISPER_INFORM",
    "CHAT_MSG_CHANNEL" }

  -- the tag in a chat line -> a link to the list on its owner
  local function ChatFilter(_, event, msg, author, ...)
    if not Active() or Secret(msg) or Secret(author) or type(msg) ~= "string" or not msg:find(SHARE_TAG, 1, true) then
      return false
    end
    local owner = event == "CHAT_MSG_WHISPER_INFORM" and UnitName("player") or author
    if type(owner) ~= "string" or owner == "" then return false end
    local out = msg:gsub("%[ShoppingDock: ([^%]|]+)%]", function(name)
      return "|c" .. LinkHex() .. "|H" .. SHARE_LINK .. owner .. ":" .. Enc(name) .. "|h[Shopping list: " .. name .. "]|h|r"
    end)
    return false, out, author, ...
  end

  -- "No player named X is currently playing." for a list asked for: out of chat, and the owner offline
  local function SystemFilter(_, _, msg, ...)
    if not Active() or Secret(msg) or type(msg) ~= "string" or not ERR_CHAT_PLAYER_NOT_FOUND_S then return false end
    for _, e in pairs(shared) do
      if e.state == "asking" and (msg == ERR_CHAT_PLAYER_NOT_FOUND_S:format(e.owner)
          or msg == ERR_CHAT_PLAYER_NOT_FOUND_S:format(Short(e.owner))) then
        e.state = "offline"
        Updated(e)
        return true
      end
    end
    return false
  end

  local chatHooked = {}
  local function HookChatFrames()
    local names = CHAT_FRAMES or {}
    if #names == 0 then
      for i = 1, NUM_CHAT_WINDOWS or 10 do names[#names + 1] = "ChatFrame" .. i end
    end
    for _, n in ipairs(names) do
      local cf = _G[n]
      if cf and cf.HookScript and not chatHooked[cf] then
        chatHooked[cf] = true
        cf:HookScript("OnHyperlinkEnter", function(self, link)
          if not Active() then return end
          local owner, name = ParseLink(link)
          if not owner then return end
          local e, key = Fetch(owner, name)
          hover = { frame = self, key = key }
          local ok, err = pcall(ShowTip, e, self)
          if not ok then Log("list link", err) end
        end)
        cf:HookScript("OnHyperlinkLeave", function()
          if hover then
            hover = nil
            GameTooltip:Hide()
          end
        end)
      end
    end
  end

  local shareReady = false
  SetupShare = function()
    if shareReady then return end
    shareReady = true
    if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then pcall(C_ChatInfo.RegisterAddonMessagePrefix, SHARE_PREFIX) end
    local addFilter = (ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter) or ChatFrame_AddMessageEventFilter
    if addFilter then
      for _, e in ipairs(CHAT_EVENTS) do pcall(addFilter, e, ChatFilter) end
      pcall(addFilter, "CHAT_MSG_SYSTEM", SystemFilter)
    end
    HookChatFrames()
    if hooksecurefunc and FCF_OpenTemporaryWindow then hooksecurefunc("FCF_OpenTemporaryWindow", HookChatFrames) end
    local function OnLink(link)
      if not Active() then return end
      local owner, name = ParseLink(link)
      if not owner then return end
      local ok, err = pcall(OpenShared, owner, name)
      if not ok then Log("list link", err) end
    end
    if EventRegistry and EventRegistry.RegisterCallback then
      EventRegistry:RegisterCallback("SetItemRef", function(_, link) OnLink(link) end)
    elseif hooksecurefunc and SetItemRef then
      hooksecurefunc("SetItemRef", OnLink)
    end
  end
end
ShareSection()


------------------------------------------------------------------------------------------------
-- Right-click on an auction house result row: the game's own menu (Favorite) gets "Add to
-- shopping list", with a flyout of the dock's lists; clicking one adds the item to it. Craft lists
-- aren't offered: their items come from the recipe.

local menuHooked = false
local function HookAHMenu()
  if menuHooked or not (Menu and Menu.ModifyMenu) then return end
  menuHooked = true
  Menu.ModifyMenu("MENU_AUCTION_HOUSE_FAVORITE", function(owner, root)
    if not (Active() and SD.IsEnabled()) then return end
    local ok, err = pcall(function()
      local row = owner and owner.GetRowData and owner:GetRowData()
      local itemKey = row and row.itemKey
      local id = itemKey and itemKey.itemID
      if not id or (itemKey.battlePetSpeciesID or 0) ~= 0 then return end
      local info = AH.GetItemKeyInfo and AH.GetItemKeyInfo(itemKey)
      local name = info and info.itemName or ItemName(id)
      if not name then return end
      root:CreateDivider()
      local sub = root:CreateButton("Add to shopping list")
      local any, header = false, nil
      for _, e in ipairs(MenuEntries()) do
        if e.header then
          header = e.header -- shown once a list under it is
        elseif not Track(e.name).craft then
          if header then
            sub:CreateTitle(header)
            header = nil
          end
          any = true
          local list = e.name
          sub:CreateButton(list, function()
            local okA, errA = pcall(AddItem, name, { id = id, name = name }, list)
            if not okA then Log("add to list", errA) end
          end)
        end
      end
      if not any then
        local none = sub:CreateButton("No shopping lists yet: press New in the dock")
        none:SetEnabled(false)
      end
    end)
    if not ok then Log("AH menu", err) end
  end)
end

local HookAH -- below, with the AH events

local function Init()
  if not Active() then return end
  WatchLists()
  HookAH()
  HookAHMenu()
  SetupShare()
  -- progress for lists Auctionator no longer has goes
  local s = Store()
  for name in pairs(s.lists) do
    if not FindRaw(name) then s.lists[name] = nil end
  end
  DeleteForgotten()
  ActiveName()
end

------------------------------------------------------------------------------------------------
-- Events

local ev = CreateFrame("Frame")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("ADDON_LOADED")
for _, e in ipairs({ "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED", "AUCTION_HOUSE_THROTTLED_SYSTEM_READY",
  "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", "COMMODITY_SEARCH_RESULTS_UPDATED", "COMMODITY_SEARCH_RESULTS_ADDED",
  "ITEM_SEARCH_RESULTS_UPDATED", "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE",
  "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED", "AUCTION_HOUSE_PURCHASE_COMPLETED",
  "AUCTION_HOUSE_SHOW_ERROR", "CHAT_MSG_SYSTEM", "CHAT_MSG_ADDON" }) do
  if not (C_EventUtils and C_EventUtils.IsEventValid) or C_EventUtils.IsEventValid(e) then
    pcall(ev.RegisterEvent, ev, e)
  end
end

-- The AH window opened: the dock (when the list you're on has things left) or the button,
-- in the same frame as the window, so nothing pops in afterwards. Once per visit.
local ahOpened = false
local function OnAHShown()
  if ahOpened then return end
  ahOpened, atAH = true, true
  DeleteForgotten()
  if SD.IsEnabled() then
    local name = ActiveName()
    if name and not Track(name).forgotten and Current() then ShowDock() end
  end
  UpdateButton()
end

local ahHooked = false
HookAH = function()
  local ahf = _G.AuctionHouseFrame
  if ahHooked or not ahf then return end
  ahHooked = true
  ahf:HookScript("OnShow", function()
    if not Active() then return end
    local ok, err = pcall(OnAHShown)
    if not ok then Log("AH show", err) end
  end)
  ahf:HookScript("OnHide", function() ahOpened = false end)
end

local function OnEvent(e, a, b, c, d)
  if e == "CHAT_MSG_ADDON" then
    OnShareMessage(a, b, d)
    return
  elseif e == "PLAYER_LOGIN" then
    Init()
    return
  elseif e == "ADDON_LOADED" then
    if a == "Blizzard_AuctionHouseUI" then HookAH() end
    return
  elseif e == "AUCTION_HOUSE_SHOW" then
    -- usually the AH window's OnShow got here first; this covers it not having been hooked yet
    atAH = true
    HookAH()
    if _G.AuctionHouseFrame and _G.AuctionHouseFrame:IsShown() then OnAHShown() end
    return
  elseif e == "AUCTION_HOUSE_CLOSED" then
    atAH, ahOpened = false, false
    if panel then panel:Hide() end
    state = { phase = "idle" }
    return
  end
  -- purchase answers count even with the dock closed
  if e == "COMMODITY_PURCHASE_SUCCEEDED" or e == "AUCTION_HOUSE_PURCHASE_COMPLETED" or e == "CHAT_MSG_SYSTEM" then
    if pending and PurchaseSignal(e, a) then Settle() end
    return
  elseif e == "COMMODITY_PURCHASE_FAILED" or e == "AUCTION_HOUSE_SHOW_ERROR" then
    if state.phase == "buying" then
      Unsure("couldn't confirm the purchase" .. (a ~= nil and (" (AH error " .. tostring(a) .. ")") or ""))
    elseif state.phase == "price" then
      -- the quote was refused: nothing was bought
      Print("the auction house wouldn't price that; searching again.")
      Search()
    end
    return
  end
  if not (panel and panel:IsShown()) then return end
  if e == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" then
    if state.waiting then
      state.waiting = nil
      SendQuery()
    elseif state.scan and state.scan.waiting then
      state.scan.waiting = nil
      ScanSend()
    end
  elseif e == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" then
    if state.phase == "scan" then ScanBrowse() else OnBrowse() end
  elseif e == "COMMODITY_SEARCH_RESULTS_UPDATED" or e == "COMMODITY_SEARCH_RESULTS_ADDED" then
    if state.phase == "scan" then
      if e == "COMMODITY_SEARCH_RESULTS_UPDATED" then ScanCommodity(a) end
    else
      OnCommodity(a)
    end
  elseif e == "ITEM_SEARCH_RESULTS_UPDATED" then
    if state.phase == "scan" then ScanItem(a) else OnItem(a) end
  elseif e == "COMMODITY_PRICE_UPDATED" then
    -- the AH's quote: a, b = unit price, total
    if state.phase == "price" then
      state.quote, state.unit = b, a
      -- Bought by price: a quote over what the search counted under the limit means listings sold
      -- in between and some of these now cost more. Count again, once; if it happens again the
      -- dock says so on the item and leaves the choice to the player.
      local over = state.limit and b and state.estimate and b > state.estimate + 0.5
      if over and moved ~= state.key then
        moved = state.key
        Print("the listings changed since the search; counting again.")
        Search()
        return
      end
      state.over = over and (b - state.estimate) or nil
      state.phase = "ready"
      Refresh()
    end
  elseif e == "COMMODITY_PRICE_UNAVAILABLE" then
    if state.phase == "price" then
      state = { phase = "none", id = state.id, key = state.key, kind = "commodity" }
      Refresh()
    end
  end
end

ev:SetScript("OnEvent", function(_, e, a, b, c, d)
  if not Active() then return end
  local ok, err = pcall(OnEvent, e, a, b, c, d)
  if not ok then Log(e, err) end
end)

-- a copy loaded after login (load on demand) starts at once
if IsLoggedIn and IsLoggedIn() then
  local ok, err = pcall(Init)
  if not ok then Log("init", err) end
  if _G.AuctionHouseFrame and _G.AuctionHouseFrame:IsShown() then pcall(OnEvent, "AUCTION_HOUSE_SHOW") end
end

------------------------------------------------------------------------------------------------
-- Slash command. Every copy sets the same one; it always goes to the active copy.

SLASH_SHOPPINGDOCK1 = "/shoppingdock"
SLASH_SHOPPINGDOCK2 = "/sdock"
SlashCmdList.SHOPPINGDOCK = function(msg)
  local sd = _G.ShoppingDock
  if type(sd) ~= "table" then return end
  msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  local warn = msg:match("^warn%s*(.*)$")
  if warn and sd.SetWarnAt then
    sd.SetWarnAt(warn)
  elseif (msg == "config" or msg == "settings" or msg == "options") and sd.OpenSettings then
    sd.OpenSettings()
  else
    sd.Toggle()
  end
end
