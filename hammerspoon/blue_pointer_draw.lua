-- blue_pointer_draw.lua: Smooth on-screen drawing along DoubleMouse's blue pointer.
--
-- Lets you point and draw on screen with a second mouse (via DoubleMouse) while Skydive
-- controls your main mouse and keyboard, with ZERO mouse clicks, ZERO system cursor motion,
-- and ZERO keyboard events leaking to Skydive's interruption listener.
--
-- How it works:
--   1. Hold your configured key (default F19, keyCode 80) while DoubleMouse blue mouse mode
--      is active. The event tap swallows keyDown/keyUp in kCGSessionEventTap before Skydive's
--      kCGAnnotatedSessionEventTap listener ever sees it.
--   2. A lightweight Swift helper (`build/blue_pointer_tracker`) reads DoubleMouse's blue
--      pointer overlay at up to 120 Hz and streams sub-pixel coordinates over stdout.
--   3. Hammerspoon smooths the stroke with speed-adaptive EMA + Catmull-Rom cubic Beziers
--      and fades it out gently after you release the key.
--   4. Outside DoubleMouse blue mouse mode, tapping the same key toggles normal mouse drawing
--      (click-drag to draw, Esc or hotkey again to exit).

local M = {}

local HOME = os.getenv("HOME") or ""
local REPO_DIR = os.getenv("SKYDIVE_MODS_DIR") or (HOME .. "/skydive-mods")

local cfg = {
  holdKeyCode = 80,          -- F19 (change to any unused keyCode, e.g. 79=F18, 80=F19, 90=F20)
  toggleHotkey = { { "ctrl", "alt", "cmd" }, "d" },
  trackerBin = REPO_DIR .. "/build/blue_pointer_tracker",
  holdSeconds = 2.0,         -- seconds a finished stroke stays visible before fading
  fadeSeconds = 1.0,         -- seconds to fade out
  fps = 30,
  dotRadius = 7,
  color = { red = 1.0, green = 0.23, blue = 0.19, alpha = 1.0 },
  glowColor = { white = 1.0, alpha = 0.75 },
  width = 5,
  glowExtra = 4,
}
M.cfg = cfg

if _G.__skydive_blue_draw then
  local old = _G.__skydive_blue_draw
  pcall(function() old.stopAll() end)
end
_G.__skydive_blue_draw = M

local active = false
local blueHolding = false
local canvases = {}
local strokes = {}
local current = nil
local cursor = nil
local blueFiltX, blueFiltY = nil, nil
local mouseTap, escTap, holdTap, renderTimer, hotkeyObj
local blueTask, blueBuf = nil, ""
local _preloadCanvas = hs.canvas

local function now() return hs.timer.secondsSinceEpoch() end

local function screenFor(pt)
  for _, s in ipairs(hs.screen.allScreens()) do
    local f = s:fullFrame()
    if pt.x >= f.x and pt.x < f.x + f.w and pt.y >= f.y and pt.y < f.y + f.h then
      return s
    end
  end
  return hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
end

local function toLocal(pt)
  local scr = screenFor(pt)
  local f = scr:fullFrame()
  return scr:id(), pt.x - f.x, pt.y - f.y
end

local function canvasFor(screen)
  local id = screen:id()
  local c = canvases[id]
  if c then return c end
  c = hs.canvas.new(screen:fullFrame())
  c:level(hs.canvas.windowLevels.screenSaver)
  c:behavior({ "canJoinAllSpaces", "stationary", "ignoresCycle", "fullScreenAuxiliary" })
  c:clickActivating(false)
  c:show()
  canvases[id] = c
  return c
end

local function withAlpha(color, a)
  local c = {}
  for k, v in pairs(color) do c[k] = v end
  c.alpha = a
  return c
end

local function strokeAlpha(s, t)
  if not s.done then return 1 end
  local age = t - s.tEnd
  if age <= cfg.holdSeconds then return 1 end
  local a = 1 - (age - cfg.holdSeconds) / cfg.fadeSeconds
  return a > 0 and a or 0
end

local function smoothCoords(pts)
  local n = #pts
  if n < 3 then return pts end
  local out = { { x = pts[1].x, y = pts[1].y } }
  for i = 1, n - 1 do
    local p0 = pts[i > 1 and (i - 1) or 1]
    local p1 = pts[i]
    local p2 = pts[i + 1]
    local p3 = pts[i + 2 <= n and (i + 2) or n]
    out[#out + 1] = {
      x = p2.x,
      y = p2.y,
      c1x = p1.x + (p2.x - p0.x) / 6.0,
      c1y = p1.y + (p2.y - p0.y) / 6.0,
      c2x = p2.x - (p3.x - p1.x) / 6.0,
      c2y = p2.y - (p3.y - p1.y) / 6.0,
    }
  end
  return out
end

