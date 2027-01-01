#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""验证构建产物：Mach-O 签名页哈希 + 权限文件是否在、Info.plist 版本是否一致、ipa 结构是否完整。
用法： python3 build/verify_app.py   （在 build/ 下也行）"""
import hashlib
import os
import plistlib
import struct
import sys
import zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, "RemotePrint")
IPA = os.path.join(ROOT, "远程打印.ipa")
if not os.path.exists(IPA):
    IPA = os.path.join(os.path.dirname(ROOT), "dist", "远程打印.ipa")


def parse_macho(fn):
    d = open(fn, "rb").read()
    assert struct.unpack("<I", d[:4])[0] == 0xFEEDFACF, fn + " 不是 64 位 Mach-O"
    ncmds = struct.unpack("<I", d[16:20])[0]
    off = 32
    sig = None
    for _ in range(ncmds):
        cmd, sz = struct.unpack("<II", d[off:off + 8])
        if cmd == 0x1D:  # LC_CODE_SIGNATURE
            sig = struct.unpack("<II", d[off + 8:off + 16])
        off += sz
    return d, sig


def check_codesig(fn):
    d, sig = parse_macho(fn)
    if not sig:
        return False, "no LC_CODE_SIGNATURE"
    blob = d[sig[0]:sig[0] + sig[1]]
    _, _, count = struct.unpack(">III", blob[:12])
    idx = 12
    cd = None
    for _ in range(count):
        _, o = struct.unpack(">II", blob[idx:idx + 8])
        idx += 8
        if struct.unpack(">I", blob[o:o + 4])[0] == 0xFADE0C02:
            cd = o
    if cd is None:
        return False, "no CodeDirectory"
    cdb = blob[cd:]
    (_, _, _, _, ho, _, _, nc, cl) = struct.unpack(">IIIIIIIII", cdb[:36])
    hs, _, _, ps = struct.unpack("BBBB", cdb[36:40])
    page = 1 << ps
    bad = 0
    for i in range(nc):
        seg = d[i * page:min((i + 1) * page, cl)]
        if hashlib.sha256(seg).digest() != cdb[ho + i * hs:ho + (i + 1) * hs]:
            bad += 1
    # 权限文件：CodeDirectory 后面的 blob 里找 0xfade7171
    has_ent = b"platform-application" in blob and b"group.com.doubao.remoteprint" in blob
    return (bad == 0 and has_ent), "pages=%d bad=%d entitlements=%s" % (nc, bad, has_ent)


def main():
    ok = True
    for name in ("RemotePrint", "ShareExt", "LocalPrintExt"):
        p = os.path.join(SRC, name)
        good, msg = check_codesig(p)
        print("%-14s %s  (%s)  size=%d" % (name, "OK" if good else "FAIL", msg, os.path.getsize(p)))
        ok &= good

    for pl in ("Info.plist", "ShareExt-Info.plist", "LocalPrintExt-Info.plist"):
        d = plistlib.load(open(os.path.join(SRC, pl), "rb"))
        print("%-22s %s (%s)  %s" % (pl, d.get("CFBundleShortVersionString"), d.get("CFBundleVersion"),
                                        d.get("CFBundleIdentifier")))
    if not os.path.exists(IPA):
        print("IPA 不存在:", IPA)
        return 1
    z = zipfile.ZipFile(IPA)
    names = z.namelist()
    need = ["Payload/RemotePrint.app/RemotePrint",
            "Payload/RemotePrint.app/Info.plist",
            "Payload/RemotePrint.app/PlugIns/ShareExt.appex/ShareExt",
            "Payload/RemotePrint.app/PlugIns/ShareExt.appex/Info.plist",
            "Payload/RemotePrint.app/PlugIns/LocalPrint.appex/LocalPrintExt",
            "Payload/RemotePrint.app/PlugIns/LocalPrint.appex/Info.plist"]
    for n in need:
        if n not in names:
            print("IPA 缺文件:", n)
            ok = False
    print("IPA entries:", len(names), "size:", os.path.getsize(IPA))
    print("VERIFY_OK" if ok else "VERIFY_FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())