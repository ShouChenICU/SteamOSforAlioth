# Plan: hardware video decode on alioth (SM8250 / Adreno 650)

Status: proposal — 2026-12-15. Verified against the live phone
(192.168.1.134, kernel `7.2.8-sm8250-steamos`) and against upstream
`hashtagbasit/Zaviya` (the project this fork descends from).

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
| `v4l2-vaapi` source (builds `msm_drv_video.so` + `libgbm.so.1`) | ✅ `external-and-mods/v4l2-vaapi/` | ❌ absent | ❌ |
| `scripts/build-v4l2-vaapi.sh`, `scripts/install-v4l2-vaapi.sh` | ✅ | ❌ absent | ❌ |
| gen1 iris streaming patches | ✅ `kernel-sm8250-74/patches/0017-0019` | ❌ absent | ❌ |
| `&venus { status = "okay"; }` in board DTS | (base dtsi ships it `disabled`) | ❌ not enabled | ❌ disabled |
| build calls the VA build/install | ✅ | ❌ (`make-steamos-alioth.sh` never mentions vaapi) | — |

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
10. Install the hub overlay so `/usr/lib/steamos-arm/hub/` exists on the phone
    (`scripts/apply-alioth-overlay.sh` / the `steamos-overlay` tree). It is
    currently absent on the device.
11. Fix flatpak: the **system repo `/var/lib/flatpak/repo` is missing**, which
    makes every `flatpak` call error. Recreate/repair it (or standardise on
    `--user`), then `flatpak remote-add --if-not-exists flathub
    https://flathub.org/repo/flathub.flatpakrepo`.
12. `flatpak install -y flathub com.moonlight_stream.Moonlight`.
13. Give Moonlight a real spec in `catalog.json` (today `"video_accel": {}`).
    Start from Greenlight's working entry: set `"gbm_nv12": true` so the NV12
    shim is copied and `LD_LIBRARY_PATH` is set. Confirm
    `flatpak_video_accel` copies both `.so`s and exports
    `LIBVA_DRIVER_NAME=msm`.

### Phase E — validation
14. Inside the Moonlight sandbox (or host with the same env):
    `LIBVA_DRIVER_NAME=msm LIBVA_DRIVERS_PATH=… vainfo` should list
    `VAProfileH264*` / `VAEntrypointVideoDec`.
15. Decode test: `ffmpeg -vaapi_device /dev/dri/renderD128 -init_hw_device
    vaapi=msm -hwaccel vaapi -hwaccel_output_format vaapi -i in.h264 -vf
    'format=nv12|vaapi,hwupload' -f null -` (or `mpv --hwdec=vaapi`).
16. Streaming test with the host forced to **H.264**: watch for low CPU during
    decode, no green frame (0018), no OOM/reset over a long session (0017), and
    no frozen start / HEVC 3-s fallback (0019). Then exercise the fixes:
    rapid start/stop, resolution change, seek.
17. Only after H.264 is solid, decide whether to extend the driver for HEVC
    (`hevc.c` + `VAProfileHEVC*`) — the kernel gen1 path already decodes it.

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