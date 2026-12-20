MODEL = prototype/trail
CC = gcc
CFLAGS ?= -O2 -g
EMACS_INCLUDE ?= $(dir $(realpath $(shell command -v emacs)))../include
PKGS = gtk+-3.0 wayland-client cairo

NATIVE_DEPS = trail-native.c $(MODEL)/trail_anim.c $(MODEL)/trail_anim.h
trail-native.so: $(NATIVE_DEPS)
	$(CC) $(CFLAGS) -Wall -std=gnu11 -shared -fPIC -pthread -I$(MODEL) -I$(EMACS_INCLUDE) \
	  $$(pkg-config --cflags $(PKGS)) -o $@ $(filter %.c,$^) $$(pkg-config --libs $(PKGS)) -lm

.PHONY: check check-model clean
check-model:
	$(CC) $(CFLAGS) -Wall -o .trail-check $(MODEL)/oracle_check.c $(MODEL)/trail_anim.c -lm
	@set -e; dir=$$(mktemp -d); trap 'rm -rf "$$dir"' EXIT; \
	  ./.trail-check "$$dir"; \
	  emacs -Q --script research/reference/sim/neovide-trail.el --self-test --csv "$$dir/el" >/dev/null; \
	  for f in research/reference/sim/oracle/*.csv; do \
	    tr -d '\r' < "$$f" | diff -u - "$$dir/$${f##*/}"; \
	    tr -d '\r' < "$$f" | diff -u - "$$dir/el/$${f##*/}"; done

.PHONY: check-region
check-region: harness/region.c $(NATIVE_DEPS)
	$(CC) $(CFLAGS) -Wall -std=gnu11 -pthread -I$(MODEL) -I$(EMACS_INCLUDE) \
	  $$(pkg-config --cflags $(PKGS)) -o .trail-region harness/region.c $(MODEL)/trail_anim.c $$(pkg-config --libs $(PKGS)) -lm
	./.trail-region

check: trail-native.so check-model check-region
	emacs -Q --batch -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile trail.el

.PHONY: preview check-gui
preview: trail-native.so
	emacs -Q -L . -l trail.el -l harness/preview.el

HARNESS_ELC = harness/trail-pixels.elc harness/check-gui.elc harness/check-recording.elc
HARNESS = emacs -Q --batch -L harness --eval '(setq load-prefer-newer t)'
harness/%.elc: harness/%.el harness/trail-pixels.el
	$(HARNESS) --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile $<

check-gui: check $(HARNESS_ELC)
	$(HARNESS) -l check-gui

.PHONY: check-recording
check-recording: trail-native.so $(HARNESS_ELC)
	@set -e; dir=$$(mktemp -d); trap 'rm -rf "$$dir"' EXIT; \
	  harness/record.sh "$$dir/motion"; $(HARNESS) -l check-recording "$$dir/motion"; \
	  harness/record.sh "$$dir/typing" harness/typing.el; $(HARNESS) -l check-recording "$$dir/typing"

clean:
	rm -f .trail-check .trail-region trail.elc trail-native.so $(HARNESS_ELC)

.PHONY: dist
dist: check
	tar -czf trail-0.1.tar.gz --transform='s,^,trail-0.1/,' \
	  Makefile guix.scm manifest.scm .guix-channel guix-channel/trail/packages.scm \
	  COPYING README.md trail.el trail-native.c demo/preview.gif demo/preview.mp4 demo/fade.mp4 demo/fade.gif \
	  $(addprefix $(MODEL)/,trail_anim.c trail_anim.h oracle_check.c LICENSE.neovide) \
	  $(addprefix harness/,region.c clock-offset.c compare.el preview.el typing.el keys.el lifecycle.el \
	    smoke.el verify.el trail-pixels.el check-gui.el check-recording.el record.sh) \
	  research/reference/specification.md research/reference/sim/neovide-trail.el \
	  research/reference/sim/oracle/*.csv
