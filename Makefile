MODEL = prototype/trail
CC = gcc
CFLAGS ?= -O2 -g
EMACS_INCLUDE ?= $(dir $(realpath $(shell command -v emacs)))../include
PKGS = gtk+-3.0 wayland-client cairo

trail-native.so: trail-native.c $(MODEL)/trail_anim.c $(MODEL)/trail_anim.h
	$(CC) $(CFLAGS) -Wall -std=gnu11 -shared -fPIC -pthread -I$(MODEL) -I$(EMACS_INCLUDE) \
	  $$(pkg-config --cflags $(PKGS)) -o $@ $(filter %.c,$^) $$(pkg-config --libs $(PKGS)) -lm

.PHONY: check check-model clean
check-model:
	$(CC) $(CFLAGS) -Wall -o .trail-check $(MODEL)/oracle_check.c $(MODEL)/trail_anim.c -lm
	@set -e; dir=$$(mktemp -d); trap 'rm -rf "$$dir"' EXIT; \
	  ./.trail-check "$$dir"; for f in research/reference/sim/oracle/*.csv; do \
	    tr -d '\r' < "$$f" | diff -u - "$$dir/$${f##*/}"; done
check: trail-native.so check-model
	emacs -Q --batch -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile trail.el

clean:
	rm -f .trail-check trail.elc trail-native.so

.PHONY: dist
dist: check
	tar -czf trail-0.1.tar.gz --transform='s,^,trail-0.1/,' \
	  Makefile guix.scm COPYING README.md trail.el trail-native.c demo/preview.gif demo/preview.mp4 \
	  $(addprefix $(MODEL)/,trail_anim.c trail_anim.h oracle_check.c LICENSE.neovide) \
	  $(addprefix harness/,compare.el preview.el typing.el keys.el lifecycle.el smoke.el smoke.py verify.el verify.py record.sh) \
	  research/reference/specification.md research/reference/sim/neovide_trail.py \
	  research/reference/sim/oracle/*.csv
