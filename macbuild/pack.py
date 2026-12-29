#!/usr/bin/env python3
"""把 build/ 里的两个 arm64e 产物打成 deb（不依赖 dpkg-deb，macOS 上直接能跑）。

用法: python3 macbuild/pack.py build
产物: dev.pear.swaptune_0.6.8_st210_icons_merged_iphoneos-arm64e.deb
"""
import io
import os
import shutil
import stat
import sys
import tarfile
import time
import gzip

NAME = "dev.pear.swaptune"
VERSION = "0.6.8"
ARCH = "iphoneos-arm64e"
DEB = f"{NAME}_{VERSION}_st210_icons_merged_{ARCH}.deb"

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src")


def stage(build_dir):
    stage_dir = os.path.join(build_dir, "debroot")
    if os.path.isdir(stage_dir):
        shutil.rmtree(stage_dir)

    def put(rel, src_path, mode):
        dst = os.path.join(stage_dir, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copyfile(src_path, dst)
        os.chmod(dst, mode)

    put("usr/bin/swaptune", os.path.join(build_dir, "swaptune"), 0o755)
    put("Library/LaunchDaemons/dev.pear.swaptune.apply.plist",
        os.path.join(SRC, "Packaging/dev.pear.swaptune.apply.plist"), 0o644)

    bundle = "Library/PreferenceBundles/SwapTunePrefs.bundle"
    put(f"{bundle}/SwapTunePrefs", os.path.join(build_dir, "SwapTunePrefs"), 0o755)
    for name in ("Info.plist", "Root.plist", "icon.png", "icon@2x.png", "icon@3x.png"):
        put(f"{bundle}/{name}", os.path.join(SRC, "Resources", name), 0o644)
    put("Library/PreferenceLoader/Preferences/SwapTunePrefs.plist",
        os.path.join(SRC, "Packaging/prefs-entry.plist"), 0o644)

    # 打包器填的占位符：空前缀就是 bootstrap 根，roothide 的只读系统在 /rootfs。
    for rel in ("Library/LaunchDaemons/dev.pear.swaptune.apply.plist",):
        path = os.path.join(stage_dir, rel)
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text.replace("@PREFIX@", "").replace("@ROOTFS@", "/rootfs"))

    scripts = os.path.join(stage_dir, "DEBIAN")
    os.makedirs(scripts, exist_ok=True)
    for name in ("postinst", "prerm"):
        with open(os.path.join(SRC, "Packaging", name), encoding="utf-8") as handle:
            text = handle.read()
        text = text.replace("@PREFIX@", "").replace("@ROOTFS@", "/rootfs")
        path = os.path.join(scripts, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.chmod(path, 0o755)

    # 安装后把旧的 protect.json / status.json 折叠进合并文件（幂等），
    # 这样合并文件在用户第一次点开关之前就已经存在。
    postinst = os.path.join(scripts, "postinst")
    with open(postinst, encoding="utf-8") as handle:
        text = handle.read()
    if "swaptune store" not in text:
        text = text.replace("exit 0", (
            "if [ -x /usr/bin/swaptune ]; then\n"
            "    /usr/bin/swaptune store >/dev/null 2>&1 || true\n"
            "fi\n\nexit 0"), 1)
        with open(postinst, "w", encoding="utf-8") as handle:
            handle.write(text)

    installed_size = 0
    for base, _, files in os.walk(stage_dir):
        if os.path.basename(base) == "DEBIAN":
            continue
        for name in files:
            installed_size += os.path.getsize(os.path.join(base, name))
    control = (
        f"Package: {NAME}\n"
        f"Version: {VERSION}\n"
        f"Architecture: {ARCH}\n"
        "Description: 读写 iOS 的 memorystatus 与 swap 内核参数：能写的走 sysctl，"
        "写不动的直接改内核变量；越狱重启后由守护进程自动重新套用，并可给指定 App 提高内存优先级。\n"
        "Name: SwapTune\n"
        "Author: Wei\n"
        "Maintainer: Wei\n"
        "Section: Utilities\n"
        "Depends: firmware (>= 15.0), preferenceloader\n"
        f"Installed-Size: {max(1, installed_size // 1024)}\n"
    )
    with open(os.path.join(scripts, "control"), "w", encoding="utf-8") as handle:
        handle.write(control)
    os.chmod(os.path.join(scripts, "control"), 0o644)
    return stage_dir


def targz(root, base):
    """tar.gz with root:root 属主，与 dpkg-deb --root-owner-group 一致。"""
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as archive:
        for folder, dirs, files in os.walk(root):
            dirs.sort()
            for name in sorted(dirs) + sorted(files):
                path = os.path.join(folder, name)
                rel = os.path.relpath(path, root)
                info = archive.gettarinfo(path, rel)
                info.uid = info.gid = 0
                info.uname = info.gname = "root"
                info.mtime = int(time.time())
                if info.isreg():
                    with open(path, "rb") as handle:
                        archive.addfile(info, handle)
                else:
                    archive.addfile(info)
    packed = io.BytesIO()
    with gzip.GzipFile(fileobj=packed, mode="wb", mtime=0) as zipped:
        zipped.write(raw.getvalue())
    return packed.getvalue()


def ar(members, path):
    """ar 归档（deb 的外壳），文件名限 16 字节，超长用 GNU 扩展。"""
    def header(name, size):
        if len(name) <= 15:
            return (f"{name:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{size:<10}`\n").encode()
        raise ValueError("member name too long: " + name)

    with open(path, "wb") as handle:
        handle.write(b"!<arch>\n")
        for name, data in members:
            handle.write(header(name, len(data)))
            handle.write(data)
            if len(data) % 2:
                handle.write(b"\n")


def main():
    build_dir = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "build")
    stage_dir = stage(build_dir)
    control = targz(os.path.join(stage_dir, "DEBIAN"), "control")
    data = targz(stage_dir, "data")
    out = os.path.join(ROOT, DEB)
    ar([("debian-binary", b"2.0\n"), ("control.tar.gz", control), ("data.tar.gz", data)], out)
    print(f"{out} ({os.path.getsize(out)} bytes)")


if __name__ == "__main__":
    main()
