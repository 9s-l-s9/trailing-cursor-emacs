// SPDX-License-Identifier: GPL-3.0-or-later
// One transparent, input-free layer on the selected PGTK frame.
#define _GNU_SOURCE
#include <emacs-module.h>
#include <gtk/gtk.h>
#include <gdk/gdkwayland.h>
#include <wayland-client.h>
#include <pthread.h>
#include <signal.h>
#include <poll.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <unistd.h>
#include <math.h>
#include <errno.h>
#include "trail_anim.h"

int plugin_is_GPL_compatible;

// GTK, Lisp and the parent frame callback stay on the main thread.
static GtkWidget *fixed;
static GdkWindow *frozen;
static struct wl_callback *page_frame;
static cairo_surface_t *saved_cell;
// The worker owns the layer's Wayland objects between create and join.
static struct wl_display *display;
static struct wl_event_queue *queue;
static struct wl_compositor *comp;
static struct wl_subcompositor *subcomp;
static struct wl_shm *shm;
static struct wl_surface *surface;
static struct wl_subsurface *sub;
static struct wl_callback *pending;
static int width, height, scale, ox, oy;

enum { BANDS = 8 };
struct region {
  int count;
  cairo_rectangle_int_t rect[BANDS + 2]; // polygon strips plus both cells
};

struct buffer {
  struct wl_buffer *wl;
  void *memory;
  size_t bytes;
  cairo_surface_t *image;
  struct region dirty;
  gboolean busy;
};
static struct buffer buffers[3];

struct target {
  int x, y, w, h, color;
  gboolean kitty;
  gint64 scroll_time;
  int left, top, right, bottom;
  double duration, short_duration, strength, fade;
  cairo_surface_t *normal, *cursor, *under_old;
  cairo_rectangle_int_t old_cell;
};
static struct target latest;
// A stationary sample only establishes the origin for the next jump.
// The main thread can replace it repeatedly without waking the renderer.
static TrailAnim parked;
static gboolean render_active; // queued or rendering, protected by lock
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_t worker;
static int wake = -1;
static gboolean running, quit, changed, interrupted;

static void find_fixed(GtkWidget *w, gpointer unused) {
  if (!strcmp(G_OBJECT_TYPE_NAME(w), "EmacsFixed")) fixed = w;
  else if (GTK_IS_CONTAINER(w))
    gtk_container_forall(GTK_CONTAINER(w), find_fixed, NULL);
}

static void bind_global(void *data, struct wl_registry *r, uint32_t id,
                        const char *name, uint32_t version) {
  if (!strcmp(name, "wl_compositor") && version >= 3)
    comp = wl_registry_bind(r, id, &wl_compositor_interface, 3);
  if (!strcmp(name, "wl_subcompositor"))
    subcomp = wl_registry_bind(r, id, &wl_subcompositor_interface, 1);
  if (!strcmp(name, "wl_shm"))
    shm = wl_registry_bind(r, id, &wl_shm_interface, 1);
}
static void removed(void *data, struct wl_registry *r, uint32_t id) {}
static const struct wl_registry_listener globals = {bind_global, removed};

static void release(void *data, struct wl_buffer *wl) {
  ((struct buffer *)data)->busy = FALSE;
}
static const struct wl_buffer_listener releases = {release};

static void done(void *data, struct wl_callback *cb, uint32_t time) {
  wl_callback_destroy(cb);
  pending = NULL;
}
static const struct wl_callback_listener frames = {done};

static void free_buffer(struct buffer *b) {
  if (b->wl) wl_buffer_destroy(b->wl);
  if (b->image) cairo_surface_destroy(b->image);
  if (b->memory) munmap(b->memory, b->bytes);
  *b = (struct buffer){0};
}

