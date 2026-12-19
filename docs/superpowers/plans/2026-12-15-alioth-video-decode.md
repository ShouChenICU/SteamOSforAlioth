# Plan: hardware video decode on alioth (SM8250 / Adreno 650)

Status: in progress — phases A/B/C implemented on `videodecoding`
(2026-12-15 / 2026-12-18); **phase A device gate PASSED 2026-12-18**
(decoder live, firmware fix required); phases D/E pending. Verified against
the live phone (192.168.1.134, kernel `7.2.8-sm8250-steamos`) and against
upstream `hashtagbasit/Zaviya` (the project this fork descends from).

## TL;DR

Yes — upstream **Zaviya already solved this**, for exactly this class of
silicon. The Snapdragon video core on SM8250 is *first-gen* ("gen1") hardware
driven by the mainline `qcom_iris` V4L2 stateful decoder (DT compatible
`qcom,sm8250-venus`). Zaviya exposes it to VA-API apps with a small custom
driver (`msm_drv_video.so`) plus an NV12 GBM shim, and carries three kernel
patches that make *streaming* decode (Steam Remote Play / Moonlight) survive
gen1 firmware quirks.

This fork kept the **consumer** half of that stack (the hub's `video_accel`
wiring + `steamos-arm-video-accel.service`) but dropped the **producer** half
(the `v4l2-vaapi` driver, its build/install scripts, the iris kernel patches)
and leaves the decoder node disabled. So nothing behind the wiring exists.
The fix is to re-add the producer half and enable the node.

## Phase A — implemented on branch `videodecoding` (2026-12-15)

Source changes are in; the on-device gate (rebuild + reflash + `/dev/video*`)
is still pending.

**Done, and verified at source level:**
- `external-and-mods/kernel-sm8250/dts/sm8250-xiaomi-alioth.dts`: added
  `&venus { status = "okay"; firmware-name = "qcom/vpu-1.0/venus.mbn"; };`.
- **Firmware-name mismatch found and fixed (the non-obvious part).** The iris
  driver's built-in default for sm8250 — `iris_platform_vpu2.c` gives
  `sm8250_data` the desc `iris_vpu20_p4_gen1_desc`, whose `fwname` is
  `qcom/vpu/vpu20_p4.mbn` — does **not** match where this port installs the
  image (`soc.env` BUILTIN_FW puts it at `qcom/vpu-1.0/venus.mbn`). Enabling
  `venus` alone would therefore fail with "firmware download failed". The
  explicit `firmware-name` points `request_firmware()` at the installed path.
- Providers confirmed OK: `videocc` has no `status` in `sm8250.dtsi` (so it is
  already `okay`) and `video_mem` is a reserved region — nothing else to enable.
- Ported Zaviya's three gen1 iris patches as `0029`/`0030`/`0031` (dependency
  order 0017→0018→0019 preserved), byte-identical to
  `kernel-sm8250-74/patches/0017|0018|0019`.
- **Applicability verified against the fork's exact baseline:** all three apply
  cleanly (`patch -p1 -N`, rc=0, zero rejects) to the v7.2.8 iris tree fetched
  from `gregkh/linux@v7.2.8`. Zaviya authored them for 7.4-rc1, but 7.2.8's
  gen1 iris is identical in every touched region (`iris_buffer.c/.h`,
  `iris_hfi_gen1.c`, `iris_hfi_gen1_command.c`, `iris_instance.h`,
  `iris_platform_common.h`, `iris_vb2.c`, `iris_vdec.c`, `iris_vidc.c`).
- `alioth-overlay/usr/lib/modules-load.d/alioth.conf`: added `qcom_iris`
  (defensive — it should autoload from the `qcom,sm8250-venus` modalias now that
  the node is enabled; `modprobe` pulls the videobuf2/v4l2-mem2mem deps).

**Pending (needs build + device):**
- Rebuild kernel + DTB, reflash, then the Phase A gate: `dmesg | grep -i iris`
  shows a clean probe (firmware loads from `qcom/vpu-1.0/venus.mbn`) and
  `/dev/video*` appears with an M2M H.264 capture/output pair
  (`v4l2-ctl --list-devices`).
- Residual risk: the build applies ROCKNIX patches *before* the port's. If any
  ROCKNIX patch touched these iris files the context could shift — none were
  found, and the clean apply against stock 7.2.8 is strong evidence it's fine.

## Phase B + C — implemented on branch `videodecoding` (2026-12-18)

