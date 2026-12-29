#!/usr/bin/env python3
"""Make SukiSU-Nova (official builtin branch) selinux_hide link with the SUSFS patch.

The SUSFS gki-android13-5.15 patch adds to security/selinux/selinuxfs.c:

    #ifdef CONFIG_KSU_SUSFS
    extern bool ksu_selinux_hide_enabled __read_mostly;
    #endif

Official SukiSU-Nova builtin defines that flag as file-local `static` in
kernel/feature/selinux_hide.c (which is #included into the unity TU), so the
SUSFS reference has no external definition and vmlinux fails to link with
`undefined symbol: ksu_selinux_hide_enabled` (or a conflicting local symbol).

Also, builtin keeps a second file-static copy in kernel/feature/selinux_hide_arm64.c
that would shadow the real feature flag; both must reference the single global.

This script:
  1. turns selinux_hide.c's definition into the single global
     `bool ksu_selinux_hide_enabled __read_mostly = true;`
  2. in selinux_hide_arm64.c replaces the file-static definition with an
     `extern` declaration for the same global;
  3. excludes the Android isolated / webview sandbox uid range (90000..99999)
     from the SUSFS selinux hooks in security/selinux/{hooks,selinuxfs}.c
     (the SUSFS patch gates them on current_uid().val >= 10000 only; this
     breaks setcontext in sandboxed WebView and causes WebUI blank pages).
  4. drops KSU_SEPOLICY_CMD_TYPE_STATE / KSU_SEPOLICY_CMD_TYPE_ATTR from the
     selinux_hide type tracking list (they target existing system domains),
     same as the community Nova compatibility fix.

Idempotent; each step is anchor-checked and fails loudly if upstream drifts.
Usage: nova_selinux_hide_susfs_compat.py <NX729J common dir> <SukiSU-Nova dir>
"""

from __future__ import annotations

import pathlib
import re
import sys


def die(msg: str) -> "NoReturn":  # type: ignore[name-defined]
    raise SystemExit("ERROR: " + msg)


def patch_selinux_hide_c(path: pathlib.Path) -> None:
    src = path.read_text(encoding="utf-8")
    if "bool ksu_selinux_hide_enabled __read_mostly = true;" in src and \
       "static bool ksu_selinux_hide_enabled" not in src:
        print(f"[*] {path.name}: already exports global ksu_selinux_hide_enabled")
        return
    old = "// enabled by default\nstatic bool ksu_selinux_hide_enabled __read_mostly = true;\n"
    new = ("// enabled by default (global: SUSFS selinuxfs.c references it as extern)\n"
           "bool ksu_selinux_hide_enabled __read_mostly = true;\n")
    if src.count(old) != 1:
        die(f"{path}: expected selinux_hide_enabled definition anchor not found")
    src = src.replace(old, new, 1)
    path.write_text(src, encoding="utf-8", newline="\n")
    print(f"[+] {path.name}: ksu_selinux_hide_enabled is now a global definition")


def patch_selinux_hide_arm64(path: pathlib.Path) -> None:
    src = path.read_text(encoding="utf-8")
    old = "static bool ksu_selinux_hide_enabled __read_mostly;\n"
    new = "extern bool ksu_selinux_hide_enabled __read_mostly;\n"
    if old not in src:
        if new in src:
            print(f"[*] {path.name}: already uses extern ksu_selinux_hide_enabled")
            return
        die(f"{path}: expected file-static ksu_selinux_hide_enabled declaration not found")
    if src.count(old) != 1:
        die(f"{path}: ksu_selinux_hide_enabled declaration anchor is not unique")
    src = src.replace(old, new, 1)
    path.write_text(src, encoding="utf-8", newline="\n")
    print(f"[+] {path.name}: uses shared global ksu_selinux_hide_enabled")


def patch_selinux_susfs_uid(common: pathlib.Path) -> None:
    for rel in ("security/selinux/hooks.c", "security/selinux/selinuxfs.c"):
        path = common / rel
        if not path.is_file():
            continue
        src = path.read_text(encoding="utf-8")
        if "current_uid().val < 90000" in src:
            print(f"[*] {rel}: sandbox uid already excluded")
            continue
        n = src.count("current_uid().val >= 10000")
        if n == 0:
            print(f"[*] {rel}: no SUSFS uid gate lines present")
            continue
        src = src.replace("current_uid().val >= 10000",
                          "current_uid().val >= 10000 && current_uid().val < 90000")
        path.write_text(src, encoding="utf-8", newline="\n")
        print(f"[+] {rel}: sandbox uid (>=90000) excluded from {n} SUSFS SELinux gate(s)")


