#!/usr/bin/env bash
# 断言 Valve Frame rootfs 满足 alioth 阶段 2 的硬性前提。
#
# 阶段 2 把 Valve 的 aarch64 rootfs 原样拿来用（spec §4「一行不动」），所以
# 这里断言的不是我们写的东西，而是**上游给了我们什么**。每条都对应一个
# 「缺了它阶段 2 就走不下去」的组件，而且缺失时的症状都离原因很远：
# 没有 FEX 表现为「游戏点了没反应」，没有 Turnip 表现为「黑屏」，
# /etc 不是 overlayfs 则表现为「配置装了却不生效」。
#
# 照 scripts/assert-alioth-dtb.py 的样式：每条打印 PASS/FAIL 加证据，
# 结尾汇总，任一失败退出非零。本仓库没有 tests/ 也没有 pytest ——
# 断言脚本就是这个项目的测试载体。
#
# 用法: scripts/assert-alioth-rootfs.sh <rootfs-dir>
set -uo pipefail

R="${1:-}"
[[ -n "$R" ]] || { echo "用法: $0 <rootfs-dir>" >&2; exit 2; }

fails=0
pass() { printf 'PASS  %s — %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %s — %s\n' "$1" "$2"; fails=$((fails + 1)); }

# 1. 架构。x86_64 的 rootfs 在 aarch64 上一个字节都跑不起来，而这种搞错
#    在阶段 1 的 busybox 上真实发生过（见 build-alioth-kernel.sh 前提 4）。
if [[ -f "$R/usr/bin/bash" ]]; then
  desc="$(file -b "$R/usr/bin/bash")"
  case "$desc" in
    *"ARM aarch64"*) pass "aarch64" "usr/bin/bash: ${desc:0:60}" ;;
    *) fail "aarch64" "usr/bin/bash 不是 aarch64: ${desc:0:60}" ;;
  esac
else
  fail "aarch64" "没有 $R/usr/bin/bash（rootfs 没解开？）"
fi

# 2. gamescope —— Game Mode 的合成器，没有它开机到不了任何界面。
if [[ -x "$R/usr/bin/gamescope" ]]; then
  pass "gamescope" "usr/bin/gamescope"
else
  fail "gamescope" "没有 usr/bin/gamescope"
fi

# 3. FEX 的 x86 客户机根文件系统。这是 spec §7.3 真正的依赖，也是
#    Task 1 Step 4 要回答的问题：Valve 自己带不带 x86 Mesa。
#    带 —— /usr/share/guestos/fex-mesa 是一整棵 x86 根，x86-64 和 i386 都有。
G="$R/usr/share/guestos/fex-mesa"
if [[ -d "$G" ]]; then
  arch64="$(file -b "$G/lib64/ld-linux-x86-64.so.2" 2>/dev/null)"
  arch32="$(file -b "$G/usr/lib32/libc.so.6" 2>/dev/null)"
  if [[ "$arch64" == *"x86-64"* && "$arch32" == *"ELF 32-bit"* ]]; then
    pass "FEX x86 客户机根" "usr/share/guestos/fex-mesa（x86-64 + i386，$(du -sh "$G" 2>/dev/null | cut -f1)）"
  else
    fail "FEX x86 客户机根" "有目录但架构不对: 64=${arch64:0:30} 32=${arch32:0:30}"
  fi
else
  fail "FEX x86 客户机根" "没有 usr/share/guestos/fex-mesa —— x86 游戏没有 Mesa 可用"
fi

# 4. FEX 的入口。注意 FEXInterpreter **不在**镜像里：它随 Steam ARM 客户端
#    一起来（FEXBash 里引用的是 /home/steamos/.steam/… 的路径）。所以这里
#    只断言入口脚本在，FEXInterpreter 归 kit 断言（装完 Steam 之后）。
if [[ -x "$R/usr/bin/FEXBash" ]]; then
  pass "FEXBash" "usr/bin/FEXBash（FEXInterpreter 随 Steam 客户端安装）"
else
  fail "FEXBash" "没有 usr/bin/FEXBash"
fi

# 5. Turnip —— A650 的 Vulkan 驱动。缺了就是黑屏，不是降级到软件渲染。
tu="$(find "$R/usr/lib" -name 'libvulkan_freedreno.so' 2>/dev/null | head -1)"
if [[ -n "$tu" ]]; then
  pass "Turnip" "${tu#$R}"
else
  fail "Turnip" "找不到 libvulkan_freedreno.so"
fi

# 6. /etc 的 overlayfs 机制。镜像里**没有** upper/work 两个目录 —— 它们由
#    镜像构建时创建（make-steamos-alioth.sh --install）。overlayfs 要求两者
#    都已存在，systemd 的 mount unit 不会替你建；少了的话 etc.mount 失败，
#    /etc 退回下层，镜像到 upper 的配置全不生效。这里断言的是机制在，
#    目录由 scripts/assert-alioth-kit.sh 对成品镜像断言。
em="$R/usr/lib/systemd/system/etc.mount"
if [[ -f "$em" ]] && grep -q 'upperdir=/var/lib/overlays/etc/upper' "$em"; then
  pass "/etc overlayfs 机制" "etc.mount: upperdir=/var/lib/overlays/etc/upper"
else
  fail "/etc overlayfs 机制" "没有 etc.mount 或它的 upperdir 不是预期路径"
