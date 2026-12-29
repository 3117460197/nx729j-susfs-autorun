#!/usr/bin/env bash
# Unified Android 13 GKI 5.15 build orchestrator for Nubia RedMagic 8 Pro (NX729J / SM8550 / kalama).
# Uses AOSP legacy build/build.sh + legacy-fragment.config + libabigail XML zero-drift ABI gate.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET_DEVICE="NX729J"
GKI_FAMILY="android13-5.15"

export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-NX729J Kernel CI}"
export GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-ci@nx729j-kernel.local}"
export GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-$GIT_AUTHOR_NAME}"
export GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-$GIT_AUTHOR_EMAIL}"
git config --global user.name >/dev/null 2>&1 || git config --global user.name "$GIT_AUTHOR_NAME"
git config --global user.email >/dev/null 2>&1 || git config --global user.email "$GIT_AUTHOR_EMAIL"

# Defaults
DEVICE_CHECK="NX729J"
OS_PATCH_LEVEL="2024-11"        # 5.15.167-android13-8 (RMOS 9.5/10 Android 14 stock baseline)
STOCK_TAG=""                    # auto-pinned for 2024-11 (_r4) and 2023-07 (_r3)
VARIANT="sukisu-nova-susfs"     # sukisu-nova-susfs | vanilla
BRAND_NAME=""
KEEP_KMI="true"
WORK_DIR="${WORK_DIR:-$REPO_ROOT/work}"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/dist}"
BUILD_BOOT_IMG="true"
SKIP_SYNC="false"

# SukiSU-Nova official Gitea builtin branch (manual hooks + UAPI 7 + SUSFS bridge + KPM).
# The kernel version code is pinned deterministically to 35207, matching the installed
# SukiSU-Nova manager v3.0.1 (35207-7).
NOVA_REPO_URL="https://git.nya.shirkneko.top:20003/shirkneko/SukiSU.git"
NOVA_BRANCH="builtin"
NOVA_COMMIT="c776d8abddc2e67a4cfed5f2b6acff0f6869ada1"
KSU_UAPI_VERSION="7"
KSU_VERSION_EXPECTED="35207"
SUSFS_BASE_COMMIT="938c1b80d8e361e5d0a42fcb2c34bb1769c24aad"
SUSFS_CHERRY_PICKS="6387756d64b3ab9ececefc4523627a9ee05a7519 161c058fed5544a6573d87124f346dadd5c4962d"

usage() {
  cat <<'EOF'
Usage: scripts/build.sh [options]

Options:
  --device <NX729J|NX729S>        Device guard (rejects non-NX729J targets)
  --patch-level <YYYY-MM|lts>     Android 13 5.15 GKI patch level (default: 2024-11 -> 5.15.167; 2023-07 -> 5.15.104)
  --stock-tag <tag>               Explicit AOSP release tag for common/
  --variant <sukisu-nova-susfs|vanilla> Build variant (default: sukisu-nova-susfs)
  --brand <string>                Optional kernel branding suffix (default: empty = stock KMI)
  --keep-kmi <true|false>         Preserve -android13-<KMI_GEN> when branding (default: true)
  --work-dir <path>               Build workspace directory (default: ./work)
  --out-dir <path>                Output artifacts directory (default: ./dist)
  --build-boot-img <true|false>   Also pack GKI v4 boot.img (os_version=0 for SM8550 ABL) (default: true)
  --ksu-commit <sha|latest>       Pin SukiSU-Nova commit (default: pinned builtin commit)
  --ksu-uapi-version <N>          SukiSU-Nova UAPI version, must match header (default: 7)
  --skip-sync                     Reuse already-synced kernel workspace
  -h, --help                      Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) DEVICE_CHECK="$2"; shift 2 ;;
    --patch-level) OS_PATCH_LEVEL="$2"; shift 2 ;;
    --stock-tag) STOCK_TAG="$2"; shift 2 ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --brand) BRAND_NAME="$2"; shift 2 ;;
    --keep-kmi) KEEP_KMI="$2"; shift 2 ;;
    --work-dir) WORK_DIR="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --build-boot-img) BUILD_BOOT_IMG="$2"; shift 2 ;;
    --ksu-commit) NOVA_COMMIT="$2"; shift 2 ;;
    --ksu-uapi-version) KSU_UAPI_VERSION="$2"; shift 2 ;;
    --skip-sync) SKIP_SYNC="true"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

