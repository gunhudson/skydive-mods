-- init_example.lua: Example snippet to add to ~/.hammerspoon/init.lua
--
-- Adjust REPO_DIR to wherever you cloned this repo, then reload Hammerspoon.

local HOME = os.getenv("HOME")
local REPO_DIR = HOME .. "/skydive-mods"
package.path = REPO_DIR .. "/hammerspoon/?.lua;" .. package.path

-- 1. One-button Skydive Start/Stop + Voice Companion + Auto-Idle Stopper + DoubleMouse toggle
local skydive = require("skydive_bridge")

-- Bind any shortcut or macro keypad button (e.g. F17, or Ctrl+Opt+Space) to toggle Skydive:
hs.hotkey.bind({}, "F17", function()
  skydive.toggleSkydive()
end)
-- Example regular keyboard alternative:
-- hs.hotkey.bind({ "ctrl", "alt" }, "space", function() skydive.toggleSkydive() end)

-- 2. Gentle Spotify ducking (75% volume dip while Skydive Voice Companion speaks)
require("spotify_ducking")

-- 3. Optional: Hold F19 (or any unused key) to draw along DoubleMouse's blue pointer
--    without interrupting Skydive. Requires Screen Recording permission for Hammerspoon
--    and `build/blue_pointer_tracker` compiled via `./scripts/build_app.sh`.
local blueDraw = require("blue_pointer_draw")
blueDraw.bind({
  holdKeyCode = 80, -- F19
  trackerBin = REPO_DIR .. "/build/blue_pointer_tracker",
})
