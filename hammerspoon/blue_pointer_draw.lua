-- blue_pointer_draw.lua: Smooth on-screen drawing along DoubleMouse blue pointer + normal draw mode.
--
-- Features:
--   - When DoubleMouse blue mouse mode is active: hold your configured key (default F19, keyCode 80)
--     to draw smoothly along the blue pointer, and release to stop. Zero system cursor motion,
--     zero mouse clicks, and zero keyboard events leaking into Skydive.
--   - Outside DoubleMouse blue mouse mode: tap the same key (or Ctrl+Opt+Cmd+D) to toggle normal
--     click-and-drag screen drawing.
--   - Presets: fading Pen, Arrow, Highlighter, plus Stay-on-Screen Red/Green/Blue/Yellow Pen,
--     Arrow, and Ellipse. Cycle presets with Ctrl+Opt+Cmd+[ / ] (or a volume dial while drawing),
--     or click the top pill HUD in normal draw mode.
--   - Press Esc to exit draw mode or clear stay-on-screen ink.

local M = {}

local HOME = os.getenv("HOME") or ""
local REPO_DIR = os.getenv("SKYDIVE_MODS_DIR") or (HOME .. "/skydive-mods")

local cfg = {
  holdKeyCode = 80,          -- F19 (change to any unused keyCode, e.g. 79=F18, 80=F19, 90=F20)
  toggleHotkey = { { "ctrl", "alt", "cmd" }, "d" },
  prevPresetHotkey = { { "ctrl", "alt", "cmd" }, "[" },
  nextPresetHotkey = { { "ctrl", "alt", "cmd" }, "]" },
  trackerBin = REPO_DIR .. "/build/blue_pointer_tracker",
  holdSeconds = 2.0,         -- seconds a finished fading stroke stays visible
  fadeSeconds = 1.0,         -- seconds to fade out
  fps = 30,
  dotRadius = 7,
  arrowHead = 22,
  glowColor = { white = 1.0, alpha = 0.75 },
  glowExtra = 4,
  presets = {
    { name = "Pen",             kind = "pen",     color = { red = 1.0, green = 0.23, blue = 0.19 }, width = 5,  alpha = 1.0, glow = true  },
    { name = "Arrow",           kind = "arrow",   color = { red = 1.0, green = 0.23, blue = 0.19 }, width = 5,  alpha = 1.0, glow = true  },
    { name = "Highlighter",     kind = "pen",     color = { red = 1.0, green = 0.86, blue = 0.10 }, width = 20, alpha = 0.4, glow = false },
    { name = "Red (stays)",     kind = "pen",     stay = true, color = { red = 1.0, green = 0.23, blue = 0.19 }, width = 5, alpha = 1.0, glow = true },
    { name = "Green (stays)",   kind = "pen",     stay = true, color = { red = 0.2, green = 0.85, blue = 0.35 }, width = 5, alpha = 1.0, glow = true },
    { name = "Blue (stays)",    kind = "pen",     stay = true, color = { red = 0.2, green = 0.55, blue = 1.0  }, width = 5, alpha = 1.0, glow = true },
    { name = "Yellow (stays)",  kind = "pen",     stay = true, color = { red = 1.0, green = 0.86, blue = 0.10 }, width = 5, alpha = 1.0, glow = true },
    { name = "Arrow (stays)",   kind = "arrow",   stay = true, color = { red = 1.0, green = 0.23, blue = 0.19 }, width = 5, alpha = 1.0, glow = true },
    { name = "Ellipse (stays)", kind = "ellipse", stay = true, color = { red = 1.0, green = 0.23, blue = 0.19 }, width = 5, alpha = 1.0, glow = true },
  },
}
M.cfg = cfg

if _G.__skydive_blue_draw then
  local old = _G.__skydive_blue_draw
  pcall(function() old.stopAll() end)
end
_G.__skydive_blue_draw = M

