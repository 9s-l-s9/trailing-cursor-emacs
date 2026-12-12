;; Use the same package for local builds, development shells and the channel.
(add-to-load-path (string-append (dirname (current-filename)) "/guix-channel"))
(use-modules (trail packages))
emacs-trail
