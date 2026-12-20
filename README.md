# ShoppingDock

A WoW Forever addon (interface 16001) that docks a panel to the auction house's right edge and works through any [Auctionator](https://www.curseforge.com/wow/addons/auctionator) shopping list one item at a time:

- opens with the auction house window when the list you're on has things left to buy; closed, it folds into a **Shopping List ▸** button in the AH window's title bar, left of the close button, always there and pressed in while the dock is open (click it again to close the dock). The number on it is how many items are left.
- searches the AH for the current item and shows what buying the rest costs now, against what the list expected
- **Buy**: a commodity is bought in one purchase for the whole amount (two clicks, Buy now then Confirm at the AH's exact price); items that don't stack are bought one auction a click, cheapest first
- **The plan**: every item on the list with what it's expected to cost (or costs now, after a rescan). Click a row to buy that item next.
- **Buy all at or under a price**: tick it and put the most you'll pay for one in the gold, silver and copper boxes. The dock then buys every one listed at or under that price, whatever amount the list had: a commodity in one Buy now and Confirm, separate auctions one click each. **Spend up to** under it caps what goes on that item: the cheapest first, until that much is spent
- **New** makes a shopping list right in the dock, and **Add item** puts an item on the list you're on. It searches as you type: the items Auctionator has prices for show under the box, and Enter or a click adds one. An item ID or a shift-click works too, with an amount on the end if you want one (`Wizard Oil x20`). Right-click a row of the plan to take an item off
- **Right-click an item in the AH results** for **Add to shopping list** and pick any of your lists from the menu that flies out
- an amount box to buy more or fewer than the list says, **Skip**, **Reset list** (bottom right: start the list over to buy it again and clear the rescan prices; the list and its expected prices stay) and **Delete list** (bottom left, with a trash icon: after asking, deletes the list from the dock and from Auctionator's shopping lists)
- **Share a list** (links show in amber; the colour is in the settings): shift-click the list name, or a list in the dropdown, to put it in chat. Other players with the dock see a link: hover it for the list and its prices, click it to rename the list, change amounts, and add it to their own shopping lists
- click the list name to pick any shopping list from a dropdown, grouped by the addon that made it; the dock opens on its own at the AH when the current list has things left to buy
- **Over-price warning**: a buy that costs 1.5 times the planned price or more asks first, and the Buy button shows how far over in red. Set the multiplier in **Warn at** at the bottom of the dock (empty turns it off) or with `/sdock warn 2`
- **Rescan item** searches the current item again; **Rescan list** searches every item still to buy, shows what each costs now on its row with a "Now" total in the summary, and makes those prices what the list expects from then on

The lists are Auctionator's own saved shopping lists, so they show in its Shopping tab too. The dock changes one only when you ask it to: **New**, **Add item**, the right-click that takes an item off, and **Delete list**. It needs Auctionator.

## Two ways to ship it

**Standalone**: install this folder like any addon. You get the dock plus a settings window (`/sdock config`, the minimap button's right-click, Options > AddOns, the Addon Compartment): *Show shopping list dock*, *Show minimap button*, and the window look.

**Embedded**: an addon that makes shopping lists copies `ShoppingDock.lua` into itself, so its players don't need a second download. See [Embedding](#embedding).

Either way, only one dock ever runs. Every copy of `ShoppingDock.lua` carries a version (`MINOR`). At load the newest copy takes the global `ShoppingDock` table, and the others don't do anything: no frames, no AH searches, no event handling. With the same `MINOR` in two places, the first one loaded wins. If CraftRoute and CrateCost both embed it and the player also has the standalone addon, there's still one dock and one *Shopping list* button. It shows both addons' lists, opens on whichever list was made most recently, and the list menu switches between them.

## Slash commands

- `/sdock` (or `/shoppingdock`): open or close the dock
- `/sdock config`: settings (standalone only)
- `/sdock warn 2`: the over-price warning's multiplier (`off` turns it off)

## API for addons that make shopping lists

Always go through the global, and check that it's there:

```lua
local listName = "CrateCost: crates"   -- prefix with your addon's name
Auctionator.API.v1.CreateShoppingList("CrateCost", listName, searchStrings)
if ShoppingDock then
  ShoppingDock.SetListPlan(listName, {
    { id = 2589, name = "Linen Cloth", qty = 20, planned = 12345 },
    { id = 2592, name = "Wool Cloth",  qty = 10, planned = 40000 },
  })
  ShoppingDock.ShowShoppingList(listName) -- optional: open the dock on it now
end
```

### `ShoppingDock.SetListPlan(listName, plan [, source])` → `true` / `false`

Tells the dock what you expect each item to cost. Call it **right after** `CreateShoppingList`: creating a list resets the dock's progress for that name, and a plan set before that would be wiped.

`plan` is either a list or a map:

```lua
{ { id = itemID, name = "Linen Cloth", qty = 20, planned = 12345 }, ... }   -- itemID also accepted as `itemID`
{ [itemID] = { qty = 20, planned = 12345, name = "Linen Cloth" }, ... }
```

- `qty`: how many the plan covers
- `planned`: total copper you expect those `qty` to cost (the dock uses `planned / qty` each)
- `limit`: optional, copper each. The most the player should pay for one. It shows in the dock's "Buy all at or under" box, unticked; the player turns it on.
- `budget`: optional, copper in all. The most to spend on the item while buying by price. It shows in the "Spend up to" box.
- `name`: optional, but pass it. It matches the plan to the list's search term and saves an AH lookup for items the client hasn't cached.

`source` is optional: the group the list goes under in the dock's list picker. Without it the dock uses the calling addon's folder name (read from the call stack), so `"CrateCost"` or `"CraftRoute"` comes out right by itself. Lists nobody registered go under their name's first word when that's a loaded addon, else "Other lists".

Calling it again replaces the list's plan. Without a plan the dock uses Auctionator's price at the moment it first saw the list ("Listed at"). Returns `false` if the arguments are wrong or the copy you reached isn't the running one (only possible if you kept an old reference instead of reading the global).

### `ShoppingDock.SetCraftList(listName, craft [, source])` → `true` / `false`

A craft list: one craft's reagents, and a crafts count the player changes in the dock. Use it in place of `CreateShoppingList` + `SetListPlan`: the dock makes (or replaces) the Auctionator list under `listName` itself, and rewrites it when the count changes.

```lua
ShoppingDock.SetCraftList("CraftRoute: Hide of the Wild", {
  id = 18510, name = "Hide of the Wild", icon = icon, -- id: the item made (nil for an enchant)
  makes = 1,          -- items one craft makes
  count = 3,          -- crafts to start on
  sell = 2100000,     -- optional: copper one craft's items sell for (for the profit line)
  reagents = {
    { id = 8171, name = "Rugged Leather", per = 30, have = 10, price = 12000 },
    { id = 14341, name = "Rune Thread", per = 8, have = 14, price = 50, vendor = true },
  },
})
```

- `per`: needed for one craft. `have`: how many the player has (default: bags + bank). `price`: copper each, for the expected cost. `vendor = true`: a vendor sells it, so it isn't bought at the AH (the header lists it).
- What to buy of each is `per × count − have`, less what's been bought. The count is saved with the list. Calling it again for the same name starts the list over at the new count.

### `ShoppingDock.ShareList(name, items)`

Puts `[ShoppingDock: name]` in the chat box for a list that isn't yours: what someone else needs. `items` = `{ { id, name, qty, each } }` (`each`: copper each, optional). It doesn't go into your Auctionator lists or the dock; the dock answers the link from its own copy (the last 30, for 7 days). Returns true when the link went in.

### `ShoppingDock.ShowShoppingList(listName)`

Makes `listName` the dock's list and opens the dock. Does nothing while the player has *Show shopping list dock* turned off.

### Other calls

| Call | Does |
|---|---|
| `ShoppingDock.Show()` / `Hide()` / `Toggle()` | open or close the dock |
| `ShoppingDock.IsEnabled()` | the *Show shopping list dock* setting (default on) |
| `ShoppingDock.SetEnabled(on)` | change it. Hosts that embed the dock can put a check for it in their own settings. |
| `ShoppingDock.LinkColor()` / `SetLinkColor(r, g, b)` | the shared list link colour in chat (0-1 each; `nil` puts the default back). Hosts can put a colour swatch for it in their own settings. |
| `ShoppingDock.MINOR` | version of the running copy |

### List names

Lists, plans and progress are keyed by list name. Two addons only step on each other if they use the same name, so prefix yours (`"CraftRoute: Tailoring 1-300"`, `"CrateCost: crates"`).

## Embedding

1. Copy `ShoppingDock.lua` into your addon and list it in your `.toc` after your house kit files (Theme.lua, Widgets.lua), if you have them. When your addon namespace has the kit, the dock takes your window look and button skin. Without the kit it draws its own flat panel.
2. Add `ShoppingDockDB` to your `.toc`'s `## SavedVariables:` line. Every host declares the same name, so the player's progress and plans follow them whichever addons they have installed. Without it the dock still works, but forgets progress at logout.
3. Your `.toc` needs Auctionator as a dependency or optional dependency so Auctionator loads first.
4. Don't edit the copied file. Pull new versions from this repo. Bump `MINOR` in the core when it changes, so the newest copy wins in the field.

## Saved data

`ShoppingDockDB` (account-wide, since Auctionator's lists are too):

- `lists[listName]`: `items` (bought, spent, skipped, amount per item) and `plan`
- `active`: the list the dock is on
- `enabled`, `theme`, `minimap`: settings

Progress for a list goes when Auctionator no longer has that list.
