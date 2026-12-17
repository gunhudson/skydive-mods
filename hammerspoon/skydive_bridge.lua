-- skydive_bridge.lua — One-button Skydive Start/Stop toggle + live auto-idle stopper
-- Uses macOS Accessibility to press Skydive's "Speak to Skydive" / "Stop Skydive" buttons
-- directly (with Ctrl+Space / Esc x2 fallback when the launcher is closed).
-- Also opens/closes Skydive Voice Companion, optionally manages DoubleMouse blue pointer
-- mode, preserves paused Spotify playback, and polls the local idle-timeout evaluator.

local M = {}

if _G.__skydive_bridge then
  local old = _G.__skydive_bridge
  if old.pollTimer then pcall(function() old.pollTimer:stop() end) end
end
_G.__skydive_bridge = M

local HOME = os.getenv("HOME")
local REPO_DIR = os.getenv("SKYDIVE_MODS_DIR") or (HOME .. "/skydive-mods")
local API_BASE = os.getenv("SKYDIVE_VOICE_API_URL") or "http://127.0.0.1:8765"
local SKYDIVE_BUNDLE = "com.openai.sky.dive"
local SKYDIVE_APP_PATH = os.getenv("SKYDIVE_APP_PATH") or (HOME .. "/.codex/skydive/Skydive.app")
local COMPANION_BUNDLE = "local.skydive-voice-companion"
local COMPANION_APP_PATH = REPO_DIR .. "/build/SkydiveVoiceCompanion.app"
local DOUBLEMOUSE_BUNDLE = "com.franxc.doublemouse"
local DOUBLEMOUSE_APP_PATH = "/Applications/DoubleMouse.app"
local LOG_FILE = REPO_DIR .. "/.bridge.log"
local STATUS_FILE = REPO_DIR .. "/.bridge-status.txt"

local function resolveSkydiveAppPath()
  if hs.fs.attributes(SKYDIVE_APP_PATH) then return SKYDIVE_APP_PATH end
  if hs.fs.attributes("/Applications/Skydive.app") then return "/Applications/Skydive.app" end
  return nil
end

local function isDoubleMouseInstalled()
  return hs.fs.attributes(DOUBLEMOUSE_APP_PATH) ~= nil
end

local liveTimers = {}
local function after(sec, fn)
  local t
  t = hs.timer.doAfter(sec, function()
    liveTimers[t] = nil
    fn()
  end)
  liveTimers[t] = true
  return t
end

local liveTasks = {}
local function runTask(cmd, args)
  local t
  t = hs.task.new(cmd, function()
    liveTasks[t] = nil
  end, args)
  if t then
    liveTasks[t] = true
    t:start()
  end
  return t
end

