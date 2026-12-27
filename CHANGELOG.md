# Changelog

## 0.17.1

- Hovering the current item (its icon, name and price lines) shows the item's tooltip.
- Hovering a row of the plan shows the item's tooltip too, with the click hints under it. It used to show only the name.
- An item the dock hasn't looked up on the auction house yet shows just its name.
- Core `MINOR` 31.

## 0.17.0

- **Right-click an item in the auction house's results** for **Add to shopping list**. It flies out a menu of your shopping lists, grouped like the dock's list picker; click one and the item goes on it. The dock moves to that list with the new item picked.
- It's added to the game's own right-click menu (the one with Favorite), so it works in the AH's Browse results. Craft lists aren't offered: their items come from the recipe.
- An item already on the list you pick isn't added twice; chat says so.
- Core `MINOR` 30.

## 0.16.2

- **Rescan list** now makes the scanned prices the list's expected prices, so they don't go days or weeks stale. Reset list kept the price from when the dock first saw the list, and rescans only showed today's price beside it.
- The summary's first line reads "Expected" once a list has been rescanned. Items the AH has none of keep their old price.
- A list's maker sending a new plan (CraftRoute, CrateCost) still sets the prices for the items in it.
- Core `MINOR` 29.

## 0.16.1

- A shared list link's tooltip has thin rules between the heading, the items and the total, and a gap before the click hint.

## 0.16.0

- `ShoppingDock.ShareList(name, items)`: an addon can put a list in chat for someone else without it going into your own lists or the dock. The link works like any shared list (hover for the list, click to add it). The dock remembers the last 30 such lists for 7 days, so the link keeps working after a reload.

## 0.15.0

- Shared list links in chat are amber now (`ffcc00`): the system message yellow, a little toward orange. They were light blue.
- **Shared list link colour** in the settings window (`/sdock config`): a swatch that opens the game's colour picker, a **Default** button, and a preview of the link. Chat lines that come in after the change use it.
- Addons that embed the dock can offer the same with `ShoppingDock.LinkColor()` and `ShoppingDock.SetLinkColor(r, g, b)` (`nil` for the default).
- The shared-list window's name and amount boxes take what you type whether or not the game flags it as typed (that flag isn't reliable on Forever).
- Core `MINOR` 26.

## 0.14.0

- The window a shared list opens in can be changed before you add it:
  - **Name**: starts as the list's own name, with the sender's name on when you already have one called that. Adding under a name you already have is refused.
  - **Amount** box on every item. 0 leaves the item out. The prices and the total follow as you type.
  - A craft list has a **Crafts** count instead; the reagent amounts follow it.
- The window shows 14 items at a time; scroll for the rest.
- Core `MINOR` 25.

## 0.13.1

- Opened away from the auction house (`/sdock`, the minimap button), the dock can be dragged anywhere and opens in that spot next time. At the AH it stays docked to the window's right edge.
- Core `MINOR` 24.

## 0.13.0

- **Share a list in chat.** Shift-click the list name at the top of the dock, or a list in its dropdown, and `[ShoppingDock: Raid Consumables]` goes into your chat box.
- Anyone with ShoppingDock (standalone, or inside CrateCost or CraftRoute) sees it as a blue **[Shopping list: Raid Consumables]** link.
- **Hover** the link: a tooltip with the list, each item's amount and expected price, and the total. The dock asks you for the list by a hidden addon whisper, so you need to be online.
- **Click** the link: a window with the same list and **Add to my lists**. It goes into Auctionator's shopping lists with your expected prices, under "Shared lists" in the dock's picker. A name they already have gets yours added: `Raid Consumables (Alice)`.
- A craft list comes over as a craft list, with the crafts count. What they have is counted from their own bags and bank.
- Players without the dock see the plain text.
- Core `MINOR` 23.

## 0.12.0

- **Over-price warning.** Before a buy that costs 1.5 times what the list planned for one, or more, the dock asks first: "Silver Rod costs 4g each: 2.3 times the 1g 75s the list planned. Buy it anyway?" Buy anyway goes ahead, Cancel buys nothing.
- The Buy button shows it before you click: `Buy 1 (2.3x)` in red.
- Saying yes covers that item at that price or less for the session, so a run of separate auctions asks once. A dearer one asks again.
- **Warn at** (bottom of the dock, between Delete list and Reset list) sets the multiplier. Empty or 0 turns it off. `/sdock warn 2` and `/sdock warn off` do the same.
- Items bought by price (Buy all at or under) don't warn at or under the price you set.
- The planned price is the list maker's plan, else the price when the dock first saw the list (Listed at).
- Core `MINOR` 22.

## 0.11.2

- The Buy button's price sits at its right edge, apart from the label: "Buy now" on the left, "~1g 79s 1c" on the right. Same for Buy 1 and Confirm.
- Core `MINOR` 21.

## 0.11.1

