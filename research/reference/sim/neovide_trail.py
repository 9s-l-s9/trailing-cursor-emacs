#!/usr/bin/env python3
"""
Numeric oracle for the Neovide cursor trail.

Line-by-line port of neovide@ade2d9cd:
  src/renderer/animation_utils.rs:83-128   CriticallyDampedSpringAnimation
  src/renderer/cursor_renderer/mod.rs:107-209  Corner (update / jump /
                                               get_destination /
                                               calculate_direction_alignment)
  src/renderer/cursor_renderer/mod.rs:454-566  CursorRenderer::animate
                                               (corner subset only)
  src/renderer/cursor_renderer/mod.rs:568-587  snapped_corner / draw_rectangle
  src/window/application.rs:91,424-434         MAX_ANIMATION_DT sub-stepping

WHAT THIS REPRODUCES EXACTLY
  * the critically damped spring integration (closed form, exact per step)
  * the per-corner direction-dependent animation_length
  * the short-jump (typing) branch
  * the retarget rule: position reset to the new error, velocity PRESERVED
  * the instant-snap rule for animation_length <= dt
  * the 0.01 px per-axis stop threshold
  * the frame sub-stepping at MAX_ANIMATION_DT = 1/120 s
  * the integer pixel snapping applied at draw time

WHAT THIS SIMPLIFIES (stated explicitly, per the WP3 brief)
  * float64 instead of Rust f32.  Divergence is far below the 0.01 px stop
    threshold over the horizon simulated here; it is NOT a model difference.
  * dt is the ideal frame period.  The real app adds a catch-up term
    (application.rs:452-464) that inflates dt when the previous frame ran
    late; in steady state that term is ~0.
  * no VFX, no blink, no scroll animation, no window position animation.
  * the cursor is assumed to stay in one window and to keep the Block shape,
    so `cursor_dimensions` and `relative_position` are constant.
  * `snapped_corner` assumes glamour's Point2::fract() is componentwise
    Rust f32::fract (x - x.trunc()) and that .round() is f32::round
    (half away from zero).  UNVERIFIED - glamour 0.18.0 source was not
    available in the sandbox.  Use --no-snap to see unsnapped corners.

Usage:
    python3 neovide_trail.py                 # run all fixtures, print tables
    python3 neovide_trail.py --csv out/      # also write per-frame CSV
    python3 neovide_trail.py --self-test     # verify discrete == closed form
"""

import argparse
import copy
import csv
import math
import os
import sys

# --- pinned defaults --------------------------------------------------------
# src/renderer/cursor_renderer/mod.rs:71-93  impl Default for CursorSettings
ANIMATION_LENGTH = 0.150        # g:neovide_cursor_animation_length
SHORT_ANIMATION_LENGTH = 0.04   # g:neovide_cursor_short_animation_length
TRAIL_SIZE = 1.0                # g:neovide_cursor_trail_size
ANTIALIASING = True

# src/window/application.rs:91
MAX_ANIMATION_DT = 1.0 / 120.0

# src/renderer/cursor_renderer/mod.rs:27
# order: 0 = top-left, 1 = top-right, 2 = bottom-right, 3 = bottom-left  (y down)
STANDARD_CORNERS = [(-0.5, -0.5), (0.5, -0.5), (0.5, 0.5), (-0.5, 0.5)]
CORNER_NAMES = ["TL", "TR", "BR", "BL"]

# --- default fixture geometry ----------------------------------------------
# Deliberately round so the tables can be checked by hand.  Override on the
# command line; the harness MUST record the values it actually used
# (research/contracts.md, "Fixture contract").
CELL_W = 10.0
CELL_H = 22.0


def f32_min(a, b):
    """Rust f32::min - returns the other operand if one is NaN."""
    if math.isnan(a):
        return b
    if math.isnan(b):
        return a
    return a if a < b else b


def f32_max(a, b):
    if math.isnan(a):
        return b
    if math.isnan(b):
        return a
    return a if a > b else b


def normalize(vx, vy):
    """glamour Vector2::normalize.  Zero vector -> (nan, nan)."""
    n = math.hypot(vx, vy)
    if n == 0.0:
        return (float("nan"), float("nan"))
    return (vx / n, vy / n)


def rust_round(x):
    """Rust f32::round - half away from zero (NOT banker's rounding)."""
    return math.floor(x + 0.5) if x >= 0 else math.ceil(x - 0.5)


