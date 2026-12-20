# WP3 — Reference effect specification

**Owner:** WP3 reference-rendering subagent. **Output directory:**
`research/reference/` (exclusive).
**Primary reference:** Neovide (coordinator decision D1, `research/contracts.md`).
**Second comparison:** Kitty. **Optional:** Ghostty.

Revisions analysed (from `research/sources.md`):

| Repo | Short SHA | Version | License |
| --- | --- | --- | --- |
| `neovide` | `ade2d9cd` | 0.16.2 | MIT |
| `kitty` | `9f32b864` | 0.48.2 | GPL-3.0 |
| `ghostty` | `44806257` | — | MIT |
| `ghostty-shaders` | `85898f08` | — | **no LICENSE file** — reference only |

Evidence classes follow `research/contracts.md`. Everything in sections 1–6 is
an **observation** (read from the pinned source) unless explicitly labelled
**derivation** (algebra applied to an observation), **simulation** (produced by
`sim/neovide-trail.el`, which is a port of the source, not a run of Neovide) or
**hypothesis**. **Nothing here is a measurement.** Neovide and Kitty were not
built, installed or executed; `command -v neovide kitty nvim` returns nothing on
the investigation machine.

Citations are `repo@sha path:line`. Neovide paths are relative to
`comparison/neovide/`, Kitty paths to `comparison/kitty/`.

---

## 1. The specification (what the first prototype must reproduce)

This section is self-contained: an implementer can build from it alone.
Sections 2 onward are the evidence.

### 1.1 State

Four independent corner points, in **frame pixel coordinates**, y down:

```
i:   0 = top-left   1 = top-right   2 = bottom-right   3 = bottom-left
rel: (-0.5,-0.5)      (0.5,-0.5)      (0.5, 0.5)         (-0.5, 0.5)
```

