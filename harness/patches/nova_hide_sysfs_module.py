#!/usr/bin/env python3
"""Hide the built-in kernelsu sysfs module directory from /sys/module/kernelsu.

Why it exists
-------------
SukiSU-Nova official builtin registers module parameters with non-zero sysfs
permissions:

    module_param_cb(block_modules, &block_modules_param_ops, NULL, 0440);

At boot the kernel's subsys_initcall param_sysfs_builtin() walks __start___param
/ __stop___param and, for every parameter whose perm != 0, calls
locate_module_kobject("kernelsu") -> kobject_init_and_add(..., "kernelsu") and
creates /sys/module/kernelsu/parameters/block_modules.

Even with SUSFS hiding paths, that kobject lives in sysfs (not a VFS path SUSFS
hides). Maple's path_quorum_existence probes /sys/module/kernelsu via statx,
open and directory entry, so the directory is a root signal
(path_quorum_confirmed:/sys/module/kernelsu).

What this script changes (in the compiled built-in Nova tree)
-------------------------------------------------------------
1. kernel/feature/module_blacklist.c
   Change the module parameter perm from 0440 to 0. The kernel's parse_args()
   ignores perm entirely (it only filters __start___param at sysfs creation
   time in param_sysfs_builtin), so `block_modules=...` on the kernel cmdline
   still parses. The kernel no longer creates /sys/module/kernelsu for this
   parameter. ksud's optional debug listing simply sees no file and treats it
   as "not configured via SukiSU" (fs::read_to_string failure -> empty vec).

2. kernel/core/boot.c
   After all early setup, remove the kobject defensively if some other path
   created it (for example if a future Nova parameter again gains a non-zero
   perm). This mirrors the LKM path in kernel/core/module.c:

       kobject_del(&THIS_MODULE->mkobj.kobj);

   but for built-in code THIS_MODULE is NULL, so we look the kobject up in
   module_kset by the KBUILD_MODNAME ("kernelsu") and call kobject_del() plus
   kobject_put() for the reference returned by kset_find_obj(). The in-tree
   symbols are available: module_kset is a global in kernel/params.c,
   kset_find_obj() and kobject_del() are EXPORT_SYMBOL(_GPL). With
   CONFIG_MODULES=y the kset exists at device_initcall time (param_sysfs_init
   is subsys_initcall, earlier). This only removes the sysfs directory; KSU
   root/SUSFS/KPM functionality does not read these sysfs nodes.

Idempotent; anchor-checked; fails loudly if upstream structure changes.
Usage: nova_hide_sysfs_module.py <SukiSU-Nova dir>
"""

from __future__ import annotations

import pathlib
import sys

MARKER = "KSU_BUILTIN_SYSFS_MODULE_HIDDEN"


def die(msg: str) -> "NoReturn":  # type: ignore[name-defined]
    raise SystemExit("ERROR: " + msg)


def patch_module_blacklist(nova: pathlib.Path) -> None:
    path = nova / "kernel/feature/module_blacklist.c"
    if not path.is_file():
        die(f"{path} not found")
    src = path.read_text(encoding="utf-8")
    old = "module_param_cb(block_modules, &block_modules_param_ops, NULL, 0440);"
    new = ("/* " + MARKER + ": perm 0 keeps cmdline parsing but prevents\n"
           " * /sys/module/kernelsu from being created by param_sysfs_builtin(). */\n"
           "module_param_cb(block_modules, &block_modules_param_ops, NULL, 0);")
    if MARKER in src and new in src:
        print(f"[*] {path.name}: block_modules sysfs perm already 0")
        return
    if src.count(old) != 1:
        die(f"{path}: expected block_modules module_param_cb(..., 0440) anchor not found ({src.count(old)})")
    src = src.replace(old, new, 1)
    path.write_text(src, encoding="utf-8", newline="\n")
    print(f"[+] {path.name}: block_modules perm 0440 -> 0 (no sysfs node for kernelsu)")


def patch_boot(nova: pathlib.Path) -> None:
    path = nova / "kernel/core/boot.c"
    if not path.is_file():
        die(f"{path} not found")
    src = path.read_text(encoding="utf-8")
    if MARKER in src:
        print(f"[*] {path.name}: sysfs module hide hook already present")
        return
    helper = (
        "/* " + MARKER + ": built-in kernelsu has no struct module; remove any\n"
        " * /sys/module/kernelsu kobject that param_sysfs_builtin() created. */\n"
        "static void ksu_hide_sysfs_module_node(void)\n"
        "{\n"
        "#if defined(CONFIG_MODULES) && defined(CONFIG_SYSFS)\n"
        "\tstruct kobject *kobj;\n"
        "\n"
        "\tif (!module_kset)\n"
        "\t\treturn;\n"
        "\tkobj = kset_find_obj(module_kset, \"kernelsu\");\n"
        "\tif (!kobj)\n"
        "\t\treturn;\n"
        "\tkobject_del(kobj);\n"
        "\tkobject_put(kobj);\n"
        "#endif\n"
        "}\n"
        "\n"
    )
    anchor = "static int __init kernelsu_init(void)\n"
    if src.count(anchor) != 1:
        die(f"{path}: kernelsu_init anchor not found")
    src = src.replace(anchor, helper + anchor, 1)
    call_anchor = "\tksu_lsm_hook_init();\n\treturn 0;\n}\n"
    call_new = "\tksu_lsm_hook_init();\n\tksu_hide_sysfs_module_node();\n\treturn 0;\n}\n"
    if src.count(call_anchor) != 1:
        die(f"{path}: end of kernelsu_init not found in expected shape")
    src = src.replace(call_anchor, call_new, 1)
    path.write_text(src, encoding="utf-8", newline="\n")
    print(f"[+] {path.name}: kernelsu_init now removes /sys/module/kernelsu kobject (if present)")


def main() -> int:
    if len(sys.argv) != 2:
        die("usage: nova_hide_sysfs_module.py <SukiSU-Nova dir>")
    nova = pathlib.Path(sys.argv[1])
    patch_module_blacklist(nova)
    patch_boot(nova)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
