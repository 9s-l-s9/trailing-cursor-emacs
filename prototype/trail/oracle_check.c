/* oracle_check.c --- replay the WP3 fixtures through trail_anim.c and print
   CSV in exactly the format of research/reference/sim/oracle CSV files, so the two
   can be diffed numerically.  Build with make check.  */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "trail_anim.h"

#define CW 10.0
#define CH 22.0
#define FPS 60.0

struct ev { double t; int col, row; };

struct fixture {
  const char *name;
  int start_col, start_row;
  struct ev ev[4];
  int n_ev;
  double duration;
};

static const struct fixture FIX[] = {
  { "single-cell-typing", 0, 0,  {{0.0,1,0}}, 1, 0.70 },
  { "horizontal-jump",    0, 10, {{0.0,40,10}}, 1, 0.70 },
  { "vertical-jump",      10, 0, {{0.0,10,20}}, 1, 0.70 },
  { "diagonal-jump",      0, 0,  {{0.0,10,5}}, 1, 0.70 },
  { "reversal",           0, 10, {{0.0,40,10},{0.15,0,10}}, 2, 0.80 },
  { "interrupted-jump",   0, 10, {{0.0,40,10},{0.05,80,10}}, 2, 0.80 },
};

static void
set_grid (TrailAnim *t, int col, int row)
{
  trail_set_target (t, col * CW, row * CH, CW, CH);
}

static void
emit (FILE *f, double t_ms, int animating, const TrailAnim *a)
{
  double p[4][2];
  trail_polygon (a, p, 1);
  fprintf (f, "%.6f,%d", t_ms, animating ? 1 : 0);
  for (int i = 0; i < 4; i++)
    fprintf (f, ",%.6f,%.6f", p[i][0], p[i][1]);
  fputc ('\n', f);
}

static void
run_fixture (const struct fixture *fx, const char *outdir)
{
  TrailAnim a;
  trail_init (&a, CW, CH);

  double frame_dt = 1.0 / FPS;
  int num_steps = (int) ceil (frame_dt / TRAIL_MAX_DT);
  if (num_steps < 1) num_steps = 1;
  double step = frame_dt / num_steps;

  /* warm-up, then force the exact rest state */
  set_grid (&a, fx->start_col, fx->start_row);
  for (int k = 0; k < 2000; k++)
    if (!trail_animate (&a, step)) break;
  trail_park (&a, fx->start_col * CW, fx->start_row * CH);

  int ei = 0;
  while (ei < fx->n_ev && fx->ev[ei].t <= 0.0)
    { set_grid (&a, fx->ev[ei].col, fx->ev[ei].row); ei++; }

  char path[512];
  snprintf (path, sizeof path, "%s/%s.csv", outdir, fx->name);
  FILE *f = fopen (path, "w");
  if (!f) { perror (path); exit (1); }
  fprintf (f, "t_ms,animating,TL_x,TL_y,TR_x,TR_y,BR_x,BR_y,BL_x,BL_y\n");

  if (a.jumped)
    {
      /* dt = 0 pass on a COPY: assigns per-corner animation_length, retargets
         and snaps the zero-length corners without advancing time.  The copy is
         discarded so the real timeline still sees jumped == 1. */
      TrailAnim probe = a;
      trail_animate (&probe, 0.0);
      emit (f, 0.0, 1, &probe);
    }
  else
    emit (f, 0.0, 0, &a);

  double t = 0.0;
  int total = (int) lround (fx->duration / step);
  for (int n = 0; n < total; n++)
    {
      while (ei < fx->n_ev && fx->ev[ei].t <= t + 1e-12)
        { set_grid (&a, fx->ev[ei].col, fx->ev[ei].row); ei++; }
      int animating = trail_animate (&a, step);
      t += step;
      emit (f, t * 1000.0, animating, &a);
    }
  fclose (f);
  printf ("wrote %s\n", path);
}

static void
check_kitty (void)
{
  TrailAnim a;
  trail_init (&a, 10, 20);
  a.kitty = 1;
  a.viewport_w = 600;
  a.viewport_h = 200;
  trail_park (&a, 50, 40);
  trail_set_target (&a, 500, 40, 10, 20);
  assert (trail_animate (&a, 0));
  assert (trail_advance (&a, 0.030));
  double p[4][2];
  trail_polygon (&a, p, 1);
  /* At 30 ms the front has three half-lives, the rear only 0.75. */
  assert (p[0][0] == 232 && p[1][0] == 454);
  assert (p[0][1] == 40 && p[2][1] == 60);
  trail_set_target (&a, 490, 40, 10, 20);
  assert (trail_animate (&a, 0)); /* Small retarget in flight. */
  assert (fabs (a.corners[1].pos_x - 453.75) < 1e-8);
  trail_set_target (&a, 50, 40, 10, 20);
  assert (trail_advance (&a, 0.03));
  assert (a.corners[0].pos_x < 75 && a.corners[1].pos_x > 290);
  assert (!trail_advance (&a, 0.5));
  trail_set_target (&a, 70, 80, 10, 20);
  assert (!trail_animate (&a, 0)); /* Two cells from rest. */
  assert (a.corners[0].pos_x == 70 && a.corners[0].pos_y == 80);
}

int
main (int argc, char **argv)
{
  check_kitty ();
  const char *outdir = argc > 1 ? argv[1] : ".";
  for (size_t i = 0; i < sizeof FIX / sizeof FIX[0]; i++)
    run_fixture (&FIX[i], outdir);
  return 0;
}
