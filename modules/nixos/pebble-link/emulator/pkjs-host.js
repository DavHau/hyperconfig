// Runs a face's own phone-side JavaScript in node, for ./face-shot.py.
//   node pkjs-host.js <pebble-js-app.js> <weather.json> <epoch ms the watch shows>
// stdout: one JSON line per Pebble.sendAppMessage {id, msg}; stdin: {ack:id} | {nack:id} | {payload:{..}}.
// The clock, the position and every HTTP answer are canned; nothing goes to the network.
const fs = require('fs'), vm = require('vm'), rl = require('readline');
const [, , jsFile, weatherFile, nowMs, storeFile] = process.argv; // storeFile: keeps localStorage between runs
const t0 = process.hrtime.bigint(), base = Number(nowMs);
const RealDate = Date;
class FakeDate extends RealDate {
  constructor(...a) { if (a.length) super(...a); else super(FakeDate.now()); }
  static now() { return base + Number((process.hrtime.bigint() - t0) / 1000000n); }
}
const log = (...a) => process.stderr.write(a.map(x => typeof x === 'string' ? x : JSON.stringify(x)).join(' ').slice(0, 1500) + '\n');
const store = storeFile && fs.existsSync(storeFile) ? JSON.parse(fs.readFileSync(storeFile, 'utf8')) : {};
const localStorage = {
  getItem: k => Object.prototype.hasOwnProperty.call(store, k) ? store[k] : null,
  setItem: (k, v) => { store[k] = String(v); }, removeItem: k => { delete store[k]; },
  clear: () => { for (const k in store) delete store[k]; }, key: i => Object.keys(store)[i] ?? null,
  get length() { return Object.keys(store).length; },
};
const w = JSON.parse(fs.readFileSync(weatherFile, 'utf8'));
function answer(url) {
  const u = new URL(url), q = u.searchParams;
  if (u.hostname === 'nominatim.openstreetmap.org') return JSON.stringify({ address: { city: 'Bangkok' } });
  if (u.hostname !== 'api.open-meteo.com') return null;
  // Like the service: only the fields asked for, in the units, time zone and day range asked for.
  const list = k => q.getAll(k).join(',').split(',').filter(Boolean);
  const off = q.get('timezone') === 'auto' ? 25200 : 0, unix = q.get('timeformat') === 'unixtime';
  const epoch = l => RealDate.parse((l.length === 10 ? l + 'T00:00' : l) + ':00+07:00') / 1000;
  const iso = e => new RealDate((e + off) * 1000).toISOString().slice(0, 16);
  const time = l => unix ? epoch(l) : iso(epoch(l));
  const conv = (n, v) => {
    if (typeof v !== 'number') return v;
    if (/temperature|dew_point/.test(n) && q.get('temperature_unit') === 'fahrenheit') return Math.round((v * 9 / 5 + 32) * 10) / 10;
    return v;
  };
  const alias = { windspeed_10m: 'wind_speed_10m', windgusts_10m: 'wind_gusts_10m', winddirection_10m: 'wind_direction_10m',
    cloud_cover_low: 'cloud_cover', cloud_cover_mid: 'cloud_cover', cloud_cover_high: 'cloud_cover', relativehumidity_2m: 'relative_humidity_2m' };
  const field = (src, n) => { const f = src[n] ?? src[alias[n]]; if (f === undefined) log('NOT IN SAMPLE', n); return f; };
  const o = { latitude: w.latitude, longitude: w.longitude, utc_offset_seconds: off, timezone: off ? 'Asia/Bangkok' : 'GMT' };
  if (q.get('current_weather') === 'true') o.current_weather = { ...w.current_weather, time: time(w.current_weather.time) };
  if (list('current').length) {
    o.current = { time: time(w.current.time), interval: 900 };
    for (const n of list('current')) o.current[n] = conv(n, field(w.current, n));
  }
  const day0 = Math.floor((base / 1000 + off) / 86400) * 86400 - off - 86400 * Number(q.get('past_days') || 0);
  const day1 = day0 + 86400 * (Number(q.get('past_days') || 0) + Number(q.get('forecast_days') || 7));
  for (const k of ['hourly', 'daily']) if (list(k).length) {
    // a day is matched by its noon, so a GMT day gets the same calendar day
    const at = l => k === 'daily' ? epoch(l) + 43200 : epoch(l);
    const keep = w[k].time.map((l, i) => at(l) >= day0 && at(l) < day1 ? i : -1).filter(i => i >= 0);
    o[k] = { time: keep.map(i => k === 'daily' && !unix ? w[k].time[i] : time(w[k].time[i])) };
    for (const n of list(k)) { const f = field(w[k], n); if (f) o[k][n] = keep.map(i => /^sun(rise|set)$/.test(n) ? time(f[i]) : conv(n, f[i])); }
  }
  return JSON.stringify(o);
}
class XMLHttpRequest {
  constructor() { this.readyState = 0; this.status = 0; this.l = {}; this.headers = {}; }
  open(m, u) { this.m = m; this.u = u; this.readyState = 1; }
  setRequestHeader() {} getResponseHeader() { return null; } getAllResponseHeaders() { return ''; } abort() {}
  addEventListener(n, f) { (this.l[n] = this.l[n] || []).push(f); }
  send() {
    setTimeout(() => {
      const r = answer(this.u); log('HTTP', this.m, this.u, r ? '200' : 'refused');
      this.readyState = 4; this.status = r ? 200 : 503; this.statusText = r ? 'OK' : 'offline';
      this.responseText = this.response = r || '';
      const fire = n => { if (this['on' + n]) this['on' + n].call(this, {}); (this.l[n] || []).forEach(f => f.call(this, {})); };
      fire('readystatechange'); fire('load'); fire('loadend');
    }, 20);
  }
}
const on = {}, pending = {}; let id = 0;
const fire = (n, e) => (on[n] || []).forEach(f => f(e));
const Pebble = {
  platform: 'pypkjs',
  addEventListener: (n, f) => { (on[n] = on[n] || []).push(f); }, removeEventListener() {},
  sendAppMessage: (msg, ok, bad) => { id++; pending[id] = [ok, bad]; process.stdout.write(JSON.stringify({ id, msg }) + '\n'); return id; },
  getActiveWatchInfo: () => ({ platform: 'emery', model: 'qemu_platform_emery', language: 'en_US', firmware: { major: 4, minor: 48, patch: 4, suffix: '' } }),
  getAccountToken: () => '', getWatchToken: () => '', showSimpleNotificationOnPebble: (t, b) => log('NOTIFICATION', t, b),
  openURL() {}, getTimelineToken() {}, appGlanceReload() {},
};
const navigator = { userAgent: 'test', geolocation: { getCurrentPosition: ok => setTimeout(() => ok({ coords: { latitude: w.latitude, longitude: w.longitude, accuracy: 50 }, timestamp: FakeDate.now() }), 5), watchPosition: () => 0, clearWatch() {} } };
const g = { Pebble, localStorage, navigator, XMLHttpRequest, Date: FakeDate, console: { log, warn: log, error: log, info: log }, setTimeout, clearTimeout, setInterval, clearInterval, URL, TextEncoder, TextDecoder };
g.window = g; g.self = g; g.global = g;
vm.runInNewContext(fs.readFileSync(jsFile, 'utf8'), g, { filename: jsFile });
rl.createInterface({ input: process.stdin }).on('line', line => {
  const m = JSON.parse(line);
  if (m.payload) return fire('appmessage', { type: 'appmessage', payload: m.payload });
  const k = m.ack || m.nack, p = pending[k]; delete pending[k];
  if (p) { const f = m.ack ? p[0] : p[1]; if (f) f({ data: { transactionId: k } }); }
}).on('close', () => { if (storeFile) fs.writeFileSync(storeFile, JSON.stringify(store)); process.exit(0); });
setTimeout(() => fire('ready', { type: 'ready', ready: true }), 50);
