# ReadyCheck Loadouts

A World of Warcraft retail addon that automatically displays your current spec, gear loadout, and talent loadout whenever a ready check fires — so your raid or group always knows what you're playing.

## Features

- Shows a draggable window on ready check with:
  - Your current spec icon and name
  - Active gear loadout (equipment set)
  - Active talent loadout
  - Loot spec, gear durability, Death Knight runes, Rogue poisons and the consumables you track
- Can switch to the talent loadout you picked for a Mythic or Mythic+ dungeon
- Four themes (Ice, Frost, High contrast, Clear Sight), or Auto to follow the game's Colorblind Mode
- Optionally announces your talent loadout in `/say` when a ready check fires
- Configurable per-content-type: toggle the window independently for raids and dungeons
- Closes automatically when you enter combat

## Usage

Type `/rcl` to open or close the options menu.

### Options

| Page | What it holds |
|------|---------------|
| Ready check | Where the window shows (raids, dungeons) and what is on it |
| Announcements | What is posted to chat on a ready check, and to which channel |
| Auto-switch | A talent loadout for each dungeon in the current Mythic+ pool |
| Appearance | Theme, and the ready check window's scale, opacity, lock and position |

`/rcl consumables` opens the list of tracked consumables.

## Installation

### Manual
1. Download the latest release
2. Extract the `ReadyCheckLoadouts` folder into your addons directory:  
   `World of Warcraft\_retail_\Interface\AddOns\`
3. Reload your UI or log in

### CurseForge / Wago
Install via the [CurseForge](https://www.curseforge.com) or [Wago](https://addons.wago.io) app and it will be kept up to date automatically.

## Compatibility

- Retail (The War Within)

## License

MIT. The fonts in `Libs/IcehunterTheme-1.0/Fonts` (Geist, Geist Mono and Fraunces) are under the SIL Open Font License; the license texts are next to them.
