local lib
local STALE = 6                                       -- seconds without an answer before the lights go out
local HDD_MAX, NVME_MAX = 50, 70                      -- degrees C, same limits as health-report.sh
local FRAMES = 12                                     -- pictures of the ring, one turn
local bays, temps, heard, dark = {}, {}, nil, nil

function Initialize()
  lib = dofile(SKIN:GetVariable('@') .. 'lib.lua')
  for i = 1, 4 do
    bays[i] = { name = SKIN:GetVariable('Bay' .. i, ''), serial = SKIN:GetVariable('BaySerial' .. i, ''),
      ssd = SKIN:GetVariable('BayType' .. i, ''):match('SSD') ~= nil, frame = (i * 5) % FRAMES, on = 0, hold = 0 }
  end
end

function GotCounters()
  local body, now = SKIN:GetMeasure('Counters'):GetStringValue(), os.clock()
  if not body:find('node_disk_info', 1, true) then return end
  local device = {}
  for name, serial in body:gmatch('node_disk_info{device="([^"]+)"[^\n]-serial="([^"]+)"') do
    for i, b in ipairs(bays) do if b.serial ~= '' and serial:sub(-#b.serial) == b.serial then device[i] = name end end
  end
  for i, b in ipairs(bays) do
    b.found = device[i] ~= nil
    local function counter(what) return tonumber(body:match('node_disk_' .. what .. '_total{device="' .. device[i] .. '"} (%S+)')) or 0 end
    if b.found then
      local read, written, busy = counter('read_bytes'), counter('written_bytes'), counter('io_time_seconds')
      local gap = b.at and now - b.at or 0
      if gap > 0.2 and gap < 10 and read >= b.read and written >= b.written then
        b.reading, b.writing = (read - b.read) / gap, (written - b.written) / gap
        b.busy = math.min(math.max((busy - b.io) / gap, 0), 1)
        -- The share of the next second that the light is on. The square root keeps a drive
        -- that is only a little busy visible, like the flicker of a real one.
        local moved = b.reading + b.writing > 0
        b.on = not moved and b.busy == 0 and 0 or b.busy > 0.6 and 1 or math.max(0.25, math.sqrt(b.busy))
      end
      b.at, b.read, b.written, b.io = now, read, written, busy
    else
      b.on, b.at = 0, nil
    end
  end
  heard = os.time()
  words()
end

function GotTemps()
  local data = lib.json('Temps')
  if not data then return end
  temps = {}
  for _, r in ipairs(lib.rows(data, 1)) do temps[r.name] = r end
end

local function rate(v)
  if v >= 1e6 then return string.format(v >= 1e7 and '%.0f MB/s' or '%.1f MB/s', v / 1e6) end
  return string.format('%.0f KB/s', math.max(1, v / 1e3))
end

local function light(meter, colour)
  local dim, bright = '0,0,0,0', '0,0,0,0'
  if colour then dim, bright = colour .. ',60', colour end
  lib.set(meter, { Shape = 'Ellipse 12,12,9 | Fill Color ' .. dim .. ' | StrokeWidth 0', Shape2 = 'Ellipse 12,12,3.5 | Fill Color ' .. bright .. ' | StrokeWidth 0' })
end

-- Everything except the moving light, once a second
function words()
  local trouble = nil
  for i, b in ipairs(bays) do
    local t = temps[(b.name:lower():gsub('%s', ''))]
    local fresh = t and os.time() - t.time < 600
    local hot = fresh and t.temp > (b.ssd and NVME_MAX or HDD_MAX)
    local asleep = t and not fresh and b.on == 0
    local speed = (b.reading or 0) + (b.writing or 0)
    local doing = not b.found and 'Not found' or speed > 0 and ((b.reading >= b.writing and 'Reading ' or 'Writing ') .. rate(math.max(b.reading, b.writing)))
      or asleep and 'Asleep' or 'Idle'
    lib.set('Work' .. i, { Text = doing })
    lib.set('Heat' .. i, { Text = fresh and t.temp .. ' °C' or '' })
    lib.set('Disk' .. i, { ImageName = SKIN:GetVariable('@') .. 'Rack\\disk-' .. (hot and 'amber' or 'green') .. '.png', ImageAlpha = asleep and 70 or 255 })
    lib.show('Disk' .. i, b.found)
    lib.set('Name' .. i, { ToolTipText = b.found and string.format('Reading %s, writing %s, busy %.0f%% of the time', rate(b.reading or 0), rate(b.writing or 0), 100 * (b.busy or 0)) or 'No drive with this serial number' })
    if not b.found then trouble = trouble or b.name .. ' not found' elseif hot then trouble = trouble or b.name .. ' is hot' end
  end
  lib.show('Power', true)
  light('Health', trouble and SKIN:GetVariable('Warn') or '190,250,90')
  lib.set('Health', { ToolTipText = trouble or 'Health: every drive is there and cool enough' })
  lib.set('Message', { Text = trouble or '' })
  dark = false
end

local function lightsOut()
  dark = true
  for i, b in ipairs(bays) do
    b.on, b.at, b.reading, b.writing = 0, nil, nil, nil
    lib.show('Ring' .. i, false)
    lib.show('Disk' .. i, false)
    lib.set('Work' .. i, { Text = '' })
    lib.set('Heat' .. i, { Text = '' })
  end
  lib.show('Power', false)
  light('Health', SKIN:GetVariable('Bad'))
  lib.set('Health', { ToolTipText = 'The server is not answering' })
  lib.set('Message', { Text = heard and 'No signal since ' .. lib.clock(heard) or 'No signal' })
end

local started = os.time()
function Update()
  if os.time() - (heard or started) > STALE then
    if not dark then lightsOut() end
    return 0
  end
  for i, b in ipairs(bays) do
    if b.hold > 0 then b.hold = b.hold - 1
    else
      local lit = b.on >= 1 or math.random() < b.on
      if lit ~= b.lit then b.lit = lit lib.show('Ring' .. i, lit) end
      b.hold = b.on > 0 and b.on < 1 and 1 or 0       -- at least two steps, or it only looks like noise
    end
    if b.lit then
      b.frame = (b.frame + ((b.busy or 0) > 0.6 and 2 or 1)) % FRAMES
      lib.set('Ring' .. i, { ImageName = SKIN:GetVariable('@') .. 'Rack\\ring' .. b.frame .. '.png' })
    end
  end
  return 0
end
