// Live weather, swell and tide. Every value moves slowly to the next one, so the picture never jumps.
const Weather = (() => {
  const place = window.LOCAL, MINUTE = 60e3;
  const PRESETS = {
    clear: { low: 0, mid: 0, high: .1, rain: 0, visibility: 40000, storm: 0 },
    fair: { low: .35, mid: .1, high: .35, rain: 0, visibility: 30000, storm: 0 },
    cloudy: { low: .95, mid: .5, high: .3, rain: 0, visibility: 16000, storm: 0 },
    fog: { low: .6, mid: 0, high: 0, rain: 0, visibility: 700, storm: 0, wind: 1.5 },
    rain: { low: 1, mid: .8, high: 0, rain: 3, visibility: 7000, storm: 0, wind: 9 },
    storm: { low: 1, mid: 1, high: 0, rain: 9, visibility: 4500, storm: 1, wind: 15, swell: 2.6 },
  };
  let target = { low: .2, mid: 0, high: .3, rain: 0, visibility: 25000, storm: 0, wind: 4, windFrom: 270, swell: 1, period: 11, swellFrom: 260 };
  let now = null, tides = null, preset = null, lastPreset = 0, known = false;

  const remember = (key, value) => { try { localStorage.setItem(key, JSON.stringify({ at: Date.now(), value })); } catch { /* no storage */ } };
  const recall = (key, age) => { try { const s = JSON.parse(localStorage.getItem(key)); return s && Date.now() - s.at < age ? s.value : null; } catch { return null; } };
  const ask = async url => { const r = await fetch(url); if (!r.ok) throw new Error(r.status); return r.json(); };
  const number = (v, otherwise) => Number.isFinite(v) ? v : otherwise;

  async function air() {
    const c = (await ask(`https://api.open-meteo.com/v1/forecast?latitude=${place.latitude}&longitude=${place.longitude}` +
      '&current=cloud_cover_low,cloud_cover_mid,cloud_cover_high,precipitation,weather_code,visibility,wind_speed_10m,wind_direction_10m&wind_speed_unit=ms')).current;
    const foggy = c.weather_code === 45 || c.weather_code === 48;
    Object.assign(target, {
      low: number(c.cloud_cover_low, 0) / 100, mid: number(c.cloud_cover_mid, 0) / 100, high: number(c.cloud_cover_high, 0) / 100,
      rain: number(c.precipitation, 0) * 4,                       // per quarter of an hour, wanted per hour
      visibility: Math.min(number(c.visibility, 25000), foggy ? 900 : 60000),
      storm: c.weather_code >= 95 ? 1 : 0, wind: number(c.wind_speed_10m, 3), windFrom: number(c.wind_direction_10m, 270),
    });
    remember('weather', target); if (!known) { known = true; now = null; }      // the first real weather counts at once
  }
  async function sea() {
    const c = (await ask(`https://marine-api.open-meteo.com/v1/marine?latitude=${place.latitude}&longitude=${place.longitude}` +
      '&current=swell_wave_height,swell_wave_period,swell_wave_direction')).current;
    Object.assign(target, { swell: number(c.swell_wave_height, 1), period: number(c.swell_wave_period, 11), swellFrom: number(c.swell_wave_direction, 260) });
    remember('weather', target);
  }
  async function tide() {
    if (!place.tideStation) return;
    const from = new Date(Date.now() - 6 * 60 * MINUTE).toISOString();
    const d = await ask('https://api.tidesandcurrents.noaa.gov/api/prod/datagetter?product=predictions&datum=MSL&time_zone=gmt&units=metric&format=json&interval=15&range=72' +
      `&station=${place.tideStation}&begin_date=${from.slice(0, 10).replace(/-/g, '')}%20${from.slice(11, 16)}`);
    if (!d.predictions) throw new Error('no tides');
    tides = d.predictions.map(p => [Date.parse(p.t.replace(' ', 'T') + 'Z'), +p.v]);
    remember('tides', tides);
  }

  function every(minutes, job) {
    const run = async () => { let wait = minutes; try { await job(); } catch { wait = Math.min(2, minutes); } setTimeout(run, wait * MINUTE); };
    run();
  }
  function start() {
    const last = recall('weather', 6 * 60 * MINUTE); if (last) { known = true; Object.assign(target, last); }
    tides = recall('tides', 60 * 60 * MINUTE);
    every(15, air); every(60, sea); every(360, tide);
  }

  // Meters above the middle level
  function tideAt(ms) {
    if (tides && ms >= tides[0][0] && ms <= tides[tides.length - 1][0]) {
      const i = Math.min(Math.floor((ms - tides[0][0]) / (15 * MINUTE)), tides.length - 2), [a, x] = tides[i], [b, y] = tides[i + 1];
      return x + (y - x) * (ms - a) / (b - a);
    }
    const h = ms / 3600e3;                                        // no data: the two main tides of the open ocean
    return .55 * Math.cos(2 * Math.PI * h / 12.4206) + .3 * Math.cos(2 * Math.PI * h / 23.9345 + 1);
  }
  // How far up the sand is still wet: the highest water of the last two hours
  function wetLevel(ms) {
    let top = -9;
    for (let m = 0; m <= 120; m += 15) top = Math.max(top, tideAt(ms - m * MINUTE) - m * .0012);
    return top;
  }

  function step(seconds) {
    const goal = { ...target, ...(PRESETS[preset] || {}) };
    if (!now || preset !== lastPreset) { now = { ...goal }; lastPreset = preset; return now; }
    const k = 1 - Math.exp(-seconds / 90);
    for (const key in goal) {
      if (key === 'windFrom' || key === 'swellFrom') now[key] += ((goal[key] - now[key] + 540) % 360 - 180) * k;
      else now[key] += (goal[key] - now[key]) * k;
    }
    return now;
  }
  return { start, step, tideAt, wetLevel, setPreset: p => { preset = p; }, set: v => Object.assign(target, v), target: () => target, hasTides: () => !!tides };
})();
