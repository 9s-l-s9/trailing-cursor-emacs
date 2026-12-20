;;; check-recording.el --- Check a lossless recording from record.sh -*- lexical-binding: t; -*-

;; Run from the repository root on a directory written by harness/record.sh:
;;   emacs -Q --batch -L harness -l check-recording DIR
;; The checks read pixels from the nested compositor's output, independently
;; of module callbacks.  A recording of harness/typing.el leaves a `result'
;; file and gets the typing checks; harness/verify.el gets the motion checks.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'trail-pixels)

(defconst trail-recording-width 900)
(defconst trail-recording-height 504)

(defun trail-recording-read (file)
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defun trail-recording-check (condition &rest args)
  (unless condition
    (error "Check failed: %S" args)))

(defun trail-recording-frames (root fn)
  "Call FN with the time and the image of each frame recorded in ROOT."
  ;; Sway's screencopy ready event timestamps pixels with CLOCK_MONOTONIC.
  (let* ((offset (string-to-number (trail-recording-read (expand-file-name "offset" root))))
         (log (trail-recording-read (expand-file-name "wf.log" root)))
         (movie (expand-file-name "raw.mkv" root))
         (times (let ((pos 0) times)
                  (while (string-match "\\.ready(\\([0-9]+\\), \\([0-9]+\\), \\([0-9]+\\))"
                                       log pos)
                    (push (+ (ash (string-to-number (match-string 1 log)) 32)
                             (string-to-number (match-string 2 log))
                             (/ (string-to-number (match-string 3 log)) 1e9))
                          times)
                    (setq pos (match-end 0)))
                  (nreverse times)))
         (pts (with-temp-buffer
                (unless (eql 0 (call-process "ffprobe" nil t nil "-loglevel" "error"
                                             "-show_entries" "packet=pts_time"
                                             "-of" "csv=p=0" movie))
                  (error "ffprobe failed: %s" (buffer-string)))
                (mapcar #'string-to-number (split-string (buffer-string) "\n" t))))
         (size (* 3 trail-recording-width trail-recording-height))
         (visible (* 3 trail-recording-width 462))
         ;; The default filter inserts straight into the buffer, without
         ;; a temporary string per read.
         (frames (generate-new-buffer " *frames*" t))
         (errors (generate-new-buffer " *ffmpeg*"))
         (read-process-output-max (* 1024 1024))
         (decoder (progn
                    (with-current-buffer frames (set-buffer-multibyte nil))
                    (make-process
                     :name "ffmpeg" :noquery t :connection-type 'pipe :coding 'binary
                     :buffer frames :stderr errors
                     :command (list "ffmpeg" "-v" "error" "-threads" "1" "-i" movie
                                    "-fps_mode" "passthrough" "-pix_fmt" "rgb24"
                                    "-f" "rawvideo" "-")))))
    ;; wf-recorder can discard an outstanding copy at SIGINT.  Never silently
    ;; shift frames after a dropped capture or timestamp discontinuity.
    (trail-recording-check (<= 0 (- (length times) (length pts)) 2)
                           'captures (length times) 'packets (length pts))
    (trail-recording-check
     (< (cl-loop for time in times for p in pts
                 maximize (abs (- time (car times) p)))
        0.0011)
     'timestamps)
    (unwind-protect
        (cl-loop
         for time in times for _ in pts
         do (while (< (buffer-size frames) size)
              (unless (or (accept-process-output decoder 1) (process-live-p decoder))
                (accept-process-output decoder 0)
                (when (< (buffer-size frames) size)
                  (error "ffmpeg ended early: %s"
                         (with-current-buffer errors (buffer-string))))))
         (let ((image (with-current-buffer frames
                        (prog1 (buffer-substring-no-properties 1 (1+ visible))
                          (delete-region 1 (1+ size))))))
           (funcall fn (+ time offset)
                    (trail-image-create trail-recording-width 462 image)))
         finally do (while (process-live-p decoder)
                      (accept-process-output decoder 0.1)))
      (when (process-live-p decoder)
        (delete-process decoder)))
    (trail-recording-check (eql 0 (process-exit-status decoder)) 'ffmpeg
                           (with-current-buffer errors (buffer-string)))
    (kill-buffer frames)
    (kill-buffer errors)))

(defun trail-recording-median (values)
  (let* ((sorted (sort (copy-sequence values) #'<))
         (n (length sorted)))
    (if (cl-oddp n)
        (nth (/ n 2) sorted)
      (/ (+ (nth (1- (/ n 2)) sorted) (nth (/ n 2) sorted)) 2.0))))

(defun trail-recording-describe (name values)
  "Print statistics of VALUES under NAME.  Return the 95th percentile."
  (let* ((sorted (sort (copy-sequence values) #'<))
         (n (length sorted))
         (p95 (nth (1- (ceiling (* 0.95 n))) sorted)))
    (message "%-26s n=%4d min=%6.2f median=%6.2f p95=%6.2f max=%6.2f"
             name n (car sorted) (trail-recording-median sorted) p95 (car (last sorted)))
    p95))

(defun trail-recording-width-of (box)
  (- (nth 2 box) (nth 0 box)))

(defun trail-recording-height-of (box)
  (- (nth 3 box) (nth 1 box)))

(defun trail-recording-check-typing (root)
  "Compare each newly typed cell with its final appearance in the recording.
A moving rectangle covering the glyph fails this check."
  (let* ((result (trail-recording-read (expand-file-name "result" root)))
         (stamps (let ((pos 0) stamps)
                   (while (string-match "(\\([0-9.]+\\) " result pos)
                     (push (string-to-number (match-string 1 result)) stamps)
                     (setq pos (match-end 0)))
                   (nreverse stamps)))
         (images nil)
         (delays nil))
    (trail-recording-check (string-search "write about Emacs\n" result) 'result)
    (trail-recording-check (and (= (length stamps) 6)
                                (< 0 (- (nth 1 stamps) (nth 0 stamps)) 0.1))
                           'stamps stamps)
    (trail-recording-frames
     root (lambda (time image)
            (when (< (- (car stamps) 0.05) time (+ (car (last stamps)) 0.3))
              (push (cons time (trail-image-crop image 0 66 620 88)) images))))
    (setq images (nreverse images))
    ;; The faded trail is turquoise over near-neutral text and background.
    ;; Count its translucent pixels too.  A cursor alone covers 11 * 22.
    (trail-recording-check
     (seq-some (lambda (entry)
                 (and (<= (nth 0 stamps) (car entry) (nth 1 stamps))
                      (> (car (trail-image-excess (cdr entry) 1 0 30)) 1000)))
               images)
     "no jump captured")
    (cl-loop
     for t0 in (cdr stamps) for i from 0
     do (let* ((x (* (+ 48 i) 11))
               (glyph (trail-image-crop (cdr (car (last images))) x 0 (+ x 11) 22))
               (visible (car (seq-find
                              (lambda (entry)
                                (and (>= (car entry) t0)
                                     (trail-image-equal
                                      (trail-image-crop (cdr entry) x 0 (+ x 11) 22)
                                      glyph)))
                              images))))
          (trail-recording-check (not (trail-image-uniform-p glyph)) 'blank-glyph i)
          (trail-recording-check visible 'never-visible i)
          (push (* 1000 (- visible t0)) delays)))
    (setq delays (nreverse delays))
    (trail-recording-describe "edit to visible cell (ms)" delays)
    (trail-recording-check (< (apply #'max delays) 50) 'delays delays)))

(defun trail-recording-first-time (pred rows kind)
  "Return the time of the first of ROWS whose cursor box satisfies PRED."
  (let ((row (seq-find (lambda (r) (and (nth 1 r) (funcall pred (nth 1 r)))) rows)))
    (trail-recording-check row 'cursor-never-arrived kind)
    (car row)))

(defconst trail-recording-scroll-kinds
  '(before-scroll forward-scroll backward-scroll scroll-only same-row-scroll
                  end-jump start-jump))

(defun trail-recording-check-motion (root)
  (let* ((output (aref (json-parse-string
                        (trail-recording-read (expand-file-name "outputs.json" root))
                        :object-type 'alist)
                       0))
         (mode (alist-get 'current_mode output))
         (hz (/ (alist-get 'refresh mode) 1000.0))
         (events (vconcat
                  (mapcar (lambda (line)
                            (let ((fields (split-string line)))
                              (append (list (string-to-number (nth 0 fields))
                                            (string-to-number (nth 1 fields))
                                            (intern (nth 2 fields)))
                                      (mapcar #'string-to-number (nthcdr 3 fields)))))
                          (split-string (trail-recording-read
                                         (expand-file-name "events" root))
                                        "\n" t))))
         (requested (cl-map 'vector #'car events))
         (last-requested (aref requested (1- (length requested))))
         (records (make-vector (length events) nil))
         (pages (make-hash-table))
         (times nil)
         ordinary left right wrong (glyph-checks 0)
         (magenta (unibyte-string 255 0 255)))
    (trail-recording-check (and (= (alist-get 'width mode) trail-recording-width)
                                (= (alist-get 'height mode) trail-recording-height)
                                (= (alist-get 'scale output) 1))
                           'output mode)
    (trail-recording-check
     (>= (cl-loop for e across events when (eq (nth 2 e) 'gc) sum (car (last e))) 12)
     'gc)
    (trail-recording-frames
     root
     (lambda (time im)
       (push time times)
       ;; The index of the last event requested at or before TIME.
       (let ((i (1- (or (cl-position-if (lambda (r) (> r time)) requested)
                        (length requested)))))
         (unless (or (< i 0) (> time (+ last-requested 0.21)))
           (let* ((event (aref events i))
                  (kind (nth 2 event))
                  (x (nth 3 event))
                  (dt (* 1000 (- time (aref requested i))))
                  ;; The test uses no saturated reds except the opaque cursor.
                  (box (trail-image-saturated-bbox im 0))
                  diff)
             (when (memq kind trail-recording-scroll-kinds)
               ;; Include the translucent tip.  The page marker is in column
               ;; 84, outside the trail, and changes with the window start.
               (push (cons (trail-image-pixel im 854 2)
                           (cdr (trail-image-excess im 2 1 61)))
                     (gethash i pages)))
             (when (and (= i 0) (> dt 100))
               (setq left im))
             (when (and (= i 1) (> dt 100))
               (setq right im
                     ordinary (trail-image-paste left (trail-image-crop right 8 220 18 242)
                                                 8 220)))
             (when ordinary
               (setq diff (trail-image-diff-bbox im ordinary))
               (when (and (eq kind 'type)
                          (or (not box) (/= (trail-recording-width-of box) 10)
                              (not (equal diff box))))
                 (push (list i kind dt box diff) wrong))
               (when (and (eq kind 'horizontal) box (> (trail-recording-width-of box) 100))
                 ;; The destination must be bit-identical to the stock glyph.
                 ;; Every covered character behind it must be completely hidden.
                 (let ((expected (if (= x 8) left right)))
                   (trail-recording-check
                    (trail-image-equal (trail-image-crop im x 220 (+ x 10) 242)
                                       (trail-image-crop expected x 220 (+ x 10) 242))
                    'destination-glyph i dt)
                   (trail-recording-check
                    (trail-image-uniform-p
                     (trail-image-crop im (+ (nth 0 box) 10) 220 (- (nth 2 box) 10) 242)
                     magenta)
                    'covered-glyphs i dt)
                   (setq glyph-checks (1+ glyph-checks))))
               (when (and (memq kind '(horizontal stalled gc return redisplay)) (> dt 550))
                 (unless (trail-image-equal im (if (= x 8) left right))
                   (push (list i kind dt box diff) wrong))))
             (push (list dt box diff) (aref records i)))))))
    (setq times (nreverse times))
    (dotimes (i (length records))
      (aset records i (nreverse (aref records i))))
    (let ((intervals (cl-loop for (a b) on times while b collect (* 1000 (- b a)))))
      (message "%g Hz output, %.2f Hz median capture rate"
               hz (/ 1000 (trail-recording-median intervals)))
      (trail-recording-describe "capture intervals (ms)" intervals)
      (trail-recording-check (<= (trail-recording-median intervals) (+ (/ 1000 hz) 0.5))
                             'capture-rate))
    (let (baseline enabled cadence short)
      (dotimes (i (length events))
        (pcase-let* ((event (aref events i))
                     (`(,_ ,_ ,kind ,x ,y ,w ,h . ,_) event)
                     (rows (aref records i)))
          (trail-recording-check rows 'no-frames event)
          (when (eq kind 'baseline)
            (push (trail-recording-first-time
                   (lambda (box) (= (car box) x)) rows kind)
                  baseline))
          (when (memq kind '(horizontal gc redisplay stalled return async))
            (trail-recording-check (and (= w 10) (= h 22)) 'cell event)
            (let ((full (cl-loop for (dt box) in rows
                                 when (and box (> (trail-recording-width-of box) 300))
                                 collect dt))
                  (changed nil) (last nil))
              (trail-recording-check full 'no-trail event)
              (unless (eq kind 'async)
                (push (car full) enabled))
              ;; A native target alone before stretch would flash visibly.
              (cl-loop for (dt box) in rows
                       when (and (< dt (car full)) box (= (nth 0 box) x)
                                 (= (nth 2 box) (+ x w)))
                       do (push (list 'flash i dt) wrong))
              (cl-loop for (dt box) in rows
                       when (and (<= (car full) dt) (< dt 230) (not (equal box last)))
                       do (push dt changed) (setq last box))
              (setq changed (nreverse changed))
              (setq cadence (nconc (nreverse (cl-loop for (a b) on changed while b
                                                      collect (- b a)))
                                   cadence))
              (trail-recording-check (>= (length changed) (* 0.14 hz)) kind changed)))
          (when (eq kind 'type)
            (push (trail-recording-first-time
                   (lambda (box) (> (car box) (- x w))) rows kind)
                  short))
          (pcase kind
            ('diagonal
             (trail-recording-check
              (seq-some (lambda (r) (let ((d (nth 2 r)))
                                      (and d (> (trail-recording-width-of d) 90)
                                           (> (trail-recording-height-of d) 100))))
                        rows)
              kind))
            ('vertical
             (trail-recording-check
              (seq-some (lambda (r) (let ((b (nth 1 r)))
                                      (and b (> (trail-recording-height-of b) 400)
                                           (= (trail-recording-width-of b) 10))))
                        rows)
              kind))
            ('bar-move
             (trail-recording-check
              (seq-some (lambda (r) (let ((b (nth 1 r)))
                                      (and b (> (trail-recording-width-of b) 350))))
                        rows)
              kind)
             (trail-recording-check (equal (nth 1 (car (last rows))) '(408 0 410 22)) kind))
            ('hbar-move
             (trail-recording-check
              (seq-some (lambda (r) (let ((b (nth 1 r)))
                                      (and b (> (trail-recording-width-of b) 300)
                                           (= (trail-recording-height-of b) 3))))
                        rows)
              kind)
             (trail-recording-check (equal (nth 1 (car (last rows))) '(8 19 17 22)) kind))
            ('retarget
             (trail-recording-check
              (seq-some (lambda (r) (let ((b (nth 1 r)))
                                      (and b (= (nth 2 b) 818) (< (nth 0 b) 408))))
                        rows)
              kind))
            ('reversed
             (trail-recording-check
              (seq-some (lambda (r) (let ((b (nth 1 r)))
                                      (and b (= (nth 0 b) 8) (> (nth 2 b) 350))))
                        rows)
              kind))
            ((or 'scroll 'disable)
             (trail-recording-check (equal (seq-take (nth 1 (car (last rows))) 2)
                                           (list x y))
                                    kind)))
          (when (and (gethash i pages) (not (eq kind 'before-scroll)))
            (let* ((old (car (gethash (1- i) pages)))
                   (old-page (car old))
                   (old-cursor (cdr old))
                   (samples (reverse (gethash i pages)))
                   (page (car (car (last samples))))
                   (cursor (cdr (car (last samples))))
                   (current (mapcar #'cdr (seq-filter (lambda (s) (equal (car s) page))
                                                      samples))))
              ;; The block excludes the test's single pixel of line spacing.
              (trail-recording-check (and (not (equal page old-page))
                                          (equal cursor (list x y (+ x w) (+ y h -1))))
                                     kind 'page cursor)
              ;; A cursor from the next page must never appear over old text.
              (trail-recording-check
               (seq-every-p (lambda (s) (equal (cdr s) old-cursor))
                            (seq-filter (lambda (s) (equal (car s) old-page)) samples))
               kind 'old-page)
              (if (eq kind 'scroll-only)
                  (trail-recording-check (seq-every-p (lambda (b) (equal b cursor)) current)
                                         kind)
                ;; The visible text moves in the opposite direction from
                ;; point on the two short jumps.  Test the actual pixels.
                (let ((edge (if (memq kind '(forward-scroll same-row-scroll end-jump)) 3 1)))
                  (trail-recording-check
                   (seq-every-p (lambda (b) (and b (= (nth edge b) (nth edge cursor))))
                                current)
                   kind current)
                  (trail-recording-check
                   (seq-some (lambda (b) (> (trail-recording-height-of b) (* 2 h))) current)
                   kind current)))))
          (message "%-15s %3d frames   end %S" kind (length rows) (nth 1 (car (last rows))))))
      (trail-recording-describe "native onset (ms)" (nreverse baseline))
      (trail-recording-describe "animated onset (ms)" (nreverse enabled))
      (trail-recording-describe "short translation (ms)" (nreverse short))
      (let ((p95 (trail-recording-describe "changed frames (ms)" cadence)))
        (message "Intervals > 1.5 periods: %d"
                 (seq-count (lambda (v) (> v (/ 1500 hz))) cadence))
        (trail-recording-check (<= p95 (+ (trail-recording-median cadence) (/ 1000 hz)))
                               'cadence)))
    (message "Exact target and opaque color checks: %d" glyph-checks)
    (trail-recording-check (> glyph-checks 0) 'glyph-checks)
    (when wrong
      (error "Wrong frames: %S" (seq-take (nreverse wrong) 12)))))

(defun trail-recording-main ()
  (let ((root (pop command-line-args-left)))
    (unless (and root (file-directory-p root) (null command-line-args-left))
      (error "Pass the directory written by harness/record.sh"))
    (condition-case err
        (if (file-exists-p (expand-file-name "result" root))
            (trail-recording-check-typing root)
          (trail-recording-check-motion root))
      (error
       (message "FAIL: %s" (error-message-string err))
       (kill-emacs 1)))))

(when noninteractive
  (trail-recording-main)
  (kill-emacs 0))

;;; check-recording.el ends here
