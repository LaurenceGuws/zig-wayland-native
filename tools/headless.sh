#!/usr/bin/env bash
# SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
# SPDX-License-Identifier: MIT

# Runs the examples against a headless weston, so that they meet a real
# compositor without a display: `globals` must list what weston advertises,
# and `window --frames 10` must get a toplevel configured and ten frames
# presented, paced by frame callbacks and drawn into buffers the compositor
# has released, without a protocol error.
#
# Then, where the machine allows it -- /dev/udmabuf readable and writable, and
# a render node for weston's GL renderer -- `dmabuf --frames 10` does the same
# with dma-bufs. Where it does not, as on a runner with no GPU, that stage says
# so and is skipped rather than failed.
#
# Expects `zig build` to have run, and weston on PATH, which the devshell
# provides.

set -euo pipefail

runtime_dir=$(mktemp -d)
trap 'kill "$weston" 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "$runtime_dir"' EXIT
export XDG_RUNTIME_DIR=$runtime_dir
export WAYLAND_DISPLAY=wayland-headless

weston --backend=headless --renderer=pixman --shell=kiosk --idle-time=0 \
  --socket="$WAYLAND_DISPLAY" --log="$runtime_dir/weston.log" &
weston=$!

for _ in $(seq 100); do
  [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ] && break
  sleep 0.1
done

./zig-out/bin/globals | tee "$runtime_dir/globals.txt"
grep -q ' wl_compositor ' "$runtime_dir/globals.txt"
grep -q ' xdg_wm_base ' "$runtime_dir/globals.txt"
timeout 30 ./zig-out/bin/window --frames 10

kill "$weston"
wait "$weston" 2>/dev/null || true

if ! [ -r /dev/udmabuf ] || ! [ -w /dev/udmabuf ]; then
  echo "skipping the dma-buf stage: /dev/udmabuf is not readable and writable here"
  exit 0
fi
if ! ls /dev/dri/renderD* >/dev/null 2>&1; then
  echo "skipping the dma-buf stage: there is no render node for weston's GL renderer"
  exit 0
fi

export WAYLAND_DISPLAY=wayland-headless-gl
weston --backend=headless --renderer=gl --shell=kiosk --idle-time=0 \
  --socket="$WAYLAND_DISPLAY" --log="$runtime_dir/weston-gl.log" &
weston=$!
for _ in $(seq 100); do
  [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ] && break
  sleep 0.1
done
if ! ./zig-out/bin/globals | grep -q ' zwp_linux_dmabuf_v1 '; then
  echo "skipping the dma-buf stage: weston's GL renderer did not start here"
  exit 0
fi
timeout 30 ./zig-out/bin/dmabuf --frames 10