case "$DEVICE_CHECK" in
  NX729J|NX729S) ;;
  *)
    echo "ERROR: Refusing build for '$DEVICE_CHECK'. This tree builds exclusively for Nubia RedMagic 8 Pro (NX729J/NX729S, SM8550, ${GKI_FAMILY})." >&2
    exit 1
    ;;
esac

case "$VARIANT" in
  sukisu-nova-susfs|vanilla) ;;
  *) echo "ERROR: --variant must be 'sukisu-nova-susfs' or 'vanilla' (got: $VARIANT)" >&2; exit 2 ;;
esac

if [ -z "$STOCK_TAG" ]; then
  case "$OS_PATCH_LEVEL" in
    2024-11) STOCK_TAG="android13-5.15-2024-11_r4" ;;
    2023-07) STOCK_TAG="android13-5.15-2023-07_r3" ;;
  esac
fi

retry() {
  local n=0
  until [ "$n" -ge 5 ]; do
    "$@" && return 0
    n=$((n + 1))
    echo "[!] Retry $n/5 failed for: $*" >&2
    sleep 5
  done
  return 1
}

mkdir -p "$WORK_DIR" "$OUT_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
KERNEL_WS="$WORK_DIR/kernel"
LEGACY_OUT="$WORK_DIR/out-${VARIANT}"
export PATH="$WORK_DIR/bin:$PATH"

# 1. Static repo validation
bash "$REPO_ROOT/scripts/verify.sh" --static

# 2. Sync AOSP GKI 5.15 workspace
if [ "$SKIP_SYNC" != "true" ]; then
  SETUP_ARGS=(--device "$DEVICE_CHECK" --patch-level "$OS_PATCH_LEVEL" --work-dir "$WORK_DIR")
  [ -n "$STOCK_TAG" ] && SETUP_ARGS+=(--stock-tag "$STOCK_TAG")
  bash "$REPO_ROOT/scripts/setup.sh" "${SETUP_ARGS[@]}"
fi

COMMON="$KERNEL_WS/common"
[ -d "$COMMON" ] || { echo "ERROR: $COMMON missing" >&2; exit 1; }

# Verify synced kernel family is strictly 5.15.x
K_VER="$(awk '/^VERSION =/{print $3; exit}' "$COMMON/Makefile")"
K_PATCH="$(awk '/^PATCHLEVEL =/{print $3; exit}' "$COMMON/Makefile")"
K_SUB="$(awk '/^SUBLEVEL =/{print $3; exit}' "$COMMON/Makefile")"
KERNEL_FULL_VER="${K_VER}.${K_PATCH}.${K_SUB}"
if [ "${K_VER}.${K_PATCH}" != "5.15" ]; then
  echo "ERROR: Synced kernel version ${KERNEL_FULL_VER} is not 5.15.x! Refusing mismatched GKI family for NX729J." >&2
  exit 1
fi

KMI_GEN="$(grep -h '^KMI_GENERATION=' "$COMMON/build.config.common" "$COMMON/build.config.constants" 2>/dev/null | head -n1 | cut -d= -f2 || true)"
KERNEL_SOURCE_COMMIT="$(git -C "$COMMON" rev-parse HEAD 2>/dev/null || echo unknown)"
echo "[+] Synced GKI kernel: ${KERNEL_FULL_VER} (${GKI_FAMILY}, KMI=${KMI_GEN:-unknown}, commit=${KERNEL_SOURCE_COMMIT:0:12})"