// Most compositors release the first buffer before the next frame.
// Only allocate a second or third slot if the preceding ones are busy.
static gboolean allocate_buffer(struct buffer *b) {
  int stride = width * scale * 4;
  int size = stride * height * scale;
  int fd = memfd_create("emacs-trail", MFD_CLOEXEC);
  if (fd < 0) return FALSE;
  if (ftruncate(fd, size)) { close(fd); return FALSE; }
  void *data = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (data == MAP_FAILED) { close(fd); return FALSE; }
  b->memory = data;
  b->bytes = size;
  struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
  close(fd);
  if (pool) {
    b->wl = wl_shm_pool_create_buffer(pool, 0, width * scale,
                                      height * scale, stride, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
  }
  b->image = cairo_image_surface_create_for_data(data, CAIRO_FORMAT_ARGB32,
                                                width * scale, height * scale, stride);
  if (!b->wl || cairo_surface_status(b->image)) {
    free_buffer(b);
    return FALSE;
  }
  cairo_surface_set_device_scale(b->image, scale, scale);
  wl_buffer_add_listener(b->wl, &releases, b);
  return TRUE;
}

static void damage(const struct region *region) {
  for (int i = 0; i < region->count; i++) {
    cairo_rectangle_int_t r = region->rect[i];
    wl_surface_damage(surface, r.x, r.y, r.width, r.height);
  }
}

// A long diagonal covers little of its bounding box. Bound each strip
// by the endpoints of the four edges clipped to that strip's Y range.
// Keep short or axis-aligned jumps on the single-rectangle path.
static void polygon_region(struct region *region, double p[4][2]) {
  int l = p[0][0], r = l, u = p[0][1], d = u;
  for (int i = 1; i < 4; i++) {
    l = MIN(l, p[i][0]); r = MAX(r, p[i][0]);
    u = MIN(u, p[i][1]); d = MAX(d, p[i][1]);
  }
  if (r-l < 96 || d-u < 96) {
    if (r > l && d > u)
      region->rect[region->count++] = (cairo_rectangle_int_t){l, u, r-l, d-u};
    return;
  }
  for (int k = 0; k < BANDS; k++) {
    int top = u + (d-u)*k/BANDS, bottom = u + (d-u)*(k+1)/BANDS;
    double left = r, right = l;
    for (int i = 0; i < 4; i++) {
      const double *a = p[i], *b = p[(i+1)%4];
      if (a[1] > b[1]) { const double *tmp = a; a = b; b = tmp; }
      if (b[1] < top || a[1] > bottom) continue;
      double x1 = a[0], x2 = b[0];
      if (a[1] < top) x1 += (top-a[1])*(b[0]-a[0])/(b[1]-a[1]);
      if (b[1] > bottom) x2 -= (b[1]-bottom)*(b[0]-a[0])/(b[1]-a[1]);
      left = MIN(left, MIN(x1, x2));
      right = MAX(right, MAX(x1, x2));
    }
    if (left < right)
      region->rect[region->count++] = (cairo_rectangle_int_t){
        floor(left), top, ceil(right)-floor(left), bottom-top};
  }
}

// Project the current polygon onto the direction toward the cursor.
// Recompute the axis after retargeting. The head can still be separated
// from the destination, so anchor the gradient to the polygon itself.
static void trail_source(cairo_t *cr, const struct target *t, double p[4][2]) {
  double r = (t->color >> 16 & 255) / 255.;
  double g = (t->color >> 8 & 255) / 255.;
  double b = (t->color & 255) / 255.;
  if (t->kitty && t->fade > 0) {
    double x = 0, y = 0;
    for (int i = 0; i < 4; i++) { x += p[i][0] / 4; y += p[i][1] / 4; }
    double dx = t->x + (t->left + t->right) / 2. - x;
    double dy = t->y + (t->top + t->bottom) / 2. - y;
    double length = hypot(dx, dy);
    if (length >= 0.5) {
      dx /= length;
      dy /= length;
      double tail = 0, head = 0;
      for (int i = 0; i < 4; i++) {
        double u = (p[i][0]-x)*dx + (p[i][1]-y)*dy;
        tail = MIN(tail, u);
        head = MAX(head, u);
      }
      if (head > tail) {
        cairo_pattern_t *gradient = cairo_pattern_create_linear(
            x + tail*dx, y + tail*dy, x + head*dx, y + head*dy);
        cairo_pattern_add_color_stop_rgba(gradient, 0, r, g, b, 1 - t->fade);
        cairo_pattern_add_color_stop_rgb(gradient, 0.88, r, g, b);
        cairo_set_source(cr, gradient);
        cairo_pattern_destroy(gradient);
        return;
      }
    }
  }
  cairo_set_source_rgb(cr, r, g, b);
}

static void paint(struct buffer *b, TrailAnim *a, struct target t,
                  struct region *previous, gboolean starting) {
  double p[4][2];
  trail_polygon(a, p, 1);
  cairo_t *cr = cairo_create(b->image);
  // Erase what was in THIS buffer. Damage follows the last presented one.
  cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR);
  for (int i = 0; i < b->dirty.count; i++) {
    cairo_rectangle_int_t r = b->dirty.rect[i];
    cairo_rectangle(cr, r.x, r.y, r.width, r.height);
  }
  b->dirty.count = 0;
  cairo_fill(cr);
  cairo_set_operator(cr, CAIRO_OPERATOR_OVER);
  // A fast compositor can display a child commit before GTK swaps the
  // parent. Cover the previous position with the NEW backing-store text
  // (which includes the letter just typed), not a copy of the old frame.
  b->dirty.rect[b->dirty.count++] = (cairo_rectangle_int_t){t.x, t.y, t.w, t.h};
  if (t.under_old) {
    b->dirty.rect[b->dirty.count++] = t.old_cell;
    cairo_set_source_surface(cr, t.under_old, t.old_cell.x, t.old_cell.y);
    cairo_rectangle(cr, t.old_cell.x, t.old_cell.y, t.old_cell.width, t.old_cell.height);
    cairo_fill(cr);
  }
  if (t.normal && !t.kitty) {
    cairo_set_source_surface(cr, t.normal, t.x, t.y);
    cairo_rectangle(cr, t.x, t.y, t.w, t.h);
    cairo_fill(cr);
  }
  if (!starting) {
    polygon_region(&b->dirty, p);
    for (int i = 0; i < 4; i++) cairo_line_to(cr, p[i][0], p[i][1]);
    cairo_close_path(cr);
    trail_source(cr, &t, p);
    if (t.kitty) cairo_fill(cr);
    else {
      cairo_clip(cr);
      cairo_paint(cr);
    }
  }
  // The target stays fixed while the polygon moves over it. Restore
  // the exact captured pixels, including antialiasing and font fallback.
  if (t.cursor) cairo_set_source_surface(cr, t.cursor, t.x, t.y);
  else cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR);
  cairo_rectangle(cr, t.x, t.y, t.w, t.h);
  cairo_fill(cr);
  cairo_destroy(cr);
  cairo_surface_flush(b->image);
  b->busy = TRUE;
  wl_surface_attach(surface, b->wl, 0, 0);
  damage(previous);
  damage(&b->dirty);
  *previous = b->dirty;
  pending = wl_surface_frame(surface);
  wl_callback_add_listener(pending, &frames, NULL);
  wl_surface_commit(surface);
}

