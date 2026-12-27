// Where the sun, moon, planets and stars are. Angles in radians, azimuth clockwise from north.
const Astro = (() => {
  const R = Math.PI / 180, { sin, cos, tan, atan2, asin, sqrt } = Math;
  const days = ms => ms / 86400000 - 10957.5;                     // since noon on January 1, 2000
  const tilt = d => (23.4393 - 3.563e-7 * d) * R;
  const sidereal = (d, lon) => (280.46061837 + 360.98564736629 * d + lon) * R;

  function equatorial(lon, lat, d) {
    const e = tilt(d);
    return { ra: atan2(sin(lon) * cos(e) - tan(lat) * sin(e), cos(lon)), dec: asin(sin(lat) * cos(e) + cos(lat) * sin(e) * sin(lon)) };
  }
  function horizon(p, d, lat, lon) {
    const h = sidereal(d, lon) - p.ra, f = lat * R;
    return {
      az: atan2(-cos(p.dec) * sin(h), sin(p.dec) * cos(f) - cos(p.dec) * cos(h) * sin(f)),
      el: asin(sin(p.dec) * sin(f) + cos(p.dec) * cos(f) * cos(h)),
    };
  }
  // The air lifts things near the horizon by about their own width
  function refract(p) {
    const e = p.el / R;
    if (e > -1.5) p.el += R * 1.02 / tan((e + 10.3 / (e + 5.11)) * R) / 60;
    return p;
  }
  function sunLongitude(d) {
    const g = (357.529 + .98560028 * d) * R;
    return (280.459 + .98564736 * d + 1.915 * sin(g) + .020 * sin(2 * g)) * R;
  }
  function sun(ms, lat, lon) {
    const d = days(ms);
    return refract(horizon(equatorial(sunLongitude(d), 0, d), d, lat, lon));
  }
  function moon(ms, lat, lon) {
    const d = days(ms), L = (218.316 + 13.176396 * d) * R, M = (134.963 + 13.064993 * d) * R, F = (93.272 + 13.229350 * d) * R;
    const D = (297.850 + 12.190749 * d) * R, S = (357.529 + .98560028 * d) * R;
    const l = L + R * (6.289 * sin(M) + 1.274 * sin(2 * D - M) + .658 * sin(2 * D) + .214 * sin(2 * M) - .186 * sin(S) - .114 * sin(2 * F));
    const b = R * (5.128 * sin(F) + .281 * sin(M + F) + .278 * sin(M - F) + .173 * sin(2 * D - F));
    const p = horizon(equatorial(l, b, d), d, lat, lon);
    p.el -= .95 * R * cos(p.el);                                  // seen from the ground, not from the Earth's center
    p.lit = (1 - cos(b) * cos(l - sunLongitude(d))) / 2;          // part of the disc that is lit
    return refract(p);
  }

  // JPL's approximate orbits: a, e, inclination, mean longitude, perihelion, node, each with its change per century
  const ORBIT = {
    earth: [1.00000261, .00000562, .01671123, -.00004392, -.00001531, -.01294668, 100.46457166, 35999.37244981, 102.93768193, .32327364, 0, 0],
    venus: [.72333566, .0000039, .00677672, -.00004107, 3.39467605, -.0007889, 181.9790995, 58517.81538729, 131.60246718, .00268329, 76.67984255, -.27769418],
    mars: [1.52371034, .00001847, .0933941, .00007882, 1.84969142, -.00813131, -4.55343205, 19140.30268499, -23.94362959, .44441088, 49.55953891, -.29257343],
    jupiter: [5.202887, -.00011607, .04838624, -.00013253, 1.30439695, -.00183714, 34.39644051, 3034.74612775, 14.72847983, .21252668, 100.47390909, .20469106],
    saturn: [9.53667594, -.0012506, .05386179, -.00050991, 2.48599187, .00193609, 49.95424423, 1222.49362201, 92.59887831, -.41897216, 113.66242448, -.28867794],
  };
  function orbit(name, d) {
    const o = ORBIT[name], t = d / 36525, v = i => o[i] + o[i + 1] * t;
    const a = v(0), e = v(2), inc = v(4) * R, node = v(10) * R, w = v(8) * R - node, m = v(6) * R - v(8) * R;
    let E = m;
    for (let i = 0; i < 8; i++) E -= (E - e * sin(E) - m) / (1 - e * cos(E));
    const x = a * (cos(E) - e), y = a * sqrt(1 - e * e) * sin(E);
    return [
      (cos(w) * cos(node) - sin(w) * sin(node) * cos(inc)) * x + (-sin(w) * cos(node) - cos(w) * sin(node) * cos(inc)) * y,
      (cos(w) * sin(node) + sin(w) * cos(node) * cos(inc)) * x + (-sin(w) * sin(node) + cos(w) * cos(node) * cos(inc)) * y,
      sin(w) * sin(inc) * x + cos(w) * sin(inc) * y];
  }
  const LOOK = { venus: [-4.2, 8], mars: [.6, 15], jupiter: [-2.3, 7], saturn: [.7, 9] };     // magnitude, color index in tenths
  function planets(ms) {
    const d = days(ms), e = orbit('earth', d), precession = 1.3969713 * d / 36525 * R;
    return Object.keys(LOOK).map(name => {
      const p = orbit(name, d), x = p[0] - e[0], y = p[1] - e[1], z = p[2] - e[2];
      return { name, ...equatorial(atan2(y, x) + precession, atan2(z, sqrt(x * x + y * y)), d), mag: LOOK[name][0], bv: LOOK[name][1] };
    });
  }
  return { sun, moon, planets, horizon, refract, sidereal, days };
})();