# 3. Deterministic build timestamp from AOSP common commit
COMMIT_EPOCH="$(git -C "$COMMON" log -1 --pretty=%ct 2>/dev/null || true)"
if [[ "$COMMIT_EPOCH" =~ ^[0-9]+$ ]] && [ "$COMMIT_EPOCH" -gt 0 ]; then
  export SOURCE_DATE_EPOCH="$COMMIT_EPOCH"
elif [[ "$OS_PATCH_LEVEL" =~ ^[0-9]{4}-[0-9]{2}$ ]]; then
  export SOURCE_DATE_EPOCH="$(date -u -d "${OS_PATCH_LEVEL}-05 04:20:00 UTC" +%s)"
else
  export SOURCE_DATE_EPOCH="$(date -u +%s)"
fi
export KBUILD_BUILD_TIMESTAMP="$(LC_ALL=C date -u -d "@${SOURCE_DATE_EPOCH}")"
export KBUILD_BUILD_USER="build-user"
export KBUILD_BUILD_HOST="build-host"
export KBUILD_BUILD_VERSION="1"
export GIT_AUTHOR_DATE="$(date -u -d "@${SOURCE_DATE_EPOCH}" '+%Y-%m-%dT%H:%M:%SZ')"
export GIT_COMMITTER_DATE="$GIT_AUTHOR_DATE"
echo "[*] Build timestamp: $KBUILD_BUILD_TIMESTAMP (epoch=$SOURCE_DATE_EPOCH)"

# 4. Host GLIBC >= 2.38 resolve_btfids fix
GLIBC_VER="$(ldd --version 2>/dev/null | head -n1 | awk '{print $NF}' || echo 0)"
if [ "$(printf '%s\n' "2.38" "$GLIBC_VER" | sort -V | head -n1)" = "2.38" ]; then
  BTF_MK="$COMMON/tools/bpf/resolve_btfids/Makefile"
  if [ -f "$BTF_MK" ] && grep -q '\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)' "$BTF_MK"; then
    sed -i '/\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)/s//$(Q)$(MAKE) -C $(SUBCMD_SRC) EXTRA_CFLAGS="$(CFLAGS)" OUTPUT=$(abspath $(dir $@))\/ $(abspath $@)/' "$BTF_MK"
    echo "[+] Applied GLIBC >= 2.38 EXTRA_CFLAGS fix to resolve_btfids/Makefile"
  fi
fi

# 5. Initialize NX729J Kconfig fragment
FRAG_FILE="$COMMON/nx729j_defconfig.fragment"
: > "$FRAG_FILE"
(
  cd "$COMMON"
  python3 "$REPO_ROOT/patches/append_fragment.py" \
    "$REPO_ROOT/config/nx729j_gki.fragment" \
    --dest "$FRAG_FILE" \
    --label nx729j-gki-base
)

# 6. Integrate SukiSU-Nova (official builtin branch, UAPI 7) + SUSFS v2.4.0 inline hooks
KSU_VERSION=""
KSU_TAG=""
KSU_RESOLVED_COMMIT=""
KSU_UPSTREAM_BASE=""
SUSFS_VERSION=""
SUSFS_RESOLVED_COMMIT=""
AUTORUN_SHA256=""