// A wake fd lets shutdown interrupt the wait even on an occluded frame.
// A private queue prevents dispatching GTK callbacks on the worker.
static int wait_events(gboolean active) {
  struct pollfd fds[] = {{wake, POLLIN, 0}, {wl_display_get_fd(display), POLLIN, 0}};
  if (active && wl_display_prepare_read_queue(display, queue)) return 0;
  if (wl_display_flush(display) < 0 && errno == EAGAIN) fds[1].events |= POLLOUT;
  // Keep the buffers warm across a burst, then unmap them once. The
  // compositor has its own mapping, so even a late release is safe.
  int timeout = active ? 100 : (buffers[0].wl ? 1000 : -1);
  int n = poll(fds, active ? 2 : 1, timeout);
  int err = errno;
  if (active) {
    if (n > 0 && (fds[1].revents & POLLIN)) {
      if (wl_display_read_events(display) < 0) return -1;
    } else wl_display_cancel_read(display);
  }
  if (!n && !active)
    for (int i = 0; i < 3; i++) free_buffer(&buffers[i]);
  if (n < 0 && err != EINTR) return -1;
  if (fds[0].revents & POLLIN) {
    eventfd_t value;
    eventfd_read(wake, &value);
  }
  return 0;
}

static void clear_cells(struct target *t) {
  g_clear_pointer(&t->normal, cairo_surface_destroy);
  g_clear_pointer(&t->cursor, cairo_surface_destroy);
  g_clear_pointer(&t->under_old, cairo_surface_destroy);
}

