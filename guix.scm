;; Build with guix build -f guix.scm, or load from Guix Home.
(use-modules (guix packages)
             (guix gexp)
             (guix utils)
             (guix build-system gnu)
             ((guix licenses) #:prefix license:)
             (gnu packages emacs)
             (gnu packages gtk)
             (gnu packages freedesktop)
             (gnu packages pkg-config))

(define root (current-source-directory))
(define (trail-source? file stat)
  (let ((path (substring file (+ 1 (string-length root)))))
    (or (member path '("Makefile" "COPYING" "trail.el" "trail-native.c"
                       "harness" "harness/region.c"
                       "prototype" "prototype/trail"
                       "prototype/trail/LICENSE.neovide"
                       "prototype/trail/trail_anim.c"
                       "prototype/trail/trail_anim.h"
                       "prototype/trail/oracle_check.c"
                       "research" "research/reference" "research/reference/sim"
                       "research/reference/sim/oracle"))
        (and (string-prefix? "research/reference/sim/oracle/" path)
             (string-suffix? ".csv" path)))))

(package
  (name "emacs-trail")
  (version "0.1")
  (source (local-file root "trail-source" #:recursive? #t #:select? trail-source?))
  (build-system gnu-build-system)
  (native-inputs (list pkg-config emacs-next-pgtk))
  (inputs (list gtk+ wayland cairo))
  (arguments
   (list
    #:parallel-build? #f
    #:phases
    #~(modify-phases %standard-phases
        (delete 'configure)
        (add-before 'build 'setup
          (lambda args (setenv "HOME" (getcwd))))
        (replace 'install
          (lambda args
            (let ((lisp (string-append #$output "/share/emacs/site-lisp"))
                  (doc (string-append #$output "/share/doc/emacs-trail")))
              (for-each (lambda (file) (install-file file lisp))
                        '("trail.el" "trail.elc" "trail-native.so"))
              (install-file "prototype/trail/LICENSE.neovide" doc)))))))
  (home-page "https://github.com/9s-l-s9/trailing-cursor-emacs")
  (synopsis "Animated cursor trails for PGTK Emacs on Wayland")
  (description "Trail draws cursor motion on a transparent Wayland surface
and leaves editing and cursor placement to Emacs.")
  (license license:gpl3+))