if [ "$VARIANT" = "sukisu-nova-susfs" ]; then
  echo "=================================================================="
  echo "[*] Integrating SukiSU-Nova (builtin / UAPI 7) at ${NOVA_COMMIT} + SUSFS v2.4.0"
  echo "=================================================================="
  cd "$KERNEL_WS"

  NOVA_DIR="$KERNEL_WS/SukiSU-Nova"
  rm -rf "$NOVA_DIR" "$COMMON/drivers/kernelsu"
  retry git clone --branch "$NOVA_BRANCH" "$NOVA_REPO_URL" "$NOVA_DIR"
  if [ -n "$NOVA_COMMIT" ] && [ "$NOVA_COMMIT" != "latest" ]; then
    if ! git -C "$NOVA_DIR" cat-file -e "${NOVA_COMMIT}^{commit}" 2>/dev/null; then
      retry git -C "$NOVA_DIR" fetch origin "$NOVA_COMMIT"
    fi
    git -C "$NOVA_DIR" checkout --detach "$NOVA_COMMIT"
  fi
  KSU_RESOLVED_COMMIT="$(git -C "$NOVA_DIR" rev-parse HEAD)"
  [ "$KSU_RESOLVED_COMMIT" = "$NOVA_COMMIT" ] || { echo "ERROR: SukiSU-Nova checkout mismatch: $KSU_RESOLVED_COMMIT" >&2; exit 1; }
  KSU_TAG="$(git -C "$NOVA_DIR" describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || echo v3.0.0)"

  # Pin kernel-side SukiSU version code (35207) and full version string; neutralise the
  # release metadata network lookup so the build is deterministic and offline-safe.
  VERSION_MK="$NOVA_DIR/kernel/kbuild-config/version.mk"
  python3 - "$VERSION_MK" "$KSU_VERSION_EXPECTED" "$KSU_TAG" "$KSU_RESOLVED_COMMIT" <<'PY'
import re, sys
p, ver, tag, sha = sys.argv[1:5]
s = open(p, encoding="utf-8").read()
s, n1 = re.subn(r"^KSU_VERSION\s*:=.*$", f"KSU_VERSION     := {ver}", s, count=1, flags=re.M)
s, n2 = re.subn(r"^KSU_VERSION_FULL\s*:=.*$", f"KSU_VERSION_FULL := {tag}-SukiSU-Nova-{sha[:8]}", s, count=1, flags=re.M)
s, n3 = re.subn(r"^CURL_BIN\s*:=.*$", "CURL_BIN := false", s, count=1, flags=re.M)
if (n1, n2, n3) != (1, 1, 1):
    sys.exit(f"ERROR: unexpected version.mk block (n1={n1}, n2={n2}, n3={n3})")
