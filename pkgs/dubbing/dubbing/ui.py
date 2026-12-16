"""The dashboard: one static page and its script (no build step; hls.js
from nixpkgs-free npm tarball is served at static/hls.js). Same origin as
Webtor (webtor.davhau.com/dub/), behind the same pocket-id gate."""

CSP = ("default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
       "media-src 'self' blob:; worker-src 'self' blob:; connect-src 'self'; img-src 'self' data:; "
       "frame-ancestors 'none'; base-uri 'none'; form-action 'self'")

_STYLE = """
body{font:15px system-ui,sans-serif;background:#0a0e1a;color:#dde;margin:0;padding:1rem;max-width:1100px;margin:auto}
a{color:#a8f}h1{font-size:1.3rem}.job{background:#151a2a;border:1px solid #2a3150;border-radius:12px;padding:1rem;margin:.8rem 0}
.bar{height:8px;background:#2a3150;border-radius:4px;overflow:hidden;margin:.3rem 0}.bar>i{display:block;height:100%;background:#a8f}
.st{display:flex;gap:.3rem;flex-wrap:wrap;font-size:.8rem}.st span{padding:.1rem .4rem;border-radius:4px;background:#2a3150}
.st .done{background:#2d5a3a}.st .cur{background:#7a4fd0}button,select,input{background:#2a3150;color:#dde;border:1px solid #445;border-radius:6px;padding:.3rem .6rem;font:inherit}
pre{font-size:.75rem;max-height:10rem;overflow:auto;background:#0004;padding:.5rem}video{width:100%;max-height:60vh;background:#000;margin-top:.5rem}
.muted{color:#889}.err{color:#f88}.warn{color:#db8}
[hidden]{display:none!important}
#markbar{margin:.4rem 0}#mark{display:block;width:100%;min-height:3.2rem;font-size:1.15rem;font-weight:600;background:#7a4fd0;border-color:#a8f}
.chips{display:flex;flex-wrap:wrap;gap:.4rem;margin:.4rem 0}.chip{min-height:3rem;padding:.4rem .8rem;border-radius:1.4rem}
.chip[aria-pressed=true]{background:#7a4fd0;border-color:#cbf}#quick .chip{min-height:2.75rem;font-size:.9rem}
#mform{background:#1d2440;border:1px solid #7a4fd0;border-radius:8px;padding:.6rem;margin:.4rem 0}
#mform input[type=text]{display:block;box-sizing:border-box;width:100%;min-height:3rem;margin:.3rem 0}
.row{display:flex;gap:.5rem}.row button{flex:1;min-height:3rem;font-size:1.05rem}#msave{background:#2d5a3a;border-color:#4a8}
#mlist{list-style:none;padding:0;margin:.4rem 0}#mlist li{display:flex;gap:.4rem;align-items:stretch;margin:.3rem 0}
#mlist .seek{flex:1;text-align:left;min-height:3rem}#mlist .del{min-width:5.5rem;min-height:3rem}#mlist .del.sure{background:#7a2a2a}
.kbd{color:#cbf;font-weight:400;font-size:.85rem}@media (hover:none),(pointer:coarse){.kbd{display:none}}
.acts{display:flex;flex-wrap:wrap;gap:.4rem;align-items:center}.acts button,.acts select{min-height:2.75rem}
.redub-panel{background:#1d2440;border:1px solid #7a4fd0;border-radius:8px;padding:.6rem;margin:.4rem 0}
.redub-panel .chip{min-height:3rem}.redub-go{background:#2d5a3a;border-color:#4a8}.made{font-size:.85rem}
"""

