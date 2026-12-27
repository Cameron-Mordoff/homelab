local lib
-- Same limits as discord-status.sh and health-report.sh
local ARRAY_WARN, ARRAY_BAD, CACHE_WARN, CACHE_BAD = 85, 95, 80, 90
local HDD_MAX, NVME_MAX = 50, 70
local STALE = 180                                     -- seconds without an answer
local now, cpuDay, disks, busiest = nil, nil, nil, nil
local heard, statsHeard, started, dirty = nil, nil, os.time(), true

function Initialize()
  lib = dofile(SKIN:GetVariable('@') .. 'lib.lua')
end

function GotNow()
  local data = lib.json('Now')
  if not (data and data.status == 'success') then return end
  local got = {}
  for _, r in ipairs(data.data.result) do
    local name, v = r.metric.__name__, tonumber(r.value[2])
    if not name then got.cpu = v
    elseif r.metric.mountpoint then got[name:match('avail') and r.metric.mountpoint .. ':free' or r.metric.mountpoint .. ':size'] = v
    else got[name:match('MemTotal') or name:match('MemAvailable') or 'boot'] = v end
  end
  if got['/mnt/user:size'] and got.MemTotal then now, heard, dirty = got, os.time(), true end
end

function GotDay()
  local data = lib.json('Day')
  local series = data and data.status == 'success' and data.data.result[1]
  if not series then return end
  cpuDay = {}
  for i, v in ipairs(series.values) do cpuDay[i] = tonumber(v[2]) end
  dirty = true
end

function GotStats()
  local data = lib.json('Stats')
  if not data then return end
  disks, busiest = lib.rows(data, 1), {}
  for _, r in ipairs(lib.rows(data, 2)) do
    if r.name ~= 'Unraid (host)' and r.cpu then busiest[#busiest + 1] = r end
  end
  table.sort(busiest, function(a, b) return a.cpu > b.cpu end)
  statsHeard, dirty = os.time(), true
end

local level, message, issues
local function flag(l, text)
  issues[#issues + 1] = text
  if l > level then level, message = l, text end
end

local function space(name, path, warn, bad)
  local size, free = now[path .. ':size'], now[path .. ':free']
  if not (size and free) then lib.set(name .. 'Text', { Text = 'no data' }) return end
  local pct = 100 * (size - free) / size
  local l = pct >= bad and 2 or pct >= warn and 1 or 0
  if l > 0 then flag(l, string.format('%s %.0f%% full', name, pct)) end
  lib.set(name .. 'Text', { Text = lib.disk(size - free) .. ' of ' .. lib.disk(size) })
  lib.bar(name .. 'Bar', pct / 100, 360, l)
end

local function draw()
  level, message, issues = 0, 'No warnings', {}
  if now then
    space('Array', '/mnt/user', ARRAY_WARN, ARRAY_BAD)
    space('Cache', '/mnt/cache', CACHE_WARN, CACHE_BAD)
    local used = now.MemTotal - now.MemAvailable
    if used / now.MemTotal > 0.9 then flag(1, string.format('Memory %.0f%% used', 100 * used / now.MemTotal)) end
    lib.set('MemoryText', { Text = string.format('%.0f of %.0f GB', used / 2^30, now.MemTotal / 2^30) })
    lib.bar('MemoryBar', used / now.MemTotal, 360, used / now.MemTotal > 0.9 and 1 or 0)
    lib.set('CpuNow', { Text = now.cpu and string.format('%.0f%%', now.cpu) or '–' })
    lib.set('Head', { ToolTipText = 'Up ' .. lib.span(os.time() - now.boot) .. '. Click for the Grafana dashboard' })
  end
  if cpuDay and #cpuDay > 1 then
    local peak = math.max(unpack(cpuDay))
    local top = lib.niceMax(peak, { 10, 25, 50, 100 })
    lib.set('CpuScale', { Text = top .. '%' })
    lib.area('CpuChart', cpuDay, #cpuDay, 354, 56, top, true)
    lib.set('CpuChart', { ToolTipText = string.format('15-minute averages. Highest: %.0f%%', peak) })
  end
  local statsOld = os.time() - (statsHeard or started) > STALE
  if statsOld then flag(1, 'No disk or container data') end
  if disks then
    table.sort(disks, function(a, b) return a.name < b.name end)
    for i = 0, 3 do
      local d = disks[i + 1]
      local text, hot = '', false
      if d then
        local asleep = os.time() - d.time > 600
        text = statsOld and '–' or asleep and 'Asleep' or d.temp .. ' °C'
        hot = not statsOld and not asleep and d.temp > (d.name == 'cache' and NVME_MAX or HDD_MAX)
        if hot then flag(1, d.name:gsub('^%l', string.upper):gsub('(%a)(%d)', '%1 %2') .. ' is ' .. d.temp .. ' °C') end
      end
      lib.set('D' .. i .. 'Temp', { Text = text })
      lib.show('D' .. i .. 'Hot', hot)
      lib.set('D' .. i .. 'Name', { Text = d and (d.name:gsub('^%l', string.upper):gsub('(%a)(%d)', '%1 %2')) or '' })
    end
  end
  if busiest then
    local top = busiest[1] and math.max(busiest[1].cpu, 0.01) or 1
    for i = 0, 3 do
      local c = not statsOld and busiest[i + 1]
      local w = c and math.max(2, c.cpu / top * 150) or 0
      local fill = ' | Fill Color ' .. SKIN:GetVariable('Accent') .. ' | StrokeWidth 0'
      lib.set('C' .. i .. 'Name', { Text = c and c.name or '' })
      lib.set('C' .. i .. 'Value', { Text = c and string.format('%.1f%%', c.cpu) or '' })
      -- rounded at the data end, square at the baseline
      lib.set('C' .. i .. 'Bar', { Shape = string.format('Rectangle 0,0,%.1f,8,%.1f', w, math.min(4, w / 2)) .. fill,
        Shape2 = string.format('Rectangle 0,0,%.1f,8', math.min(4, w / 2)) .. fill })
    end
  end
  if #issues > 1 then message = message .. ', ' .. #issues - 1 .. ' more' end
  if os.time() - (heard or started) > STALE then
    level, message = 2, heard and 'No answer since ' .. os.date('%H:%M', heard) or 'No answer'
  elseif not heard then level, message = -1, 'Connecting' end
  lib.set('StatusText', { Text = message, ToolTipText = table.concat(issues, '#CRLF#') })
  lib.set('StatusIcon', {
    Text = level == 0 and '[\\xE73E]' or level > 0 and '[\\xE7BA]' or '',
    FontColor = SKIN:GetVariable(level == 2 and 'Bad' or level == 1 and 'Warn' or 'Good') })
end

local ticks = 0
function Update()
  ticks = ticks + 1
  if dirty or ticks % 30 == 0 then dirty = false draw() end
  return 0
end
