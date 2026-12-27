local lib
local CW, CH = 330, 90                                -- chart size
local BEFORE, AFTER = 2 * 3600, 22 * 3600             -- the part of the tide on the chart
local OLD = 3 * 3600                                  -- wind and swell older than this are not shown
local curve, ends, sea, air, dirty, minute = nil, nil, nil, nil, true, nil
local asked = 0

function Initialize()
  lib = dofile(SKIN:GetVariable('@') .. 'lib.lua')
end

-- NOAA answers in UTC as "2026-12-27 18:57". os.time() only knows local time, so count the days.
local function utc(text)
  local y, m, d, h, min = text:match('(%d+)-(%d+)-(%d+) (%d+):(%d+)')
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if m <= 2 then y, m = y - 1, m + 12 end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400) + math.floor((153 * (m - 3) + 2) / 5) + d - 719469
  return days * 86400 + h * 3600 + min * 60
end

local function ask()
  asked = os.time()
  local base = 'https://api.tidesandcurrents.noaa.gov/api/prod/datagetter?product=predictions&datum=MLLW&time_zone=gmt&units=english&format=json&station='
    .. SKIN:GetVariable('TideStation') .. '&begin_date=' .. os.date('!%Y%m%d', asked - 10 * 3600) .. os.date('!%%20%H:%M', asked - 10 * 3600) .. '&range=48&interval='
  for measure, interval in pairs({ Curve = '15', Ends = 'hilo' }) do
    SKIN:Bang('!SetOption', measure, 'URL', base .. interval)
    SKIN:Bang('!EnableMeasure', measure)
    SKIN:Bang('!UpdateMeasure', measure)
    SKIN:Bang('!CommandMeasure', measure, 'Update')
  end
end