open(p, "w", encoding="utf-8").write(s)
print(f"[+] Pinned KSU_VERSION={ver}; full={tag}-SukiSU-Nova-{sha[:8]}")
PY
  grep -q "^KSU_VERSION     := ${KSU_VERSION_EXPECTED}$" "$VERSION_MK" \
    || { echo "ERROR: KSU_VERSION pin failed" >&2; exit 1; }

  UAPI_HDR="$NOVA_DIR/uapi/supercall.h"
  DETECTED_UAPI="$(sed -nE 's|^#define KERNEL_SU_UAPI_VERSION ([0-9]+).*$|\1|p' "$UAPI_HDR" | head -n1 || true)"
  echo "[+] SukiSU-Nova commit : ${KSU_RESOLVED_COMMIT} (UAPI ${DETECTED_UAPI})"
  [ "$DETECTED_UAPI" = "$KSU_UAPI_VERSION" ] || { echo "ERROR: SukiSU-Nova UAPI ${DETECTED_UAPI} != expected ${KSU_UAPI_VERSION}" >&2; exit 1; }
  KSU_VERSION="$KSU_VERSION_EXPECTED"

  # Built-in integration (same driver layout as upstream KernelSU).
  REL_KSU="$(realpath --relative-to="$COMMON/drivers" "$NOVA_DIR/kernel")"
  ln -s "$REL_KSU" "$COMMON/drivers/kernelsu"
  grep -q 'obj-$(CONFIG_KSU) += kernelsu/' "$COMMON/drivers/Makefile" \
    || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$COMMON/drivers/Makefile"
  grep -q 'source "drivers/kernelsu/Kconfig"' "$COMMON/drivers/Kconfig" \
    || sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' "$COMMON/drivers/Kconfig"

  # Port the original kernelsu.ko Autorun self-deploy to the built-in kernel:
  # embed the exact 143,824-byte adb/autorun ELF, release it at post-fs-data,
  # set its u:r:ksu:s0 label and register/start the original init.rc service.
  echo "[*] Installing Autorun self-deploy bridge (original 143,824-byte payload)"
  python3 "$REPO_ROOT/patches/install_autorun.py" \
    --nova-dir "$NOVA_DIR" \
    --payload "$REPO_ROOT/autorun/autorun.bin"
  AUTORUN_SHA256="$(sha256sum "$REPO_ROOT/autorun/autorun.bin" | awk '{print $1}')"
  echo "[+] Autorun payload sha256: ${AUTORUN_SHA256}"

  # SUSFS v2.4.0 core + GKI android13-5.15 patch (vendored from simonpunk/susfs4ksu
  # gki-android13-5.15 @ 938c1b80 with pershoot's two coexistence fixes applied to fs/susfs.c).
  echo "[*] Applying SUSFS v2.4.0 kernel patch + inline KSU hooks"
  SUSFS_SRC="$REPO_ROOT/susfs"
  SUSFS_PATCH="50_add_susfs_in_gki-${GKI_FAMILY}.patch"
  cp "$SUSFS_SRC/fs/"* "$COMMON/fs/"
  cp "$SUSFS_SRC/include/linux/"* "$COMMON/include/linux/"
  cp "$SUSFS_SRC/$SUSFS_PATCH" "$COMMON/$SUSFS_PATCH"
  cd "$COMMON"
  python3 "$REPO_ROOT/patches/susfs_guard_priority_helpers.py" fs/susfs.c
  if ! grep -q 'i_user_ns' include/linux/fs.h; then
    python3 "$REPO_ROOT/patches/susfs_idmap_compat.py" fs/susfs.c
  fi
  python3 "$REPO_ROOT/patches/susfs_restore_context.py" "$SUSFS_PATCH" "$COMMON"
  patch -p1 < "$SUSFS_PATCH"
  python3 "$REPO_ROOT/patches/susfs_fdinfo_fanotify_arity.py" "$COMMON"
  python3 "$REPO_ROOT/patches/harden_susfs_fsnotify.py" "$COMMON"
  echo "[*] Applying SukiSU-Nova <-> SUSFS SELinux-hide compatibility fixes"
  python3 "$REPO_ROOT/patches/nova_selinux_hide_susfs_compat.py" "$COMMON" "$NOVA_DIR"
  echo "[*] Hiding built-in kernelsu sysfs module directory (/sys/module/kernelsu)"
  python3 "$REPO_ROOT/patches/nova_hide_sysfs_module.py" "$NOVA_DIR"
  if grep -q 'VMA_PAD_START(' fs/proc/task_mmu.c && ! grep -qE '#include <linux/pgsize_migration(_inline)?\.h>|define VMA_PAD_START' fs/proc/task_mmu.c; then
    sed -i '1a #ifndef VMA_PAD_START\n#define VMA_PAD_START(vma) ((vma)->vm_end)\n#endif' fs/proc/task_mmu.c
    echo "[+] Added VMA_PAD_START fallback in fs/proc/task_mmu.c"
  fi
  rm -f "$SUSFS_PATCH"
  SUSFS_VERSION="$(grep -E '^#define SUSFS_VERSION' include/linux/susfs.h | awk '{print $3}' | tr -d '"')"
  SUSFS_RESOLVED_COMMIT="$SUSFS_BASE_COMMIT"
  echo "[+] SUSFS_VERSION: ${SUSFS_VERSION} (base ${SUSFS_RESOLVED_COMMIT})"
  REJ_FILES="$(find "$COMMON" -name '*.rej' 2>/dev/null || true)"
  if [ -n "$REJ_FILES" ]; then
    echo "ERROR: SUSFS patch rejects detected:" >&2
    echo "$REJ_FILES" >&2
    exit 1
  fi

  python3 "$REPO_ROOT/patches/append_fragment.py" \
    "$REPO_ROOT/config/sukisu_nova.fragment" \
    --dest "$FRAG_FILE" \
    --label sukisu-nova-susfs