Per corner `i`, six scalars: `pos_i = (x, y)` (current pixel position),
`p_i = (px, py)` (spring state), `v_i = (vx, vy)` (spring velocity), plus one
scalar `L_i` (this corner's animation length, seconds) and the corner's last
seen destination `prevdest_i`.

`p` is **not** the position. It is the *remaining offset*,
`p = destination − pos`, driven to zero. `pos` is always reconstructed as
`pos = destination − p`; it is never integrated directly.

### 1.2 Geometry

Let `(w, h)` be the cell width and height in pixels (`w` doubled for a
double-width cell under a block cursor), and `(dx, dy)` the top-left pixel of
the target cell. Then

```
center   = (dx + w/2,  dy + h/2)
dest_i   = center + (rel_i.x * w,  rel_i.y * h)
```

At rest the four `dest_i` are exactly the corners of the target cell rectangle.

### 1.3 Parameters (pinned defaults)

| Symbol | Value | Setting |
| --- | --- | --- |
| `A` animation_length | **0.150 s** | `g:neovide_cursor_animation_length` |
| `S` short_animation_length | **0.04 s** | `g:neovide_cursor_short_animation_length` |
| `T` trail_size | **1.0** | `g:neovide_cursor_trail_size` |
| antialiasing | **true** | `g:neovide_cursor_antialiasing` |
| max sub-step | **1/120 s** | compile-time constant |
| stop threshold | **0.01 px** per axis | compile-time constant |

### 1.4 The motion model — critically damped spring, closed form

Per axis, per corner, with `L = L_i` for that corner:

```
if L <= dt:            p := 0; v := 0;  not animating       # instant snap
if p == 0:             not animating                        # already there
ω  = 4 / L
a  = p
b  = p·ω + v
c  = exp(−ω·dt)
p' = (a + b·dt)·c
v' = c·(b − a·ω − b·ω·dt)
if |p'| < 0.01:        p := 0; v := 0;  not animating        # stop
pos = dest − p'
```

This is the **exact analytic solution** of `p̈ + 2ω ṗ + ω² p = 0` with
`ζ = 1`, i.e. `p(t) = (a + b t)·e^{−ω t}`, evaluated forward by `dt`. It is not
an Euler or semi-implicit approximation, and because a linear autonomous ODE
forms a semigroup, stepping by `dt₁` then `dt₂` gives exactly the same result as
stepping by `dt₁+dt₂`. **Frame-rate independence is exact, not approximate.**

From rest (`v = 0`) with jump distance `D`:

```
p(t) = D·(1 + ω t)·e^{−ω t}          pos(t) = dest − p(t)
```

Characteristic times (**derivation**, verified in `sim/`):

| remaining | `ω t` | `t` | at `A` = 0.150 s | at `S` = 0.04 s |
| --- | --- | --- | --- | --- |
| 50 % | 1.678 | 0.420·L | 62.9 ms | 16.8 ms |
| 25 % | 2.693 | 0.673·L | 101.0 ms | 26.9 ms |
| 10 % | 3.890 | 0.972·L | 145.9 ms | 38.9 ms |
| **9.16 %** | **4.000** | **1.000·L** | **150.0 ms** | **40.0 ms** |
| 1 % | 6.638 | 1.660·L | 248.9 ms | 66.4 ms |

Peak trailing-corner speed is `D·ω/e`, reached at `t = 1/ω`: for `A` = 0.150 s
that is `9.81·D` px/s at `t = 37.5 ms`.

> **The source comment claiming a 2 % tolerance at `animation_length` is
> wrong.** `animation_utils.rs:102-103` says "the destination is reached with a
> 2 % tolerance in animation_length time". 2 % is `e^{−4}` — the exponential
> envelope alone. The actual solution carries the `(1 + ω t)` factor, so at
> `t = L` the remaining fraction is `5·e^{−4} = 9.158 %`. Do not size an
> implementation against 2 %.

### 1.5 The four-corner model — where the stretch comes from

Each corner gets its own `L_i`, recomputed **only on the frame in which the
cursor destination changes**. Let `Δ = center_new − center_old` in pixels and
`(jx, jy) = (Δx/w, Δy/h)` in cells.

**Short branch** — `|jx| ≤ 2.001` **and** `|jy| ≤ 0.001`:

```
L_i = min(A, S) = 0.04 s        for all four corners
```

All four corners share one animation length, so the block translates rigidly:
**typing produces no stretch at all**, only a ~2-frame soft slide.

**Long branch** — everything else:

```
û          = Δ / |Δ|                                  (pixel space)
raw_i      = (rel_i / |rel_i|) · û                    = (s_x·û_x + s_y·û_y)/√2
align_i    = (raw_i − min_j raw_j) / (max_j raw_j − min_j raw_j)   clamped to [0,1]
                                        (non-finite -> 1.0)
leading    = A · clamp(1 − T, 0, 1)     = 0 for T = 1
trailing   = A                          = 0.150 s
L_i        = lerp(trailing, leading, align_i) = A·(1 − align_i)   for T = 1
```

Closed form for `align_i` (**derivation**, confirmed against the simulation):
let `a_x = |Δx| / (|Δx| + |Δy|)` and `a_y = |Δy| / (|Δx| + |Δy|)` (so
`a_x + a_y = 1`); then

```
align_i = (1 + s_x·sign(Δx)·a_x + s_y·sign(Δy)·a_y) / 2
```

where `(s_x, s_y) = 2·rel_i = (±1, ±1)`. The four values are always
`{0, a_x, a_y, 1}`.

Consequences with the pinned `trail_size = 1.0`:

* The corner most aligned with the direction of travel gets `L = 0`, and
  `L ≤ dt` makes it **snap to the destination in the same frame**. The corner
  opposite it gets `L = A = 0.150 s`.
* A pure horizontal jump therefore puts the **whole leading vertical edge** at
  the destination immediately, while the whole trailing edge lags. The polygon
  becomes a rectangle spanning from the old cell's back edge to the new cell's
  front edge, then the back edge closes in. Same for a pure vertical jump with
  horizontal edges.
* A diagonal jump gives four *different* lengths `{0, A(1−a_x), A(1−a_y), A}`
  and the polygon is a genuine quadrilateral, not a stretched rectangle.
* `a_x`/`a_y` are computed in **pixel space**, so the cell aspect ratio changes
  the diagonal shape. With a 10 × 22 px cell, a 10-column / 5-row jump gives
  `Δ = (100, 110)` px, `a_x = 0.4762`, `a_y = 0.5238`, hence
  `L = (0.150, 0.0786, 0, 0.0714)` for (TL, TR, BR, BL).
  The `rel_i` normalisation, by contrast, is done in **grid** space, so it is
  always `(±1,±1)/√2` regardless of the aspect ratio. That asymmetry is in the
  source, not a mistake in this document.

### 1.6 Retarget rule (the interruption behaviour)

On every frame, for every corner:

```
if dest_i != prevdest_i:
    p_i       := dest_i − pos_i        # position error to the NEW target
    prevdest_i := dest_i
    # v_i IS NOT TOUCHED
```

Because `pos` is continuous and `p = dest − pos`, keeping `v` (which is `ṗ`,
i.e. `−ṗos`) means the corner's *actual pixel velocity is preserved across the
retarget*. A jump interrupting a jump does not restart from zero speed; it
carries momentum. This is the single most characteristic behaviour of the
effect and the easiest to get wrong.

`L_i` is recomputed by the long/short rule above **only when the cursor
position changed this frame**. Any other cause of a destination change (cursor
shape change, window move, scroll clamping) retargets the springs but leaves
`L_i` at whatever the last cursor movement set it to.

### 1.7 Stopping and rest

* A corner axis stops when `|p| < 0.01` **pixels**, at which point `p` and `v`
  are both zeroed.
* The whole cursor is "animating" iff at least one corner axis is still
  running. When nothing is running the renderer stops requesting frames.
* **Frames keep being requested long past visual settling.** For a 400 px jump
  at `A` = 0.150 s the 0.01 px threshold is reached at ~497 ms (**derivation**),
  while the drawn polygon has been pixel-identical to its final shape since
  ~342 ms (**simulation**, 10 × 22 px cell, 60 Hz, snapping on). Budget for
  ~0.5 s of animation after a long jump.
* At rest the drawn shape is exactly the target cell rectangle.

### 1.8 Drawing

1. The polygon is `moveTo(c0) lineTo(c1) lineTo(c2) lineTo(c3) close` — a
   **filled quadrilateral through the four corners in TL, TR, BR, BL order**.
   Not a rounded rect, not a stroke, not a blur, not a gradient.
2. Corners are **pixel-snapped at draw time**, phase-locked to the destination
   cell's sub-pixel offset:
   `snapped = round(pos − fract(destination)) + fract(destination)`,
   componentwise. During motion the corners therefore step in whole pixels.
3. Fill colour = the cursor highlight's **background**, alpha
   `= 255·(100 − blend)/100` — **fully opaque** with default highlights. The
   trail *covers* the text it passes over; it does not tint it.
4. `set_anti_alias(true)` by default — Skia analytic AA on the polygon edges.
   No other softening exists.
5. The **glyph under the cursor** is then drawn in the cursor highlight's
   *foreground* colour, **at the final destination cell**, clipped to the
   animated polygon. So: the trailing part of the streak is flat colour with no
   text, and the character appears at the destination as soon as the polygon
   covers it. The glyph never moves with the trail.
6. The cursor is drawn **last, on the root canvas, above every window** —
   including floating windows and the message area.
7. When the window is unfocused and the shape is Block, the same four corners
   are used to build a **hollow outline** (outer polygon minus an inner polygon
   inset by `unfocused_outline_width · em` = 1/8 em) instead of a filled one.

### 1.9 Timing

* `dt` is real elapsed monotonic time, not a fixed step, but it is **clamped and
  sub-stepped**: each frame's `dt` is divided into `ceil(dt / (1/120))` equal
  sub-steps of at most 8.33 ms, and the whole animation (including the retarget
  check) runs once per sub-step.
* Because the spring integration is exact, sub-stepping does not change the
  trajectory. It matters only for the two threshold tests. In particular the
  `L ≤ dt` instant-snap can only fire for `L ≤ 8.33 ms`, which with the pinned
  parameters means only the `L = 0` leading corners. **A user setting
  `trail_size` to 0.95 (`leading = 7.5 ms`) would silently get instant leading
  corners at 120 Hz sub-steps** — a real, non-obvious cliff.
* `dt` per frame is the monitor period plus a catch-up term: the loop tracks
  `animation_time` against wall clock, applies the whole deficit at once if it
  exceeds one frame, otherwise 1/10 of it per frame; a deficit over 1000 ms
  resets the animation clock and simulates a single frame.

### 1.10 What an Emacs implementation must reproduce, ranked

1. Per-corner, direction-dependent animation length with the leading corner
   snapping instantly (§1.5). Without this there is no stretch at all.
2. Velocity-preserving retarget (§1.6).
3. The short-jump branch: typing must not stretch (§1.5).
4. The exact spring curve, including the 9.16 %-at-`L` shape (§1.4).
5. Opaque fill that covers text, with the destination glyph clipped into it
   (§1.8 items 3 and 5).
6. Pixel snapping phase-locked to the cell origin (§1.8 item 2).
7. Sub-8.33 ms simulation steps and ~0.5 s animation lifetime (§1.7, §1.9).

---

## 2. Evidence — Neovide call chain

**Observation.** One pass per animation sub-step:

```
Application::about_to_wait                      window/application.rs:639-643
 └ prepare_and_animate                          window/application.rs:551-617
    ├ WinitWindowWrapper::prepare_frame          window/window_wrapper.rs:2493
    │   └ CursorRenderer::prepare_frame -> BlinkStatus::update_status
    │                                    cursor_renderer/mod.rs:375-377
    ├ Application::animate                       window/application.rs:436-474
    │   └ handle_animation_steps                 window/application.rs:424-434
    │       └ WinitWindowWrapper::animate_frame   window/window_wrapper.rs:1487
    │           └ Renderer::animate_frame          renderer/mod.rs:458-494
    │               ├ RenderedWindow::animate      renderer/rendered_window.rs:212
    │               ├ CursorRenderer::update_cursor_destination
    │               │                              cursor_renderer/mod.rs:320-373
    │               └ CursorRenderer::animate      cursor_renderer/mod.rs:454-566
    │                   ├ Corner::calculate_direction_alignment  mod.rs:191-208
    │                   ├ Corner::jump                            mod.rs:158-178
    │                   └ Corner::update                          mod.rs:121-156
    │                       └ CriticallyDampedSpringAnimation::update
    │                                        animation_utils.rs:88-123
    └ schedule_render                            window/application.rs:527-549
       └ render -> Renderer::draw_frame          renderer/mod.rs:252-396
           └ CursorRenderer::draw                 cursor_renderer/mod.rs:379-452
               └ draw_rectangle / draw_rectangular_outline  mod.rs:573 / 589
```

### 2.1 The spring

`neovide@ade2d9cd src/renderer/animation_utils.rs:77-129`. Verbatim body of
`update` (lines 88-123):

```rust
pub fn update(&mut self, dt: f32, animation_length: f32) -> bool {
    if animation_length <= dt { self.reset(); return false; }
    if self.position == 0.0 { return false; }
    let zeta = 1.0;
    let omega = 4.0 / (zeta * animation_length);
    let a = self.position;
    let b = self.position * omega + self.velocity;
    let c = (-omega * dt).exp();
    self.position = (a + b * dt) * c;
    self.velocity = c * (-a * omega - b * dt * omega + b);
    if self.position.abs() < 0.01 { self.reset(); false } else { true }
}
```

**Derivation.** For `ζ = 1` the ODE `ẍ + 2ωẋ + ω²x = 0` has solution
`x(t) = (a + b t)e^{−ωt}` with `a = x(0)` and `b = ẋ(0) + ω x(0)`;
`ẋ(t) = e^{−ωt}(b − ωa − ωbt)`. Lines 109-115 are exactly those two
expressions. So the implementation is *not* an approximation of the analytic
solution — it *is* the analytic solution, re-evaluated each step from the
current state. `sim/neovide-trail.el --self-test` confirms the discrete
sequence equals `p(t) = (a + bt)e^{−ωt}` to 1e-9 relative.

The same struct also drives Neovide's smooth scrolling
(`renderer/rendered_window.rs:106,238`), with a different length
(`scroll_animation_length`, default 0.3 s, `renderer/mod.rs:122`).

**Fields are private except `position`** (`animation_utils.rs:79-80`); the
cursor code writes `position` directly and never `velocity`, which is what makes
§1.6 work.

### 2.2 Corner state and the four-corner model

`cursor_renderer/mod.rs:27` — `STANDARD_CORNERS: &[(f32,f32);4] =
&[(-0.5,-0.5),(0.5,-0.5),(0.5,0.5),(-0.5,0.5)]`. Order is TL, TR, BR, BL
(confirmed by the profiling plot names at `mod.rs:32-45`: "Cursor top left",
"top right", "bottom right", "bottom left").

`mod.rs:96-105` — `struct Corner { current_position, relative_position,
previous_destination, animation_x, animation_y, animation_length }`.
`mod.rs:112` — `previous_destination` is initialised to `(-1000.0, -1000.0)`,
so the very first destination change is always a "long" jump.

`mod.rs:180-189` `get_destination`:
`destination + relative_position * cursor_dimensions`. `cursor_dimensions` is a
`GridScale`, i.e. a diagonal scale `(w, h)` (`src/units.rs:44-96`), so this is
`center + (rel.x·w, rel.y·h)`. **Correction to the WP1 file map:** the
direction-dependent lag is *not* in `get_destination`; that function is a
two-line coordinate transform. The direction dependence lives in
`calculate_direction_alignment` (`mod.rs:191-208`) and `jump`
(`mod.rs:158-178`), and the caller-side min/max normalisation is at
`mod.rs:503-524`. The WP1 manifest also names `update_cursor_destination` at
l.160; at this revision l.158 is `Corner::jump`, and
`CursorRenderer::update_cursor_destination` is at l.320.

`mod.rs:471-484` — `cursor_width` is doubled for a double-width cell under a
block cursor; `center_destination = destination + cursor_dimensions·0.5`.

`mod.rs:503-524` — the alignment normalisation, verbatim:

```rust
let alignments = self.corners.iter()
    .map(|corner| corner.calculate_direction_alignment(cursor_dimensions.into(),
                                                       center_destination))
    .collect_array::<4>().unwrap();
let min = alignments.iter().copied().fold(f32::INFINITY, f32::min);
let max = alignments.iter().copied().fold(f32::NEG_INFINITY, f32::max);
let range = max - min;
for (id, corner) in self.corners.iter_mut().enumerate() {
    let alignment = (alignments[id] - min) / range;
    let alignment = if alignment.is_finite() { alignment.clamp(0.0, 1.0) } else { 1.0 };
    corner.jump(&settings, center_destination, cursor_dimensions.into(), alignment)
}
```

Degenerate cases are handled by that `is_finite` test: `normalize` of a zero
travel vector yields NaN, `f32::min`/`f32::max` skip NaN, `range` becomes 0 or
non-finite, and every corner falls through to `alignment = 1.0`, i.e.
`L = leading = 0` and an instant snap.

`mod.rs:168-177` — the branch:

```rust
self.animation_length = if jump_vec.x.abs() <= 2.001 && jump_vec.y.abs_diff_eq(&0.0, 0.001) {
    settings.animation_length.min(settings.short_animation_length)
} else {
    let leading  = settings.animation_length * (1.0 - settings.trail_size).clamp(0.0, 1.0);
    let trailing = settings.animation_length;
    lerp(trailing, leading, alignment)
}
```

`jump_vec` is `(corner_destination − previous_destination) / cursor_dimensions`
(`mod.rs:166`), i.e. cells. Note the asymmetry: the horizontal test allows two
cells of slack, the vertical test allows 0.001 — **any** vertical movement takes
the long branch.

### 2.3 `Corner::update`

`mod.rs:121-156`, verbatim core:

```rust
let corner_destination = self.get_destination(destination, cursor_dimensions);
if corner_destination != self.previous_destination {
    let delta = corner_destination - self.current_position;
    self.animation_x.position = delta.x;
    self.animation_y.position = delta.y;
    self.previous_destination = corner_destination;
}
if immediate_movement {
    self.animation_x.reset(); self.animation_y.reset();
    self.current_position = corner_destination;
    return false;
}
let mut animating = self.animation_x.update(dt, self.animation_length);
animating |= self.animation_y.update(dt, self.animation_length);
self.current_position.x = corner_destination.x - self.animation_x.position;
self.current_position.y = corner_destination.y - self.animation_y.position;
```

Three things to note: the destination comparison is exact float equality; the
velocity is untouched on retarget; and `current_position` is *reconstructed*
from the destination every frame rather than integrated.

`immediate_movement` is `!animate_in_insert_mode && in_insert_mode ||
!animate_command_line && changed_to_from_cmdline` (`mod.rs:501-502`). Both
settings default to `true`, so with the pinned configuration
`immediate_movement` is **always false**.

### 2.4 Timing and `dt`

`window/application.rs:91` — `const MAX_ANIMATION_DT: f64 = 1.0 / 120.0;`

`window/application.rs:424-434`:

```rust
fn handle_animation_steps(&mut self, window_id: WindowId, dt: Duration) {
    let num_steps = (dt.as_secs_f64() / MAX_ANIMATION_DT).ceil() as u32;
    let step = dt / num_steps;
    for _ in 0..num_steps { ... animate_frame(window_id, step.as_secs_f32()) ... }
}
```

`window/application.rs:441-473` — where that `dt` comes from:

```rust
let dt = match refresh_rate_for_window(...) { Some(rate) => Duration::from_secs_f32(rate), ... };
let target_animation_time = now - animation_start;
let mut delta = target_animation_time.saturating_sub(animation_time);
if delta > Duration::from_millis(1000) { animation_start = now; animation_time = ZERO; delta = dt; }
let catchup = if delta >= dt { delta } else { delta.div_f64(10.0) };
let dt = dt + catchup;
animation_time += dt;
```

`refresh_rate_for_window` returns a **period in seconds**, despite the name
(`renderer/vsync/mod.rs:96-110`): `1000.0 / monitor.refresh_rate_millihertz()`,
falling back to `1.0 / g:neovide_refresh_rate` (default 60,
`window/settings.rs:25,75`), and capped at 0.1 s (10 FPS floor).

So the animation clock is a virtual clock that runs at nominal refresh rate and
absorbs real-time drift 10 % per frame, catching up in one step if it falls a
whole frame behind. **This is not a fixed timestep and not raw wall-clock
`dt`**; it is a smoothed, sub-stepped virtual clock.

**Wayland presentation — verified, and it matters.** WP1 reported no Linux
vsync backend in `src/renderer/vsync/`. Confirmed: the directory contains only
`mod.rs`, `vsync_timer.rs`, `vsync_macos_display_link.rs`, `vsync_win_dwm.rs`,
`vsync_win_swap_chain.rs`. On Linux the reachable variants are `Opengl()`,
`WinitThrottling()` and `Timer(..)`, and the selection is
(`src/renderer/opengl.rs:199-205`):

```rust
#[cfg(target_os = "linux")]
if env::var("WAYLAND_DISPLAY").is_ok() { VSync::WinitThrottling() } else { VSync::Opengl() }
```

The investigation machine has `WAYLAND_DISPLAY=wayland-1`
(`research/contracts.md` environment pin), so Neovide there would use
`WinitThrottling`: `wait_for_vsync` is a no-op (`vsync/mod.rs:57-66`),
`uses_winit_throttling()` is true (`vsync/mod.rs:68-81`), and pacing is
delegated entirely to winit's `request_redraw()` → the Wayland `frame` callback.

Implications for WP4/WP5:

* Neovide on Wayland has **no privileged presentation timer**. It gets exactly
  the primitive Emacs/PGTK also has: a compositor frame callback. Whatever
  Neovide achieves on this machine is achievable in principle from a
  GTK/GdkFrameClock-driven loop. **Hypothesis** — disproved if a capture shows
  Neovide presenting at a cadence a GTK frame clock cannot match.
* `get_refresh_rate` depends on `winit`'s `refresh_rate_millihertz()`, which
  Wayland does not always expose. If it returns `None`, the nominal animation
  clock silently falls back to **60 Hz** regardless of the real display. On a
  120 Hz or 144 Hz panel that makes the *virtual* clock slower than the real
  one, and the catch-up term at `application.rs:462` absorbs the difference in
  10 % increments. **Hypothesis** — disproved by logging the resolved period.

### 2.5 Drawing

`cursor_renderer/mod.rs:379-452` `CursorRenderer::draw`, and
`mod.rs:568-622` for the geometry:

```rust
fn snapped_corner(&self, index: usize) -> skia_safe::Point {
    let fract = self.destination.fract().to_vector();
    to_skia_point((self.corners[index].current_position - fract).round() + fract)
}
```

* **Order and shape** — `mod.rs:573-587`: `move_to(0) line_to(1) line_to(2)
  line_to(3) close()`, then `canvas.draw_path`.
* **Antialiasing** — `mod.rs:389-390`: `paint.set_anti_alias(settings.antialiasing)`,
  default `true` (`mod.rs:74`).
* **Colour and alpha** — `mod.rs:398-403`:
  `cursor.background(...).with_a((opacity * alpha) as u8)`, where `opacity` is
  1.0 unless `smooth_blink` (`mod.rs:383-386`) and
  `alpha = 255·(100 − style.blend)/100` (`src/editor/cursor.rs:149-154`),
  i.e. 255 with default highlights. Colour resolution, including the
  `cell_color_fallback` behaviour, is `src/editor/cursor.rs:120-147`.
* **Glyph** — `mod.rs:412-447`: `canvas.save(); canvas.clip_path(&path, ...)`,
  then the character is drawn **at `self.destination`** (the final cell, not the
  animated position), first through the box-drawing renderer
  (`mod.rs:427-436`) and otherwise as a shaped text blob at
  `(destination.x, destination.y + baseline_offset)` (`mod.rs:437-445`), then
  `canvas.restore()`.
* **Unfocused block** — `mod.rs:405-410` picks `draw_rectangular_outline`
  (`mod.rs:589-622`), which subtracts an inner quadrilateral inset by
  `unfocused_outline_width · em_size` (default 1/8 em) from the outer one.
  Note the inner path uses the **unsnapped** `current_position`
  (`mod.rs:608-611`) while the outer uses `snapped_corner` — an upstream
  inconsistency, not a transcription error here.
* **Draw order** — `renderer/mod.rs:357-383`: root windows, then floating
  layers, then message selection, then `cursor_renderer.draw(...)`. The cursor
  is above everything.
* **Blink gate** — `mod.rs:382,394-396`: nothing is drawn while
  `BlinkStatus::should_render()` is false. `blink.rs:19-25` `is_static` makes
  the state machine park in `Waiting` (always rendered) when any of
  `blinkon`/`blinkoff` is zero or absent, which is what the pinned `guicursor`
  arranges.
* **Busy** — `src/editor/mod.rs:245-255`: `RedrawEvent::BusyStart/BusyStop`
  toggle `cursor.enabled`, and `animate` returns `false` immediately when it is
  false (`mod.rs:461-463`), so the trail freezes (it does not reset) while
  Neovim reports busy.

---

## 3. Interruption and edge behaviour (Neovide, in depth)

All **observations**, traced through the code; no video was consulted.

### 3.1 A movement interrupting an active trail

Per §1.6 and `mod.rs:129-135`: `p` is re-aimed at the new destination, `v` is
kept. `L_i` is recomputed for all four corners by the fresh alignment
(`mod.rs:503-524`), because the destination changed and `self.jumped` is true.

Concretely, for `0 → 40 → 80` columns interrupted at 50 ms
(`sim/oracle-tables.txt`, 10 × 22 px cell, 60 Hz):

* at 50 ms the trailing edge sits at x = 154 (38.5 % of the way), moving at
  ≈ 3748 px/s;
* on the interrupt the leading edge re-snaps from 410 to 810 in one frame;
* the trailing spring is re-aimed with `p = 646.02`, `v = −3748.4` — a *lower*
  initial `b` than a from-rest jump of the same size would have, so the trail
  starts out visibly faster and then decelerates more.

The corner state is **preserved, never reset**. There is no "cancel and
restart".

### 3.2 Reversal

The alignment flips: the corners that were leading now have `align = 0` and get
`L = 0.150 s`; the corners that were trailing get `align = 1` and `L = 0`, so
**the old tail is snapped to the new destination in a single frame** and a fresh
tail grows from the other side. From `sim/oracle-tables.txt`, `reversal`
(reverse at 150 ms): at 150 ms the shape is `x ∈ [363, 410]`; at 166.7 ms it is
`x ∈ [0, 380]`. The left edge teleports 363 px in one frame while the right edge
begins to trail. **A reversal is visually discontinuous by design.**

### 3.3 Cursor shape change

`mod.rs:486-496` calls `set_cursor_shape` (`mod.rs:290-318`) when
`cursor.shape` changes. That function rebuilds each `Corner` with a new
`relative_position` **and the Rust struct-update syntax `..corner`
(`mod.rs:314`)**, so `current_position`, `previous_destination`,
`animation_x`, `animation_y` and `animation_length` all survive.

Consequences:

* Block → Vertical maps `rel.x` to `(x + 0.5)·cell_percentage − 0.5`
  (`mod.rs:304`); Block → Horizontal maps `rel.y` similarly and flips it
  (`mod.rs:308-310`). `cell_percentage` defaults to 1/8 (`mod.rs:25`).
* The corner destinations move, so `Corner::update` retargets — but if the
  cursor did not also *move*, `self.jumped` is false and `Corner::jump` is not
  called, so each corner animates the shape change **with whatever
  `animation_length` its last movement left it with**. After a long horizontal
  jump that means the leading corners collapse instantly and the trailing
  corners ease over 150 ms. After typing it means a uniform 40 ms.
* On the very first frame, `previous_cursor_shape` is `None` and
  `animation_length` is 0.0 (`mod.rs:115`), so everything snaps.

### 3.4 Crossing windows / splits

`mod.rs:329` looks the destination up in
`windows.get(&self.cursor.parent_window_id)`. When the cursor moves to another
grid the parent id changes and the destination jumps to the new window's pixel
region. **Nothing is reset.** The trail stretches across the split exactly as it
would across empty space, and it is drawn on the root canvas above both windows
(`renderer/mod.rs:383`), so it is not clipped to either window.

The window's own position is itself animated
(`rendered_window.rs:220-235`, `ease_out_expo` over
`position_animation_length`, default 0.15 s, `renderer/mod.rs:121`), so a
cursor in a moving window has a moving destination and the springs chase it
continuously. The pinned `init.lua` sets `neovide_position_animation_length = 0`
to remove that from the comparison.

There is one filter, `g:neovide_cursor_hack` (default true,
`src/window/settings.rs:12,63`, logic at `src/editor/mod.rs:705-724`): cursor
positions sent into a *message* grid are dropped unless the column is 1, the
cursor was already in that grid, or the mode is `CmdLine`. This exists to stop
the cursor flickering to the command line, and it means some Neovim cursor
positions never reach the renderer at all.

### 3.5 Scrolling

`mod.rs:329-362`:

```rust
let destination_at = |scroll: f32| {
    let mut grid = cursor_grid_position_f + window.grid_current_position.to_vector();
    grid.y -= scroll;
    grid.y = grid.y.max(window.grid_current_position.y + top_border)
                   .min(window.grid_current_position.y + window.grid_size.height as f32
                        - 1.0 - bottom_border);
    grid * grid_scale
};
let scroll = window.scroll_animation.position;
self.destination = destination_at(scroll);
scroll_delta = self.destination - destination_at(scroll - window.scroll_animation_delta);
...
for corner in self.corners.iter_mut() {
    corner.current_position   += scroll_delta;
    corner.previous_destination += scroll_delta;
}
let motion = self.destination - previous_destination - scroll_delta;
self.jumped |= motion.x.abs() > 0.01 || motion.y.abs() > 0.01;
```

Three separate mechanisms:

1. **The whole corner state is translated by the frame's scroll delta**, so the
   trail scrolls *with the text* instead of being torn apart by it.
2. **Scrolling is subtracted out of the jump test**, so a pure scroll does not
   trigger a retarget or a new `animation_length`.
3. **The destination is clamped to the window's viewport** (minus
   `ViewportMargins`), so during a scroll animation the cursor target is pinned
   to the visible edge of its window rather than tracking off-screen.

