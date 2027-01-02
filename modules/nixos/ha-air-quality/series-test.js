// node series-test.js [STATS.json]: ./series.js on made-up hours, run by
// ./test.nix. With a file it writes two weeks' and a year's worth of such hours
// for ./page_check.py instead.
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");

const HOUR = 3600e3;
const now = Math.floor(Date.now() / HOUR) * HOUR;
const row = (y) => ({ mean: y, min: 0.8 * y, max: 1.3 * y });
const index = (y) => (y <= 9 ? (50 / 9) * y : 51 + (49 / 26.3) * (y - 9.1));

// `days` of 3 to 7 µg/m³, then changed by `edit(hoursAgo)`
const series = (days, edit = () => undefined) => {
  const pm = new Map();
  for (let h = days * 24; h > 0; h--) pm.set(now - h * HOUR, edit(h) ?? row(5 + 2 * Math.sin(h / 4)));
  const aqi = new Map(
    [...pm].map(([t, r]) => [t, { mean: index(r.mean), min: index(r.min), max: index(r.max) }]),
  );
  return { pm, aqi };
};
const zero = { mean: 0, min: 0, max: 0 };
// from `a` to `b` hours ago stopped, with the jumps the real sensor makes
const fault = (a, b) => (h) => {
  if (h === a + 1) return { mean: 3, min: 0, max: 12 };
  if (h <= a && h >= b) return zero;
  if (h === b - 1) return { mean: 80, min: 0, max: 1300 };
};

if (process.argv[2]) {
  const edit = (h) =>
    fault(24 * 200, 24 * 150)(h) ?? (h === 60 ? { mean: 70, min: 15, max: 110 } : undefined);
  const list = (map) => [...map].map(([t, r]) => [t / 1000, r.mean, r.min, r.max]);
  const { pm, aqi } = series(380, edit);
  const rows = {
    "sensor.apollo_air_1_89f118_pm_2_5mm_weight_concentration": list(pm),
    "sensor.air_quality_index": list(aqi),
  };
  fs.writeFileSync(process.argv[2], JSON.stringify({ rows }));
  process.exit();
}

const source = fs.readFileSync(path.join(__dirname, "series.js"), "utf8");
const draw = (rows, options) => {
  const vars = { rows };
  const bands = [
    { to: 9, name: "Good", color: "green" },
    { to: 35.4, name: "Moderate", color: "yellow" },
    { to: 1e5, name: "Unhealthy", color: "red" },
  ];
  const defaults = { show: "pm", daily: false, days: 7, window: 24, bands, floor: 12, step: 1, digits: 1 };
  (0, eval)(`(${source})`)({ ...defaults, ...options })({ vars, timeZone: "Asia/Bangkok" });
  return vars.air;
};
// drawn value `h` hours ago
const at = (air, h, part = "raw") => air[part].y[air[part].x.findIndex((x) => +x === now - h * HOUR)];
const faults = (air) => air.shapes.filter((s) => s.xref === "x");

// undisturbed
let air = draw(series(8));
assert(!air.raw.y.includes(null) && !faults(air).length);
assert.equal(air.top, 12);
assert.deepEqual(air.shapes.map((s) => [s.y0, s.y1]), [[0, 9], [9, 12]]);

// a stop is a gap, with its ragged edges, in both quantities
for (const show of ["pm", "aqi"]) {
  air = draw(series(8, fault(100, 60)), { show });
  for (const h of [101, 100, 80, 60, 59]) {
    assert.equal(at(air, h), null, `${show} ${h}`);
    assert.equal(at(air, h, "median"), null);
  }
  assert(at(air, 102) > 0 && at(air, 58) > 0);
  assert.equal(faults(air).length, 1);
  // the median starts again only once half its window is there, without zeros
  assert.equal(at(air, 50, "median"), null);
  assert(at(air, 40, "median") > (show === "pm" ? 3 : 16));
  assert(air.top <= 60);
}

// clean air that touches 0 is a value
air = draw(series(8, (h) => (h < 60 && h > 50 ? { mean: 0.3, min: 0, max: 0.9 } : h === 60 ? row(1) : undefined)));
assert.equal(at(air, 55), 0.3);
assert(!faults(air).length);

// also for a day right after a stop, or after a fast fall
const clean = { mean: 0.4, min: 0, max: 1 };
air = draw(series(8, (h) => (h <= 100 && h > 95 ? zero : h <= 95 && h > 65 ? clean : undefined)));
assert.equal(at(air, 95), null);
assert.equal(at(air, 94), 0.4);
air = draw(series(8, (h) => (h <= 95 && h > 65 ? clean : undefined)));
assert.equal(at(air, 93), 0.4);
// a second jump beside a stop goes, a day of low readings that touch 0 stays
air = draw(series(8, (h) => (h === 58 ? { mean: 20, min: 0, max: 300 } : fault(100, 60)(h))));
assert.equal(at(air, 58), null);
air = draw(series(8, (h) => (h <= 95 && h > 65 ? { mean: 1, min: 0, max: 6 } : undefined)));
assert.equal(at(air, 90), 1);

// hours the recorder does not have are a gap, but no fault
const holes = series(8);
for (let h = 50; h < 60; h++) holes.pm.delete(now - h * HOUR);
air = draw(holes);
assert.equal(at(air, 55), null);
assert(!faults(air).length);

// a spike leaves the axis alone, is marked at its edge and keeps its number
air = draw(series(8, (h) => (h === 60 ? { mean: 70, min: 15, max: 110 } : undefined)));
assert.equal(air.top, 12);
assert.deepEqual(air.cut.y, [12]);
assert.equal(air.cut.text[0], "70.0 (peak 110.0)");
assert.equal(at(air, 60), 70);

// so do a spike every day, an episode of 5 hours, and the day before the chart
const high = { mean: 100, min: 60, max: 140 };
for (const [spike, marks] of [[(h) => h % 24 === 7, 7], [(h) => h > 50 && h <= 55, 5], [(h) => h > 175 && h <= 185, 0]]) {
  air = draw(series(8, (h) => (spike(h) ? high : undefined)));
  assert.equal(air.top, 12);
  assert.equal(air.cut.y.length, marks);
}

// days: a long stop is a gap, one bad hour is not
air = draw(series(365, (h) => fault(24 * 200, 24 * 150)(h) ?? (h === 500 ? zero : undefined)), { daily: true, days: 365, window: 7 });
const empty = air.raw.y.filter((y) => y === null).length;
assert(empty >= 50 && empty <= 52, empty);
assert(air.raw.y.every((y) => y === null || (y > 3.5 && y < 6.5)));
assert.equal(faults(air).length, 1);

// today, stopped since before midnight, is shaded too
air = draw(series(365, (h) => (h <= 30 ? zero : undefined)), { daily: true, days: 365, window: 7 });
assert(+faults(air)[0].x1 >= now - HOUR);

// nothing recorded yet
assert.equal(draw({ pm: new Map(), aqi: new Map() }).top, 12);
console.log("series ok");
