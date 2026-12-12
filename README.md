# trail-mode

Kitty-style cursor trails for Emacs 31 on Linux with PGTK and Wayland.
The cursor jumps immediately. Typing clears the trail.

![White block cursor moving through Emacs Lisp](demo/preview.gif)

[Watch at 60 fps](demo/preview.mp4) · [Solid vs. faded at quarter speed](demo/fade.mp4)

## Getting started

Use Emacs 31 with PGTK, native modules and a Wayland session. On Guix,
try Trail in a fresh Emacs without changing your profile.

```sh
git clone https://github.com/9s-l-s9/trailing-cursor-emacs.git
cd trailing-cursor-emacs
guix shell -f guix.scm emacs-next-pgtk -- emacs -Q -l trail -l harness/preview.el
```

Install from the checkout with `guix package -f guix.scm`, or use the
[Guix channel](#guix-channel) for updates. Add this to your Emacs init file.

```elisp
(require 'trail)
(trail-mode 1)
```

Toggle with `M-x trail-mode`. Set `trail-fade` to 0 for a solid trail or 1
for a transparent tip (default 0.85). Set `trail-style` to `'neovide` for
spring motion.

## Guix channel

Add this channel to `~/.config/guix/channels.scm`. If you already have
custom channels, keep them in the list too.

```scheme
(cons (channel
       (name 'trail)
       (url "https://github.com/9s-l-s9/trailing-cursor-emacs.git")
       (branch "main"))
      %default-channels)
```

Run `guix pull`, then `guix install emacs-trail`. For Guix Home, import
`(trail packages)` and add `emacs-trail` to your package list.
Trail builds against `emacs-next-pgtk` from your Guix revision.

## Development

```sh
guix shell -m manifest.scm
make preview     # Run from the working tree
make check       # Motion, rendering and Lisp checks
make check-gui   # Also test input and scaling in a private headless Sway
```

For build tools alone, use `guix shell -D -f guix.scm`. Without Guix,
install GCC, Make, pkg-config, Emacs module headers and development files for
GTK 3, Cairo and Wayland. Run `make` and add the checkout to your Emacs
`load-path` before requiring Trail.

GPL-3.0-or-later · [Neovide attribution](prototype/trail/LICENSE.neovide)