local function predictions(measure)
  local data = lib.json(measure)
  if not (data and data.predictions) then return nil end
  local out = {}
  for _, p in ipairs(data.predictions) do out[#out + 1] = { at = utc(p.t), v = tonumber(p.v), type = p.type } end
  dirty = true
  return #out > 1 and out or nil
end

function GotCurve() curve = predictions('Curve') or curve end
function GotEnds() ends = predictions('Ends') or ends end
function GotSea()
  local d = lib.json('Sea')
  if d and d.current then sea, dirty = d.current, true end
end
function GotAir()
  local d = lib.json('Air')
  if d and d.current and d.daily then air, dirty = d, true end
end

local function feet(v)
  v = math.floor(v * 10 + 0.5) / 10
  return (v < 0 and '−' or '') .. string.format('%.1f', math.abs(v)) .. ' ft'
end

local COMPASS = { 'N', 'NNE', 'NE', 'ENE', 'E', 'ESE', 'SE', 'SSE', 'S', 'SSW', 'SW', 'WSW', 'W', 'WNW', 'NW', 'NNW' }
local function from(degrees) return COMPASS[math.floor(degrees / 22.5 + 0.5) % 16 + 1] end

local function heightAt(t)
  for i = 2, #curve do
    local a, b = curve[i - 1], curve[i]
    if t >= a.at and t <= b.at then return a.v + (b.v - a.v) * (t - a.at) / (b.at - a.at) end
  end
end

local function drawTide(now)
  local height = curve and ends and heightAt(now)
  local future = {}
  for _, e in ipairs(ends or {}) do if e.at > now then future[#future + 1] = e end end
  if not height or #future < 2 then
    lib.show('Chart', false)
    for _, m in ipairs({ 'Height', 'Until', 'Next1', 'Next2', 'Fastest', 'ScaleTop', 'ScaleLow', 'T0', 'T1', 'T2', 'T3', 'E0', 'E1', 'E2', 'E3', 'E4' }) do lib.set(m, { Text = '' }) end
    lib.set('Going', { Text = asked > 0 and now - asked < 30 and 'Getting the tides' or 'No tide data', X = 20 })
    return
  end
  local first, second = future[1], future[2]
  local kind = { H = 'High ', L = 'Low ' }
  lib.set('Height', { Text = feet(height) })
  lib.set('Going', { Text = first.type == 'H' and 'Rising' or 'Falling', X = 124 })
  lib.set('Until', { Text = 'until ' .. lib.clock(first.at) })
  lib.set('Next1', { Text = kind[first.type] .. feet(first.v) .. ' at ' .. lib.clock(first.at) })
  lib.set('Next2', { Text = kind[second.type] .. feet(second.v) .. ' at ' .. lib.clock(second.at) })

  local start, stop = now - BEFORE, now + AFTER
  local seen, low, high = {}, math.huge, -math.huge
  for _, p in ipairs(curve) do
    if p.at >= start and p.at <= stop then
      seen[#seen + 1] = p
      low, high = math.min(low, p.v), math.max(high, p.v)
    end
  end
  low, high = math.floor(low - 0.2), math.ceil(high + 0.9)                    -- room for the labels
  local function x(t) return math.min(math.max((t - start) / (stop - start), 0), 1) * CW end
  local function y(v) return CH - (v - low) / (high - low) * CH end
  local points = {}
  for i, p in ipairs(seen) do points[i] = string.format('%.1f,%.1f', x(p.at), y(p.v)) end
  local line = table.concat(points, ' | LineTo ')
  local nights = {}
  if air then
    for d = 0, #air.daily.sunset do
      local from_, to = air.daily.sunset[d] or start, air.daily.sunrise[d + 1] or stop
      if x(to) > x(from_) then nights[#nights + 1] = string.format('Rectangle %.1f,0,%.1f,%d | Fill Color 255,255,255,13 | StrokeWidth 0', x(from_), x(to) - x(from_), CH) end
    end
  end
  local none = 'Rectangle 0,0,0,0 | StrokeWidth 0'
  lib.set('Chart', { Line = line, Fill = string.format('%.1f,%d | LineTo %s | LineTo %.1f,%d | ClosePath 1', x(seen[1].at), CH, line, x(seen[#seen].at), CH),
    Shape = nights[1] or none, Shape2 = nights[2] or none,
    Shape7 = string.format('Line %.1f,0,%.1f,%d | StrokeWidth 1 | Stroke Color %s', x(now), x(now), CH, SKIN:GetVariable('Ink2')),
    Shape8 = string.format('Ellipse %.1f,%.1f,5 | Fill Color %s | StrokeWidth 2 | Stroke Color %s', x(now), y(height), SKIN:GetVariable('Ink'), SKIN:GetVariable('Surface')) })
  lib.show('Chart', true)
  lib.set('ScaleTop', { Text = high .. ' ft' })
  lib.set('ScaleLow', { Text = (low < 0 and '−' or '') .. math.abs(low) .. ' ft' })

  local n = 0
  for _, e in ipairs(ends) do
    if e.at > start and e.at < stop and n < 5 and math.abs(x(e.at) - x(now)) > 22 then
      lib.set('E' .. n, { Text = (feet(e.v):gsub(' ft', '')), X = 50 + math.min(math.max(x(e.at), 10), CW - 10), Y = 98 + y(e.v) - 17 })
      n = n + 1
    end
  end
  for i = n, 4 do lib.set('E' .. i, { Text = '' }) end
  local tick = 0                                      -- midnight, 6 AM, noon and 6 PM
  for t = math.ceil(start / 3600) * 3600, stop, 3600 do
    if tonumber(os.date('%H', t)) % 6 == 0 and tick < 4 then
      lib.set('T' .. tick, { Text = (os.date('%I %p', t):gsub('^0', '')), X = 50 + math.min(math.max(x(t), 12), CW - 12) })
      tick = tick + 1
    end
  end
  for i = tick, 3 do lib.set('T' .. i, { Text = '' }) end

  local best, at = 0, nil                             -- the steepest hour still to come
  for i = 3, #curve - 2 do
    local change = curve[i + 2].v - curve[i - 2].v
    if curve[i].at > now and curve[i].at < stop and math.abs(change) > math.abs(best) then best, at = change, curve[i].at end
  end
  lib.set('Fastest', { Text = at and string.format('Moves fastest around %s, %s %.1f ft an hour', lib.clock(at), best > 0 and 'rising' or 'falling', math.abs(best)) or '' })
end

local function drawTiles(now)
  local function tile(name, value, note) lib.set(name .. 'Value', { Text = value or '–' }) lib.set(name .. 'Note', { Text = note or '' }) end
  if air and now - air.current.time < OLD then
    tile('Wind', string.format('%.0f mph', air.current.wind_speed_10m), from(air.current.wind_direction_10m) .. string.format(', gusts %.0f', air.current.wind_gusts_10m))
  else tile('Wind') end
  local fresh = sea and now - sea.time < OLD
  if fresh and sea.swell_wave_height then
    tile('Swell', feet(sea.swell_wave_height), from(sea.swell_wave_direction or 0) .. string.format(', %.0f s', sea.swell_wave_period or 0))
  else tile('Swell') end
  tile('Water', fresh and sea.sea_surface_temperature and string.format('%.0f°F', sea.sea_surface_temperature), fresh and 'at the surface')
  -- Days since a known new moon, in moon months. Good to within half a day
  local phase = ((now - 947182440) / 86400 / 29.530588853) % 1
  tile('Moon', string.format('%.0f%%', (1 - math.cos(2 * math.pi * phase)) * 50),
    (phase < 0.02 or phase > 0.98) and 'New' or phase < 0.48 and 'Waxing' or phase <= 0.52 and 'Full' or 'Waning')
end

function Update()
  local now = os.time()
  local enough = curve and ends and curve[#curve].at > now + AFTER
  if now - asked > (enough and 21600 or 60) then ask() end
  local m = math.floor(now / 60)
  if dirty or m ~= minute then
    dirty, minute = false, m
    drawTide(now)
    drawTiles(now)
  end
  return 0
end