static void *render(void *unused) {
  pthread_setname_np(pthread_self(), "emacs-trail");
  // Emacs handles asynchronous input on the editor thread. SIGIO would
  // otherwise interrupt this thread even while waiting for the wake fd.
  sigset_t input;
  sigemptyset(&input);
  sigaddset(&input, SIGIO);
  pthread_sigmask(SIG_BLOCK, &input, NULL);
  TrailAnim a = {0};
  struct target t = {0};
  struct region previous = {0};
  gboolean moving = FALSE;
  gint64 last = 0;
  for (;;) {
    if (wl_display_dispatch_queue_pending(display, queue) < 0) break;
    pthread_mutex_lock(&lock);
    if (quit) { pthread_mutex_unlock(&lock); break; }
    // Edits invalidate captured text. Even if the new position already
    // arrived, park there without carrying momentum across the edit.
    if (interrupted) {
      clear_cells(&t);
      a = (TrailAnim){0};
      moving = interrupted = FALSE;
    }
    gboolean update = changed;
    if (update) {
      clear_cells(&t);
      if (parked.cell_w) {
        a = parked;
        parked = (TrailAnim){0};
        moving = FALSE;
      }
      t = latest;
      latest.normal = latest.cursor = latest.under_old = NULL;
      changed = FALSE;
    }
    pthread_mutex_unlock(&lock);

    gint64 now = g_get_monotonic_time();
    if (moving && now > last)
      moving = trail_advance(&a, MIN(1., (now-last) / 1e6));
    last = now;
    gboolean starting = update && t.kitty && !moving;
    if (update) {
      gboolean first = !a.cell_w || a.kitty != t.kitty;
      if (first) trail_init(&a, t.w, t.h);
      else trail_set_target(&a, t.x, t.y, t.w, t.h);
      a.kitty = t.kitty;
      a.viewport_w = width;
      a.viewport_h = height;
      a.duration = t.duration;
      a.short_duration = t.short_duration;
      a.strength = t.strength;
      trail_shape(&a, t.left, t.top, t.right, t.bottom);
      if (first) { trail_park(&a, t.x, t.y); moving = FALSE; }
      else moving = trail_animate(&a, 0);
      if (moving && t.kitty && t.scroll_time) {
        // The parent has already shown the cursor. Spend at most one
        // model step of that wait on motion, not another blank frame.
        moving = trail_advance(&a, MIN(TRAIL_MAX_DT, (now-t.scroll_time) / 1e6));
        starting = FALSE;
      }
      // A new destination supersedes the pending frame, including
      // its mask. Do not display the old glyph over a new editor frame.
      if (pending) { wl_callback_destroy(pending); pending = NULL; }
    }
    if (!moving && previous.count) {
      if (pending) { wl_callback_destroy(pending); pending = NULL; }
      wl_surface_attach(surface, NULL, 0, 0);
      wl_surface_commit(surface);
      previous.count = 0;
    } else if (moving && !pending) {
      for (int i = 0; i < 3; i++) {
        struct buffer *b = &buffers[i];
        if (b->busy) continue;
        if (b->wl || allocate_buffer(b)) paint(b, &a, t, &previous, starting);
        break;
      }
    }
    if (!moving) {
      clear_cells(&t);
      pthread_mutex_lock(&lock);
      if (!changed) render_active = FALSE;
      pthread_mutex_unlock(&lock);
    }
    if (wait_events(moving) < 0) break;
  }
  clear_cells(&t);
  return NULL;
}

static void notify_worker(void) {
  while (eventfd_write(wake, 1) < 0 && errno == EINTR) {}
}

// The desynchronized layer can otherwise show the new cursor on the
// previous page. This callback inherits the parent surface's GTK queue.
static void page_ready(void *data, struct wl_callback *cb, uint32_t time) {
  g_clear_pointer(&page_frame, wl_callback_destroy);
  pthread_mutex_lock(&lock);
  changed = render_active = TRUE;
  pthread_mutex_unlock(&lock);
  notify_worker();
}
static const struct wl_callback_listener pages = {page_ready};

static void thaw(void) {
  if (frozen) {
    gdk_window_thaw_updates(frozen);
    g_clear_object(&frozen);
  }
  g_clear_pointer(&saved_cell, cairo_surface_destroy);
}