`scroll_animation` is a second `CriticallyDampedSpringAnimation` in line units
(`rendered_window.rs:106,237-241`), default length 0.3 s. Its position is set,
not retargeted, in `flush` (`rendered_window.rs:768-798`), and it is hard reset
on `Clear`, `Show`-from-hidden, and grid resize
(`rendered_window.rs:671,713,721,759`). `scroll_animation_far_lines`
(default 1, `renderer/mod.rs:123`) limits how far a very large scroll animates.

### 3.6 Idle

`Renderer::animate_frame` ORs the cursor's, the windows' and the progress bar's
"still animating" flags (`renderer/mod.rs:480-493`). `handle_animation_steps`
turns a `true` into `should_render = Immediately`
(`application.rs:427-433`). When everything returns `false`, `should_animate`
(`application.rs:581-587`) becomes false while `idle` is on, the loop stops
animating, and `refresh_rate_idle` (default 5,
`window/settings.rs:26,76`) governs the wait. So there is a real idle state, and
per §1.7 it is entered ~0.5 s after a long jump.

---

## 4. Numeric oracle

`research/reference/sim/neovide-trail.el` is a line-by-line port of the code
cited in §2, with each function carrying the source line it came from. Its
header states what it reproduces exactly and what it simplifies (f64 vs f32;
ideal frame period rather than the catch-up clock; no VFX/blink/scroll/window
animation; the `fract`/`round` assumption of §8).