- **Items that don't stack were read wrong.** The auction house groups identical auctions into one row: 83 Wizard Oil at 77s 48c each. The dock read that row as one stack of 83 for 77s 48c in total. It now reads it as the game means it: a price each, and one purchase buys one.
- What that fixes: the dock offered a dearer single auction over a cheaper group; one purchase from a group was counted as the whole group bought; and "Buy all at or under" could buy from a group priced over your limit, because it divided the price by the group's size.
- The "bigger stack" rule from 0.11.0 is gone. It came from the same misreading.
- The item panel now says "Cheapest: X each" and how many are up at that price.
- The Add item list takes clicks. The game takes the cursor out of the box as the mouse goes down, which closed the list before the click landed.
- Core `MINOR` 20.

## 0.11.0

- **Add item searches as you type.** From the second letter, the items Auctionator has prices for show under the box, with icon and price. Up and Down pick one, Enter or a click adds it. Names come from AuctionatorSync's name book when it's installed, else from the items your game has already loaded.
- A whole item name typed out is still added as typed, so an item Auctionator has no price for can go on a list.
- The price each and the spend target are now three boxes: gold, silver, copper. Tab moves between them, Enter saves. The typed `1g 17s 50c` text is gone.
- A stack bigger than the amount you want is now bought when the whole stack costs no more than the amount would. The dock used to offer 1 for 1g 22s while 3 for 78s was up.
- Core `MINOR` 19.

## 0.10.0