local function render()
  local t = now()
  local alive = {}
  for _, s in ipairs(strokes) do
    if strokeAlpha(s, t) > 0 then alive[#alive + 1] = s end
  end
  strokes = alive

  local perScreen = {}
  for _, s in ipairs(strokes) do
    perScreen[s.screenId] = perScreen[s.screenId] or {}
    local list = perScreen[s.screenId]
    local a = strokeAlpha(s, t)
    if #s.pts == 1 then
      local pt = s.pts[1]
      local r = cfg.width / 2
      list[#list + 1] = {
        type = "circle", center = pt, radius = r + cfg.glowExtra / 2, action = "fill",
        fillColor = withAlpha(cfg.glowColor, cfg.glowColor.alpha * a),
      }
      list[#list + 1] = {
        type = "circle", center = pt, radius = r, action = "fill",
        fillColor = withAlpha(cfg.color, cfg.color.alpha * a),
      }
    else
      local coords = s.smooth and smoothCoords(s.pts) or s.pts
      list[#list + 1] = {
        type = "segments", coordinates = coords, action = "stroke", closed = false,
        strokeColor = withAlpha(cfg.glowColor, cfg.glowColor.alpha * a),
        strokeWidth = cfg.width + cfg.glowExtra, strokeCapStyle = "round", strokeJoinStyle = "round",
      }
      list[#list + 1] = {
        type = "segments", coordinates = coords, action = "stroke", closed = false,
        strokeColor = withAlpha(cfg.color, cfg.color.alpha * a),
        strokeWidth = cfg.width, strokeCapStyle = "round", strokeJoinStyle = "round",
      }
    end
  end

  if (active or blueHolding) and cursor then
    perScreen[cursor.screenId] = perScreen[cursor.screenId] or {}
    local list = perScreen[cursor.screenId]
    list[#list + 1] = {
      type = "circle", center = { x = cursor.x, y = cursor.y }, radius = cfg.dotRadius,
      action = "strokeAndFill",
      fillColor = withAlpha(cfg.color, 0.85),
      strokeColor = { white = 1, alpha = 0.9 }, strokeWidth = 2,
    }
  end

  for id, c in pairs(canvases) do
    local els = perScreen[id]
    if els and #els > 0 then
      c:replaceElements(els)
    else
      c:delete()
      canvases[id] = nil
    end
  end
  for id, els in pairs(perScreen) do
    if not canvases[id] and #els > 0 then
      local scr = hs.screen.find(id)
      if scr then canvasFor(scr):replaceElements(els) end
    end
  end

  if not active and not blueHolding and #strokes == 0 and renderTimer then
    renderTimer:stop()
    renderTimer = nil
  end
end

local function ensureTimer()
  if not renderTimer then
    renderTimer = hs.timer.doEvery(1 / cfg.fps, render)
  end
end

local function onBluePoint(gx, gy)
  if not blueHolding then return end
  local sid, lx, ly = toLocal({ x = gx, y = gy })
  if not current or current.screenId ~= sid then
    if current then current.done = true; current.tEnd = now() end
    blueFiltX, blueFiltY = lx, ly
    cursor = { screenId = sid, x = lx, y = ly }
    current = { screenId = sid, pts = { { x = lx, y = ly } }, done = false, smooth = true }
    strokes[#strokes + 1] = current
    render()
    return
  end

  local rawDx, rawDy = lx - blueFiltX, ly - blueFiltY
  local rawDist = math.sqrt(rawDx * rawDx + rawDy * rawDy)
  local alpha = (rawDist < 6.0) and 0.42 or ((rawDist < 20.0) and 0.65 or 0.86)
  blueFiltX = blueFiltX + rawDx * alpha
  blueFiltY = blueFiltY + rawDy * alpha

  cursor.x, cursor.y = blueFiltX, blueFiltY
  local last = current.pts[#current.pts]
  local dx, dy = blueFiltX - last.x, blueFiltY - last.y
  if (dx * dx + dy * dy) >= 9.0 then
    current.pts[#current.pts + 1] = { x = blueFiltX, y = blueFiltY }
  end
  render()
end

local function ensureBlueTracker()
  if blueTask and blueTask:isRunning() then return blueTask end
  blueBuf = ""
  local task
  task = hs.task.new(cfg.trackerBin, function()
    if blueTask == task then blueTask = nil end
  end, function(_, stdOut)
    if not stdOut or #stdOut == 0 then return true end
    blueBuf = blueBuf .. stdOut
    while true do
      local nl = blueBuf:find("\n", 1, true)
      if not nl then break end
      local line = blueBuf:sub(1, nl - 1)
      blueBuf = blueBuf:sub(nl + 1)
      local xs, ys = line:match("^PT%s+([%-%d%.]+)%s+([%-%d%.]+)")
      if xs and ys then
        onBluePoint(tonumber(xs), tonumber(ys))
      end
    end
    return true
  end, {})
  if task then
    task:start()
    blueTask = task
  end
  return blueTask
end

function M.startBlueHold()
  if blueHolding then return end
  if active then M.stop() end
  blueHolding = true
  current = nil
  blueFiltX, blueFiltY = nil, nil
  ensureTimer()
  local t = ensureBlueTracker()
  if t then pcall(function() t:setInput("START\n") end) end
  render()
end

function M.isBlueHolding()
  return blueHolding
end

function M.stopBlueHold()
  if not blueHolding then return end
  blueHolding = false
  if blueTask and blueTask:isRunning() then
    pcall(function() blueTask:setInput("STOP\n") end)
  end
  if current then current.done = true; current.tEnd = now(); current = nil end
  blueFiltX, blueFiltY = nil, nil
  cursor = nil
  ensureTimer()
  render()
end

local function onMouse(e)
  local et = e:getType()
  local types = hs.eventtap.event.types
  local sid, lx, ly = toLocal(e:location())
  cursor = { screenId = sid, x = lx, y = ly }
  if et == types.leftMouseDown then
    current = { screenId = sid, pts = { { x = lx, y = ly } }, done = false }
    strokes[#strokes + 1] = current
    render()
    return true
  elseif et == types.leftMouseDragged then
    if current and current.screenId == sid then
      current.pts[#current.pts + 1] = { x = lx, y = ly }
    end
    render()
    return true
  elseif et == types.leftMouseUp then
    if current then current.done = true; current.tEnd = now(); current = nil end
    render()
    return true
  end
  render()
  return false
end

function M.start()
  if active then return end
  active = true
  local sid, lx, ly = toLocal(hs.mouse.absolutePosition())
  cursor = { screenId = sid, x = lx, y = ly }
  local types = hs.eventtap.event.types
  mouseTap = hs.eventtap.new(
    { types.leftMouseDown, types.leftMouseDragged, types.leftMouseUp, types.mouseMoved },
    onMouse
  )
  mouseTap:start()
  escTap = hs.eventtap.new({ types.keyDown }, function(e)
    if e:getKeyCode() == hs.keycodes.map.escape then M.stop(); return true end
    return false
  end)
  escTap:start()
  ensureTimer()
  render()
end

function M.stop()
  if not active then return end
  active = false
  if mouseTap then mouseTap:stop(); mouseTap = nil end
  if escTap then escTap:stop(); escTap = nil end
  if current then current.done = true; current.tEnd = now(); current = nil end
  cursor = nil
  ensureTimer()
  render()
end

function M.toggle()
  if active then M.stop() else M.start() end
end

function M.bind(opts)
  opts = opts or {}
  if opts.holdKeyCode then cfg.holdKeyCode = opts.holdKeyCode end
  if opts.trackerBin then cfg.trackerBin = opts.trackerBin end

  if hotkeyObj then hotkeyObj:delete(); hotkeyObj = nil end
  if cfg.toggleHotkey then
    hotkeyObj = hs.hotkey.bind(cfg.toggleHotkey[1], cfg.toggleHotkey[2], M.toggle)
  end

  -- Fast kCGSessionEventTap with zero synchronous IPC inside the callback so macOS never
  -- times out the tap and events are swallowed before Skydive's keyboard listener sees them.
  if holdTap then holdTap:stop(); holdTap = nil end
  local drawHoldMode = false
  holdTap = hs.eventtap.new(
    { hs.eventtap.event.types.keyDown, hs.eventtap.event.types.keyUp, hs.eventtap.event.types.flagsChanged },
    function(e)
      local kc = e:getKeyCode()
      local et = e:getType()
      if et == hs.eventtap.event.types.flagsChanged then
        if kc == cfg.holdKeyCode or (drawHoldMode and kc == 63) then return true end
        return false
      end
      if kc ~= cfg.holdKeyCode then return false end
      local f = e:getFlags()
      if f.cmd or f.alt or f.ctrl or f.shift then return false end

      if et == hs.eventtap.event.types.keyDown then
        local isRepeat = (e:getProperty(hs.eventtap.event.properties.keyboardEventAutorepeat) or 0) ~= 0
        if isRepeat then return true end
        local bridge = _G.__skydive_bridge
        local blueOn = bridge and bridge.isBlueMouseActiveCached and bridge.isBlueMouseActiveCached() or false
        if blueOn then
          drawHoldMode = true
          hs.timer.doAfter(0, M.startBlueHold)
        else
          drawHoldMode = false
          hs.timer.doAfter(0, M.toggle)
        end
        return true
      elseif et == hs.eventtap.event.types.keyUp then
        if drawHoldMode then
          drawHoldMode = false
          hs.timer.doAfter(0, M.stopBlueHold)
        end
        return true
      end
      return false
    end
  )
  holdTap:start()
end

function M.stopAll()
  M.stop()
  M.stopBlueHold()
  if holdTap then holdTap:stop(); holdTap = nil end
  if hotkeyObj then hotkeyObj:delete(); hotkeyObj = nil end
  if blueTask then pcall(function() blueTask:terminate() end); blueTask = nil end
  for _, c in pairs(canvases) do pcall(function() c:delete() end) end
  canvases = {}
end

return M
