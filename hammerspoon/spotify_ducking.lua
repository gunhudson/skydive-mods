-- spotify_ducking.lua: Gentle Spotify volume ducking while Skydive Voice Companion speaks.
--
-- Listens on `hammerspoon://skydive-duck?on=1&factor=0.75&ttl=25` (sent automatically by
-- `api/server.py` whenever Hammerspoon is running).
--
-- Features:
--   - Dips Spotify volume gently (default 75% of current volume, never muted).
--   - Smoothly ramps volume down and back up.
--   - Never unpauses or starts paused Spotify playback.
--   - Respects manual volume changes if you adjust Spotify while it is ducked.
--   - Auto-restores after `ttl` seconds if the companion crashes mid-sentence.

local M = {}

if _G.__skydive_spotify_ducking then
  local old = _G.__skydive_spotify_ducking
  if old.leaseTimer then pcall(function() old.leaseTimer:stop() end) end
  if old.releaseTimer then pcall(function() old.releaseTimer:stop() end) end
  if old.safetyTimer then pcall(function() old.safetyTimer:stop() end) end
end
_G.__skydive_spotify_ducking = M

M.enabled = true

local FADE_DOWN = 0.18
local FADE_UP = 0.35

local duck = {
  active = false,
  restoreVol = nil,
  target = nil,
  lastWritten = nil,
}

local rampGen = 0
local ramp = { busy = false, final = nil, cur = nil }
local activeLease = false

local function spotifyApp()
  return hs.application.get("com.spotify.client")
end

local function spotifyCmd(cmd)
  local ok, r = hs.osascript.applescript(
    'with timeout of 1 seconds\ntell application "Spotify" to ' .. cmd .. "\nend timeout"
  )
  return ok and r or nil
end

local function rampSpotify(from, to, duration, steps, done)
  rampGen = rampGen + 1
  local gen = rampGen
  local i = 0
  ramp.busy = true
  ramp.final = to
  ramp.cur = from

  if from == to or steps <= 1 then
    ramp.cur = to
    duck.lastWritten = to
    spotifyCmd("set sound volume to " .. to)
    ramp.busy = false
    if done then done() end
    return
  end

  local function step()
    if gen ~= rampGen then return end
    i = i + 1
    local v = math.floor(from + (to - from) * i / steps + 0.5)
    ramp.cur = v
    duck.lastWritten = v
    spotifyCmd("set sound volume to " .. v)
    if i < steps then
      hs.timer.doAfter(duration / steps, step)
    else
      ramp.busy = false
      if done then done() end
    end
  end
  step()
end

local function applyDuck(factor)
  if factor and not duck.active then
    if not M.enabled or not spotifyApp() then return end
    if spotifyCmd("get player state as text") ~= "playing" then return end

    local vol, cur
    if ramp.busy and ramp.final then
      vol = ramp.final
      cur = ramp.cur or vol
    else
      vol = tonumber(spotifyCmd("get sound volume")) or 0
      cur = vol
    end
    if vol <= 0 then return end

    duck.restoreVol = vol
    duck.active = true
    local target = math.max(1, math.floor(vol * factor + 0.5))
    duck.target = target
    rampSpotify(cur, target, FADE_DOWN, 2)

    if M.safetyTimer then M.safetyTimer:stop() end
    M.safetyTimer = hs.timer.doAfter(600, function()
      activeLease = false
      applyDuck(nil)
    end)
  elseif (not factor) and duck.active then
    if M.safetyTimer then
      M.safetyTimer:stop()
      M.safetyTimer = nil
    end
    if duck.restoreVol and spotifyApp() then
      local want = duck.restoreVol
      local cur = tonumber(spotifyCmd("get sound volume"))
      -- Respect manual slider adjustment while ducked (tolerance 4 covers Spotify rounding).
      if not (cur and duck.lastWritten and math.abs(cur - duck.lastWritten) > 4) then
        local from = ramp.busy and ramp.cur or duck.target or want
        -- Spotify AppleScript volume lands 1 step low; add +1 on final write.
        -- Never trigger playback if Spotify was paused mid-duck.
        local st = spotifyCmd("get player state as text")
        if st == "playing" then
          rampSpotify(from, math.min(100, want + 1), FADE_UP, 2)
        else
          rampSpotify(math.min(100, want + 1), math.min(100, want + 1), 0, 1)
        end
      end
    end
    duck.active = false
    duck.restoreVol = nil
    duck.target = nil
    duck.lastWritten = nil
  end
end

local function finiteNumber(val, fallback)
  local n = tonumber(val)
  if not n or n ~= n or n == math.huge or n == -math.huge then
    return fallback
  end
  return n
end

function M.handle(on, factor, ttl)
  local wantOn = (on == true or on == 1 or on == "1" or on == "true")
  local ttlSec = math.max(2, math.min(45, finiteNumber(ttl, 25)))
  local fac = math.max(0.15, math.min(0.85, finiteNumber(factor, 0.75)))

  if M.leaseTimer then M.leaseTimer:stop(); M.leaseTimer = nil end
  if M.releaseTimer then M.releaseTimer:stop(); M.releaseTimer = nil end

  if wantOn then
    activeLease = true
    applyDuck(fac)
    M.leaseTimer = hs.timer.doAfter(ttlSec, function()
      M.leaseTimer = nil
      if activeLease then
        activeLease = false
        applyDuck(nil)
      end
    end)
  else
    activeLease = false
    -- Brief 0.35s grace so back-to-back queued sentences never bounce Spotify between chunks.
    M.releaseTimer = hs.timer.doAfter(0.35, function()
      M.releaseTimer = nil
      if not activeLease then
        applyDuck(nil)
      end
    end)
  end
end

_G.__skydiveDuck = M.handle

hs.urlevent.bind("skydive-duck", function(_, params)
  M.handle(params and params.on, params and params.factor, params and params.ttl)
end)

return M
