;;; keys.el --- Exercise the regular command loop in a private frame -*- lexical-binding: t; -*-
(require 'trail)
(blink-cursor-mode -1)
(switch-to-buffer (generate-new-buffer "*trail-keys*"))
(defvar trail-test-keys nil)
(defun trail-test-record-key ()
  (when (memq this-command '(self-insert-command move-beginning-of-line move-end-of-line))
    (push (list this-command (point) trail--last) trail-test-keys)))
(add-hook 'post-command-hook #'trail-test-record-key 99)
(trail-mode 1)
(run-with-timer
 0.4 nil (lambda ()
           (when trail--frame
             (write-region "" nil (expand-file-name "ready" (getenv "TRAIL_TEST")) nil 'silent))))
(run-with-timer
 4.0 nil (lambda ()
           (with-temp-file (expand-file-name "keys" (getenv "TRAIL_TEST"))
             (dolist (entry (nreverse trail-test-keys)) (insert (format "%S\n" entry))))
           (kill-emacs)))
