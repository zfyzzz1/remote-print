#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
远程打印 · 家里电脑上的小服务（Windows）
=========================================
接收手机 App / 浏览器发来的：文字、PDF、图片、Word（doc / docx / rtf）
→ 发给家里的爱普生 L4160（IPP 直打，不需要装驱动；Word 用本机 WPS 转一下再打）

打印选项：颜色 color=color|bw；双面 sides=one|two（打印机自动双面）；份数 copies=1~10

启动：双击「启动打印服务.bat」（或命令行  py print_server.py）
"""

import collections
import io
import gzip
import json
import os
import queue
import re
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

# ============================ 配置 ============================
PORT = 8123
PRINTER_IP = "192.168.3.22"        # 爱普生打印机 IP（变了会自动重新扫描）
PRINTER_NAME = "EPSON L4160 Series"
WINDOWS_PRINTER = "L4160 Series(网络)"   # 备用：直接用 Windows 打印队列
PIN = ""                            # 可留空。设了之后请求要带 ?pin=1234
TOKEN = "d43e733e2d14e2f7"          # 口令（写在网址路径里）：http://地址:8123/口令/... 没带口令一律 403

APP_NAME = "远程打印"
MAX_UPLOAD = 60 * 1024 * 1024       # 60MB
PWG_DPI = 360                       # 这台打印机 PWG Raster 只支持 360dpi
PWG_W = 2976                        # A4 宽 @360dpi
PWG_H = 4209                        # A4 高 @360dpi
# ==============================================================

CTX = ssl._create_unverified_context()
_print_lock = threading.Lock()
_duplex_pending = {}
_duplex_lock = threading.Lock()
DUPLEX_TTL = 15 * 60                # 手动双面：翻面等待超过 15 分钟作废

# ============================ 任务队列（v2.1） ============================
# 上传接口「秒回执」：收到文件立刻返回 job_id，真正耗时的事情（Word 转 PDF、
# 渲染、发给打印机）在后台由「一个」工作线程按顺序做 →
#   · 不会再出现两个请求同时抢打印机（上次的 0x0508）
#   · App 轮询 /jobs 就能看到 排队中 → 正在准备 → 正在打印 → 完成/失败
#   · /cancel 可以取消：还没开始打的直接撤掉；正在打的通知打印机取消
JOBS = collections.OrderedDict()    # job_id -> job dict（按创建顺序）
JOBS_LOCK = threading.Lock()
_JOB_SEQ = [0]
_work_queue = queue.Queue()
_worker_started = [False]
JOB_KEEP = 40                       # 最多保留多少条历史任务
ACTIVE_STATES = ("queued", "rendering", "printing")


class JobCancelled(Exception):
    pass


def _state_cn(st):
    return {
        "queued": "排队中",
        "rendering": "正在准备文件",
        "printing": "正在打印",
        "done": "已完成",
        "error": "失败",
        "cancelled": "已取消",
    }.get(st, st)


def _jobs_worker():
    """唯一的工作线程：从队列里一个个取任务，顺序处理。"""
    while True:
        job = _work_queue.get()
        if job.get("cancel"):
            job["state"] = "cancelled"
            job["detail"] = "已取消（还没开始打）"
            job["updated"] = time.time()
            job["ev"].set()
            job["data"] = None
            continue
        try:
            job["state"] = "rendering"
            job["detail"] = "正在把文件转成打印稿…"
            job["updated"] = time.time()
            r = handle_bytes(job.get("data"), job.get("filename"), text=job.get("text"),
                             opts=job.get("opts"), job=job)
            if job.get("cancel"):
                job["state"] = "cancelled"
                job["detail"] = "已取消"
            else:
                job["state"] = "done"
                job["detail"] = r.get("msg", "已发送打印")
                job["result"] = r
        except JobCancelled:
            job["state"] = "cancelled"
            job["detail"] = "已取消（还没送去打印）"
        except Exception as e:  # noqa
            job["state"] = "error"
            job["detail"] = str(e)
        finally:
            job["data"] = None
            job["text"] = None
            job["updated"] = time.time()
            job["ev"].set()


def _ensure_worker():
    if _worker_started[0]:
        return
    _worker_started[0] = True
    threading.Thread(target=_jobs_worker, daemon=True, name="rp-print-worker").start()


def _new_job(name, data=None, filename=None, text=None, opts=None):
    """登记新任务；同一份文件/同一段文字如果已经在队列里没打完 → 直接返回那个任务，不重复打。"""
    _ensure_worker()
    key = "%s|%d|%s" % (filename or "", len(data or b""), (text or "")[:120])
    with JOBS_LOCK:
        for j in JOBS.values():
            if j["state"] in ACTIVE_STATES and j.get("key") == key:
                return j, False
        _JOB_SEQ[0] += 1
        jid = "%s-%d" % (time.strftime("%H%M%S"), _JOB_SEQ[0] % 100)
        # 老任务太多时，把最早的已结束任务清掉
        for old in list(JOBS.keys()):
            if len(JOBS) < JOB_KEEP:
                break
            if JOBS[old]["state"] not in ACTIVE_STATES:
                JOBS.pop(old, None)
        job = {
            "id": jid, "key": key, "name": name or "任务",
            "state": "queued", "detail": "排队中…",
            "created": time.time(), "updated": time.time(),
            "data": data, "filename": filename, "text": text, "opts": opts or {},
            "cancel": False, "ev": threading.Event(),
            "pages": 0, "copies": max(1, min(int((opts or {}).get("copies") or 1), 10)),
            "copy_no": 0, "printed_pages": 0,
            "printer_job_id": None, "printer_job_uri": "",
        }
        JOBS[jid] = job
    _work_queue.put(job)
    return job, True


def _public_job(job, pos=0):
    out = {
        "id": job["id"],
        "name": job["name"],
        "state": job["state"],
        "detail": job.get("detail", ""),
        "pages": job.get("pages", 0),                  # 总页数（含份数）
        "copies": job.get("copies", 1),                # 份数
        "copy_no": job.get("copy_no", 0),              # 正在打第几份（1 起；还没开始打是 0）
        "printed_pages": job.get("printed_pages", 0),  # 打印机已经出完的页数（含前面几份）
        "created": int(job.get("created", 0)),
        "updated": int(job.get("updated", 0)),
    }
    if job["state"] == "queued":
        out["pos"] = pos          # 前面还有 pos 个任务（0 = 下一个就是它）
    return out


def _list_jobs():
    with JOBS_LOCK:
        items = list(JOBS.values())
    out = []
    queued_seen = 0
    for j in items:
        pos = 0
        if j["state"] == "queued":
            pos = queued_seen
            queued_seen += 1
        out.append(_public_job(j, pos))
    out.reverse()                  # 最新的排前面
    return out


def _cancel_job(jid):
    with JOBS_LOCK:
        job = JOBS.get(jid)
    if job is None:
        return False, "没找到这个任务（可能已经过期）"
    st = job["state"]
    if st == "done":
        return False, "这个任务已经打完啦"
    if st == "cancelled":
        return True, "这个任务已经取消过了"
    if st == "error":
        return False, "这个任务已经失败结束了：%s" % job.get("detail", "")
    if st == "queued":
        job["cancel"] = True
        job["state"] = "cancelled"
        job["detail"] = "已取消（还没开始打）"
        job["updated"] = time.time()
        return True, "已取消排队，不会打印了"
    # rendering / printing
    job["cancel"] = True
    job["updated"] = time.time()
    if st == "rendering":
        job["detail"] = "已请求取消…"
        return True, "已取消：文件还没送去打印，准备好后也不会打"
    # printing：试试 IPP Cancel-Job
    pid = job.get("printer_job_id")
    if pid:
        try:
            ip = find_printer() or PRINTER_IP
            code = _ipp_cancel_job(ip, pid, job.get("printer_job_uri", ""))
            if code == 0:
                job["detail"] = "已让打印机取消"
                return True, "已让打印机取消这个任务（已经印出来的纸收不回来了）"
            return True, "已经发给打印机了，取消不一定来得及；如果还在打，请在打印机面板上按「取消」键"
        except Exception:
            pass
    return True, "已经发给打印机了，取消不一定来得及；如果还在打，请在打印机面板上按「取消」键"

# ==============================================================

# ---------------------------------------------------------------- 打印机发现

def _local_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("223.5.5.5", 80))
        return s.getsockname()[0]
    except Exception:
        return "192.168.3.5"
    finally:
        s.close()


def _ipp_get_printer_attributes(ip, timeout=3):
    """IPP Get-Printer-Attributes，成功返回响应 bytes"""
    body = b"\x02\x00" + struct.pack(">HI", 0x000B, 1) + b"\x01"
    for tag, name, val in [
        (0x47, "attributes-charset", "utf-8"),
        (0x48, "attributes-natural-language", "en"),
        (0x45, "printer-uri", "https://%s:631/ipp/print" % ip),
        (0x42, "requesting-user-name", "remote-print"),
    ]:
        body += bytes([tag]) + struct.pack(">H", len(name)) + name.encode() + \
                struct.pack(">H", len(val)) + val.encode()
    body += b"\x03"
    req = urllib.request.Request("https://%s:631/ipp/print" % ip, data=body,
                                 headers={"Content-Type": "application/ipp"})
    resp = urllib.request.urlopen(req, timeout=timeout, context=CTX)
    data = resp.read()
    if len(data) >= 4 and struct.unpack(">H", data[2:4])[0] == 0:
        return data
    raise RuntimeError("IPP 返回异常")


def _ipp_get_job_attributes(ip, job_id, timeout=3):
    """IPP Get-Job-Attributes (0x0009)：查某个打印任务打到第几页了"""
    body = b"\x02\x00" + struct.pack(">HI", 0x0009, 1) + b"\x01"
    for tag, name, val in [
        (0x47, "attributes-charset", "utf-8"),
        (0x48, "attributes-natural-language", "en"),
        (0x45, "printer-uri", "https://%s:631/ipp/print" % ip),
        (0x42, "requesting-user-name", "remote-print"),
    ]:
        body += bytes([tag]) + struct.pack(">H", len(name)) + name.encode() + \
                struct.pack(">H", len(val)) + val.encode()
    body += b"\x21" + struct.pack(">H", len("job-id")) + b"job-id" + \
            struct.pack(">H", 4) + struct.pack(">I", int(job_id))
    body += b"\x03"
    req = urllib.request.Request("https://%s:631/ipp/print" % ip, data=body,
                                 headers={"Content-Type": "application/ipp"})
    resp = urllib.request.urlopen(req, timeout=timeout, context=CTX)
    data = resp.read()
    if len(data) >= 4 and struct.unpack(">H", data[2:4])[0] == 0:
        return data
    raise RuntimeError("IPP 返回异常")


def probe_printer(ip, timeout=3):
    try:
        d = _ipp_get_printer_attributes(ip, timeout)
        return b"EPSON" in d or b"Epson" in d or b"L4160" in d or True
    except Exception:
        return False


def find_printer():
    """先用配置的 IP，失败就在本机网段里扫一遍 631 端口"""
    global PRINTER_IP
    if probe_printer(PRINTER_IP):
        return PRINTER_IP
    ip = _local_ip()
    net = ".".join(ip.split(".")[:3]) + "."
    print("[*] %s 没响应，扫描 %s0/24 ..." % (PRINTER_IP, net), flush=True)
    found = []
    lock = threading.Lock()

    def chk(n):
        cand = net + str(n)
        if probe_printer(cand, 0.8):
            with lock:
                found.append(cand)

    for start in range(1, 255, 32):
        ts = [threading.Thread(target=chk, args=(i,)) for i in range(start, min(start + 32, 255))]
        for t in ts:
            t.start()
        for t in ts:
            t.join()
    if found:
        PRINTER_IP = found[0]
        print("[+] 找到打印机:", PRINTER_IP, flush=True)
    return PRINTER_IP if found else None


# ---------------------------------------------------------------- IPP 打印

def _ipp_print_jpeg(ip, jpeg_bytes, job_name="手机远程打印"):
    uri = "https://%s:631/ipp/print" % ip
    body = b"\x02\x00" + struct.pack(">HI", 0x0002, 1) + b"\x01"
    attrs = [
        (0x47, "attributes-charset", "utf-8"),
        (0x48, "attributes-natural-language", "en"),
        (0x45, "printer-uri", uri),
        (0x42, "requesting-user-name", "remote-print"),
        (0x42, "job-name", job_name),
        (0x49, "document-format", "image/jpeg"),
    ]
    for tag, name, val in attrs:
        body += bytes([tag]) + struct.pack(">H", len(name)) + name.encode() + \
                struct.pack(">H", len(val)) + val.encode()
    body += b"\x03" + jpeg_bytes
    req = urllib.request.Request(uri, data=body,
                                 headers={"Content-Type": "application/ipp"})
    data = urllib.request.urlopen(req, timeout=60, context=CTX).read()
    status = struct.unpack(">H", data[2:4])[0]
    if status != 0:
        if status == 0x0507:
            raise RuntimeError("打印机正忙（可能缺纸或上一张还在打），请稍后再试")
        raise RuntimeError("打印机拒绝任务，IPP 状态 0x%04x" % status)
    return True


def _pwg_emit_literal(out, raw, start_pix, count_pix, bpp):
    off = start_pix * bpp
    remain = count_pix
    while remain > 0:
        c = 128 if remain > 128 else remain
        out.append((257 - c) & 0xFF)
        out.extend(raw[off:off + c * bpp])
        off += c * bpp
        remain -= c


def _pwg_encode_row(arr_row, bpp):
    """PWG Raster 的 PackBits 变体：一行像素 -> 压缩字节"""
    import numpy as np
    w = int(arr_row.shape[0])
    if bpp == 1:
        chg = np.flatnonzero(arr_row[1:] != arr_row[:-1]) + 1
    else:
        chg = np.flatnonzero(np.any(arr_row[1:] != arr_row[:-1], axis=1)) + 1
    starts = np.concatenate((np.array([0], dtype=np.int64), chg))
    ends = np.concatenate((chg, np.array([w], dtype=np.int64)))
    lens = ends - starts
    raw = arr_row.tobytes()
    out = bytearray()
    pos = 0
    for k in np.flatnonzero(lens >= 2):
        s0 = int(starts[k]); L = int(lens[k])
        if s0 > pos:
            _pwg_emit_literal(out, raw, pos, s0 - pos, bpp)
        val = raw[s0 * bpp:(s0 + 1) * bpp]
        rem = L
        while rem > 0:
            c = 128 if rem > 128 else rem
            out.append(c - 1)
            out.extend(val)
            rem -= c
        pos = s0 + L
    if pos < w:
        _pwg_emit_literal(out, raw, pos, w - pos, bpp)
    return bytes(out)


# ---------- 高速整页编码（C DLL；没有 DLL 就退回上面的纯 Python 逐行版） ----------
_pwg_dll = None
try:
    import ctypes as _ctypes
    _dll_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "pwg_encode.dll")
    if os.path.exists(_dll_path):
        _pwg_dll = _ctypes.CDLL(_dll_path)
        _pwg_dll.pwg_encode_page.argtypes = [
            _ctypes.c_void_p, _ctypes.c_int, _ctypes.c_int, _ctypes.c_int,
            _ctypes.c_void_p, _ctypes.c_int,
        ]
        _pwg_dll.pwg_encode_page.restype = _ctypes.c_int
except Exception:
    _pwg_dll = None


def _pwg_encode_array(arr):
    """arr: (H,W) uint8 灰度 或 (H,W,3) uint8 RGB → 整页 PWG 压缩数据（含行重复计数）"""
    import numpy as np
    arr = np.ascontiguousarray(arr)
    if arr.ndim == 2:
        h, w = arr.shape
        bpp = 1
    else:
        h, w = arr.shape[0], arr.shape[1]
        bpp = 3
    if _pwg_dll is not None:
        cap = h * (w * bpp + (w + 127) // 128 + 4) + 64
        buf = (_ctypes.c_uint8 * cap)()
        n = _pwg_dll.pwg_encode_page(arr.ctypes.data, w, h, bpp, buf, cap)
        if n >= 0:
            return bytes(memoryview(buf)[:n])
    # 纯 Python 兜底（与旧版逐字节一致，速度慢一些）
    out = bytearray()
    prev = None
    run = 0
    enc = b""
    for y in range(h):
        row = arr[y]
        rb = row.tobytes()
        if rb == prev and run < 256:
            run += 1
            continue
        if prev is not None:
            out.append(run - 1)
            out.extend(enc)
        prev = rb
        run = 1
        enc = _pwg_encode_row(row, bpp)
    if prev is not None:
        out.append(run - 1)
        out.extend(enc)
    return bytes(out)


def _pwg_page_header(w, h, bw, duplex, tumble, back, total_pages):
    hdr = bytearray(1796)
    def put_str(off, text):
        b = text.encode("ascii")
        hdr[off:off + len(b)] = b
    def put_u32(off, v):
        struct.pack_into(">I", hdr, off, v & 0xFFFFFFFF)
    put_str(0, "PwgRaster")
    put_u32(272, 1 if duplex else 0)          # Duplex
    put_u32(276, PWG_DPI)                     # HWResolution[0]
    put_u32(280, PWG_DPI)                     # HWResolution[1]
    put_u32(340, 1)                           # NumCopies
    put_u32(352, 595)                         # PageSize[0] (A4 宽 pt)
    put_u32(356, 842)                         # PageSize[1] (A4 高 pt)
    put_u32(368, 1 if tumble else 0)          # Tumble（长边翻页 = 0）
    put_u32(372, w)                           # Width
    put_u32(376, h)                           # Height
    put_u32(384, 8)                           # BitsPerColor
    put_u32(388, 8 if bw else 24)             # BitsPerPixel
    put_u32(392, w if bw else w * 3)          # BytesPerLine
    put_u32(396, 0)                           # ColorOrder: chunky
    put_u32(400, 18 if bw else 19)            # ColorSpace: Sgray / Srgb
    put_u32(420, 1 if bw else 3)              # NumColors
    put_u32(452, total_pages)                 # TotalPageCount
    put_u32(456, 0xFFFFFFFF if back else 1)   # CrossFeedTransform
    put_u32(460, 0xFFFFFFFF if back else 1)   # FeedTransform
    put_u32(472, w)                           # ImageBoxRight
    put_u32(476, h)                           # ImageBoxBottom
    put_u32(480, 0xFFFFFF)                    # AlternatePrimary（白）
    put_u32(484, 4)                           # PrintQuality: normal
    put_str(1732, "iso_a4_210x297mm")         # PageSizeName
    return bytes(hdr)


def _page_to_array(page, bw):
    """PIL.Image / JPEG bytes / numpy 数组 → 目标尺寸的 numpy 数组"""
    import numpy as np
    from PIL import Image
    if isinstance(page, np.ndarray):
        return page
    if isinstance(page, (bytes, bytearray)):
        img = Image.open(io.BytesIO(page))
    else:
        img = page
    mode = "L" if bw else "RGB"
    if img.mode != mode:
        img = img.convert(mode)
    if img.size != (PWG_W, PWG_H):
        img = img.resize((PWG_W, PWG_H), Image.BICUBIC)
    return np.asarray(img, dtype=np.uint8)


def pwg_raster_document(pages, bw=False, duplex=False):
    """把整份文档（多页）编码成一个 PWG Raster 数据流。
    pages 每项可以是 PIL.Image（文字/PDF 直接按 360dpi 渲染）、JPEG bytes 或 numpy 数组。"""
    import numpy as np
    total = len(pages)
    out = bytearray(b"RaS2")
    for idx in range(total):
        arr = _page_to_array(pages[idx], bw)
        back = bool(duplex and (idx % 2 == 1))
        if back:
            # 这台打印机的双面背面是倒着进的（sheet-back = rotated），背面图要转 180°
            arr = np.ascontiguousarray(arr[::-1, ::-1])
        out.extend(_pwg_page_header(PWG_W, PWG_H, bw, duplex, False, back, total))
        out.extend(_pwg_encode_array(arr))
    return bytes(out)


def _ipp_print_pwg(ip, raster_bytes, job_name="手机远程打印", sides="one-sided", bw=False,
                   gz_bytes=None, job=None):
    """IPP Print-Job 一次发整份 PWG Raster 文档（带 sides 让打印机自动双面）"""
    uri = "https://%s:631/ipp/print" % ip
    body = bytearray(b"\x02\x00" + struct.pack(">HI", 0x0002, 1))

    def add(tag, name, val):
        nb = name.encode("utf-8")
        vb = val.encode("utf-8") if isinstance(val, str) else val
        body.extend(bytes([tag]) + struct.pack(">H", len(nb)) + nb + struct.pack(">H", len(vb)) + vb)

    body.extend(b"\x01")
    add(0x47, "attributes-charset", "utf-8")
    add(0x48, "attributes-natural-language", "en")
    add(0x45, "printer-uri", uri)
    add(0x42, "requesting-user-name", "remote-print")
    add(0x42, "job-name", job_name)
    add(0x49, "document-format", "image/pwg-raster")
    send_bytes = raster_bytes
    try:
        gz = gz_bytes if gz_bytes is not None else gzip.compress(raster_bytes, 1)
        if len(gz) < len(raster_bytes):
            add(0x44, "compression", "gzip")
            send_bytes = gz
    except Exception:
        send_bytes = raster_bytes
    body.extend(b"\x02")
    add(0x44, "sides", sides)
    add(0x44, "media", "iso_a4_210x297mm")
    add(0x44, "print-color-mode", "monochrome" if bw else "color")
    body.extend(b"\x03")
    body.extend(send_bytes)
    req = urllib.request.Request(uri, data=bytes(body), headers={"Content-Type": "application/ipp"})
    data = urllib.request.urlopen(req, timeout=180, context=CTX).read()
    status = struct.unpack(">H", data[2:4])[0]
    if status != 0:
        if status in (0x0506, 0x0507):
            raise RuntimeError("打印机正忙或没纸（缺纸时放纸后再发一次）")
        if status == 0x0508:
            raise RuntimeError("打印机还在打上一份（0x0508），等它打完再发一次就行")
        raise RuntimeError("打印机拒绝任务，IPP 状态 0x%04x" % status)
    # 记下打印机给这个任务编的号，取消的时候要用
    if job is not None:
        try:
            kv = _ipp_parse_kv(data)
            if kv.get("job-id"):
                job["printer_job_id"] = kv["job-id"]
            if kv.get("job-uri"):
                job["printer_job_uri"] = kv["job-uri"]
        except Exception:
            pass
    return True


def _ipp_cancel_job(ip, printer_job_id, job_uri=""):
    """IPP Cancel-Job（0x0008，RFC 8011）：让打印机把正在打的任务撤掉。返回 IPP status，0 表示成功。"""
    uri = "https://%s:631/ipp/print" % ip
    body = bytearray(b"\x02\x00" + struct.pack(">HI", 0x0008, 1))

    def add(tag, name, val):
        nb = name.encode("utf-8")
        vb = val.encode("utf-8") if isinstance(val, str) else val
        body.extend(bytes([tag]) + struct.pack(">H", len(nb)) + nb + struct.pack(">H", len(vb)) + vb)

    body.extend(b"\x01")
    add(0x47, "attributes-charset", "utf-8")
    add(0x48, "attributes-natural-language", "en")
    add(0x45, "printer-uri", uri)
    if job_uri:
        add(0x45, "job-uri", job_uri)
    add(0x42, "requesting-user-name", "remote-print")
    body.extend(b"\x02")
    add(0x21, "job-id", struct.pack(">I", int(printer_job_id)))
    body.extend(b"\x03")
    req = urllib.request.Request(uri, data=bytes(body), headers={"Content-Type": "application/ipp"})
    data = urllib.request.urlopen(req, timeout=20, context=CTX).read()
    return struct.unpack(">H", data[2:4])[0]


def _ipp_parse_kv(data):
    """粗略解析 IPP 响应里的几个关键字段"""
    out = {}
    if len(data) < 4:
        return out
    i = 4
    n = len(data)
    while i < n and data[i] != 0x03:
        tag = data[i]
        i += 1
        if tag <= 0x0F:          # 组分隔符（0x01/0x02/0x04/0x05），没有名字和值
            continue
        if i + 2 > n:
            break
        nl = struct.unpack(">H", data[i:i + 2])[0]
        i += 2
        name = data[i:i + nl].decode("utf-8", "ignore")
        i += nl
        if i + 2 > n:
            break
        vl = struct.unpack(">H", data[i:i + 2])[0]
        i += 2
        val = data[i:i + vl]
        i += vl
        if name in ("printer-state", "queued-job-count", "job-id", "job-state",
                    "job-impressions-completed", "job-media-sheets-completed") and len(val) == 4:
            out[name] = struct.unpack(">I", val)[0]
        elif name == "job-uri":
            out[name] = val.decode("utf-8", "ignore")
        elif name in ("printer-state-reasons", "job-state-reasons"):
            out.setdefault(name, []).append(val.decode("utf-8", "ignore"))
    return out


def _printer_status(ip, timeout=4):
    try:
        data = _ipp_get_printer_attributes(ip, timeout)
        return _ipp_parse_kv(data)
    except Exception:
        return {}


def _paper_empty(st):
    rs = " ".join(st.get("printer-state-reasons", []))
    return "media-empty" in rs or "media-needed" in rs


def _wait_printer_idle(ip, timeout=25):
    """如果打印机在忙，等它忙完；返回最后一次查到的状态"""
    t0 = time.time()
    st = _printer_status(ip)
    while st.get("printer-state") == 4 and time.time() - t0 < timeout:
        time.sleep(2)
        st = _printer_status(ip)
    return st


def _to_jpeg(img, quality=88):
    if img.mode in ("RGBA", "LA", "P"):
        bg = __import__("PIL.Image", fromlist=["Image"]).new("RGB", img.size, (255, 255, 255))
        img = img.convert("RGBA")
        bg.paste(img, mask=img.split()[-1])
        img = bg
    elif img.mode != "RGB":
        img = img.convert("RGB")
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=quality)
    return buf.getvalue()


def _gray_jpeg(jpeg_bytes, quality=85):
    """把一页 JPEG 转成黑白（灰度）"""
    from PIL import Image
    img = Image.open(io.BytesIO(jpeg_bytes)).convert("L")
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=quality)
    return buf.getvalue()


def print_jpeg_pages(jpegs, job_name="手机远程打印"):
    ip = find_printer()
    if not ip:
        raise RuntimeError("找不到打印机（检查打印机是否开机、有没有连上 Wi-Fi）")
    warn = ""
    with _print_lock:
        t0 = time.time()
        st = _printer_status(ip)
        while (st.get("printer-state") == 4 and not _paper_empty(st)
               and time.time() - t0 < 15):
            time.sleep(2)
            st = _printer_status(ip)
        if st.get("printer-state") == 4:
            if _paper_empty(st):
                raise RuntimeError("打印机缺纸了，请往纸盒里放纸后再发一次")
            raise RuntimeError("打印机正忙（上一张还没打完），请稍等几秒再试")
        if _paper_empty(st):
            warn = "（打印机现在缺纸，放纸后会自动开始打印）"
        for i, j in enumerate(jpegs):
            name = job_name if len(jpegs) == 1 else "%s p%d" % (job_name, i + 1)
            _ipp_print_jpeg(ip, j, name)
    return len(jpegs), warn


def _set_progress(job, printed, npages, total, ci, ncopies):
    """把进度写进 job：printed_pages（已出完的总页数）+ detail 文案"""
    printed = max(int(job.get("printed_pages", 0)), min(int(printed), total))
    job["printed_pages"] = printed
    in_copy = max(0, min(npages, printed - ci * npages))
    if ncopies > 1:
        job["detail"] = "正在打印 第 %d/%d 页（第 %d/%d 份，共 %d 页）…" % (
            in_copy, npages, ci + 1, ncopies, total)
    else:
        job["detail"] = "正在打印 第 %d/%d 页…" % (in_copy, npages)


def _wait_printed(ip, job, ci, npages, total, ncopies):
    """盯住打印机把第 ci+1 份打完：能问到页数就实时更新 job['printed_pages']；
    打印机不报页数时退回看 printer-state（4 忙 → 3 闲 就算打完）；最多等 5 分钟。"""
    pj = job.get("printer_job_id") if job is not None else None
    base = ci * npages
    t0 = time.time()
    last_imp = base
    saw_busy = False
    while time.time() - t0 < 300:
        if job is not None and job.get("cancel"):
            raise JobCancelled()
        kv = {}
        if pj is not None:
            try:
                kv = _ipp_parse_kv(_ipp_get_job_attributes(ip, pj, timeout=4))
            except Exception:
                kv = {}
        if kv:
            js = kv.get("job-state", 0)
            if "job-impressions-completed" in kv:
                imp = min(total, base + int(kv["job-impressions-completed"]))
                if imp > last_imp:
                    last_imp = imp
            if job is not None:
                _set_progress(job, last_imp, npages, total, ci, ncopies)
                job["updated"] = time.time()
            if js in (7, 8, 9):      # 7 已取消 / 8 出错 / 9 打完
                if job is not None and js == 9:
                    _set_progress(job, base + npages, npages, total, ci, ncopies)
                return
        else:
            st = _printer_status(ip)
            ps = st.get("printer-state", 0)
            if ps == 4:
                saw_busy = True
                if job is not None:
                    _set_progress(job, last_imp, npages, total, ci, ncopies)
                    job["updated"] = time.time()
            elif saw_busy or time.time() - t0 > 6:
                if job is not None:
                    _set_progress(job, base + npages, npages, total, ci, ncopies)
                    job["updated"] = time.time()
                return
        time.sleep(1.5)
    if job is not None:
        job["updated"] = time.time()


def print_pwg_pages(jpegs, bw=False, duplex=False, copies=1, job_name="手机远程打印", job=None):
    """整份文档走 PWG Raster 一次发给打印机；双面由打印机自动翻面。
    每份发完会盯着打印机问已经打完几页，写进 job 给 App 看进度用。"""
    ip = find_printer()
    if not ip:
        raise RuntimeError("找不到打印机（检查打印机是否开机、有没有连上 Wi-Fi）")
    warn = ""
    with _print_lock:
        if job is not None and job.get("cancel"):
            raise JobCancelled()
        t0 = time.time()
        st = _printer_status(ip)
        while (st.get("printer-state") == 4 and not _paper_empty(st)
               and time.time() - t0 < 90):
            if job is not None and job.get("cancel"):
                raise JobCancelled()
            time.sleep(2)
            st = _printer_status(ip)
        if st.get("printer-state") == 4:
            if _paper_empty(st):
                raise RuntimeError("打印机缺纸了，请往纸盒里放纸后再发一次")
            raise RuntimeError("打印机忙了很久还没空（上一份在打），稍后再试一次")
        if _paper_empty(st):
            warn = "（打印机现在缺纸，放纸后会自动开始打印）"
        raster = pwg_raster_document(jpegs, bw=bw, duplex=duplex)
        try:
            gz = gzip.compress(raster, 1)   # 级别 1：比默认 6 快很多，体积略大一点，局域网传得动
        except Exception:
            gz = None
        npages = len(jpegs)
        ncopies = max(1, copies)
        total = npages * ncopies
        if job is not None:
            job["state"] = "printing"
            job["pages"] = total
            job["copies"] = ncopies
            job["printed_pages"] = 0
            job["copy_no"] = 1
            job["detail"] = "正在打印 第 0/%d 页…" % npages if ncopies == 1 else \
                "正在打印 第 0/%d 页（第 1/%d 份，共 %d 页）…" % (npages, ncopies, total)
            job["updated"] = time.time()
        sides = "two-sided-long-edge" if duplex else "one-sided"
        for ci in range(ncopies):
            if job is not None and job.get("cancel"):
                raise JobCancelled()
            if job is not None:
                job["copy_no"] = ci + 1
                job["updated"] = time.time()
            for attempt in range(3):
                try:
                    _ipp_print_pwg(ip, raster, job_name=job_name, sides=sides, bw=bw, gz_bytes=gz, job=job)
                    break
                except RuntimeError as e:
                    # 撞上打印机还在处理上一份（0x0508）：等几秒重试
                    if "0x0508" in str(e) and attempt < 2:
                        time.sleep(4)
                        continue
                    raise
            _wait_printed(ip, job, ci, npages, total, ncopies)
    return total, warn


# ---------------------------------------------------------------- 文字 → 图片

def _font_path():
    for p in (r"C:\Windows\Fonts\msyh.ttc", r"C:\Windows\Fonts\msyh.ttf",
              r"C:\Windows\Fonts\simsun.ttc", r"C:\Windows\Fonts\simhei.ttf"):
        if os.path.exists(p):
            return p
    return None


def text_to_jpegs(text, font_size=34):
    from PIL import Image, ImageDraw, ImageFont

    W, H, M = 1240, 1754, 90      # A4 @150dpi
    fp = _font_path()
    font = ImageFont.truetype(fp, font_size, index=0) if fp else ImageFont.load_default()
    lh = int(font_size * 1.7)
    maxw = W - 2 * M

    # 先按宽度折行
    lines = []
    for para in text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if not para:
            lines.append("")
            continue
        cur = ""
        for ch in para:
            if font.getlength(cur + ch) <= maxw:
                cur += ch
            else:
                lines.append(cur)
                cur = ch
        lines.append(cur)

    pages = []
    img = Image.new("RGB", (W, H), (255, 255, 255))
    d = ImageDraw.Draw(img)
    y = M
    for ln in lines:
        if y + lh > H - M:
            pages.append(img)
            img = Image.new("RGB", (W, H), (255, 255, 255))
            d = ImageDraw.Draw(img)
            y = M
        if ln:
            d.text((M, y), ln, font=font, fill=(20, 20, 20))
        y += lh
    pages.append(img)

    out = []
    for p in pages:
        buf = io.BytesIO()
        p.save(buf, "JPEG", quality=88)
        out.append(buf.getvalue())
    return out


def text_to_images(text, font_size=82):
    """直接在 360dpi（A4 = 2976×4209）上渲染文字页，省掉放大、JPEG 中转，快很多也更清晰"""
    from PIL import Image, ImageDraw, ImageFont

    W, H, M = PWG_W, PWG_H, 216
    fp = _font_path()
    font = ImageFont.truetype(fp, font_size, index=0) if fp else ImageFont.load_default()
    lh = int(font_size * 1.68)
    maxw = W - 2 * M

    lines = []
    for para in text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if not para:
            lines.append("")
            continue
        cur = ""
        for ch in para:
            if font.getlength(cur + ch) <= maxw:
                cur += ch
            else:
                lines.append(cur)
                cur = ch
        lines.append(cur)

    pages = []
    img = Image.new("RGB", (W, H), (255, 255, 255))
    d = ImageDraw.Draw(img)
    y = M
    for ln in lines:
        if y + lh > H - M:
            pages.append(img)
            img = Image.new("RGB", (W, H), (255, 255, 255))
            d = ImageDraw.Draw(img)
            y = M
        if ln:
            d.text((M, y), ln, font=font, fill=(20, 20, 20))
        y += lh
    if lines or not pages:
        pages.append(img)
    return pages


# ---------------------------------------------------------------- PDF → 图片

def _to_rgb_image(img):
    """把带透明通道 / 调色板的图片铺到白底上并转 RGB"""
    from PIL import Image
    if img.mode == "RGB":
        return img
    if img.mode in ("RGBA", "LA", "P"):
        rgba = img.convert("RGBA")
        bg = Image.new("RGB", rgba.size, (255, 255, 255))
        bg.paste(rgba, mask=rgba.split()[-1])
        return bg
    return img.convert("RGB")


def _fit_pwg(img):
    """把一页整理成正好 PWG_W × PWG_H。
    渲染结果和 2976×4209 只差 1~4 个像素时，直接贴到白底画布上（几乎 0 耗时）；
    只有尺寸差得多才做 BICUBIC 重采样（整页重采样在 N2940 上要好几秒，纯属浪费）。"""
    from PIL import Image
    w, h = img.size
    if (w, h) == (PWG_W, PWG_H):
        return img
    if abs(w - PWG_W) <= 4 and abs(h - PWG_H) <= 4:
        if img.mode == "L":
            canvas = Image.new("L", (PWG_W, PWG_H), 255)
        else:
            canvas = Image.new("RGB", (PWG_W, PWG_H), (255, 255, 255))
        canvas.paste(img, ((PWG_W - w) // 2, (PWG_H - h) // 2))
        return canvas
    return img.resize((PWG_W, PWG_H), Image.BICUBIC)


def pdf_to_images(pdf_bytes):
    """PDF 每页直接按接近 360dpi（A4 = 2976×4209）渲染成 PIL 图片，不再先缩到 150dpi 再放大"""
    import pypdfium2 as pdfium

    pdf = pdfium.PdfDocument(pdf_bytes)
    out = []
    n = len(pdf)
    if n == 0:
        raise RuntimeError("PDF 是空的")
    for i in range(n):
        page = pdf[i]
        try:
            w, h = page.get_size()
            if w <= 0 or h <= 0:
                continue
            scale = min(PWG_W / float(w), PWG_H / float(h))
            bitmap = page.render(scale=scale)
            try:
                img = _to_rgb_image(bitmap.to_pil())
                out.append(_fit_pwg(img))
            finally:
                try:
                    bitmap.close()
                except Exception:
                    pass
        finally:
            try:
                page.close()
            except Exception:
                pass
    if not out:
        raise RuntimeError("PDF 没有可打印的页面")
    return out


def pdf_to_jpegs(pdf_bytes):
    import pypdfium2 as pdfium

    pdf = pdfium.PdfDocument(pdf_bytes)
    out = []
    n = len(pdf)
    if n == 0:
        raise RuntimeError("PDF 是空的")
    for i in range(n):
        page = pdf[i]
        w, h = page.get_size()
        scale = 150.0 / 72.0
        if max(w * scale, h * scale) > 2400:
            scale = 2400.0 / max(w, h)
        bitmap = page.render(scale=scale)
        img = bitmap.to_pil()
        out.append(_to_jpeg(img, 85))
        try:
            bitmap.close()
        except Exception:
            pass
    return out


# ---------------------------------------------------------------- Word → PDF (WPS / Word COM)

def word_to_pdf(doc_path):
    """用本机 WPS（或 Word）把 doc/docx 另存为 PDF，返回 pdf 路径"""
    import pythoncom
    import win32com.client

    pythoncom.CoInitialize()
    pdf_path = os.path.join(tempfile.gettempdir(), "rp_%s.pdf" % uuid.uuid4().hex)
    app = None
    last_err = None
    for progid in ("KWPS.Application", "Word.Application"):
        try:
            app = win32com.client.DispatchEx(progid)
            break
        except Exception as e:  # noqa
            last_err = e
            app = None
    if app is None:
        raise RuntimeError("没找到 WPS/Word：%s" % last_err)

    try:
        app.Visible = False
        try:
            app.DisplayAlerts = 0
        except Exception:
            pass
        doc = app.Documents.Open(doc_path, False, True)   # ReadOnly
        try:
            # 17 = wdExportFormatPDF
            doc.ExportAsFixedFormat(pdf_path, 17)
        finally:
            try:
                doc.Close(0)
            except Exception:
                pass
    finally:
        try:
            app.Quit()
        except Exception:
            pass
        try:
            pythoncom.CoUninitialize()
        except Exception:
            pass
    if not os.path.exists(pdf_path):
        raise RuntimeError("Word 转 PDF 失败")
    return pdf_path


# ---------------------------------------------------------------- 分派

def _opts_from(query, jd=None):
    """从 URL 查询串 / JSON 里取打印选项：颜色 bw、双面 manual、份数"""
    src = {}
    try:
        src = {k: v[0] for k, v in parse_qs(query or "", keep_blank_values=True).items()}
    except Exception:
        pass
    if isinstance(jd, dict):
        for k in ("color", "sides", "copies"):
            if jd.get(k) is not None:
                src[k] = jd.get(k)
    color = str(src.get("color", "color")).lower()
    sides = str(src.get("sides", "one")).lower()
    try:
        copies = int(src.get("copies", 1) or 1)
    except Exception:
        copies = 1
    return {
        "bw": color in ("bw", "gray", "grayscale", "mono"),
        "sides": "two" if sides in ("manual", "two", "long", "short", "double", "auto", "duplex", "two-sided-long-edge") else "one",
        "copies": max(1, min(copies, 10)),
    }


def _render_pages(data, filename, text=None):
    """把文字/PDF/图片/Word 渲染成一组 PIL 图片页（不落盘、不转 JPEG），返回 (pages, job_name)"""
    if text is not None:
        return text_to_images(text), "文字打印"

    ext = os.path.splitext(filename or "")[1].lower()
    if ext == ".pdf":
        return pdf_to_images(data), filename or "PDF"

    if ext in (".jpg", ".jpeg", ".png", ".bmp", ".gif", ".webp", ".tif", ".tiff"):
        from PIL import Image
        img = Image.open(io.BytesIO(data))
        if ext == ".gif":
            try:
                img.seek(0)
            except Exception:
                pass
        img = _to_rgb_image(img)
        # 特别大的照片先缩小一点，避免占内存（最终还会缩到 A4 尺寸）
        w, h = img.size
        if max(w, h) > 6000:
            k = 6000.0 / max(w, h)
            img = img.resize((max(1, int(w * k)), max(1, int(h * k))), Image.BICUBIC)
        return [img], filename or "图片"

    if ext in (".doc", ".docx", ".rtf", ".wps", ".txt"):
        if ext == ".txt":
            try:
                t = data.decode("utf-8")
            except UnicodeDecodeError:
                t = data.decode("gbk", errors="ignore")
            return text_to_images(t), "文字打印"
        tmp = os.path.join(tempfile.gettempdir(), "rp_%s%s" % (uuid.uuid4().hex, ext))
        with open(tmp, "wb") as f:
            f.write(data)
        try:
            pdf_path = word_to_pdf(tmp)
            with open(pdf_path, "rb") as f:
                pdf_bytes = f.read()
            os.remove(pdf_path)
        finally:
            try:
                os.remove(tmp)
            except Exception:
                pass
        return pdf_to_images(pdf_bytes), filename or "Word"

    raise RuntimeError("不支持的文件类型：%s（支持 文字 / PDF / 图片 / Word doc·docx）" % (ext or "无扩展名"))


def handle_bytes(data, filename, text=None, opts=None, job=None):
    """按内容类型分派打印，返回 dict: {"msg": ...}，手动双面时另带 need_back/token"""
    opts = opts or {}
    bw = bool(opts.get("bw"))
    sides = opts.get("sides") or "one"
    try:
        copies = max(1, min(int(opts.get("copies") or 1), 10))
    except Exception:
        copies = 1

    pages, job_name = _render_pages(data, filename, text)
    if job is not None:
        job["name"] = job_name
        job["pages"] = len(pages)
        if job.get("cancel"):
            raise JobCancelled()
    # 黑白：PWG 编码时直接转灰度（以前是每页先转灰度再存一遍 JPEG，多花时间）
    duplex = (sides == "two" and len(pages) >= 2)
    n, warn = print_pwg_pages(pages, bw=bw, duplex=duplex, copies=copies, job_name=job_name, job=job)
    mode = "双面（自动）" if duplex else "单面"
    return {"msg": "已打印完成（%s，%s，%d 页）%s" % (job_name, mode, n, warn)}


def print_continue(token):
    """旧的“手动双面第二步”接口；现在双面是打印机自动翻面，已经不需要"""
    return {"msg": "这台打印机是自动双面，发一次就会自动打完正反面，不需要再手动继续打印。"}


# ---------------------------------------------------------------- HTTP 服务

PAGE = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>远程打印</title>
<style>
 body{font-family:-apple-system,"PingFang SC",sans-serif;margin:0;background:#f2f4f8;color:#1b1f24}
 .wrap{max-width:680px;margin:0 auto;padding:18px}
 h1{font-size:22px;margin:10px 0 4px}
 p.tip{color:#66707a;font-size:14px;margin:4px 0 14px}
 .card{background:#fff;border-radius:16px;padding:14px;margin-bottom:14px;box-shadow:0 1px 4px rgba(0,0,0,.06)}
 textarea{width:100%;box-sizing:border-box;height:110px;font-size:16px;border:1px solid #d5dae2;border-radius:10px;padding:10px}
 button{margin-top:10px;width:100%;padding:12px;font-size:17px;font-weight:600;border:0;border-radius:12px;background:#2170e8;color:#fff}
 button.gray{background:#3b3f46}
 #st{font-size:14px;color:#66707a;white-space:pre-wrap;margin-top:8px}
 input[type=file]{width:100%;font-size:15px}
 .opts{display:flex;gap:14px;flex-wrap:wrap;font-size:14px;align-items:center}
 .opts select{margin-left:4px;padding:5px 6px;font-size:14px;border-radius:8px;border:1px solid #d5dae2;background:#fff}
</style></head><body><div class="wrap">
<h1>远程打印 · EPSON L4160</h1>
<p class="tip">文字 / PDF / 图片 / Word（doc·docx）都能直接打，不用转 PDF。</p>
<div class="card opts">
 <label>颜色 <select id="color"><option value="color">彩色</option><option value="bw">黑白</option></select></label>
 <label>双面 <select id="sides"><option value="one">单面</option><option value="two">双面（自动）</option></select></label>
 <label>份数 <select id="copies"><option>1</option><option>2</option><option>3</option><option>4</option><option>5</option></select></label>
</div>
<div class="card">
 <textarea id="t" placeholder="输入要打印的文字…"></textarea>
 <button onclick="sendText()">打印这段文字</button>
</div>
<div class="card">
 <input id="f" type="file" accept=".pdf,.jpg,.jpeg,.png,.gif,.webp,.bmp,.doc,.docx,.rtf,.txt">
 <button class="gray" onclick="sendFile()">上传并打印文件</button>
</div>
<div id="st"></div>
</div>
<script>
const st=document.getElementById('st');
function show(s){st.textContent=s}
function opts(){return {color:document.getElementById('color').value, sides:document.getElementById('sides').value, copies:document.getElementById('copies').value}}
async function afterResult(j){
  if(j && j.need_back){
    if(confirm(j.msg + '\\n\\n翻好纸了吗？点确定继续打印背面')){
      show('正在发送背面…');
      try{const r=await fetch('print_continue?token='+encodeURIComponent(j.token),{method:'POST'}); show(await r.text())}catch(e){show('失败：'+e)}
    }
    return;
  }
  if(!j || !j.job_id){ show(j && j.msg ? j.msg : '已发送'); return; }
  show(j.msg || '已收到，正在处理…');
  for(let i=0;i<600;i++){
    await new Promise(r=>setTimeout(r,1500));
    try{
      const r=await fetch('jobs?id='+encodeURIComponent(j.job_id));
      const o=await r.json();
      if(!o.ok){ show(o.msg||'查询失败'); return; }
      const jb=o.job;
      if(jb.state==='queued') show('排队中…（前面还有 '+((jb.pos||0))+' 个）');
      else if(jb.state==='rendering') show(jb.detail||'正在准备文件…');
      else if(jb.state==='printing') show(jb.detail||'正在打印…');
      else { show(jb.detail || (jb.state==='done'?'已发送打印':'已结束')); return; }
    }catch(e){}
  }
  show('还在处理，稍后刷新页面看结果');
}
async function sendText(){
  const t=document.getElementById('t').value;
  if(!t.trim()){show('先输入文字');return}
  show('正在发送…');
  try{
    const r=await fetch('print_text',{method:'POST',headers:{'Content-Type':'application/json; charset=utf-8'},body:JSON.stringify(Object.assign({text:t}, opts()))});
    await afterResult(await r.json());
  }catch(e){show('失败：'+e)}
}
async function sendFile(){
  const f=document.getElementById('f').files[0];
  if(!f){show('先选一个文件');return}
  show('正在上传 '+f.name+' …');
  const fd=new FormData(); fd.append('file', f, f.name);
  try{
    const r=await fetch('print_file?'+new URLSearchParams(opts()),{method:'POST',body:fd});
    await afterResult(await r.json());
  }catch(e){show('失败：'+e)}
}
</script></body></html>"""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "RemotePrint/1.1"

    def log_message(self, fmt, *args):
        sys.stdout.write("[%s] %s\n" % (time.strftime("%H:%M:%S"), fmt % args))
        sys.stdout.flush()

    # --- helpers
    def _send(self, code, body, ctype="application/json; charset=utf-8"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(body)

    def _send_result(self, r):
        out = {"ok": True, "msg": r.get("msg", "已发送")}
        if r.get("need_back"):
            out["need_back"] = True
            out["token"] = r.get("token", "")
        self._send(200, json.dumps(out, ensure_ascii=False))

    def _check_pin(self, query):
        if not PIN:
            return True
        if ("pin=%s" % PIN) in query or self.headers.get("X-Pin") == PIN:
            return True
        self._send(403, json.dumps({"ok": False, "msg": "PIN 不对"}, ensure_ascii=False))
        return False

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Pin")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _body(self):
        n = int(self.headers.get("Content-Length", "0") or 0)
        if n > MAX_UPLOAD:
            raise RuntimeError("文件太大（上限 %d MB）" % (MAX_UPLOAD // 1024 // 1024))
        return self.rfile.read(n) if n else b""

    # --- GET
    def _auth_route(self, path):
        """口令写在网址路径里：/口令/xxx → 当 xxx 处理；没带对口令返回 None"""
        if not TOKEN:
            return path
        prefix = "/" + TOKEN
        if path == prefix or path == prefix + "/":
            return "/"
        if path.startswith(prefix + "/"):
            return path[len(prefix):]
        return None

    def do_GET(self):
        raw_path = self.path.split("?")[0]
        if TOKEN and raw_path == "/" + TOKEN:
            self.send_response(302)
            self.send_header("Location", "/" + TOKEN + "/")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        path = self._auth_route(raw_path)
        if path is None:
            self._send(403, json.dumps({"ok": False, "msg": "口令不对"}, ensure_ascii=False))
            return
        if path in ("/", "/index.html"):
            self._send(200, PAGE, "text/html; charset=utf-8")
            return
        if path == "/ping":
            ip = find_printer()
            ok = ip is not None
            self._send(200, json.dumps({
                "ok": ok, "app": APP_NAME, "printer": ip or "", "printer_name": PRINTER_NAME,
                "encoder": "dll" if _pwg_dll is not None else "python",
                "time": time.strftime("%Y-%m-%d %H:%M:%S"),
            }, ensure_ascii=False))
            return
        if path == "/jobs":
            q = parse_qs(self.path.split("?", 1)[1]) if "?" in self.path else {}
            jid = (q.get("id") or [""])[0]
            if jid:
                with JOBS_LOCK:
                    job = JOBS.get(jid)
                    pos = 0
                    if job is not None and job["state"] == "queued":
                        for j in JOBS.values():
                            if j is job:
                                break
                            if j["state"] == "queued":
                                pos += 1
                if job is None:
                    self._send(404, json.dumps({"ok": False, "msg": "没找到这个任务（可能已经过期）"}, ensure_ascii=False))
                    return
                self._send(200, json.dumps({"ok": True, "job": _public_job(job, pos)}, ensure_ascii=False))
                return
            self._send(200, json.dumps({"ok": True, "jobs": _list_jobs()}, ensure_ascii=False))
            return
        if path == "/favicon.ico":
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self._send(404, json.dumps({"ok": False, "msg": "not found"}))

    # --- POST
    def do_POST(self):
        path, _, query = self.path.partition("?")
        path = self._auth_route(path)
        if path is None:
            self._send(403, json.dumps({"ok": False, "msg": "口令不对"}, ensure_ascii=False))
            return
        if not self._check_pin(query):
            return
        try:
            raw = self._body()
            if path == "/print_text":
                text = None
                jd = None
                ct = (self.headers.get("Content-Type") or "").lower()
                if "application/json" in ct:
                    try:
                        jd = json.loads(raw.decode("utf-8"))
                        text = jd.get("text")
                    except Exception:
                        text = None
                if text is None and "x-www-form-urlencoded" in ct:
                    q = parse_qs(raw.decode("utf-8", "ignore"))
                    text = (q.get("text") or [""])[0]
                if text is None:
                    text = raw.decode("utf-8", "ignore")
                if not text.strip():
                    raise RuntimeError("文字是空的")
                opts = _opts_from(query, jd)
                job, fresh = _new_job("文字打印", text=text, opts=opts)
                if not fresh:
                    self._send(200, json.dumps({"ok": True, "job_id": job["id"],
                                                "msg": "这段文字已经在队列里了（%s），不重复发送" % _state_cn(job["state"])}, ensure_ascii=False))
                    return
                self._send(200, json.dumps({"ok": True, "job_id": job["id"], "msg": "已收到，正在排队处理…"}, ensure_ascii=False))
                return

            if path == "/print_file":
                filename, data = self._parse_multipart(raw)
                if not data:
                    raise RuntimeError("没收到文件")
                opts = _opts_from(query, None)
                job, fresh = _new_job(filename or "文件", data=data, filename=filename, opts=opts)
                if not fresh:
                    self._send(200, json.dumps({"ok": True, "job_id": job["id"],
                                                "msg": "「%s」已经在队列里了（%s），不重复发送" % (job["name"], _state_cn(job["state"]))}, ensure_ascii=False))
                    return
                self._send(200, json.dumps({"ok": True, "job_id": job["id"], "msg": "已收到，正在排队处理…"}, ensure_ascii=False))
                return

            if path == "/cancel":
                q = parse_qs(query)
                jid = (q.get("id") or [""])[0]
                if not jid and raw:
                    try:
                        jd = json.loads(raw.decode("utf-8"))
                        if isinstance(jd, dict):
                            jid = str(jd.get("id") or "")
                    except Exception:
                        jid = ""
                if not jid:
                    raise RuntimeError("缺少任务 id")
                ok, msg = _cancel_job(jid)
                self._send(200, json.dumps({"ok": bool(ok), "msg": msg}, ensure_ascii=False))
                return

            if path == "/print_continue":
                q = parse_qs(query)
                token = (q.get("token") or [""])[0]
                if not token:
                    raise RuntimeError("缺少 token")
                r = print_continue(token)
                self._send_result(r)
                return

            self._send(404, json.dumps({"ok": False, "msg": "not found"}))
        except Exception as e:  # noqa
            self._send(500, json.dumps({"ok": False, "msg": str(e)}, ensure_ascii=False))

    def _parse_multipart(self, raw):
        ct = self.headers.get("Content-Type", "")
        m = re.search(r'boundary="?([^";]+)"?', ct)
        if not m:
            raise RuntimeError("不是 multipart 请求")
        boundary = m.group(1).encode()
        parts = raw.split(b"--" + boundary)
        for p in parts:
            if b"Content-Disposition" not in p:
                continue
            head, _, body = p.partition(b"\r\n\r\n")
            if not _:
                continue
            if body.endswith(b"\r\n"):
                body = body[:-2]
            fm = re.search(rb'filename="([^"]*)"', head)
            fn = fm.group(1).decode("utf-8", "ignore") if fm else "file.bin"
            return fn, body
        raise RuntimeError("解析上传文件失败")


class _DualStackServer(ThreadingHTTPServer):
    """同时监听 IPv4 和 IPv6（:: 开双栈），IPv6 直连时手机可直接访问。"""
    address_family = socket.AF_INET6

    def server_bind(self):
        try:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        except Exception:
            pass
        super().server_bind()


def _make_server():
    try:
        return _DualStackServer(("::", PORT), Handler)
    except OSError as e:
        print("IPv6 绑定失败，退回 IPv4:", e)
        return ThreadingHTTPServer(("0.0.0.0", PORT), Handler)


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    print("=" * 52)
    print("  远程打印服务已启动")
    print("  本机地址:  http://%s:%d/%s" % (_local_ip(), PORT, ("%s/" % TOKEN) if TOKEN else ""))
    if TOKEN:
        print("  口令:      %s（网址必须带 /口令/，不带一律 403）" % TOKEN)
    print("  打印机 IP: %s" % PRINTER_IP)
    print("  支持: 文字 / PDF / 图片 / Word(doc docx)")
    print("  选项: 彩色/黑白、单面/自动双面、份数")
    print("  关闭这个窗口即停止服务")
    print("=" * 52)
    threading.Thread(target=lambda: probe_printer(PRINTER_IP) or find_printer(), daemon=True).start()
    _ensure_worker()
    srv = _make_server()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()