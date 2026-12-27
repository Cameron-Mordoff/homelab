local lib
local weather, dirty, minute = nil, false, nil
local STALE = 7200                                    -- say how old the weather is after two hours

-- WMO weather codes
local SKY = {
  [0] = { 'Clear', '☀️' }, [1] = { 'Mostly clear', '🌤️' }, [2] = { 'Partly cloudy', '⛅' }, [3] = { 'Cloudy', '☁️' },
  [45] = { 'Fog', '🌫️' }, [48] = { 'Freezing fog', '🌫️' }, [51] = { 'Light drizzle', '🌦️' }, [53] = { 'Drizzle', '🌦️' },
  [55] = { 'Heavy drizzle', '🌧️' }, [56] = { 'Icy drizzle', '🌧️' }, [57] = { 'Icy drizzle', '🌧️' }, [61] = { 'Light rain', '🌦️' },
  [63] = { 'Rain', '🌧️' }, [65] = { 'Heavy rain', '🌧️' }, [66] = { 'Freezing rain', '🌧️' }, [67] = { 'Freezing rain', '🌧️' },
  [71] = { 'Light snow', '🌨️' }, [73] = { 'Snow', '🌨️' }, [75] = { 'Heavy snow', '❄️' }, [77] = { 'Snow grains', '🌨️' },
  [80] = { 'Light showers', '🌦️' }, [81] = { 'Showers', '🌧️' }, [82] = { 'Heavy showers', '🌧️' }, [85] = { 'Snow showers', '🌨️' },
  [86] = { 'Snow showers', '❄️' }, [95] = { 'Thunderstorm', '⛈️' }, [96] = { 'Hail storm', '⛈️' }, [99] = { 'Hail storm', '⛈️' } }

function Initialize()
  lib = dofile(SKIN:GetVariable('@') .. 'lib.lua')
end

function GotWeather()
  local data = lib.json('Weather')
  if data and data.current and data.hourly and data.daily then weather, dirty = data, true end
end

local function degrees(v) return string.format('%.0f°', v) end

local function drawWeather()
  local now, hourly, daily = weather.current, weather.hourly, weather.daily
  local sky = SKY[now.weather_code] or { 'Unknown', '' }
  local night = now.is_day == 0 and now.weather_code <= 1
  lib.set('Sky', { Text = night and '🌙' or sky[2] })
  lib.set('Temp', { Text = degrees(now.temperature_2m) })
  lib.set('Condition', { Text = sky[1] })
  lib.set('Feels', { Text = os.time() - now.time > STALE and 'as of ' .. lib.clock(now.time) or 'Feels like ' .. degrees(now.apparent_temperature) })
  lib.set('Today', { Text = 'Today ' .. degrees(daily.temperature_2m_max[1]) .. ' / ' .. degrees(daily.temperature_2m_min[1]) })
  lib.set('Tomorrow', { Text = 'Tomorrow ' .. degrees(daily.temperature_2m_max[2]) .. ' / ' .. degrees(daily.temperature_2m_min[2]) })

  -- Temperature: the axis starts at the nearest ten below, so it is a line without a fill
  local temps, first = hourly.temperature_2m, hourly.time[1]
  local n = #temps
  local low, high = math.floor(math.min(unpack(temps)) / 10) * 10, math.ceil(math.max(unpack(temps)) / 10) * 10
  if high - low < 20 then high = low + 20 end
  local scaled = {}
  for i, v in ipairs(temps) do scaled[i] = v - low end
  local line, points = lib.path(scaled, n, 330, 60, high - low)
  local span = (n - 1) * 3600
  local function x(t) return math.min(math.max((t - first) / span, 0), 1) * 330 end
  local shades, sun = {}, nil
  for d = 0, #daily.sunset do                         -- nights: from a sunset to the next sunrise
    local from, to = daily.sunset[d] or first, daily.sunrise[d + 1]
    if to and x(to) > x(from) then shades[#shades + 1] = { x(from), x(to) } end
    if not to and from < first + span and x(from) < 330 then shades[#shades + 1] = { x(from), 330 } end
  end
  for i = 1, 3 do
    for _, e in ipairs({ { daily.sunrise[i], 'Sunrise ' }, { daily.sunset[i], 'Sunset ' } }) do
      if e[1] and e[1] > os.time() and not sun then sun = e[2] .. lib.clock(e[1]) end
    end
  end
  local function shade(s)
    return s and string.format('Rectangle %.1f,0,%.1f,60 | Fill Color 255,255,255,13 | StrokeWidth 0', s[1], s[2] - s[1]) or 'Rectangle 0,0,0,0 | StrokeWidth 0'
  end
  lib.set('Sun', { Text = sun or '' })
  lib.set('ScaleTop', { Text = degrees(high) })
  lib.set('ScaleLow', { Text = degrees(low) })
  lib.set('TempChart', { Line = line, Shape = shade(shades[1]), Shape2 = shade(shades[2]),
    Shape6 = 'Ellipse ' .. points[1] .. ',5 | Fill Color ' .. SKIN:GetVariable('Second') .. ' | StrokeWidth 2 | Stroke Color ' .. SKIN:GetVariable('Surface'),
    ToolTipText = string.format('Between %s and %s. The shaded part is night', degrees(math.min(unpack(temps))), degrees(math.max(unpack(temps)))) })
  lib.show('TempChart', true)

  local tick = 0                                      -- midnight, 6 AM, noon and 6 PM
  for i, t in ipairs(hourly.time) do
    if tonumber(os.date('%H', t)) % 6 == 0 and tick < 4 then
      lib.set('T' .. tick, { Text = (os.date('%I %p', t):gsub('^0', '')), X = 50 + math.min(math.max(x(t), 12), 318) })
      tick = tick + 1
    end
  end
  for i = tick, 3 do lib.set('T' .. i, { Text = '' }) end

  -- Rain: one column an hour
  local top, at, bars, slot, known = 0, nil, {}, 330 / n, false
  for i, p in ipairs(hourly.precipitation_probability) do
    known, p = known or p ~= false, p or 0
    if p > top then top, at = p, hourly.time[i] end
    local h = p / 100 * 26
    bars['Shape' .. i + 1] = p > 0 and string.format('Rectangle %.1f,%.1f,%.1f,%.1f | Fill Color %s | StrokeWidth 0',
      (i - 1) * slot, 27.5 - h, slot - 2, h, SKIN:GetVariable('Accent')) or 'Rectangle 0,0,0,0 | StrokeWidth 0'
  end
  lib.set('RainChart', bars)
  lib.set('RainText', { Text = not known and 'No data' or top < 5 and 'No rain expected' or string.format('Up to %d%%, around %s', top, lib.clock(at)) })
end

function Update()
  local t = os.date('%I:%M'):gsub('^0', '')
  if t ~= minute then
    minute = t
    lib.set('Time', { Text = t })
    lib.set('AmPm', { Text = os.date('%p') })
    lib.set('Day', { Text = os.date('%A') })
    lib.set('Date', { Text = os.date('%B ') .. tonumber(os.date('%d')) })
    dirty = true
  end
  if dirty and weather then drawWeather() end
  dirty = false
  return 0
end