**Done, verified at source and cross-build level; the container path still
needs the host one-liner below on x86_64 build machines:**
- Vendored `external-and-mods/v4l2-vaapi/` from Zaviya `main`
  (`93cdeab`): `build.sh`, `src/{common.h,driver.c,dec.c,h264.c}`,
  `gbm-nv12/{gbm_nv12.c,build.sh}` — **sources byte-identical to upstream**
  (diff-verified), only `build.sh` carries deltas.
- Vendored `scripts/build-v4l2-vaapi.sh` + `scripts/install-v4l2-vaapi.sh`,
  byte-identical. The install script's "WARN: no build" guard works as-is.
  **Correction (2026-12-18, review finding):** this plan earlier claimed
  `apply-alioth-overlay.sh` installs the hub from `steamos-overlay` — it
  does not: it installs `alioth-overlay` only, `steamos-overlay` is a
  cherry-pick source, and nothing in the build installed a hub (measured on
  the assembled rootfs: no `usr/lib/steamos-arm/hub/`). The enabled unit
  would therefore have failed at every login ("can't open file …/hub.py")
  and the Flatpak sync would silently never run. `make-steamos-alioth.sh`
  4f now installs the two files `video-accel-sync` needs — `hub.py`
  (stdlib-only; it does not import `loadout.py`) and `catalog.json` — with
  upstream modes before the unit is enabled. `video_accel_sync()` no-ops
  cleanly while the flatpak system repo is still missing (phase D step 11),
  so enabling the unit now is safe. The rest of the hub (`loadout.py`, the
  install/update commands) stays phase D. `assert-alioth-rootfs.sh` check 7
  now pins the ExecStart target too, so this failure class is caught.
- `external-and-mods/v4l2-vaapi/build.sh` is the one adapted file, both
  deltas forced by this port's build host and documented in its header:
  1. podman-first runtime (the rule `build-alioth-kernel.sh` uses) instead
     of hardcoded docker;
  2. `--platform linux/arm64` on non-aarch64 hosts — Zaviya's script builds
     for the host arch, which on x86_64 silently emits x86_64 `.so` files
     the phone cannot load. arm64 containers need qemu binfmt registered
     once per host; the script now fails up front with the exact one-liner
     instead of an "exec format error" from podman:
     `sudo podman run --rm --privileged docker.io/multiarch/qemu-user-static --reset -p yes`.
- **Cross-build verification (no sudo needed on the build host):** compiled
  both targets with Debian bookworm's own `gcc-aarch64-linux-gnu` (12.2.0 —
  the same compiler generation the arm64 container path uses) against a
  bookworm arm64 sysroot (glibc 2.36-9+deb12u14, libva 2.17.0-1) inside a
  bookworm amd64 container. Results:
  - `msm_drv_video.so`: ELF aarch64, NEEDED `libc.so.6` only, exports
    `__vaDriverInit_1_17` (the libva 1.17+ driver entry point), highest
    glibc symbol reference **GLIBC_2.17**.
  - `libgbm.so.1`: ELF aarch64, NEEDED `libc.so.6` + `libgbm-mesa.so.1`
    (the patchelf step verified), highest glibc reference **GLIBC_2.34**.
  Both ceilings sit below the phone's glibc 2.39 (measured on-device
  2026-12-18) and bookworm's 2.36, so the same binaries load on the host
  and inside Flatpak runtimes — the property the bookworm baseline exists
  for. Lesson recorded: a first attempt with the host's Ubuntu cross-gcc-15
  produced a `__isoc23_strtol@GLIBC_2.38` reference (gnu23 default plus
  host headers leaking past `--sysroot`) — toolchain noise, not source;
  the bookworm gcc-12 build does not have it. Verify with the bookworm
  toolchain, not the host's.
- `make-steamos-alioth.sh` step 4f (after the rootfs is assembled, before
  the ext4 image): build best-effort — a failed build prints a loud warning
  and the image still ships, video apps decoding on the CPU — then
  `install-v4l2-vaapi.sh "$R"` on success.
- `scripts/assert-alioth-rootfs.sh` check 7: both `msm_drv_video.so`
  copies exist and are aarch64, the NV12 shim exists and carries
  `libgbm-mesa.so.1` in its dynamic string table, and
  `steamos-arm-video-accel.service` is enabled under
  `default.target.wants`. Tested red (current `work/rootfs-alioth`: 4
  FAIL with the fix in the message) and green (fake rootfs installed by
  the real `install-v4l2-vaapi.sh`: 4 PASS).

