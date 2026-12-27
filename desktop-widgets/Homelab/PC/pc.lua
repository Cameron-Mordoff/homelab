local lib
local SLOTS = 121                                    -- two minutes, one value a second
local CPU_HOT, GPU_HOT = 90, 85                      -- degrees C
local NET_STEPS = { 1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000 }
local TICK_MAX = 5                                   -- seconds the helper may be silent
local cpu, gpu, down, up = {}, {}, {}, {}
local tick, silent, fresh = nil, 0, false

function Initialize()
  lib = dofile(SKIN:GetVariable('@') .. 'lib.lua')
end

local function value(name) return SKIN:GetMeasure(name):GetValue() end

local function checkHelper()
  local t = tonumber(SKIN:GetMeasure('Tick'):GetStringValue()) or 0
  silent = t == tick and silent + 1 or 0
  tick, fresh = t, t > 0 and silent < TICK_MAX
end

local function sensor(name)
  if not fresh then return nil end
  local v = tonumber(SKIN:GetMeasure(name):GetStringValue())
  return v and v >= 0 and v or nil
end

local function push(list, v)
  list[#list + 1] = v
  if #list > SLOTS then table.remove(list, 1) end
end

local function tile(name, use, temp, watts, hot, history)
  lib.set(name .. 'Value', { Text = use and string.format('%.0f%%', use) or '–' })
  lib.set(name .. 'Detail', { Text = temp and temp .. ' °C' or '' })
  lib.set(name .. 'Watts', { Text = watts and watts .. ' W' or '' })
  lib.show(name .. 'Hot', temp and temp >= hot)
  if use then
    push(history, use)
    lib.area(name .. 'Chart', history, SLOTS, 170, 48, 100)
  end
end

function Update()
  checkHelper()
  local gpuUse = sensor('GpuUse')
  tile('Cpu', value('CpuUse'), sensor('CpuTemp'), sensor('CpuPower'), CPU_HOT, cpu)
  tile('Gpu', gpuUse, sensor('GpuTemp'), sensor('GpuPower'), GPU_HOT, gpu)
  lib.set('GpuLabel', { Text = gpuUse and 'GPU' or 'GPU: Afterburner is closed' })

  local used, total = value('Ram'), value('RamTotal')
  lib.set('RamText', { Text = string.format('%.1f of %.0f GB', used / 2^30, total / 2^30) })
  lib.bar('RamBar', used / total, 170, used / total > 0.9 and 1 or 0)

  local vram, vramTotal = sensor('Vram'), tonumber(SKIN:GetVariable('VramTotalMB'))
  lib.set('VramText', { Text = vram and string.format('%.1f of %.0f GB', vram / 1024, vramTotal / 1024) or '–' })
  lib.bar('VramBar', vram and vram / vramTotal or 0, 170, 0)

  push(down, value('NetDown'))
  push(up, value('NetUp'))
  local peak = math.max(unpack(down))
  peak = math.max(peak, unpack(up))
  local top = lib.niceMax(peak * 8 / 1e6, NET_STEPS)
  lib.set('NetDownText', { Text = 'Down ' .. lib.mbps(down[#down]) })
  lib.set('NetUpText', { Text = 'Up ' .. lib.mbps(up[#up]) })
  lib.set('NetScale', { Text = top .. ' Mbps' })
  local d, u = lib.path(down, SLOTS, 360, 54, top * 1e6 / 8), lib.path(up, SLOTS, 360, 54, top * 1e6 / 8)
  if d then lib.set('NetChart', { Down = d, Up = u }) lib.show('NetChart', true) end
  return 0
end