def rust_fract(x):
    """Rust f32::fract - x - x.trunc()."""
    return x - math.trunc(x)


class Spring:
    """animation_utils.rs:83-128 CriticallyDampedSpringAnimation.

    `position` is NOT the corner position.  It is the remaining offset
    (destination - current_position), driven to zero.
    """

    __slots__ = ("position", "velocity")

    def __init__(self):
        self.position = 0.0
        self.velocity = 0.0

    def reset(self):
        self.position = 0.0
        self.velocity = 0.0

    def update(self, dt, animation_length):
        # animation_utils.rs:89-92
        if animation_length <= dt:
            self.reset()
            return False
        # animation_utils.rs:93-95
        if self.position == 0.0:
            return False

        zeta = 1.0
        omega = 4.0 / (zeta * animation_length)     # animation_utils.rs:104

        a = self.position                            # animation_utils.rs:109
        b = self.position * omega + self.velocity    # animation_utils.rs:110
        c = math.exp(-omega * dt)                    # animation_utils.rs:112

        self.position = (a + b * dt) * c             # animation_utils.rs:114
        self.velocity = c * (-a * omega - b * dt * omega + b)  # :115

        if abs(self.position) < 0.01:                # animation_utils.rs:117
            self.reset()
            return False
        return True


class Corner:
    """cursor_renderer/mod.rs:96-209"""

    def __init__(self, index):
        self.index = index
        self.current_position = (0.0, 0.0)
        self.relative_position = STANDARD_CORNERS[index]   # Block shape
        self.previous_destination = (-1000.0, -1000.0)     # mod.rs:112
        self.ax = Spring()
        self.ay = Spring()
        self.animation_length = 0.0                        # mod.rs:115

    # mod.rs:180-189
    def get_destination(self, center, dims):
        w, h = dims
        rx, ry = self.relative_position
        return (center[0] + rx * w, center[1] + ry * h)

    # mod.rs:191-208
    def calculate_direction_alignment(self, dims, center):
        cd = self.get_destination(center, dims)
        corner_dir = normalize(*self.relative_position)
        travel_dir = normalize(cd[0] - self.previous_destination[0],
                               cd[1] - self.previous_destination[1])
        return travel_dir[0] * corner_dir[0] + travel_dir[1] * corner_dir[1]

    # mod.rs:158-178
    def jump(self, center, dims, alignment):
        cd = self.get_destination(center, dims)
        w, h = dims
        jx = (cd[0] - self.previous_destination[0]) / w
        jy = (cd[1] - self.previous_destination[1]) / h
        # abs_diff_eq!(jy, 0.0, epsilon = 0.001)
        if abs(jx) <= 2.001 and abs(jy - 0.0) <= 0.001:
            self.animation_length = min(ANIMATION_LENGTH, SHORT_ANIMATION_LENGTH)
        else:
            leading = ANIMATION_LENGTH * min(max(1.0 - TRAIL_SIZE, 0.0), 1.0)
            trailing = ANIMATION_LENGTH
            # lerp(trailing, leading, alignment)
            self.animation_length = trailing + (leading - trailing) * alignment

    # mod.rs:121-156
    def update(self, dims, center, dt, immediate_movement=False):
        cd = self.get_destination(center, dims)
        if cd != self.previous_destination:
            # NOTE: velocity is deliberately NOT reset here.  This is the
            # whole interruption behaviour.  mod.rs:129-135
            self.ax.position = cd[0] - self.current_position[0]
            self.ay.position = cd[1] - self.current_position[1]
            self.previous_destination = cd

        if immediate_movement:
            self.ax.reset()
            self.ay.reset()
            self.current_position = cd
            return False

        animating = self.ax.update(dt, self.animation_length)
        animating |= self.ay.update(dt, self.animation_length)
        self.current_position = (cd[0] - self.ax.position,
                                 cd[1] - self.ay.position)
        return animating


