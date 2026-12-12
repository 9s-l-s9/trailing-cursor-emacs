/* trail_anim.h --- Kitty and Neovide cursor motion.
   Neovide model from research/reference/specification.md §1, checked against
   research/reference/sim/neovide_trail.py.  Pure math: no GTK, no Wayland,
   no Emacs.  Compiled into both the module and the oracle checker.  */
#ifndef TRAIL_ANIM_H
#define TRAIL_ANIM_H

#define TRAIL_ANIMATION_LENGTH        0.150   /* A */
#define TRAIL_SHORT_ANIMATION_LENGTH  0.04    /* S */
#define TRAIL_SIZE                    1.0     /* T */
#define TRAIL_MAX_DT                  (1.0 / 120.0)

typedef struct { double position, velocity; } TrailSpring;

typedef struct {
  double pos_x, pos_y;             /* current pixel position */
  double rel_x, rel_y;             /* (+-0.5, +-0.5) */
  double prevdest_x, prevdest_y;
  TrailSpring ax, ay;
  double animation_length;
} TrailCorner;

typedef struct {
  TrailCorner corners[4];
  double dest_x, dest_y;           /* top-left pixel of the target cell */
  double cell_w, cell_h;
  double duration, short_duration, strength;
  int jumped;
  int kitty, in_flight;
  double viewport_w, viewport_h;
} TrailAnim;

void trail_init (TrailAnim *t, double cell_w, double cell_h);
/* Cursor extents within the cell, in pixels (bars can be on either side). */
void trail_shape (TrailAnim *t, double left, double top, double right, double bottom);
/* Park the cursor at (dest_x,dest_y) with zero velocity (used for warm-up
   and when the trail is (re)enabled). */
void trail_park (TrailAnim *t, double dest_x, double dest_y);
/* New target: top-left pixel of the destination cell, and its size. */
void trail_set_target (TrailAnim *t, double dest_x, double dest_y,
                       double cell_w, double cell_h);
/* One animation sub-step.  Returns 1 while anything is still moving. */
int  trail_animate (TrailAnim *t, double dt);
/* Advance by a whole frame, sub-stepping at TRAIL_MAX_DT as Neovide does. */
int  trail_advance (TrailAnim *t, double dt);
/* Fill out[4][2] with TL,TR,BR,BL.  snap != 0 applies the destination-phase
   pixel snap from specification §1.8.2. */
void trail_polygon (const TrailAnim *t, double out[4][2], int snap);

#endif