`emacs -Q --script neovide-trail.el --self-test` asserts that the discrete
stepping equals the continuous closed form to 1e-9 relative, which is the check
that the port did not silently invent a different integrator. It also prints
the 9.16 % figure that contradicts the source comment.

Full output: `sim/oracle-tables.txt` (snapped) and
`sim/oracle-tables-unsnapped.txt`. Per-sub-step CSV at 120 Hz:
`sim/oracle/<fixture>.csv`, columns
`t_ms, animating, TL_x, TL_y, TR_x, TR_y, BR_x, BR_y, BL_x, BL_y`.

**Geometry for every table below:** cell 10.0 × 22.0 px, frame clock 60 Hz
(sub-stepped to 120 Hz), pixel snapping on, `A` = 0.150, `S` = 0.04, `T` = 1.0.
The cell size is a stand-in chosen for hand-checkability — rerun with
`--cell-width/--cell-height` once the harness has measured the real one.
`t = 0` is the instant the new destination is first seen; the first *drawn*
frame is `t = 8.33 ms`.

### 4.1 `horizontal-jump` — (col 0, row 10) → (col 40, row 10)

Δ = (400, 0) px. `align = (0, 1, 1, 0)`, so
`L = (0.150, 0, 0, 0.150)` s for (TL, TR, BR, BL).
Right edge snaps to x = 410 on the jump frame; left edge follows
`x(t) = 400 − 400(1 + 26.667 t)e^{−26.667 t}`.

