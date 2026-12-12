;; Developer tools for building Trail and running the headless Wayland tests.
(add-to-load-path (string-append (dirname (current-filename)) "/guix-channel"))
(use-modules (gnu packages)
             (guix profiles)
             (trail packages))

(concatenate-manifests
 (list (package->development-manifest emacs-trail)
       (specifications->manifest
        '("sway" "grim" "wtype" "python" "python-pillow" "font-dejavu"))))
