;;; neovide-trail.el --- Numeric oracle for the Neovide cursor trail -*- lexical-binding: t; -*-

;; Line-by-line port of neovide@ade2d9cd:
;;   src/renderer/animation_utils.rs:83-128   CriticallyDampedSpringAnimation
;;   src/renderer/cursor_renderer/mod.rs:107-209  Corner (update / jump /
;;                                                get_destination /
;;                                                calculate_direction_alignment)
;;   src/renderer/cursor_renderer/mod.rs:454-566  CursorRenderer::animate
;;                                                (corner subset only)
;;   src/renderer/cursor_renderer/mod.rs:568-587  snapped_corner / draw_rectangle
;;   src/window/application.rs:91,424-434         MAX_ANIMATION_DT sub-stepping
;;
;; WHAT THIS REPRODUCES EXACTLY
;;   * the critically damped spring integration (closed form, exact per step)
;;   * the per-corner direction-dependent animation_length
;;   * the short-jump (typing) branch
;;   * the retarget rule: position reset to the new error, velocity PRESERVED
;;   * the instant-snap rule for animation_length <= dt
;;   * the 0.01 px per-axis stop threshold
;;   * the frame sub-stepping at MAX_ANIMATION_DT = 1/120 s
;;   * the integer pixel snapping applied at draw time
;;
;; WHAT THIS SIMPLIFIES (stated explicitly, per the WP3 brief)
;;   * float64 instead of Rust f32.  Divergence is far below the 0.01 px stop
;;     threshold over the horizon simulated here; it is NOT a model difference.
;;   * dt is the ideal frame period.  The real app adds a catch-up term
;;     (application.rs:452-464) that inflates dt when the previous frame ran
;;     late; in steady state that term is ~0.
;;   * no VFX, no blink, no scroll animation, no window position animation.
;;   * the cursor is assumed to stay in one window and to keep the Block shape,
;;     so `cursor_dimensions' and `relative_position' are constant.
;;   * `snapped_corner' assumes glamour's Point2::fract() is componentwise
;;     Rust f32::fract (x - x.trunc()) and that .round() is f32::round
;;     (half away from zero).  UNVERIFIED - glamour 0.18.0 source was not
;;     available in the sandbox.  Use --no-snap to see unsnapped corners.
;;
;; Usage, from the repository root:
;;   emacs -Q --script research/reference/sim/neovide-trail.el
;;       Run all fixtures and print tables.
;;   ... --csv out/       Also write per-frame CSV.
;;   ... --self-test      Verify discrete stepping == closed form.
;;   ... --cell-width W --cell-height H --fps F --no-snap

;;; Code:

(require 'cl-lib)

;; --- pinned defaults -------------------------------------------------------
;; src/renderer/cursor_renderer/mod.rs:71-93  impl Default for CursorSettings
(defconst neovide-trail-animation-length 0.150) ; g:neovide_cursor_animation_length
(defconst neovide-trail-short-animation-length 0.04) ; g:neovide_cursor_short_animation_length
(defconst neovide-trail-trail-size 1.0)              ; g:neovide_cursor_trail_size

;; src/window/application.rs:91
(defconst neovide-trail-max-animation-dt (/ 1.0 120.0))

;; src/renderer/cursor_renderer/mod.rs:27
;; order: 0 = top-left, 1 = top-right, 2 = bottom-right, 3 = bottom-left (y down)
(defconst neovide-trail-standard-corners
  [(-0.5 . -0.5) (0.5 . -0.5) (0.5 . 0.5) (-0.5 . 0.5)])
(defconst neovide-trail-corner-names ["TL" "TR" "BR" "BL"])

;; --- default fixture geometry ----------------------------------------------
;; Deliberately round so the tables can be checked by hand.  Override on the
;; command line; the harness MUST record the values it actually used
;; (research/contracts.md, "Fixture contract").
(defconst neovide-trail-cell-w 10.0)
(defconst neovide-trail-cell-h 22.0)

(defconst neovide-trail-nan (/ 0.0 0.0))

(defun neovide-trail--finite-p (x)
  (and (not (isnan x)) (/= x 1.0e+INF) (/= x -1.0e+INF)))

(defun neovide-trail--f32-min (a b)
  "Rust f32::min: return the other operand if one is NaN."
  (cond ((isnan a) b) ((isnan b) a) ((< a b) a) (t b)))

(defun neovide-trail--f32-max (a b)
  (cond ((isnan a) b) ((isnan b) a) ((> a b) a) (t b)))

(defun neovide-trail--normalize (vx vy)
  "glamour Vector2::normalize.  Zero vector -> (nan . nan)."
  (let ((n (sqrt (+ (* vx vx) (* vy vy)))))
    (if (= n 0.0)
        (cons neovide-trail-nan neovide-trail-nan)
      (cons (/ vx n) (/ vy n)))))

(defun neovide-trail--round (x)
  "Rust f32::round: half away from zero (NOT banker's rounding)."
  (if (>= x 0) (ffloor (+ x 0.5)) (fceiling (- x 0.5))))

(defun neovide-trail--fract (x)
  "Rust f32::fract: x - x.trunc()."
  (- x (ftruncate x)))

(defun neovide-trail--point= (a b)
  (and (= (car a) (car b)) (= (cdr a) (cdr b))))

;;; Spring

;; animation_utils.rs:83-128 CriticallyDampedSpringAnimation.
;; POSITION is NOT the corner position.  It is the remaining offset
;; (destination - current_position), driven to zero.
(cl-defstruct (neovide-trail-spring (:constructor neovide-trail-spring-create))
  (position 0.0) (velocity 0.0))

(defun neovide-trail-spring-reset (s)
  (setf (neovide-trail-spring-position s) 0.0
        (neovide-trail-spring-velocity s) 0.0))

(defun neovide-trail-spring-update (s dt animation-length)
  (cond
   ;; animation_utils.rs:89-92
   ((<= animation-length dt) (neovide-trail-spring-reset s) nil)
   ;; animation_utils.rs:93-95
   ((= (neovide-trail-spring-position s) 0.0) nil)
   (t
    (let* ((zeta 1.0)
           (omega (/ 4.0 (* zeta animation-length)))   ; animation_utils.rs:104
           (a (neovide-trail-spring-position s))       ; animation_utils.rs:109
           (b (+ (* a omega) (neovide-trail-spring-velocity s))) ; :110
           (c (exp (* (- omega) dt))))                 ; animation_utils.rs:112
      (setf (neovide-trail-spring-position s) (* (+ a (* b dt)) c)) ; :114
      (setf (neovide-trail-spring-velocity s)                         ; :115
            (* c (+ (- (* (- a) omega) (* b dt omega)) b)))
      (if (< (abs (neovide-trail-spring-position s)) 0.01) ; :117
          (progn (neovide-trail-spring-reset s) nil)
        t)))))

;;; Corner

;; cursor_renderer/mod.rs:96-209
(cl-defstruct (neovide-trail-corner
               (:constructor neovide-trail-corner--create))
  index
  (current-position (cons 0.0 0.0))
  relative-position
  (previous-destination (cons -1000.0 -1000.0)) ; mod.rs:112
  (ax (neovide-trail-spring-create))
  (ay (neovide-trail-spring-create))
  (animation-length 0.0))                        ; mod.rs:115

(defun neovide-trail-corner-create (index)
  (neovide-trail-corner--create
   :index index
   ;; Block shape
   :relative-position (aref neovide-trail-standard-corners index)))

;; mod.rs:180-189
(defun neovide-trail-corner-destination (c center dims)
  (let ((rel (neovide-trail-corner-relative-position c)))
    (cons (+ (car center) (* (car rel) (car dims)))
          (+ (cdr center) (* (cdr rel) (cdr dims))))))

;; mod.rs:191-208
(defun neovide-trail-corner-alignment (c dims center)
  (let* ((cd (neovide-trail-corner-destination c center dims))
         (rel (neovide-trail-corner-relative-position c))
         (prev (neovide-trail-corner-previous-destination c))
         (corner-dir (neovide-trail--normalize (car rel) (cdr rel)))
         (travel-dir (neovide-trail--normalize (- (car cd) (car prev))
                                               (- (cdr cd) (cdr prev)))))
    (+ (* (car travel-dir) (car corner-dir))
       (* (cdr travel-dir) (cdr corner-dir)))))

;; mod.rs:158-178
(defun neovide-trail-corner-jump (c center dims alignment)
  (let* ((cd (neovide-trail-corner-destination c center dims))
         (prev (neovide-trail-corner-previous-destination c))
         (jx (/ (- (car cd) (car prev)) (car dims)))
         (jy (/ (- (cdr cd) (cdr prev)) (cdr dims))))
    (setf (neovide-trail-corner-animation-length c)
          ;; abs_diff_eq!(jy, 0.0, epsilon = 0.001)
          (if (and (<= (abs jx) 2.001) (<= (abs (- jy 0.0)) 0.001))
              (min neovide-trail-animation-length
                   neovide-trail-short-animation-length)
            (let ((leading (* neovide-trail-animation-length
                              (min (max (- 1.0 neovide-trail-trail-size) 0.0) 1.0)))
                  (trailing neovide-trail-animation-length))
              ;; lerp(trailing, leading, alignment)
              (+ trailing (* (- leading trailing) alignment)))))))

;; mod.rs:121-156
(defun neovide-trail-corner-update (c dims center dt &optional immediate-movement)
  (let ((cd (neovide-trail-corner-destination c center dims))
        (ax (neovide-trail-corner-ax c))
        (ay (neovide-trail-corner-ay c)))
    (unless (neovide-trail--point= cd (neovide-trail-corner-previous-destination c))
      ;; NOTE: velocity is deliberately NOT reset here.  This is the
      ;; whole interruption behaviour.  mod.rs:129-135
      (let ((cur (neovide-trail-corner-current-position c)))
        (setf (neovide-trail-spring-position ax) (- (car cd) (car cur))
              (neovide-trail-spring-position ay) (- (cdr cd) (cdr cur))))
      (setf (neovide-trail-corner-previous-destination c) cd))
    (if immediate-movement
        (progn
          (neovide-trail-spring-reset ax)
          (neovide-trail-spring-reset ay)
          (setf (neovide-trail-corner-current-position c) cd)
          nil)
      (let* ((len (neovide-trail-corner-animation-length c))
             (animating (neovide-trail-spring-update ax dt len))
             (animating (or (neovide-trail-spring-update ay dt len) animating)))
        (setf (neovide-trail-corner-current-position c)
              (cons (- (car cd) (neovide-trail-spring-position ax))
                    (- (cdr cd) (neovide-trail-spring-position ay))))
        animating))))

;;; Renderer

;; cursor_renderer/mod.rs:243-627, corner subset.
(cl-defstruct (neovide-trail-renderer
               (:constructor neovide-trail-renderer--create))
  dims
  (corners (vconcat (mapcar #'neovide-trail-corner-create '(0 1 2 3))))
  (destination (cons 0.0 0.0))       ; top-left px of the target cell
  jumped)

(defun neovide-trail-renderer-create (cell-w cell-h)
  (neovide-trail-renderer--create :dims (cons cell-w cell-h)))

(defun neovide-trail-renderer-clone (r)
  "Return an independent copy of R.  Points are replaced, never mutated."
  (let ((clone (copy-neovide-trail-renderer r)))
    (setf (neovide-trail-renderer-corners clone)
          (cl-map 'vector
                  (lambda (corner)
                    (let ((c (copy-neovide-trail-corner corner)))
                      (setf (neovide-trail-corner-ax c)
                            (copy-neovide-trail-spring (neovide-trail-corner-ax c))
                            (neovide-trail-corner-ay c)
                            (copy-neovide-trail-spring (neovide-trail-corner-ay c)))
                      c))
                  (neovide-trail-renderer-corners r)))
    clone))

(defun neovide-trail-renderer-center (r)
  (let ((dest (neovide-trail-renderer-destination r))
        (dims (neovide-trail-renderer-dims r)))
    (cons (+ (car dest) (* (car dims) 0.5))
          (+ (cdr dest) (* (cdr dims) 0.5)))))

;; mod.rs:320-373 (single-window, no scroll)
(defun neovide-trail-set-grid-position (r col row)
  (let* ((dims (neovide-trail-renderer-dims r))
         (prev (neovide-trail-renderer-destination r))
         (dest (cons (* col (car dims)) (* row (cdr dims)))))
    (setf (neovide-trail-renderer-destination r) dest)
    (when (or (> (abs (- (car dest) (car prev))) 0.01)
              (> (abs (- (cdr dest) (cdr prev))) 0.01))
      (setf (neovide-trail-renderer-jumped r) t))))

;; mod.rs:454-566
(defun neovide-trail-animate (r dt)
  (let ((dims (neovide-trail-renderer-dims r))
        (center (neovide-trail-renderer-center r))
        (corners (neovide-trail-renderer-corners r))
        (animating nil))
    (unless (neovide-trail--point= center '(0.0 . 0.0))
      (when (neovide-trail-renderer-jumped r)
        (let* ((alignments (cl-map 'vector (lambda (c)
                                             (neovide-trail-corner-alignment
                                              c dims center))
                                   corners))
               (mn 1.0e+INF) (mx -1.0e+INF))
          (cl-loop for a across alignments
                   do (setq mn (neovide-trail--f32-min mn a)
                            mx (neovide-trail--f32-max mx a)))
          (let ((rng (- mx mn)))
            (dotimes (i 4)
              ;; Division by zero yields a non-finite value here, which
              ;; Rust's clamp of NaN treats like the source does.
              (let ((al (/ (- (aref alignments i) mn) rng)))
                (setq al (if (neovide-trail--finite-p al) (min (max al 0.0) 1.0) 1.0))
                (neovide-trail-corner-jump (aref corners i) center dims al))))))
      (cl-loop for c across corners
               do (when (neovide-trail-corner-update c dims center dt)
                    (setq animating t))))
    (setf (neovide-trail-renderer-jumped r) nil)
    animating))

;; mod.rs:568-571
(defun neovide-trail-snapped-corner (r i)
  (let* ((dest (neovide-trail-renderer-destination r))
         (fx (neovide-trail--fract (car dest)))
         (fy (neovide-trail--fract (cdr dest)))
         (cur (neovide-trail-corner-current-position
               (aref (neovide-trail-renderer-corners r) i))))
    (cons (+ (neovide-trail--round (- (car cur) fx)) fx)
          (+ (neovide-trail--round (- (cdr cur) fy)) fy))))

(defun neovide-trail-polygon (r &optional snap)
  (if snap
      (mapcar (lambda (i) (neovide-trail-snapped-corner r i)) '(0 1 2 3))
    (mapcar #'neovide-trail-corner-current-position
            (neovide-trail-renderer-corners r))))

;;; Driver

(cl-defstruct (neovide-trail-sample (:constructor neovide-trail-sample-create))
  t-ms animating poly anim-len)

(defun neovide-trail-run (start events duration cell-w cell-h &optional fps snap)
  "Warm-start at START = (COL ROW), settle, then replay EVENTS.

EVENTS is a list of (TIME-S COL ROW), times measured from the end of
the warm-up.  Return a list of per-sub-step samples.

A sample is emitted for the state at t=0 (the instant the new
destination is first seen by animate(), after the zero-length leading
corners have snapped but before any time has passed) and after every
animation sub-step, mirroring application.rs::handle_animation_steps."
  (let* ((fps (or fps 60.0))
         (r (neovide-trail-renderer-create cell-w cell-h))
         (frame-dt (/ 1.0 fps))
         (num-steps (max 1 (ceiling (/ frame-dt neovide-trail-max-animation-dt))))
         (step (/ frame-dt num-steps))
         (samples nil))
    ;; --- warm up: park the cursor at the start cell and let it settle ----
    (apply #'neovide-trail-set-grid-position r start)
    (cl-loop repeat 2000 while (neovide-trail-animate r step))
    ;; force the exact rest state (guards against the 0.01 px residual)
    (cl-loop for c across (neovide-trail-renderer-corners r)
             do (neovide-trail-spring-reset (neovide-trail-corner-ax c))
             (neovide-trail-spring-reset (neovide-trail-corner-ay c))
             (setf (neovide-trail-corner-current-position c)
                   (neovide-trail-corner-destination
                    c (neovide-trail-renderer-center r)
                    (neovide-trail-renderer-dims r))))
    (setf (neovide-trail-renderer-jumped r) nil)
    (setq events (sort (copy-sequence events)
                       (lambda (a b) (< (car a) (car b)))))
    (while (and events (<= (caar events) 0.0))
      (apply #'neovide-trail-set-grid-position r (cdr (pop events))))
    (cl-flet ((emit (r time animating)
                (push (neovide-trail-sample-create
                       :t-ms (* time 1000.0)
                       :animating animating
                       :poly (neovide-trail-polygon r snap)
                       :anim-len (cl-map 'list #'neovide-trail-corner-animation-length
                                         (neovide-trail-renderer-corners r)))
                      samples)))
      (if (neovide-trail-renderer-jumped r)
          ;; dt = 0 pass on a CLONE: assigns per-corner animation_length,
          ;; retargets the springs, and snaps every corner whose
          ;; animation_length <= 0.  No time passes, so this is the analytic
          ;; t = 0 geometry.  The clone is discarded so that the real
          ;; timeline below still sees jumped == t on its first sub-step,
          ;; exactly as cursor_renderer::animate does.
          (let ((probe (neovide-trail-renderer-clone r)))
            (neovide-trail-animate probe 0.0)
            (emit probe 0.0 t))
        (emit r 0.0 nil))
      (let ((time 0.0)
            (total-steps (round (/ duration step))))
        (dotimes (_ total-steps)
          (while (and events (<= (caar events) (+ time 1e-12)))
            (apply #'neovide-trail-set-grid-position r (cdr (pop events))))
          (let ((animating (neovide-trail-animate r step)))
            (setq time (+ time step))
            (emit r time animating)))))
    (nreverse samples)))

(defun neovide-trail-closed-form (d animation-length time &optional v0)
  "Exact continuous solution actually implemented by the code.

p(t) = (a + b t) e^{-w t},  a = D, b = D w + v0,  w = 4 / animation_length
Return (P . DP/DT).  P is the REMAINING offset; the corner position
is destination - p."
  (if (<= animation-length 0.0)
      (cons 0.0 0.0)
    (let* ((w (/ 4.0 animation-length))
           (a d)
           (b (+ (* d w) (or v0 0.0)))
           (c (exp (* (- w) time))))
      (cons (* (+ a (* b time)) c)
            (* c (- (- b (* a w)) (* b w time)))))))

;;; Fixtures

(defconst neovide-trail-fixtures
  '((:name "single-cell-typing" :start (0 0) :events ((0.0 1 0)) :duration 0.70
     :note "col 0 -> col 1, same row. Short branch: all four corners get animation_length = 0.04 s. No stretch.")
    (:name "horizontal-jump" :start (0 10) :events ((0.0 40 10)) :duration 0.70
     :note "col 0 -> col 40, same row. Long branch. Right corners (TR,BR) alignment 1 -> animation_length 0 -> snap. Left corners (TL,BL) alignment 0 -> 0.150 s.")
    (:name "vertical-jump" :start (10 0) :events ((0.0 10 20)) :duration 0.70
     :note "row 0 -> row 20, same column. Bottom corners (BR,BL) snap, top corners (TL,TR) trail at 0.150 s.")
    (:name "diagonal-jump" :start (0 0) :events ((0.0 10 5)) :duration 0.70
     :note "col 0,row 0 -> col 10,row 5. Alignment is computed in PIXEL space, so the cell aspect ratio decides the two intermediate corners.")
    (:name "reversal" :start (0 10) :events ((0.0 40 10) (0.15 0 10)) :duration 0.80
     :note "right 40 cells, then back to the origin at t=150 ms (the nominal end of the first animation).")
    (:name "interrupted-jump" :start (0 10) :events ((0.0 40 10) (0.05 80 10))
     :duration 0.80
     :note "col 0 -> 40 at t=0, then 40 -> 80 at t=50 ms while the first animation is still running. Trailing corners keep their velocity; leading corners re-snap.")))

(defconst neovide-trail-report-ms '(0.0 16.0 33.0 50.0 100.0 150.0))
;; extra sample times for the two multi-event fixtures
(defconst neovide-trail-extra-ms
  '(("reversal" 150.0 166.0 183.0 200.0 250.0 300.0)
    ("interrupted-jump" 50.0 66.0 83.0 100.0 150.0 200.0)))

(defun neovide-trail--nearest-sample (samples t-ms)
  (let ((best (car samples)))
    (dolist (s (cdr samples) best)
      (when (< (abs (- (neovide-trail-sample-t-ms s) t-ms))
               (abs (- (neovide-trail-sample-t-ms best) t-ms)))
        (setq best s)))))

(defun neovide-trail--print (fmt &rest args)
  (princ (apply #'format fmt args)))

(defun neovide-trail-print-fixture (fx cw ch fps snap)
  (let* ((name (plist-get fx :name))
         (s (neovide-trail-run (plist-get fx :start) (plist-get fx :events)
                               (plist-get fx :duration) cw ch fps snap))
         (lens (neovide-trail-sample-anim-len (or (cadr s) (car s))))
         (header (concat (format "%8s | " "t (ms)")
                         (mapconcat
                          (lambda (n) (format "%9s %8s" (concat n " x") (concat n " y")))
                          neovide-trail-corner-names " | "))))
    (neovide-trail--print "%s\n" (make-string 78 ?=))
    (neovide-trail--print "FIXTURE %s   cell %s x %s px, %g Hz, snap=%s\n"
                          name cw ch fps (if snap "on" "off"))
    (neovide-trail--print "  %s\n" (plist-get fx :note))
    (neovide-trail--print "  per-corner animation_length (s): %s\n\n"
                          (mapconcat (lambda (i) (format "%s=%.6g"
                                                         (aref neovide-trail-corner-names i)
                                                         (nth i lens)))
                                     '(0 1 2 3) ", "))
    (neovide-trail--print "%s\n%s\n" header (make-string (length header) ?-))
    (cl-flet ((rows (times)
                (dolist (ms times)
                  (let ((smp (neovide-trail--nearest-sample s ms)))
                    (neovide-trail--print
                     "%8.3f | %s\n" (neovide-trail-sample-t-ms smp)
                     (mapconcat (lambda (p) (format "%9.3f %8.3f" (car p) (cdr p)))
                                (neovide-trail-sample-poly smp) " | "))))))
      (rows neovide-trail-report-ms)
      (when-let* ((extra (assoc name neovide-trail-extra-ms)))
        (neovide-trail--print "  -- after the second event --\n")
        (rows (cdr extra))))
    ;; settle time: first sample after which nothing animates again
    (let* ((last-active (cl-loop for smp in s
                                 when (neovide-trail-sample-animating smp)
                                 maximize (neovide-trail-sample-t-ms smp)))
           (settle (and last-active
                        (cl-loop for smp in s
                                 when (> (neovide-trail-sample-t-ms smp) last-active)
                                 return (neovide-trail-sample-t-ms smp))))
           ;; visual settle: first t after which the snapped polygon never changes
           (final (neovide-trail-sample-poly (car (last s))))
           (vis (cl-loop for smp in (reverse s)
                         while (cl-every #'neovide-trail--point=
                                         (neovide-trail-sample-poly smp) final)
                         for last = (neovide-trail-sample-t-ms smp)
                         finally return last)))
      (neovide-trail--print
       "\n  frames stop (both springs below the 0.01 px threshold) at t = %s ms\n"
       (if settle (format "%.1f" settle)
         (concat ">" (number-to-string (* (plist-get fx :duration) 1000)))))
      (neovide-trail--print
       "  snapped polygon reaches its final pixel position at t = %s ms\n\n"
       (if vis (format "%.1f" vis) "n/a")))
    s))

(defun neovide-trail-self-test ()
  "Discrete stepping must equal the continuous closed form exactly."
  (let ((ok t))
    (dolist (al '(0.150 0.04))
      (dolist (d '(400.0 10.0 -230.0))
        (let ((sp (neovide-trail-spring-create :position d))
              (time 0.0)
              (step neovide-trail-max-animation-dt))
          (cl-loop
           repeat 30
           do (neovide-trail-spring-update sp step al)
           (setq time (+ time step))
           until (= (neovide-trail-spring-position sp) 0.0)
           do (pcase-let ((`(,p . ,v) (neovide-trail-closed-form d al time))
                          (pos (neovide-trail-spring-position sp))
                          (vel (neovide-trail-spring-velocity sp)))
                (when (> (abs (- p pos)) (* 1e-9 (max 1.0 (abs p))))
                  (neovide-trail--print
                   "MISMATCH al=%s D=%s t=%s: discrete %s vs closed %s\n"
                   al d time pos p)
                  (setq ok nil))
                (when (> (abs (- v vel)) (* 1e-6 (max 1.0 (abs v))))
                  (neovide-trail--print "V MISMATCH al=%s D=%s t=%s: %s vs %s\n"
                                        al d time vel v)
                  (setq ok nil)))))))
    ;; 2 % claim in the source comment (animation_utils.rs:102-103)
    (dolist (al '(0.150 0.04))
      (let ((p (car (neovide-trail-closed-form 1.0 al al))))
        (neovide-trail--print
         "  remaining fraction at t = animation_length (%s s): %.6f  (%.2f %%)\n"
         al p (* p 100))))
    (neovide-trail--print "  self-test: %s\n"
                          (if ok "PASS - discrete stepping == closed form" "FAIL"))
    ok))

