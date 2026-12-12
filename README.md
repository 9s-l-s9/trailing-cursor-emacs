# trail-mode

Kitty-style cursor trails for Emacs 31 on Linux with PGTK and Wayland.
The cursor jumps immediately. Typing clears the trail.

![White block cursor moving through Emacs Lisp](demo/preview.gif)

[Watch at 60 fps](demo/preview.mp4) · [Solid vs. faded at quarter speed](demo/fade.mp4)

## Try it

With GCC, Make, pkg-config, Emacs module headers, GTK 3, Cairo and Wayland development files installed, run

```sh
make
emacs -Q -L . -l trail -l harness/preview.el
```

On Guix, `guix build -f guix.scm` builds and tests the package with
`emacs-next-pgtk`.

## Enable

```elisp
(add-to-list 'load-path "~/Projects/trailing-cursor-emacs") ; omit on Guix Home installs
(require 'trail)
(trail-mode 1)
```

Toggle with `M-x trail-mode`. The Kitty tail fades by default (`trail-fade`
is 0.85). Set `(setq trail-fade 0)` for a solid trail or `(setq trail-fade 1)`
for a transparent tip. For spring motion, set `trail-style` to `'neovide`.

GPL-3.0-or-later · [Neovide attribution](prototype/trail/LICENSE.neovide)