local active = false
local blueHolding = false
local presetIndex = 1
local canvases = {}
local strokes = {}
local current = nil
local cursor = nil
local blueFiltX, blueFiltY = nil, nil
local mouseTap, escTap, dialTap, dialGraceTimer, holdTap, renderTimer
local toggleHK, prevHK, nextHK
local hud, hudFrame, hudSlots
local blueTask, blueBuf = nil, ""
local _preloadCanvas = hs.canvas

local function now() return hs.timer.secondsSinceEpoch() end
local function preset() return cfg.presets[presetIndex] end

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
  if not s.done or (s.preset and s.preset.stay) then return 1 end
  local age = t - s.tEnd
  if age <= cfg.holdSeconds then return 1 end
  local a = 1 - (age - cfg.holdSeconds) / cfg.fadeSeconds
  return a > 0 and a or 0
end

local function arrowElements(s, p, a, list)
  local p1, p2 = s.pts[1], s.pts[#s.pts]
  local dx, dy = p2.x - p1.x, p2.y - p1.y
  local len = math.sqrt(dx * dx + dy * dy)
  if len < 2 then return end
  local ux, uy = dx / len, dy / len
  local head = cfg.arrowHead + p.width * 1.5
  if head > len then head = len end
  local bx, by = p2.x - ux * head, p2.y - uy * head
  local w = head * 0.45
  local left = { x = bx - uy * w, y = by + ux * w }
  local right = { x = bx + uy * w, y = by - ux * w }
  local shaftEnd = { x = p2.x - ux * head * 0.6, y = p2.y - uy * head * 0.6 }
  if p.glow then
    list[#list + 1] = {
      type = "segments", coordinates = { p1, shaftEnd }, action = "stroke", closed = false,
      strokeColor = withAlpha(cfg.glowColor, cfg.glowColor.alpha * a),
      strokeWidth = p.width + cfg.glowExtra, strokeCapStyle = "round",
    }
    list[#list + 1] = {
      type = "segments", coordinates = { p2, left, right }, action = "strokeAndFill", closed = true,
      fillColor = withAlpha(cfg.glowColor, cfg.glowColor.alpha * a),
      strokeColor = withAlpha(cfg.glowColor, cfg.glowColor.alpha * a),
      strokeWidth = cfg.glowExtra, strokeJoinStyle = "round",
    }
  end
  list[#list + 1] = {
    type = "segments", coordinates = { p1, shaftEnd }, action = "stroke", closed = false,
    strokeColor = withAlpha(p.color, p.alpha * a), strokeWidth = p.width, strokeCapStyle = "round",
  }
  list[#list + 1] = {
    type = "segments", coordinates = { p2, left, right }, action = "fill", closed = true,
    fillColor = withAlpha(p.color, p.alpha * a),
  }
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
    local p = s.preset or cfg.presets[1]
    if p.kind == "arrow" and #s.pts > 1 then
      arrowElements(s, p, a, list)
    elseif p.kind == "ellipse" and #s.pts > 1 then
      local p1, p2 = s.pts[1], s.pts[#s.pts]
      local fr = {
        x = math.min(p1.x, p2.x),
        y = math.min(p1.y, p2.y),
        w = math.abs(p2.x - p1.x),
        h = math.abs(p2.y - p1.y),
      }
      if fr.w > 2 and fr.h > 2 then
        if p.glow then
          list[#list + 1] = {
            type = "oval", action = "stroke", frame = fr,
            strokeColor = withAlpha(cfg.glowColor, cfg.glowColor.alpha * a),
            strokeWidth = p.width + cfg.glowExtra,
          }
        end
        list[#list + 1] = {
          type = "oval", action = "stroke", frame = fr,
          strokeColor = withAlpha(p.color, p.alpha * a), strokeWidth = p.width,
        }
      end
    elseif #s.pts == 1 then
      local pt = s.pts[1]
      local r = p.width / 2
      if p.glow then
        list[#list + 1] = {
          type = "circle", center = pt, radius = r + cfg.glowExtra / 2, action = "fill",
          fillColor = withAlpha(cfg.glowColor, cfg.glowColor.alpha * a),
        }
      end
      list[#list + 1] = {
        type = "circle", center = pt, radius = r, action = "fill",
        fillColor = withAlpha(p.color, p.alpha * a),
      }
    else
      local coords = s.smooth and smoothCoords(s.pts) or s.pts
      if p.glow then
        list[#list + 1] = {
          type = "segments", coordinates = coords, action = "stroke", closed = false,
          strokeColor = withAlpha(cfg.glowColor, cfg.glowColor.alpha * a),
          strokeWidth = p.width + cfg.glowExtra, strokeCapStyle = "round", strokeJoinStyle = "round",
        }
      end
      list[#list + 1] = {
        type = "segments", coordinates = coords, action = "stroke", closed = false,
        strokeColor = withAlpha(p.color, p.alpha * a),
        strokeWidth = p.width, strokeCapStyle = "round", strokeJoinStyle = "round",
      }
    end
  end

  if (active or blueHolding) and cursor then
    perScreen[cursor.screenId] = perScreen[cursor.screenId] or {}
    local list = perScreen[cursor.screenId]
    local p = preset()
    list[#list + 1] = {
      type = "circle", center = { x = cursor.x, y = cursor.y }, radius = cfg.dotRadius,
      action = "strokeAndFill",
      fillColor = withAlpha(p.color, 0.85),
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

  local animating = false
  for _, s in ipairs(strokes) do
    if not (s.done and s.preset and s.preset.stay) then animating = true; break end
  end
  if not active and not blueHolding and not animating and renderTimer then
    renderTimer:stop()
    renderTimer = nil
  end
end

local function ensureTimer()
  if not renderTimer then
    renderTimer = hs.timer.doEvery(1 / cfg.fps, render)
  end
end

local function rgb(c, a)
  return string.format(
    "rgba(%d,%d,%d,%.3f)",
    math.floor((c.red or c.white or 0) * 255 + 0.5),
    math.floor((c.green or c.white or 0) * 255 + 0.5),
    math.floor((c.blue or c.white or 0) * 255 + 0.5),
    a
  )
end

local function hudSVG()
  local n = #cfg.presets
  local sw, gap, pad, divW, h = 34, 10, 12, 18, 50
  local firstStay
  for i, p in ipairs(cfg.presets) do if p.stay then firstStay = i; break end end
  local w = pad * 2 + n * sw + (n - 1) * gap + (firstStay and divW or 0)
  local cy = h / 2
  hudSlots = {}
  local o = {}
  local function add(fmt, ...) o[#o + 1] = string.format(fmt, ...) end
  add('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d">', w, h, w, h)
  add('<rect x="0" y="0" width="%d" height="%d" rx="%g" fill="rgba(20,20,20,.65)"/>', w, h, h / 2)
  add('<rect x=".5" y=".5" width="%d" height="%d" rx="%g" fill="none" stroke="rgba(255,255,255,.16)"/>', w - 1, h - 1, (h - 1) / 2)
  local x = pad
  for i, p in ipairs(cfg.presets) do
    if i == firstStay then
      add('<line x1="%g" y1="12" x2="%g" y2="%d" stroke="rgba(255,255,255,.25)" stroke-width="1"/>', x + divW / 2, x + divW / 2, h - 12)
      x = x + divW
    end
    local cx = x + sw / 2
    hudSlots[#hudSlots + 1] = { x1 = x, x2 = x + sw, index = i }
    if i == presetIndex then
      add('<circle cx="%g" cy="%g" r="%g" fill="rgba(255,255,255,.20)" stroke="rgba(255,255,255,.30)"/>', cx, cy, sw / 2)
    end
    local col = rgb(p.color, 1)
    if p.kind == "arrow" then
      add('<line x1="%g" y1="%g" x2="%g" y2="%g" stroke="%s" stroke-width="2.5" stroke-linecap="round"/>', cx - 9, cy + 9, cx + 9, cy - 9, col)
      add('<polygon points="%g,%g %g,%g %g,%g" fill="%s"/>', cx + 10, cy - 10, cx + 1, cy - 8, cx + 8, cy - 1, col)
    elseif p.kind == "ellipse" then
      add('<circle cx="%g" cy="%g" r="9" fill="none" stroke="%s" stroke-width="2"/>', cx, cy, col)
    else
      add('<circle cx="%g" cy="%g" r="%g" fill="%s"/>', cx, cy, math.min(11, 4 + p.width * 0.5), rgb(p.color, math.max(p.alpha, 0.6)))
    end
    x = x + sw + gap
  end
  add("</svg>")
  return '<!doctype html><html><head><meta charset="utf-8"><style>html,body{margin:0;padding:0;background:transparent;overflow:hidden}svg{display:block}</style></head><body>'
    .. table.concat(o) .. "</body></html>", w, h
end

local function parkFrame()
  local f = hs.screen.primaryScreen():fullFrame()
  return { x = f.x + f.w - 1, y = f.y + f.h - 1, w = 1, h = 1 }
end

local function ensureHud()
  if hud then return hud end
  hud = hs.webview.new(parkFrame(), { developerExtrasEnabled = false })
  hud:windowStyle({ "borderless", "nonactivating" })
  hud:transparent(true)
  hud:shadow(false)
  hud:allowTextEntry(false)
  hud:level(hs.drawing.windowLevels.screenSaver)
  hud:behaviorAsLabels({ "canJoinAllSpaces", "stationary", "ignoresCycle", "fullScreenAuxiliary" })
  hud:windowTitle("Draw Tools")
  hud:alpha(0)
  hud:html('<html><body style="background:transparent"></body></html>')
  hud:show()
  return hud
end

local function showHud()
  local scr = (cursor and hs.screen.find(cursor.screenId)) or hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local html, w, h = hudSVG()
  local f = scr:frame()
  local frame = { x = f.x + (f.w - w) / 2, y = f.y + 10, w = w, h = h }
  hudFrame = frame
  local v = ensureHud()
  v:html(html)
  v:frame(frame)
  v:alpha(1)
end

local function hideHud()
  hudFrame = nil
  if hud then hud:alpha(0); hud:frame(parkFrame()) end
end

local function hudHit(pt)
  if not hudFrame or not hudSlots then return nil end
  if pt.x < hudFrame.x or pt.x > hudFrame.x + hudFrame.w or pt.y < hudFrame.y or pt.y > hudFrame.y + hudFrame.h then
    return nil
  end
  local lx = pt.x - hudFrame.x
  for _, slot in ipairs(hudSlots) do
    if lx >= slot.x1 - 5 and lx <= slot.x2 + 5 then return slot.index end
  end
  return nil
end

function M.clear()
  strokes = {}
  current = nil
  render()
end

function M.setPreset(i)
  local n = #cfg.presets
  local wasStay = preset().stay
  presetIndex = ((i - 1) % n) + 1
  if wasStay and not preset().stay then M.clear() end
  if active or blueHolding then showHud() end
  render()
end

function M.nextPreset() M.setPreset(presetIndex + 1) end
function M.prevPreset() M.setPreset(presetIndex - 1) end
function M.presetName() return preset().name end
function M.hasInk() return #strokes > 0 or current ~= nil end
function M.isBlueHolding() return blueHolding end
function M.isActive() return active or blueHolding end

local function onDial(e)
  local k = e:systemKey()
  if not k or not k.down then return k and (k.key == "SOUND_UP" or k.key == "SOUND_DOWN") or false end
  if k.key == "SOUND_UP" then M.nextPreset(); return true end
  if k.key == "SOUND_DOWN" then M.prevPreset(); return true end
  return false
end

local function onBluePoint(gx, gy)
  if not blueHolding then return end
  local sid, lx, ly = toLocal({ x = gx, y = gy })
  if not current or current.screenId ~= sid then
    if current then current.done = true; current.tEnd = now() end
    blueFiltX, blueFiltY = lx, ly
    cursor = { screenId = sid, x = lx, y = ly }
    current = { screenId = sid, pts = { { x = lx, y = ly } }, done = false, preset = preset(), smooth = true }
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
  if dialGraceTimer then dialGraceTimer:stop(); dialGraceTimer = nil end
  blueHolding = true
  current = nil
  blueFiltX, blueFiltY = nil, nil
  if not dialTap then
    dialTap = hs.eventtap.new({ hs.eventtap.event.types.systemDefined }, onDial)
    dialTap:start()
  end
  ensureTimer()
  local t = ensureBlueTracker()
  if t then pcall(function() t:setInput("START\n") end) end
  render()
end

function M.stopBlueHold()
  if not blueHolding then return end
  blueHolding = false
  if blueTask and blueTask:isRunning() then
    pcall(function() blueTask:setInput("STOP\n") end)
  end
  if dialGraceTimer then dialGraceTimer:stop(); dialGraceTimer = nil end
  dialGraceTimer = hs.timer.doAfter(0.75, function()
    dialGraceTimer = nil
    if not active and not blueHolding and dialTap then
      dialTap:stop()
      dialTap = nil
    end
  end)
  if current then current.done = true; current.tEnd = now(); current = nil end
  blueFiltX, blueFiltY = nil, nil
  cursor = nil
  hideHud()
  ensureTimer()
  render()
end

local function onMouse(e)
  local et = e:getType()
  local types = hs.eventtap.event.types
  local pt = e:location()
  local sid, lx, ly = toLocal(pt)
  if not cursor or cursor.screenId ~= sid then
    cursor = { screenId = sid, x = lx, y = ly }
    showHud()
  else
    cursor.x, cursor.y = lx, ly
  end
  if et == types.leftMouseDown then
    local hit = hudHit(pt)
    if hit then M.setPreset(hit); return true end
    current = { screenId = sid, pts = { { x = lx, y = ly } }, done = false, preset = preset() }
    strokes[#strokes + 1] = current
    render()
    return true
  elseif et == types.leftMouseDragged then
    if current then
      if current.screenId == sid then
        current.pts[#current.pts + 1] = { x = lx, y = ly }
      else
        current.done = true; current.tEnd = now()
        current = { screenId = sid, pts = { { x = lx, y = ly } }, done = false, preset = preset() }
        strokes[#strokes + 1] = current
      end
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
    if e:getKeyCode() == hs.keycodes.map.escape then
      M.stop()
      M.clear()
      return true
    end
    return false
  end)
  escTap:start()
  if not dialTap then
    dialTap = hs.eventtap.new({ types.systemDefined }, onDial)
    dialTap:start()
  end
  ensureTimer()
  showHud()
  render()
end

function M.stop()
  if not active then return end
  active = false
  if mouseTap then mouseTap:stop(); mouseTap = nil end
  if escTap then escTap:stop(); escTap = nil end
  if dialTap and not blueHolding then dialTap:stop(); dialTap = nil end
  if current then current.done = true; current.tEnd = now(); current = nil end
  cursor = nil
  hideHud()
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

  if toggleHK then toggleHK:delete(); toggleHK = nil end
  if prevHK then prevHK:delete(); prevHK = nil end
  if nextHK then nextHK:delete(); nextHK = nil end
  if cfg.toggleHotkey then
    toggleHK = hs.hotkey.bind(cfg.toggleHotkey[1], cfg.toggleHotkey[2], M.toggle)
  end
  if cfg.prevPresetHotkey then
    prevHK = hs.hotkey.bind(cfg.prevPresetHotkey[1], cfg.prevPresetHotkey[2], M.prevPreset)
  end
  if cfg.nextPresetHotkey then
    nextHK = hs.hotkey.bind(cfg.nextPresetHotkey[1], cfg.nextPresetHotkey[2], M.nextPreset)
  end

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
  if dialTap then dialTap:stop(); dialTap = nil end
  if dialGraceTimer then dialGraceTimer:stop(); dialGraceTimer = nil end
  if toggleHK then toggleHK:delete(); toggleHK = nil end
  if prevHK then prevHK:delete(); prevHK = nil end
  if nextHK then nextHK:delete(); nextHK = nil end
  if blueTask then pcall(function() blueTask:terminate() end); blueTask = nil end
  if hud then pcall(function() hud:delete() end); hud = nil end
  for _, c in pairs(canvases) do pcall(function() c:delete() end) end
  canvases = {}
end

return M
