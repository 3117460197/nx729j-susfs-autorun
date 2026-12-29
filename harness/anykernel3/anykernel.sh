### AnyKernel3 Ramdisk Mod Script
## osm0sis @ xda-developers
## Adapted for Nubia RedMagic 8 Pro (NX729J / NX729S / SM8550 / kalama) — Android 13/14 GKI 5.15

### AnyKernel setup
properties() { '
kernel.string=NX729J Android 13-15 GKI 5.15 (SukiSU-Nova 35207-7 + SUSFS + Autorun)
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
do.check_boot_version=0
device.name1=NX729J
device.name2=NX729S
device.name3=kalama
device.name4=REDMAGIC 8 Pro
device.name5=REDMAGIC 8S Pro
device.name6=nx729j
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
keycheck.timeout=10
'; } # end properties

### AnyKernel install
## Android 13/14 GKI 2.0 partition layout on NX729J (SM8550):
##   boot_a/b        -> Header v4 (os_version=0 ABL), 96 MiB, uncompressed ARM64 Image [TARGET]
##   init_boot_a/b   -> Generic Android ramdisk (8 MiB) [UNTOUCHED]
##   vendor_boot_a/b -> DTB + vendor ramdisk + early modules (96 MiB) [UNTOUCHED]
##   dtbo_a/b        -> Device tree overlays (24 MiB) [UNTOUCHED]
block=boot
is_slot_device=auto
ramdisk_compression=auto
patch_vbmeta_flag=auto
no_magisk_check=1

. tools/ak3-core.sh

running_kver="$(cat /proc/version | awk '{print $3}')"
kver_short="$(printf '%s' "$running_kver" | awk -F'-' '{print $1}')"
dev_model="$(getprop ro.product.model 2>/dev/null || true)"
dev_name="$(getprop ro.product.device 2>/dev/null || true)"
dev_platform="$(getprop ro.board.platform 2>/dev/null || true)"
active_slot="$(getprop ro.boot.slot_suffix 2>/dev/null || true)"

ui_print " "
ui_print "  Device   : ${dev_model:-unknown} (${dev_name:-unknown} / ${dev_platform:-unknown})"
ui_print "  Slot     : ${active_slot:-auto}"
ui_print "  Running  : ${running_kver:-unknown}"

if [ -f "$AKHOME/build_info.txt" ]; then
  while IFS= read -r line; do
    ui_print "  $line"
  done < "$AKHOME/build_info.txt"
fi

# Strictly enforce GKI 5.15 compatibility
case "$kver_short" in
  5.15.*)
    ui_print "  GKI 5.15 : OK ($kver_short)"
    ;;
  *)
    abort "  ERROR: Running kernel ($kver_short) is not GKI 5.15.x! Aborting to prevent bootloop."
    ;;
esac

# Check KMI generation parity (android13-8)
running_kmi="$(printf '%s' "$running_kver" | sed -n 's/.*-\(android13-[0-9][0-9]*\).*/\1/p')"
target_kmi="$(grep -ao 'Linux version 5\.15\.[0-9]*-android13-[0-9]*' "$AKHOME/Image" 2>/dev/null | head -n1 | sed -n 's/.*-\(android13-[0-9][0-9]*\).*/\1/p' || true)"
if [ -n "$running_kmi" ] && [ -n "$target_kmi" ] && [ "$running_kmi" != "$target_kmi" ]; then
  ui_print "  WARNING  : Running KMI ($running_kmi) != Image KMI ($target_kmi)!"
  ui_print "             Stock vendor .ko modules require matching KMI generation."
fi

case "${dev_name}:${dev_platform}:${dev_model}" in
  *NX729J*|*NX729S*|*nx729j*|*nx729s*|*kalama*|*8\ Pro*|*8S\ Pro*)
    ui_print "  Target   : RedMagic 8 Pro (NX729J / SM8550) verified"
    ;;
  *)
    ui_print "  WARNING  : Non-NX729J prop detected; proceeding only because GKI 5.15.x matched."
    ;;
esac

# Automatic backup of original active boot partition before writing
backup_dir=""
for candidate in /sdcard/Download /data/media/0/Download /tmp; do
  if [ -d "$candidate" ] && [ -w "$candidate" ]; then
    backup_dir="$candidate"
    break
  fi
done
if [ -n "$backup_dir" ] && [ -e "$block" ]; then
  backup_file="${backup_dir}/NX729J_backup_boot${active_slot}_$(date +%Y%m%d_%H%M%S).img"
  ui_print "  Backup   : Saving stock boot partition to $backup_file"
  if dd if="$block" of="$backup_file" bs=4096 2>/dev/null; then
    ui_print "  Backup   : OK ($(wc -c < "$backup_file" 2>/dev/null || echo '?') bytes)"
  else
    ui_print "  WARNING  : Could not write automatic backup to $backup_file (ensure you have a PC backup!)"
  fi
fi

split_boot

if [ -f "$SPLITIMG/ramdisk.cpio" ]; then
  ui_print "  Mode     : Boot image with ramdisk -> unpack_ramdisk + write_boot"
  unpack_ramdisk
  write_boot
else
  ui_print "  Mode     : Pure GKI v4 boot (ramdisk in init_boot) -> flash_boot"
  flash_boot
fi

ui_print " "
ui_print "  Done! Reboot system and open SukiSU-Nova Manager."
ui_print "  Recovery : If bootloop occurs, flash your backed-up boot.img via:"
ui_print "             fastboot flash boot${active_slot:-_a} <backup_boot.img>"
ui_print "  Repo     : https://github.com/Only7rb-coder/android_kernel_nubia_NX729J_KernelSU-Next_SUSFS"
ui_print " "
