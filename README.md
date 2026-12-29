# Bank Restock

**Tops up your consumables from the bank when you open it.**

List the potions, food, bandages or anything else you like to carry, and set the least you want of each. Every time you open your bank, Bank Restock takes out what you're short on and stops at that number, splitting stacks when it needs to. It can also alert you when the bank itself is running low, so you know what to buy. Each character has its own list.

Version 0.2.0 · By **TheRhadamanthos** · Made for WoW Forever (interface 16001)

## Installing

1. Download the zip from the **Releases** page and unzip it.
2. Copy the **`BankRestock`** folder into:
   ```
   World of Warcraft\_forever_\Interface\AddOns\
   ```
   It should end up as `...\Interface\AddOns\BankRestock\BankRestock.toc`.
3. Start the game (or type `/reload`), and check that **Bank Restock** is ticked in the AddOns list.

## Using it

Open the list with the minimap button (a potion icon) or `/restock`.

- **Add an item:** drag it from your bags onto the window, or type its name, item ID or link and press **Add**. A name works for items you're carrying or the game has already seen.
- **Set the minimum:** type the number in the item's row. New items start at one full stack.
- **Get told when to buy more:** put a number under **Alert below**. When the bank has fewer than that left after restocking, a popup lists what to buy. Leave it empty for no alert. Set an item's minimum to 0 if you only want to watch its bank stock.
- **Remove an item:** press the **x** on its row.

Hold **Shift** while opening the bank to skip restocking once. It never puts items back in the bank, and it can't move items in combat.

## Commands

| Command | What it does |
|---|---|
| `/restock` (or `/bankrestock`) | Open the list |
| `/restock now` | Restock now (with the bank open) |
| `/restock on` · `/restock off` | Turn restocking on or off when the bank opens |