DASHBOARD = f"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>AI dubs</title><style>{_STYLE}</style></head><body>
<h1>AI dubs <span class="muted" id="gpu"></span></h1>
<p class="muted">Start a dub from a film's page in <a href="/">Webtor</a> ("Dub (AI)"); it shows up in Nuvio by itself. Nuvio/Stremio add-on: <a id="addon" href="#">copy manifest URL</a></p>
<div id="player" hidden><div><b id="ptitle"></b> <button id="pclose">close</button>
<label>Audio <select id="ptrack"></select></label> <span class="muted" id="pnote"></span></div><video id="video" controls playsinline></video>
<div id="markbar"><button type="button" id="mark" title="Mark an issue at this moment (key M)">⚑ Mark an issue <span class="kbd">(M)</span></button>
<div class="chips" id="quick"><span class="muted">one tap, no comment:</span></div><div class="muted" id="mnote" role="status"></div></div>
<form id="mform" hidden autocomplete="off"><b id="mtime"></b> <span class="muted">what do you hear?</span><div class="chips" id="mtypes" role="group"></div>
<input type="text" id="mcomment" maxlength="2000" enterkeyhint="done" placeholder="comment (optional)"><div class="err" id="merr"></div>
<div class="row"><button type="submit" id="msave">Save</button><button type="button" id="mcancel">Cancel</button></div></form>
<div id="markers" hidden><b>Markers</b> <span class="muted" id="mcount"></span> <a id="mjson" target="_blank">JSON</a><ul id="mlist"></ul></div></div>
<div id="jobs"></div>
<script src="static/hls.js"></script><script src="static/app.js"></script></body></html>
"""

NEW = f"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>New AI dub</title><style>{_STYLE}</style></head><body>
<h1>Dub (AI)</h1><div class="job"><p id="what"></p>
<label>Language <select id="lang"></select></label>
<p><button id="go">Start dubbing</button> <a href="./">dashboard</a></p><p id="msg" class="err"></p></div>
<script src="static/app.js"></script></body></html>
"""

