;;; trail-pixels.el --- RGB24 images for the headless display checks -*- lexical-binding: t; -*-

;; An image is a unibyte string of packed RGB24 rows.  Comparisons run row
;; by row through C primitives; only differing rows are scanned in Lisp.
;; Bounding boxes follow the usual (LEFT TOP RIGHT BOTTOM) convention with
;; exclusive right and bottom edges, or nil when no pixel matches.

;;; Code:

(require 'cl-lib)

(cl-defstruct (trail-image (:constructor trail-image-create (width height data))
                           (:copier nil))
  width height data)

(defun trail-image-from-ppm (ppm)
  "Return the image in binary PPM, a unibyte string as `grim -t ppm' writes it."
  (unless (string-match "\\`P6[ \t\n]+\\([0-9]+\\)[ \t\n]+\\([0-9]+\\)[ \t\n]+255[ \t\n]"
                        ppm)
    (error "Not an 8-bit binary PPM image"))
  (let ((w (string-to-number (match-string 1 ppm)))
        (h (string-to-number (match-string 2 ppm)))
        (start (match-end 0)))
    (unless (= (- (length ppm) start) (* 3 w h))
      (error "Truncated PPM image"))
    (trail-image-create w h (substring ppm start))))

(defun trail-image-crop (img left top right bottom)
  (let* ((w (trail-image-width img))
         (data (trail-image-data img))
         (rows (if (and (= left 0) (= right w))
                   (list (substring data (* 3 w top) (* 3 w bottom)))
                 (cl-loop for y from top below bottom
                          collect (substring data (* 3 (+ (* y w) left))
                                             (* 3 (+ (* y w) right)))))))
    (trail-image-create (- right left) (- bottom top) (apply #'concat rows))))

(defun trail-image-paste (img patch left top)
  "Return a copy of IMG with PATCH placed at LEFT, TOP."
  (let ((data (copy-sequence (trail-image-data img)))
        (w (trail-image-width img))
        (pw (trail-image-width patch))
        (pdata (trail-image-data patch)))
    (dotimes (y (trail-image-height patch))
      (store-substring data (* 3 (+ (* (+ top y) w) left))
                       (substring pdata (* 3 y pw) (* 3 (1+ y) pw))))
    (trail-image-create w (trail-image-height img) data)))

(defun trail-image-equal (a b)
  (and (= (trail-image-width a) (trail-image-width b))
       (string= (trail-image-data a) (trail-image-data b))))

(defun trail-image-pixel (img x y)
  "Return the pixel of IMG at X, Y as a three-byte string."
  (let ((i (* 3 (+ (* y (trail-image-width img)) x))))
    (substring (trail-image-data img) i (+ i 3))))

(defun trail-image-uniform-p (img &optional pixel)
  "Return non-nil if every pixel of IMG equals PIXEL, by default its first one."
  (let ((data (trail-image-data img)))
    (or (string-empty-p data)
        (let ((pixel (or pixel (substring data 0 3))))
          (string= data (apply #'concat (make-list (/ (length data) 3) pixel)))))))

(defun trail-image--row-diff (a b start end)
  "Return the first and last differing byte offsets between START and END.
The offsets are relative to START.  Return nil for identical rows."
  (let ((first (compare-strings a start end b start end)))
    (unless (eq first t)
      ;; Find the shortest equal suffix: it begins after the last mismatch.
      (let ((lo (1- (abs first))) (hi (- end start)))
        (let ((mismatch lo))
          (while (< (1+ lo) hi)
            (let ((mid (/ (+ lo hi) 2)))
              (if (eq t (compare-strings a (+ start mid) end b (+ start mid) end))
                  (setq hi mid)
                (setq lo mid))))
          (cons mismatch lo))))))

(defun trail-image--diff-rows (a b fn)
  "Call FN with Y, first and last byte offsets for each differing row."
  (let* ((stride (* 3 (trail-image-width a)))
         (da (trail-image-data a))
         (db (trail-image-data b)))
    (unless (and (= (trail-image-width a) (trail-image-width b))
                 (= (trail-image-height a) (trail-image-height b)))
      (error "Images differ in size"))
    (dotimes (y (trail-image-height a))
      (let* ((start (* y stride))
             (range (trail-image--row-diff da db start (+ start stride))))
        (when range
          (funcall fn y (car range) (cdr range)))))))

(defun trail-image-diff-bbox (a b)
  "Return the bounding box of all pixels that differ between A and B."
  (let (box)
    (trail-image--diff-rows
     a b (lambda (y first last)
           (let ((left (/ first 3)) (right (1+ (/ last 3))))
             (setq box (if box
                           (list (min left (nth 0 box)) (nth 1 box)
                                 (max right (nth 2 box)) (1+ y))
                         (list left y right (1+ y)))))))
    box))

(defun trail-image-diff-count (a b)
  "Return the number of pixels that differ between A and B."
  (let ((da (trail-image-data a))
        (db (trail-image-data b))
        (stride (* 3 (trail-image-width a)))
        (count 0))
    (trail-image--diff-rows
     a b (lambda (y first last)
           (let ((i (+ (* y stride) (* 3 (/ first 3))))
                 (end (+ (* y stride) last 1)))
             (while (< i end)
               (unless (and (eq (aref da i) (aref db i))
                            (eq (aref da (+ i 1)) (aref db (+ i 1)))
                            (eq (aref da (+ i 2)) (aref db (+ i 2))))
                 (setq count (1+ count)))
               (setq i (+ i 3))))))
    count))

(defun trail-image--extend (box x y)
  (if box
      (progn
        (setcar box (min x (car box)))
        (setcar (nthcdr 2 box) (max (1+ x) (nth 2 box)))
        (setcar (nthcdr 3 box) (1+ y))
        box)
    (list x y (1+ x) (1+ y))))

(defun trail-image-saturated-bbox (img channel)
  "Return the bounding box of pixels whose CHANNEL (0 red, 1 green, 2 blue) is 255."
  (let ((data (trail-image-data img))
        (w (trail-image-width img))
        (pos 0) box)
    (while (setq pos (string-search "\377" data pos))
      (when (= (% pos 3) channel)
        (let ((p (/ pos 3)))
          (setq box (trail-image--extend box (% p w) (/ p w)))))
      (setq pos (1+ pos)))
    box))

(defun trail-image-excess (img channel other threshold)
  "Find pixels whose CHANNEL exceeds the OTHER channel by at least THRESHOLD.
Return (COUNT . BOUNDING-BOX)."
  (let* ((data (trail-image-data img))
         (w (trail-image-width img))
         (n (length data))
         (i 0) (count 0) box)
    (while (< i n)
      (when (>= (- (aref data (+ i channel)) (aref data (+ i other))) threshold)
        (setq count (1+ count))
        (let ((p (/ i 3)))
          (setq box (trail-image--extend box (% p w) (/ p w)))))
      (setq i (+ i 3)))
    (cons count box)))

(provide 'trail-pixels)

;;; trail-pixels.el ends here