def find_function_body(text: str, name: str):
    m = re.search(r"void\s+" + re.escape(name) + r"\s*\(\s*u32\s+cmd\s*,\s*const\s+char\s*\*\s*args\s*\[\s*\]\s*\)", text)
    if not m:
        return None
    i = text.find("{", m.end())
    if i < 0:
        return None
    depth = 0
    j = i
    in_str = None
    while j < len(text):
        ch = text[j]
        if in_str:
            if ch == "\\":
                j += 2
                continue
            if ch == in_str:
                in_str = None
        elif ch in "\"'":
            in_str = ch
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return (i, j + 1)
        j += 1
    return None


def patch_selinux_hide_list(path: pathlib.Path) -> int:
    src = path.read_text(encoding="utf-8")
    name = "ksu_add_shit_to_list"
    span = find_function_body(src, name)
    if not span:
        print(f"[!] {path.name}: {name}() not found; skip type-list compat")
        return 3
    a, b = span
    body = src[a:b]
    if "KSU_SEPOLICY_CMD_TYPE_STATE || cmd == KSU_SEPOLICY_CMD_TYPE_ATTR" in body or \
       "if (cmd == KSU_SEPOLICY_CMD_TYPE_STATE || cmd == KSU_SEPOLICY_CMD_TYPE_ATTR)" in src:
        print(f"[*] {path.name}: TYPE_STATE/TYPE_ATTR guard already present")
        return 0
    # Strip the two problematic commands from the if (...) that routes into the type list.
    m = re.search(r"if\s*\(([^()]*\bKSU_SEPOLICY_CMD_TYPE\b[^()]*)\)\s*\{", body)
    if not m:
        print(f"[!] {path.name}: type-tracking condition not found; skip type-list compat")
        return 3
    cond = m.group(1)
    parts = [p.strip() for p in cond.split("||")]
    bad = {"cmd == KSU_SEPOLICY_CMD_TYPE_STATE", "cmd == KSU_SEPOLICY_CMD_TYPE_ATTR"}
    if not any(p in bad for p in parts):
        print(f"[*] {path.name}: upstream no longer tracks TYPE_STATE/TYPE_ATTR")
        return 2
    kept = [p for p in parts if p not in bad]
    if not any("KSU_SEPOLICY_CMD_TYPE" in p and "TYPE_STATE" not in p and "TYPE_ATTR" not in p for p in kept):
        print(f"[!] {path.name}: no remaining type condition; skip")
        return 3
    new_cond = " || ".join(kept)
    new_body = body[:m.start()] + f"if ({new_cond}) {{" + body[m.end():]
    # Insert an early return for TYPE_STATE/TYPE_ATTR right after the args guard.
    guard = re.search(r"(if\s*\(\s*!args\s*\|\|\s*!args\[0\]\s*\)\s*\n[ \t]*return\s*;[ \t]*\n)", new_body)
    if guard:
        early = ("\n\tif (cmd == KSU_SEPOLICY_CMD_TYPE_STATE || cmd == KSU_SEPOLICY_CMD_TYPE_ATTR)\n"
                 "\t\treturn;\n")
        new_body = new_body[:guard.end()] + early + new_body[guard.end():]
    src = src[:a] + new_body + src[b:]
    path.write_text(src, encoding="utf-8", newline="\n")
    print(f"[+] {path.name}: TYPE_STATE/TYPE_ATTR no longer enter the hidden type list")
    return 0


def main() -> int:
    if len(sys.argv) != 3:
        die("usage: nova_selinux_hide_susfs_compat.py <common dir> <SukiSU-Nova dir>")
    common = pathlib.Path(sys.argv[1])
    nova = pathlib.Path(sys.argv[2])
    patch_selinux_hide_c(nova / "kernel/feature/selinux_hide.c")
    patch_selinux_hide_arm64(nova / "kernel/feature/selinux_hide_arm64.c")
    patch_selinux_susfs_uid(common)
    hdr = nova / "kernel/feature/selinux_hide.h"
    if hdr.is_file():
        patch_selinux_hide_list(hdr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
