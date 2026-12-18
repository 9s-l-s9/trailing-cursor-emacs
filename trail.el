;;; trail.el --- Stretching cursor on PGTK Wayland -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "31.0.50"))
;; Version: 0.1

;;; Commentary:
;; Build trail-native.so next to this file, then enable 'trail-mode'.
;; The native cursor remains in charge of the destination glyph and blinking.

;;; Code:

(declare-function trail--start "trail-native" (title))
(declare-function trail--move "trail-native"
    (x y width height cursor bar duration short-duration strength kitty
       &optional fade from-x from-y))
(declare-function trail--freeze "trail-native" ())
(declare-function trail--thaw "trail-native" ())
(declare-function trail--save-cell "trail-native" (x y width height))
(declare-function trail--interrupt "trail-native" ())
(declare-function trail--stop "trail-native" ())

(defgroup trail nil
  "Animate cursor movement in graphical Emacs."
  :group 'cursor)

(defcustom trail-style 'kitty
  "Motion of the cursor trail.
Kitty shows the destination immediately and moves both edges of the trail.
Neovide stretches the cursor using damped springs."
  :type '(choice (const kitty) (const neovide)))

(defcustom trail-fade 0.85
  "How much the tail fades in Kitty style, from 0 to 1.
Zero keeps the entire trail opaque.  One makes the far end transparent.
The destination cursor always retains its normal appearance."
  :type 'number)

(defcustom trail-animation-length 0.15
  "Neovide spring time in seconds for the trailing corner on long moves.
The visible tail can last several times this long.  Zero disables motion."
  :type 'number)

(defcustom trail-short-animation-length 0.04
  "Neovide spring time in seconds for horizontal navigation of up to two cells.
This is capped at `trail-animation-length'.  Text edits are always immediate."
  :type 'number)

(defcustom trail-size 1.0
  "In Neovide style, how much faster the leading corner moves, from 0 to 1.
At zero all corners move together.  At one the leading corner snaps."
  :type 'number)

(defcustom trail-excluded-modes nil
  "Major modes in which to use only the native cursor, including derived modes."
  :type '(repeat symbol))

(defvar trail-mode)
(defvar trail--shape nil)
(defvar trail--frame nil)
(defvar trail--last nil)
(defvar trail--text-buffer nil)
(defvar trail--text-tick nil)
(defvar trail--window nil)
(defvar trail--point nil)
(defvar trail--start-pos nil)
(defvar trail--vscroll nil)
(defvar trail--busy nil)
(defvar trail--timer nil)
(defvar trail--state nil)
(defconst trail--directory (file-name-directory (or load-file-name buffer-file-name)))

(defun trail--detach (&optional frame)
  (when (and trail--frame (or (null frame) (eq frame trail--frame)))
    (trail--stop)
    (setq trail--frame nil trail--last nil trail--shape nil
          trail--text-buffer nil trail--text-tick nil
          trail--window nil trail--point nil trail--start-pos nil trail--vscroll nil)))

(defun trail--attach (frame)
  ;; GTK doesn't expose the Emacs frame object through the module API.
  ;; A unique temporary title identifies even frames with identical names.
  (let ((title (frame-parameter frame 'title))
        (tag (format "trail-%d-%x" (emacs-pid) (random most-positive-fixnum))))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title tag)
          (when (trail--start tag)
            (setq trail--frame frame)))
      (set-frame-parameter frame 'title title))))

(defun trail--rgb (name)
  (let ((rgb (color-values name)))
    (unless rgb (error "Unknown frame color %S" name))
    (+ (ash (ash (car rgb) -8) 16)
       (ash (ash (cadr rgb) -8) 8)
       (ash (caddr rgb) -8))))

(defun trail--shape (type)
  ;; Some PGTK builds report t even for a buffer-local bar.
  (when (eq type t) (setq type (buffer-local-value 'cursor-type (window-buffer))))
  (when (eq type t) (setq type (frame-parameter nil 'cursor-type)))
  (when (memq (if (consp type) (car type) type) '(box bar hbar)) type))

(defun trail--save-text (win rect)
  ;; Ask Emacs for the actual underlying glyph. Never change point or
  ;; cursor-type. GTK holds the intermediate redisplay off screen.
  (when (and (internal-show-cursor-p win) (trail--freeze))
    (let ((blink-cursor-alist (list (cons cursor-type nil))))
      (unwind-protect
          (progn
            (internal-show-cursor win nil)
            (when (and (redisplay) (eq win (selected-window)))
              (apply #'trail--save-cell rect)))
        (when (window-live-p win)
          (internal-show-cursor win t)
          (redisplay))))))

(defsubst trail--frame-y (win y)
  ;; Both window-cursor-info and pos-visible-in-window-p include the
  ;; window's tab and header lines.  Unlike window-pixel-edges,
  ;; window-pixel-top excludes the frame's internal border.
  (+ (frame-internal-border-width (window-frame win)) (window-pixel-top win) y))

(defun trail--rect (win cursor bar)
  (let ((width (aref cursor 3)))
    (when bar
      ;; Calculate the two-cell threshold using glyph width, even when
      ;; the cursor itself occupies just one pixel.
      (let ((glyph (posn-at-point (window-point win) win)))
        (setq width (max width (or (car (posn-object-width-height glyph))
                                   (frame-char-width))))))
    (list (+ (car (window-inside-pixel-edges win)) (aref cursor 1))
          (trail--frame-y win (aref cursor 2))
          width (aref cursor 4))))

(defun trail--scroll-origin (win rect)
  ;; A forward jump can land *above* the old screen row after recentering.
  ;; Locate the old point in the new view, or enter from the edge it left.
  ;; Scrolling without moving point should not animate at all.
  (if (= trail--point (window-point win))
      (list (car rect) (cadr rect))
    (let* ((edges (window-inside-pixel-edges win))
           (top (nth 1 edges))
           (bottom (max top (- (nth 3 edges) (nth 3 trail--last))))
           (above (< trail--point (window-start win)))
           (pos (and (not above) (<= trail--point (point-max))
                     (pos-visible-in-window-p trail--point win t))))
      (if pos
          (list (+ (car edges) (car pos))
                (max top (min bottom (trail--frame-y win (cadr pos)))))
        (list (car trail--last) (if above top bottom))))))

(defun trail--send (frame win rect shape bar origin)
  (let ((args (append rect (list (trail--rgb (frame-parameter frame 'cursor-color))
                                 bar (float (max 0 trail-animation-length))
                                 (float (max 0 trail-short-animation-length))
                                 (float (max 0 (min 1 trail-size)))
                                 (eq trail-style 'kitty)
                                 (float (max 0 (min 1 trail-fade))))
                       origin)))
    (unless trail--frame (trail--attach frame))
    (when trail--frame
      (when (or bar (and trail--last (eq trail-style 'neovide))) (trail--save-text win rect))
      (when (and (eq frame (selected-frame)) (eq win (selected-window)))
        (unless (apply #'trail--move args)
          ;; GTK allocation, scale or origin changed. Park at the new
          ;; location instead of stretching across unrelated layouts.
          (trail--detach)
          (when (trail--attach frame)
            (when bar (trail--save-text win rect))
            (unless (apply #'trail--move args) (trail--detach))))
        (when trail--frame (setq trail--last rect trail--shape shape))))))

(defun trail--edited (&rest _)
  ;; Drop both the trail and its cached cell images as soon as the text
  ;; changes, including during paste, overwrite and buffered input.
  ;; Face changes from fontification must not interrupt navigation.
  (when (and trail--last (eq trail--frame (selected-frame))
             (eq (current-buffer) (window-buffer))
             (if (eq (current-buffer) trail--text-buffer)
                 (not (equal (buffer-chars-modified-tick) trail--text-tick))
               ;; A view may rebuild protected contents on entry (e.g.
               ;; notmuch-hello). No glyphs from it have been sampled yet.
               (not inhibit-read-only)))
    (setq trail--last nil)
    (trail--interrupt)))

(defun trail--sample ()
  (let* ((frame (selected-frame))
         (win (selected-window))
         (cursor (and (eq window-system 'pgtk)
                      (eq t (frame-visible-p frame))
                      (frame-focus-state frame)
                      (not (frame-parent frame))
                      (not (and trail-excluded-modes
                                (with-current-buffer (window-buffer win)
                                  (apply #'derived-mode-p trail-excluded-modes))))
                      (window-cursor-info win)))
         (shape (and cursor (trail--shape (aref cursor 0)))))
    (unless (eq frame trail--frame) (trail--detach))
    (cond
     ((null shape) (trail--detach))
     ;; A blink can briefly reduce the width to zero.
     ((or (<= (aref cursor 3) 0) (<= (aref cursor 4) 0)) nil)
     (t
      (let* ((bar (not (eq (if (consp shape) (car shape) shape) 'box)))
             (rect (trail--rect win cursor bar))
             (buf (window-buffer win))
             (tick (buffer-chars-modified-tick buf))
             (start (window-start win))
             (vscroll (window-vscroll win t))
             (origin (and trail--last (eq win trail--window)
                          (eq buf trail--text-buffer) (equal tick trail--text-tick)
                          (or (/= start trail--start-pos) (/= vscroll trail--vscroll))
                          (with-current-buffer buf (trail--scroll-origin win rect)))))
        (unless (and (not origin) (equal rect trail--last) (equal shape trail--shape))
          (trail--send frame win rect shape bar origin))
        (when trail--frame
          (setq trail--text-buffer buf trail--text-tick tick
                trail--window win trail--point (window-point win)
                trail--start-pos start trail--vscroll vscroll)))))))

(defun trail--update (&optional redisplay-first)
  (when (and trail-mode (not trail--busy))
    (let ((trail--busy t))
      (condition-case err
          (unwind-protect
              (progn
                (when (and redisplay-first trail--last (eq trail--frame (selected-frame)))
                  (trail--freeze))
                (when (or (not redisplay-first) (redisplay))
                  (trail--sample)))
            (trail--thaw))
        (error
         (trail-mode -1)
         (message "Trail disabled (%s)" (error-message-string err)))))))

(defun trail--command ()
  ;; Preserve Emacs's input coalescing during key repeat and macros.
  (unless (or executing-kbd-macro (input-pending-p)) (trail--update t)))

(defun trail--before-redisplay (window)
  ;; A timer itself triggers redisplay.  Scheduling unconditionally here
  ;; would keep Emacs awake even when the cursor is stationary.
  (when (and (eq window (selected-window)) (not trail--busy))
    (let ((state (list window (current-buffer) (window-point window)
                       (buffer-modified-tick) (window-start window)
                       (window-hscroll window) (window-vscroll window t)
                       (window-inside-pixel-edges window) cursor-type)))
      (unless (equal state trail--state)
        (setq trail--state state)
        (trail--schedule)
        ;; Timer-driven and process-driven moves have no post-command
        ;; hook. Hold the frame until the scheduled sample can pair
        ;; the new cursor with its trail, just as on the command path.
        (when (and trail--timer trail--last (eq trail--frame (selected-frame)))
          (trail--freeze))))))

(defun trail--schedule (&rest _)
  ;; Also pick up scrolling, resizing and changes outside command execution.
  (when (and trail-mode (not trail--busy) (not trail--timer))
    (setq trail--timer
          (run-at-time 0 nil (lambda ()
                               (setq trail--timer nil)
                               (trail--update))))))

;;;###autoload
(define-minor-mode trail-mode
  "Animate cursor movement in the selected PGTK Wayland frame."
  :global t :group 'trail
  (when trail-mode
    (condition-case err
        (progn
          (unless (and (fboundp 'window-cursor-info) module-file-suffix
                       (featurep 'pgtk))
            (user-error "Trail requires Emacs 31 PGTK with module support"))
          (unless (featurep 'trail-native)
            (module-load (expand-file-name "trail-native.so" trail--directory))))
      (error (setq trail-mode nil) (signal (car err) (cdr err)))))
  (let ((hook (if trail-mode #'add-hook #'remove-hook)))
    (funcall hook 'after-change-functions #'trail--edited)
    (funcall hook 'post-command-hook #'trail--command)
    (funcall hook 'pre-redisplay-functions #'trail--before-redisplay)
    (funcall hook 'delete-frame-functions #'trail--detach)
    (funcall hook 'kill-emacs-hook #'trail--detach))
  (if trail-mode
      (progn
        (add-function :after after-focus-change-function #'trail--schedule)
        (trail--schedule))
    (remove-function after-focus-change-function #'trail--schedule)
    (when trail--timer (cancel-timer trail--timer) (setq trail--timer nil))
    (setq trail--state nil)
    (trail--detach)))

(provide 'trail)
;;; trail.el ends here