| t (ms) | TL x | TL y | TR x | TR y | BR x | BR y | BL x | BL y |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 0.00 | 0 | 220 | 410 | 220 | 410 | 242 | 0 | 242 |
| 16.67 | 30 | 220 | 410 | 220 | 410 | 242 | 30 | 242 |
| 33.33 | 89 | 220 | 410 | 220 | 410 | 242 | 89 | 242 |
| 50.00 | 154 | 220 | 410 | 220 | 410 | 242 | 154 | 242 |
| 100.00 | 298 | 220 | 410 | 220 | 410 | 242 | 298 | 242 |
| 150.00 | 363 | 220 | 410 | 220 | 410 | 242 | 363 | 242 |

Frames stop at 500.0 ms; the snapped polygon reaches its final pixel position at
341.7 ms.

Unsnapped left-edge values (for a sub-pixel comparison):
29.51, 88.53, 153.98, 297.53, 363.37 px at 16.67 / 33.33 / 50 / 100 / 150 ms.

### 4.2 `interrupted-jump` — (0,10) → (40,10) at t = 0, → (80,10) at t = 50 ms

| t (ms) | TL x | TL y | TR x | TR y | BR x | BR y | BL x | BL y |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 0.00 | 0 | 220 | 410 | 220 | 410 | 242 | 0 | 242 |
| 16.67 | 30 | 220 | 410 | 220 | 410 | 242 | 30 | 242 |
| 33.33 | 89 | 220 | 410 | 220 | 410 | 242 | 89 | 242 |
| 50.00 | 154 | 220 | 410 | 220 | 410 | 242 | 154 | 242 |
| 66.67 | 242 | 220 | 810 | 220 | 810 | 242 | 242 | 242 |
| 83.33 | 350 | 220 | 810 | 220 | 810 | 242 | 350 | 242 |
| 100.00 | 452 | 220 | 810 | 220 | 810 | 242 | 452 | 242 |
| 150.00 | 661 | 220 | 810 | 220 | 810 | 242 | 661 | 242 |
| 200.00 | 751 | 220 | 810 | 220 | 810 | 242 | 751 | 242 |