fi

(
  cd "$COMMON"
  python3 "$REPO_ROOT/patches/append_fragment.py" --prune --dest "$FRAG_FILE"
)

# 7. Optional kernel branding
if [ -n "$BRAND_NAME" ]; then
  cd "$COMMON"
  if [ "$KEEP_KMI" = "true" ] && [ -n "$KMI_GEN" ]; then
    if grep -q 'scm_version}"' scripts/setlocalversion; then
      sed -i '$d' scripts/setlocalversion
      echo "echo \"${K_VER}.${K_PATCH}.${K_SUB}-android13-${KMI_GEN}-${BRAND_NAME}\"" >> scripts/setlocalversion
    else
      sed -i '$d' scripts/setlocalversion
      echo "echo \"-${BRAND_NAME}\"" >> scripts/setlocalversion
    fi
  else
    sed -i '$d' scripts/setlocalversion
    echo "echo \"${K_VER}.${K_PATCH}.${K_SUB}-android13-${BRAND_NAME}\"" >> scripts/setlocalversion
  fi
  chmod +x scripts/setlocalversion
fi

# 8. Remove protected exports (if any) & strip -dirty from setlocalversion
cd "$KERNEL_WS"
rm -rf common/android/abi_gki_protected_exports_*
sed -i 's/-dirty//' common/scripts/setlocalversion

BUILD_CFG="$COMMON/build.config.gki.aarch64"
if [ -f "$BUILD_CFG" ] && ! grep -q 'NX729J reproducible timestamp' "$BUILD_CFG"; then
  printf '\n# NX729J reproducible timestamp\nexport SOURCE_DATE_EPOCH=%q\nexport KBUILD_BUILD_TIMESTAMP=%q\n' \
    "$SOURCE_DATE_EPOCH" "$KBUILD_BUILD_TIMESTAMP" >> "$BUILD_CFG"
fi

git -C "$COMMON" add -A
git -C "$COMMON" diff --cached --quiet || git -C "$COMMON" commit -q -m "NX729J: Integrate ${VARIANT} (clean stamp)"

# 9. Compile GKI 5.15 kernel via AOSP legacy build/build.sh (ThinLTO)
echo "=================================================================="
echo "[*] Compiling ${GKI_FAMILY} (${KERNEL_FULL_VER}) for NX729J via legacy build/build.sh (ThinLTO)"
echo "=================================================================="
cd "$KERNEL_WS"
rm -rf "$LEGACY_OUT"
mkdir -p "$LEGACY_OUT"
cp "$REPO_ROOT/config/legacy-fragment.config" "$KERNEL_WS/legacy-fragment.config"

BUILD_START="$(date +%s)"
BUILD_CONFIG_FRAGMENTS="legacy-fragment.config" \
BUILD_GKI_ARTIFACTS="" \
BUILD_GKI_CERTIFICATION_TOOLS=0 \
BUILD_SYSTEM_DLKM=0 \
SKIP_VENDOR_BOOT=1 \
SKIP_EXT_MODULES=1 \
SKIP_CP_KERNEL_HDR=1 \
OUT_DIR="$LEGACY_OUT" \
LTO=thin \
BUILD_CONFIG="common/build.config.gki.aarch64" \
build/build.sh -j"$(nproc)"
echo "[+] Legacy build/build.sh succeeded in $(( $(date +%s) - BUILD_START ))s"

IMAGE_PATH="$LEGACY_OUT/dist/Image"
[ -f "$IMAGE_PATH" ] || { echo "ERROR: Built Image not found at $IMAGE_PATH" >&2; exit 1; }