class CursorRenderer:
    """cursor_renderer/mod.rs:243-627, corner subset."""

    def __init__(self, cell_w=CELL_W, cell_h=CELL_H):
        self.dims = (cell_w, cell_h)
        self.corners = [Corner(i) for i in range(4)]
        self.destination = (0.0, 0.0)   # top-left px of the target cell
        self.jumped = False

    # mod.rs:320-373 (single-window, no scroll)
    def set_grid_position(self, col, row):
        w, h = self.dims
        prev = self.destination
        self.destination = (col * w, row * h)
        mx = self.destination[0] - prev[0]
        my = self.destination[1] - prev[1]
        if abs(mx) > 0.01 or abs(my) > 0.01:
            self.jumped = True

    # mod.rs:454-566
    def animate(self, dt):
        w, h = self.dims
        center = (self.destination[0] + w * 0.5, self.destination[1] + h * 0.5)

        animating = False
        if center != (0.0, 0.0):
            if self.jumped:
                alignments = [c.calculate_direction_alignment(self.dims, center)
                              for c in self.corners]
                mn = float("inf")
                mx = float("-inf")
                for a in alignments:
                    mn = f32_min(mn, a)
                    mx = f32_max(mx, a)
                rng = mx - mn
                for i, c in enumerate(self.corners):
                    try:
                        al = (alignments[i] - mn) / rng
                    except ZeroDivisionError:
                        al = float("nan")
                    al = min(max(al, 0.0), 1.0) if math.isfinite(al) else 1.0
                    c.jump(center, self.dims, al)
            for c in self.corners:
                animating |= c.update(self.dims, center, dt)
        self.jumped = False
        return animating

    # mod.rs:568-571
    def snapped_corner(self, i):
        fx = rust_fract(self.destination[0])
        fy = rust_fract(self.destination[1])
        cx, cy = self.corners[i].current_position
        return (rust_round(cx - fx) + fx, rust_round(cy - fy) + fy)

    def polygon(self, snap=True):
        if snap:
            return [self.snapped_corner(i) for i in range(4)]
        return [c.current_position for c in self.corners]


# --- driver -----------------------------------------------------------------

def run(start, events, duration, cell_w, cell_h, fps=60.0, snap=True):
    """Warm-start at `start` = (col,row), settle, then replay `events`.

    events: list of (time_s, col, row), times measured from the end of the
    warm-up.  Returns a list of per-sub-step samples.

    A sample is emitted for the state at t=0 (the instant the new destination
    is first seen by animate(), after the zero-length leading corners have
    snapped but before any time has passed) and after every animation
    sub-step, mirroring application.rs::handle_animation_steps.
    """
    r = CursorRenderer(cell_w, cell_h)
    frame_dt = 1.0 / fps
    num_steps = max(1, math.ceil(frame_dt / MAX_ANIMATION_DT))
    step = frame_dt / num_steps

    # --- warm up: park the cursor at the start cell and let it settle -----
    r.set_grid_position(*start)
    for _ in range(2000):
        if not r.animate(step):
            break
    # force the exact rest state (guards against the 0.01 px residual)
    for c in r.corners:
        c.ax.reset()
        c.ay.reset()
        c.current_position = c.get_destination(
            (r.destination[0] + cell_w * 0.5, r.destination[1] + cell_h * 0.5),
            r.dims)
    r.jumped = False

    events = sorted(events)
    ei = 0
    while ei < len(events) and events[ei][0] <= 0.0:
        _, col, row = events[ei]
        r.set_grid_position(col, row)
        ei += 1

    samples = []

    def emit(t, animating):
        samples.append({
            "t_ms": t * 1000.0,
            "animating": animating,
            "poly": r.polygon(snap),
            "raw": [c.current_position for c in r.corners],
            "anim_len": [c.animation_length for c in r.corners],
            "spring_p": [(c.ax.position, c.ay.position) for c in r.corners],
            "spring_v": [(c.ax.velocity, c.ay.velocity) for c in r.corners],
        })

    if r.jumped:
        # dt = 0 pass on a CLONE: assigns per-corner animation_length,
        # retargets the springs, and snaps every corner whose
        # animation_length <= 0.  No time passes, so this is the analytic
        # t = 0 geometry.  The clone is discarded so that the real timeline
        # below still sees jumped == True on its first sub-step, exactly as
        # cursor_renderer::animate does.
        probe = copy.deepcopy(r)
        probe.animate(0.0)
        real, r = r, probe
        emit(0.0, True)
        r = real
    else:
        emit(0.0, False)

    t = 0.0
    n = 0
    total_steps = int(round(duration / step))
    while n < total_steps:
        while ei < len(events) and events[ei][0] <= t + 1e-12:
            _, col, row = events[ei]
            r.set_grid_position(col, row)
            ei += 1
        animating = r.animate(step)
        t += step
        n += 1
        emit(t, animating)
    return samples


