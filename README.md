# Menu Stutter Fix

Removes the main-menu hitch caused by processing every entry in the Steam `LUCK` leaderboard on each visit in Dice Have No Eyes. The menu still syncs personal results and the other leaderboards. Opening **Scoreboards** still fetches the full table for the luck average and percentile.

Compatible with game build `2026.11.27-76d72f4`. Other builds use the game's original module.

## Install

Close the game. Download `Menu-Stutter-Fix-v*.zip` from **Releases** and extract it into your game save folder. For manual installation, place [sync_scoreboards.lua](src/sync_scoreboards.lua) at `src/sync_scoreboards.lua` inside that folder.

- **Windows** `%APPDATA%\dice_have_no_eyes\`
- **Steam Deck / Proton** `steamapps/compatdata/4535880/pfx/drive_c/users/steamuser/AppData/Roaming/dice_have_no_eyes/` in your Steam library

To uninstall, close the game and remove `src/sync_scoreboards.lua` from the save folder.