local function log(msg)
  local f = io.open(LOG_FILE, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S ") .. msg .. "\n")
    f:close()
  end
end

local function postJSON(path, payload, cb)
  local body = hs.json.encode(payload)
  hs.http.asyncPost(API_BASE .. path, body, { ["Content-Type"] = "application/json" }, function(status, respBody)
    if cb then
      local parsed = nil
      if status >= 200 and status < 300 and type(respBody) == "string" and #respBody > 0 then
        local ok, data = pcall(hs.json.decode, respBody)
        if ok then parsed = data end
      end
      cb(status, parsed)
    end
  end)
end

local function getSkydiveApp()
  return hs.application.get(SKYDIVE_BUNDLE)
end

local function getCompanionApp()
  return hs.application.get(COMPANION_BUNDLE)
end

local function getDoubleMouseApp()
  return hs.application.get(DOUBLEMOUSE_BUNDLE)
end

local function getDoubleMouseMenu()
  if not hs.axuielement then return nil, nil end
  local dm = getDoubleMouseApp()
  if not dm then return nil, nil end
  local ok, statusItem, menu = pcall(function()
    local axApp = hs.axuielement.applicationElement(dm)
    if not axApp then return nil, nil end
    local extras = axApp:attributeValue("AXExtrasMenuBar")
    local items = extras and extras:attributeValue("AXChildren") or nil
    local item = type(items) == "table" and items[1] or nil
    if not item then return nil, nil end
    local kids = item:attributeValue("AXChildren")
    local m = type(kids) == "table" and kids[1] or nil
    return item, m
  end)
  if ok then return statusItem, menu end
  return nil, nil
end

local function findDoubleMouseMenuItem(targetTitle)
  local statusItem, menu = getDoubleMouseMenu()
  if not menu then return statusItem, nil end
  local ok, found = pcall(function()
    for _, mi in ipairs(menu:attributeValue("AXChildren") or {}) do
      if mi:attributeValue("AXTitle") == targetTitle then
        return mi
      end
    end
    return nil
  end)
  if ok then return statusItem, found end
  return statusItem, nil
end

M.blueMouseActive = false

function M.isBlueMouseActive()
  if not getDoubleMouseApp() then
    M.blueMouseActive = false
    return false
  end
  local _, pauseItem = findDoubleMouseMenuItem("Pause Blue Pointer")
  if pauseItem then
    M.blueMouseActive = true
    return true
  end
  local _, resumeItem = findDoubleMouseMenuItem("Resume Blue Pointer")
  if resumeItem then
    M.blueMouseActive = false
    return false
  end
  return M.blueMouseActive
end

function M.isBlueMouseActiveCached()
  return M.blueMouseActive
end

local function pressDoubleMouseToggle(targetTitle, expectedNextTitle, label)
  local _, mi = findDoubleMouseMenuItem(targetTitle)
  if not mi then return false end
  -- Direct AXPress on the NSMenuItem toggles DoubleMouse silently without ever opening
  -- the status-bar dropdown menu (opening statusItem left the menu hanging open at the top).
  local ok = pcall(function() mi:performAction("AXPress") end)
  log(label .. ": silent AXPress('" .. targetTitle .. "') ok=" .. tostring(ok))
  if ok then
    M.blueMouseActive = (expectedNextTitle == "Pause Blue Pointer")
  end
  after(0.8, function()
    pcall(M.isBlueMouseActive)
  end)
  return ok
end

function M.enableBlueMouse()
  if not isDoubleMouseInstalled() then
    M.blueMouseActive = false
    return
  end
  local dm = getDoubleMouseApp()
  if not dm then
    log("enableBlueMouse: launching " .. DOUBLEMOUSE_APP_PATH)
    M.blueMouseActive = true
    runTask("/usr/bin/open", { "-g", DOUBLEMOUSE_APP_PATH })
    after(0.9, function()
      local _, resumeItem = findDoubleMouseMenuItem("Resume Blue Pointer")
      if resumeItem then
        pressDoubleMouseToggle("Resume Blue Pointer", "Pause Blue Pointer", "enableBlueMouse")
      else
        pcall(M.isBlueMouseActive)
      end
    end)
    return
  end
  local _, pauseItem = findDoubleMouseMenuItem("Pause Blue Pointer")
  if pauseItem then
    M.blueMouseActive = true
    log("enableBlueMouse: already active")
    return
  end
  if not pressDoubleMouseToggle("Resume Blue Pointer", "Pause Blue Pointer", "enableBlueMouse") then
    log("enableBlueMouse: Resume item not found")
  end
end

function M.disableBlueMouse()
  local bd = _G.__skydive_blue_draw
  if bd and bd.isBlueHolding and bd.isBlueHolding() then
    pcall(function() bd.stopBlueHold() end)
  end
  local dm = getDoubleMouseApp()
  if not dm then
    M.blueMouseActive = false
    log("disableBlueMouse: not running")
    return
  end
  -- Gracefully quit DoubleMouse on Stop instead of "Pause Blue Pointer":
  -- pausing in-place can leave some Bluetooth mice stuck in a HID-seized state on macOS,
  -- whereas quitting tears down every IOHIDLibUserClient handle cleanly.
  M.blueMouseActive = false
  local ok = pcall(function() dm:kill() end)
  log("disableBlueMouse: gracefully quitting DoubleMouse.app ok=" .. tostring(ok))
  after(0.8, function()
    pcall(M.isBlueMouseActive)
  end)
end

local function findCompanionWindow(app)
  if not hs.axuielement or not app then return nil end
  local ok, win = pcall(function()
    local axApp = hs.axuielement.applicationElement(app)
    if not axApp then return nil end
    local wins = axApp:attributeValue("AXWindows")
    if type(wins) ~= "table" or #wins == 0 then return nil end
    for _, w in ipairs(wins) do
      local title = w:attributeValue("AXTitle") or ""
      if title == "Skydive Voice Companion" or title:find("Voice Companion", 1, true) then
        return w
      end
    end
    return wins[1]
  end)
  if ok then return win end
  return nil
end

local function isCompanionOnScreen()
  local ok, found = pcall(function()
    for _, w in ipairs(hs.window.list(true) or {}) do
      if w.kCGWindowOwnerName == "Skydive Voice Companion" and w.kCGWindowIsOnscreen then
        local b = w.kCGWindowBounds or {}
        if (b.Width or 0) >= 200 and (b.Height or 0) >= 120 then
          return true
        end
      end
    end
    return false
  end)
  return ok and found or false
end

local function pressCompanionShowMenuItem()
  if not hs.axuielement then return false end
  local app = getCompanionApp()
  if not app then return false end
  local ok, pressed = pcall(function()
    local axApp = hs.axuielement.applicationElement(app)
    local extras = axApp and axApp:attributeValue("AXExtrasMenuBar")
    local item = extras and (extras:attributeValue("AXChildren") or {})[1]
    local menu = item and (item:attributeValue("AXChildren") or {})[1]
    if not menu then return false end
    for _, mi in ipairs(menu:attributeValue("AXChildren") or {}) do
      local title = mi:attributeValue("AXTitle") or ""
      if title:find("Show / Hide Companion", 1, true) and mi:attributeValue("AXEnabled") then
        mi:performAction("AXPress")
        return true
      end
    end
    return false
  end)
  return ok and pressed or false
end

function M.openCompanion()
  local app = getCompanionApp()
  if not app then
    log("openCompanion: launching " .. COMPANION_APP_PATH)
    runTask("/usr/bin/open", { COMPANION_APP_PATH })
    return
  end

  if isCompanionOnScreen() then
    log("openCompanion: window already on screen")
    return
  end

  if app:isHidden() then
    pcall(function() app:unhide() end)
  end
  log("openCompanion: reopening panel via open")
  runTask("/usr/bin/open", { COMPANION_APP_PATH })

  after(0.45, function()
    if isCompanionOnScreen() then return end
    if pressCompanionShowMenuItem() then
      log("openCompanion: not on screen after open; sent silent AXPress('Show / Hide Companion')")
    end
    after(0.55, function()
      if isCompanionOnScreen() then return end
      log("openCompanion: final retry via open")
      runTask("/usr/bin/open", { COMPANION_APP_PATH })
    end)
  end)
end

function M.closeCompanion()
  postJSON("/stop", {})
  local app = getCompanionApp()
  if not app then
    log("closeCompanion: not running")
    return
  end

  local win = findCompanionWindow(app)
  if not win then
    log("closeCompanion: window already closed")
    return
  end

  local closedViaAX = false
  local ok, closeBtn = pcall(function() return win:attributeValue("AXCloseButton") end)
  if ok and closeBtn then
    closedViaAX = pcall(function() closeBtn:performAction("AXPress") end)
  end
  if closedViaAX then
    log("closeCompanion: pressed AXCloseButton")
  else
    log("closeCompanion: AXCloseButton unavailable; trying hide")
    pcall(function() app:hide() end)
  end

  after(0.2, function()
    local a2 = getCompanionApp()
    if a2 and findCompanionWindow(a2) then
      pcall(function() a2:hide() end)
      log("closeCompanion: hid remaining companion window")
    end
  end)
end

local function findLauncherWindow(app)
  if not hs.axuielement or not app then return nil end
  local ok, launcher = pcall(function()
    local axApp = hs.axuielement.applicationElement(app)
    if not axApp then return nil end
    local wins = axApp:attributeValue("AXWindows")
    if type(wins) ~= "table" then return nil end
    for _, w in ipairs(wins) do
      local title = w:attributeValue("AXTitle") or ""
      if title == "Skydive Launcher" or title:find("Skydive", 1, true) then
        return w
      end
    end
    return nil
  end)
  if ok then return launcher end
  return nil
end

local function findAXButton(root, targetLabel)
  if not root then return nil end
  local ok, found = pcall(function()
    local match = nil
    local function walk(el, depth)
      if match or depth > 8 then return end
      local role = el:attributeValue("AXRole")
      if role == "AXButton" then
        for _, attr in ipairs({ "AXDescription", "AXTitle" }) do
          local v = el:attributeValue(attr)
          if type(v) == "string" and v == targetLabel then
            match = el
            return
          end
        end
      end
      local kids = el:attributeValue("AXChildren")
      if type(kids) == "table" then
        for i = 1, math.min(#kids, 30) do
          walk(kids[i], depth + 1)
          if match then return end
        end
      end
    end
    walk(root, 0)
    return match
  end)
  if ok then return found end
  return nil
end

-- Inspect Skydive's launcher pill via public AX (comparing only against "Speak to Skydive" / "Listening").
local function inspectAXState(app)
  local launcher = findLauncherWindow(app)
  if not launcher then return nil end
  local ok, state = pcall(function()
    local sawSpeakButton = false
    local sawListeningPill = false
    local sawStopButton = false
    local sawOtherText = false

    local function walk(el, depth)
      if depth > 8 then return end
      for _, attr in ipairs({ "AXTitle", "AXValue", "AXDescription" }) do
        local v = el:attributeValue(attr)
        if type(v) == "string" then
          local s = v:gsub("^%s+", ""):gsub("%s+$", "")
          if s == "Speak to Skydive" then
            sawSpeakButton = true
          elseif s == "Listening" then
            sawListeningPill = true
          elseif s == "Stop Skydive" then
            sawStopButton = true
          elseif #s >= 3
            and s ~= "Skydive Launcher"
            and s ~= "Skydive"
            and s ~= "Control computer"
            and s ~= "Instructions"
            and s ~= "Talk or type"
            and s ~= "Stop"
            and s ~= "Mute"
            and s ~= "Mute microphone" then
            sawOtherText = true
          end
        end
      end
      local kids = el:attributeValue("AXChildren")
      if type(kids) == "table" then
        for i = 1, math.min(#kids, 30) do
          walk(kids[i], depth + 1)
        end
      end
    end

    walk(launcher, 0)
    if sawSpeakButton then return "not_listening" end
    if sawListeningPill then return "listening_idle" end
    if sawStopButton and sawOtherText then return "working" end
    if sawStopButton then return "listening_idle" end
    return "not_listening"
  end)
  if ok then return state end
  return nil
end

local function hasActiveOverlayWindow()
  local ok, found = pcall(function()
    local list = hs.window.list(true) or {}
    for _, w in ipairs(list) do
      if w.kCGWindowOwnerName == "Skydive" and w.kCGWindowIsOnscreen and (w.kCGWindowLayer or 0) >= 100 then
        return true
      end
    end
    return false
  end)
  return ok and found or false
end

function M.detectState()
  local app = getSkydiveApp()
  if not app then
    return "not_listening", "app_not_running"
  end
  local axState = inspectAXState(app)
  if axState then
    return axState, "ax_panel"
  end
  if hasActiveOverlayWindow() then
    local hid = hs.host.idleTime() or 0
    return (hid >= 5 and "listening_idle" or "working"), "overlay_layer"
  end
  return "not_listening", "idle"
end

local function withSendingGuard(fn)
  pcall(fn)
end

local function pressCtrlSpace()
  withSendingGuard(function()
    hs.eventtap.event.newKeyEvent({ "ctrl" }, "space", true):post()
    after(0.06, function()
      hs.eventtap.event.newKeyEvent({ "ctrl" }, "space", false):post()
    end)
  end)
end

local function pressAXSpeakButton(app)
  local launcher = findLauncherWindow(app)
  if not launcher then return false end
  local btn = findAXButton(launcher, "Speak to Skydive")
  if not btn then return false end
  local ok, res = pcall(function() return btn:performAction("AXPress") end)
  return ok and (res == true or res == btn)
end

local function pressAXStopButton(app)
  local launcher = findLauncherWindow(app)
  if not launcher then return false end
  local btn = findAXButton(launcher, "Stop Skydive")
  if not btn then return false end
  local ok, res = pcall(function() return btn:performAction("AXPress") end)
  return ok and (res == true or res == btn)
end

local function pressSkydiveMenuItem(app, menuTitle, itemTitle)
  if not hs.axuielement or not app then return false end
  local ok, pressed = pcall(function()
    local axApp = hs.axuielement.applicationElement(app)
    local mb = axApp and axApp:attributeValue("AXMenuBar")
    if not mb then return false end
    for _, top in ipairs(mb:attributeValue("AXChildren") or {}) do
      if top:attributeValue("AXTitle") == menuTitle then
        local m = (top:attributeValue("AXChildren") or {})[1]
        if not m then return false end
        for _, mi in ipairs(m:attributeValue("AXChildren") or {}) do
          if mi:attributeValue("AXTitle") == itemTitle and mi:attributeValue("AXEnabled") then
            mi:performAction("AXPress")
            return true
          end
        end
      end
    end
    return false
  end)
  return ok and pressed or false
end

function M.startSkydive(trigger)
  -- Always bring up Voice Companion + DoubleMouse blue mouse immediately on start.
  M.openCompanion()
  M.enableBlueMouse()

  local function tryPressSpeak(attemptsLeft, label)
    local curApp = getSkydiveApp()
    if curApp then
      if curApp:isHidden() then pcall(function() curApp:unhide() end) end
      local st = inspectAXState(curApp)
      if st == "listening_idle" or st == "working" then
        log("startSkydive: already listening (" .. tostring(st) .. ")")
        return
      end
      if pressAXSpeakButton(curApp) then
        log("startSkydive via AXPress('Speak to Skydive') " .. label .. " trigger=" .. tostring(trigger))
        return
      end
    end
    if attemptsLeft <= 1 then
      log("startSkydive: could not find 'Speak to Skydive' after retries (" .. label .. ")")
      return
    end
    after(0.35, function() tryPressSpeak(attemptsLeft - 1, label) end)
  end

  local app = getSkydiveApp()
  local appPath = resolveSkydiveAppPath()
  if not app then
    if appPath then
      log("Skydive.app not running; launching " .. appPath)
      runTask("/usr/bin/open", { "-g", appPath })
    else
      log("Skydive.app not running; launching by bundle ID " .. SKYDIVE_BUNDLE)
      runTask("/usr/bin/open", { "-g", "-b", SKYDIVE_BUNDLE })
    end
    after(0.75, function() tryPressSpeak(6, "after-launch") end)
  else
    if app:isHidden() then pcall(function() app:unhide() end) end
    if pressAXSpeakButton(app) then
      log("startSkydive via AXPress('Speak to Skydive') trigger=" .. tostring(trigger))
    else
      log("startSkydive: launcher hidden; reopening via open + Ctrl+Space trigger=" .. tostring(trigger))
      if appPath then
        runTask("/usr/bin/open", { appPath })
      else
        runTask("/usr/bin/open", { "-b", SKYDIVE_BUNDLE })
      end
      after(0.30, function()
        local a = getSkydiveApp()
        if a and pressAXSpeakButton(a) then
          log("startSkydive post-open AXPress('Speak to Skydive')")
        else
          pressCtrlSpace()
          after(0.35, function() tryPressSpeak(4, "after-ctrl-space") end)
        end
      end)
    end
  end

  postJSON("/skydive/event", {
    event = trigger or "hotkey_start",
    hid_idle_s = hs.host.idleTime() or 0,
    source = trigger or "hotkey",
  })
end

local function closeLauncherIfOpen()
  local a = getSkydiveApp()
  if not a then return end
  if not findLauncherWindow(a) then return end
  if inspectAXState(a) ~= "not_listening" then return end

  -- Activate briefly so macOS delivers Skydive's own Session -> Stop Skydive and Hide Composer menu item.
  pcall(function() a:activate() end)
  after(0.08, function()
    local a2 = getSkydiveApp()
    if not a2 or not findLauncherWindow(a2) or inspectAXState(a2) ~= "not_listening" then return end
    local okMenu = pcall(function() return a2:selectMenuItem({ "Session", "Stop Skydive and Hide Composer" }) end)
    log("closeLauncher: selectMenuItem('Stop Skydive and Hide Composer') ok=" .. tostring(okMenu))
    after(0.35, function()
      local a3 = getSkydiveApp()
      if a3 and findLauncherWindow(a3) and inspectAXState(a3) == "not_listening" then
        log("closeLauncher: bar still on screen; gracefully quitting Skydive.app")
        pcall(function() a3:kill() end)
      end
    end)
  end)
end

local function getSpotifyState()
  if not hs.application.get("com.spotify.client") then return nil end
  local ok, st = hs.osascript.applescript('with timeout of 1 seconds\ntell application "Spotify" to get player state as text\nend timeout')
  return ok and tostring(st) or nil
end

local function guardPausedSpotifyAfterStop(wasPaused)
  if not wasPaused then return end
  for _, delay in ipairs({ 0.45, 1.1, 2.0 }) do
    after(delay, function()
      local st = getSpotifyState()
      if st == "playing" then
        hs.osascript.applescript('with timeout of 1 seconds\ntell application "Spotify" to pause\nend timeout')
        log(string.format("stopSkydive: re-paused Spotify at +%.2fs (was paused before stop)", delay))
      end
    end)
  end
end

function M.stopSkydive(reason)
  local spStateBefore = getSpotifyState()
  local spotifyWasPaused = (spStateBefore ~= nil and spStateBefore ~= "playing")
  M.closeCompanion()
  M.disableBlueMouse()
  local app = getSkydiveApp()
  if not app then
    log("stopSkydive skipped (Skydive not running)")
    guardPausedSpotifyAfterStop(spotifyWasPaused)
    return
  end
  if pressAXStopButton(app) then
    log("stopSkydive via AXPress('Stop Skydive') reason=" .. tostring(reason))
    after(0.25, closeLauncherIfOpen)
  else
    log("stopSkydive via Esc x2 fallback reason=" .. tostring(reason))
    withSendingGuard(function()
      app:activate()
      after(0.08, function()
        hs.eventtap.keyStroke({}, "escape", 0)
        after(0.14, function()
          hs.eventtap.keyStroke({}, "escape", 0)
          after(0.25, closeLauncherIfOpen)
        end)
      end)
    end)
  end
  guardPausedSpotifyAfterStop(spotifyWasPaused)
  postJSON("/skydive/event", {
    event = reason or "hotkey_stop",
    hid_idle_s = hs.host.idleTime() or 0,
    source = reason or "hotkey",
  })
end

local lastToggleAt = 0
function M.toggleSkydive()
  local now = hs.timer.secondsSinceEpoch()
  if (now - lastToggleAt) < 0.45 then
    return
  end
  lastToggleAt = now

  local state, src = M.detectState()
  log("Hotkey toggle: current state=" .. state .. " (" .. src .. ")")
  if state == "not_listening" then
    M.startSkydive("hotkey_start")
  else
    M.stopSkydive("hotkey_stop")
  end
end

-- Periodic lightweight observer (posts on state change or every 6s while active).
local lastReportedState = nil
local lastPostAt = 0
local lastWasActive = false

local function pollOnce()
  pcall(M.isBlueMouseActive)
  local now = hs.timer.secondsSinceEpoch()
  local state, src = M.detectState()
  local hid = hs.host.idleTime() or 0
  local isActive = (state ~= "not_listening")

  local shouldSend = (state ~= lastReportedState)
    or (isActive and (now - lastPostAt) >= 6.0)
    or (not isActive and lastWasActive)
    or (not isActive and hid < 10 and (now - lastPostAt) >= 30.0)

  if not shouldSend then return end
  lastReportedState = state
  lastWasActive = isActive
  lastPostAt = now

  postJSON("/skydive/state", {
    state = state,
    hid_idle_s = hid,
    source = src,
  }, function(_, data)
    if type(data) == "table" and data.auto_stop_now == true then
      log("Auto-idle threshold reached -> stopping Skydive")
      M.stopSkydive("auto_idle_stop")
    end
  end)
end

M.pollTimer = hs.timer.doEvery(2, pollOnce)

function M.dumpStatus()
  local state, src = M.detectState()
  local compApp = getCompanionApp()
  local compOpen = (compApp ~= nil and isCompanionOnScreen())
  local blueActive = M.isBlueMouseActive()
  local line = string.format(
    "%s state=%s source=%s hid_idle=%.1fs skydive_running=%s companion_running=%s companion_open=%s blue_mouse_active=%s\n",
    os.date("%Y-%m-%d %H:%M:%S"),
    state,
    src,
    hs.host.idleTime() or 0,
    tostring(getSkydiveApp() ~= nil),
    tostring(compApp ~= nil),
    tostring(compOpen),
    tostring(blueActive)
  )
  local f = io.open(STATUS_FILE, "w")
  if f then f:write(line); f:close() end
end

-- Only expose stop & status via URL events (never start active control via unauthenticated URL).
hs.urlevent.bind("skydive-stop", function() M.stopSkydive("manual_stop") end)
hs.urlevent.bind("skydive-status", function() M.dumpStatus() end)

after(0.2, function() pcall(M.isBlueMouseActive) end)
after(2, function()
  pcall(M.dumpStatus)
  pcall(pollOnce)
end)

log("skydive_bridge loaded")
return M
