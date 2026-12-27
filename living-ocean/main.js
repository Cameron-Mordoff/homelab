// Draws the scene. Test it in a browser with e.g. index.html?time=2026-12-28T00:40Z&weather=fair&side=left
(() => {
  const place = window.LOCAL, R = Math.PI / 180, SHORE = place.viewAzimuth * R;
  const query = new URLSearchParams(location.search), canvas = document.getElementById('view');
  const settings = { side: query.get('side') || 'auto', weather: query.get('weather') || 'live', timelapse: query.has('timelapse'), fps: 60, limit: 30, scale: +(query.get('scale') || 1), pelicans: true };
  const VIEW = 62 * R, HORIZON = .455;                             // width of one monitor's view, height of the horizon
  const MAP = [2560, 1280], MAP_SPAN = 116 * R, NOISE = 96, WAVE = 256, TILES = [67, 19, 5.3];

  const gl = canvas.getContext('webgl2', { alpha: false, antialias: false, depth: false, powerPreference: 'high-performance', preserveDrawingBuffer: query.has('test') });
  const fail = text => { const n = document.getElementById('note'); n.textContent = text; n.hidden = false; };
  if (!gl || !gl.getExtension('EXT_color_buffer_float')) return fail('Living Ocean needs a graphics card with WebGL 2');
  gl.getExtension('OES_texture_float_linear');
  const sharp = gl.getExtension('EXT_texture_filter_anisotropic');

  // ---- Small helpers around WebGL
  const corners = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, corners); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
  function program(vertex, fragment, input = 'p') {
    const p = gl.createProgram();
    for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) { const s = gl.createShader(type); gl.shaderSource(s, source); gl.compileShader(s); gl.attachShader(p, s); p['log' + type] = s; }
    gl.bindAttribLocation(p, 0, input); gl.linkProgram(p);
    if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(p) + [gl.VERTEX_SHADER, gl.FRAGMENT_SHADER].map(t => gl.getShaderInfoLog(p['log' + t])).join('\n'));
    const at = {}; for (let i = 0, n = gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS); i < n; i++) { const u = gl.getActiveUniform(p, i), name = u.name.replace('[0]', ''); at[name] = { where: gl.getUniformLocation(p, u.name), type: u.type }; }
    return { p, at };
  }
  const SAMPLERS = [gl.SAMPLER_2D, gl.SAMPLER_3D, gl.SAMPLER_2D_ARRAY];
  function use(prog, values) {
    gl.useProgram(prog.p); let unit = 0;
    for (const [name, v] of Object.entries(values)) {
      const u = prog.at[name]; if (!u) continue;
      if (SAMPLERS.includes(u.type)) { gl.activeTexture(gl.TEXTURE0 + unit); gl.bindTexture(v.target, v.id); gl.uniform1i(u.where, unit++); }
      else if (u.type === gl.FLOAT) typeof v === 'number' ? gl.uniform1f(u.where, v) : gl.uniform1fv(u.where, v);
      else gl[{ [gl.FLOAT_VEC2]: 'uniform2fv', [gl.FLOAT_VEC3]: 'uniform3fv', [gl.FLOAT_VEC4]: 'uniform4fv' }[u.type]](u.where, v);
    }
  }
  function texture(target, format, size, wrapX = gl.REPEAT, wrapY = wrapX) {
    const id = gl.createTexture(); gl.bindTexture(target, id);
    const levels = Math.floor(Math.log2(Math.max(size[0], size[1]))) + 1;
    size.length > 2 ? gl.texStorage3D(target, levels, format, ...size) : gl.texStorage2D(target, levels, format, ...size);
    gl.texParameteri(target, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR); gl.texParameteri(target, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(target, gl.TEXTURE_WRAP_S, wrapX); gl.texParameteri(target, gl.TEXTURE_WRAP_T, wrapY); if (target === gl.TEXTURE_3D) gl.texParameteri(target, gl.TEXTURE_WRAP_R, wrapX);
    return { id, target, size };
  }
  const buffer = gl.createFramebuffer(), quad = gl.createVertexArray();
  gl.bindVertexArray(quad); gl.bindBuffer(gl.ARRAY_BUFFER, corners); gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
  function into(tex, layer) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, tex ? buffer : null); if (!tex) return gl.viewport(0, 0, canvas.width, canvas.height);
    layer === undefined ? gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, tex.target, tex.id, 0) : gl.framebufferTextureLayer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, tex.id, 0, layer);
    gl.viewport(0, 0, tex.size[0], tex.size[1]);
  }
  const fill = () => { gl.bindVertexArray(quad); gl.drawArrays(gl.TRIANGLES, 0, 3); };
  const mips = tex => { gl.activeTexture(gl.TEXTURE15); gl.bindTexture(tex.target, tex.id); gl.generateMipmap(tex.target); gl.bindTexture(tex.target, null); };

  let sky, scene, waves, dots, copy, birds, noise, surface, waveTex, maps, starList, starCount;
  try {
    sky = program(Shaders.QUAD, Shaders.SKY); scene = program(Shaders.QUAD, Shaders.SCENE); waves = program(Shaders.QUAD, Shaders.WAVES); dots = program(Shaders.STAR, Shaders.STARDOT, 'star'); copy = program(Shaders.QUAD, Shaders.COPY); birds = program(Shaders.BIRD, Shaders.BIRDDOT);
    const make3 = program(Shaders.QUAD, Shaders.NOISE3), make2 = program(Shaders.QUAD, Shaders.NOISE2);
    noise = texture(gl.TEXTURE_3D, gl.RGBA8, [NOISE, NOISE, NOISE]);
    for (let z = 0; z < NOISE; z++) { into(noise, z); use(make3, { uSlice: z, uSize: NOISE }); fill(); }
    surface = texture(gl.TEXTURE_2D, gl.RGBA8, [1024, 1024]); into(surface); use(make2, { uSize: 1024 }); fill();
    waveTex = texture(gl.TEXTURE_2D_ARRAY, gl.RGBA16F, [WAVE, WAVE, 3]);
    if (sharp) for (const t of [surface, waveTex]) { gl.bindTexture(t.target, t.id); gl.texParameterf(t.target, sharp.TEXTURE_MAX_ANISOTROPY_EXT, 8); }
    mips(noise); mips(surface);
    maps = [0, 1, 2].map(() => texture(gl.TEXTURE_2D, gl.RGBA16F, MAP, gl.CLAMP_TO_EDGE));
    gl.deleteProgram(make3.p); gl.deleteProgram(make2.p);
  } catch (e) { console.error(e); return fail('Living Ocean could not start: ' + String(e.message).slice(0, 300)); }
  canvas.addEventListener('webglcontextlost', () => setTimeout(() => location.reload(), 3000));

  // ---- Light. The same clear air as in the shader, for the few directions needed here
  const RAY = [5.8e-6, 13.5e-6, 33.1e-6], OZONE = [.65e-6, 1.88e-6, .085e-6], EARTH = 6371e3;
  const air = h => [Math.exp(-Math.max(h, 0) / 8000), Math.exp(-Math.max(h, 0) / 1300), Math.max(0, 1 - Math.abs(h - 25e3) / 15e3)];
  const step = (a, b, x) => { const t = Math.min(Math.max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t); };
  function through(h, mu, haze) {
    const r = EARTH + h, miss = r * Math.sqrt(Math.max(1 - mu * mu, 0)) - EARTH, open = mu > 0 ? 1 : step(-2500, 3500, miss);
    if (open <= 0) return [0, 0, 0];
    const b = r * mu, len = -b + Math.sqrt(Math.max(b * b - r * r + (EARTH + 80e3) ** 2, 0)), d = [0, 0, 0], n = 40; let last = 0;
    for (let i = 1; i <= n; i++) { const t = len * (i / n) ** 2, m = (t + last) / 2, a = air(Math.sqrt(r * r + m * m + 2 * r * m * mu) - EARTH); for (let k = 0; k < 3; k++) d[k] += a[k] * (t - last); last = t; }
    return RAY.map((s, k) => open * Math.exp(-(s * d[0] + haze * 1.1 * d[1] + OZONE[k] * d[2])));
  }
  // Average light from the clear sky, from a few directions
  function skylight(sun, strength, haze) {
    const sum = [0, 0, 0], ways = [[0, 1], [0, .45], [90, .45], [180, .45], [270, .45]];
    for (const [az, mu] of ways) {
      const c = Math.sqrt(1 - mu * mu), d = [Math.sin(az * R) * c, mu, Math.cos(az * R) * c], cs = d[0] * sun[0] + d[1] * sun[1] + d[2] * sun[2], t0 = 24e3 / mu, depth = [0, 0, 0];
      for (let i = 0; i < 10; i++) {
        const dt = t0 / 10 * 1.6, m = (i + .5) * dt, h = m * mu, a = air(h).map(x => x * dt); for (let k = 0; k < 3; k++) depth[k] += a[k];
        const s = through(h, sun[1], haze); for (let k = 0; k < 3; k++) sum[k] += Math.exp(-(RAY[k] * depth[0] + haze * depth[1])) * s[k] * strength[k] * (RAY[k] * a[0] * (.0597 * (1 + cs * cs) + .045) + haze * a[1] * .1) / ways.length;
      }
    }
    return sum;
  }
  const vector = p => [Math.sin(p.az - SHORE) * Math.cos(p.el), Math.sin(p.el), Math.cos(p.az - SHORE) * Math.cos(p.el)];
  const scale = (v, k) => v.map(x => x * k), plus = (a, b) => a.map((x, i) => x + b[i]);
  const table = (rows, x) => { let i = 1; while (i < rows.length - 1 && x > rows[i][0]) i++; const [a, u] = rows[i - 1], [b, v] = rows[i], t = Math.min(Math.max((x - a) / (b - a), 0), 1); return Math.exp(Math.log(u) + (Math.log(v) - Math.log(u)) * t); };
  // Like an eye: opens as the sun goes down (sun's height in degrees, brightness)
  const EYE = [[-18, 420], [-14, 300], [-11, 130], [-8, 46], [-6, 19], [-4, 7.2], [-2, 3.5], [0, 2.0], [3, 1.45], [8, 1.12], [16, .88], [35, .76], [90, .68]];
  const SUN = 20;

  function light(ms, w) {
    const s = Astro.sun(ms, place.latitude, place.longitude), m = Astro.moon(ms, place.latitude, place.longitude), sun = vector(s), moon = vector(m), deg = s.el / R;
    const haze = 3.2e-6 + 1.0 / Math.max(w.visibility, 3000) * .10, eye = table(EYE, deg), dark = 1 - step(-13, -5, deg);
    const cover = 1 - (1 - .93 * w.low ** 1.5) * (1 - .75 * w.mid ** 1.5) * (1 - .25 * w.high), gloom = 1 - .46 * Math.min(w.rain / 6, 1) * w.low;
    const wet = Math.min(w.rain / 5, 1), lift = 1 + cover * .3 * (1 - wet) * step(-4, 12, deg);              // the eye also opens under clouds
    const sunI = [1, .97, .93].map(c => c * SUN * eye * lift), moonI = scale([.80, .92, 1.1], 1.35 * m.lit ** 1.6 * step(-1, 6, m.el / R) * dark);
    const low = through(1800, sun[1], haze), mid = through(4200, sun[1], haze), high = through(8500, sun[1], haze), lowMoon = through(1800, moon[1], haze);
    // Between day and night the whole sky glows blue, also away from the sun
    const dusk = Math.max(0, table([[-16, .0012], [-12, .010], [-9, .034], [-6, .080], [-3, .125], [0, .10], [4, .02], [7, .001]], deg) - .00125);
    const night = plus(scale([.0050, .0082, .0165], dark), scale([.42, .47, .80], dusk)), town = scale([.0105, .0068, .0036], dark * (1 + 2.2 * w.low));
    const clear = skylight(sun, sunI, haze), byMoon = dark > 0 ? skylight(moon, moonI, haze) : [0, 0, 0], gray = clear.reduce((a, b) => a + b) / 3;
    const white = low.map((c, i) => c * sunI[i]), even = (white[0] + white[1] + white[2]) / 3, cool = [.92, 1, 1.09];
    const under = clear.map((c, i) => c * (1 - cover) + (gray * .9 + (white[i] * .3 + even * .7 * cool[i]) * Math.max(sun[1], .02) * .055) * cover * gloom);
    const sheet = low.map((c, i) => (gray * .5 + clear[i] * .25 + (white[i] * .4 + even * .6 * cool[i]) * Math.max(sun[1], .015) * .052) * gloom + (byMoon[i] + night[i]) * .8);
    const ground = through(20, sun[1], haze).map((c, i) => c * sunI[i]), direct = (1 - .97 * cover) * (1 - .97 * Math.min(w.rain, 1) * w.low);
    return {
      s, m, sun, moon, deg, haze, dark, sunI, moonI, night, town, cover, sheet, under: 1 - .96 * w.low ** 2,
      uSunLow: low.map((c, i) => c * sunI[i]), uSunMid: mid.map((c, i) => c * sunI[i]), uSunHigh: high.map((c, i) => c * sunI[i]), uMoonLow: lowMoon.map((c, i) => c * moonI[i]),
      cloudAmbient: plus(plus(clear, byMoon), scale(night, .9)), ambient: plus(plus(under, scale(byMoon, 1 - .5 * cover)), plus(scale(night, 1.5), scale(town, .6))),
      sunGround: scale(ground, direct), moonGround: scale(through(20, moon[1], haze).map((c, i) => c * moonI[i]), direct),
    };
  }

  // ---- Wind waves: a fixed set of directions, their strength follows the wind
  const seeded = seed => () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  const spread = TILES.map((size, layer) => { const random = seeded(77 + layer * 1313); return Array.from({ length: 44 }, () => { const k = 2 + 13 * random() ** 1.3, a = random() * 2 * Math.PI; return { kx: Math.round(k * Math.sin(a)), kz: Math.round(k * Math.cos(a)), phase: random() * 2 * Math.PI, size }; }).filter(w => w.kx || w.kz); });
  function drawWaves(t, w) {
    const toward = w.windFrom * R + Math.PI - SHORE, slope = .0022 + .0044 * Math.max(w.wind, 1.2), share = [.22, .36, .42];
    spread.forEach((set, layer) => {
      const list = new Float32Array(44 * 4); let sum = 0;
      const weight = set.map(v => { const c = Math.cos(Math.atan2(v.kx, v.kz) - toward), x = .06 + Math.max(c, 0) ** 2; sum += x; return x; });
      set.forEach((v, i) => { const n = Math.hypot(v.kx, v.kz), turn = Math.sqrt(9.81 * 2 * Math.PI * n / v.size); list.set([v.kx, v.kz, (v.phase - turn * t) % (2 * Math.PI), Math.sqrt(2 * slope * share[layer] * weight[i] / sum) / n], i * 4); });
      into(waveTex, layer); use(waves, { uWave: list, uSize: WAVE }); fill();
    });
    mips(waveTex);
  }

  // ---- The sky map: one shown and fading into the next, one being drawn
  let shown = 0, strip = 0, strips = 120, mapLight = null, ready = 0; const drift = [0, 0], drawnAt = [[0, 0], [0, 0], [0, 0]];
  // By itself, the picture is whole on a single monitor and split over two. Wallpaper Engine starts the page with screenX 0 on
  // every monitor, so ask the screen. This expects the main monitor on the left; otherwise choose the halves in the settings
  const side = () => settings.side !== 'auto' ? settings.side : !screen.isExtended ? 'single' : screen.availLeft > 0 ? 'right' : 'left';
  const mapAz = () => ({ left: -VIEW / 2, right: VIEW / 2 }[side()] || 0);
  function skyValues(l, w) {
    return { uMap: MAP, uMapAz: mapAz(), uMapSpan: MAP_SPAN, uTime: 0, uSun: l.sun, uMoon: l.moon, uSunI: l.sunI, uMoonI: l.moonI, uNight: l.night, uTown: l.town, uSunLow: l.uSunLow, uSunMid: l.uSunMid, uSunHigh: l.uSunHigh, uMoonLow: l.uMoonLow,
      uAmbient: l.cloudAmbient, uCover: [w.low, w.mid, w.high], uDrift: [...drift], uRain: Math.min(w.rain / 5, 1), uFill: l.ambient, uSheet: l.sheet, uUnder: l.under, uHaze: l.haze, uNoise: noise, uSurface: surface };
  }
  function drawSky(l, w, count) {
    if (strip === 0) { mapLight = skyValues(l, w); drawnAt[(shown + 1) % 3] = [...drift]; }
    const next = maps[(shown + 1) % 3], from = Math.floor(MAP[0] * strip / strips), to = Math.floor(MAP[0] * Math.min(strip + count, strips) / strips);
    into(next); use(sky, mapLight); gl.enable(gl.SCISSOR_TEST); gl.scissor(from, 0, to - from, MAP[1]); fill(); gl.disable(gl.SCISSOR_TEST);
    strip += count;
    if (strip >= strips) { mips(next); shown = (shown + 1) % 3; strip = 0; ready++; strips = settings.timelapse ? 6 : 120; }
  }
  const skyRestart = () => { strip = 0; ready = 0; lightAt = -1e9; };

  // ---- Stars
  const starBuffer = gl.createBuffer();
  {
    const list = window.STARS.split(',').map(s => { const [ra, dec, mag, bv] = s.split(' ').map(Number); return [ra / 100 * R, dec / 100 * R, mag / 10, bv / 10]; });
    starCount = list.length; starList = gl.createVertexArray(); gl.bindVertexArray(starList); gl.bindBuffer(gl.ARRAY_BUFFER, starBuffer);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([...list.flat(), ...new Array(16).fill(0)]), gl.DYNAMIC_DRAW); gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 4, gl.FLOAT, false, 0, 0);
  }
  let planetsAt = 0;
  function drawStars(ms, t, l, view) {
    if (l.deg > -3) return;
    gl.bindVertexArray(starList);
    if (Math.abs(ms - planetsAt) > 600e3) { planetsAt = ms; gl.bindBuffer(gl.ARRAY_BUFFER, starBuffer); gl.bufferSubData(gl.ARRAY_BUFFER, starCount * 16, new Float32Array(Astro.planets(ms).flatMap(p => [p.ra, p.dec, p.mag, p.bv / 10]))); }
    const d = Astro.days(ms), dim = 1 - .4 * l.m.lit * step(-1, 20, l.m.el / R);
    use(dots, { ...view, uSidereal: Astro.sidereal(d, place.longitude) % (2 * Math.PI), uLat: place.latitude * R, uTime: t % 512, uShore: SHORE, uScale: canvas.height / 1440, uDark: Math.exp(-3.2 * step(-13, -3, l.deg) * 2.2) * dim });
    gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE); gl.drawArrays(gl.POINTS, 0, starCount + 4); gl.disable(gl.BLEND);
  }

  // ---- Pelicans. A line of them may pass every few minutes. Which, where and when follows from the clock, so a line that
  // leaves one monitor arrives on the other
  const empty = gl.createVertexArray(), PASS = 150, BEAT = 2.1, STEPS = 24, HIGH = 22; let pelican = null;
  if (window.PELICAN) {
    const img = new Image(); img.onload = () => {
      const size = img.height / 4, cut = document.createElement('canvas'), pen = cut.getContext('2d'); cut.width = cut.height = size;
      const tex = texture(gl.TEXTURE_2D_ARRAY, gl.RGBA8, [size, size, STEPS], gl.CLAMP_TO_EDGE); gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
      for (let i = 0; i < STEPS; i++) { pen.clearRect(0, 0, size, size); pen.drawImage(img, -(i % 6) * size, -Math.floor(i / 6) * size); gl.bindTexture(tex.target, tex.id); gl.texSubImage3D(tex.target, 0, 0, 0, i, size, size, 1, gl.RGBA, gl.UNSIGNED_BYTE, cut); }
      gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false); mips(tex); pelican = tex;
    }; img.src = window.PELICAN;
  }
  const chance = (n, i) => { const x = Math.sin((n % 9973) * 12.9898 + i * 78.233) * 43758.5453; return x - Math.floor(x); };
  function flock(t) {
    const n = Math.floor(t / PASS), r = i => chance(n, i); if (r(0) > .62) return null;
    // Along the bluff at eye level, or low over the breaking waves
    const near = r(1) < .55, away = near ? 34 + 34 * r(2) : 112 + 45 * r(2), high = near ? HIGH - 5 + 9 * r(3) : 2.6 + 2 * r(3), dir = r(4) < .5 ? -1 : 1, count = 1 + Math.floor(Math.sqrt(r(5)) * 7.99);
    const speed = 9 + 2.5 * r(6), start = -dir * (away * 1.95 + 5), age = t - n * PASS - 20 * r(7), list = [];
    for (let i = 0; i < Math.min(count, 8); i++) {
      const s = j => chance(n * 8 + i, j + 20), x = start + dir * (age * speed - i * 2.9 - 1.1 * s(0)), z = away + i * .5 + s(1), far = Math.hypot(x, z);
      // Some beats, then a glide; each bird starts a moment after the one in front
      const beats = 4 + Math.floor(3 * r(8)), round = beats / BEAT + 3.2 + 2.5 * r(9), own = (age + 100 - i * .42 - .25 * s(2)) % round, wing = own < beats / BEAT ? own * BEAT * STEPS % STEPS : 0;
      const climb = own < beats / BEAT ? own * BEAT / beats : 1 - (own - beats / BEAT) / (round - beats / BEAT), y = high + .8 * (s(3) - .5) + .5 * climb * climb * (3 - 2 * climb), at = Math.floor(wing);
      list.push({ x, far, bird: [Math.atan2(x, z), (y - HIGH) / far, .95 / far, 0], wing: [at, (at + 1) % STEPS, wing - at, dir * (.4 + .6 * z / far)] });
    }
    return Math.abs(list[0].x) > Math.abs(start) + 45 ? null : { list, away };
  }
  const daylight = w => pelican && settings.pelicans ? step(-5, -2.5, l.deg) * (1 - step(.3, .8, w.storm)) : 0;
  function inView(t, w) { const f = daylight(w) > 0 && ready >= 2 ? flock(t) : null; return !!f && f.list.some(b => Math.abs(b.bird[0] - mapAz()) < VIEW / 2 + .06); }
  // They are too fast for the pace of the sea. So while some are in view, the finished sea is kept, and they are drawn over it
  // as often as Wallpaper Engine allows
  let kept = null, latest = null;
  function keep() {
    if (!kept || kept.size[0] !== canvas.width || kept.size[1] !== canvas.height) { if (kept) gl.deleteTexture(kept.id); kept = texture(gl.TEXTURE_2D, gl.RGBA8, [canvas.width, canvas.height], gl.CLAMP_TO_EDGE); }
    return kept;
  }
  function birdsOver(t) {
    into(null); use(copy, { uKept: kept }); fill();          // not blitFramebuffer: the browser clears the canvas after it
    drawBirds(t, latest.w, latest.values);
  }
  function drawBirds(t, w, values) {
    const seen = daylight(w), f = flock(t); if (!f || !seen) return;
    const all = [...f.list, ...Array(8 - f.list.length).fill({ bird: [0, 0, 0, 0], wing: [0, 0, 0, 1] })];
    use(birds, { ...values, uBird: new Float32Array(all.flatMap(b => b.bird)), uWing: new Float32Array(all.flatMap(b => b.wing)), uPelican: pelican, uSeen: seen, uAway: f.away });
    gl.bindVertexArray(empty); gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA); gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, f.list.length); gl.disable(gl.BLEND);
  }

  // ---- Land on the horizon and boats
  const land = new Float32Array(64); let landAz = [0, 1];
  if (place.island && place.island.length > 1) {
    const list = place.island, a = list[0][0], b = list[list.length - 1][0]; landAz = [a * R - SHORE, b * R - SHORE];
    for (let i = 0; i < 64; i++) { const x = a + (b - a) * i / 63; let k = 1; while (k < list.length - 1 && list[k][0] < x) k++; const [p, u] = list[k - 1], [q, v] = list[k]; land[i] = (u + (v - u) * (x - p) / (q - p)) * R * 1.35; }
  }
  const boats = ms => new Float32Array([0, 1, 2, 3].flatMap(i => { const h = ms / 3600e3 * [.7, -.45, .3, -.9][i] + [9, 31, 57, 83][i] * 3; return [(((h * 1.4) % 124 + 124) % 124 - 62) * R, 0, i % 2, 1]; }));

  // ---- The beat of the waves. The swell's period changes during the day, and time divided by a sliding number would make the
  // waves race. So the beat is a fixed number, and the next one takes over at a moment when both are at the same point of a wave
  let beat = 0;
  function pulse(t, w) {
    const period = Math.min(Math.max(w.period * .8, 6), 12), wanted = Math.round(period * 2) / 2, apart = beat ? t / wanted - t / beat : 0;
    if (!beat || ready < 2 || (wanted !== beat && Math.abs(apart - Math.round(apart)) < .01)) beat = wanted;
    const at = t / beat % 1; return { uPeriod: period, uPulse: [at, (t - at * beat) % 4096, beat] };
  }

  // ---- One picture
  let flash = 0, flashAz = 0, nextFlash = 5, l = null, lightAt = -1e9;
  function draw(ms, t, dt) {
    const w = Weather.step(settings.timelapse ? dt * 60 : dt);
    if (!l || Math.abs(ms - lightAt) > 4000) { l = light(ms, w); lightAt = ms; }
    const away = w.windFrom * R + Math.PI - SHORE, speed = (4 + w.wind) * dt * (settings.timelapse ? 40 : 1); drift[0] -= Math.sin(away) * speed; drift[1] -= Math.cos(away) * speed;
    if (ready < 2) { strips = ready ? 12 : 6; drawSky(l, w, ready ? 1 : 2); if (ready < 1) return false; } else drawSky(l, w, 1);
    drawWaves(t, w);
    if (w.storm > .5) { nextFlash -= dt; if (nextFlash < 0) { flash = .6 + Math.random(); flashAz = (Math.random() - .5) * 2; nextFlash = Math.random() < .35 ? .12 : 5 + Math.random() * 16; } }
    flash *= Math.exp(-dt * 9);
    const older = ready < 2 ? shown : (shown + 2) % 3, moved = i => [drift[0] - drawnAt[i][0], drift[1] - drawnAt[i][1]];
    const view = { uRes: [canvas.width, canvas.height], uViewAz: mapAz(), uSpan: VIEW, uHorizon: HORIZON, uMapAz: mapAz(), uMapSpan: MAP_SPAN, uMix: ready < 2 ? 1 : Math.min(strip / strips, 1), uSkyA: maps[older], uSkyB: maps[shown], uMoved: [...moved(older), ...moved(shown)] };
    const night = l.dark * step(.02, .5, 1 - l.cover * .4);
    const flying = inView(t, w); into(flying ? keep() : null);
    const values = { ...view, ...pulse(t, w), uTime: t % 86400, uBeat: t % 512, uTide: Weather.tideAt(ms), uWet: Weather.wetLevel(ms) + .22 + .2 * w.swell, uSwell: w.swell * 1.45, uSide: Math.sin((w.swellFrom * R - SHORE)) , uWind: w.wind,
      uVisible: Math.max(w.visibility, 200), uRain: Math.min(w.rain / 5, 1), uFlash: flash, uFlashAz: flashAz, uExposed: l.moon[1] > -.02 ? 1.4 * (.12 + .88 * l.dark) + .5 * (1 - l.dark) : 0,
      uSun: l.sun, uMoon: l.moon, uSunI: l.sunI, uMoonI: l.moonI, uSunGround: l.sunGround, uMoonGround: l.moonGround, uMoonPhase: l.sun, uAmbient: l.ambient, uTown: l.town, uMoonSize: .0085, uHaze: l.haze,
      uWaves: waveTex, uSurface: surface, uTile: [...TILES, 0], uIsland: land, uIslandAz: landAz, uBoat: boats(ms).map((v, i) => i % 4 === 3 ? night * .9 * step(1500, 9000, w.visibility) : v) };
    use(scene, values); fill(); drawStars(ms, t, l, view);
    latest = flying ? { w: { ...w }, values } : null; if (flying) birdsOver(t);
    return true;
  }
  // ---- Wallpaper Engine
  window.wallpaperPropertyListener = {
    applyUserProperties(p) {
      if (p.side) { settings.side = p.side.value; skyRestart(); }
      if (p.weather) { settings.weather = p.weather.value; Weather.setPreset(p.weather.value === 'live' ? null : p.weather.value); skyRestart(); }
      if (p.timelapse) { settings.timelapse = p.timelapse.value; skyRestart(); }
      if (p.fps) settings.limit = +p.fps.value;
      if (p.sharpness) settings.scale = +p.sharpness.value;
      if (p.pelicans) settings.pelicans = p.pelicans.value;
    },
    applyGeneralProperties(p) { if (p.fps) settings.fps = p.fps; },
  };
  if (settings.weather !== 'live') Weather.setPreset(settings.weather);

  function resize() {
    const wide = Math.round(innerWidth * devicePixelRatio * settings.scale), high = Math.round(innerHeight * devicePixelRatio * settings.scale);
    if (canvas.width !== wide || canvas.height !== high) { canvas.width = wide; canvas.height = high; }
  }
  const began = Date.now(), fixed = query.get('time') ? Date.parse(query.get('time')) : null;
  let last = performance.now() / 1000, due = 0, more = 0, ahead = null;
  function run(frame) {
    requestAnimationFrame(run);
    const now = frame / 1000, dt = Math.min(Math.max(now - last, 0), 1), interval = 1 / Math.min(settings.fps, settings.limit), quick = 1 / settings.fps; last = now; due += dt; more += dt;
    // The time of day, but as even as the frames
    const gap = Date.now() - frame; ahead = ahead === null || Math.abs(gap - ahead) > 60 ? gap : ahead + (gap - ahead) * .02; const ms = frame + ahead;
    if (due < interval - .002) { if (latest && more > quick - .002) { more = Math.max(0, more - quick) % quick; birdsOver(ms / 1000); } return; }
    more = 0;
    const passed = due; due = Math.max(0, due - interval) % interval; resize();
    // Waves and time-lapse (the next 24 hours, over and over) follow the clock, so both monitors show the same
    const shownTime = settings.timelapse ? ms + ms * 480 % 864e5 : fixed ? fixed + (ms - began) : ms;
    if (draw(shownTime, ms / 1000, passed)) canvas.style.opacity = 1;
  }
  if (query.has('test')) window.OCEAN = { flock, part: { waves: t => drawWaves(t, Weather.step(0)), sky: () => drawSky(l, Weather.step(0), 1) }, frame: (t, dt = 1 / 30) => draw(lightAt, t, dt), gl, canvas, settings, resize, Weather, light: () => l, still(ms, t, n = 3) { resize(); skyRestart(); lightAt = -1e9; planetsAt = 0; let done = 0; for (let i = 0; i < 200 && done < n; i++) if (draw(ms, t, 1 / 30) && ready >= 2) done++; gl.finish(); canvas.style.transition = 'none'; canvas.style.opacity = 1; return l && { sun: l.deg, moon: l.m.el / R, lit: l.m.lit, cover: l.cover }; } };
  else { Weather.start(); requestAnimationFrame(run); }
})();
