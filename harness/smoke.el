;;; smoke.el --- Check the live Wayland layer in a test frame -*- lexical-binding: t; -*-
(require 'trail)
(blink-cursor-mode -1)
(set-frame-parameter nil 'internal-border-width 24)
(switch-to-buffer (generate-new-buffer "*trail-smoke*"))
(setq-local header-line-format "Header")
(set-cursor-color "#ffbf55")
(insert "   (message \"Check the jump through a blocked main thread\")")
(goto-char 4)

(defun trail-smoke-mark (name)
  (write-region "" nil (expand-file-name name (getenv "TRAIL_TEST")) nil 'silent))

(run-with-timer 0.35 nil (lambda () (trail-mode 1)))
(run-with-timer
 0.95 nil
 (lambda ()
   (unless (and trail--frame trail--last) (kill-emacs 2))
   (trail-smoke-mark "start")
   (run-with-timer
    0.3 nil
    (lambda ()
      (goto-char 45)
      (trail--command)
      (trail-smoke-mark "jump")
      ;; Rendering should continue while Lisp cannot run any timers.
      (let ((end (+ (float-time) 0.8)))
        (while (< (float-time) end)))
      (goto-char 4)
      (trail--command)
      (run-with-timer
       0.06 nil
       (lambda ()
         (trail-mode -1)
         (trail-smoke-mark "off")
         (run-with-timer 0.6 nil #'kill-emacs)))))))
