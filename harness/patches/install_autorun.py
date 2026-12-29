#!/usr/bin/env python3
"""Install the Autorun self-deploy bridge into a SukiSU-Nova kernel checkout.

The original init_boot kernelsu.ko embedded a 143,824-byte aarch64 ELF
(`adb/autorun`, Autorun v3.0.9) and released it to /data/adb/autorun.
This script ports that behaviour to SukiSU-Nova's built-in kernel:

  * embeds the exact original payload as a generated C array;
  * releases /data/adb/autorun once during post-fs-data if it is missing;
  * labels it with the original SELinux context u:r:ksu:s0;
  * appends the original `service mybinary /data/adb/autorun` definition to
    SukiSU-Nova's init.rc and starts it at sys.boot_completed=1;
  * keeps the legacy `norc` and `allow_shell` module parameters working.

Nothing is overwritten: an existing /data/adb/autorun is left untouched.
"""
import argparse
import hashlib
import pathlib
import sys

EXPECTED_LEN = 143824
EXPECTED_SHA256 = "206cfd3be329410a2875c791a60c43fa67f4d38db2df21c413ca74dd82e24338"

AUTORUN_C = r'''// SPDX-License-Identifier: GPL-2.0
/*
 * Autorun self-deploy for the built-in SukiSU-Nova kernel.
 *
 * The original init_boot kernelsu.ko released its embedded 143,824-byte
 * Autorun ELF to /data/adb/autorun, labelled it u:r:ksu:s0 and registered
 * `service mybinary /data/adb/autorun` in init.rc.  This file restores the
 * release+label half for the built-in kernel; the init.rc half lives in
 * runtime/ksud_integration.c.  An existing file is never overwritten.
 */

#include <linux/user_namespace.h>
#include <linux/xattr.h>
#include <linux/fcntl.h>

#define KSU_AUTORUN_PATH "/data/adb/autorun"
#define KSU_AUTORUN_CONTEXT "u:r:ksu:s0"

#include "autorun_blob.c"

static bool ksu_autorun_deployed __read_mostly;

void ksu_autorun_deploy(void)
{
	struct file *fp;
	loff_t pos = 0;
	ssize_t written = 0;
	struct path kp;
	int err;

	if (READ_ONCE(ksu_autorun_deployed))
		return;

	if (!ksu_autorun_payload_len)
		return;

	/*
	 * Runs in the context of `ksud post-fs-data`, after /data is mounted.
	 * O_EXCL gives the same policy as the original module: if the file
	 * exists for any reason, print & skip instead of overwriting it.
	 */
	fp = filp_open(KSU_AUTORUN_PATH, O_WRONLY | O_CREAT | O_EXCL, 0755);
	if (IS_ERR(fp)) {
		err = (int)PTR_ERR(fp);
		if (err == -EEXIST) {
			pr_info("KernelSU: autorun file exists, skipping creation\n");
			WRITE_ONCE(ksu_autorun_deployed, true);
		} else {
			pr_warn("KernelSU: failed to open %s, err: %d\n",
				KSU_AUTORUN_PATH, err);
		}
		return;
	}

	while (written < (ssize_t)ksu_autorun_payload_len) {
		ssize_t n = kernel_write(fp, ksu_autorun_payload + written,
					 (size_t)((ssize_t)ksu_autorun_payload_len - written),
					 &pos);
		if (n <= 0) {
			pr_err("KernelSU: failed to write autorun binary, written: %zd, expected: %u\n",
			       written, ksu_autorun_payload_len);
			filp_close(fp, NULL);
			return;
		}
		written += n;
	}
	filp_close(fp, NULL);

	err = kern_path(KSU_AUTORUN_PATH, 0, &kp);
	if (err) {
		pr_warn("KernelSU: cannot resolve %s for selabel: %d\n",
			KSU_AUTORUN_PATH, err);
	} else {
		err = vfs_setxattr(&init_user_ns, kp.dentry, "security.selinux",
				   KSU_AUTORUN_CONTEXT,
				   sizeof(KSU_AUTORUN_CONTEXT) - 1, 0);
		if (err)
			pr_warn("KernelSU: vfs_setxattr failed for %s, err %d\n",
				KSU_AUTORUN_PATH, err);
		else
			pr_info("KernelSU: set context %s for %s\n",
				KSU_AUTORUN_CONTEXT, KSU_AUTORUN_PATH);
		path_put(&kp);
	}

	WRITE_ONCE(ksu_autorun_deployed, true);
	pr_info("KernelSU: successfully released autorun binary to %s (%u bytes)\n",
		KSU_AUTORUN_PATH, ksu_autorun_payload_len);
}
'''

