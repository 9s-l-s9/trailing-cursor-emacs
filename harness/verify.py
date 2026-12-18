"""Check lossless nested-compositor output, independently of module callbacks."""
from bisect import bisect_right
from itertools import pairwise
import json
import math
from pathlib import Path
import re
from statistics import median
import subprocess as sp
import sys

from PIL import Image, ImageChops


def frames(root):
    # Sway's screencopy ready event timestamps pixels with CLOCK_MONOTONIC.
    offset = float((root / 'offset').read_text())
    stamps = re.findall(r'\.ready\((\d+), (\d+), (\d+)\)', (root / 'wf.log').read_text())
    times = [(int(hi) << 32) + int(sec) + int(ns) / 1e9 for hi, sec, ns in stamps]
    movie = root / 'raw.mkv'
    pts = sp.check_output(['ffprobe', '-loglevel', 'error', '-show_entries',
                           'packet=pts_time', '-of', 'csv=p=0', movie], text=True)
    pts = list(map(float, pts.splitlines()))
    # wf-recorder can discard an outstanding copy at SIGINT. Never silently
    # shift frames after a dropped capture or timestamp discontinuity.
    assert 0 <= len(times) - len(pts) <= 2
    assert max(abs(t-times[0]-p) for t, p in zip(times, pts)) < .0011
    cmd = ['ffmpeg', '-v', 'error', '-threads', '1', '-i', movie, '-fps_mode',
           'passthrough', '-pix_fmt', 'rgb24', '-f', 'rawvideo', '-']
    with sp.Popen(cmd, stdout=sp.PIPE) as decoder:
        for t in times[:len(pts)]:
            pixels = decoder.stdout.read(900*504*3)
            yield t + offset, Image.frombytes('RGB', (900, 504), pixels).crop((0, 0, 900, 462))
        assert decoder.wait() == 0


def describe(name, values):
    values = sorted(values)
    p95 = values[math.ceil(.95*len(values))-1]
    print(f'{name:26} n={len(values):4} min={values[0]:6.2f} median={median(values):6.2f}'
          f' p95={p95:6.2f} max={values[-1]:6.2f}')
    return p95


def verify_typing(root):
    # Compare each newly typed cell with its final appearance in the
    # recording. A moving rectangle covering the glyph fails this check.
    result = (root / 'result').read_text()
    assert 'write about Emacs\n' in result
    stamps = [float(t) for t in re.findall(r'\(([0-9.]+) ', result)]
    assert len(stamps) == 6 and 0 < stamps[1]-stamps[0] < .1
    images = [(t, im.crop((0,66,620,88))) for t,im in frames(root)
              if stamps[0]-.05 < t < stamps[-1]+.3]
    # The faded trail is turquoise over near-neutral text and background.
    # Count its translucent pixels too. A cursor alone covers 11 * 22.
    def trail_pixels(im):
        red, green, _ = im.split()
        return sum(ImageChops.subtract(green, red).histogram()[30:])

    assert any(trail_pixels(im) > 1000 for t, im in images
               if stamps[0] <= t <= stamps[1]), 'no jump captured'
    delays = []
    for i, t0 in enumerate(stamps[1:]):
        x = (48+i)*11
        rect = (x, 0, x+11, 22)
        glyph = images[-1][1].crop(rect)
        assert len(glyph.getcolors()) > 1
        visible = next(t for t,im in images if t >= t0
                       and im.crop(rect).tobytes() == glyph.tobytes())
        delays.append(1000*(visible-t0))
    describe('edit to visible cell (ms)', delays)
    assert max(delays) < 50, delays


