#!/bin/bash
# Builds msm_drv_video.so (VA-API over the V4L2 video decoder) and the
# libgbm.so.1 NV12 shim in a Debian bookworm container (glibc 2.36), so the
# same binaries load on the host and inside Flatpak runtimes.
#   OUT=<dir> ./build.sh        (default: ./out)
#
# Fork adaptation of Zaviya's build.sh (two deltas, both forced by this
# port's build host, both documented in
# docs/superpowers/plans/2026-12-15-alioth-video-decode.md):
#   1. container runtime: podman first, docker fallback -- the same rule
#      build-alioth-kernel.sh uses; Zaviya hardcodes docker.
#   2. the device is aarch64 and this port is built on x86_64 hosts, so the
#      container is always --platform linux/arm64 unless the host itself is
#      aarch64. Zaviya's script builds for the host arch, which on an
#      x86_64 host silently emits .so files the phone cannot load. arm64
#      containers need qemu binfmt registered once per host; fail up front
#      with the exact command instead of an "exec format error" from podman.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${OUT:-$HERE/out}"
CFLAGS="-O2 -g -fPIC -Wall -Wextra -Wno-unused-parameter -fvisibility=hidden -D_GNU_SOURCE"
build() {
	mkdir -p "$OUT"
	gcc $CFLAGS -shared -o "$OUT/msm_drv_video.so" "$HERE"/src/*.c -lpthread -Wl,-z,defs -Wl,--as-needed
	OUT="$OUT" bash "$HERE/gbm-nv12/build.sh"
}
if [[ "${INSIDE:-}" == 1 ]]; then
	build
else
	if command -v podman >/dev/null; then RT=podman
	elif command -v docker >/dev/null; then RT=docker
	else echo "build-v4l2-vaapi: no container runtime (need podman or docker)" >&2; exit 1; fi

	PLATFORM=""
	if [[ "$(uname -m)" != aarch64 ]]; then
		# qemu binfmt entry name varies by how it was registered
		# (qemu-aarch64 / qemu-aarch64-static); any of them will do.
		if ! compgen -G '/proc/sys/fs/binfmt_misc/qemu-aarch64*' >/dev/null; then
			cat >&2 <<EOF
build-v4l2-vaapi: host is $(uname -m), the phone is aarch64 -- the arm64
build container needs qemu binfmt registered on this host (once, needs sudo):

    sudo $RT run --rm --privileged docker.io/multiarch/qemu-user-static --reset -p yes

EOF
			exit 1
		fi
		PLATFORM="--platform linux/arm64"
	fi

	mkdir -p "$OUT"
	$RT run --rm $PLATFORM -v "$HERE:/src/v4l2-vaapi:ro" -v "$(realpath "$OUT"):/out" debian:bookworm \
		bash -c 'apt-get update -qq >/dev/null && apt-get install -y -qq gcc libva-dev patchelf >/dev/null 2>&1 && \
			cp -r /src/v4l2-vaapi /tmp/b && INSIDE=1 OUT=/out bash /tmp/b/build.sh'
fi
echo "built $OUT/msm_drv_video.so $OUT/libgbm.so.1"
