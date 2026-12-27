// World: x along the shore to the right, y up, z out to sea, in meters. Azimuth 0 is straight out to sea.
const Shaders = (() => {
const HEAD = `#version 300 es
precision highp float; precision highp int; precision highp sampler2D; precision highp sampler3D; precision highp sampler2DArray;
const float PI = 3.14159265;
float hash1(float n) { return fract(sin(n * 127.1) * 43758.5453); }
float remap(float v, float a, float b) { return clamp((v - a) / (b - a), 0., 1.); }
`;
const QUAD = `#version 300 es
in vec2 p; void main() { gl_Position = vec4(p, 0., 1.); }`;

const RANDOM = `
uvec3 pcg(uvec3 v) { v = v * 1664525u + 1013904223u; v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y; v ^= v >> 16u;
  v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y; return v; }
vec3 rnd(ivec3 p) { return vec3(pcg(uvec3(p + 1000))) / 4294967295.; }
float worley(vec3 p, int f) {                          // repeats after 1, bright at the cell centers
  p *= float(f); ivec3 c = ivec3(floor(p)); vec3 r = fract(p); float d = 9.;
  for (int x = -1; x <= 1; x++) for (int y = -1; y <= 1; y++) for (int z = -1; z <= 1; z++) {
    ivec3 o = ivec3(x, y, z); vec3 q = vec3(o) + rnd((c + o + f) % f + f * 57) - r; d = min(d, dot(q, q)); }
  return 1. - min(sqrt(d), 1.);
}
float perlin(vec3 p, int f) {
  p *= float(f); ivec3 c = ivec3(floor(p)); vec3 r = fract(p), u = r * r * r * (r * (r * 6. - 15.) + 10.); float v[8];
  for (int i = 0; i < 8; i++) { ivec3 o = ivec3(i & 1, (i >> 1) & 1, i >> 2); v[i] = dot(normalize(rnd((c + o) % f + f * 91) - .5), r - vec3(o)); }
  return mix(mix(mix(v[0], v[1], u.x), mix(v[2], v[3], u.x), u.y), mix(mix(v[4], v[5], u.x), mix(v[6], v[7], u.x), u.y), u.z);
}
float perlins(vec3 p, int f) { float s = 0., a = .5; for (int i = 0; i < 5; i++) { s += a * perlin(p, f); f *= 2; a *= .52; } return s; }
`;

// Made once: cloud noise (3D) and surface noise (2D)
const NOISE3 = HEAD + RANDOM + `
uniform float uSlice, uSize; out vec4 o;
void main() {
  vec3 p = vec3(gl_FragCoord.xy, uSlice + .5) / uSize;
  float low = worley(p, 4) * .625 + worley(p, 8) * .25 + worley(p, 16) * .125;
  float puffy = remap(perlins(p, 4) * .9 + .5, low - 1., 1.);
  o = vec4(puffy, low, worley(p, 10) * .6 + worley(p, 20) * .3 + worley(p, 31) * .1, perlins(p + .37, 3) + .5);
}`;
const NOISE2 = HEAD + RANDOM + `
uniform float uSize; out vec4 o;
void main() {
  vec3 p = vec3(gl_FragCoord.xy / uSize, .31), w = p + .035 * vec3(perlins(p, 5), perlins(p + .5, 5), 0.);
  float lace = 1. - (worley(vec3(w.xy, .5 / 9.), 9) * .55 + worley(vec3(w.xy, .5 / 21.), 21) * .45);
  o = vec4(perlins(p, 6) + .5, lace, perlins(p + .2, 40) + .5, perlins(p + .7, 3) + .5);
}`;

// Small wind waves, three tiles of different size. Slopes and their squares, so distance blurs them correctly
const WAVES = HEAD + `
uniform vec4 uWave[44]; uniform float uSize; out vec4 o;    // kx, kz, phase, height
void main() {
  vec2 p = gl_FragCoord.xy / uSize; float h = 0.; vec2 s = vec2(0.);
  for (int i = 0; i < 44; i++) { vec4 w = uWave[i]; float a = dot(w.xy, p) * 2. * PI + w.z; h += w.w * sin(a); s += w.xy * w.w * cos(a); }
  o = vec4(h, s, dot(s, s));
}`;

const AIR = `
const float EARTH = 6371e3;
const vec3 RAYLEIGH = vec3(5.8, 13.5, 33.1) * 1e-6, OZONE = vec3(.65, 1.88, .085) * 1e-6;
uniform float uHaze;                                    // scattering by haze per meter
float shell(float h, float mu, float top) { float r = EARTH + h, b = r * mu, c = r * r - (EARTH + top) * (EARTH + top); return -b + sqrt(max(b * b - c, 0.)); }
bool ground(float h, float mu) { float r = EARTH + h; return mu < 0. && r * r * (1. - mu * mu) < EARTH * EARTH; }
vec3 density(float h) { h = max(h, 0.); return vec3(exp(-h / 8000.), exp(-h / 1300.), max(0., 1. - abs(h - 25e3) / 15e3)); }
vec3 sunThrough(float h, float mu) {
  float r = EARTH + h, miss = r * sqrt(max(1. - mu * mu, 0.)) - EARTH;     // how far the ray clears the ground
  float open = mu > 0. ? 1. : smoothstep(-9e3, 6e3, miss);
  if (open <= 0.) return vec3(0.);
  float len = shell(h, mu, 80e3), st = len / 8.; vec3 d = vec3(0.);
  for (int i = 0; i < 8; i++) { float t = (float(i) + .5) * st; d += density(sqrt(r * r + t * t + 2. * r * t * mu) - EARTH); }
  d *= st; return open * exp(-min(RAYLEIGH * d.x + uHaze * 1.1 * d.y + OZONE * d.z, 60.));
}
float hg(float c, float g) { float g2 = g * g; return (1. - g2) / (4. * PI * pow(1. + g2 - 2. * g * c, 1.5)); }
`;

// The whole sky into a map: color, and how much of the sun and stars gets through. Drawn a strip at a time.
const SKY = HEAD + AIR + `
uniform vec2 uMap; uniform float uMapAz, uMapSpan, uTime;
uniform vec3 uSun, uMoon; uniform vec3 uSunI, uMoonI, uNight, uTown;
uniform vec3 uSunLow, uSunMid, uSunHigh, uMoonLow, uAmbient;            // light that reaches the clouds
uniform vec3 uCover, uFill, uSheet; uniform vec2 uDrift; uniform float uRain, uUnder;
uniform sampler3D uNoise; uniform sampler2D uSurface;
out vec4 o;
const float BASE = 1000., TOP = 2700.;

float thick(vec3 p, bool fine) {
  float h = (length(p + vec3(0., EARTH, 0.)) - EARTH - BASE) / (TOP - BASE);
  if (h < 0. || h > 1.) return 0.;
  vec3 q = p + vec3(uDrift.x, 0., uDrift.y) + vec3(h * 300., 0., 0.);
  float wide = texture(uNoise, vec3(q.xz / 31000., .3).xzy).a;
  vec4 n = texture(uNoise, q / vec3(9500., 7000., 9500.));
  float cover = clamp(uCover.x * 1.05 + (wide - .5) * 1.1 * (1. - uCover.x) * smoothstep(0., .2, uCover.x), 0., 1.);
  float flat_ = smoothstep(.75, 1., uCover.x);                          // overcast is a flat sheet, not heaps
  float shape = smoothstep(0., .09, h) * mix(smoothstep(1., .25, h), smoothstep(1., .7, h), flat_);
  float d = remap(n.r * .75 + n.g * .35, 1.02 - cover * .86, 1.12 - cover * .35) * shape;
  if (d <= 0.) return 0.;
  if (fine) { float e = texture(uNoise, q / 1900. + .4).b * .55 + texture(uNoise, q / 640.).b * .45; d = remap(d, (1. - e) * .62 * (1. - .6 * flat_) * smoothstep(1., .25, d), 1.); d = min(d * 1.7, 1.); }
  return d;
}
float shade(vec3 p, vec3 l) { float s = 0., t = 45.; for (int i = 0; i < 6; i++) { s += thick(p + l * t, i < 3) * t * .75; t *= 1.75; } return s; }

void main() {
  vec2 uv = gl_FragCoord.xy / uMap;
  float az = uMapAz + (uv.x - .5) * uMapSpan, el = max(uv.y * uv.y * PI * .5, .0006);
  vec3 rd = vec3(sin(az) * cos(el), sin(el), cos(az) * cos(el));
  float cs = dot(rd, uSun), cm = dot(rd, uMoon);

  // Clear air
  float len = shell(20., rd.y, 80e3); vec3 col = vec3(0.), depth = vec3(0.), many = vec3(0.); float last = 0.;
  float pr = .0597 * (1. + cs * cs), pm = mix(hg(cs, .74), hg(cs, .92), .06), prm = .0597 * (1. + cm * cm), pmm = hg(cm, .76);
  bool moonlit = uMoonI.g > 1e-5;
  for (int i = 0; i < 22; i++) {
    float f = (float(i) + 1.) / 22., t = len * f * f, dt = t - last, m = last + dt * .5; last = t;
    float r = EARTH + 20., hh = sqrt(r * r + m * m + 2. * r * m * rd.y), h = hh - EARTH; vec3 d = density(h) * dt; depth += d;
    vec3 up = (vec3(0., r, 0.) + rd * m) / hh, through = exp(-(RAYLEIGH * depth.x + uHaze * 1.1 * depth.y + OZONE * depth.z));
    vec3 s = sunThrough(h, dot(up, uSun)) * uSunI * mix(uUnder, 1., smoothstep(1200., 2600., h));
    col += through * s * (RAYLEIGH * d.x * pr + uHaze * d.y * pm);
    many += through * s * (RAYLEIGH * d.x + uHaze * d.y);
    if (moonlit) { vec3 k = sunThrough(h, dot(up, uMoon)) * uMoonI; col += through * k * (RAYLEIGH * d.x * prm + uHaze * d.y * pmm); many += through * k * (RAYLEIGH * d.x + uHaze * d.y); }
  }
  col += many * .022 * vec3(.85, 1., 1.15);                               // light scattered more than once
  vec3 clear = exp(-(RAYLEIGH * depth.x + uHaze * 1.1 * depth.y + OZONE * depth.z));
  col += uFill * (1. - clear) * .85;
  col += uNight * (1. + 1.6 * exp(-el * 9.)) + uTown * exp(-el * 6.) * (.35 + .65 * smoothstep(.3, 1.3, abs(az)));
  float pass = clear.g;

  // High and middle clouds, flat sheets
  float jitter = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(.06711056, .00583715))));
  for (int k = 0; k < 2; k++) {
    float H = k == 0 ? 8500. : 4200., cover = k == 0 ? uCover.z : uCover.y;
    if (cover < .02) continue;
    float t = shell(20., rd.y, H); vec2 q = (rd * t).xz + uDrift * (k == 0 ? 2.2 : 1.5); float a;
    if (k == 0) {
      vec2 w = q + 2600. * (texture(uSurface, q / 90000.).ra - .5); w = mat2(.82, .57, -.57, .82) * w;
      float streak = texture(uSurface, w / vec2(110000., 21000.)).r * .52 + texture(uSurface, w / vec2(41000., 7300.)).r * .27 + texture(uSurface, w / vec2(14000., 3100.)).r * .14 + texture(uSurface, w / vec2(5200., 1500.)).r * .07;
      a = remap(streak + (texture(uSurface, q / 140000.).a - .5) * .5, .72 - cover * .42, 1.12 - cover * .22); a = a * a * (3. - 2. * a) * .62;
    } else {
      float lumps = texture(uSurface, q / 21000.).r * .5 + texture(uSurface, q / 6100. + .3).r * .3 + (1. - texture(uSurface, q / 5200.).g) * .2;
      a = remap(lumps + (texture(uSurface, q / 60000.).a - .5) * .5, .80 - cover * .55, 1.06 - cover * .42) * .92 * smoothstep(.04, .3, cover);
    }
    a *= exp(-t / 160e3);
    float fwd = k == 0 ? hg(cs, .6) * 1.1 + .075 : hg(cs, .55) * 1.3 + .07;
    vec3 light = (k == 0 ? uSunHigh : uSunMid) * fwd + uAmbient * (k == 0 ? .55 : .7) + uMoonLow * (hg(cm, .6) * 2. + .06) + uTown * .35;
    vec3 veil = exp(-(RAYLEIGH * 6000. + uHaze * 900.) * min(t / 28e3, 3.));
    col = mix(col, light * veil + col * (1. - veil), a); pass *= 1. - a * (k == 0 ? .75 : .97);
  }

  // Low clouds, with depth
  if (uCover.x > .015) {
    float a = shell(20., rd.y, BASE), b = min(shell(20., rd.y, TOP), a + 16000.), wide_ = (b - a) / 40., slim = clamp(wide_ * .22, 22., 90.), st = wide_, t = a + slim * jitter, empty = 0.;
    vec3 sum = vec3(0.); float T = 1., where_ = 0., weight = 0.;
    float ph = mix(hg(cs, .72), hg(cs, -.15), .35) * 1.0, phm = mix(hg(cm, .7), hg(cm, -.15), .4);
    for (int i = 0; i < 150 && T > .02 && t < b; i++, t += st) {
      vec3 p = rd * t + vec3(0., 20., 0.);
      if (st == wide_) { if (thick(p, false) > 0.) { t -= wide_ + slim; st = slim; empty = 0.; } continue; }
      float d = thick(p, true); if (d <= 0.) { if (++empty > 7.) st = wide_; continue; } empty = 0.;
      float h = (length(p + vec3(0., EARTH, 0.)) - EARTH - BASE) / (TOP - BASE), ext = .021 * d;
      float ds = shade(p, uSun.y > -.06 ? normalize(uSun + vec3(0., .02, 0.)) : uMoon) * .021;
      float beer = max(exp(-ds), .28 * exp(-ds * .24)), powder = 1. - .75 * exp(-ds * 2.2 - d * 2.5);
      vec3 s = uSunLow * (ph * beer * 2.6 * powder + .035 * exp(-ds * .1)) + uMoonLow * (phm * beer * 2.6 + .03)
        + uAmbient * mix(.32, .85, h) * (1. - .45 * uRain) + uTown * .5 * (1. - h);
      s = mix(s, uSheet * (.50 + 1.05 * exp(-ds * .16)) + uTown * .5, smoothstep(.72, 1., uCover.x) * .92);
      float tr = exp(-ext * st); sum += T * s * (1. - tr); where_ += t * T * (1. - tr); weight += T * (1. - tr); T *= tr;
    }
    float dist = weight > 0. ? where_ / weight : a;
    vec3 veil = exp(-(RAYLEIGH * .8 + uHaze * .75) * dist);
    col = col * T + sum * veil + mix(col, uSheet * 1.05 + uTown * .4, smoothstep(.72, 1., uCover.x)) * (1. - T) * (1. - veil); pass *= T;
  }
  o = vec4(min(col, 60.), pass);
}`;

const VIEW = `
uniform vec2 uRes; uniform float uViewAz, uSpan, uHorizon, uMapAz, uMapSpan, uMix;
uniform sampler2D uSkyA, uSkyB; uniform vec4 uMoved;          // how far the clouds went since each map
vec2 spot(float az, float el, vec2 moved) {
  float away = 1500. / tan(el); vec2 p = vec2(sin(az), cos(az)) * away + moved;
  float d = mod(atan(p.x, p.y) - uMapAz + PI, 2. * PI) - PI;
  return vec2(clamp(d / uMapSpan + .5, .002, .998), sqrt(atan(1500., length(p)) / (PI * .5)));
}
vec4 sky(float az, float el, float lod) {
  el = clamp(el, .0006, 1.55); return mix(textureLod(uSkyA, spot(az, el, uMoved.xy), lod), textureLod(uSkyB, spot(az, el, uMoved.zw), lod), uMix);
}
vec3 film(vec3 c) {                                       // brightness to screen, bright colors fade to white
  c = mat3(.59719, .076, .0284, .35458, .90834, .13383, .04823, .01566, .83777) * c;
  c = (c * (c + .0245786) - .000090537) / (c * (.983729 * c + .4329510) + .238081);
  c = mat3(1.60475, -.10208, -.00327, -.53108, 1.10813, -.07276, -.07367, -.00605, 1.07602) * c;
  return pow(clamp(c, 0., 1.), vec3(1. / 2.2));
}
`;

const SCENE = HEAD + AIR + VIEW + `
uniform float uTime, uBeat, uTide, uWet, uSwell, uPeriod, uSide, uWind, uVisible, uRain, uFlash, uFlashAz, uExposed;
uniform vec3 uPulse;                                      // the wave at the beach: how far in its cycle, when it came, seconds to the next
uniform vec3 uSun, uMoon, uSunI, uMoonI, uSunGround, uMoonGround, uMoonPhase, uAmbient, uTown; uniform float uSunDirect, uMoonSize;
uniform sampler2DArray uWaves; uniform sampler2D uSurface; uniform vec4 uTile; uniform float uIsland[64]; uniform vec2 uIslandAz;
uniform vec4 uBoat[4];
out vec4 o;
const float HIGH = 22., SLOPE = .05, SHORE = 104.;        // eye level, steepness of the beach, distance to the middle waterline

vec4 surf(vec2 p) { return texture(uSurface, p); }
float sand(vec2 p) {
  float z = p.y - SHORE;
  return -SLOPE * z + .16 * sin(p.x * .083 + .6 * sin(p.x * .021)) * exp(-z * z / 900.) + .3 * sin(p.x * .013 + 2.) - .012 * max(z - 60., 0.);
}
float late(float x) { return 1.3 * sin(x * .0093 + .7) + .8 * sin(x * .0231 + 2.1) + .35 * sin(x * .061 + 4.) + uSide * x * .018; }     // seconds
// Seconds a wave still needs to the beach. Waves slow down in shallow water
float travel(float z) { const float g = 9.81 * SLOPE, zc = 150.; z = max(z, 0.); return z < zc ? 2. * sqrt(z / g) : 2. * sqrt(zc / g) + (z - zc) / 8.6; }
// One number per wave, 0 to 1. Everything made from it repeats at 1, so waves keep their size when the number starts over
float waveMark(float n) { return (uPulse.y + n * uPulse.z) / 4096.; }
float size(float n, float x) { float m = waveMark(n), a = m * 2. * PI; return uSwell * (.675 + .22 * sin(a * 85.) + .18 * sin(a * 197. + 1.) + .12 * sin(a * 35. + 4.)) * (.45 + 1.1 * textureLod(uSurface, vec2(x / 620., m * 171.), 1.).a); }

// Height of the water at p; foam in y; how far the wave is broken in z
vec3 water(vec2 p) {
  float z = p.y - (SHORE - uTide / SLOPE);               // distance out from the still waterline
  float depth = max(z * SLOPE, 0.), q = uPulse.x + (travel(z) + late(p.x)) / uPeriod, n = floor(q), u = q - n;
  float H = size(n, p.x), broken = smoothstep(H * 1.75, H * 1.05, depth), h = min(H * (1. + .5 * smoothstep(9., 2., depth)), .72 * depth + .04);
  float c = mix(.5, .10, smoothstep(H * 4., H * 1.1, depth));
  float s = u < c ? .5 - .5 * cos(PI * u / c) : pow(1. - (u - c) / (1. - c), mix(1.4, 2.6, broken)); s = u < c ? pow(s, mix(1.3, .7, broken)) : s;
  float low = .33 * min(uSwell * .62 * (1. + .5 * smoothstep(9., 2., depth)), .72 * depth + .04), eta = uTide + h * s - low;      // the same trough for every wave, or a seam shows
  float age = (u - c) * uPeriod, foam = broken * smoothstep(c * .35, c, u) * (age < 0. ? 1. : .25 + .75 * exp(-age * .5)) * smoothstep(-.4, .15, depth);
  foam *= smoothstep(uPeriod, uPeriod * .45, age);
  // The last of each wave runs up the sand and back down
  float q0 = uPulse.x + late(p.x) / uPeriod - .1; float n0 = floor(q0), v = q0 - n0;
  float up = (.2 + .42 * size(n0, p.x)) * sin(PI * pow(v, .62)) * (.85 + .3 * textureLod(uSurface, vec2(p.x / 47., waveMark(n0) * 145.), 0.).r);
  float g = sand(p), film = uTide + up - g;
  if (film > 0. && z < 14.) {
    float thin = g + min(film * .3, .25) * smoothstep(14., 4., z); 
    float came = smoothstep(0., .13, v - .06 * smoothstep(3., -8., z)), edge = exp(-film / .035) * mix(.35, 1., came * smoothstep(.9, .3, v));      // nothing may jump when the next wave takes over
    foam = max(foam * smoothstep(-3., 1.5, z), max(edge, came * smoothstep(9., 1., z) * (.75 * exp(-v * 3.2) * smoothstep(.0, .06, film) + .22 * smoothstep(.95, .2, v))));
    eta = max(eta, thin);
  }
  return vec3(eta, foam, broken);
}

vec3 sunGlint(vec3 v, vec2 mean, float var_, vec3 l, vec3 light, float fresnel) {
  vec3 h = normalize(l + v); if (h.y <= 0. || l.y < -.02) return vec3(0.);
  vec2 d = -h.xz / h.y - mean; float p = exp(-dot(d, d) / (2. * var_)) / (2. * PI * var_);
  vec3 g = light * p * fresnel / (4. * pow(h.y, 4.) * max(v.y, .05)); return g / (1. + .035 * max(g.r, max(g.g, g.b)));
}

float island(float az) {
  float f = (az - uIslandAz.x) / (uIslandAz.y - uIslandAz.x) * 63.; if (f <= 0. || f >= 63.) return 0.;
  int i = int(f); float h = mix(uIsland[i], uIsland[i + 1], fract(f));
  return h * (1. + .10 * (textureLod(uSurface, vec2(az * 9., .3), 0.).r - .5) + .10 * (textureLod(uSurface, vec2(az * 37., .7), 0.).r - .5));
}

vec3 moonFace(vec3 rd, vec3 trans, inout vec3 col, float pass) {
  vec3 right = normalize(cross(vec3(0., 1., 0.), uMoon)), up = cross(uMoon, right); vec2 q = vec2(dot(rd, right), dot(rd, up)) / uMoonSize; float r = length(q);
  if (r < 1.02 && dot(rd, uMoon) > 0.) {
    float z = sqrt(max(1. - r * r, 0.)); vec3 n = right * q.x + up * q.y - uMoon * z;
    float lit = smoothstep(-.03, .22, dot(n, uMoonPhase)), sea = texture(uSurface, q * .11 + .37).a * .7 + texture(uSurface, q * .33 + .1).r * .3;
    col += pass * trans * (lit * mix(.42, 1.05, smoothstep(.36, .62, sea)) + .006) * smoothstep(1.02, .97, r) * vec3(1., .97, .9);
  }
  return col;
}

void main() {
  vec2 px = gl_FragCoord.xy; float per = uSpan / uRes.x, az = uViewAz + (px.x - .5 * uRes.x) * per, ty = (px.y - uHorizon * uRes.y) * per;
  vec3 rd = normalize(vec3(sin(az), ty, cos(az))), col; float el = atan(ty);
  float ext = 3. / uVisible;
  vec3 far_ = sky(az, .012, 4.).rgb, soft = sky(az, .25, 5.).rgb;
  float foggy = smoothstep(9000., 1500., uVisible); vec3 fogCol = uAmbient * vec3(.92, .95, 1.) + uTown * .3, hor = mix(far_, fogCol, foggy);
  float grain = fract(52.9829189 * fract(dot(px + 5.588238 * mod(floor(uTime * 30.), 64.), vec2(.06711056, .00583715))));

  // ---- Sky
  vec4 s = sky(az, max(el, .0008), 0.); col = s.rgb;
  float land = island(az), ridge = smoothstep(-.7, .7, (land - el) / per);
  if (ty > -per) {
    float cs = dot(rd, uSun), ang = acos(clamp(cs, -1., 1.)); vec3 trans = ang < .45 || dot(rd, uMoon) > .9 ? sunThrough(20., rd.y) : vec3(0.);
    const float disc = .0062;
    if (uSun.y > -.03) {
      col += s.a * uSunI * trans * 5. * smoothstep(disc + per, disc - per, ang) * (.55 + .45 * sqrt(max(1. - ang * ang / (disc * disc), 0.)));
      col += s.a * uSunI * trans * (.010 * exp(-ang * 22.) + .06 * exp(-ang * 90.));
    }
    if (uMoonGround.g + uExposed > 0.) { vec3 m = vec3(0.); moonFace(rd, trans, m, s.a); col += m * uExposed * 3.; float am = acos(clamp(dot(rd, uMoon), -1., 1.)); col += s.a * uMoonI * trans * (.05 * exp(-am * 30.) + .18 * exp(-am * 110.)); }
    // Lightning lights the clouds from inside
    float bolt = exp(-pow((az - uFlashAz) * 3.2, 2.)) * exp(-el * 2.2); col += uFlash * vec3(.62, .72, 1.) * (1. - s.a) * (bolt * 1.6 + .12);
    float fog = 1. - exp(-ext * 260. / max(rd.y, .004)); fog *= foggy;
    if (land > 0.) {
      float dist = 54e3, clear = exp(-dist * min(uHaze * .30 + 5.5e-6 * smoothstep(-.02, .15, uSun.y) + max(ext - 1.2e-4, 0.) * .5, 1e-3));
      vec3 rock = (uAmbient * .035 + uSunGround * max(dot(uSun, normalize(vec3(-sin(az), .7, -cos(az)))), 0.) * .022) * (.8 + .5 * textureLod(uSurface, vec2(az * 14., el * 60.), 0.).r);
      col = mix(col, rock, ridge * clear);
    }
    col = mix(col, fogCol, fog);
  }

  // ---- Sea and beach
  if (ty < 0.) {
    float down = -rd.y, t; vec3 ro = vec3(0., HIGH, 0.);
    float tg = (HIGH - SLOPE * SHORE) / max(down - SLOPE * rd.z, 1e-5); if (down - SLOPE * rd.z <= 1e-5) tg = 1e7;
    float top = uTide + uSwell * 1.4 + .3, t0 = (HIGH - top) / down, t1 = min((HIGH - uTide + uSwell * .7 + .2) / down, tg + 9. / down * .1 + 6.);
    float fade = smoothstep(2500., 700., t0); vec3 w = vec3(uTide, 0., 0.); bool wet = true; t = (HIGH - uTide) / down;
    if (fade > 0.) {
      float a = t0, b = max(t1, t0 + .5), st = (b - a) / 11., last = a; t = b;
      for (int i = 0; i < 11; i++) {
        a += st; vec3 p = ro + rd * a; float h = max(water(p.xz).x, sand(p.xz));
        if (p.y < h) { float lo = last, hi = a; for (int k = 0; k < 4; k++) { float m = .5 * (lo + hi); p = ro + rd * m; h = max(water(p.xz).x, sand(p.xz)); if (p.y < h) hi = m; else lo = m; } t = hi; break; }
        last = a;
      }
      float flat_ = (HIGH - uTide) / down; if (t0 > 900.) t = mix(flat_, t, fade);
    }
    vec3 p = ro + rd * t, v = -rd; vec2 q = p.xz; w = water(q); float g = sand(q), depth = w.x - g; wet = depth > .004;
    // What one pixel covers on the ground, sideways and away
    float side = t * per; vec2 ax = vec2(rd.z, -rd.x) / max(length(rd.xz), 1e-4) * side, ay = normalize(rd.xz) * side / max(down, .004);
    vec4 mark = textureGrad(uSurface, q / 23., ax / 23., ay / 23.), wide = textureGrad(uSurface, q / 190., ax / 190., ay / 190.);
    float haze = exp(-t * max(ext * .8, uHaze * .6)); vec3 light = uAmbient * PI * .9;
    vec3 ground_ = vec3(0.);
    {                                                       // sand, also seen through shallow water
      vec4 fine = .5 * (textureGrad(uSurface, q / 2.7, ax / 2.7, ay / 2.7) + textureGrad(uSurface, mat2(.8, .6, -.6, .8) * q / 4.3, mat2(.8, .6, -.6, .8) * ax / 4.3, mat2(.8, .6, -.6, .8) * ay / 4.3));
      float damp = smoothstep(.22, -.05, g - uWet - .06 * (wide.r - .5)), shine = smoothstep(.10, -.02, g - max(uWet - .25, uTide + .12));
      vec3 dry = vec3(.40, .335, .25) * (.78 + .44 * fine.b) * (.90 + .20 * mark.r) * (.88 + .24 * wide.r) * (1. - .45 * smoothstep(.5, .72, mark.g * .6 + fine.g * .5) * exp(-pow((g - uWet - .22 - .25 * (wide.a - .5)) / .035, 2.)));
      vec3 base = dry * mix(1., .38, damp);
      vec2 tilt = (fine.br - .5) * .26 + (mark.ra - .5) * .10 + (wide.ra - .5) * .10; vec3 n = normalize(vec3(tilt.x * (1. - .8 * damp), 1., tilt.y * (1. - .8 * damp)));
      ground_ = base / PI * (light + uSunGround * max(dot(n, uSun), 0.) + uMoonGround * max(dot(n, uMoon), 0.));
      float f = (.02 + .98 * pow(1. - max(down, 0.), 5.)) * mix(damp * .25, 1., shine); vec3 r = reflect(rd, normalize(mix(vec3(0., 1., 0.), n, .10)));
      ground_ = mix(ground_, sky(atan(r.x, r.z), asin(clamp(r.y, .01, 1.)), 4.).rgb, clamp(f * 1.25, 0., 1.));
    }
    if (!wet) col = ground_;
    else {
      float e = max(.12, t * .0035) , calm = smoothstep(.02, 1.4, depth), near = fade;
      vec2 big = near > 0. ? (vec2(water(q + vec2(e, 0.)).x, water(q + vec2(0., e)).x) - w.x) / e * near : vec2(0.);
      if (depth < .3) big *= .35;
      vec2 sl = vec2(0.), qw = q + 34. * (textureGrad(uSurface, q / 830., ax / 830., ay / 830.).ra - .5) + 5. * (wide.ar - .5); float var_ = 0., hgt = 0.;
      for (int i = 0; i < 3; i++) {
        float L = uTile[i]; mat2 m = i == 1 ? mat2(.8, .6, -.6, .8) : i == 2 ? mat2(.6, -.8, .8, .6) : mat2(1.); vec4 k = textureGrad(uWaves, vec3(m * qw / L, float(i)), m * ax / L, m * ay / L);
        sl += k.yz * m; var_ += max(k.w - dot(k.yz, k.yz), 0.); if (i == 0) hgt = k.x;
      }
      float gust = .55 + .9 * wide.a; sl *= calm * gust; var_ = var_ * calm * gust * gust + .00012 + .004 * uRain;
      float swellVar = uSwell * uSwell * .00035 * (1. - near); var_ += swellVar;
      vec2 mean = big + sl; float len = length(mean); if (len > 1.2) mean *= 1.2 / len;
      vec3 n = normalize(vec3(-mean.x, 1., -mean.y)); float nv = max(dot(n, v), .015), sig = sqrt(var_);
      float f = .02 + .98 * pow(1. - nv, 5. * exp(-2.69 * sig)) / (1. + 22.7 * pow(sig, 1.5));
      vec3 r = reflect(rd, n); r.y = abs(r.y) + sig * .85 * (1. - min(abs(r.y) * 2., 1.)); r = normalize(r);
      vec3 mirror = sky(atan(r.x, r.z), asin(clamp(r.y, .006, 1.)), clamp(2.6 + sig * 24., 2.6, 6.5)).rgb;

      vec3 direct = uSunGround * max(uSun.y, 0.) + uMoonGround * max(uMoon.y, 0.), down_ = light + direct;
      float shallow = exp(-max(depth, 0.) * .32), murk = smoothstep(260., 30., q.y - SHORE);
      vec3 body = mix(vec3(.0016, .0088, .0135), vec3(.010, .030, .029), murk * .8) * down_;
      float crest = clamp((w.x - uTide) / max(uSwell, .3), 0., 1.2);
      body += (uSunGround * pow(max(dot(rd, uSun), 0.), 3.) * .05 + light * .012) * vec3(.10, .55, .45) * crest * crest * near * (1. - w.y);
      vec3 seen = exp(-max(depth, 0.) / max(nv, .25) * vec3(1.15, .62, .70)); body = body * (1. - seen * .85) + ground_ * seen;
      col = mix(body, mirror, f);
      vec4 spark = texture(uSurface, vec2(az * 23., px.y * per * 31.) + vec2(uTime * .013, -uTime * .021)), spark2 = texture(uSurface, vec2(az * 17. + .3, px.y * per * 43.) - vec2(uTime * .017, uTime * .011));
      float twinkle = mix(1., .30 + 5.5 * smoothstep(.56, .80, spark.b * .5 + spark2.b * .5 + .1 * (mean.y + mean.x)), smoothstep(60., 500., t) * .85);
      col += (sunGlint(v, mean, max(var_, .0006), uSun, uSunGround, f) * (1. - .8 * w.y) + sunGlint(v, mean, max(var_, .0030), uMoon, uMoonGround * .40, f)) * twinkle * mix(.12, .62, calm);

      // Foam: broken waves, the edge on the sand, whitecaps in wind
      float drift = uTime * .05; vec4 lace = textureGrad(uSurface, q / 7.3 + vec2(0., drift * .22), ax / 7.3, ay / 7.3), big_ = textureGrad(uSurface, q / 31. - vec2(0., drift * .05), ax / 31., ay / 31.);
      float pattern = lace.g * .62 + big_.g * .3 + lace.b * .16, amount = w.y * (.42 + .62 * big_.r) * (.62 + .75 * textureLod(uSurface, vec2(q.x / 210., waveMark(floor(uPulse.x + (travel(q.y - SHORE + uTide / SLOPE) + late(q.x)) / uPeriod)) * 79.), 2.).r);
      float foam = smoothstep(1.02 - amount, 1.34 - amount * 1.05, pattern + .18);
      float caps = clamp((uWind - 5.5) * .012, 0., .16) * calm; float crestline = textureGrad(uSurface, q / vec2(39., 13.) + vec2(uTime * .018, uTime * .03), ax / 39., ay / 13.).r;
      foam = max(foam, smoothstep(.80 - caps * 1.9, .93 - caps, crestline + hgt * .10) * step(.001, caps) * .8);
      vec3 white = vec3(.86, .88, .9) / PI * (light + uSunGround * (max(uSun.y, 0.) * .7 + .3 * max(dot(n, uSun), 0.)) + uMoonGround * max(uMoon.y, .1)) * (.72 + .4 * lace.r);
      col = mix(col, white, clamp(foam, 0., 1.) * .93);
    }
    col = mix(hor, col, haze); col = mix(col, hor, max(smoothstep(-.012, 0., ty) * .5 * smoothstep(1., .2, haze + .1), smoothstep(-per, 0., ty) * .5));
  }
  // Boats at night: a light on the horizon and its broken reflection
  for (int i = 0; i < 4; i++) {
    vec4 b = uBoat[i]; if (b.w <= 0.) continue; float dx = (az - b.x) / per, dy = (ty + .0006) / per;
    vec3 c = mix(vec3(1., .72, .36), vec3(1., .95, .85), b.z); col += b.w * c * exp(-(dx * dx + dy * dy) * .22);
    if (ty < 0.) col += b.w * .16 * c * exp(-dx * dx * .05) * exp(dy * .045) * step(.45, texture(uSurface, vec2(b.x * 3., ty * 130. + uTime * .12)).r + .1 * sin(dx + uTime * 3.));
  }

  // ---- Rain in front of everything
  if (uRain > .01) {
    float streaks = 0.; vec2 q = px / uRes.y;
    for (int i = 0; i < 3; i++) { float k = 1. + float(i) * .8; vec2 r = vec2(q.x * 60. * k + q.y * (4. + uWind * .5) * k, q.y * 2.2 * k + uBeat * (4.25 - float(i) * .5)); float id = hash1(floor(r.x) + float(i) * 91.); vec2 f = vec2(fract(r.x) - .5, fract(r.y + id * 7.));
      streaks += smoothstep(.13, 0., abs(f.x)) * smoothstep(0., .25, f.y) * smoothstep(.5, .25, f.y) * step(1. - .42 * uRain, hash1(mod(floor(r.y + id * 7.), 64.) * 3.7 + id * 51.)) / k; }
    col += streaks * (soft * .16 + uFlash * .05);
  }
  col *= 1. + uFlash * .12;
  vec2 c = px / uRes - .5; col *= 1. - .22 * dot(c, c) * 1.4;
  o = vec4(film(col) + (grain - .5) / 255. * 1.6, 1.);
}`;

// Stars and planets as points, placed by the real sky
const STAR = HEAD + VIEW + `
in vec4 star; uniform float uSidereal, uLat, uTime, uShore, uScale, uDark, uLift; out vec4 tint;
void main() {
  float h = uSidereal - star.x, sd = sin(star.y), cd = cos(star.y), sf = sin(uLat), cf = cos(uLat);
  float el = asin(sd * sf + cd * cf * cos(h)), az = atan(-cd * sin(h), sd * cf - cd * cos(h) * sf);
  float deg = degrees(el); if (deg > -1.) el += radians(1.02 / tan(radians(deg + 10.3 / (deg + 5.11))) / 60.);
  float d = mod(az - uShore - uViewAz + PI, 2. * PI) - PI; vec2 q = vec2(d / uSpan + .5, tan(el) / uSpan * uRes.x / uRes.y + uHorizon);
  float pass = el > .001 ? sky(d + uViewAz, el, 1.).a : 0.;
  float flux = pow(10., -.4 * (star.z - 2.7)) * pass * uDark, twinkle = 1. + .35 * exp(-el * 5.) * sin(uTime * (5. + 4. * fract(star.x * 91.)) + star.y * 300.);
  float bright = pow(flux * twinkle, .55); vec3 c = mix(vec3(.68, .80, 1.), vec3(1., .72, .46), smoothstep(-.2, 1.7, star.w));
  gl_PointSize = max(uScale * clamp(3. + 2.3 * bright, 3., 13.), 1.8); tint = vec4(c, min(bright * 1.6, 1.6));
  gl_Position = el < .001 || abs(d) > uSpan * .55 || bright < .012 ? vec4(2., 2., 0., 1.) : vec4(q * 2. - 1., 0., 1.);
}`;
const STARDOT = HEAD + `
in vec4 tint; out vec4 o;
void main() { vec2 q = gl_PointCoord * 2. - 1.; float r = dot(q, q); o = vec4(tint.rgb * tint.a * exp(-r * 3.2) * smoothstep(1., .5, r), 0.); }`;

const COPY = HEAD + `uniform sampler2D uKept; out vec4 o; void main() { o = vec4(texelFetch(uKept, ivec2(gl_FragCoord.xy), 0).rgb, 1.); }`;

// Pelicans: flat pictures in the air, lit by the same sun and sky as the sand
const BIRD = `#version 300 es
precision highp float;
uniform vec4 uBird[8], uWing[8]; uniform vec2 uRes; uniform float uViewAz, uSpan, uHorizon; out vec3 at; out vec2 blend; out float az;
void main() {
  vec4 b = uBird[gl_InstanceID], w = uWing[gl_InstanceID]; vec2 c = vec2(gl_VertexID & 1, gl_VertexID >> 1) * 2. - 1.;
  float wide = uRes.x / uRes.y; az = b.x; at = vec3(c.x * sign(w.w) * .5 + .5, .5 - c.y * .5, w.x); blend = vec2(w.y, w.z);
  vec2 q = vec2((b.x - uViewAz + c.x * b.z * abs(w.w)) / uSpan + .5, (b.y + c.y * b.z) / uSpan * wide + uHorizon);
  gl_Position = vec4(q * 2. - 1., 0., 1.);
}`;
const BIRDDOT = HEAD + VIEW + `
precision highp sampler2DArray;
in vec3 at; in vec2 blend; in float az; uniform sampler2DArray uPelican; uniform float uHaze, uVisible, uFlash, uSeen, uAway;
uniform vec3 uSun, uMoon, uSunGround, uMoonGround, uAmbient, uTown; out vec4 o;
void main() {
  vec4 p = mix(texture(uPelican, at, -.6), texture(uPelican, vec3(at.xy, blend.x), -.6), blend.y); if (p.a < .004) discard;
  vec3 skin = pow(p.rgb / p.a, vec3(2.2)); vec2 back = -vec2(sin(az), cos(az));
  vec2 lit = vec2(max(uSun.y, 0.) * .5 + max(dot(uSun.xz, back), 0.) * .7, max(uMoon.y, 0.) * .5 + max(dot(uMoon.xz, back), 0.) * .7);
  vec3 col = skin / PI * (uAmbient * PI * mix(.95, .6, at.y) + uSunGround * lit.x + uMoonGround * lit.y);
  float ext = 3. / uVisible, foggy = smoothstep(9000., 1500., uVisible);
  col = mix(mix(sky(az, .012, 4.).rgb, uAmbient * vec3(.92, .95, 1.) + uTown * .3, foggy), col, exp(-uAway * max(ext * .8, uHaze * .6))) * (1. + uFlash * .12);
  vec2 c = gl_FragCoord.xy / uRes - .5; col *= 1. - .22 * dot(c, c) * 1.4;
  o = vec4(film(col), 1.) * p.a * uSeen;
}`;

return { QUAD, NOISE3, NOISE2, WAVES, SKY, SCENE, STAR, STARDOT, COPY, BIRD, BIRDDOT };
})();