**Pending:**
- Register qemu binfmt on the build host (the one-liner above, needs sudo),
  then run the container path once to confirm it emits the same two `.so`s
  (the cross-build already proves the sources and the baseline; the
  container path is the reproducible one for other hosts).
- ~~The Phase A gate is still pending~~ — **passed 2026-12-18**, see below.
  Phases D/E (hub on device, flatpak repair, Moonlight) unchanged.

## Phase A device gate — PASSED on device (2026-12-18)

Rebuilt kernel + DTB + modules from the phase A tree (fresh extract, all
three iris patches applied, port DTS compiled), `make-steamos-alioth.sh
--kernel-only`, structural assertion green, pushed via
`scripts/alioth-selfflash-boot.sh` over ssh (boot_b + modules, device-side
readback verified), rebooted. Static DTB gate green (`status=okay`,
`firmware-name=qcom/vpu-1.0/venus.mbn`, full `assert-alioth-dtb.py` pass
including the qcom-iris.ko compatible check).

**The gate did not pass on the first boot, and the cause was a third PAS
blob the firmware policy had missed.** dmesg: `qcom-iris …: error -22
initializing firmware qcom/vpu-1.0/venus.mbn` → `firmware download failed`
→ `core init failed` (retried). Same -EINVAL class `extract-alioth-firmware.sh`
documents for a650_zap/adsp: the rootfs shipped linux-firmware's generically
signed `qcom/vpu/vpu20_p4.mbn` (renamed by soc.env's BUILTIN_FW), and
alioth's TrustZone rejects it. The V4L2 device still registered
(`/dev/video0/1`), which is why this could hide behind "the decoder is
there": the device existed but could never decode.

**The fix: the device's own Venus firmware, squashed to single-file MDT.**

- The stock alioth Venus firmware lives on modem_a as split files
  (`venus.mdt` + `venus.b00..b19`, top level of the partition — not under
  `image/` like adsp). Total 943 KB vs the generic blob's 1.98 MB —
  genuinely different builds.
- On-device A/B: with the stock `.mdt` content under the requested name,
  `pas_init_image` **succeeded** (the -22 disappeared; TZ validates the
  full phdr table — dropping phdr[19] to test brought the -22 back, so the
  structure is not negotiable). With the generic file restored, -22 returned.
  No firmware-cache involvement (proved by that same restore test).
- **Open anomaly (sidestepped, not explained):** the mainline loader's
  split-segment path (`mdt_load_split_segment` → `request_firmware_into_buf`
  for `venus.bNN`) loaded b02–b10 fine but returned **-ELOOP (-40) for
  `venus.b19` on all four candidate paths — including paths where the file
  does not exist** — and the ELOOP followed the *requested name*, not the
  file: `venus.b19` as a hardlink to the perfectly-openable `venus.b02`
  still ELOOPed, while the same inode opens fine as `venus.b02`. Fresh
  inodes, ext4 (no overlay), no LSM, userspace read fine, init-namespace
  read fine. No kprobes/tracers available in this kernel to see where the
  -40 is minted. Worth an upstream look one day; **not** worth blocking on,
  because the single-file format avoids split-segment requests entirely.
- **Production fix:** `scripts/extract-alioth-firmware.sh` now squashes
  `$M/venus.mdt` → `$OUT/qcom/vpu-1.0/venus.mbn` with the existing
  `squash()` (the same pil-squasher-equivalent already used for adsp/zap).
  The kit's venus.mbn is byte-identical to the hand-assembly verified on
  device (md5 78f7926eb5bad3bb311e882302f50f40). soc.env's generic mapping
  stays (same pattern as zap/adsp: kit rsync overwrites it; the
  GENERIC-FIRMWARE marker + assertions guard the no-kit case).
- Assertions extended: `assert-alioth-firmware.sh` (venus present + ELF +
  not-generic vs `$LF/qcom/vpu/vpu20_p4.mbn` + "only these three"),
  `assert-alioth-kit.sh` 7/7b (venus in WANT_FW; 7b compares against the
  pre-rename lfw path — the naive same-path compare would false-pass).
  Kit rebuilt; all firmware assertions green.

**Gate evidence after the fix (on device, 2026-12-18):**
- dmesg: no iris/venus errors since the fixed firmware load — clean probe.
- `v4l2-ctl --list-devices`: `Iris Decoder (plat:aa00000.video-codec:dec)`
  on /dev/video0, `Iris Encoder` on /dev/video1.
- /dev/video0: Video Memory-to-Memory Multiplanar; output formats
  H264/HEVC/VP9 (dyn-resolution), capture NV12 (+ P010/Q08C/Q10C).
- The phone still runs the manually-staged firmware from this session;
  the next `--install` build + reflash ships the kit's copy (byte-identical).

Remaining for a production phone: the qemu binfmt one-liner (vaapi
container build), a full `make-steamos-alioth.sh --install` with
`ALIOTH_FW_DIR=work/alioth-fw`, reflash, then phases D/E.

## Verified on-device state (2026-12-15)

| Thing | State | Consequence |
|---|---|---|
| `video-codec@aa00000` (`qcom,sm8250-venus`) | present, `status = disabled` | no `/dev/video*`, decoder never probes |
| `qcom_iris.ko`, `venus-*.ko` | on disk, in `modules.dep` | driver present, just never bound |
| `modules.alias` | `qcom,sm8250-venus → qcom_iris` | iris *does* claim this block |
| `/lib/firmware/qcom/vpu-1.0/venus.mbn` | present (1.98 MB) | firmware ready |
| `/usr/lib/steamos-arm/va/` | **missing** | no `msm_drv_video.so` / `libgbm.so.1` |
| `/usr/lib/steamos-arm/hub/` | **missing on device** | hub (and its accel wiring) not installed |
| flatpak system repo `/var/lib/flatpak/repo` | **missing** | `flatpak list`/`remotes` error |
| Moonlight | **not installed** | no client to test |
| GPU / DRM (`msm_dpu`, `renderD128`) | working | problem is decode-specific, not GPU |

## Gap analysis — what this fork has vs. what Zaviya has

| Component | Zaviya | This fork | Device |
|---|---|---|---|
| Hub `video_accel` wiring (`hub.py`, `catalog.json`) | ✅ | ✅ (present) | ❌ not installed |
| `steamos-arm-video-accel.service` | ✅ | ✅ (present) | ❌ not installed |
| `v4l2-vaapi` source (builds `msm_drv_video.so` + `libgbm.so.1`) | ✅ `external-and-mods/v4l2-vaapi/` | ✅ vendored 2026-12-18 (`build.sh` adapted: podman-first, arm64 platform) | ❌ |
| `scripts/build-v4l2-vaapi.sh`, `scripts/install-v4l2-vaapi.sh` | ✅ | ✅ vendored 2026-12-18, byte-identical | ❌ |
| gen1 iris streaming patches | ✅ `kernel-sm8250-74/patches/0017-0019` | ✅ as `0029-0031`, byte-identical (phase A) | ❌ not flashed |
| `&venus { status = "okay"; }` in board DTS | (base dtsi ships it `disabled`) | ✅ enabled + `firmware-name` (phase A) | ❌ disabled |
| build calls the VA build/install | ✅ | ✅ `make-steamos-alioth.sh` 4f (2026-12-18) | — |

So the fork is missing rows 3–7. Rows 1–2 exist in the repo but were never
installed on the phone.

## How Zaviya's stack works (the model to copy)

1. **Kernel — `qcom_iris`, gen1 path.** SM8250's Venus block is handled by the
   `iris` driver's *gen1* HFI (`iris_hfi_gen1_data`, `inst_fw_cap_sm8250_dec`).
   It registers a V4L2 memory-to-memory (M2M) decoder at `/dev/videoN`.
   Three patches fix streaming on gen1 specifically:
   - `0017 …release gen1 input internal buffers when stopping before decode`
     — Steam's client restarts decode ~30×/s waiting for a keyframe; each
     restart leaked ~64 MB at 1728x1080 → **sm8250 OOM-reset within seconds**.
   - `0018 …defer gen1 capture setup until the sequence is known` — client
     starts CAPTURE before the first source change → gen1 firmware raises
     `SYS_ERROR` → **"Remote Play stays green."** (gen1 twin of the sm8550
     `stop-steam-remote-play-staying-green` patch.)
   - `0019 …never return a gen1 decoded frame stamped zero` — client reads a
     0-timestamp frame as a failed decode → **frozen H.264, HEVC gives up
     after ~3 s and falls back**.
2. **VA-API frontend — `external-and-mods/v4l2-vaapi/`.** A ~4-file libva
   driver (`src/{common.h,driver.c,dec.c,h264.c}`) that wraps the V4L2 M2M
   decoder as VA-API. It scans `/dev/videoN` for an M2M device advertising
   `V4L2_PIX_FMT_H264`, subscribes to `V4L2_EVENT_SOURCE_CHANGE`, and allocates
   buffers with the msm-specific `DRM_IOCTL_MSM_GEM_NEW`. Built in a Debian
   bookworm container (glibc 2.36) so the same `.so` loads on the host *and*
   inside Flatpak runtimes. Output: `msm_drv_video.so`.
   Plus `gbm-nv12/gbm_nv12.c` → `libgbm.so.1`, a shim that adds the **NV12
   buffer allocation Mesa's GBM cannot do on Adreno**, `patchelf`-linked to the
   real Mesa libgbm under the name `libgbm-mesa.so.1`.
3. **Install + wiring — `scripts/install-v4l2-vaapi.sh`.** Drops
   `msm_drv_video.so` into `/usr/lib/dri/` *and*
   `/usr/lib/steamos-arm/va/`, `libgbm.so.1` into `/usr/lib/steamos-arm/va/`,
   and enables `steamos-arm-video-accel.service` (which runs
   `hub.py video-accel-sync` at login). The hub then copies both `.so`s into
   each Flatpak's `~/.var/app/<ref>/.steamos-arm-va/` and sets
   `LIBVA_DRIVERS_PATH` + `LIBVA_DRIVER_NAME=msm` (and, for `gbm_nv12` apps,
   `LD_LIBRARY_PATH` to the NV12 shim).

### Codec coverage caveat (important)

`msm_drv_video.so` today advertises **H.264 only**
(`VAProfileH264ConstrainedBaseline/Main/High`). No HEVC, VP8/VP9, AV1, MPEG-2
or JPEG — even though gen1 iris in the kernel can decode HEVC/VP9. Consequences:
- Moonlight/browsers get hardware decode **only when the stream is H.264**.
- HEVC/AV1 either fall back to CPU, or need the driver extended (add
  `hevc.c`/`vp9.c` + profiles), or FFmpeg's own `*_v4l2m2m` decoders used
  directly (bypasses VA-API).
- **AV1 is impossible on this silicon** (gen1 Venus has no AV1 block) — force
  H.264/HEVC on the host (Sunshine) side.

## The plan

### Phase A — kernel: enable the decoder + port the streaming fixes
1. In `external-and-mods/kernel-sm8250/dts/sm8250-xiaomi-alioth.dts`, enable
   the node (base `sm8250.dtsi` label is `venus`, ships `status="disabled"`):
   ```dts
   &venus {
       status = "okay";
   };
   ```
   The base node already carries clocks (`videocc`/`gcc`), power-domains,
   interconnects (`gem_noc`/`mmss_noc`), `iommus`, `memory-region = <&video_mem>`
   and an opp-table — confirm those providers (`videocc`, `video_mem`) are
   enabled in the alioth tree. It has **no `firmware-name`**; test without one
   first (iris derives it), add `firmware-name = "qcom/vpu-1.0/venus.mbn";`
   only if the firmware doesn't load.
2. Port Zaviya's `kernel-sm8250-74/patches/0017`, `0018`, `0019` into
   `external-and-mods/kernel-sm8250/patches/` (next free numbers).
   **First verify they apply to this fork's 7.2.8 `qcom_iris`:** they add
   `defer_capture_until_seq` / `nonzero_capture_ts` to `iris_firmware_data`
   and reference `iris_hfi_gen1_data` / `inst_fw_cap_sm8250_dec`. If the
   fork's iris predates gen1-sm8250 support, backport the gen1 iris driver or
   move to a newer kernel baseline *before* these will compile.
3. Optionally add `qcom_iris` to
   `alioth-overlay/usr/lib/modules-load.d/alioth.conf` so it loads even if
   modalias autoload misses (the port's own modules-load comment warns that
   `=m` drivers have silently gone absent here before).
4. Rebuild kernel + DTB, reflash. **Gate:** `dmesg | grep -i iris` shows a
   successful probe, `ls /dev/video*` lists a decoder, and
   `v4l2-ctl --list-devices` (or `--all`) shows an M2M H264 capture/output
   pair. Do not proceed until `/dev/videoN` exists.

### Phase B — VA-API driver (the producer)
5. Vendor `external-and-mods/v4l2-vaapi/` from Zaviya
   (`build.sh`, `src/{common.h,driver.c,dec.c,h264.c}`,
   `gbm-nv12/{gbm_nv12.c,build.sh}`).
6. Vendor `scripts/build-v4l2-vaapi.sh` and `scripts/install-v4l2-vaapi.sh`.
7. Build it (`docker` + bookworm + `libva-dev` + `patchelf`), confirm it emits
   `msm_drv_video.so` and `libgbm.so.1`.

### Phase C — build integration
8. In `make-steamos-alioth.sh`, after the rootfs is assembled and before
   packaging: run `build-v4l2-vaapi.sh` then `install-v4l2-vaapi.sh "$R"` so
   the `.so`s land in `/usr/lib/dri/` + `/usr/lib/steamos-arm/va/` and the
   `steamos-arm-video-accel.service` is enabled (it already exists in
   `steamos-overlay/`). Mirror Zaviya's "WARN: no build, video apps keep
   decoding on the CPU" guard so a missing build can't silently ship.
9. Add an assertion (the repo has an `assert-alioth-*` suite) that the rootfs
   contains `usr/lib/steamos-arm/va/msm_drv_video.so` and
   `usr/lib/dri/msm_drv_video.so`.

### Phase D — device bring-up (the consumer)

**Progress 2026-12-18 (on the live phone, no reflash — /usr is writable,
the documented patch-a-running-device path):**
- Hub: `hub.py` + `catalog.json` (with the Moonlight spec) pushed to
  `/usr/lib/steamos-arm/hub/`; `msm_drv_video.so` + `libgbm.so.1` (the
  cross-built, review-verified artifacts) to `/usr/lib/steamos-arm/va/`
  and `/usr/lib/dri/`; `steamos-arm-video-accel.service` installed +
  enabled. The next `--install` build ships the same set via 4f.
- Flatpak (step 11): the **system repo is still missing**, but user mode
  works — standardized on `--user` (the plan's own alternative). System
  repo repair remains an open question for a production image.
- Moonlight (step 12): `flatpak --user install flathub
  com.moonlight_stream.Moonlight` — done; smoke-launched (Qt/SDL init
  clean; the DRM page-flip warnings are ssh-session artifacts).
- Catalog spec (step 13): Moonlight `video_accel: {"gbm_nv12": true}`
  committed (`db46ba5`). `video-accel-sync` verified on device: copies
  both `.so`s + the `libgbm-mesa.so.1` symlink into
  `~/.var/app/com.moonlight_stream.Moonlight/.steamos-arm-va/`; the
  sandbox sees that path, and `/dev/video0`/`video1` are visible inside
  the sandbox (this phone's flatpak config exposes devices broadly).
- **Launch-path gap (found while testing):** the hub injects the VA env
  only for apps it launches itself (`run()`); Steam/game mode does not
  launch through the hub. **Closed 2026-12-18:** Moonlight is now in
  `VIDEO_ACCEL_EXTRA` in hub.py — `video-accel-sync` re-applies the
  persistent override at every login (verified: reset the override, ran
  the sync, it came back with all three env vars). The userdata side
  (Moonlight install + override + Steam shortcut) is now one idempotent
  script: `scripts/alioth-phaseD-bringup.sh` (tested on device: every
  step skips when already done, rc=0, no steam.service bounce when the
  shortcut exists).

10. ~~Hub on device~~ — done above; production via 4f.
11. ~~Fix flatpak~~ — user mode works; system repo repair still open.
12. ~~`flatpak install Moonlight`~~ — done (user).
13. ~~Moonlight catalog spec~~ — done (`db46ba5`).

### Phase E — validation

**Progress 2026-12-18:**
- ~~14. vainfo~~ — no vainfo in the sandbox, but the Moonlight flatpak ships
  `/usr/bin/ffmpeg` **with vaapi** — the decode test below subsumes it. The
  override env is confirmed live in the sandbox
  (`LIBVA_DRIVER_NAME=msm`, `LIBVA_DRIVERS_PATH=~/.var/app/<ref>/.steamos-arm-va`),
  `/dev/dri/renderD128` and `/dev/video0` are visible in the sandbox.
- **15. Decode test — PASSED** (in the Moonlight sandbox, generated clip:
  `ffmpeg -f lavfi -i testsrc=duration=3:size=640x360:rate=30 -c:v libx264
  /tmp/test.h264`, then the plan's command):
  `ffmpeg -vaapi_device /dev/dri/renderD128 -init_hw_device vaapi=msm
  -hwaccel vaapi -hwaccel_output_format vaapi -i /tmp/test.h264 -f null -`
  → `frame=90 time=00:00:03.00 speed=68.1x`, rc=0. 90/90 frames through
  libva → msm_drv_video.so → /dev/video0 → iris firmware; `-hwaccel vaapi`
  fails hard if the driver does not load, so rc=0 is the proof.
- Audio detour (found while testing): flatpak apps had no audio — the
  2026-10-24 wireplumber name collision via the flatpak door; fixed in
  `77-alioth-access.conf` (flatpak/flatpak-manager → nospatial), see
  docs/alioth.md §「Flatpak 应用没声音」and commit f1fb1c6.

Remaining:

16. Streaming test with the host forced to **H.264**: watch for low CPU
    during decode, no green frame (0018), no OOM/reset over a long session
    (0017), and no frozen start / HEVC 3-s fallback (0019). Then exercise
    the fixes: rapid start/stop, resolution change, seek. (Audio fix is in;
    the stream should now carry sound.)
17. Only after H.264 is solid, decide whether to extend the driver for HEVC
    (`hevc.c` + `VAProfileHEVC*`) — the kernel gen1 path already decodes it.
    (Done 2026-12-19 — see §HEVC below: the VA-API extension is blocked on the
    SPS-resident ref-pic set; HEVC ships via `HEVC_DECODER_HINT=hevc_v4l2m2m`.)

## HEVC — the V4L2 route (2026-12-19): PASSED, via `HEVC_DECODER_HINT`

Step 17 ran, and the answer was not the one the plan assumed.

**The VA-API route (tried first — blocked).** `hevc.c` (working tree,
uncommitted) synthesises a full VPS/SPS/PPS from
`VAPictureParameterBufferHEVC` and submits HEVC through the same gen1 path.
The NVENC host stream exercises a field the VA-API struct does not carry:
NVENC keeps its short-term reference picture set in the SPS
(`short_term_ref_pic_set_sps_flag=1`), and `VAPictureParameterBufferHEVC`
has only the *count* (`num_short_term_ref_pic_sets`) and a skip hint
(`st_rps_bits`) — never the set's *contents* (the POC deltas). Of 485 pictures
in the captured stream, 475 referenced the SPS-resident pool. The driver's
`EndPicture` guard (skip a picture whose RPS contents are unknown, rather than
feed the stateful firmware garbage) therefore skipped every picture → surfaces
stayed uninitialised → green picture. The guard did its job: no firmware wedge,
H.264 intact. Evidence: `~/.var/app/com.moonlight_stream.Moonlight/data/
msm-va.log` (970 `hevc pic` lines, 485 guard lines) and the 8.3 MB
`hevc-synth.hevc` dump. Dead ends chased: `video-sdk-samples` has no NVENC
bitstream-construction source (encoder wrapper only, zero sample clips), there
is no local NVIDIA GPU to produce a reference SPS, and the openwall Iris patch
link 404s. Unblocking the VA-API route means reconstructing the RPS from POC
deltas (one fresh instrumented capture with POC logging) and verifying the
result offline against a software decoder before it ever touches the firmware.

**The route that shipped: V4L2 (`hevc_v4l2m2m`).** Kettle Linux's RP5 (SM8250
— the same silicon as alioth) never uses VA-API for video: Firefox via rpi-ffmpeg's
`*_v4l2m2m`, Remote Play via Valve's `streaming_client` V4L2 decoder, and
Moonlight via moonlight-qt 6.2.0 (the same version as the flatpak) built against
rpi-ffmpeg with libva disabled. Their firmware is linux-firmware's
`qcom/vpu/vpu20_p4.mbn` — the same image the alioth kit installs as
`qcom/vpu-1.0/venus.mbn` (the port DTS's `firmware-name` override points the
unchanged driver at it). Their iris patches 1370/1434/1435 are gen2-only;
gen1 errors only on DATACORRUPT/DROP_FRAME, so none apply here. Kettle's own
docs verify no video decode on the RP5 at all — the platform claim is
architectural, and alioth is the testbed that proves it.

On-device proof that the gen1 firmware decodes HEVC (sandbox ffmpeg, one
invocation): `hevc_v4l2m2m` decoded 90 + 300 frames of 720p through
`/dev/video0` (`iris_driver`, NV12 capture), ~830 fps warm, and frame 150's
signalstats are **identical to the software decoder's** (YAVG 126.062 /
UAVG 126.649 / VAVG 125.477) — a real picture, not a green frame.

Moonlight-qt 6.2.0's `FFmpegVideoDecoder::initialize()` tries the decoder named
by `HEVC_DECODER_HINT` **before** any hardware selection
(`app/streaming/video/ffmpeg.cpp`), and the sandbox FFmpeg (7.1) has
`hevc_v4l2m2m`. The renderers' extra options (`pixel_format`, `drm_prime`,
`omx_pix_fmt`) are tolerated: FFmpeg 7.1's `av_opt_set_dict2` moves unknown
keys into the returned dict instead of failing, and the renderers accept NV12
system-memory frames (DRM-PRIME is only needed for zero-copy — that is what
Kettle's rpi fork adds). So the whole fix is one environment variable, added
to `VIDEO_ACCEL_EXTRA` in hub.py (re-applied at every login by
`video-accel-sync`; asserted in `assert-alioth-overlay.py`):

    "com.moonlight_stream.Moonlight": {"gbm_nv12": True,
        "env": {"HEVC_DECODER_HINT": "hevc_v4l2m2m"}}

H.264 deliberately stays on VA-API (no `H264_DECODER_HINT`).

**Live verification (2026-12-19).** NVENC HEVC 8-bit stream: normal picture.
Log forensics confirm the decoder: `msm-va.log` was written during the session
(init blocks only), the `hevc pic` count is unchanged at 970, and
`hevc-synth.hevc` is unchanged — had the hint failed, normal selection would
have tried VA-API HEVC next, which with `MSM_VA_DEBUG=1` would have logged
every picture. No new lines + a normal picture leaves `hevc_v4l2m2m` as the
only path consistent with all of it.

**Shipping decision: the image keeps the H.264-only driver.** Committing
`hevc.c` would make the driver advertise HEVC and (with the guard) paint green
for any client that uses VA-API HEVC without the hint. Without the driver's
HEVC profile, a lost hint degrades to software decode (works, on the CPU);
with it, a lost hint degrades to a green screen. The uncommitted `hevc.c`
stays in the working tree until the RPS reconstruction is solved and verified
offline.

**Also learned the hard way (this host):** running the whole assertion loop
here OOMs the 3.8 GB / no-swap VM — `assert-alioth-kit.sh` shells out to
`make-steamos-alioth.sh --kernel-only` twice, and `timeout` killing a script
does not kill its podman/gcc children, so the pressure outlives the tool call
and takes the desktop (VSCode) with it. Run targeted assertions on this box.

## Risks / open questions
- **Biggest risk:** do Zaviya's gen1 patches apply to the fork's 7.2.8 iris?
  (Phase A step 2 gate.) If not, the kernel baseline must move first.
- Whether iris needs an explicit `firmware-name` on this tree (test-first).
- Why the flatpak system repo is absent (image quirk vs. first-boot init) —
  Phase D step 11 must resolve it or the hub's sync has nothing to act on.
- Whether the Moonlight Flatpak's bundled FFmpeg/libva will accept
  `msm_drv_video.so` (bookworm glibc 2.36 build is meant to cover this).
- H.264-only VA driver caps what Moonlight can offload today; HEVC/AV1 need
  driver work or software fallback. AV1 is hardware-impossible here.
- `gbm_nv12` / `LD_LIBRARY_PATH` may be required for Moonlight exactly as for
  Greenlight; verify NV12 surface allocation actually succeeds on Adreno.

## References (Zaviya, `main`)
- `external-and-mods/v4l2-vaapi/` (`build.sh`, `src/*`, `gbm-nv12/*`)
- `scripts/build-v4l2-vaapi.sh`, `scripts/install-v4l2-vaapi.sh`
- `external-and-mods/kernel-sm8250-74/patches/0017|0018|0019-media-iris-…`
- `external-and-mods/kernel-sm8550/patches/0060-media-iris-stop-steam-remote-play-staying-green.patch` (gen2 twin, for context)
- `steamos-overlay/usr/lib/steamos-arm/hub/{hub.py,catalog.json}` (already in this fork)
- base node: mainline `arch/arm64/boot/dts/qcom/sm8250.dtsi` → `venus: video-codec@aa00000` (`status="disabled"`)