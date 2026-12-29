#!/usr/bin/env bash
# Package compiled ARM64 GKI 5.15 Image for Nubia RedMagic 8 Pro (NX729J) into:
#   - AnyKernel3 flashable ZIP (slot-aware, automatic stock boot backup)
#   - Compressed Image.gz
#   - Pure GKI Header v4 boot.img (os_version=0 for SM8550 ABL) with AVB hash footer (96 MiB)
#   - SHA256SUMS.txt
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

IMAGE_PATH=""
OUT_DIR=""
KERNEL_FULL_VER=""
VARIANT="sukisu-nova-susfs"
OS_PATCH_LEVEL="2024-11"
KSU_VERSION=""
KSU_TAG=""
KSU_UAPI_VERSION="7"
SUSFS_VERSION=""
KERNEL_WS=""
BUILD_BOOT_IMG="true"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image) IMAGE_PATH="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --kernel-ver) KERNEL_FULL_VER="$2"; shift 2 ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --patch-level) OS_PATCH_LEVEL="$2"; shift 2 ;;
    --ksu-version) KSU_VERSION="$2"; shift 2 ;;
    --ksu-tag) KSU_TAG="$2"; shift 2 ;;
    --ksu-uapi-version) KSU_UAPI_VERSION="$2"; shift 2 ;;
    --susfs-version) SUSFS_VERSION="$2"; shift 2 ;;
    --kernel-ws) KERNEL_WS="$2"; shift 2 ;;
    --build-boot-img) BUILD_BOOT_IMG="$2"; shift 2 ;;
    *) echo "ERROR: Unknown arg: $1" >&2; exit 2 ;;
  esac
done

[ -f "$IMAGE_PATH" ] || { echo "ERROR: Image not found at $IMAGE_PATH" >&2; exit 1; }
[ -n "$OUT_DIR" ] || { echo "ERROR: --out-dir required" >&2; exit 2; }
[ -n "$KERNEL_FULL_VER" ] || { echo "ERROR: --kernel-ver required" >&2; exit 2; }

mkdir -p "$OUT_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

case "$VARIANT" in
  sukisu-nova-susfs) TAG_SUFFIX="SUKISU_NOVA_SUSFS" ;;
  vanilla)     TAG_SUFFIX="Vanilla" ;;
  *)          TAG_SUFFIX="$VARIANT" ;;
esac

if [ "$VARIANT" = "sukisu-nova-susfs" ]; then
  ZIP_NAME="AK3_NX729J_SukiSU_Nova_${KSU_VERSION:-35207}-${KSU_UAPI_VERSION:-7}_SUSFS_Autorun_${KERNEL_FULL_VER}.zip"
  TAG_SUFFIX="SUKISU_NOVA_SUSFS_AUTORUN"
else
  ZIP_NAME="AK3_NX729J_Android13_${KERNEL_FULL_VER}_${TAG_SUFFIX}.zip"
fi
IMG_GZ_NAME="Image_NX729J_${KERNEL_FULL_VER}_${TAG_SUFFIX}.gz"
BOOT_IMG_NAME="boot_NX729J_Android13_${KERNEL_FULL_VER}_${TAG_SUFFIX}.img"

cp -a "$REPO_ROOT/anykernel3/." "$WORK/ak3/"
cp "$IMAGE_PATH" "$WORK/ak3/Image"