def closed_form(D, animation_length, t, v0=0.0):
    """Exact continuous solution actually implemented by the code.

    p(t) = (a + b t) e^{-w t},  a = D, b = D w + v0,  w = 4 / animation_length
    Returns (p, dp/dt).  `p` is the REMAINING offset; corner position is
    destination - p.
    """
    if animation_length <= 0.0:
        return (0.0, 0.0)
    w = 4.0 / animation_length
    a = D
    b = D * w + v0
    c = math.exp(-w * t)
    return ((a + b * t) * c, c * (b - a * w - b * w * t))


# --- fixtures ---------------------------------------------------------------

def fx_single_cell_typing(cw, ch):
    return dict(name="single-cell-typing",
                start=(0, 0), events=[(0.0, 1, 0)],
                duration=0.70,
                note="col 0 -> col 1, same row. Short branch: all four corners "
                     "get animation_length = 0.04 s. No stretch.")


def fx_horizontal_jump(cw, ch):
    return dict(name="horizontal-jump",
                start=(0, 10), events=[(0.0, 40, 10)],
                duration=0.70,
                note="col 0 -> col 40, same row. Long branch. Right corners "
                     "(TR,BR) alignment 1 -> animation_length 0 -> snap. "
                     "Left corners (TL,BL) alignment 0 -> 0.150 s.")


def fx_vertical_jump(cw, ch):
    return dict(name="vertical-jump",
                start=(10, 0), events=[(0.0, 10, 20)],
                duration=0.70,
                note="row 0 -> row 20, same column. Bottom corners (BR,BL) "
                     "snap, top corners (TL,TR) trail at 0.150 s.")


def fx_diagonal_jump(cw, ch):
    return dict(name="diagonal-jump",
                start=(0, 0), events=[(0.0, 10, 5)],
                duration=0.70,
                note="col 0,row 0 -> col 10,row 5. Alignment is computed in "
                     "PIXEL space, so the cell aspect ratio decides the two "
                     "intermediate corners.")


def fx_reversal(cw, ch):
    return dict(name="reversal",
                start=(0, 10), events=[(0.0, 40, 10), (0.15, 0, 10)],
                duration=0.80,
                note="right 40 cells, then back to the origin at t=150 ms "
                     "(the nominal end of the first animation).")


def fx_interrupted_jump(cw, ch):
    return dict(name="interrupted-jump",
                start=(0, 10), events=[(0.0, 40, 10), (0.05, 80, 10)],
                duration=0.80,
                note="col 0 -> 40 at t=0, then 40 -> 80 at t=50 ms while the "
                     "first animation is still running. Trailing corners keep "
                     "their velocity; leading corners re-snap.")


FIXTURES = [fx_single_cell_typing, fx_horizontal_jump, fx_vertical_jump,
            fx_diagonal_jump, fx_reversal, fx_interrupted_jump]

REPORT_MS = [0.0, 16.0, 33.0, 50.0, 100.0, 150.0]
# extra sample times for the two multi-event fixtures
EXTRA_MS = {
    "reversal": [150.0, 166.0, 183.0, 200.0, 250.0, 300.0],
    "interrupted-jump": [50.0, 66.0, 83.0, 100.0, 150.0, 200.0],
}


def nearest_sample(samples, t_ms):
    return min(samples, key=lambda s: abs(s["t_ms"] - t_ms))


