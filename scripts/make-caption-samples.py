"""Makes samples/streaming/captions: 12 s of 160x90 video with CEA-608 captions in its SEI (CC1
pop-on, CC3 roll-up), as TS segments for HLS and fMP4 segments for DASH; WebVTT and TTML text in
fMP4, WebVTT segments, an SDH sidecar file, an I-frame playlist and a thumbnail sprite.
master.m3u8 and captions.mpd are written by hand and left alone.

    python3 scripts/make-caption-samples.py samples/streaming/captions /tmp/work    (needs ffmpeg with libx264)
"""
import struct, sys, os, subprocess, glob
out, tmp = sys.argv[1], sys.argv[2]
os.makedirs(tmp, exist_ok=True)
os.makedirs(out, exist_ok=True)
def run(*a): subprocess.run(a, check=True)

def box(t, *parts):
    body = b''.join(parts); return struct.pack('>I', 8 + len(body)) + t.encode() + body
def full(t, v, f, *parts): return box(t, struct.pack('>I', (v << 24) | f), *parts)

# ---------- 608 schedule (frame numbers at 30 fps) ----------
def parity(b): return b | 0x80 if bin(b).count('1') % 2 == 0 else b
def ctl(a, b): p = (parity(a), parity(b)); return [p, p]
def chars(s):
    bs = list(s.encode('latin-1'))
    if len(bs) % 2: bs.append(0)
    return [(parity(bs[i]), parity(bs[i + 1])) for i in range(0, len(bs), 2)]
PAC = {1: (0x11, 0x40), 2: (0x11, 0x60), 12: (0x13, 0x40), 13: (0x13, 0x60), 14: (0x14, 0x40), 15: (0x14, 0x60)}
def popon(lines, bottom=15, ch=0x14):
    seq = ctl(ch, 0x20) + ctl(ch, 0x2E)
    for i, l in enumerate(lines):
        a, b = PAC[bottom - len(lines) + 1 + i]; seq += ctl(a, b) + chars(l)
    return seq + ctl(ch, 0x2F)
field1, field2 = {}, {}
def place(d, frame, pairs, end=False):
    start = frame - len(pairs) + 1 if end else frame
    for i, p in enumerate(pairs):
        assert start + i not in d, (frame, i); d[start + i] = p
place(field1, 15, popon(['HELLO FROM CC1']), end=True)            # 0.467 s
place(field1, 75, ctl(0x14, 0x2C))                                # clear 2.5 s
place(field1, 110, popon(['TWO LINES', 'OF CAPTIONS']), end=True) # 3.633 s
place(field1, 165, ctl(0x14, 0x2C))                               # 5.5 s
place(field1, 200, popon(['TOP OF THE SCREEN'], bottom=1), end=True)  # 6.633 s, row 1
place(field1, 270, ctl(0x14, 0x2C))                               # 9.0 s
place(field2, 30, ctl(0x15, 0x25) + ctl(0x14, 0x60) + chars('ROLL ONE') + ctl(0x15, 0x2D) + chars('ROLL TWO'))
place(field2, 150, ctl(0x15, 0x2C))

def sei(f1, f2):
    cc = b''
    for t, p in ((0, f1), (1, f2)):
        cc += bytes([0xF8 | t, 0x80, 0x80]) if p is None else bytes([0xFC | t, p[0], p[1]])
    payload = bytes([0xB5, 0x00, 0x31]) + b'GA94' + bytes([0x03, 0x40 | 2, 0xFF]) + cc + b'\xFF'
    rbsp = b'\x06' + bytes([4, len(payload)]) + payload + b'\x80'
    o = bytearray(); z = 0
    for b in rbsp:
        if z >= 2 and b <= 3: o.append(3); z = 0
        o.append(b); z = z + 1 if b == 0 else 0
    return b'\x00\x00\x00\x01' + bytes(o)

raw = os.path.join(tmp, 'v.h264')
run('ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=s=160x90:r=30:d=12', '-c:v', 'libx264', '-bf', '0', '-g', '30',
    '-x264-params', 'aud=1:scenecut=0', '-pix_fmt', 'yuv420p', '-b:v', '60k', '-f', 'h264', raw)