Frames stop at 558.3 ms; the snapped polygon is final at 400.0 ms.

Spring state handed across the interrupt at t = 50 ms (**derivation**, matches
the simulation): `p = 646.02 px`, `v = −3748.4 px/s`, hence
`a = 646.02`, `b = 646.02·26.667 − 3748.4 = 13478.8`, and

```
x(t') = 800 − (646.02 + 13478.8·t')·e^{−26.667·t'}     t' = t − 0.050
```

**This is the row that will fail first in any implementation that resets
velocity on retarget.** A velocity-resetting implementation would give
`b = 646.02·26.667 = 17227`, i.e. x(66.67 ms) = 800 − 743 = 57 px behind — a
~185 px error one frame after the interrupt.

### 4.3 The other fixtures

`single-cell-typing` (col 0 → 1): all four `L = 0.04`, no stretch;
left edge 0 → 5 → 8 → 10 px at 0 / 16.67 / 33.33 / 50 ms; frames stop at
100.0 ms, snapped shape final at 50.0 ms.

`vertical-jump` (row 0 → 20): `L = (0.150, 0.150, 0, 0)`; bottom edge snaps to
y = 462, top edge 0 → 32 → 98 → 169 → 328 → 400 at
16.67 / 33.33 / 50 / 100 / 150 ms.

`diagonal-jump` (0,0) → (10,5): `L = (0.150, 0.078571, 0, 0.071429)` — four
distinct lengths, a true quadrilateral. See `sim/oracle-tables.txt`.

`reversal` (0,10) → (40,10) → (0,10) at 150 ms: see §3.2.

`scroll` and `idle` are not in the oracle: scroll depends on
`scroll_animation_length` and on the window's own animation, and idle has no
geometry. Both are capture-only fixtures.

---

## 5. Kitty — second comparison

### 5.1 Model

`kitty@9f32b864 kitty/cursor_trail.c`, 7 functions, read in this order:
`norm` (l.8), `update_cursor_trail_target` (l.17), `should_skip_cursor_trail_update`
(l.61), `update_cursor_trail_corners` (l.75), `update_cursor_trail_opacity`
(l.130), `update_cursor_trail_needs_render` (l.144), `update_cursor_trail` (l.162).
State: `kitty/state.h:428-441`; the trail lives on the **Tab**
(`state.h:448`), not the window.

Everything is in **OpenGL NDC**, not pixels: `gl_pos_x(px, vp) = −1 + 2·px/vp`,
`gl_pos_y(px, vp) = 1 − 2·px/vp`, `gl_size(sz, vp) = 2·sz/vp`
(`kitty/graphics.h:186-208`). +Y is **up**.

Target is two edge pairs, not four points (`cursor_trail.c:42-57`):
`cursor_edge_x = {left, right}`, `cursor_edge_y = {top, bottom}`. The four
trail corners index into them as
`corner_index[2][4] = {{1,1,0,0},{0,1,1,0}}` (`cursor_trail.c:78`), i.e.
(right,top), (right,bottom), (left,bottom), (left,top) — the reverse winding of
Neovide's TL,TR,BR,BL.

Per-corner integration (`cursor_trail.c:99-125`):

```c
dx[i] = EDGE(x, corner_index[0][i]) - ct->corner_x[i];
dy[i] = EDGE(y, corner_index[1][i]) - ct->corner_y[i];
dot[i] = (dx[i]*(corner_target_x - cursor_center_x) + dy[i]*(corner_target_y - cursor_center_y))
         / cursor_diag_2 / norm(dx[i], dy[i]);
...
float decay = (min_dot == max_dot) ? decay_slow
            : decay_slow + (decay_fast - decay_slow) * (dot[i] - min_dot) / (max_dot - min_dot);
float step  = 1.0f - exp2f(-10.0f * dt / decay);
ct->corner_x[i] += dx[i] * step;
ct->corner_y[i] += dy[i] * step;
```

### 5.2 Structural differences from Neovide

| | Neovide | Kitty |
| --- | --- | --- |
| Order of the ODE | **second** — critically damped spring with velocity state | **first** — pure exponential decay, no velocity state |
| Momentum across a retarget | preserved (§1.6) | none; the corner simply aims at the new target |
| Time constant meaning | `ω = 4/L`; 9.16 % left at `t = L` | `step = 1 − 2^{−10·dt/decay}`; `1/1024` left at `t = decay` |
| Leading corner | `L = 0` ⇒ **instant snap** (with `trail_size = 1`) | `decay_fast = 0.1 s`, still animated |
| Trailing corner | `A = 0.150 s` | `decay_slow = 0.4 s` |
| Direction weight | normalise `rel_i` in **grid** space, dot with pixel travel direction, then min–max normalise → `{0, a_x, a_y, 1}` | dot of the corner's **own residual** `d_i` with the centre→target vector, over `cursor_diag_2·|d_i|`, then min–max normalise; recomputed **every frame**, not only on a jump |
| Coordinates | frame pixels, y down | NDC (−1..1), y up |
| Compositing | opaque fill, drawn **over** the text | translucent quad drawn **after** the cells, premultiplied alpha, with the current cursor cell **punched out** |
| Glyph handling | destination glyph redrawn in cursor-fg, clipped to the polygon | none; the real cursor cell is drawn by the normal cell path and the trail avoids it |
| Frame independence | exact (closed-form ODE) | exact (`1 − 2^{−10 dt/decay}` composes correctly) |
| Start gate | jump distance chooses the animation length | movement below `cursor_trail_start_threshold` is **skipped entirely** |
| Opacity | constant | fades in/out over `decay_slow` with DECTCEM |

The `decay` weight being recomputed every frame from the *current residual*
(rather than latched at the jump, as Neovide latches `L_i`) is the deepest
structural difference: Kitty's corners continuously renegotiate which of them is
"leading" as the shape closes up, so the trail shape evolves smoothly; Neovide's
assignment is fixed for the duration of one movement.

### 5.3 Fragment shader

`kitty/shaders/trail.slang` — vertex shader reads
`x_coords[vertex_id], y_coords[vertex_id]` directly as clip-space position (no
matrix). Fragment shader:

```
in_x = step(cursor_edge_x[0], p.x) * step(p.x, cursor_edge_x[1]);
in_y = step(cursor_edge_y[1], p.y) * step(p.y, cursor_edge_y[0]);
opacity *= 1.0 - (in_x * in_y);
return float4(trail_color * opacity, opacity);
```

Hard-edged (`step`, no smoothstep) rectangular hole at the live cursor, flat
colour, premultiplied alpha. No antialiasing beyond whatever the rasteriser
gives the quad edges.

