-- Shared helpers for the Homelab widgets.
local M = {}

function M.set(meter, options)
  for name, value in pairs(options) do SKIN:Bang('!SetOption', meter, name, tostring(value)) end
end

function M.show(meter, visible) SKIN:Bang(visible and '!ShowMeter' or '!HideMeter', meter) end
function M.showGroup(group, visible) SKIN:Bang(visible and '!ShowMeterGroup' or '!HideMeterGroup', group) end

-- ---------------------------------------------------------------- numbers
function M.disk(bytes)                       -- decimal, like the drives are sold
  if bytes >= 1e12 then return (string.format('%.1f', bytes / 1e12):gsub('%.0$', '')) .. ' TB' end
  return string.format('%.0f GB', bytes / 1e9)
end

function M.mbps(bytesPerSecond)
  local v = bytesPerSecond * 8 / 1e6
  return string.format(v >= 10 and '%.0f' or v >= 1 and '%.1f' or '%.2f', v) .. ' Mbps'
end

function M.span(seconds)
  if seconds < 90 then return '1 min' end
  if seconds < 5400 then return string.format('%.0f min', seconds / 60) end
  if seconds < 172800 then return string.format('%.0f h', seconds / 3600) end
  return string.format('%.0f days', seconds / 86400)
end

function M.niceMax(value, steps)
  for _, s in ipairs(steps) do if value <= s then return s end end
  return steps[#steps]
end

-- 5 PM, or 5:30 PM
function M.clock(at)
  return (os.date('%I:%M %p', at):gsub('^0', ''):gsub(':00', ''))
end

-- ---------------------------------------------------------------- drawing
-- Path for a line, newest value at the right edge. slots = how many fit across.
function M.path(values, slots, w, h, max)
  local n, points = #values, {}
  for i = 1, n do
    local x = w - (n - i) * w / (slots - 1)
    local y = h - 1 - math.min(math.max(values[i] / max, 0), 1) * (h - 3)
    points[i] = string.format('%.1f,%.1f', x, y)
  end
  if n < 2 then return nil end
  return table.concat(points, ' | LineTo '), points
end

function M.area(meter, values, slots, w, h, max, dot)
  local line, points = M.path(values, slots, w, h, max)
  if not line then return end
  local left, right = points[1]:match('^[^,]+'), points[#points]:match('^[^,]+')
  M.show(meter, true)
  M.set(meter, {
    Line = line,
    Fill = string.format('%s,%d | LineTo %s | LineTo %s,%d | ClosePath 1', left, h, line, right, h),
    Shape4 = dot and ('Ellipse ' .. points[#points] .. ',5 | Fill Color ' .. SKIN:GetVariable('Accent')
      .. ' | StrokeWidth 2 | Stroke Color ' .. SKIN:GetVariable('Surface')) or 'Ellipse 0,0,0',
  })
end

function M.bar(meter, share, w, level)
  share = math.min(math.max(share, 0), 1)
  local colour = SKIN:GetVariable(level == 2 and 'Bad' or level == 1 and 'Warn' or 'Accent')
  M.set(meter, { Shape2 = string.format('Rectangle 0,0,%.1f,8,4 | Fill Color %s | StrokeWidth 0',
    share > 0 and math.max(8, share * w) or 0, colour) })
end

-- ---------------------------------------------------------------- JSON
local ESC = { b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }

local function utf8(c)
  if c < 0x80 then return string.char(c) end
  if c < 0x800 then return string.char(0xC0 + math.floor(c / 64), 0x80 + c % 64) end
  if c < 0x10000 then
    return string.char(0xE0 + math.floor(c / 4096), 0x80 + math.floor(c / 64) % 64, 0x80 + c % 64)
  end
  return string.char(0xF0 + math.floor(c / 262144), 0x80 + math.floor(c / 4096) % 64,
    0x80 + math.floor(c / 64) % 64, 0x80 + c % 64)
end

local function decode(s)
  local pos, value = 1, nil
  local function peek()
    pos = s:find('%S', pos) or #s + 1
    return s:sub(pos, pos)
  end
  local function text()
    local out = {}
    pos = pos + 1
    while true do
      local i = s:find('["\\]', pos) or error('unfinished text')
      out[#out + 1] = s:sub(pos, i - 1)
      if s:sub(i, i) == '"' then pos = i + 1 return table.concat(out) end
      local c = s:sub(i + 1, i + 1)
      pos = i + 2
      if c == 'u' then
        local code = tonumber(s:sub(pos, pos + 3), 16)
        pos = pos + 4
        if code >= 0xD800 and code < 0xDC00 and s:sub(pos, pos + 1) == '\\u' then
          code = 0x10000 + (code - 0xD800) * 1024 + tonumber(s:sub(pos + 2, pos + 5), 16) - 0xDC00
          pos = pos + 6
        end
        out[#out + 1] = utf8(code)
      else
        out[#out + 1] = ESC[c] or c
      end
    end
  end
  local function list(close, item)
    local out = {}
    pos = pos + 1
    if peek() == close then pos = pos + 1 return out end
    while true do
      item(out)
      local c = peek()
      pos = pos + 1
      if c == close then return out end
      if c ~= ',' then error('unexpected ' .. c) end
    end
  end
  value = function()
    local c = peek()
    if c == '"' then return text() end
    if c == '[' then return list(']', function(out) out[#out + 1] = value() end) end
    if c == '{' then
      return list('}', function(out)
        peek()
        local key = text()
        peek()
        pos = pos + 1
        out[key] = value()
      end)
    end
    local word = s:match('^[%w%.%+%-]+', pos) or error('unexpected ' .. c)
    pos = pos + #word
    if word == 'true' then return true elseif word == 'false' then return false elseif word == 'null' then return false end
    return tonumber(word)
  end
  return value()
end

-- The JSON a WebParser measure downloaded, or nil.
function M.json(measure)
  local ok, data = pcall(decode, SKIN:GetMeasure(measure):GetStringValue())
  return ok and type(data) == 'table' and data or nil
end

-- InfluxDB answer number i as a list of rows, tags included.
function M.rows(data, i)
  local out, result = {}, data and data.results and data.results[i]
  for _, series in ipairs(result and result.series or {}) do
    for _, v in ipairs(series.values) do
      local row = {}
      for k, tag in pairs(series.tags or {}) do row[k] = tag end
      for c, name in ipairs(series.columns) do row[name] = v[c] end
      out[#out + 1] = row
    end
  end
  return out
end

-- ---------------------------------------------------------------- pictures
local B64 = {}
for i = 1, 64 do B64[('ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'):byte(i)] = i - 1 end

function M.unbase64(s)
  local out = {}
  for i = 1, #s - 3, 4 do
    local a, b, c, d = s:byte(i, i + 3)
    local n = B64[a] * 262144 + B64[b] * 4096 + (B64[c] or 0) * 64 + (B64[d] or 0)
    local bytes = string.char(math.floor(n / 65536), math.floor(n / 256) % 256, n % 256)
    out[#out + 1] = bytes:sub(1, d == 61 and (c == 61 and 1 or 2) or 3)
  end
  return table.concat(out)
end

local KEEP = 60                                      -- poster files kept on this PC
local wanted, tried = nil, {}

local function folder() return SKIN:GetVariable('@') .. 'Posters\\' end

-- The poster's file, or nil while it still has to be fetched. Fetches one at a time with
-- the skin's [Poster] measure, whose FinishAction must end up in M.gotPoster().
function M.poster(id)
  if not id or not id:match('^%x+$') then return nil end
  local path = folder() .. id .. '.jpg'
  local f = io.open(path, 'rb')
  if f then f:close() return path end
  local now = os.time()
  if wanted and (tried[wanted] or 0) < now then wanted = nil end
  if not wanted and (tried[id] or 0) < now then
    wanted, tried[id] = id, now + 60                 -- if nothing comes back, try again in a minute
    SKIN:Bang('!SetOption', 'Poster', 'URL', 'http://' .. SKIN:GetVariable('Host')
      .. ':8086/query?db=desktop&q=SELECT%20last(jpg)%20AS%20jpg%20FROM%20posters%20WHERE%20id%3D%27' .. id .. '%27')
    SKIN:Bang('!EnableMeasure', 'Poster')
    SKIN:Bang('!UpdateMeasure', 'Poster')
    SKIN:Bang('!CommandMeasure', 'Poster', 'Update')
  end
end

function M.gotPoster()
  local row, id = M.rows(M.json('Poster'), 1)[1], wanted
  if not (row and row.jpg and id) then return end
  local f = io.open(folder() .. id .. '.jpg', 'wb')
  if not f then return end
  f:write(M.unbase64(row.jpg))
  f:close()
  wanted = nil
  local ids = {}
  local index = io.open(folder() .. 'index.txt', 'r')
  if index then
    for line in index:lines() do if line:match('^%x+$') and line ~= id then ids[#ids + 1] = line end end
    index:close()
  end
  ids[#ids + 1] = id
  while #ids > KEEP do os.remove(folder() .. table.remove(ids, 1) .. '.jpg') end
  index = io.open(folder() .. 'index.txt', 'w')
  if index then index:write(table.concat(ids, '\n'), '\n') index:close() end
end

return M