src = open(raw, 'rb').read(); aud = b'\x00\x00\x00\x01\x09'; parts = src.split(aud)
res = bytearray(parts[0])
for i, p in enumerate(parts[1:]): res += aud + p[:1] + sei(field1.get(i), field2.get(i)) + p[1:]
cc = os.path.join(tmp, 'cc.h264'); open(cc, 'wb').write(res)

# HLS: TS segments of 2 s (60 frames each), PTS from 1.4 s (ffmpeg's default).
for f in glob.glob(os.path.join(out, '*')):
    if os.path.basename(f) not in ('master.m3u8', 'captions.mpd'): os.remove(f)
frames = [aud + p for p in bytes(res).split(aud)[1:]]
for i in range(6):
    chunk = os.path.join(tmp, 'chunk%d.h264' % i)
    open(chunk, 'wb').write(b''.join(frames[i * 60:(i + 1) * 60]))
    run('ffmpeg', '-v', 'error', '-y', '-f', 'h264', '-framerate', '30', '-i', chunk, '-c', 'copy', '-output_ts_offset', str(i * 2),
        '-f', 'mpegts', os.path.join(out, 'video%d.ts' % i))
# DASH: one fMP4 fragmented every 2 s, cut into an init segment and media segments.
frag = os.path.join(tmp, 'frag.mp4')
run('ffmpeg', '-v', 'error', '-y', '-f', 'h264', '-framerate', '30', '-i', cc, '-c', 'copy', '-movflags', '+frag_keyframe+empty_moov+default_base_moof',
    '-min_frag_duration', '1900000', '-f', 'mp4', frag)
data = open(frag, 'rb').read(); p = 0; init = b''; segs = []; cur = b''
while p < len(data):
    size, = struct.unpack('>I', data[p:p + 4]); t = data[p + 4:p + 8].decode()
    b = data[p:p + size]
    if t in ('ftyp', 'moov'): init += b
    elif t == 'moof': cur = b
    elif t == 'mdat': segs.append(cur + b); cur = b''
    p += size
open(os.path.join(out, 'video-init.mp4'), 'wb').write(init)
for i, sg in enumerate(segs): open(os.path.join(out, 'video-%d.m4s' % (i + 1)), 'wb').write(box('styp', b'msdh', struct.pack('>I', 0), b'msdhmsix') + sg)
# Thumbnails: one 4×3 sprite, a tile a second.
run('ffmpeg', '-v', 'error', '-y', '-f', 'h264', '-framerate', '30', '-i', cc, '-vf', "select='not(mod(n\\,30))',tile=4x3", '-fps_mode', 'vfr', '-frames:v', '1', '-q:v', '5', os.path.join(out, 'tiles.jpg'))