static void stop(void) {
  g_clear_pointer(&page_frame, wl_callback_destroy);
  thaw();
  if (running) {
    pthread_mutex_lock(&lock);
    quit = TRUE;
    pthread_mutex_unlock(&lock);
    notify_worker();
    pthread_join(worker, NULL);
    running = FALSE;
  }
  if (fixed) g_object_remove_weak_pointer(G_OBJECT(fixed), (gpointer *)&fixed);
  fixed = NULL;
  if (wake >= 0) close(wake);
  wake = -1;
  clear_cells(&latest);
  latest = (struct target){0};
  if (pending) wl_callback_destroy(pending);
  pending = NULL;
  if (sub) wl_subsurface_destroy(sub);
  sub = NULL;
  if (surface) wl_surface_destroy(surface);
  surface = NULL;
  for (int i = 0; i < 3; i++) free_buffer(&buffers[i]);
  parked = (TrailAnim){0};
  render_active = FALSE;
  if (shm) wl_shm_destroy(shm);
  shm = NULL;
  if (subcomp) wl_subcompositor_destroy(subcomp);
  subcomp = NULL;
  if (comp) wl_compositor_destroy(comp);
  comp = NULL;
  if (queue) wl_event_queue_destroy(queue);
  queue = NULL;
  if (display) wl_display_flush(display);
  display = NULL;
}

static gboolean start(const char *title) {
  GtkWidget *top = NULL;
  GList *tops = gtk_window_list_toplevels();
  for (GList *l = tops; l; l = l->next)
    if (gtk_widget_get_mapped(l->data) &&
        !g_strcmp0(title, gtk_window_get_title(l->data))) {
      top = l->data;
      break;
    }
  g_list_free(tops);
  if (!top) return FALSE;
  GdkWindow *win = gtk_widget_get_window(top);
  GdkDisplay *gdk = gdk_window_get_display(win);
  if (!GDK_IS_WAYLAND_DISPLAY(gdk)) return FALSE;
  struct wl_surface *parent = gdk_wayland_window_get_wl_surface(win);
  if (!parent) return FALSE;
  find_fixed(top, NULL);
  if (!fixed) return FALSE;
  g_object_add_weak_pointer(G_OBJECT(fixed), (gpointer *)&fixed);
  if (!gtk_widget_translate_coordinates(fixed, top, 0, 0, &ox, &oy)) return FALSE;
  width = gtk_widget_get_allocated_width(fixed);
  height = gtk_widget_get_allocated_height(fixed);
  scale = gtk_widget_get_scale_factor(fixed);
  display = gdk_wayland_display_get_wl_display(gdk);
  queue = wl_display_create_queue(display);
  if (!queue) return FALSE;
  struct wl_display *wrapper = wl_proxy_create_wrapper(display);
  wl_proxy_set_queue((struct wl_proxy *)wrapper, queue);
  struct wl_registry *registry = wl_display_get_registry(wrapper);
  wl_proxy_wrapper_destroy(wrapper);
  wl_registry_add_listener(registry, &globals, NULL);
  int result = wl_display_roundtrip_queue(display, queue);
  wl_registry_destroy(registry);
  if (result < 0 || !comp || !subcomp || !shm || width <= 0 || height <= 0 ||
      (double)width * height * scale * scale * 4 > INT32_MAX) return FALSE;
  surface = wl_compositor_create_surface(comp);
  sub = wl_subcompositor_get_subsurface(subcomp, surface, parent);
  wl_subsurface_set_desync(sub);
  wl_subsurface_set_position(sub, ox, oy);
  wl_surface_set_buffer_scale(surface, scale);
  struct wl_region *empty = wl_compositor_create_region(comp);
  wl_surface_set_input_region(surface, empty);
  wl_region_destroy(empty);
  gtk_widget_queue_draw(fixed);
  wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  quit = changed = interrupted = FALSE;
  running = wake >= 0 && !pthread_create(&worker, NULL, render, NULL);
  return running;
}

// Read just one cell from Emacs's own backing store without making
// a screen capture or guessing its font, glyph shape or face colors.
static cairo_surface_t *cell_image(int x, int y, int w, int h) {
  if (!fixed || w <= 0 || h <= 0 || w > width || h > height) return NULL;
  cairo_surface_t *s = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, w*scale, h*scale);
  if (cairo_surface_status(s)) { cairo_surface_destroy(s); return NULL; }
  cairo_surface_set_device_scale(s, scale, scale);
  cairo_t *cr = cairo_create(s);
  cairo_translate(cr, -x, -y);
  gboolean handled = FALSE;
  g_signal_emit_by_name(fixed, "draw", cr, &handled);
  cairo_destroy(cr);
  cairo_surface_flush(s);
  return s;
}

