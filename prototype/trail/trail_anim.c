#include <math.h>
#include <string.h>
#include "trail_anim.h"

static const double STANDARD_CORNERS[4][2] = {
  { -0.5, -0.5 }, { 0.5, -0.5 }, { 0.5, 0.5 }, { -0.5, 0.5 }
};

/* Rust f32::min/max semantics: NaN loses. */
static double f32_min (double a, double b)
{ if (isnan (a)) return b; if (isnan (b)) return a; return a < b ? a : b; }
static double f32_max (double a, double b)
{ if (isnan (a)) return b; if (isnan (b)) return a; return a > b ? a : b; }

static double rust_round (double x)
{ return x >= 0 ? floor (x + 0.5) : ceil (x - 0.5); }
static double rust_fract (double x) { return x - trunc (x); }

static void
normalize (double vx, double vy, double *ox, double *oy)
{
  double n = hypot (vx, vy);
  if (n == 0.0) { *ox = NAN; *oy = NAN; return; }
  *ox = vx / n; *oy = vy / n;
}

/* animation_utils.rs:83-128 */
static int
spring_update (TrailSpring *s, double dt, double animation_length)
{
  if (animation_length <= dt) { s->position = 0; s->velocity = 0; return 0; }
  if (s->position == 0.0) return 0;

  double omega = 4.0 / animation_length;          /* zeta = 1 */
  double a = s->position;
  double b = s->position * omega + s->velocity;
  double c = exp (-omega * dt);

  s->position = (a + b * dt) * c;
  s->velocity = c * (-a * omega - b * dt * omega + b);

  if (fabs (s->position) < 0.01) { s->position = 0; s->velocity = 0; return 0; }
  return 1;
}

static void
corner_dest (const TrailAnim *t, int i, double cx, double cy,
             double *ox, double *oy)
{
  *ox = cx + t->corners[i].rel_x * t->cell_w;
  *oy = cy + t->corners[i].rel_y * t->cell_h;
}

void
trail_init (TrailAnim *t, double cell_w, double cell_h)
{
  memset (t, 0, sizeof *t);
  t->duration = TRAIL_ANIMATION_LENGTH;
  t->short_duration = TRAIL_SHORT_ANIMATION_LENGTH;
  t->strength = TRAIL_SIZE;
  t->cell_w = cell_w; t->cell_h = cell_h;
  for (int i = 0; i < 4; i++)
    {
      t->corners[i].rel_x = STANDARD_CORNERS[i][0];
      t->corners[i].rel_y = STANDARD_CORNERS[i][1];
      t->corners[i].prevdest_x = -1000.0;   /* mod.rs:112 */
      t->corners[i].prevdest_y = -1000.0;
      t->corners[i].animation_length = 0.0;
    }
}

void
trail_shape (TrailAnim *t, double left, double top, double right, double bottom)
{
  for (int i = 0; i < 4; i++)
    {
      double x = STANDARD_CORNERS[i][0] < 0 ? left : right;
      double y = STANDARD_CORNERS[i][1] < 0 ? top : bottom;
      t->corners[i].rel_x = x / t->cell_w - 0.5;
      t->corners[i].rel_y = y / t->cell_h - 0.5;
    }
}

void
trail_park (TrailAnim *t, double dest_x, double dest_y)
{
  t->dest_x = dest_x; t->dest_y = dest_y;
  double cx = dest_x + t->cell_w * 0.5, cy = dest_y + t->cell_h * 0.5;
  for (int i = 0; i < 4; i++)
    {
      TrailCorner *c = &t->corners[i];
      c->ax.position = c->ax.velocity = 0;
      c->ay.position = c->ay.velocity = 0;
      corner_dest (t, i, cx, cy, &c->pos_x, &c->pos_y);
      c->prevdest_x = c->pos_x; c->prevdest_y = c->pos_y;
    }
  t->jumped = t->in_flight = 0;
}

void
trail_set_target (TrailAnim *t, double dest_x, double dest_y,
                  double cell_w, double cell_h)
{
  if (t->kitty && !t->in_flight &&
      fabs (dest_x - t->dest_x) <= 2 * cell_w &&
      fabs (dest_y - t->dest_y) <= 2 * cell_h)
    {
      t->cell_w = cell_w; t->cell_h = cell_h;
      trail_park (t, dest_x, dest_y);
      return;
    }
  double mx = dest_x - t->dest_x, my = dest_y - t->dest_y;
  t->cell_w = cell_w; t->cell_h = cell_h;
  t->dest_x = dest_x; t->dest_y = dest_y;
  if (!t->kitty && (fabs (mx) > 0.01 || fabs (my) > 0.01)) t->jumped = 1;
}

/* mod.rs:158-178 */
static void
corner_jump (TrailAnim *t, int i, double cx, double cy, double alignment)
{
  TrailCorner *c = &t->corners[i];
  double cdx, cdy;
  corner_dest (t, i, cx, cy, &cdx, &cdy);
  double jx = (cdx - c->prevdest_x) / t->cell_w;
  double jy = (cdy - c->prevdest_y) / t->cell_h;
  if (fabs (jx) <= 2.001 && fabs (jy) <= 0.001)
    c->animation_length = fmin (t->duration, t->short_duration);
  else
    c->animation_length = t->duration * (1.0 - t->strength * alignment);
}

