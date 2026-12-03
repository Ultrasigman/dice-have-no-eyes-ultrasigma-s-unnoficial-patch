# dice-have-no-eyes-ultrasigma's-unnoficial-patch

An unofficial patch for Dice Have No Eyes build `2026.11.30-aa562bc`.

- Keep the main menu's Steam leaderboard sync upload-only. The Scoreboards screen refreshes downloads on demand.
- On the Scoreboards screen, fetch luck data in pages and skip player-name lookups for this hidden board. The luck average and percentile still use the full set of scores. The full sync can take several seconds when opening Scoreboards.
- Show saved Scoreboards immediately and refresh in the background. A failed refresh keeps the last valid rows and luck statistics. The back button and table navigation work during refresh.
- Show Steam nicknames with Chinese, Japanese, Korean and Thai characters, styled Unicode letters, decorative symbols, and supported emoji using Scoreboards-only fallback fonts. Load fonts in the background. Missing glyphs display as `?`.
- Schedule fixed updates using the time remaining to the next tick and restore the saved VSync setting at launch.
- Reuse render targets and cached fonts when resizing the window or toggling VSync at the same internal resolution and UI scale.
- Reuse the actual pixel sizes of animated fonts, and cap star pickup effects per frame. Tape Worm still trades one gold star for 500 pink stars and shares a cap of 32 decorative pickups across repeated feeds. This also works with Star Guts Pool.
- Enable **Skip Greed Intro** under **Options → Accessibility** to go straight to the main menu on future launches after completing the original intro. The option defaults to off. Greed Intro remains playable from its Scoreboards page.
- Show coin effects in the shop and in its hover panel. Automatic payment and Fish Market purchases spend coins with the fewest effects first, preferring lower-value coins when tied. Manual trades still work.
- Pay remaining shop change once. At the Fish Market, a purchase can safely interrupt a coin merge. Automatic merging preserves coins with special effects or altered faces.
- Offer the existing Debt Dues option in Tax Audit when the available payments cannot resolve the encounter.
- Reuse the background and connection canvases while panning the Star Guts tree, including with Star Guts Pool.
- Aim coin flips toward the center during a run and restore saved Cycle and Impatient effects when continuing a run.
- Leave more room between coins on the board, so each coin is easier to click after a flip.
- Keep the hand score, multiplier, and pending bank amount inside their HUD panels on a single line. Use compact notation when a large value needs it.
- Limit the particles and star pickups spawned by BANK while preserving the exact banking and overshoot rewards.
- Batch large Barnacle fish payouts into the existing four-to-five-second pickup window, with at most eight animated fish pickups.

## Install

Close the game. If upgrading from **Menu Stutter Fix**, remove its `src/sync_scoreboards.lua` from the save folder. If you disabled it with Mod Manager, remove the old entry there as well. Download `Dice-Have-No-Eyes-Ultrasigmas-Unnoficial-Patch-v*.zip` from **Releases** and extract it into the save folder. For manual installation, copy [display.lua](src/display.lua) to `src/display.lua` inside that folder.

- **Windows** `%APPDATA%\dice_have_no_eyes\`
- **Steam Deck / Proton** `steamapps/compatdata/4535880/pfx/drive_c/users/steamuser/AppData/Roaming/dice_have_no_eyes/` in your Steam library

Remove `src/display.lua` from the save folder while the game is closed to uninstall. The original display module is used if patch preparation fails.

The Scoreboards screen and sync changes load together. If either is incompatible, the other features of the patch can still load. Scoreboards caches are stored per Steam account in `ultrasigma-scoreboards/` in the save folder. Removing that directory clears cached leaderboards.

## Additional Scoreboards fonts

To use a local font, copy its `.ttf` or `.otf` file into `ultrasigma-scoreboard-fonts/` in the save folder and restart the game. Scoreboards checks these files in filename order when the built-in fonts lack a glyph. This extends glyph coverage, while rendering joined scripts and multi-character emoji depends on LÖVE's text engine.
