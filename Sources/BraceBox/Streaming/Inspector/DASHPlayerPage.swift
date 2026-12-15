import Foundation

/// The inline DASH player's page: a small Media Source Extensions player. It gets its plan (every
/// Representation's init and media segments, worked out by DASHPlan from the text in the editor)
/// from Swift, fetches the segments through the `bbdash:` scheme (Swift fetches them, so neither
/// CORS nor file:// gets in the way), and picks a Representation by throughput or as asked.
enum DASHPlayerPage {
    static let html = #"""
<!DOCTYPE html>
<html><head><meta charset="utf-8">
<style>
  :root { color-scheme: light dark; }
  html, body { margin: 0; padding: 0; background: transparent; font: 11px -apple-system, system-ui; color: #666; overflow: hidden; }
  @media (prefers-color-scheme: dark) { body { color: #aaa; } select { color: #ddd; } }
  video { width: 100%; aspect-ratio: 16 / 9; background: #000; border-radius: 6px; display: block; }
  .bar { display: flex; gap: 6px; align-items: center; margin-top: 6px; flex-wrap: wrap; }
  select { font: 11px -apple-system; max-width: 48%; }
  #stats { margin-top: 5px; font-variant-numeric: tabular-nums; line-height: 1.45; white-space: pre-wrap; }
  #err { color: #d33; margin-top: 3px; white-space: pre-wrap; }
</style></head>
<body>
<video id="v" controls playsinline></video>
<div class="bar" id="bar" style="display:none"><select id="q" title="Video Representation"></select><select id="a" title="Audio"></select><select id="t" title="Subtitles and captions"></select></div>
<div id="stats"></div><div id="err"></div>
<script>
"use strict";
const v = document.getElementById('v'), qSel = document.getElementById('q'), aSel = document.getElementById('a'), tSel = document.getElementById('t');
const statsEl = document.getElementById('stats'), errEl = document.getElementById('err');
const post = (type, o) => { try { webkit.messageHandlers.bb.postMessage(Object.assign({ type }, o || {})); } catch (e) {} };
let plan = null, ms = null, loaders = [], level = -1, audioLang = 0, throughput = 0, errors = [], switches = 0, lastNeedMore = 0, gen = 0;
// Subtitles and captions: one TextTrack per track key; Swift decodes the cues.
let tracks = {}, textKey = '', cueSeen = {}, trickRate = 1, trickTimer = null;
function trackFor(t) {
  if (tracks[t.key]) return tracks[t.key];
  const tt = v.addTextTrack(t.kind === 'captions' ? 'captions' : 'subtitles', t.label, t.lang || '');
  tt.mode = 'disabled';
  tracks[t.key] = tt; cueSeen[t.key] = {};
  return tt;
}
function showText(key) {
  textKey = key;
  for (const k in tracks) tracks[k].mode = k === key ? 'showing' : 'disabled';
  tSel.value = key;
  if (key) post('textNeed', { key, t: v.currentTime });
}
function applySettings(c, s) {
  for (const kv of (s || '').split(/\s+/)) {
    const [k, val] = kv.split(':');
    if (!val) continue;
    try {
      if (k === 'line') { if (val.endsWith('%')) { c.snapToLines = false; c.line = parseFloat(val); } else c.line = parseInt(val, 10); }
      else if (k === 'position') c.position = parseFloat(val);
      else if (k === 'size') c.size = parseFloat(val);
      else if (k === 'align') c.align = val;
    } catch (e) {}
  }
}

function fail(msg) { errors.push(msg); errEl.textContent = errors.slice(-3).join('\n'); post('error', { message: msg }); }
const typeOf = r => (r.mime || (r.kind === 'audio' ? 'audio/mp4' : 'video/mp4')) + (r.codecs ? '; codecs="' + r.codecs + '"' : '');
const supported = r => { try { return MediaSource.isTypeSupported(typeOf(r)); } catch (e) { return false; } };
const fmtRate = b => b >= 1e6 ? (b / 1e6).toFixed(2) + ' Mbps' : Math.round(b / 1e3) + ' kbps';

async function fetchBytes(u) {
  const t0 = performance.now();
  const r = await fetch(u);
  if (!r.ok) throw new Error('HTTP ' + r.status + ' ' + (r.headers.get('X-BB-Reason') || ''));
  const b = await r.arrayBuffer();
  const s = (performance.now() - t0) / 1000;
  if (b.byteLength > 20000 && s > 0.002) {
    const bps = b.byteLength * 8 / s;
    throughput = throughput ? throughput * 0.7 + bps * 0.3 : bps;
  }
  return b;
}

class Loader {
  constructor(kind) { this.kind = kind; this.sb = null; this.type = null; this.init = null; this.tso = null; this.t = 0; this.busy = false; this.done = false; this.rep = null; }
  reps(p) {
    let r = (p[this.kind] || []).filter(supported);
    if (this.kind === 'audio' && r.length) {
      const langs = [...new Set(r.map(x => x.lang || ''))];
      const want = langs[Math.min(audioLang, langs.length - 1)];
      r = r.filter(x => (x.lang || '') === want);
    }
    return r.sort((a, b) => a.bw - b.bw);
  }
  pick(reps) {
    if (this.kind !== 'video') return reps[reps.length - 1];
    if (level >= 0) return reps[Math.min(level, reps.length - 1)];
    const ahead = this.ahead();
    let best = reps[0];
    for (const r of reps) if (r.bw <= throughput * (ahead < 6 ? 0.5 : 0.8)) best = r;
    return best;
  }
  ahead() {
    const b = this.sb ? this.sb.buffered : null;
    if (!b) return 0;
    for (let i = 0; i < b.length; i++) if (b.start(i) <= v.currentTime + 0.3 && b.end(i) > v.currentTime) return b.end(i) - v.currentTime;
    return 0;
  }
  bufferedEnd(t) {
    const b = this.sb ? this.sb.buffered : null;
    if (b) for (let i = 0; i < b.length; i++) if (b.start(i) <= t + 0.3 && b.end(i) >= t) return b.end(i);
    return null;
  }
  seek(t) { this.t = this.bufferedEnd(t) ?? t; this.done = false; }
  locate() {
    // The period and segment at this.t (absolute seconds).
    for (let pi = 0; pi < plan.periods.length; pi++) {
      const p = plan.periods[pi];
      const end = p.duration != null ? p.start + p.duration : Infinity;
      if (this.t >= end - 0.02 && pi < plan.periods.length - 1) continue;
      const reps = this.reps(p);
      if (!reps.length) { if (pi < plan.periods.length - 1) continue; return null; }
      const rep = this.pick(reps);
      const segs = rep.segs;
      for (let i = 0; i < segs.length; i++) {
        const s = p.start + segs[i][1], e = s + segs[i][2];
        if (e > this.t + 0.02) return { p, rep, seg: segs[i], start: Math.max(s, p.start), end: e };
      }
      if (pi < plan.periods.length - 1) { this.t = plan.periods[pi + 1].start; continue; }
      return null;
    }
    return null;
  }
  async append(buf) {
    await new Promise((res, rej) => {
      const ok = () => { this.sb.removeEventListener('updateend', ok); this.sb.removeEventListener('error', bad); res(); };
      const bad = () => { this.sb.removeEventListener('updateend', ok); this.sb.removeEventListener('error', bad); rej(new Error('append failed')); };
      this.sb.addEventListener('updateend', ok); this.sb.addEventListener('error', bad);
      try { this.sb.appendBuffer(buf); } catch (e) { this.sb.removeEventListener('updateend', ok); this.sb.removeEventListener('error', bad); rej(e); }
    });
  }
  async tick(g) {
    if (this.busy || this.done || !ms || ms.readyState !== 'open' || g !== gen) return;
    if (this.retryAt && Date.now() < this.retryAt) return;
    if (this.ahead() > 30) return;
    const at = this.locate();
    if (!at) {
      if (plan.dynamic) { if (Date.now() - lastNeedMore > 2000) { lastNeedMore = Date.now(); post('needMore'); } }
      else this.done = true;
      return;
    }
    this.busy = true;
    try {
      const type = typeOf(at.rep);
      if (!this.sb) { this.sb = ms.addSourceBuffer(type); this.type = type; }
      else if (type !== this.type && this.sb.changeType) { this.sb.changeType(type); this.type = type; }
      if (this.rep && this.rep !== at.rep && this.kind === 'video') switches++;
      this.rep = at.rep;
      const tso = at.p.start - at.rep.pto;
      if (this.tso !== tso) { this.sb.timestampOffset = tso; this.tso = tso; }
      if (at.rep.init && at.rep.init !== this.init) {
        await this.append(await fetchBytes(at.rep.init));
        this.init = at.rep.init;
      }
      const data = await fetchBytes(at.seg[0]);
      if (g !== gen) return;
      try { await this.append(data); }
      catch (e) {
        if (e && e.name === 'QuotaExceededError') { await this.trim(); this.busy = false; return; }
        throw e;
      }
      this.t = at.end;
    } catch (e) {
      const msg = this.kind + ': ' + (e && e.message || e);
      if (errors[errors.length - 1] !== msg) fail(msg);
      // Live: the segment may not be there yet, so try again shortly. On demand: skip past it.
      if (plan.dynamic) { this.retryAt = Date.now() + 1000; lastNeedMore = 0; }
      else this.t += 0.5;
    } finally { this.busy = false; }
  }
  async trim() {
    if (!this.sb || this.sb.updating || v.currentTime < 40) return;
    await new Promise(res => { this.sb.addEventListener('updateend', res, { once: true }); this.sb.remove(0, v.currentTime - 30); });
  }
}

function stop() {
  gen++;
  loaders = [];
  try { if (ms && ms.readyState === 'open') ms.endOfStream(); } catch (e) {}
  v.removeAttribute('src'); v.load();
  ms = null; errors = []; switches = 0; errEl.textContent = ''; statsEl.textContent = '';
  for (const k in tracks) { const tt = tracks[k]; tt.mode = 'disabled'; while (tt.cues && tt.cues.length) tt.removeCue(tt.cues[0]); cueSeen[k] = {}; }
  textKey = '';
  if (trickTimer) { clearInterval(trickTimer); trickTimer = null; } trickRate = 1; v.playbackRate = 1;
  document.getElementById('bar').style.display = 'none';
}

function fillMenus() {
  const p0 = plan.periods.find(p => (p.video || []).length) || plan.periods[0] || {};
  const vids = (p0.video || []).filter(supported).sort((a, b) => a.bw - b.bw);
  qSel.innerHTML = '<option value="-1">Auto (by throughput)</option>' + vids.map((r, i) =>
    `<option value="${i}">${r.h ? r.h + 'p ' : ''}${fmtRate(r.bw)} · ${r.id}</option>`).join('');
  qSel.value = String(level);
  const langs = [...new Set(((p0.audio || []).filter(supported)).map(x => x.lang || ''))];
  aSel.innerHTML = langs.map((l, i) => `<option value="${i}">${l || 'Audio'}</option>`).join('');
  aSel.style.display = langs.length > 1 ? '' : 'none';
  qSel.style.display = vids.length ? '' : 'none';
  const text = plan.text || [];
  text.forEach(trackFor);
  tSel.innerHTML = '<option value="">Subtitles off</option>' + text.map(t => `<option value="${t.key}">${t.label.replace(/</g, '&lt;')}</option>`).join('');
  tSel.style.display = text.length ? '' : 'none';
  document.getElementById('bar').style.display = '';
}

const bb = {
  load(p) {
    stop();
    plan = p;
    const g = gen;
    fillMenus();
    const kinds = ['video', 'audio'].filter(k => plan.periods.some(x => (x[k] || []).some(supported)));
    const unsupported = plan.periods.flatMap(x => [...(x.video || []), ...(x.audio || [])]).filter(r => !supported(r));
    if (unsupported.length) fail('Not playable here: ' + [...new Set(unsupported.map(typeOf))].join(', '));
    if (!kinds.length) return;
    if (plan.protected) fail('Encrypted (ContentProtection): the inline player plays clear content only.');
    ms = new MediaSource();
    v.src = URL.createObjectURL(ms);
    ms.addEventListener('sourceopen', () => {
      if (g !== gen) return;
      if (!plan.dynamic && plan.duration) ms.duration = plan.duration;
      loaders = kinds.map(k => new Loader(k));
      const start = plan.dynamic ? plan.liveStart : 0;
      loaders.forEach(l => l.seek(start));
      if (plan.dynamic) v.addEventListener('loadedmetadata', () => { v.currentTime = start; }, { once: true });
      v.play().catch(() => {});
    }, { once: true });
  },
  update(p) { if (plan && p) { plan.periods = p.periods; plan.duration = p.duration; loaders.forEach(l => l.done = false); } },
  cues(key, list) {
    const tt = tracks[key]; if (!tt) return;
    const seen = cueSeen[key];
    for (const [s, e, text, row, settings] of list) {
      const id = s.toFixed(3) + '|' + text;
      if (seen[id]) { if (e > seen[id].endTime) seen[id].endTime = e; continue; }
      // A cue cut at a segment boundary continues in the next segment: one cue.
      const prev = seen['end|' + s.toFixed(3) + '|' + text];
      if (prev) { prev.endTime = Math.max(prev.endTime, e); seen['end|' + e.toFixed(3) + '|' + text] = prev; continue; }
      let c;
      try { c = new VTTCue(s, e, text); } catch (x) { continue; }
      if (row >= 0) { c.snapToLines = false; c.line = Math.round(6 + row * 5.8); c.align = 'center'; }
      applySettings(c, settings);
      tt.addCue(c);
      seen[id] = c; seen['end|' + e.toFixed(3) + '|' + text] = c;
    }
  },
  trick(r) {
    trickRate = r;
    if (trickTimer) { clearInterval(trickTimer); trickTimer = null; }
    if (r > 0) { v.playbackRate = r; v.play().catch(() => {}); return; }
    // Rewind: MSE can't play backwards, so step back a quarter second at a time, as players do.
    v.pause(); v.playbackRate = 1;
    trickTimer = setInterval(() => {
      const t = Math.max(0, v.currentTime + r * 0.25);
      v.currentTime = t;
      if (t <= 0) bb.trick(1);
    }, 250);
  },
  selectText(match) {
    const t = (plan && plan.text || []).find(x => match && (x.label.includes(match) || x.key.includes(match)));
    showText(t ? t.key : '');
  },
  stop,
  state() {
    const vl = loaders.find(l => l.kind === 'video'), q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : null;
    return { time: v.currentTime, paused: v.paused, readyState: v.readyState, width: v.videoWidth, height: v.videoHeight,
             ahead: vl ? vl.ahead() : (loaders[0] ? loaders[0].ahead() : 0), rep: vl && vl.rep ? vl.rep.id : null,
             throughput, switches, dropped: q ? q.droppedVideoFrames : 0, errors, ended: v.ended,
             text: textKey, cue: activeCue(), rate: trickRate };
  }
};
window.bb = bb;
function activeCue() {
  const tt = tracks[textKey];
  if (!tt || !tt.activeCues) return '';
  return Array.from(tt.activeCues).map(c => c.text).join(' | ');
}
tSel.onchange = () => showText(tSel.value);
setInterval(() => { if (textKey && plan) post('textNeed', { key: textKey, t: v.currentTime }); }, 700);

qSel.onchange = () => { level = parseInt(qSel.value, 10); };
aSel.onchange = () => {
  audioLang = parseInt(aSel.value, 10);
  const al = loaders.find(l => l.kind === 'audio');
  if (al && al.sb && !al.sb.updating) { const t = v.currentTime; al.sb.remove(t + 1, Infinity); al.init = null; al.seek(t + 1); al.t = t + 1; }
};
v.addEventListener('seeking', () => loaders.forEach(l => l.seek(v.currentTime)));
v.addEventListener('error', () => fail('Video element: ' + (v.error ? v.error.message || ('code ' + v.error.code) : 'error')));

setInterval(() => { const g = gen; loaders.forEach(l => l.tick(g)); if (loaders.length && loaders.every(l => l.done) && ms && ms.readyState === 'open' && !loaders.some(l => l.busy)) { try { ms.endOfStream(); } catch (e) {} } }, 100);
setInterval(() => {
  if (!loaders.length) return;
  const s = bb.state(), vl = loaders.find(l => l.kind === 'video'), al = loaders.find(l => l.kind === 'audio');
  const lines = [];
  const head = [];
  if (s.width) head.push(s.width + '×' + s.height);
  head.push('buffer ' + s.ahead.toFixed(1) + ' s');
  if (throughput) head.push('network ' + fmtRate(throughput));
  if (s.dropped) head.push(s.dropped + ' dropped');
  lines.push(head.join('  ·  '));
  if (vl && vl.rep) lines.push('video ' + vl.rep.id + ' · ' + fmtRate(vl.rep.bw) + ' · ' + vl.rep.codecs + (level < 0 ? ' (auto)' : '') + (switches ? ' · ' + switches + ' switch' + (switches === 1 ? '' : 'es') : ''));
  if (al && al.rep) lines.push('audio ' + al.rep.id + (al.rep.lang ? ' (' + al.rep.lang + ')' : '') + ' · ' + al.rep.codecs);
  if (textKey && tracks[textKey]) { const tt = tracks[textKey]; lines.push('text ' + tt.label + ' · ' + (tt.cues ? tt.cues.length : 0) + ' cues'); }
  statsEl.textContent = lines.join('\n');
  post('stats', { text: lines.join('\n'), time: v.currentTime, rate: trickRate });
}, 1000);
post('ready');
</script>
</body></html>
"""#
}
