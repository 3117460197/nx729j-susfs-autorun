#!/usr/bin/env bash
# Static repository validator and post-build kernel/ABI verification suite for NX729J (android13-5.15).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="static"
KERNEL_WS=""
LEGACY_OUT=""
IMAGE_PATH=""
CONFIG_OUT=""
FRAG_FILE=""
VARIANT="sukisu-nova-susfs"
OUT_DIR=""

usage() {
  cat <<'EOF'
Usage:
  scripts/verify.sh --static
  scripts/verify.sh --post-build --kernel-ws <dir> --legacy-out <dir> --image <Image> --config <.config> --fragment <frag> --variant <sukisu-nova-susfs|vanilla> --out-dir <dir>
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --static) MODE="static"; shift ;;
    --post-build) MODE="post-build"; shift ;;
    --kernel-ws) KERNEL_WS="$2"; shift 2 ;;
    --legacy-out) LEGACY_OUT="$2"; shift 2 ;;
    --image) IMAGE_PATH="$2"; shift 2 ;;
    --config) CONFIG_OUT="$2"; shift 2 ;;
    --fragment) FRAG_FILE="$2"; shift 2 ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

run_static() {
  echo "[*] Running NX729J static verification..."
  python3 - "$REPO_ROOT/config/targets.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
assert cfg["device"]["model"] == "NX729J", "Expected device.model == NX729J"
assert cfg["version"] == "android13-5.15", "Expected version == android13-5.15"
assert cfg["device"]["page_size"] == "4k", "Expected 4k page size"
assert cfg["device"]["boot_header_version"] == 4, "Expected boot header v4"
assert cfg["device"]["boot_header_os_version"] == 0, "Expected os_version == 0 for SM8550 ABL"
assert cfg["device"]["boot_partition_size"] == 100663296, "Expected 96 MiB boot partition"
print("[+] config/targets.json validated (NX729J / SM8550 / android13-5.15 / 4K / Header v4 / os_version=0 / 96 MiB)")
PY

  for shf in "$REPO_ROOT"/scripts/*.sh "$REPO_ROOT"/anykernel3/anykernel.sh "$REPO_ROOT"/config/legacy-fragment.config; do
    bash -n "$shf"
  done
  echo "[+] Shell syntax verified (bash -n)"

  for pyf in "$REPO_ROOT"/scripts/*.py "$REPO_ROOT"/patches/*.py; do
    python3 -m py_compile "$pyf"
  done
  echo "[+] Python syntax verified (py_compile)"

  for req in \
    "$REPO_ROOT/LICENSE" \
    "$REPO_ROOT/THIRD_PARTY_NOTICES.md" \
    "$REPO_ROOT/config/nx729j_gki.fragment" \
    "$REPO_ROOT/config/sukisu_nova.fragment" \
    "$REPO_ROOT/config/legacy-fragment.config" \
    "$REPO_ROOT/anykernel3/tools/ak3-core.sh" \
    "$REPO_ROOT/anykernel3/tools/magiskboot" \
    "$REPO_ROOT/anykernel3/META-INF/com/google/android/update-binary"; do
    [ -s "$req" ] || { echo "ERROR: Required file missing or empty: $req" >&2; exit 1; }
  done
  echo "[+] All required repository files present"
}

run_post_build() {
  echo "[*] Running NX729J post-build verification..."
  [ -f "$IMAGE_PATH" ] || { echo "ERROR: Image missing: $IMAGE_PATH" >&2; exit 1; }
  [ -f "$CONFIG_OUT" ] || { echo "ERROR: .config missing: $CONFIG_OUT" >&2; exit 1; }
  [ -n "$KERNEL_WS" ] || { echo "ERROR: --kernel-ws required" >&2; exit 2; }
  [ -n "$OUT_DIR" ] || { echo "ERROR: --out-dir required" >&2; exit 2; }

  python3 - "$IMAGE_PATH" <<'PY'
import sys
data = open(sys.argv[1], "rb").read(64)
if len(data) < 64 or data[56:60] != b"ARMd":
    sys.exit("ERROR: Built Image failed ARM64 Linux header magic check (expected 'ARMd' at offset 56)")
print("[+] ARM64 Linux Image magic (ARMd) verified")
PY

  grep -qx 'CONFIG_ARM64_4K_PAGES=y' "$CONFIG_OUT" || { echo "ERROR: CONFIG_ARM64_4K_PAGES=y missing!" >&2; exit 1; }
  if [ -n "$FRAG_FILE" ] && [ -f "$FRAG_FILE" ]; then
    python3 "$REPO_ROOT/patches/verify_fragment.py" "$FRAG_FILE" --config "$CONFIG_OUT"
  fi

  if [ "$VARIANT" = "sukisu-nova-susfs" ]; then
    grep -qx 'CONFIG_KSU=y' "$CONFIG_OUT" || { echo "ERROR: CONFIG_KSU=y missing from .config" >&2; exit 1; }
    grep -qx 'CONFIG_KSU_SUSFS=y' "$CONFIG_OUT" || { echo "ERROR: CONFIG_KSU_SUSFS=y missing from .config" >&2; exit 1; }
    grep -qx 'CONFIG_KPM=y' "$CONFIG_OUT" || echo "[!] CONFIG_KPM=y not set; SukiSU KPM features disabled"
    KSU_PKG_STRINGS="$(grep -ac 'com.sukisu.nova' "$IMAGE_PATH" || true)"
    KSU_FULL_STRINGS="$(grep -ac 'SukiSU-Nova' "$IMAGE_PATH" || true)"
    SUSFS_STRINGS="$(grep -ac 'susfs' "$IMAGE_PATH" || true)"
    echo "[+] Verified SukiSU-Nova package strings in built Image: $KSU_PKG_STRINGS (full-version strings: $KSU_FULL_STRINGS)"
    echo "[+] Verified SUSFS strings in built Image: $SUSFS_STRINGS"
    [ "${KSU_PKG_STRINGS:-0}" -gt 0 ] || { echo "ERROR: No SukiSU-Nova package strings found in built Image!" >&2; exit 1; }
    [ "${KSU_FULL_STRINGS:-0}" -gt 0 ] || { echo "ERROR: No SukiSU-Nova full version string found in built Image!" >&2; exit 1; }
    [ "${SUSFS_STRINGS:-0}" -gt 0 ] || { echo "ERROR: No SUSFS strings found in built Image!" >&2; exit 1; }

    AUTORUN_BIN="$REPO_ROOT/autorun/autorun.bin"
    [ -f "$AUTORUN_BIN" ] || { echo "ERROR: Autorun payload missing: $AUTORUN_BIN" >&2; exit 1; }
    python3 - "$IMAGE_PATH" "$AUTORUN_BIN" <<'PY'
import hashlib, sys
img = open(sys.argv[1], "rb").read()
blob = open(sys.argv[2], "rb").read()
want = "206cfd3be329410a2875c791a60c43fa67f4d38db2df21c413ca74dd82e24338"
if len(blob) != 143824 or hashlib.sha256(blob).hexdigest() != want:
    sys.exit("ERROR: autorun payload is not the original 143,824-byte binary")
pos = img.find(blob)
if pos < 0:
    sys.exit("ERROR: embedded Autorun payload not found byte-for-byte in built Image")
print(f"[+] Embedded Autorun payload verified byte-for-byte in Image at offset 0x{pos:x}")
PY
    grep -aq 'service mybinary /data/adb/autorun' "$IMAGE_PATH" \
      || { echo "ERROR: Autorun init.rc service entry missing from built Image!" >&2; exit 1; }
    grep -aq 'KernelSU: successfully released autorun binary' "$IMAGE_PATH" \
      || { echo "ERROR: Autorun deploy code missing from built Image!" >&2; exit 1; }
    echo "[+] Autorun init.rc service and deploy code strings verified in built Image"
  fi

  bash "$REPO_ROOT/scripts/abi_gate.sh" "$KERNEL_WS" "$OUT_DIR/build-reports" "${LEGACY_OUT:-$KERNEL_WS/out}"
  echo "[+] Post-build verification PASSED"
}

if [ "$MODE" = "static" ]; then
  run_static
else
  run_post_build
fi