APP_JS = r"""
'use strict';
const H = {'X-Dub-Request': '1', 'Content-Type': 'application/json'};
const $ = (s) => document.querySelector(s);
const el = (t, a = {}, ...c) => { const e = document.createElement(t); for (const k in a) { if (k === 'class') e.className = a[k]; else if (k.startsWith('on')) e.addEventListener(k.slice(2), a[k]); else e.setAttribute(k, a[k]); } for (const x of c) e.append(x); return e; };
const post = (u, b) => fetch(u, {method: 'POST', headers: H, body: JSON.stringify(b || {}), credentials: 'same-origin'});
const fmt = (s) => { if (s == null) return '?'; s = Math.round(s); const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60); return h ? `${h}h${String(m).padStart(2, '0')}` : `${m}m${String(s % 60).padStart(2, '0')}`; };

if (location.pathname.endsWith('/new')) newPage(); else dashboard();

async function newPage() {
  const q = new URLSearchParams(location.search);
  const r = await fetch('api/jobs', {credentials: 'same-origin'}); const d = await r.json();
  const sel = $('#lang');
  for (const [k, v] of Object.entries(d.languages)) sel.append(el('option', {value: k}, v));
  sel.value = q.get('lang') || 'th';
  $('#what').textContent = (q.get('title') || q.get('infohash') || '') + (q.get('content') ? ` (file ${q.get('content')})` : '');
  $('#go').addEventListener('click', async () => {
    const res = await post('api/jobs', {infohash: q.get('infohash'), content: q.get('content'), title: q.get('title') || '', lang: sel.value, video_id: q.get('video_id') || '', series_id: q.get('series_id') || '', movie_path: q.get('movie_path') || '', torrent: q.get('torrent') || ''});
    const b = await res.json().catch(() => null);
    if (res.ok && b) location.href = './#job-' + b.id; else $('#msg').textContent = 'Refused: ' + res.status + ' ' + (await res.text().catch(() => ''));
  });
}

let hls = null, playing = null;
const MTYPES = ['missing voice', 'accent', 'tone', 'timing', 'translation', 'other'];
const hms = (s) => { s = Math.max(0, s); const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60), x = (s % 60).toFixed(1).padStart(4, '0'); return (h ? h + ':' + String(m).padStart(2, '0') : m) + ':' + x; };
// Markers, phone first: a big Mark button under the video (key M on a
// desktop) pauses and opens the form at that moment: issue chips, an
// optional comment, Save (resumes playback) / Cancel (stays paused);
// Enter / Esc on a keyboard. The chips above the form save at once,
// without pausing or a comment. Times are stored in film seconds (a clip
// job's player starts at its section's start: `clipOff`). The form is
// hidden with [hidden], which the stylesheet enforces (an element's own
// `display` would beat it: the form then sat open under the video and its
// save did nothing without Mark).
let marking = null, mtype = MTYPES[0], saving = false;
const coarse = () => window.matchMedia && matchMedia('(pointer: coarse)').matches;
function clipOff() { return playing && playing.clip ? playing.clip.start : 0; }
function pickType(t) {
  mtype = t;
  for (const b of $('#mtypes').children) b.setAttribute('aria-pressed', String(b.dataset.type === t));
  // a mouse click focuses the chip: keep typing and Enter in the comment
  if (marking && !coarse()) $('#mcomment').focus();
}
function leaveFullscreen() {
  // the form lives under the video: a fullscreen video would hide it.
  // Resolves once out of fullscreen (or right away).
  const v = $('#video');
  try {
    if (document.fullscreenElement && document.exitFullscreen) return Promise.resolve(document.exitFullscreen()).catch(() => {});
    if (document.webkitFullscreenElement && document.webkitExitFullscreen) document.webkitExitFullscreen();
    else if (v.webkitDisplayingFullscreen && v.webkitExitFullscreen) v.webkitExitFullscreen();
  } catch (_) { /* not in fullscreen after all */ }
  return Promise.resolve();
}
function openMark() {
  if (!playing || marking) return;
  const v = $('#video'); const wasPlaying = !v.paused; v.pause();
  // the job and its clip offset at this moment: a save that returns after
  // another job started playing still lands on this one
  marking = {pt: v.currentTime, wasPlaying, id: playing.id, off: clipOff()};
  $('#mtime').textContent = hms(marking.pt + marking.off) + (marking.off ? ` (film; ${hms(marking.pt)} here)` : '');
  pickType(mtype); $('#mcomment').value = ''; $('#merr').textContent = '';
  const f = $('#mform'); f.hidden = false;
  // a phone's keyboard would cover the chips: focus the comment on a desktop only
  if (!coarse()) $('#mcomment').focus();
  leaveFullscreen().then(() => requestAnimationFrame(() => { if (!f.hidden) f.scrollIntoView({block: 'nearest'}); }));
}
function closeMark(resume) {
  const m = marking; marking = null;
  // a hidden field keeping the focus would swallow the next M
  if ($('#mform').contains(document.activeElement)) document.activeElement.blur();
  $('#mform').hidden = true;
  if (m && resume && m.wasPlaying) $('#video').play().catch(() => {});
}
async function postMarker(id, body) {
  const r = await post(`api/jobs/${id}/markers`, body).catch((e) => ({ok: false, status: 0, text: async () => String(e)}));
  return r.ok ? null : `not saved: ${r.status} ${(await r.text().catch(() => '')).trim()}`;
}
const filmT = (pt, off) => Math.round((pt + off) * 1000) / 1000;
async function saveMark() {
  const m = marking;
  if (!m) { $('#merr').textContent = 'tap Mark first'; return; }
  if (saving) return;
  saving = true; $('#msave').disabled = true;
  try {
    const type = mtype;
    const err = await postMarker(m.id, {t: filmT(m.pt, m.off), type, comment: $('#mcomment').value});
    // the form may have been closed meanwhile (Cancel, close, another job)
    if (err) { if (marking === m) $('#merr').textContent = err; else $('#mnote').textContent = err; return; }
    $('#mnote').textContent = `saved: ${type} at ${hms(m.pt + m.off)}`;
    if (marking === m) closeMark(true);
    loadMarkers();
  } finally { saving = false; $('#msave').disabled = false; }
}
const quickBusy = new Set();
async function quickMark(t, btn) {
  if (!playing || quickBusy.has(t)) return;   // a double tap stores one marker
  quickBusy.add(t); btn.disabled = true;
  const id = playing.id, off = clipOff(), pt = $('#video').currentTime;
  try {
    const err = await postMarker(id, {t: filmT(pt, off), type: t, comment: ''});
    $('#mnote').textContent = err ? `${t}: ${err}` : `saved: ${t} at ${hms(pt + off)}`;
    if (!err) loadMarkers();
  } finally { quickBusy.delete(t); btn.disabled = false; }
}
async function loadMarkers() {
  if (!playing) return;
  const id = playing.id;
  const r = await fetch(`api/jobs/${id}/markers`, {credentials: 'same-origin'}); if (!r.ok || !playing || playing.id !== id) return;
  const d = await r.json();
  $('#markers').hidden = false; $('#mjson').href = `api/jobs/${id}/markers`;
  $('#mcount').textContent = `${d.markers.length} for this dub` + (d.clip ? ` · film times (section ${hms(d.clip.start)}-${hms(d.clip.end)})` : '');
  $('#mlist').replaceChildren(...d.markers.map((m) => {
    // delete asks for a second tap (a thumb on a phone list misses easily)
    const del = el('button', {type: 'button', class: 'del', title: 'delete this marker', onclick: async () => {
      if (!del.classList.contains('sure')) { del.classList.add('sure'); del.textContent = 'sure?'; setTimeout(() => { del.classList.remove('sure'); del.textContent = 'delete'; }, 4000); return; }
      del.disabled = true;   // a third tap would send a second DELETE
      const r = await fetch(`api/jobs/${id}/markers/${m.id}`, {method: 'DELETE', headers: H, credentials: 'same-origin'}).catch(() => null);
      if (!r || !r.ok) $('#mnote').textContent = `not deleted: ${r ? r.status : 'network error'}`;
      loadMarkers();
    }}, 'delete');
    return el('li', {class: 'mk', 'data-id': m.id},
      el('button', {type: 'button', class: 'seek', title: 'play from here', onclick: () => { const v = $('#video'); v.currentTime = m.player_t; v.play().catch(() => {}); }},
        el('b', {}, hms(m.t)), ` · ${m.type}` + (m.comment ? ` · ${m.comment}` : '')),
      del);
  }));
}
if ($('#mform')) {
  for (const t of MTYPES) {
    $('#mtypes').append(el('button', {type: 'button', class: 'chip', 'data-type': t, 'aria-pressed': 'false', onclick: () => pickType(t)}, t));
    $('#quick').append(el('button', {type: 'button', class: 'chip', 'data-type': t, title: `save "${t}" at this moment`, onclick: (e) => quickMark(t, e.currentTarget)}, '+ ' + t));
  }
  $('#mform').addEventListener('submit', (e) => { e.preventDefault(); saveMark(); });
  $('#mcancel').addEventListener('click', () => closeMark(false));
  $('#mark').addEventListener('click', openMark);
  document.addEventListener('keydown', (e) => {
    if (marking) { if (e.key === 'Escape') { e.preventDefault(); closeMark(false); } return; }
    const t = e.target, typing = t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA' || t.tagName === 'SELECT' || t.isContentEditable);
    if (!typing && !e.ctrlKey && !e.metaKey && !e.altKey && (e.key === 'm' || e.key === 'M') && playing) { e.preventDefault(); openMark(); }
  });
}
// The sample is the newest dubbed chunk on the full player (picture +
// dub): start at its first second, pause at its last. One timeline for
// every track (dub fragments carry film time), so seeking and switching
// Thai/Original keep the position.
function play(job, sample) {
  $('#player').hidden = false;
  const v = $('#video');
  if (hls) { hls.destroy(); hls = null; }
  const chunk = sample != null ? job.chunks.find((c) => c.idx === sample) : null;
  const src = `hls/${job.id}/master.m3u8`;
  closeMark(false);
  playing = {id: job.id, sample, start: chunk ? chunk.start : 0, end: chunk ? chunk.end : null, clip: job.clip || null};
  loadMarkers();
  $('#ptitle').textContent = `${job.display_title || job.title || job.infohash} - ${job.language}` + (chunk ? ` - sample (chunk ${sample + 1}, ${fmt(chunk.start)}-${fmt(chunk.end)})` : '');
  $('#pnote').textContent = chunk ? 'the newest dubbed minutes; stops at their end' : (job.state === 'done' ? '' : `playable up to ${fmt(job.dubbed_until)} (grows while dubbing)`);
  const ts = $('#ptrack'); ts.innerHTML = '';
  v.ontimeupdate = () => { if (playing && playing.end != null && v.currentTime >= playing.end - 0.25) { v.pause(); playing.end = null; } };
  if (!window.Hls || !Hls.isSupported()) {
    v.src = src;
    v.addEventListener('loadedmetadata', () => { v.currentTime = playing.start; v.play().catch(() => {}); }, {once: true});
    return;
  }
  hls = new Hls({liveDurationInfinity: false, startPosition: playing.start});
  hls.loadSource(src); hls.attachMedia(v);
  hls.on(Hls.Events.AUDIO_TRACKS_UPDATED, () => { ts.innerHTML = ''; hls.audioTracks.forEach((t, i) => ts.append(el('option', {value: i}, t.name))); ts.value = hls.audioTrack; });
  // Switch, then seek to where the player is: hls.js 1.7.5's audio
  // controller otherwise loads the new track from a stale position (the
  // furthest point reached before a backward seek: switching at 8:35 after
  // a seek back from 18:40 loaded 18:40 and stalled)
  ts.onchange = () => { const t = v.currentTime; hls.audioTrack = +ts.value; if (v.readyState > 0) v.currentTime = t; };
  hls.on(Hls.Events.MANIFEST_PARSED, () => v.play().catch(() => {}));
}
$('#pclose') && $('#pclose').addEventListener('click', () => { closeMark(false); if (hls) hls.destroy(); hls = null; $('#video').removeAttribute('src'); $('#player').hidden = true; $('#markers').hidden = true; playing = null; });

function stages(j) {
  const i = j.stages.indexOf(j.stage);
  return el('div', {class: 'st'}, ...j.stages.slice(1).map((s, k) => el('span', {class: k + 1 < i || j.stage === 'done' ? 'done' : (k + 1 === i ? 'cur' : '')}, s + (k + 1 === i && j.stage !== 'done' ? ` ${Math.round(j.stage_progress * 100)}%` : ''))));
}
function linkNote(j) {
  const l = j.link || {};
  if (j.video_id) return el('span', {class: 'muted', title: `Stremio id ${j.video_id} (from ${l.source || '?'})`}, ' · in Nuvio');
  if (l.state === 'unlinked') return el('span', {class: 'warn', title: l.note || ''}, ' · not linked to Nuvio');
  return el('span', {class: 'muted'}, ' · finding it for Nuvio…');
}
// Re-dub with the current pipeline: "↻ Re-dub" opens a panel in the card
// (phone-sized targets, like the marker form): voices only / also the
// translation, what is kept, roughly how long, Start / Cancel; Start POSTs
// api/jobs/<id>/redub. The panel's state lives outside the card, so the
// 5 s refresh keeps it open. GPU time: recipe N needs about 14 min per
// 210 s of film (4x), the voice pass with QA and mixing ~5x; a new
// translation adds a few minutes (LLM); a finished job separates again.
const REDUB = {voice: 'voices only', translate: 'also the translation'};
let redubOpen = null;   // {id, frm, note}
function gpuEstimate(j, frm) {
  const d = j.duration || 0;
  const s = d * 5 + (frm === 'translate' ? Math.max(300, d * 0.15) : 0) + (j.state === 'done' ? d * 0.1 : 0);
  return s >= 3600 ? `about ${(s / 3600).toFixed(1)} h` : `about ${Math.max(1, Math.round(s / 60))} min`;
}
function redubText(j, frm) {
  const kept = ['the fetched film (video and original audio)', 'the transcript'];
  if (frm === 'voice') kept.push('the translation');
  kept.push(j.markers ? `your ${j.markers} marker${j.markers === 1 ? '' : 's'}` : 'markers');
  return [`Kept: ${kept.join(', ')}.`,
    `Redone with the current pipeline: ${frm === 'translate' ? 'the translation, then ' : ''}the voices of ${j.chunks.length ? 'all ' + j.chunks.length : 'all'} chunks.`,
    j.dubbed_until > 0 ? 'The old dub keeps playing; each chunk switches to the new one once it is re-dubbed, front to back.' : '',
    `GPU time: ${gpuEstimate(j, frm)} on vit (it waits while others use the GPU).`].filter((x) => x);
}
function madeNote(j) {
  const m = Object.entries(j.made_with || {});
  const r = j.redub && j.redub.active && j.state !== 'failed' ? j.redub : null;
  if (!m.length && !r) return '';
  const parts = m.map(([k, n]) => `${k} (${n} chunk${n === 1 ? '' : 's'})`);
  return el('div', {class: 'muted made', title: 'what the dub that plays now was made with'}, m.length ? 'made with: ' + parts.join(', ') : '',
    r ? el('span', {class: 'warn'}, ` · being re-dubbed (${REDUB[r.from] || r.from}): ${j.chunks.filter((c) => c.state === 'mixed').length}/${j.chunks.length} chunks new, the rest plays the old dub`) : '');
}
function redubButton(j) {
  if (j.stages.indexOf(j.stage) < j.stages.indexOf('separate')) return '';
  return el('button', {type: 'button', class: 'redub', title: 'redo the dub with the current pipeline (recipe, translation fixes)',
    onclick: () => { redubOpen = redubOpen && redubOpen.id === j.id ? null : {id: j.id, frm: 'voice', note: ''}; refresh(); }}, '↻ Re-dub');
}
function redubPanel(j) {
  if (!redubOpen || redubOpen.id !== j.id) return '';
  const o = redubOpen;
  const go = el('button', {type: 'button', class: 'redub-go', onclick: async () => {
    if (o.busy) return;   // the 5 s refresh redraws the button: the flag lives in redubOpen
    o.busy = true; go.disabled = true;
    const r = await post(`api/jobs/${j.id}/redub`, {from: o.frm}).catch((e) => ({ok: false, status: 0, text: async () => String(e)}));
    o.busy = false;
    if (!r.ok) { o.note = `not started: ${r.status} ${(await r.text().catch(() => '')).trim()}`; refresh(); return; }
    redubOpen = null; refresh();
  }}, o.busy ? 'starting…' : 'Start re-dub');
  if (o.busy) go.disabled = true;
  return el('div', {class: 'redub-panel', role: 'dialog', 'aria-label': 're-dub'},
    el('b', {}, 'Re-dub with the current pipeline'),
    el('div', {class: 'chips', role: 'group'}, ...Object.entries(REDUB).map(([k, v]) => el('button', {type: 'button', class: 'chip redub-from', 'data-from': k,
      'aria-pressed': String(o.frm === k), onclick: () => { o.frm = k; refresh(); }}, v))),
    ...redubText(j, o.frm).map((t) => el('div', {class: 'muted'}, t)),
    o.note ? el('div', {class: 'err'}, o.note) : '',
    el('div', {class: 'row'}, go, el('button', {type: 'button', class: 'redub-cancel', onclick: () => { redubOpen = null; refresh(); }}, 'Cancel')));
}
function jobCard(j) {
  const act = (verb, body) => async () => { await post(`api/jobs/${j.id}/${verb}`, body); refresh(); };
  const playable = j.playable;
  const prio = el('select', {onchange: (e) => act('priority', {priority: +e.target.value})()}, ...[-5, 0, 5].map((p) => el('option', {value: p}, `priority ${p}`)));
  prio.value = j.priority;
  const redubbing = j.redub && j.redub.active && j.state !== 'failed';
  const card = el('div', {class: 'job', id: `job-${j.id}`},
    el('div', {}, el('b', {title: j.title || ''}, `${j.display_title || j.title || j.infohash} `), el('span', {class: 'muted'}, `→ ${j.language} · ${j.state}` + (redubbing ? ` · being re-dubbed` : '') + (j.eta_seconds ? ` · ETA ${fmt(j.eta_seconds)}` : '')), linkNote(j)),
    stages(j),
    el('div', {class: 'bar', title: 'dubbed'}, el('i', {style: `width:${j.percent}%`})),
    j.clip ? el('div', {class: 'muted'}, `section ${fmt(j.clip.start)}-${fmt(j.clip.end)} of the film` + (j.reference ? ` · reference track: ${j.reference}` : '') + ` · ${j.markers} markers`) : '',
    el('div', {class: 'muted'}, `dubbed ${fmt(j.dubbed_until)} of ${fmt(j.duration)} (${j.percent}%)` + (j.stage === 'fetch' && j.fetch_total ? ` · download ${Math.round(j.fetch_bytes / 1048576)} of ${Math.round(j.fetch_total / 1048576)} MiB` : '') + ` · ${j.chunks.filter((c) => c.state === 'mixed').length}/${j.chunks.length} chunks` + (redubbing ? ' re-dubbed' : '')),
    madeNote(j),
    j.error ? el('div', {class: 'err'}, j.error) : '',
    el('p', {class: 'acts'},
      playable ? el('button', {onclick: () => play(j)}, j.state === 'done' ? '▶ play' : '▶ play what is dubbed') : '', ' ',
      j.sample_chunk != null ? el('button', {onclick: () => play(j, j.sample_chunk)}, '▶ sample (newest chunk)') : '', ' ',
      j.state === 'active' ? el('button', {onclick: act('pause')}, 'pause') : '',
      j.state === 'paused' || j.state === 'failed' ? el('button', {onclick: act('resume')}, j.state === 'failed' ? 'retry' : 'resume') : '', ' ',
      j.state !== 'done' ? prio : '', ' ',
      redubButton(j), ' ',
      el('button', {onclick: async () => { if (confirm((j.state === 'done' ? 'Delete this dub?' : 'Cancel and delete this job?') + (j.markers ? ` Its ${j.markers} marker${j.markers === 1 ? '' : 's'} ${j.markers === 1 ? 'is' : 'are'} deleted with it.` : ''))) { await fetch(`api/jobs/${j.id}`, {method: 'DELETE', headers: H}); refresh(); } }}, j.state === 'done' ? 'delete' : 'cancel')),
    redubPanel(j),
    el('details', {}, el('summary', {class: 'muted'}, 'log'), el('pre', {}, j.log.join('\n'))));
  return card;
}
async function refresh() {
  const r = await fetch('api/jobs', {credentials: 'same-origin'}); if (!r.ok) return;
  const d = await r.json();
  const g = d.gpu;
  $('#gpu').textContent = g.online ? `· GPU worker online${g.gpu && g.gpu.yielding ? ' (yielding to ' + (g.gpu.reason || 'others') + ')' : g.gpu && g.gpu.busy ? ' (busy: ' + g.gpu.busy + ')' : ''}` : '· GPU worker offline';
  const box = $('#jobs'); const open = new Set([...box.querySelectorAll('details[open]')].map((x) => x.parentElement.id));
  box.replaceChildren(...d.jobs.map(jobCard));
  for (const id of open) { const x = document.getElementById(id); if (x) x.querySelector('details').open = true; }
  if (!d.jobs.length) box.append(el('p', {class: 'muted'}, 'No dubs yet.'));
}
function dashboard() {
  $('#addon').addEventListener('click', async (e) => { e.preventDefault(); const r = await fetch('api/addon'); const d = await r.json(); try { await navigator.clipboard.writeText(d.manifest); e.target.textContent = 'copied'; } catch (_) { prompt('Add-on manifest URL', d.manifest); } });
  refresh(); setInterval(refresh, 5000);
}
"""
