;;; SPDX-License-Identifier: GPL-3.0-or-later
(define-module (trail packages)
  #:use-module (guix packages)
  #:use-module (guix gexp)
  #:use-module (guix build-system gnu)
  #:use-module ((guix licenses) #:prefix license:)
  #:use-module (gnu packages emacs)
  #:use-module (gnu packages gtk)
  #:use-module (gnu packages freedesktop)
  #:use-module (gnu packages pkg-config))

;; Guix keeps the whole channel checkout in the store. Use its own sources
;; so a channel pin selects the matching Lisp and native module together.
(define root
  (let ((file (search-path %load-path "trail/packages.scm")))
    (dirname (dirname (dirname (canonicalize-path file))))))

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

(define-public emacs-trail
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
          (add-after 'check 'load-module
            (lambda* (#:key tests? #:allow-other-keys)
              (when tests?
                (invoke "emacs" "-Q" "--batch" "-L" "." "-l" "trail"
                        "--eval" "(progn (trail-mode 1) (trail-mode -1))"))))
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
    (license license:gpl3+)))