Uniforms are uploaded by `draw_cursor_trail` (`kitty/shaders.c:2185-2204`):
`x_coords`, `y_coords`, `cursor_edge_x`, `cursor_edge_y`, `trail_color`,
`trail_opacity`; colour falls back to `last_rendered.cursor_bg` when
`cursor_trail_color` is `none` (`shaders.c:2194-2198`). It is drawn as a
`GL_TRIANGLE_FAN` of 4 vertices with blending on
(`kitty/gl.c:131-137`), from `stop_os_window_rendering`
(`shaders.c:2740`, inside `stop_os_window_rendering` `shaders.c:2737-2741`) — i.e. after all cells, before the final blit, and it
can be bypassed by a custom end shader.

### 5.4 Scheduling

`kitty/child-monitor.c:884-905` — the only call site, inside the per-window
render pass for the active window:

```c
bool was_rendering = tab->cursor_trail.needs_render;
if (update_cursor_trail(&tab->cursor_trail, w, now, os_window)) {
    needs_render = true;
    set_maximum_wait(MAX(OPT(repaint_delay), ms_to_monotonic_t(1ll)));
} else if (OPT(cursor_trail) > now - WD.screen->cursor->position_changed_by_client_at) {
    set_maximum_wait(OPT(cursor_trail) - now + WD.screen->cursor->position_changed_by_client_at);
}
```

Cadence is therefore `repaint_delay`, default **10 ms ≈ 100 FPS**
(`kitty/options/definition.py:1423-1435`), floored at 1 ms, and further paced by
`sync_to_monitor`. `dt` is real elapsed monotonic time
(`cursor_trail.c:94`), with **no sub-stepping and no clamp** — the only guard is
`else if (ct->updated_at < now)` (`cursor_trail.c:90`). Because the decay is
exponential and composes exactly, a long frame is still handled correctly.

Also at that call site (`child-monitor.c:885-890`): switching tabs **copies the
previous tab's trail state into the new tab** and forces a render, rather than
resetting it. `l.903-904` raises `SHADER_ANIM_EVENT_CURSOR_TRAIL_MOVE` and
`..._STOP` for custom shaders.

Stop condition (`cursor_trail.c:144-158`): `needs_render` is false once every
corner is within half a *pixel* of its target
(`dx_threshold = g.dx / cell_width · 0.5`, i.e. half a pixel expressed in NDC).
`update_cursor_trail` returns `needs_render || needs_render_prev`
(`l.185`), so one extra frame is always drawn after settling.

### 5.5 Kitty interruption / edge behaviour (brief)

* **Interrupt / reversal:** the corners have no velocity, so a new target simply
  changes `dx/dy`. No momentum, no discontinuity, no re-snap. Structurally
  gentler than Neovide's reversal (§3.2).
* **Start threshold:** `should_skip_cursor_trail_update` (`cursor_trail.c:61-72`)
  compares `round((corner_x[0] − right_edge)/dx)` and
  `round((corner_y[0] − top_edge)/dy)` against
  `cursor_trail_start_threshold_{x,y}` (default 2,2) and, if both are within,
  **teleports all four corners onto the cursor rectangle**. Movements of one or
  two cells produce no trail at all by default. Once `needs_render` is set the
  check is bypassed, so a trail already in flight is not cut short.
* **Time gate:** `cursor_trail.c:171` only updates the target when
  `OPT(cursor_trail) <= now − cursor->position_changed_by_client_at`, i.e. the
  cursor must have been still for at least `cursor_trail` ms. Rapid UI redraws
  do not spawn trails.
* **Shape change:** the target rect is rebuilt from the shape each frame
  (`cursor_trail.c:19-41`; beam and underline use
  `cursor_beam_thickness` 1.5 pt / `cursor_underline_thickness` 2.0 pt), and the
  corners chase the new rect with the ordinary decay. No special case.
* **Live resize:** `should_skip_cursor_trail_update` returns true, teleporting
  the corners (`cursor_trail.c:62`).
* **Cursor hidden (DECTCEM off):** opacity ramps down over `decay_slow`
  (`cursor_trail.c:130-141`) and updates stop once it hits 0 (`l.64`).
* **Scrolling:** there is **no scroll compensation anywhere in
  `cursor_trail.c`**. The target is derived from `cursor_render_info.x/y`,
  which `collect_cursor_info` fills straight from the screen cursor
  (`child-monitor.c:758,768-769`) and is therefore viewport-relative, so a
  scroll that keeps the cursor on the same screen row produces no target change
  and no trail; one that moves it produces an ordinary trail. Contrast
  Neovide's explicit `scroll_delta` translation of the whole corner state
  (§3.5).
* **Windows/splits:** the trail is per-Tab (`state.h:448`) and updated only for
  the active window (`child-monitor.c:877-878`), so moving between splits
  animates one continuous trail across them.

### 5.6 Kitty options

`kitty/options/definition.py:446-505`, defaults from
`kitty/options/types.py:576-577`:

| Option | Default | Units | Effect |
| --- | --- | --- | --- |
| `cursor_trail` | `0` (off) | ms | Enables the trail; the value is the "cursor must have been still this long" gate. |
| `cursor_trail_decay` | `0.1 0.4` | s | fast, slow. Time to close 1023/1024 of the residual, for the most- and least-aligned corner. Second must be ≥ first. |
| `cursor_trail_start_threshold` | `2` (→ 2, 2) | cells | Minimum movement in x and y before a trail starts. |
| `cursor_trail_color` | `none` | colour | `none` ⇒ the cursor background. |

---

## 6. Ghostty (optional, brief)

`ghostty@44806257 src/renderer/shaders/shadertoy_prefix.glsl:14-21` declares the
cursor contract available to a custom shader: `iCurrentCursor`,
`iPreviousCursor` (both `vec4`, `x, y, width, height` in pixels),
`iCurrentCursorColor`, `iPreviousCursorColor`, `iCurrentCursorStyle`,
`iPreviousCursorStyle`, `iCursorVisible`, `iTimeCursorChange`.

`src/renderer/generic.zig:2371-2435` fills them: cell origin plus padding, the
glyph bearings folded in, Y flipped when the API's Y is up, and — crucially —
`previous_*` is only rotated and `cursor_change_time = uniforms.time` only
stamped **when the cursor rect or colour actually changes** (l.2429-2435).

So Ghostty provides no trail of its own: it hands a shader a two-state
(previous, current) rect pair plus a change timestamp, and the *shader* is the
whole model. That is a genuinely different architecture from both references —
there is no corner state, and interruption behaviour is whatever the shader
authors chose. **Not a useful fidelity target for this project**; it is useful
only as evidence that a two-rect + elapsed-time interface is sufficient input
for a trail, which is relevant to WP4's question about what an Emacs backend
must expose.

**Attribution warning:** `ghostty-shaders@85898f08` contains **no LICENSE
file** (`ls comparison/ghostty-shaders | grep -i licen` → nothing). Its GLSL
must not be copied, adapted or vendored. Reference-only, and any WP5/WP6
document that describes a shader from it must say where it came from and that
its terms are unknown.

---

## 7. Pinned reference configurations

Files:

```
research/reference/configs/neovide/config.toml    Neovide side
research/reference/configs/neovide/init.lua       Neovim side
research/reference/configs/kitty/kitty.conf       Kitty
research/reference/configs/fixtures/              drivers + README
```