# ---------- cues ----------
EN = [(0.5, 2.5, 'Subtitle one'), (3.0, 5.0, 'Subtitle two\nacross a boundary'), (6.2, 8.0, 'Subtitle three'), (9.0, 11.5, 'Subtitle four')]
ES = [(0.5, 2.5, 'Subtítulo uno'), (3.0, 5.0, 'Subtítulo dos'), (6.2, 8.0, 'Subtítulo tres'), (9.0, 11.5, 'Subtítulo cuatro')]
SEG = [(i * 2.0, i * 2.0 + 2.0) for i in range(6)]
def ts(t): h = int(t // 3600); m = int(t % 3600 // 60); s = t % 60; return '%02d:%02d:%06.3f' % (h, m, s)

# Sidecar WebVTT (SDH)
sdh = [(0.5, 2.5, '[upbeat music]\nSubtitle one'), (3.0, 5.0, 'Subtitle two\nacross a boundary'), (6.2, 8.0, '[door closes]\nSubtitle three'), (9.0, 11.5, 'Subtitle four')]
open(os.path.join(out, 'sdh-en.vtt'), 'w').write('WEBVTT\n\n' + ''.join('%s --> %s\n%s\n\n' % (ts(a), ts(b), t) for a, b, t in sdh))
# HLS WebVTT segments, on the TS timeline (PTS 1.4 s = 126000 is cue time 0).
for i, (s0, s1) in enumerate(SEG):
    cues = [(a, b, t) for a, b, t in EN if a < s1 and b > s0]
    open(os.path.join(out, 'subs-en-%d.vtt' % i), 'w').write('WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:126000,LOCAL:00:00:00.000\n\n' + ''.join('%s --> %s\n%s\n\n' % (ts(a), ts(b), t) for a, b, t in cues))
open(os.path.join(out, 'subs-en.m3u8'), 'w').write('#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-PLAYLIST-TYPE:VOD\n' +
    ''.join('#EXTINF:2.000,\nsubs-en-%d.vtt\n' % i for i in range(6)) + '#EXT-X-ENDLIST\n')

# fMP4 text tracks: WebVTT (wvtt) and TTML (stpp), 2 s segments, timescale 1000.
TSC = 1000
def init_text(entry, lang):
    ftyp = box('ftyp', b'iso6', struct.pack('>I', 0), b'iso6cmfcdash')
    mat = struct.pack('>9I', 0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000)
    mvhd = full('mvhd', 0, 0, struct.pack('>IIII', 0, 0, TSC, 0), struct.pack('>IH', 0x10000, 0x100), b'\0' * 10, mat, b'\0' * 24, struct.pack('>I', 2))
    tkhd = full('tkhd', 0, 3, struct.pack('>IIIII', 0, 0, 1, 0, 0), b'\0' * 8, b'\0' * 8, mat, struct.pack('>II', 0, 0))
    l = [ord(c) - 0x60 for c in lang]; code = (l[0] << 10) | (l[1] << 5) | l[2]
    mdhd = full('mdhd', 0, 0, struct.pack('>IIII', 0, 0, TSC, 0), struct.pack('>HH', code, 0))
    if entry == 'wvtt':
        hdlr = full('hdlr', 0, 0, struct.pack('>I', 0), b'text', b'\0' * 12, b'WebVTT\0')
        se = box('wvtt', b'\0' * 6, struct.pack('>H', 1), box('vttC', b'WEBVTT')); mh = full('nmhd', 0, 0)
    else:
        hdlr = full('hdlr', 0, 0, struct.pack('>I', 0), b'subt', b'\0' * 12, b'TTML\0')
        se = box('stpp', b'\0' * 6, struct.pack('>H', 1), b'http://www.w3.org/ns/ttml\0', b'\0', b'\0'); mh = full('sthd', 0, 0)
    e = lambda t: full(t, 0, 0, struct.pack('>I', 0))
    stbl = box('stbl', full('stsd', 0, 0, struct.pack('>I', 1), se), e('stts'), e('stsc'), full('stsz', 0, 0, struct.pack('>II', 0, 0)), e('stco'))
    minf = box('minf', mh, box('dinf', full('dref', 0, 0, struct.pack('>I', 1), full('url ', 0, 1))), stbl)
    return ftyp + box('moov', mvhd, box('trak', tkhd, box('mdia', mdhd, hdlr, minf)), box('mvex', full('trex', 0, 0, struct.pack('>IIIII', 1, 1, 0, 0, 0))))
def media(samples, start, seq):
    def moof(off):
        trun = full('trun', 0, 0x301, struct.pack('>Ii', len(samples), off), b''.join(struct.pack('>II', d, len(b)) for d, b in samples))
        return box('moof', full('mfhd', 0, 0, struct.pack('>I', seq)), box('traf', full('tfhd', 0, 0x20000, struct.pack('>I', 1)), full('tfdt', 1, 0, struct.pack('>Q', start)), trun))
    m = moof(0); m = moof(len(m) + 8)
    return box('styp', b'msdh', struct.pack('>I', 0), b'msdhmsix') + m + box('mdat', b''.join(b for _, b in samples))
open(os.path.join(out, 'wvtt-en-init.mp4'), 'wb').write(init_text('wvtt', 'eng'))
open(os.path.join(out, 'ttml-es-init.mp4'), 'wb').write(init_text('stpp', 'spa'))
for i, (s0, s1) in enumerate(SEG):
    a, b = int(s0 * TSC), int(s1 * TSC)
    # wvtt: samples cover the segment; cues cut at its edges.
    samples, t = [], a
    for c0, c1, text in EN:
        c0, c1 = max(int(c0 * TSC), a), min(int(c1 * TSC), b)
        if c1 <= c0: continue
        if c0 > t: samples.append((c0 - t, box('vtte')))
        samples.append((c1 - c0, box('vttc', box('payl', text.encode())))); t = c1
    if b > t: samples.append((b - t, box('vtte')))
    open(os.path.join(out, 'wvtt-en-%d.m4s' % (i + 1)), 'wb').write(media(samples, a, i + 1))
    # stpp: one TTML document per segment, times on the track timeline.
    ps = ''.join('<p begin="%s" end="%s">%s</p>' % (ts(max(c0, s0)), ts(min(c1, s1)), t.replace('\n', '<br/>')) for c0, c1, t in ES if c0 < s1 and c1 > s0)
    doc = ('<?xml version="1.0" encoding="UTF-8"?><tt xmlns="http://www.w3.org/ns/ttml" xml:lang="es"><body><div>%s</div></body></tt>' % ps).encode()
    open(os.path.join(out, 'ttml-es-%d.m4s' % (i + 1)), 'wb').write(media([(b - a, doc)], a, i + 1))

# ---------- I-frame playlist over the TS segments ----------
def iframes(path):
    d = open(path, 'rb').read(); out = []; cur = None; pts0 = None
    for p in range(0, len(d), 188):
        pkt = d[p:p + 188]; pid = (pkt[1] & 0x1F) << 8 | pkt[2]; pusi = pkt[1] & 0x40; afc = (pkt[3] >> 4) & 3
        if pid != 0x100 or not pusi: continue
        rai = afc & 2 and pkt[4] > 0 and pkt[5] & 0x40
        s = 4 + (1 + pkt[4] if afc & 2 else 0)
        pes = pkt[s:]
        pts = ((pes[9] & 0x0E) << 29 | pes[10] << 22 | (pes[11] & 0xFE) << 14 | pes[12] << 7 | pes[13] >> 1) if pes[7] & 0x80 else None
        if cur is not None: out.append((cur[0], p - cur[0], cur[1])); cur = None
        if rai: cur = (p, pts)
    return out
lines = ['#EXTM3U', '#EXT-X-VERSION:4', '#EXT-X-TARGETDURATION:1', '#EXT-X-PLAYLIST-TYPE:VOD', '#EXT-X-I-FRAMES-ONLY']
entries = []
for i in range(6):
    for off, ln, pts in iframes(os.path.join(out, 'video%d.ts' % i)): entries.append((i, off, ln, pts))
for k, (i, off, ln, pts) in enumerate(entries):
    nxt = entries[k + 1][3] if k + 1 < len(entries) else pts + 90000
    lines += ['#EXTINF:%.3f,' % ((nxt - pts) / 90000), '#EXT-X-BYTERANGE:%d@%d' % (ln, off), 'video%d.ts' % i]
open(os.path.join(out, 'iframes.m3u8'), 'w').write('\n'.join(lines + ['#EXT-X-ENDLIST', '']))
# Image playlist (EXT-X-IMAGE-STREAM-INF): one 4×3 sprite of 1 s tiles.
open(os.path.join(out, 'tiles.m3u8'), 'w').write('#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:12\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-IMAGES-ONLY\n'
    '#EXTINF:12.000,\n#EXT-X-TILES:RESOLUTION=160x90,LAYOUT=4x3,DURATION=1.000\ntiles.jpg\n#EXT-X-ENDLIST\n')
# Video playlist.
segs = sorted(glob.glob(os.path.join(out, 'video*.ts')), key=lambda f: int(os.path.basename(f)[5:-3]))
open(os.path.join(out, 'video.m3u8'), 'w').write('#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-PLAYLIST-TYPE:VOD\n' +
    ''.join('#EXTINF:2.000,\n%s\n' % os.path.basename(f) for f in segs) + '#EXT-X-ENDLIST\n')
print('ok', len(entries), 'iframes')