SERVICE_RC = (
    '\t"service mybinary /data/adb/autorun\\n"\n'
    '\t"    user root\\n"\n'
    '\t"    group root\\n"\n'
    '\t"    seclabel u:r:ksu:s0\\n"\n'
    '\t"    disabled\\n"\n'
    '\t"    oneshot\\n"\n'
    '\t"\\n"\n'
)


def replace_once(text, old, new, label):
    n = text.count(old)
    if n != 1:
        sys.exit(f"ERROR: anchor for {label} matched {n} times (expected 1)")
    return text.replace(old, new, 1)


def make_blob_c(payload):
    lines = []
    for i in range(0, len(payload), 16):
        chunk = payload[i:i + 16]
        lines.append("\t" + ", ".join(f"0x{b:02x}" for b in chunk) + ",")
    return (
        "/* SPDX-License-Identifier: GPL-2.0 */\n"
        "/* Auto-generated from the original adb/autorun; do not edit. */\n"
        "#include <linux/types.h>\n\n"
        "__attribute__((used, aligned(8)))\n"
        "const unsigned char ksu_autorun_payload[] = {\n"
        + "\n".join(lines) + "\n"
        "};\n"
        f"const unsigned int ksu_autorun_payload_len = {len(payload)}u;\n"
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--nova-dir", required=True, help="SukiSU-Nova source checkout")
    ap.add_argument("--payload", required=True, help="original adb/autorun binary")
    args = ap.parse_args()

    nova = pathlib.Path(args.nova_dir)
    kernel = nova / "kernel"
    payload = pathlib.Path(args.payload).read_bytes()
    digest = hashlib.sha256(payload).hexdigest()
    if len(payload) != EXPECTED_LEN or digest != EXPECTED_SHA256:
        sys.exit(f"ERROR: payload mismatch: len={len(payload)} sha256={digest}")
    print(f"[+] Autorun payload verified: {len(payload)} bytes sha256={digest}")

    for required in ("core/init.c", "core/unity.h", "core/boot.c",
                     "runtime/ksud_integration.c", "runtime/boot_event.c"):
        if not (kernel / required).is_file():
            sys.exit(f"ERROR: missing source file {kernel / required}")

    feature = kernel / "feature"
    (feature / "autorun.c").write_text(AUTORUN_C, encoding="utf-8", newline="\n")
    (feature / "autorun_blob.c").write_text(make_blob_c(payload), encoding="utf-8", newline="\n")
    print("[+] wrote kernel/feature/autorun.c and kernel/feature/autorun_blob.c")

    # 1) core/unity.h: include the new unity-build source after mount_hide.c
    p = kernel / "core" / "unity.h"
    s = p.read_text(encoding="utf-8")
    if '#include "feature/autorun.c"' not in s:
        anchor = (
            '#include "feature/avc_spoof.c"\n'
            '#include "feature/uts_spoof.c"\n'
            '#include "feature/mount_hide.c"\n'
        )
        s = replace_once(s, anchor, anchor + '\n#include "feature/autorun.c"\n', "core/unity.h autorun include")
        p.write_text(s, encoding="utf-8", newline="\n")
        print("[+] patched core/unity.h (autorun unity include)")
    else:
        print("[=] core/unity.h already patched")

    # 2) legacy module parameters: norc must exist before ksud_integration.c
    #    is included through unity.h, so define it in core/init.c.
    p = kernel / "core" / "init.c"
    s = p.read_text(encoding="utf-8")
    if "bool ksu_no_custom_rc" not in s:
        anchor = '#include "include/prelude.h"\n\n#include "unity.h"\n'
        new = (
            '#include "include/prelude.h"\n\n'
            'bool ksu_no_custom_rc = false;\n'
            'module_param_named(norc, ksu_no_custom_rc, bool, 0);\n\n'
            '#include "unity.h"\n'
        )
        s = replace_once(s, anchor, new, "core/init.c legacy norc param")
        p.write_text(s, encoding="utf-8", newline="\n")
        print("[+] patched core/init.c (legacy norc module param)")
    else:
        print("[=] core/init.c already patched")

    # allow_shell already exists in include/ksu.h; register the builtin param
    # without colliding with core/module.c's LKM registration.
    p = kernel / "core" / "boot.c"
    s = p.read_text(encoding="utf-8")
    if "module_param(allow_shell" not in s:
        anchor = "static char *spoof_version = NULL;\nstatic char *spoof_release = NULL;\n"
        new = (
            anchor
            + "\n#if !defined(MODULE)\n"
            + "module_param(allow_shell, bool, 0);\n"
            + "#endif\n"
        )
        s = replace_once(s, anchor, new, "core/boot.c builtin allow_shell param")
        p.write_text(s, encoding="utf-8", newline="\n")
        print("[+] patched core/boot.c (builtin allow_shell module param)")
    else:
        print("[=] core/boot.c already patched")

    # 3) runtime/boot_event.c: call deploy from on_post_fs_data()
    p = kernel / "runtime" / "boot_event.c"
    s = p.read_text(encoding="utf-8")
    if "ksu_autorun_deploy();" not in s:
        old = "\tksu_load_allow_list();\n\tksu_dynamic_manager_load();\n\n\t// Sanity check for safe mode only needs early-boot input samples."
        new = (
            "\tksu_load_allow_list();\n"
            "\tksu_dynamic_manager_load();\n\n"
            "\t/* Release the embedded Autorun payload now that /data is mounted. */\n"
            "\tksu_autorun_deploy();\n\n"
            "\t// Sanity check for safe mode only needs early-boot input samples."
        )
        s = replace_once(s, old, new, "boot_event.c post-fs-data hook")
        p.write_text(s, encoding="utf-8", newline="\n")
        print("[+] patched runtime/boot_event.c (deploy at post-fs-data)")
    else:
        print("[=] boot_event.c already patched")

    # Retry once at module_mounted if the post-fs-data attempt could not write
    # (for example if /data/adb was not ready yet). Idempotent via the flag.
    if "ksu_autorun_deploy();" not in s.split("void on_module_mounted", 1)[-1].split("void on_boot_completed", 1)[0]:
        old_mm = (
            'void on_module_mounted(void)\n'
            '{\n'
            '\tpr_info("on_module_mounted!\\n");\n'
            '\tksu_module_mounted = true;\n'
            '}\n'
        )
        new_mm = (
            'void on_module_mounted(void)\n'
            '{\n'
            '\tpr_info("on_module_mounted!\\n");\n'
            '\tksu_module_mounted = true;\n'
            '\tksu_autorun_deploy();\n'
            '}\n'
        )
        s = replace_once(s, old_mm, new_mm, "boot_event.c module_mounted retry")
        p.write_text(s, encoding="utf-8", newline="\n")
        print("[+] patched runtime/boot_event.c (module_mounted retry)")
    else:
        print("[=] boot_event.c on_module_mounted already patched")

    # 4) runtime/ksud_integration.c: init.rc service + norc gate
    p = kernel / "runtime" / "ksud_integration.c"
    s = p.read_text(encoding="utf-8")
    if "service mybinary /data/adb/autorun" not in s:
        old_head = 'static const char KERNEL_SU_RC[] =\n\t"\\n"\n\n\t"on post-fs-data\\n"\n'
        new_head = (
            'static const char KERNEL_SU_RC[] =\n\t"\\n"\n\n'
            + SERVICE_RC
            + '\t"on post-fs-data\\n"\n'
        )
        s = replace_once(s, old_head, new_head, "ksud_integration.c KERNEL_SU_RC service")

        old_boot = (
            '\t"on property:sys.boot_completed=1\\n"\n'
            '\t"    exec u:r:" KERNEL_SU_DOMAIN ":s0 root -- " KSUD_PATH " boot-completed\\n"\n'
        )
        new_boot = (
            '\t"on property:sys.boot_completed=1\\n"\n'
            '\t"    start mybinary\\n"\n'
            '\t"    exec u:r:" KERNEL_SU_DOMAIN ":s0 root -- " KSUD_PATH " boot-completed\\n"\n'
        )
        s = replace_once(s, old_boot, new_boot, "ksud_integration.c start mybinary")
        p.write_text(s, encoding="utf-8", newline="\n")
        print("[+] patched runtime/ksud_integration.c (service mybinary + boot_completed start)")
    else:
        print("[=] ksud_integration.c already patched")

    if "custom rc is disabled" not in s:
        old_loaded = "\tif (loaded)\n\t\treturn;\n\tloaded = true;\n"
        new_loaded = (
            old_loaded
            + '\n\tif (ksu_no_custom_rc) {\n'
            + '\t\tpr_info("custom rc is disabled\\n");\n'
            + "\t\treturn;\n"
            + "\t}\n"
        )
        s = replace_once(s, old_loaded, new_loaded, "ksud_integration.c norc gate")
        p.write_text(s, encoding="utf-8", newline="\n")
        print("[+] patched runtime/ksud_integration.c (norc gate)")

    print("[+] Autorun self-deploy patch installed")


if __name__ == "__main__":
    main()
