;;; preview.el --- Replay a cursor sequence in a disposable Emacs -*- lexical-binding: t; -*-
;; Run with emacs -Q -L . -l trail -l harness/preview.el
(require 'trail)
(menu-bar-mode -1)
(tool-bar-mode -1)
(scroll-bar-mode -1)
(blink-cursor-mode -1)
(load-theme 'modus-vivendi t)
(set-face-attribute 'default nil :height 150 :background "#090909" :foreground "#dddddd")
(run-with-timer 0.4 nil (lambda () (set-cursor-color "#ffffff")))
(switch-to-buffer (generate-new-buffer "*trail-preview*"))
(emacs-lisp-mode)
(setq-local mode-line-format nil)
(setq inhibit-startup-echo-area-message user-login-name)
(insert "
    ;; Jump to a heading and remember where we started.

    (defun next-heading ()
      (interactive)
      (let ((origin (point)))
        (if (re-search-forward \"^\\\\*+ \" nil t)
            (progn
              (beginning-of-line)
              (push-mark origin))
          (goto-char origin)
          (message \"No more headings\"))))

    (defun remember-place ()
      (interactive)
      (push-mark (point) t))

    (global-set-key (kbd \"C-c n\") #'next-heading)
")
(font-lock-ensure)
(setq-local cursor-type (quote box))
(dolist (face (quote (font-lock-keyword-face font-lock-function-name-face font-lock-builtin-face)))
  (set-face-foreground face "#ffffff"))
(set-face-foreground (quote font-lock-comment-face) "#888888")
(set-face-foreground (quote font-lock-string-face) "#bcbcbc")
(defun trail-preview-goto (row col)
  (goto-char (point-min))
  (forward-line (1- row))
  (move-to-column col))
(trail-preview-goto 4 5)
(trail-mode 1)
(defun trail-preview-run (steps)
  (when steps
    (pcase-let ((`((,delay ,row ,col) . ,more) steps))
      (run-with-timer delay nil
                      (lambda ()
                        (trail-preview-goto row col)
                        ;; Match the post-command hook for this scripted move.
                        (trail--command)
                        (trail-preview-run more))))))
(trail-preview-run
 '((1.4 4 24) (0.50 8 12) (0.54 12 35) (0.53 7 12)
   (0.42 7 38) (0.09 10 15) (0.55 16 15) (0.46 18 37)
   (0.45 18 38) (0.11 18 39) (0.11 18 40) (0.11 18 41)
   (0.45 6 13) (0.56 2 43) (0.62 4 5)))