/* mod.rs:121-156 */
static int
corner_update (TrailAnim *t, int i, double cx, double cy, double dt)
{
  TrailCorner *c = &t->corners[i];
  double cdx, cdy;
  corner_dest (t, i, cx, cy, &cdx, &cdy);
  if (cdx != c->prevdest_x || cdy != c->prevdest_y)
    {
      /* Retarget: p := dest - pos.  Velocity deliberately NOT reset. */
      c->ax.position = cdx - c->pos_x;
      c->ay.position = cdy - c->pos_y;
      c->prevdest_x = cdx; c->prevdest_y = cdy;
    }
  int animating = spring_update (&c->ax, dt, c->animation_length);
  animating |= spring_update (&c->ay, dt, c->animation_length);
  c->pos_x = cdx - c->ax.position;
  c->pos_y = cdy - c->ay.position;
  return animating;
}

/* mod.rs:454-566 */
/* Kitty-style exponential motion. Compare directions in viewport space.
   All four offsets from the cursor center have equal length, so their
   common normalization cancels when mapping the scores to decay times. */
static int
kitty_step (TrailAnim *t, double dt)
{
  double x[4], y[4], score[4], low = INFINITY, high = -INFINITY;
  double w = t->viewport_w, h = t->viewport_h;
  for (int i = 0; i < 4; ++i)
    corner_dest (t, i, t->dest_x + t->cell_w / 2,
                 t->dest_y + t->cell_h / 2, &x[i], &y[i]);
  double cx = (x[0] + x[2]) / 2, cy = (y[0] + y[2]) / 2;
  for (int i = 0; i < 4; ++i)
    {
      double dx = (x[i] - t->corners[i].pos_x) / w;
      double dy = (y[i] - t->corners[i].pos_y) / h;
      score[i] = fabs (dx) + fabs (dy) < 5e-7 ? 0 :
        (dx * (x[i] - cx) / w + dy * (y[i] - cy) / h) / hypot (dx, dy);
      low = fmin (low, score[i]);
      high = fmax (high, score[i]);
    }
  double remaining = 0;
  for (int i = 0; i < 4; ++i)
    {
      TrailCorner *c = &t->corners[i];
      double lead = high > low ? (score[i] - low) / (high - low) : 0;
      double decay = 0.4 - 0.3 * lead;
      double fraction = exp2 (-10 * dt / decay);
      double dx = (c->pos_x - x[i]) * fraction;
      double dy = (c->pos_y - y[i]) * fraction;
      c->pos_x = x[i] + dx;
      c->pos_y = y[i] + dy;
      remaining = fmax (remaining, fmax (fabs (dx), fabs (dy)));
    }
  if (remaining < 0.5)
    trail_park (t, t->dest_x, t->dest_y);
  else
    t->in_flight = 1;
  return t->in_flight;
}

int
trail_animate (TrailAnim *t, double dt)
{
  if (t->kitty) return kitty_step (t, dt);
  double cx = t->dest_x + t->cell_w * 0.5;
  double cy = t->dest_y + t->cell_h * 0.5;
  int animating = 0;

  if (!(cx == 0.0 && cy == 0.0))
    {
      if (t->jumped)
        {
          double al[4];
          double mn = INFINITY, mx = -INFINITY;
          for (int i = 0; i < 4; i++)
            {
              double cdx, cdy, tdx, tdy, kx, ky;
              corner_dest (t, i, cx, cy, &cdx, &cdy);
              normalize (t->corners[i].rel_x, t->corners[i].rel_y, &kx, &ky);
              normalize (cdx - t->corners[i].prevdest_x,
                         cdy - t->corners[i].prevdest_y, &tdx, &tdy);
              al[i] = tdx * kx + tdy * ky;
              mn = f32_min (mn, al[i]);
              mx = f32_max (mx, al[i]);
            }
          double rng = mx - mn;
          for (int i = 0; i < 4; i++)
            {
              double a = (al[i] - mn) / rng;         /* may be inf/nan */
              if (!isfinite (a)) a = 1.0;
              else { if (a < 0) a = 0; if (a > 1) a = 1; }
              corner_jump (t, i, cx, cy, a);
            }
        }
      for (int i = 0; i < 4; i++)
        animating |= corner_update (t, i, cx, cy, dt);
    }
  t->jumped = 0;
  return animating;
}

int
trail_advance (TrailAnim *t, double dt)
{
  if (t->kitty) return kitty_step (t, dt);
  int n = (int) ceil (dt / TRAIL_MAX_DT);
  if (n < 1) n = 1;
  double step = dt / n;
  int animating = 0;
  for (int k = 0; k < n; k++)
    animating = trail_animate (t, step);
  return animating;
}

void
trail_polygon (const TrailAnim *t, double out[4][2], int snap)
{
  if (!snap)
    {
      for (int i = 0; i < 4; i++)
        { out[i][0] = t->corners[i].pos_x; out[i][1] = t->corners[i].pos_y; }
      return;
    }
  double fx = rust_fract (t->dest_x), fy = rust_fract (t->dest_y);
  for (int i = 0; i < 4; i++)
    {
      out[i][0] = rust_round (t->corners[i].pos_x - fx) + fx;
      out[i][1] = rust_round (t->corners[i].pos_y - fy) + fy;
    }
}