fi

# 7. 硬件视频解码（VA-API，videodecoding 分支 phase B/C）。SM8250 的 Venus
#    块经 qcom_iris 暴露成 V4L2 解码器，msm_drv_video.so 把它包装成 libva
#    驱动，libgbm.so.1 补上 Mesa 在 Adreno 上做不了的 NV12 GBM 分配。
#    缺了不会黑屏 —— 视频应用退回 CPU 解码 —— 所以这条断言的存在意义是
#    「构建时 vaapi 没建出来」不能无声无息地出厂：x86_64 构建机上 arm64
#    容器需要先注册 qemu binfmt（build.sh 失败时会打印那条 one-liner），
#    注册后重跑 make-steamos-alioth.sh 即可。见
#    docs/superpowers/plans/2026-12-15-alioth-video-decode.md。
fix_vaapi="先建出来：x86_64 主机按 external-and-mods/v4l2-vaapi/build.sh 的提示注册 qemu binfmt，再重跑构建"
for f in usr/lib/dri/msm_drv_video.so usr/lib/steamos-arm/va/msm_drv_video.so; do
  if [[ -f "$R/$f" ]]; then
    desc="$(file -b "$R/$f" 2>/dev/null)"
    case "$desc" in
      *"ARM aarch64"*) pass "vaapi: $f" "${desc:0:50}" ;;
      *) fail "vaapi: $f" "不是 aarch64：${desc:0:60}（$fix_vaapi）" ;;
    esac
  else
    fail "vaapi: $f" "没有这个文件（$fix_vaapi）"
  fi
done
# NV12 shim：必须在，且 DT_NEEDED 里必须有 libgbm-mesa.so.1 —— 它是 dlopen
# 真 Mesa libgbm 的垫片，少了这条 NEEDED 就加载不起来（hub 在 Flatpak 里替
# 它建 libgbm-mesa.so.1 -> Mesa 的符号链接）。注意不能用 grep 搜文件内容：
# 那个字符串也是源码里 dlopen() 的字面量，任何构建的 .rodata 里都有，
# grep 永远绿 —— 必须查动态段（2026-12-18 review 抓到的）。
shim="$R/usr/lib/steamos-arm/va/libgbm.so.1"
if [[ ! -f "$shim" ]]; then
  fail "vaapi: NV12 shim" "没有 libgbm.so.1（$fix_vaapi）"
elif ! command -v readelf >/dev/null; then
  fail "vaapi: NV12 shim" "有 libgbm.so.1 但主机没有 readelf，查不了 DT_NEEDED"
elif readelf -d "$shim" 2>/dev/null | grep -q 'NEEDED.*libgbm-mesa.so.1'; then
  pass "vaapi: NV12 shim" "DT_NEEDED 里有 libgbm-mesa.so.1"
else
  fail "vaapi: NV12 shim" "DT_NEEDED 里没有 libgbm-mesa.so.1 —— patchelf 那步没做，加载不起来（$fix_vaapi）"
fi
# 登录时的同步服务必须被启用，不然 hub 的 video-accel-sync 永远不跑，
# Flatpak 里永远没有这两个 .so。用 -e 而不是 -L：悬空的链接（unit 文件
# 不在）-L 也为真，而 systemd 永远起不来它 —— 和 apply-alioth-overlay.sh
# 对 powerbuttond 悬空 Wants= 的态度一致。
link="$R/usr/lib/systemd/user/default.target.wants/steamos-arm-video-accel.service"
if [[ -e "$link" ]]; then
  pass "vaapi: video-accel 服务已启用" "default.target.wants/steamos-arm-video-accel.service（目标存在）"
else
  fail "vaapi: video-accel 服务已启用" "没有启用链接，或链接悬空（$fix_vaapi）"
fi
# 启用的单元的 ExecStart 目标必须在：unit 跑
#   python3 /usr/lib/steamos-arm/hub/hub.py video-accel-sync
# 而 steamos-overlay 是挑选式来源（apply-alioth-overlay.sh 只装
# alioth-overlay），hub 不由任何既有步骤安装 —— make-steamos-alioth.sh
# 4f 现在装 hub.py + catalog.json。少了它们，单元每次登录都失败
# （"can't open file"），Flatpak 同步静默不跑（2026-12-18 review 抓到的）。
hub="$R/usr/lib/steamos-arm/hub/hub.py"
hubcat="$R/usr/lib/steamos-arm/hub/catalog.json"
if [[ -f "$hub" && -f "$hubcat" ]]; then
  pass "vaapi: hub 在（video-accel-sync 的目标）" "hub.py + catalog.json"
else
  fail "vaapi: hub 在（video-accel-sync 的目标）" "缺 hub.py 或 catalog.json —— 启用的单元会每次登录失败（$fix_vaapi）"
fi

# 注意这里**不**断言 InputPlumber 和 Proton：Valve 的 Frame 镜像两个都没有。
# InputPlumber 由 make-steamos-alioth.sh --install 装（官方预编译 aarch64
# release），Proton 由 Steam 客户端带来。两者都归 scripts/assert-alioth-kit.sh。
# （vaapi 是反例：它虽然也是构建时装的，但按 videodecoding 计划归这里断言，
# 2026-12-18 加入。）

echo
if ((fails)); then
  echo "${fails} 条断言失败"
  exit 1
fi
echo "全部断言通过"
