local lib
local ROWS = 7
local STALE = 3600                                    -- the server looks every 20 minutes
local items, seen, answered, started, dirty = {}, nil, nil, os.time(), true
local ROW = { Blank = 0, Poster = 0, Title = 10, Detail = 30, When = 11, Date = 30 }

function Initialize()
  lib = dofile(SKIN:GetVariable('@') .. 'lib.lua')
end

function GotNext()
  local data = lib.json('Next')
  if not (data and data.results) then return end
  local rows, latest = lib.rows(data, 1), 0
  for _, r in ipairs(rows) do latest = math.max(latest, r.time) end
  answered, dirty = os.time(), true
  if latest == 0 then return end
  items, seen = {}, latest
  for _, r in ipairs(rows) do if r.time == latest then items[#items + 1] = r end end
  table.sort(items, function(a, b) return tonumber(a.slot) < tonumber(b.slot) end)
end

function GotPoster()
  lib.gotPoster()
  dirty = true
end

-- Episodes have a real air time. Movie dates are whole days, stored as midnight UTC.
local function when(item)
  if item.at == 0 then return '', '' end
  local t, today = os.date(item.kind == 'movie' and '!*t' or '*t', item.at), os.date('*t')
  local noon = function(d) return os.time({ year = d.year, month = d.month, day = d.day, hour = 12 }) end
  local days = math.floor((noon(t) - noon(today)) / 86400 + 0.5)
  local date = os.date('%a, %b ', noon(t)) .. t.day
  if item.kind == 'tv' and days < 7 then date = os.date('%a ', item.at) .. lib.clock(item.at) end
  if t.year ~= today.year and days > 180 then date = os.date('%b ', noon(t)) .. t.day .. ', ' .. t.year end
  if item.kind == 'tv' and item.at <= os.time() then return 'Now', date end
  if days <= 0 then return item.kind == 'tv' and t.hour >= 17 and 'Tonight' or 'Today', date end
  if days == 1 then return 'Tomorrow', date end
  if days <= 60 then return 'in ' .. days .. ' days', date end
  return string.format('in %.0f months', days / 30.4), date
end

local function draw()
  local n = math.min(#items, ROWS)
  for i = 0, ROWS - 1 do
    local item = i < n and items[i + 1]
    -- Hidden rows still count for the window's height, so they wait at the top
    for part, y in pairs(ROW) do lib.set('U' .. i .. part, { Y = item and 52 + 70 * i + y or 0 }) end
    lib.showGroup('Row' .. i, item and true or false)
    if item then
      local poster = lib.poster(item.poster)
      if poster then lib.set('U' .. i .. 'Poster', { ImageName = poster }) end
      lib.show('U' .. i .. 'Poster', poster)
      local countdown, date = when(item)
      lib.set('U' .. i .. 'Title', { Text = item.title, ToolTipText = item.title })
      lib.set('U' .. i .. 'Detail', { Text = item.detail })
      lib.set('U' .. i .. 'When', { Text = countdown })
      lib.set('U' .. i .. 'Date', { Text = date })
    end
  end
  lib.show('Empty', n == 0)
  local waiting = not answered and os.time() - started < 60
  lib.set('Empty', { Text = waiting and 'Connecting' or answered and 'Nothing scheduled' or 'No news from Andromeda' })
  lib.set('HeadNote', { Text = seen and os.time() - seen > STALE and 'as of ' .. lib.clock(seen) or '' })
  local h = n > 0 and 52 + 70 * n + 8 or 90
  lib.set('Card', { Shape = string.format('Rectangle 0.5,0.5,399,%d,14 | Fill Color %s | StrokeWidth 1 | Stroke Color %s',
    h - 1, SKIN:GetVariable('Surface'), SKIN:GetVariable('Border')) })
end

local ticks = 0
function Update()
  ticks = ticks + 1
  if dirty or ticks % 30 == 0 then dirty = false draw() end
  return 0
end
