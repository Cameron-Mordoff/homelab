local lib
-- One failed check means little, because each only sends a few packets. Loss counts when
-- this many different checks fail within the same minute.
local TOGETHER = 2
local ALL_DOWN = 4                                    -- of 5 checks without any answer: no connection
local RECENT = 600                                    -- seconds that loss keeps the warning on
local STALE = 180
local SLOW_MS = 50                                    -- same limit as discord-status.sh
local live, day, heard, started, dirty = nil, nil, nil, os.time(), true

function Initialize()
  lib = dofile(SKIN:GetVariable('@') .. 'lib.lua')
end

function GotLive()
  local data = lib.json('Live')
  local probes, port = lib.rows(data, 1), lib.rows(data, 2)[1]
  if #probes == 0 then return end
  local sum, n, answered = 0, 0, 0
  for _, p in ipairs(probes) do
    if (p.ok or 0) > 0 then answered = answered + 1 end
    if p.type == 'icmp' and p.ms then sum, n = sum + p.ms, n + 1 end
  end
  live = { ms = answered > 0 and n > 0 and sum / n or nil, online = answered > 0, down = port and port.down, up = port and port.up }
  heard, dirty = os.time(), true
end

local function column(rows, name)
  local out = {}
  for _, r in ipairs(rows) do if r[name] then out[#out + 1] = r[name] end end
  return out
end

function GotDay()
  local data = lib.json('DayData')
  if not (data and data.results) then return end
  local traffic, minutes = lib.rows(data, 2), {}
  for _, r in ipairs(lib.rows(data, 3)) do
    local m = math.floor(r.time / 60)
    minutes[m] = minutes[m] or { failed = {}, dead = 0, count = 0 }
    local probe = r.type .. r.target
    if not minutes[m].failed[probe] then
      minutes[m].failed[probe], minutes[m].count = true, minutes[m].count + 1
      if r.ok == 0 then minutes[m].dead = minutes[m].dead + 1 end
    end
  end
  local loss, last = {}, nil                          -- half hour -> 1 loss, 2 no connection
  for m, v in pairs(minutes) do
    if v.count >= TOGETHER then
      local block = math.floor(m / 30)
      loss[block] = math.max(loss[block] or 0, v.dead >= ALL_DOWN and 2 or 1)
      last = math.max(last or 0, m * 60)
    end
  end
  local blocks = lib.rows(data, 4)
  while #blocks > 48 do table.remove(blocks, 1) end
  day = { ms = column(lib.rows(data, 1), 'ms'), down = column(traffic, 'down'), up = column(traffic, 'up'), loss = loss, last = last, blocks = blocks }
  dirty = true
end

local function charts()
  if #day.ms > 1 then
    local peak = math.max(unpack(day.ms))
    local top = lib.niceMax(peak, { 10, 25, 50, 100, 250, 500, 1000 })
    lib.set('MsScale', { Text = top .. ' ms' })
    lib.area('MsChart', day.ms, #day.ms, 354, 44, top, true)
    lib.set('MsChart', { ToolTipText = string.format('Last 24 hours. Highest: %.0f ms', peak) })
  end
  if #day.down > 1 and #day.up > 1 then
    local peak = math.max(math.max(unpack(day.down)), unpack(day.up))
    local top = lib.niceMax(peak * 8 / 1e6, { 1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500 })
    lib.set('RateScale', { Text = top .. ' Mbps' })
    lib.set('RateChart', { Down = lib.path(day.down, #day.down, 360, 60, top * 1e6 / 8), Up = lib.path(day.up, #day.up, 360, 60, top * 1e6 / 8),
      ToolTipText = 'Last 24 hours. Highest: ' .. lib.mbps(peak) })
    lib.show('RateChart', true)
  end
  local shapes, bad, out = {}, 0, 0
  for i = 1, 48 do
    local b = day.blocks[i]
    local level = b and (day.loss[math.floor(b.time / 1800)] or 0) or -1
    if b and b.n == 0 and os.time() - b.time > STALE then level = -1 end      -- not in the first moments of a half hour
    if level > 0 then bad = bad + 1 end
    if level == 2 then out = out + 1 end
    local colour = level == 2 and 'Bad' or level == 1 and 'Warn' or level == 0 and 'Accent' or 'Grid'
    shapes['Shape' .. (i == 1 and '' or i)] = string.format('Rectangle %.1f,0,5.5,16,2 | Fill Color %s | StrokeWidth 0', (i - 1) * 7.5, SKIN:GetVariable(colour))
  end
  lib.set('LossStrip', shapes)
  lib.set('LossText', { Text = bad == 0 and 'None' or 'in ' .. bad .. ' of 48 half hours' .. (out > 0 and ', offline in ' .. out or '') })
  lib.set('LastLoss', { Text = day.last and 'Last loss: ' .. lib.clock(day.last) .. ', ' .. lib.span(os.time() - day.last) .. ' ago' or 'No loss in the last 24 hours' })
end

local function draw()
  if day then charts() end
  local level, message = 0, 'Online'
  if os.time() - (heard or started) > STALE then
    level, message = 2, heard and 'No data since ' .. lib.clock(heard) or 'No data'
  elseif not live then level, message = -1, 'Connecting'
  elseif not live.online then level, message = 2, 'Offline'
  elseif day and day.last and os.time() - day.last < RECENT then level, message = 1, 'Losing packets'
  elseif live.ms and live.ms > SLOW_MS then level, message = 1, 'Slow' end
  local fresh = live and level ~= 2
  lib.set('MsValue', { Text = fresh and live.ms and string.format('%.0f ms', live.ms) or '–' })
  lib.set('DownValue', { Text = fresh and live.down and lib.mbps(live.down) or '–' })
  lib.set('UpValue', { Text = fresh and live.up and lib.mbps(live.up) or '–' })
  lib.set('StatusText', { Text = message })
  lib.set('StatusIcon', { Text = level == 0 and '[\\xE73E]' or level > 0 and '[\\xE7BA]' or '',
    FontColor = SKIN:GetVariable(level == 2 and 'Bad' or level == 1 and 'Warn' or 'Good') })
end

local ticks = 0
function Update()
  ticks = ticks + 1
  if dirty or ticks % 30 == 0 then dirty = false draw() end
  return 0
end
