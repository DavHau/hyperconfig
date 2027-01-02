// What one chart of ./default.nix draws, from the hourly long-term statistics.
// An expression, not a module: the Plotly card evaluates it as a filter
// (`fn`), ./series-test.js the same way. `options`:
//   show      which of vars.rows is drawn ("pm" or "aqi"); "pm" is always there,
//             because the faults are read from it
//   daily     draw days instead of hours
//   window    length of the rolling median, in points
//   days      how many days the chart shows; older rows only feed the median
//   bands     [{ to, name, color }], lowest first
//   floor, step, digits   the axis reaches at least `floor`, in whole `step`s
// The result is left in vars.air for the traces and the layout.
(options) =>
  ({ vars, timeZone }) => {
    const HOUR = 3600e3;
    const { pm } = vars.rows;
    const shown = vars.rows[options.show];

    // The SEN55 reports exactly 0 on all its particle channels when its
    // particle part stops (its temperature, humidity and VOC go on), and on
    // the way in and out of that jumps to values above its range (1000).
    // Really clean air touches 0 too, but never for a whole hour, and it gets
    // there slowly: a 0 straight after an hour that never fell to 2 is a fault.
    const faulty = new Set();
    for (const [t, r] of pm)
      if (r.max === 0 || r.max > 1000 || (r.min === 0 && pm.get(t - HOUR)?.min > 2)) faulty.add(t);
    // Hours partly at 0 right beside a stop belong to it, and up to two more
    // while the readings still jump. Clean air beside a stop stays. Not told
    // apart: a stop of minutes in air that is clean anyway, and an hour beside a
    // stop that never reads 0 and stays within the range.
    for (const t of [...faulty])
      for (const step of [-HOUR, HOUR])
        for (let i = 1; i <= 3; i++) {
          const r = pm.get(t + i * step);
          if (r?.min !== 0 || (i > 1 && r.max < 5)) break;
          faulty.add(t + i * step);
        }

    // Every hour from the first to the last, null where there is no value:
    // Plotly breaks the line there.
    const times = [...shown.keys()].sort((a, b) => a - b);
    const hours = [];
    for (let t = times[0]; t <= times.at(-1); t += HOUR) {
      const r = faulty.has(t) ? undefined : shown.get(t);
      hours.push({ t, y: r?.mean ?? null, max: r?.max ?? null, fault: faulty.has(t) });
    }

    const valid = (list) => list.map((p) => p.y).filter((y) => y !== null);
    const quantile = (ys, q) => {
      const s = [...ys].sort((a, b) => a - b);
      const at = q * (s.length - 1);
      const low = Math.floor(at);
      return s[low] + (s[Math.ceil(at)] - s[low]) * (at - low);
    };

    let points = hours;
    if (options.daily) {
      const dayOf = new Intl.DateTimeFormat("en-CA", { timeZone });
      const days = new Map();
      for (const h of hours) {
        const day = dayOf.format(h.t);
        if (!days.has(day)) days.set(day, []);
        days.get(day).push(h);
      }
      points = [...days.values()].map((list) => {
        const ys = valid(list);
        const enough = ys.length >= 12;
        return {
          t: list[Math.floor(list.length / 2)].t,
          y: enough ? ys.reduce((a, b) => a + b) / ys.length : null,
          max: enough ? Math.max(...list.map((h) => h.max ?? 0)) : null,
          fault: list.filter((h) => h.fault).length > list.length / 2,
        };
      });
    }

    // Over the last `window` points, where at least half of them are valid.
    const median = points.map((p, i) => {
      const ys = valid(points.slice(Math.max(0, i + 1 - options.window), i + 1));
      return p.y === null || ys.length < options.window / 2 ? null : quantile(ys, 0.5);
    });

    // A tenth of the time may be spikes (a cooked meal every day) without
    // moving the axis; the median line always fits.
    const start = Date.now() - options.days * 24 * HOUR;
    const visible = points.map((p) => p.t >= start);
    const ys = valid(points.filter((_, i) => visible[i]));
    const wanted = Math.max(
      options.floor,
      ys.length ? 1.4 * quantile(ys, 0.9) : 0,
      1.1 * Math.max(0, ...median.filter((_, i) => visible[i])),
    );
    const top = Math.ceil(wanted / options.step) * options.step;

    const fixed = (y) => (y === null ? "" : y.toFixed(options.digits));
    const line = (list, y) => ({
      x: list.map((p) => new Date(p.t)),
      y,
      text: list.map((p) => `${fixed(p.y)} (peak ${fixed(p.max)})`),
    });
    const cut = points.filter((p, i) => visible[i] && p.y > top);

    const shapes = [];
    const annotations = [];
    let from = 0;
    for (const { to, name, color } of options.bands) {
      if (from >= top) break;
      const end = Math.min(to, top);
      shapes.push({
        type: "rect", layer: "below", line: { width: 0 }, fillcolor: color, opacity: 0.16,
        xref: "paper", x0: 0, x1: 1, yref: "y", y0: from, y1: end,
      });
      // no room for a name in a sliver
      if (end - from > 0.07 * top)
        annotations.push({
          text: name, showarrow: false, font: { size: 11, color }, opacity: 0.9,
          bgcolor: "rgba(0, 0, 0, 0.5)",
          xref: "paper", x: 0.005, xanchor: "left", yref: "y", y: end, yanchor: "top",
        });
      from = to;
    }

    // Longer faults are marked, so that the gap explains itself.
    const length = options.daily ? 24 * HOUR : HOUR;
    const minimum = options.daily ? 14 : 8; // narrower ones have no room for it
    for (let i = 0; i < points.length; i++) {
      if (!points[i].fault) continue;
      const first = i;
      while (points[i + 1]?.fault) i++;
      const [x0, x1] = [points[first].t - length / 2, points[i].t + length / 2];
      shapes.push({
        type: "rect", layer: "below", line: { width: 0 }, fillcolor: "#808080", opacity: 0.3,
        xref: "x", x0: new Date(x0), x1: new Date(x1), yref: "paper", y0: 0, y1: 1,
      });
      if (i - first + 1 >= minimum)
        annotations.push({
          text: "sensor fault", showarrow: false, textangle: -90, font: { size: 11 },
          xref: "x", x: new Date((x0 + x1) / 2), yref: "paper", y: 0.5,
        });
    }

    vars.air = {
      top,
      shapes,
      annotations,
      raw: line(points, points.map((p) => p.y)),
      median: line(points, median),
      cut: line(cut, cut.map(() => top)),
    };
    return {};
  }