CONFIG_OUT="$LEGACY_OUT/common/.config"
if [ ! -f "$CONFIG_OUT" ]; then
  CONFIG_OUT="$(find "$LEGACY_OUT" -maxdepth 4 -name .config -type f 2>/dev/null | head -n1 || true)"
fi
[ -f "$CONFIG_OUT" ] || { echo "ERROR: Built .config not found under $LEGACY_OUT" >&2; exit 1; }
cp "$CONFIG_OUT" "$OUT_DIR/built.config"

# 10. Post-build verification & strict zero-drift XML ABI gate
bash "$REPO_ROOT/scripts/verify.sh" \
  --post-build \
  --kernel-ws "$KERNEL_WS" \
  --legacy-out "$LEGACY_OUT" \
  --image "$IMAGE_PATH" \
  --config "$CONFIG_OUT" \
  --fragment "$FRAG_FILE" \
  --variant "$VARIANT" \
  --out-dir "$OUT_DIR"

BUILT_UTS="$(strings "$IMAGE_PATH" | grep -E "^Linux version ${K_VER}\.${K_PATCH}\." | head -n1 || true)"
echo "[+] Built kernel banner: ${BUILT_UTS:-unknown}"

# 11. Package AnyKernel3 ZIP, Image.gz, AVB v4 boot.img (os_version=0), and SHA256SUMS.txt
bash "$REPO_ROOT/scripts/package.sh" \
  --image "$IMAGE_PATH" \
  --out-dir "$OUT_DIR" \
  --kernel-ver "$KERNEL_FULL_VER" \
  --variant "$VARIANT" \
  --patch-level "$OS_PATCH_LEVEL" \
  --ksu-version "$KSU_VERSION" \
  --ksu-tag "$KSU_TAG" \
  --ksu-uapi-version "$KSU_UAPI_VERSION" \
  --susfs-version "$SUSFS_VERSION" \
  --kernel-ws "$KERNEL_WS" \
  --build-boot-img "$BUILD_BOOT_IMG"

{
  printf 'DEVICE=%q\n' "$TARGET_DEVICE"
  printf 'GKI_FAMILY=%q\n' "$GKI_FAMILY"
  printf 'KERNEL_FULL_VER=%q\n' "$KERNEL_FULL_VER"
  printf 'OS_PATCH_LEVEL=%q\n' "$OS_PATCH_LEVEL"
  printf 'STOCK_TAG=%q\n' "$STOCK_TAG"
  printf 'KMI_GEN=%q\n' "$KMI_GEN"
  printf 'VARIANT=%q\n' "$VARIANT"
  printf 'KERNEL_SOURCE_COMMIT=%q\n' "$KERNEL_SOURCE_COMMIT"
  printf 'KSU_VERSION=%q\n' "$KSU_VERSION"
  printf 'KSU_TAG=%q\n' "$KSU_TAG"
  printf 'KSU_UAPI_VERSION=%q\n' "$KSU_UAPI_VERSION"
  printf 'KSU_COMMIT=%q\n' "$KSU_RESOLVED_COMMIT"
  printf 'KSU_UPSTREAM_BASE=%q\n' "$KSU_UPSTREAM_BASE"
  printf 'SUSFS_VERSION=%q\n' "$SUSFS_VERSION"
  printf 'SUSFS_COMMIT=%q\n' "$SUSFS_RESOLVED_COMMIT"
  printf 'AUTORUN_DEPLOY=%q\n' "builtin-post-fs-data-initrc-service"
  printf 'AUTORUN_PAYLOAD_SHA256=%q\n' "$AUTORUN_SHA256"
  printf 'BUILT_UTS=%q\n' "$BUILT_UTS"
} > "$OUT_DIR/build_metadata.env"

echo "=================================================================="
echo "[+] NX729J build & verification complete. Artifacts in $OUT_DIR:"
ls -lh "$OUT_DIR"
echo "=================================================================="
