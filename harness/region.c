// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise the actual damage calculation without starting Emacs or Wayland.
#include "../trail-native.c"
#include <assert.h>

static void check(double p[4][2], int factor, gboolean diagonal) {
  enum { W = 320, H = 200 };
  cairo_surface_t *image = cairo_image_surface_create(CAIRO_FORMAT_A8, W*factor, H*factor);
  cairo_surface_set_device_scale(image, factor, factor);
  cairo_t *cr = cairo_create(image);
  for (int i = 0; i < 4; i++) cairo_line_to(cr, p[i][0], p[i][1]);
  cairo_close_path(cr);
  cairo_fill(cr);

  struct region region = {0};
  polygon_region(&region, p);
  int area = 0;
  for (int i = 0; i < region.count; i++) {
    cairo_rectangle_int_t r = region.rect[i];
    area += r.width * r.height;
    cairo_rectangle(cr, r.x, r.y, r.width, r.height);
  }
  if (diagonal) assert(area < W*H/3);
  cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR);
  cairo_fill(cr);
  assert(cairo_status(cr) == CAIRO_STATUS_SUCCESS);
  cairo_destroy(cr);
  cairo_surface_flush(image);
  const unsigned char *pixels = cairo_image_surface_get_data(image);
  for (int i = 0; i < H*factor*cairo_image_surface_get_stride(image); i++)
    assert(pixels[i] == 0);
  cairo_surface_destroy(image);
}

static void check_fade(void) {
  cairo_surface_t *image = cairo_image_surface_create(CAIRO_FORMAT_A8, 100, 1);
  cairo_t *cr = cairo_create(image);
  cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
  double p[4][2] = {{0,0}, {100,0}, {100,1}, {0,1}};
  struct target t = {.x=110, .bottom=1, .kitty=TRUE, .fade=0.85};
  for (int i = 0; i < 4; i++) {
    t.x = i == 0 ? 110 : -10;
    t.fade = i == 2 ? 0 : 0.85;
    t.kitty = i != 3;
    trail_source(cr, &t, p);
    cairo_paint(cr);
    cairo_surface_flush(image);
    const unsigned char *a = cairo_image_surface_get_data(image);
    if (i == 0) assert(a[0] < 50 && a[0] < a[50] && a[50] < a[99] && a[99] == 255);
    else if (i == 1) assert(a[99] < 50 && a[99] < a[50] && a[50] < a[0] && a[0] == 255);
    else assert(a[0] == 255 && a[50] == 255 && a[99] == 255);
  }
  cairo_destroy(cr);
  cairo_surface_destroy(image);
}

int main(void) {
  check_fade();
  for (int factor = 1; factor <= 2; factor++) {
    check((double[4][2]){{0,0},{12,0},{320,200},{308,200}}, factor, TRUE);
    check((double[4][2]){{308,0},{320,0},{12,200},{0,200}}, factor, TRUE);
    // Retargeting can put the corners in arbitrary order, even off-screen.
    GRand *rng = g_rand_new_with_seed(31);
    for (int n = 0; n < 300; n++) {
      double p[4][2];
      for (int i = 0; i < 4; i++) {
        p[i][0] = g_rand_int_range(rng, -20, 340);
        p[i][1] = g_rand_int_range(rng, -20, 220);
      }
      check(p, factor, FALSE);
    }
    g_rand_free(rng);
  }
}
