#!/usr/bin/env bash
# Lossless playback on a private compositor. No input or captures on the desktop.
set -euo pipefail
cd "$(dirname "$0")/.."
dest=${1:?Pass an output directory}
mkdir -p "$dest"
export TRAIL_TEST="$(realpath "$dest")"
driver=${2:-harness/verify.el}
refresh=${3:-60}
runtime=$(mktemp -d)
export XDG_RUNTIME_DIR="$runtime"
unset WAYLAND_DISPLAY WAYLAND_SOCKET SWAYSOCK DISPLAY
export GDK_BACKEND=wayland
pids=()
cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  wait || true
  rm -f "$runtime/clock-offset"
  rmdir "$runtime" 2>/dev/null || true
}
trap cleanup EXIT
${CC:-gcc} -O2 -o "$runtime/clock-offset" harness/clock-offset.c
cat > "$TRAIL_TEST/config" <<END
xwayland disable
default_border none
output * mode 900x504@${refresh}Hz
END
WLR_BACKENDS=headless WLR_RENDERER=pixman sway -c "$TRAIL_TEST/config" >"$TRAIL_TEST/sway.log" 2>&1 &
pids+=("$!")
for _ in {1..100}; do
  [[ -S "$runtime/wayland-1" ]] && break
  sleep .05
done
[[ -S "$runtime/wayland-1" ]]
export WAYLAND_DISPLAY=wayland-1
export SWAYSOCK=$(echo "$runtime"/sway-ipc.*.sock)
swaymsg -rt get_outputs >"$TRAIL_TEST/outputs.json"
wtype -s 31000 &
pids+=("$!")
extra=()
if [[ $driver == harness/preview.el ]]; then
  extra+=(--eval "(run-with-timer 9 nil #'kill-emacs)")
elif [[ $driver == harness/compare.el ]]; then
  extra+=(--eval "(run-with-timer 12.4 nil #'kill-emacs)")
fi
timeout 30 emacs -Q -L . -l trail -l "$driver" "${extra[@]}" >"$TRAIL_TEST/test.log" 2>&1 &
editor=$!
pids+=("$editor")
sleep .4
"$runtime/clock-offset" >"$TRAIL_TEST/offset"
WAYLAND_DEBUG=client wf-recorder -y -D -c libx264rgb -p threads=1 -p preset=ultrafast \
  -p crf=0 -f "$TRAIL_TEST/raw.mkv" >"$TRAIL_TEST/wf.log" 2>&1 &
recorder=$!
pids+=("$recorder")
if [[ $driver == harness/typing.el ]]; then
  while [[ ! -e "$TRAIL_TEST/ready" ]]; do
    kill -0 "$editor" || exit 1
    sleep .01
  done
  sleep .6
  wtype -k End -s 35 -d 70 "Emacs"
fi
wait "$editor"
pids=("${pids[0]}" "${pids[1]}" "$recorder")
kill -INT "$recorder"
wait "$recorder"
pids=("${pids[0]}" "${pids[1]}")