// Hold GTK presentation while Emacs renders the two versions of the cell.
// The Lisp side pairs this with thaw in unwind-protect, including on quit.
static emacs_value Ffreeze(emacs_env *e, ptrdiff_t n, emacs_value *args, void *d) {
  if (fixed && !frozen && gtk_widget_get_mapped(fixed)) {
    frozen = g_object_ref(gtk_widget_get_window(gtk_widget_get_toplevel(fixed)));
    gdk_window_freeze_updates(frozen);
  }
  return e->intern(e, frozen ? "t" : "nil");
}

static emacs_value Fthaw(emacs_env *e, ptrdiff_t n, emacs_value *args, void *d) {
  thaw();
  return e->intern(e, "nil");
}

static emacs_value Fsave(emacs_env *e, ptrdiff_t n, emacs_value *args, void *d) {
  int v[4];
  for (int i = 0; i < 4; i++) v[i] = e->extract_integer(e, args[i]);
  g_clear_pointer(&saved_cell, cairo_surface_destroy);
  saved_cell = cell_image(v[0], v[1], v[2], v[3]);
  return e->intern(e, saved_cell ? "t" : "nil");
}

static emacs_value Fstart(emacs_env *e, ptrdiff_t n, emacs_value *args, void *d) {
  stop();
  char title[128];
  ptrdiff_t len = sizeof title;
  if (e->copy_string_contents(e, args[0], title, &len) && start(title))
    return e->intern(e, "t");
  stop();
  return e->intern(e, "nil");
}

// PGTK reports the full cell height for horizontal bars and the
// left edge of an RTL cell even when a vertical bar is on the right.
// Compare both rasters to extract the actual bar within that cell.
static void bar_bounds(struct target *t) {
  int w = t->w * scale, h = t->h * scale;
  uint32_t *a = (uint32_t *)cairo_image_surface_get_data(t->normal);
  uint32_t *b = (uint32_t *)cairo_image_surface_get_data(t->cursor);
  int l = w, r = 0, u = h, d = 0;
  for (int y = 0; y < h; ++y)
    for (int x = 0; x < w; ++x)
      if (a[y*w+x] != b[y*w+x]) {
        l = MIN(l, x); r = MAX(r, x+1);
        u = MIN(u, y); d = MAX(d, y+1);
      }
  if (l < r && u < d) {
    t->left = l/scale;
    t->top = u/scale;
    t->right = (r+scale-1)/scale;
    t->bottom = (d+scale-1)/scale;
  }
}