Every line in all three carries the upstream default and the reason for the
override, in the file itself. Summary of what is overridden and why:

**Neovide `config.toml`** — `size = "1280x720"` and `frame = "none"` for a
deterministic, decoration-free capture surface; `idle = false` so the geometry
capture is not confounded by the idle gate (capture `idle = true` separately for
the idle fixture); `startup-message-capture = false` and `tabs = false` to keep
the frame clean; `[font] normal = ["DejaVu Sans Mono"], size = 14.0` because
DejaVu is available from Guix (`font-dejavu` 2.37) and can therefore be matched
on the Emacs side, whereas Neovide's bundled Fira Code Nerd Font cannot.
`vsync = true` and `no-multigrid = false` are left at their defaults on purpose.

**Neovide `init.lua`** — block, non-blinking cursor in every mode
(`blinkwait0-blinkoff0-blinkon0` makes `is_static()` true so the blink state
machine never gates rendering); `Cursor`/`lCursor` background `#ff00ff` with a
black foreground, and a flat `#101010`/`#c0c0c0` `Normal`, so the harness can
segment on pure magenta; all nine `neovide_cursor_*` trail settings written out
**explicitly at their upstream defaults** so the capture records them;
`neovide_cursor_vfx_mode = ""` (no particles — PLAN WP3 requires this);
`neovide_position_animation_length = 0` and `neovide_scroll_animation_length = 0`
so the cursor destination is not dragged by window or scroll animation
(re-enable 0.3 for the `scroll` fixture and capture both); statusline, ruler,
line numbers, wrap, mouse and `scrolloff` all off; a fixed 200 × 200 ruler
buffer so every fixture coordinate exists; and `_G.tc_goto` / `_G.tc_seq` as the
RPC entry points.

**Kitty `kitty.conf`** — `cursor_trail 1` (default 0 = disabled; 1 ms makes the
stillness gate effectively unconditional for scripted movement);
`cursor_trail_decay 0.1 0.4` written out at the default;
`cursor_trail_start_threshold 1 1` (default 2 2) so that `single-cell-typing`
produces anything at all — **capture the default as well, because skipping is
Kitty's actual typing behaviour**; `cursor_trail_color #ff00ff` for
segmentation; block, non-blinking cursor; `shell_integration no-cursor` so the
shell cannot change the shape; DejaVu Sans Mono 14.0; zero padding/margins/
borders, hidden decorations, hidden tab bar, 1280 × 720; `repaint_delay` and
`input_delay` left at their defaults **because they are part of what is being
characterised**; `allow_remote_control socket-only` + `listen_on` for the driver.

### 7.1 Exact commands (not run)

```sh
# Kitty — everything needed is in Guix.
#   WARNING: Guix has kitty 0.46.2; the analysed source is 0.48.2.
guix shell kitty font-dejavu coreutils -- \
  research/reference/configs/fixtures/kitty-fixture.sh horizontal-jump

# Neovide — Guix has neovim and the font, but NOT neovide.
#   `guix show neovide` -> "package not found" (checked 2026-09-09).
#   NEOVIDE_BIN must be supplied; see §8.
NEOVIDE_BIN=/path/to/neovide \
guix shell neovim font-dejavu -- \
  research/reference/configs/fixtures/neovide-fixture.sh interrupted-jump

# Numeric oracle — plain Emacs, no guix shell needed.
emacs -Q --script research/reference/sim/neovide-trail.el --self-test --csv out/
```

Capture tooling is deliberately absent: `harness/` and `research/validation/`
belong to another worker.

---

## 8. Unresolved questions

Ordered by how much they block downstream work.

1. **No Neovide binary.** Neovide is not in Guix, and WP3 was scoped not to
   build it. Every §4 number is therefore a *port of the source*, never a
   measurement of the program. Options for whoever runs the fixtures: build the
   pinned checkout with `cargo` (needs a Rust toolchain and Skia), fetch an
   upstream AppImage (which will not be `ade2d9cd`), or write a Guix package.
   **The oracle must be validated against at least one real capture before WP6
   treats it as ground truth.**
2. **Guix Kitty is 0.46.2, the analysed source is 0.48.2.** The `cursor_trail*`
   options and `cursor_trail.c` have not been diffed across those versions.
   Resolve by fetching the 0.46.2 tag into `comparison/` (WP1's job) or by
   building the pinned checkout.
3. **`glamour::Point2::fract()` and `.round()` semantics are assumed, not
   read.** glamour 0.18.0's source is not vendored and was not present in the
   sandbox. §1.8 item 2 assumes componentwise Rust `f32::fract`
   (`x − x.trunc()`) and `f32::round` (half away from zero). If glamour uses
   floor-based fract, sub-pixel behaviour for negative coordinates differs.
   Only affects sub-pixel placement, never the trajectory. Run
   `sim/neovide-trail.el --no-snap` to see the unsnapped trajectory.
4. **Real display refresh rate is unknown** (`research/contracts.md` environment
   pin). §2.4 shows the animation clock's nominal rate comes from
   `winit`'s `refresh_rate_millihertz()`, which on Wayland may be `None` and
   silently fall back to 60. This gates every fidelity verdict, per PLAN WP7,
   and it is already assigned to the harness worker.
5. **Is `WinitThrottling` on Wayland actually vsync-paced?** §2.4 argues it is
   just `request_redraw()` + the Wayland frame callback, and therefore no better
   than what GTK offers. That is an argument from code, not a measurement of
   presentation intervals. **Hypothesis** — disproved by a capture showing
   Neovide presenting at a cadence a GdkFrameClock cannot match.
6. **Sub-pixel destinations.** `destination = grid_pos · grid_scale` with a
   fractional cell width gives a fractional `destination.x`. Whether Emacs's
   cursor geometry is ever fractional, and whether the snapping of §1.8 item 2
   is even meaningful there, is a WP4 question.
7. **`double_width` cells** double `cursor_width` (`mod.rs:471-474`) and hence
   change `cursor_dimensions`, which changes `jump_vec` and the corner offsets
   mid-animation. Not exercised by any fixture. Out of scope for the prototype;
   listed so WP8 does not rediscover it.
8. **`abs_diff_eq` on `PixelVec`** (`mod.rs:168`) is `approx`'s trait; this
   document reads `jump_vec.y.abs_diff_eq(&0.0, 0.001)` as
   `|jump_vec.y| ≤ 0.001` on the scalar. The `approx` crate source was not read.
   Only affects the exact boundary of the short/long branch on the vertical
   axis.

## 9. Corrections to the WP1 file map

Recorded so `research/sources.md`'s downstream consumers are not misled; WP1
owns that file and this worker did not edit it.

* `src/renderer/cursor_renderer/mod.rs` l.160 is inside `Corner::jump`
  (l.158-178), not `update_cursor_destination`.
  `CursorRenderer::update_cursor_destination` is at l.320-373.
* `get_destination` (l.180-189) does **not** contain the direction-dependent
  corner lag. It is a plain coordinate transform. The direction dependence is
  `Corner::calculate_direction_alignment` (l.191-208) plus the min–max
  normalisation at l.503-524 and the `lerp` at l.174-176.
* The comment at l.196-204 ("corners in front will move faster") describes the
  intent correctly; the mechanism is a *shorter animation length*, not a higher
  speed, and with `trail_size = 1.0` the front corners do not move at all —
  they teleport.
* WP1's note that there is no Linux vsync backend is **confirmed**, and §2.4
  states what it implies.