{
  echo "Device   : Nubia RedMagic 8 Pro (NX729J / SM8550 / kalama)"
  echo "Kernel   : ${KERNEL_FULL_VER}-android13 (${OS_PATCH_LEVEL}, 4K GKI)"
  echo "Variant  : ${TAG_SUFFIX}"
  if [ "$VARIANT" = "sukisu-nova-susfs" ]; then
    echo "SukiSU   : Nova ${KSU_TAG:-v3.0.0} builtin (code ${KSU_VERSION:-35207}, UAPI v${KSU_UAPI_VERSION:-7})"
    echo "SUSFS    : ${SUSFS_VERSION:-v2.4.0} (inline KSU hooks, SUS_PATH/SUS_MOUNT/SUS_KSTAT/SPOOF_UNAME/OPEN_REDIRECT/SUS_MAP)"
    echo "Autorun  : original 143,824-byte adb/autorun embedded; self-deploy at post-fs-data; service mybinary at boot_completed"
  else
    echo "Root     : None (Vanilla GKI)"
  fi
  if [[ "${SOURCE_DATE_EPOCH:-}" =~ ^[0-9]+$ ]]; then
    echo "Built    : $(LC_ALL=C date -u -d "@${SOURCE_DATE_EPOCH}" '+%Y-%m-%d %H:%M UTC')"
  else
    echo "Built    : $(LC_ALL=C date -u '+%Y-%m-%d %H:%M UTC')"
  fi
} > "$WORK/ak3/build_info.txt"

chmod 0755 "$WORK/ak3/anykernel.sh" "$WORK/ak3/META-INF/com/google/android/update-binary"
chmod 0755 "$WORK/ak3/tools/"*

echo "[*] Creating AnyKernel3 zip: $ZIP_NAME"
(
  cd "$WORK/ak3"
  zip -r9 "$OUT_DIR/$ZIP_NAME" . -x '*.git*'
)

echo "[*] Creating compressed kernel image: $IMG_GZ_NAME"
gzip -9 -c "$IMAGE_PATH" > "$OUT_DIR/$IMG_GZ_NAME"

if [ "$BUILD_BOOT_IMG" = "true" ]; then
  echo "[*] Packing pure GKI v4 boot.img (os_version=0 for SM8550 ABL): $BOOT_IMG_NAME"
  PATCH_YM="$OS_PATCH_LEVEL"
  [[ "$PATCH_YM" =~ ^[0-9]{4}-[0-9]{2}$ ]] || PATCH_YM="$(date -u +%Y-%m)"
  python3 "$REPO_ROOT/scripts/mkbootimg_v4.py" "$IMAGE_PATH" "$OUT_DIR/$BOOT_IMG_NAME"

  AVBTOOL=""
  if [ -n "$KERNEL_WS" ] && [ -d "$KERNEL_WS" ]; then
    AVBTOOL="$(find "$KERNEL_WS/prebuilts" "$KERNEL_WS/build" "$KERNEL_WS/external" \
      -maxdepth 6 \( -name avbtool -o -name avbtool.py \) -type f 2>/dev/null | head -n1 || true)"
  fi
  if [ -z "$AVBTOOL" ] && command -v avbtool >/dev/null 2>&1; then
    AVBTOOL="$(command -v avbtool)"
  fi

  if [ -n "$AVBTOOL" ]; then
    echo "[*] Applying AVB hash footer (96 MiB, ALGORITHM NONE) using $AVBTOOL"
    AVB_RUNNER=("$AVBTOOL")
    [[ "$AVBTOOL" == *.py ]] && AVB_RUNNER=(python3 "$AVBTOOL")
    "${AVB_RUNNER[@]}" add_hash_footer \
      --image "$OUT_DIR/$BOOT_IMG_NAME" \
      --partition_name boot \
      --partition_size 100663296 \
      --algorithm NONE \
      --prop "com.android.build.boot.os_version:13" \
      --prop "com.android.build.boot.security_patch:${PATCH_YM}-05"
    echo "[+] AVB hash footer applied to $BOOT_IMG_NAME"
  else
    echo "[!] avbtool not found; $BOOT_IMG_NAME left as unsigned GKI v4 boot image (prefer AnyKernel3 ZIP)"
  fi
fi

echo "[*] Generating SHA256SUMS.txt"
(
  cd "$OUT_DIR"
  SUM_FILES=("$ZIP_NAME" "$IMG_GZ_NAME")
  [ -f "$BOOT_IMG_NAME" ] && SUM_FILES+=("$BOOT_IMG_NAME")
  sha256sum "${SUM_FILES[@]}" > SHA256SUMS.txt
  sha256sum -c SHA256SUMS.txt
)

echo "[+] Packaging complete in $OUT_DIR"