def print_fixture(fx, cw, ch, fps, snap):
    s = run(fx["start"], fx["events"], fx["duration"], cw, ch, fps, snap)
    print("=" * 78)
    print(f"FIXTURE {fx['name']}   cell {cw} x {ch} px, {fps:g} Hz, "
          f"snap={'on' if snap else 'off'}")
    print(f"  {fx['note']}")
    lens = s[1]["anim_len"] if len(s) > 1 else s[0]["anim_len"]
    print("  per-corner animation_length (s): " +
          ", ".join(f"{CORNER_NAMES[i]}={lens[i]:.6g}" for i in range(4)))
    print()
    header = f"{'t (ms)':>8} | " + " | ".join(
        f"{CORNER_NAMES[i]+' x':>9} {CORNER_NAMES[i]+' y':>8}" for i in range(4))
    print(header)
    print("-" * len(header))
    def rows(times):
        for ms in times:
            smp = nearest_sample(s, ms)
            row = f"{smp['t_ms']:8.3f} | "
            row += " | ".join(
                f"{smp['poly'][i][0]:9.3f} {smp['poly'][i][1]:8.3f}"
                for i in range(4))
            print(row)

    rows(REPORT_MS)
    if fx["name"] in EXTRA_MS:
        print("  -- after the second event --")
        rows(EXTRA_MS[fx["name"]])
    # settle time: first sample after which nothing animates again
    settle = None
    last_active = None
    for smp in s:
        if smp["animating"]:
            last_active = smp["t_ms"]
    if last_active is not None:
        for smp in s:
            if smp["t_ms"] > last_active:
                settle = smp["t_ms"]
                break
    # visual settle: first t after which the snapped polygon never changes
    vis = None
    final = s[-1]["poly"]
    for smp in reversed(s):
        if smp["poly"] != final:
            break
        vis = smp["t_ms"]
    print(f"\n  frames stop (both springs below the 0.01 px threshold) at "
          f"t = {('%.1f' % settle) if settle is not None else '>' + str(fx['duration']*1000)} ms")
    print(f"  snapped polygon reaches its final pixel position at "
          f"t = {('%.1f' % vis) if vis is not None else 'n/a'} ms")
    print()
    return s


def self_test():
    """Discrete stepping must equal the continuous closed form exactly."""
    ok = True
    for al in (0.150, 0.04):
        for D in (400.0, 10.0, -230.0):
            sp = Spring()
            sp.position = D
            t = 0.0
            step = MAX_ANIMATION_DT
            for _ in range(30):
                sp.update(step, al)
                t += step
                if sp.position == 0.0:
                    break
                p, v = closed_form(D, al, t)
                if abs(p - sp.position) > 1e-9 * max(1.0, abs(p)):
                    print(f"MISMATCH al={al} D={D} t={t}: "
                          f"discrete {sp.position} vs closed {p}")
                    ok = False
                if abs(v - sp.velocity) > 1e-6 * max(1.0, abs(v)):
                    print(f"V MISMATCH al={al} D={D} t={t}: "
                          f"{sp.velocity} vs {v}")
                    ok = False
    # 2 % claim in the source comment (animation_utils.rs:102-103)
    for al in (0.150, 0.04):
        p, _ = closed_form(1.0, al, al)
        print(f"  remaining fraction at t = animation_length ({al} s): "
              f"{p:.6f}  ({p*100:.2f} %)")
    print("  self-test: " + ("PASS - discrete stepping == closed form"
                             if ok else "FAIL"))
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cell-width", type=float, default=CELL_W)
    ap.add_argument("--cell-height", type=float, default=CELL_H)
    ap.add_argument("--fps", type=float, default=60.0)
    ap.add_argument("--no-snap", action="store_true")
    ap.add_argument("--csv", metavar="DIR")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()

    print(f"neovide@ade2d9cd cursor-trail oracle")
    print(f"animation_length={ANIMATION_LENGTH} short={SHORT_ANIMATION_LENGTH} "
          f"trail_size={TRAIL_SIZE} MAX_ANIMATION_DT=1/120\n")

    if a.self_test:
        print("SELF TEST")
        ok = self_test()
        print()
        if not ok:
            sys.exit(1)

    for f in FIXTURES:
        fx = f(a.cell_width, a.cell_height)
        s = print_fixture(fx, a.cell_width, a.cell_height, a.fps,
                          not a.no_snap)
        if a.csv:
            os.makedirs(a.csv, exist_ok=True)
            path = os.path.join(a.csv, fx["name"] + ".csv")
            with open(path, "w", newline="") as fh:
                wr = csv.writer(fh)
                wr.writerow(["t_ms", "animating"] +
                            [f"{n}_{ax}" for n in CORNER_NAMES
                             for ax in ("x", "y")])
                for smp in s:
                    wr.writerow([f"{smp['t_ms']:.6f}", int(smp["animating"])] +
                                [f"{v:.6f}" for p in smp["poly"] for v in p])
            print(f"  wrote {path}")


if __name__ == "__main__":
    main()