def verify(root):
    output = json.loads((root / 'outputs.json').read_text())[0]
    mode = output['current_mode']
    assert (mode['width'], mode['height'], output['scale']) == (900, 504, 1)
    hz = mode['refresh']/1000
    events = [line.split() for line in (root / 'events').read_text().splitlines()]
    requested = [float(e[0]) for e in events]
    assert sum(int(e[-1]) for e in events if e[2] == 'gc') >= 12
    records = [[] for _ in events]
    pages = {}
    times = []
    ordinary = left = right = None
    wrong = []
    glyph_checks = 0
    for t, im in frames(root):
        times.append(t)
        i = bisect_right(requested, t)-1
        if i < 0 or t > requested[-1]+.21:
            continue
        event = events[i]
        kind = event[2]
        dt = (t-requested[i])*1000
        # The test uses no saturated reds except the opaque cursor.
        box = im.getchannel(0).point([0]*255+[255]).getbbox()
        if kind in ('before-scroll', 'forward-scroll', 'backward-scroll',
                    'scroll-only', 'same-row-scroll', 'end-jump', 'start-jump'):
            # Include the translucent tip. The page marker is in column
            # 84, outside the trail, and changes with the window start.
            _, green, blue = im.split()
            trail = ImageChops.subtract(blue, green).point([0]*61+[255]*195)
            pages.setdefault(i, []).append((im.getpixel((854, 2)), trail.getbbox()))
        if i == 0 and dt > 100:
            left = im
        if i == 1 and dt > 100:
            right = im
            ordinary = left.copy()
            rect = (8, 220, 18, 242)
            ordinary.paste(right.crop(rect), rect)
        diff = None
        if ordinary is not None:
            diff = ImageChops.difference(im, ordinary).getbbox()
            if kind == 'type' and (not box or box[2]-box[0] != 10 or diff != box):
                wrong.append((i, kind, dt, box, diff))
            if kind == 'horizontal' and box and box[2]-box[0] > 100:
                # The destination must be bit-identical to the stock glyph.
                # Every covered character behind it must be completely hidden.
                x = int(event[3])
                target = (x, 220, x+10, 242)
                expected = left if x == 8 else right
                assert im.crop(target).tobytes() == expected.crop(target).tobytes()
                middle = im.crop((box[0]+10, 220, box[2]-10, 242))
                assert middle.getcolors() == [(middle.width*22, (255,0,255))]
                glyph_checks += 1
            if kind in ('horizontal', 'stalled', 'gc', 'return', 'redisplay') and dt > 550:
                expected = left if event[3] == '8' else right
                if ImageChops.difference(im, expected).getbbox():
                    wrong.append((i, kind, dt, box, diff))
        records[i].append((dt, box, diff))
    intervals = [(b-a)*1000 for a,b in pairwise(times)]
    print(f'{hz:g} Hz output, {1000/median(intervals):.2f} Hz median capture rate')
    describe('capture intervals (ms)', intervals)
    assert median(intervals) <= 1000/hz + .5
    baseline, enabled, cadence, short = [], [], [], []
    for i, (event, rows) in enumerate(zip(events, records)):
        kind = event[2]
        x,y,w,h = map(int, event[3:7])
        assert rows, event
        if kind == 'baseline':
            baseline.append(next(t for t,b,d in rows if b and b[0] == x))
        if kind in ('horizontal', 'gc', 'redisplay', 'stalled', 'return', 'async'):
            assert (w,h) == (10,22)
            full = [t for t,b,d in rows if b and b[2]-b[0] > 300]
            assert full, event
            if kind != 'async':
                enabled.append(full[0])
            # A native target alone before stretch would flash visibly.
            for t, b, d in rows:
                if t < full[0] and b and b[0] == x and b[2] == x+w:
                    wrong.append(('flash', i, t))
            changed = []
            last = None
            for t,b,d in rows:
                if full[0] <= t < 230 and b != last:
                    changed.append(t)
                    last = b
            cadence.extend(b-a for a,b in pairwise(changed))
            assert len(changed) >= .14 * hz, (kind, changed)
        if kind == 'type':
            short.append(next(t for t,b,d in rows if b and b[0] > x-w))
        if kind == 'diagonal':
            assert any(d and d[2]-d[0] > 90 and d[3]-d[1] > 100 for t,b,d in rows)
        if kind == 'vertical':
            assert any(b and b[3]-b[1] > 400 and b[2]-b[0] == 10 for t,b,d in rows)
        if kind == 'bar-move':
            assert any(b and b[2]-b[0] > 350 for t,b,d in rows)
            assert rows[-1][1] == (408,0,410,22)
        if kind == 'hbar-move':
            assert any(b and b[2]-b[0] > 300 and b[3]-b[1] == 3 for t,b,d in rows)
            assert rows[-1][1] == (8,19,17,22)
        if kind == 'retarget':
            assert any(b and b[2] == 818 and b[0] < 408 for t,b,d in rows)
        if kind == 'reversed':
            assert any(b and b[0] == 8 and b[2] > 350 for t,b,d in rows)
        if kind in ('scroll', 'disable'):
            assert rows[-1][1][:2] == (x,y)
        if i in pages and kind != 'before-scroll':
            old_page, old_cursor = pages[i-1][-1]
            page, cursor = pages[i][-1]
            # The block excludes the test's single pixel of line spacing.
            assert page != old_page and cursor == (x, y, x+w, y+h-1), kind
            # A cursor from the next page must never appear over old text.
            assert all(b == old_cursor for p, b in pages[i] if p == old_page), kind
            current = [b for p, b in pages[i] if p == page]
            if kind == 'scroll-only':
                assert all(b == cursor for b in current), kind
            else:
                # The visible text moves in the opposite direction from
                # point on the two short jumps. Test the actual pixels.
                forward = kind in ('forward-scroll', 'same-row-scroll', 'end-jump')
                edge = 3 if forward else 1
                assert all(b and b[edge] == cursor[edge] for b in current), (kind, current)
                assert any(b[3]-b[1] > 2*h for b in current), (kind, current)
        print(f'{kind:15} {len(rows):3} frames   end {rows[-1][1]}')
    describe('native onset (ms)', baseline)
    describe('animated onset (ms)', enabled)
    describe('short translation (ms)', short)
    p95 = describe('changed frames (ms)', cadence)
    print(f'Intervals > 1.5 periods: {sum(v>1500/hz for v in cadence)}')
    assert p95 <= median(cadence) + 1000/hz
    print(f'Exact target and opaque color checks: {glyph_checks}')
    assert glyph_checks > 0
    assert not wrong, wrong[:12]


if __name__ == '__main__':
    root = Path(sys.argv[1])
    if (root / 'result').exists():
        verify_typing(root)
    else:
        verify(root)
