;;; check-gui.el --- Drive the live layer in a private headless Sway -*- lexical-binding: t; -*-

;; Run from the repository root:
;;   emacs -Q --batch -L harness -l check-gui
;; Input only goes to a fresh headless Sway instance, never to the desktop.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'trail-pixels)

(defvar trail-gui-processes nil)
(defvar trail-gui-logs nil
  "Output buffers of the started programs, shown when a check fails.")
(defvar trail-gui-environment nil)

(defun trail-gui-read (file)
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defun trail-gui-wait-for (file)
  (let ((until (+ (float-time) 6)))
    (while (not (file-exists-p file))
      (when (> (float-time) until)
        (error "Timed out waiting for %s" file))
      (sleep-for 0.005))))

(defun trail-gui-start (name &rest command)
  "Start COMMAND on the private display and stop it at the end of the run."
  (let* ((process-environment trail-gui-environment)
         (log (generate-new-buffer (format " *%s*" name)))
         (proc (make-process :name name :command command :noquery t
                             :connection-type 'pipe :buffer log)))
    (push proc trail-gui-processes)
    (push log trail-gui-logs)
    proc))

(defun trail-gui-wait (proc timeout)
  "Wait up to TIMEOUT seconds for PROC.  Return its exit code.
A signal counts as the negated signal number."
  (let ((until (+ (float-time) timeout)))
    (while (process-live-p proc)
      (when (> (float-time) until)
        (error "%s did not exit" (process-name proc)))
      (accept-process-output proc 0.02))
    (if (eq (process-status proc) 'exit)
        (process-exit-status proc)
      (- (process-exit-status proc)))))

(defun trail-gui-stop-all ()
  (dolist (proc trail-gui-processes)
    (when (process-live-p proc)
      (signal-process proc 'TERM)
      (condition-case nil
          (trail-gui-wait proc 3)
        (error (delete-process proc)))))
  (setq trail-gui-processes nil))

(defun trail-gui-call (program &rest args)
  "Run PROGRAM on the private display.  Fail unless it exits with 0."
  (let ((process-environment trail-gui-environment))
    (with-temp-buffer
      (let ((status (apply #'call-process program nil t nil args)))
        (unless (eql status 0)
          (error "%s %S failed with %s: %s" program args status (buffer-string)))))))

(defun trail-gui-capture (scale)
  (let ((process-environment trail-gui-environment)
        (coding-system-for-read 'binary))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (unless (eql 0 (call-process "grim" nil t nil "-t" "ppm" "-"))
        (error "grim failed: %s" (buffer-string)))
      (trail-image-crop (trail-image-from-ppm (buffer-string))
                        0 0 (* 450 scale) (* 200 scale)))))

(defun trail-gui-count (needle haystack)
  (let ((count 0) (pos 0))
    (while (setq pos (string-search needle haystack pos))
      (setq count (1+ count) pos (1+ pos)))
    count))

(defun trail-gui-socket-p (file)
  (let ((attributes (file-attributes file)))
    (and attributes (eq (aref (file-attribute-modes attributes) 0) ?s))))

(defun trail-gui-environment (root)
  (append (list "WLR_BACKENDS=headless" "WLR_RENDERER=pixman"
                (concat "TRAIL_TEST=" root) (concat "XDG_RUNTIME_DIR=" root)
                "GDK_BACKEND=wayland"
                ;; Entries without a value unset the variable.
                "WAYLAND_DISPLAY" "WAYLAND_SOCKET" "SWAYSOCK")
          process-environment))

(defun trail-gui-check-jump (root scale)
  "Check that the trail fades and leaves no pixels behind."
  (let ((emacs (trail-gui-start "emacs" "emacs" "-Q" "-L" "." "-l" "harness/smoke.el"))
        baseline shots changes counts row)
    (trail-gui-wait-for (expand-file-name "start" root))
    (setq baseline (trail-gui-capture scale))
    (trail-gui-wait-for (expand-file-name "jump" root))
    (dolist (delay '(0.035 0.08 0.23))
      (sleep-for delay)
      (push (trail-gui-capture scale) shots))
    (setq shots (nreverse shots))
    (let ((settled (car (last shots))))
      ;; Compare with the settled destination so partially transparent
      ;; pixels count too.  The native cursor itself must remain opaque.
      (cl-assert (> (trail-gui-count (unibyte-string #xff #xbf #x55)
                                     (trail-image-data settled))
                    0))
      (setq counts (mapcar (lambda (shot) (trail-image-diff-count shot settled)) shots))
      (unless (and (> (nth 0 counts) (nth 1 counts) (nth 2 counts)) (= (nth 2 counts) 0))
        (error "Trail does not fade: %S" counts))
      ;; Measure the row from the two native cursor positions, independently
      ;; of Emacs's window coordinates.  A horizontal trail must stay on it.
      (let ((box (trail-image-diff-bbox baseline settled)))
        (setq row (list (nth 1 box) (nth 3 box))))
      (setq changes (mapcar (lambda (shot) (trail-image-diff-bbox shot settled))
                            (butlast shots)))
      (dolist (box changes)
        (unless (equal (list (nth 1 box) (nth 3 box)) row)
          (error "Trail %S leaves the cursor row %S" box row))))
    (trail-gui-wait-for (expand-file-name "off" root))
    (sleep-for 0.1)
    (unless (trail-image-equal (trail-gui-capture scale) baseline)
      (error "Residual pixels after disabling trail-mode"))
    (let ((status (trail-gui-wait emacs 3)))
      (unless (= status 0)
        (error "Smoke test Emacs exited with %s" status)))
    (message "%dx: %S, identical pixels after shutdown" scale counts)))

(defun trail-gui-check-lifecycle (root keyboard)
  (let ((test (trail-gui-start "lifecycle" "emacs" "-Q" "-L" "." "-l" "harness/lifecycle.el"))
        (idle (expand-file-name "idle" root)))
    (while (and (process-live-p test) (not (file-exists-p idle)))
      (accept-process-output test 0.025)
      (unless (process-live-p keyboard)
        (error "Virtual keyboard exited during the lifecycle checks")))
    (when (file-exists-p idle)
      (cl-flet ((ticks ()
                  (let ((fields (split-string (trail-gui-read
                                               (format "/proc/%d/stat" (process-id test))))))
                    (+ (string-to-number (nth 13 fields))
                       (string-to-number (nth 14 fields))))))
        (let ((before (ticks)))
          (sleep-for 1)
          (message "Idle CPU ticks in one second: %d / %s" (- (ticks) before)
                   (string-trim (shell-command-to-string "getconf CLK_TCK"))))))
    (unless (= 0 (trail-gui-wait test 3))
      (error "Lifecycle: %s" (trail-gui-read (expand-file-name "failure" root))))
    (message "Frame, window, layout, minibuffer and idle checks passed")))

(defun trail-gui-check-keys (root)
  (let* ((keys (trail-gui-start "keys" "emacs" "-Q" "-L" "." "-l" "harness/keys.el"))
         (proc (progn (trail-gui-wait-for (expand-file-name "ready" root))
                      (format "/proc/%d" (process-id keys))))
         (worker (seq-find (lambda (task)
                             (equal (string-trim (trail-gui-read (expand-file-name "comm" task)))
                                    "emacs-trail"))
                           (directory-files (expand-file-name "task" proc) t "\\`[0-9]+\\'"))))
    (unless worker
      (error "No emacs-trail render thread"))
    (cl-flet ((sleeps ()
                (let ((status (trail-gui-read (expand-file-name "status" worker))))
                  (string-match "^voluntary_ctxt_switches:[ \t]*\\([0-9]+\\)" status)
                  (string-to-number (match-string 1 status))))
              (buffers ()
                (trail-gui-count "memfd:emacs-trail"
                                 (trail-gui-read (expand-file-name "maps" proc)))))
      (cl-assert (= (buffers) 0))
      (let ((before (sleeps)))
        (trail-gui-call "wtype" "-d" "80" "abcde" "-s" "150")
        (unless (= (sleeps) before)
          (error "Typing woke the idle renderer")))
      (cl-assert (= (buffers) 0))
      (trail-gui-call "wtype" "-k" "Home" "-s" "150")
      (cl-assert (<= 1 (buffers) 3))
      (sleep-for 1.6)
      (unless (= (buffers) 0)
        (error "Idle buffers retained"))
      (trail-gui-call "wtype" "-k" "End" "-s" "150")
      (unless (<= 1 (buffers) 3)
        (error "No buffer after idle")))
    (message "Quiet typing, idle release and restart passed")
    (cl-assert (= 0 (trail-gui-wait keys 4)))
    (let* ((log (split-string (trail-gui-read (expand-file-name "keys" root)) "\n" t))
           (entries (mapcar #'read log))
           (rects (mapcar (lambda (entry) (nth 2 entry)) entries))
           (w (nth 2 (car rects)))
           (home (car (nth 5 rects))))
      (message "%s" (string-join log "\n"))
      (cl-assert (= (length entries) 7))
      (cl-assert (equal (seq-take (nth 5 entries) 2) '(move-beginning-of-line 1)))
      (cl-assert (equal (seq-take (nth 6 entries) 2) '(move-end-of-line 6)))
      (unless (equal (mapcar (lambda (r) (- (car r) home)) rects)
                     (mapcar (lambda (i) (* w i)) '(1 2 3 4 5 0 5)))
        (error "Unexpected cursor columns: %S" rects)))))

(defun trail-gui-run (scale)
  (let ((root (make-temp-file "trail-gui" t)))
    (set-file-modes root #o700)
    (unwind-protect
        (let ((display (expand-file-name "socket" root))
              (config (expand-file-name "config" root))
              (trail-gui-environment (trail-gui-environment root)))
          (with-temp-file config
            (insert "xwayland disable\ndefault_border none\n"
                    (format "output * mode %dx%d scale %d\n" (* 900 scale) (* 500 scale) scale)
                    (format "exec echo \"$WAYLAND_DISPLAY\" > %s\n" display)))
          (trail-gui-start "sway" "sway" "-c" config)
          (trail-gui-wait-for display)
          (let ((socket (string-trim (trail-gui-read display))))
            (unless (and (not (string-empty-p socket))
                         (equal (file-name-nondirectory socket) socket)
                         (trail-gui-socket-p (expand-file-name socket root)))
              (error "Sway did not create a private socket: %S" socket))
            (push (concat "WAYLAND_DISPLAY=" socket) trail-gui-environment))
          ;; A virtual keyboard makes the test frame receive keyboard focus.
          (let ((keyboard (trail-gui-start "keyboard" "wtype" "-s" "20000")))
            (trail-gui-check-jump root scale)
            (when (= scale 1)
              (trail-gui-check-lifecycle root keyboard)
              (trail-gui-check-keys root))))
      (trail-gui-stop-all)
      (delete-directory root t))))

(defun trail-gui-main ()
  (condition-case err
      (dolist (scale '(1 2))
        (trail-gui-run scale))
    (error
     (message "FAIL: %s" (error-message-string err))
     (dolist (buffer (reverse trail-gui-logs))
       (when (> (buffer-size buffer) 0)
         (message "--- %s\n%s" (string-trim (buffer-name buffer))
                  (with-current-buffer buffer (buffer-string)))))
     (kill-emacs 1))))

(when noninteractive
  (trail-gui-main))

;;; check-gui.el ends here