- The **Shopping List** button in the auction house title bar is always there now, with or without a shopping list. It used to appear only once a list existed.
- **New** (beside the list picker) makes a shopping list in the dock: type a name and press Enter. The list is kept with Auctionator's shopping lists.
- **Add item** (on the plan's heading line) puts an item on the list you're on: type its name or item ID and press Enter, or click in the box and shift-click the item. An amount goes on the end, like `Wizard Oil x20`. Not on craft lists.
- Right-click a plan row to take that item off the list.
- **Spend up to**, under the "Buy all at or under" price: the most to spend on that item, like `60g`. The dock buys the cheapest at or under your price until that much is spent, then the item is finished. Empty the box for no target.
- A finished item bought by price, clicked again, now stays open when there is nothing more to buy, so you can raise its price or its spend target. Skip, or picking another item, closes it again.
- A list's maker can suggest the target: `budget` (copper in all) on a `SetListPlan` entry.
- Core `MINOR` 18.

## 0.9.0

- **Buy all at or under a price.** Under the Buy button there is a tick and a price box. Type the most you'll pay for one, like `1g 17s 50c`, and press Enter: the dock counts every one listed at or under that price and buys them, whatever amount the list had.
- The clicks are the same as before. A commodity is one Buy now and one Confirm for the lot. Separate auctions are one click each, cheapest each first, until none is left under the price.
- If listings sell between the search and the AH's quote, the quote would include dearer ones. The dock counts again by itself once; if it happens a second time it says how much over the quote is and leaves the choice to you.
- A bought row of an item bought by price can be clicked to look for more under the price later.
- Typing an amount, unticking, or emptying the price box goes back to a fixed amount. Not on craft lists: their amounts come from the crafts count.
- A list's maker can suggest the price: `limit` (copper each) on a `SetListPlan` entry shows in the box, unticked.
- The price needs its letters. A bare `50` is refused, since it could mean gold or silver.
- Core `MINOR` 17.

## 0.8.0

- **Craft lists.** An addon can send one craft to the dock instead of a fixed list: `ShoppingDock.SetCraftList(listName, craft)` with one craft's reagents. The dock shows a header for it: the item's icon and name, a **Crafts** count with - and + (Shift for 10), the cost of 1 and of the count, the profit when the addon sends a sale price, and the vendor reagents to pick up.
- Change the crafts count and what to buy follows: per craft x count, less what you had when the list was made, less what's been bought. The Auctionator list is rewritten to the new amounts a moment later. The count is saved with the list, so the dock opens on the last one you set.
- A craft list's plan rows have columns: have/need for the count, price each, total.
- Reset list on a craft list counts your bags and bank again.
- Everything below the list picker moves down under the craft header; other lists look the same as before.
- Core `MINOR` 16.

## 0.7.2

- A purchase is only marked failed when nothing says it went through. The AH can send an error and still sell you the item (you get "You won an auction for ..." in chat). The dock used to take that error as a failure, leave the item unbought and search again, so pressing Buy again bought it twice.
- Now an error or no answer puts the dock on "Checking the purchase went through..." for 5 more seconds, with Buy off. It counts the purchase on the AH's purchase event or on the "You won an auction for ..." chat line, whichever comes first, and only once.
- If neither comes, the dock searches again and keeps watching: a "You won" line up to 2 minutes later still counts it. Until then the item shows a red line telling you to check chat before buying it again.
- Purchase answers count with the dock closed too. The chat message names the AH error code when there is one.
- Core `MINOR` 15.

## 0.7.1

- **Reset list** clears the rescan results too: no prices on The plan's rows, no "Now" line in the summary, and no more/less-than-expected marks on the item. A rescan still running stops. The dock no longer searches the current item straight after a reset; Rescan item, Rescan list or Search again does.
- Core `MINOR` 14.

## 0.7.0

- **Reset list** (bottom right) starts the list over so it can be bought again: what's been bought, spent and skipped goes back to zero. The list, its expected prices and Auctionator's list stay.
- **Forget list** is now **Delete list**, at the bottom left with Auctionator's trash icon. It still asks first, then deletes the list from the dock and from Auctionator.
- Core `MINOR` 13.

## 0.6.0

- **Forget list** deletes the list, from the dock and from Auctionator's shopping lists, after a Yes/Cancel check. It used to leave the list in both, marked "forgotten".
- Lists forgotten with an earlier version are deleted from Auctionator the next time you log in or open the auction house.
- Forgotten lists no longer appear in the list menu or count toward showing the Shopping List button.
- Core `MINOR` 12.

## 0.5.5

- The Shopping List button stays in the AH title bar while the dock is open, pressed in: gold-lit with its arrow turned back to point left. Clicking it then closes the dock.
- Core `MINOR` 10.

## 0.5.4

- An addon icon (icon.tga for the AddOns list, minimap button and Options page; icon.ico for the DrangedAddons manager), built from the game's bag icon by `tools/make_icon.py`.

## 0.5.3

- The plan has a scrollbar when it has more items than fit: a thin track on the right with a thumb you can drag (the mouse wheel still works).
- Core `MINOR` 9.

## 0.5.2

- The Shopping List button moves up to the AH window's title bar, left of the close button, the same spot on every tab. It reads **Shopping List**, with the bag icon, the number of items left, and an arrow pointing right to where the dock opens. The tab-row button from 0.5.1 is gone.
- Core `MINOR` 8.

## 0.5.1

- The Shopping list button moves to the AH's bottom tab row, right of Auctionator's tabs, drawn like those tabs. It stays in that spot on every tab, where the search row and title bar spots it had in 0.5.0 clashed with buttons on some of Auctionator's tabs. It shows the number of items left and opens the dock. It doesn't change the AH's view.
- Core `MINOR` 7.

## 0.5.0

- The **Shopping list** tab sticking out of the AH window is gone. When the dock is closed it folds into a bag button inside the AH window: at the top right of Auctionator's Shopping tab search row, or in the title bar beside the close button on other tabs, where the AH's own search bar runs to the edge. The number on it is how many items are left on your list. It doesn't show at all when there are no shopping lists.
- The dock opens in the same frame as the auction house window (it used to wait half a second), and lines up with the window's top.
- Core `MINOR` 6.

## 0.4.1

- The `<` `>` arrows beside the list are gone. The list dropdown spans the dock's width.
- Core `MINOR` 5.

## 0.4.0

- "The list" is now **The plan**. Click any row to buy that item next. A skipped item comes back when you click it. After it's bought, the dock carries on with the next item after it.
- **Forget list** is back in place of Start over and Done with list. It drops what's been bought and skipped on the list and stops the dock opening for it at the AH. Auctionator's list isn't touched, and it stays in the list menu, marked "forgotten", to start again.
- Core `MINOR` 4.

## 0.3.0

- The list picker is a proper dropdown: solid background (the AH no longer shows through), lists grouped under the addon that made them (CraftRoute, CrateCost...; hand-made lists under "Other lists"), sorted A-Z, with a scrollbar when they don't fit.
- **Rescan list** sits at the top right of the summary, **Rescan item** at the top right of the current item. The row of rescan buttons under Buy is gone, so the list gets that space back.
- The dock has a solid fill under its border, so nothing behind it shows through under any window look.
- `SetListPlan` takes an optional third argument, `source`, for the picker's group. Without it the dock reads the calling addon's folder from the call stack.
- Core `MINOR` 3.

## 0.2.0

- Pick the list from the dock: click the list name for a menu of every Auctionator shopping list, with how far along each one is. The arrows still step through them.
- **Rescan item** searches the AH again for the item you're on.
- **Rescan list** searches every item still to buy, one after another, and shows on each row what the rest of it costs now: red over what the list expected, green under, the amount in brackets when the AH doesn't have enough. The summary gets a "Now" line with the total. Click again to stop.
- Core `MINOR` 2, so this copy wins over 0.1.0 copies embedded elsewhere.

## 0.1.0

- First version. A dock on the auction house's right edge that works through any Auctionator shopping list one item at a time: live price against what the list expected, Buy now / Confirm for commodities, one stack at a time for auctions, Skip, an amount box, Start over and Done with list.
- `ShoppingDock.SetListPlan` and `ShoppingDock.ShowShoppingList` for addons that make lists.
- `ShoppingDock.lua` can be embedded in other addons. Only the newest copy runs, so there's always one dock.
- Settings: Show shopping list dock, Show minimap button, window look. `/sdock`, `/sdock config`.