static emacs_value Fmove(emacs_env *e, ptrdiff_t n, emacs_value *args, void *d) {
  int v[5], x, y;
  for (int i = 0; i < 5; i++) v[i] = e->extract_integer(e, args[i]);
  struct target t = {
    .x = v[0], .y = v[1], .w = v[2], .h = v[3], .color = v[4],
    .right = v[2], .bottom = v[3],
    .duration = e->extract_float(e, args[6]),
    .short_duration = e->extract_float(e, args[7]),
    .strength = e->extract_float(e, args[8]),
    .kitty = e->is_not_nil(e, args[9]),
    .fade = n > 10 ? e->extract_float(e, args[10]) : 0
  };
  if (!running || !fixed || !gtk_widget_get_mapped(fixed) ||
      gtk_widget_get_allocated_width(fixed) != width ||
      gtk_widget_get_allocated_height(fixed) != height ||
      gtk_widget_get_scale_factor(fixed) != scale ||
      !gtk_widget_translate_coordinates(fixed, gtk_widget_get_toplevel(fixed), 0, 0, &x, &y)
      || x != ox || y != oy || t.w <= 0 || t.h <= 0 || t.w > width || t.h > height)
    return e->intern(e, "nil");
  gboolean scroll = n == 13 && latest.w;
  int from_x = scroll ? e->extract_integer(e, args[11]) : t.x;
  int from_y = scroll ? e->extract_integer(e, args[12]) : t.y;
  gboolean park = !latest.w || (scroll && from_x == t.x && from_y == t.y);
  // The first sample after attachment or an edit only parks the model.
  // Bars still need both rasters to determine their actual bounds.
  if (saved_cell || (t.kitty && latest.w && !scroll)) {
    t.normal = g_steal_pointer(&saved_cell);
    t.cursor = cell_image(t.x, t.y, t.w, t.h);
    if (t.normal && t.cursor && e->is_not_nil(e, args[5]) &&
        cairo_image_surface_get_width(t.normal) == t.w*scale &&
        cairo_image_surface_get_height(t.normal) == t.h*scale)
      bar_bounds(&t);
  }
  // Only the main thread modifies the rectangle fields of latest.
  if (!scroll && latest.w && (latest.x != t.x || latest.y != t.y)) {
    t.under_old = cell_image(latest.x, latest.y, latest.w, latest.h);
    t.old_cell = (cairo_rectangle_int_t){latest.x, latest.y, latest.w, latest.h};
  }
  if (scroll) g_clear_pointer(&page_frame, wl_callback_destroy);
  if (scroll && !park) {
    // Request the callback before thawing GTK. Invalidate just the
    // target so even a visually identical page gets a parent commit.
    GdkWindow *win = gtk_widget_get_window(gtk_widget_get_toplevel(fixed));
    struct wl_surface *parent = gdk_wayland_window_get_wl_surface(win);
    if (parent) {
      t.scroll_time = g_get_monotonic_time();
      page_frame = wl_surface_frame(parent);
      wl_callback_add_listener(page_frame, &pages, NULL);
      gtk_widget_queue_draw_area(fixed, t.x, t.y, t.w, t.h);
    }
  }
  pthread_mutex_lock(&lock);
  if (park || scroll) {
    // Discard any momentum in the old coordinate system, preserving
    // the original cursor shape even when a bar changes to a box.
    const struct target *origin = park ? &t : &latest;
    trail_init(&parked, origin->w, origin->h);
    parked.kitty = origin->kitty;
    trail_shape(&parked, origin->left, origin->top, origin->right, origin->bottom);
    trail_park(&parked, from_x, from_y);
  }
  if (park) clear_cells(&t);
  clear_cells(&latest);
  latest = t;
  changed = !park && !page_frame;
  gboolean cancel = !changed && render_active && !interrupted;
  if (changed) render_active = TRUE;
  if (cancel) interrupted = TRUE;
  gboolean wake_worker = changed || cancel;
  pthread_mutex_unlock(&lock);
  if (wake_worker) notify_worker();
  return e->intern(e, "t");
}

// Called inside an Emacs change hook. No redisplay, GTK calls or wait
// for a compositor callback here. The worker detaches the old buffer.
static emacs_value Finterrupt(emacs_env *e, ptrdiff_t n, emacs_value *args, void *d) {
  if (running) {
    g_clear_pointer(&page_frame, wl_callback_destroy);
    pthread_mutex_lock(&lock);
    clear_cells(&latest);
    latest = (struct target){0};
    changed = FALSE;
    parked = (TrailAnim){0};
    gboolean cancel = render_active && !interrupted;
    if (cancel) interrupted = TRUE;
    pthread_mutex_unlock(&lock);
    if (cancel) notify_worker();
  }
  return e->intern(e, "nil");
}

static emacs_value Fstop(emacs_env *e, ptrdiff_t n, emacs_value *args, void *d) {
  stop();
  return e->intern(e, "nil");
}
static void
defun (emacs_env *env, const char *name, int amin, int amax,
       emacs_value (*fn) (emacs_env *, ptrdiff_t, emacs_value *, void *))
{
  emacs_value f = env->make_function (env, amin, amax, fn, NULL, NULL);
  emacs_value a[2] = { env->intern (env, name), f };
  env->funcall (env, env->intern (env, "defalias"), 2, a);
}

int
emacs_module_init (struct emacs_runtime *rt)
{
  if ((size_t) rt->size < sizeof *rt) return 1;
  emacs_env *env = rt->get_environment (rt);
  defun (env, "trail--start", 1, 1, Fstart);
  defun (env, "trail--freeze", 0, 0, Ffreeze);
  defun (env, "trail--thaw", 0, 0, Fthaw);
  defun (env, "trail--save-cell", 4, 4, Fsave);
  defun (env, "trail--move", 10, 13, Fmove);
  defun (env, "trail--interrupt", 0, 0, Finterrupt);
  defun (env, "trail--stop", 0, 0, Fstop);
  emacs_value feature = env->intern(env, "trail-native");
  env->funcall(env, env->intern(env, "provide"), 1, &feature);
  return 0;
}
