local lib
local SLOTS = 4                                       -- streams shown
local STALE = 120                                     -- seconds without news from the server
local streams, past, status, started, dirty = {}, {}, nil, os.time(), true

function Initialize()
  lib = dofile(SKIN:GetVariable('@') .. 'lib.lua')
end

function GotPoster()
  lib.gotPoster()
  dirty = true
end

function GotLive()
  local data = lib.json('Live')
  local s = lib.rows(data, 1)[1]
  if not s then return end
  status, streams, dirty = s, {}, true
  for _, r in ipairs(lib.rows(data, 2)) do
    if r.time == s.time then streams[#streams + 1] = r end
  end
  table.sort(streams, function(a, b) return tonumber(a.slot) < tonumber(b.slot) end)
end

function GotPast()
  local data = lib.json('Past')
  if data then past, dirty = lib.rows(data, 1), true end
end

-- ---------------------------------------------------------------- drawing
local METHOD = { ['direct play'] = 'Direct play', copy = 'Direct stream', transcode = 'Transcoding' }
local STATE = { paused = 'Paused', buffering = 'Buffering' }
local ROW = { Blank = 0, Poster = 0, Title = -3, Sub = 18, Who = 36, Bar = 60, State = 73, Left = 73 }

-- Hidden rows still count for the window's height, so they wait at the top
local function place(i, visible)
  for part, y in pairs(ROW) do lib.set('S' .. i .. part, { Y = visible and 52 + 104 * i + y or 0 }) end
  lib.showGroup('Slot' .. i, visible)
end

local function position(s)
  local extra = s.state == 'playing' and math.min(math.max(os.time() - s.time, 0), STALE) or 0
  return math.min(s.position + extra, s.length)
end

local function progress(i, s)
  if s.length <= 0 then
    lib.set('S' .. i .. 'Left', { Text = '' })
    lib.bar('S' .. i .. 'Bar', 0, 286, 0)
    return
  end
  local at = position(s)
  lib.set('S' .. i .. 'Left', { Text = lib.span(s.length - at) .. ' left' })
  lib.bar('S' .. i .. 'Bar', at / s.length, 286, 0)
end

local function draw()
  local stale = os.time() - (status and status.time or started) > STALE
  local waiting = not status and not stale
  local down = status and not stale and status.ok == 0
  local n = (stale or waiting or down) and 0 or #streams
  local shown = math.min(n, SLOTS)

  for i = 0, SLOTS - 1 do
    local s = i < shown and streams[i + 1]
    place(i, s and true or false)
    if s then
      local poster = lib.poster(s.poster)
      if poster then lib.set('S' .. i .. 'Poster', { ImageName = poster }) end
      lib.show('S' .. i .. 'Poster', poster)
      lib.set('S' .. i .. 'Title', { Text = s.title })
      lib.set('S' .. i .. 'Sub', { Text = s.subtitle })
      lib.set('S' .. i .. 'Who', { Text = s.who .. ' on ' .. s.device })
      lib.set('S' .. i .. 'State', { Text = STATE[s.state] or METHOD[s.method] or 'Playing' })
      progress(i, s)
    end
  end
  lib.show('More', n > SLOTS)
  lib.set('More', { Text = 'and ' .. (n - SLOTS) .. ' more', Y = n > SLOTS and 52 + 104 * SLOTS or 0 })
  lib.set('HeadNote', { Text = n > 0 and string.format('%d %s · %.0f Mbps', n, n == 1 and 'stream' or 'streams', status.kbps / 1000) or '' })

  local idle = n == 0 and not (stale or waiting or down) and #past > 0
  lib.show('IdleText', n == 0)
  lib.set('IdleText', { Text = waiting and 'Connecting' or down and 'Tautulli is not answering'
    or stale and (status and 'No news from Andromeda since ' .. os.date('%H:%M', status.time) or 'No news from Andromeda') or 'Nothing playing' })
  lib.showGroup('Idle', idle)
  lib.set('IdleLabel', { Y = idle and 78 or 0 })
  for i = 0, 2 do
    local p = past[i + 1]
    lib.set('P' .. i .. 'What', { Y = idle and 100 + 22 * i or 0 })
    lib.set('P' .. i .. 'Who', { Y = idle and 100 + 22 * i or 0 })
    lib.set('P' .. i .. 'What', { Text = p and p.what or '' })
    lib.set('P' .. i .. 'Who', { Text = p and p.who .. ' · ' .. lib.span(os.time() - p.time) .. ' ago' or '' })
  end

  local h = shown > 0 and 52 + shown * 104 + 6 + (n > SLOTS and 22 or 0) or idle and 182 or 90
  lib.set('Card', { Shape = string.format('Rectangle 0.5,0.5,399,%d,14 | Fill Color %s | StrokeWidth 1 | Stroke Color %s',
    h - 1, SKIN:GetVariable('Surface'), SKIN:GetVariable('Border')) })
end

local ticks = 0
function Update()
  ticks = ticks + 1
  if dirty or ticks % 10 == 0 then
    dirty = false
    draw()
  end
  return 0
end