(defun neovide-trail-write-csv (samples path)
  (with-temp-file path
    (insert "t_ms,animating,"
            (mapconcat (lambda (n) (format "%s_x,%s_y" n n))
                       neovide-trail-corner-names ",")
            "\n")
    (dolist (smp samples)
      (insert (format "%.6f,%d" (neovide-trail-sample-t-ms smp)
                      (if (neovide-trail-sample-animating smp) 1 0)))
      (dolist (p (neovide-trail-sample-poly smp))
        (insert (format ",%.6f,%.6f" (car p) (cdr p))))
      (insert "\n"))))

(defun neovide-trail-main ()
  "Parse `command-line-args-left' and run the oracle."
  (let ((cw neovide-trail-cell-w) (ch neovide-trail-cell-h) (fps 60.0)
        (snap t) csv self-test)
    (while command-line-args-left
      (pcase (pop command-line-args-left)
        ("--cell-width" (setq cw (float (string-to-number (pop command-line-args-left)))))
        ("--cell-height" (setq ch (float (string-to-number (pop command-line-args-left)))))
        ("--fps" (setq fps (float (string-to-number (pop command-line-args-left)))))
        ("--no-snap" (setq snap nil))
        ("--csv" (setq csv (pop command-line-args-left)))
        ("--self-test" (setq self-test t))
        (arg (error "Unknown argument: %s" arg))))
    (neovide-trail--print "neovide@ade2d9cd cursor-trail oracle\n")
    (neovide-trail--print
     "animation_length=%s short=%s trail_size=%s MAX_ANIMATION_DT=1/120\n\n"
     neovide-trail-animation-length neovide-trail-short-animation-length
     neovide-trail-trail-size)
    (when self-test
      (neovide-trail--print "SELF TEST\n")
      (let ((ok (neovide-trail-self-test)))
        (neovide-trail--print "\n")
        (unless ok (kill-emacs 1))))
    (dolist (fx neovide-trail-fixtures)
      (let ((s (neovide-trail-print-fixture fx cw ch fps snap)))
        (when csv
          (make-directory csv t)
          (let ((path (expand-file-name (concat (plist-get fx :name) ".csv") csv)))
            (neovide-trail-write-csv s path)
            (neovide-trail--print "  wrote %s\n" path)))))))

(when noninteractive
  (neovide-trail-main)
  (kill-emacs 0))

;;; neovide-trail.el ends here
