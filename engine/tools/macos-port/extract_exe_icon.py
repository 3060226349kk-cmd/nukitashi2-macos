#!/usr/bin/env python3
"""Extract highest-quality icon from a Windows PE executable (.exe) and convert to macOS .icns.
If the .exe is omitted or unavailable, generates a clean gradient macOS fallback icon."""
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib


def write_rgba_png(out_png: str, w: int, h: int, raw_pixels: bytes) -> None:
    def chunk(tag: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)

    scanlines = bytearray()
    for y in range(h):
        scanlines.append(0)
        scanlines.extend(raw_pixels[y * w * 4:(y + 1) * w * 4])
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(bytes(scanlines), 9))
        + chunk(b"IEND", b"")
    )
    with open(out_png, "wb") as f:
        f.write(png)


def generate_fallback_png(out_png: str) -> None:
    w = h = 256
    buf = bytearray(w * h * 4)
    radius = 52.0
    for y in range(h):
        ty = y / (h - 1)
        for x in range(w):
            tx = x / (w - 1)
            dx = max(0.0, max(radius - x, x - (w - 1 - radius)))
            dy = max(0.0, max(radius - y, y - (h - 1 - radius)))
            dist = math.hypot(dx, dy)
            if dist > radius + 1.0:
                continue
            alpha = 255 if dist <= radius else int(255 * (radius + 1.0 - dist))
            r = int(248 - 22 * ty)
            g = int(162 + 34 * (1.0 - ty) - 18 * tx)
            b = int(192 + 38 * tx)
            idx = (y * w + x) * 4
            buf[idx:idx + 4] = bytes((min(255, r), min(255, g), min(255, b), alpha))
    write_rgba_png(out_png, w, h, bytes(buf))


def extract_best_png(exe_path: str, out_png: str) -> bool:
    data = open(exe_path, "rb").read()
    if data[:2] != b"MZ":
        return False
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe_off:pe_off + 4] != b"PE\x00\x00":
        return False
    num_sections = struct.unpack_from("<H", data, pe_off + 6)[0]
    opt_size = struct.unpack_from("<H", data, pe_off + 20)[0]
    opt_off = pe_off + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    dd_off = opt_off + (96 if magic == 0x10B else 112)
    res_rva, _ = struct.unpack_from("<II", data, dd_off + 2 * 8)
    if res_rva == 0:
        return False

    sec_off = opt_off + opt_size
    sections = []
    for i in range(num_sections):
        o = sec_off + i * 40
        vsz, va, rsz, ra = struct.unpack_from("<IIII", data, o + 8)
        sections.append((va, max(vsz, rsz), ra))

    def rva_to_off(rva: int):
        for va, span, ra in sections:
            if va <= rva < va + span:
                return ra + (rva - va)
        return None

    res_base = rva_to_off(res_rva)
    if res_base is None:
        return False

    def walk(dir_off: int):
        _, _, _, _, nn, ni = struct.unpack_from("<IIHHHH", data, dir_off)
        out = []
        pos = dir_off + 16
        for _ in range(nn + ni):
            ident, sub = struct.unpack_from("<II", data, pos)
            pos += 8
            target = res_base + (sub & 0x7FFFFFFF)
            if sub & 0x80000000:
                for child_path, leaf in walk(target):
                    out.append(([ident] + child_path, leaf))
            else:
                leaf_rva, leaf_sz = struct.unpack_from("<II", data, target)
                out.append(([ident], (leaf_rva, leaf_sz)))
        return out

    rt_icons = {}
    for path, (rva, sz) in walk(res_base):
        if path[0] == 3 and len(path) >= 2:
            off = rva_to_off(rva)
            if off is not None:
                rt_icons[path[1]] = data[off:off + sz]

    best_score = (-1, -1)
    best_rgba = None
    best_png_bytes = None

    for raw in rt_icons.values():
        if raw[:8] == b"\x89PNG\r\n\x1a\n":
            w, h = struct.unpack_from(">II", raw, 16)
            score = (w * h, 32)
            if score > best_score:
                best_score = score
                best_png_bytes = raw
                best_rgba = None
            continue
        if len(raw) < 40:
            continue
        hdr_sz, w, h2, _planes, bpp, comp = struct.unpack_from("<IiiHHI", raw, 0)
        h = h2 // 2
        if hdr_sz != 40 or w <= 0 or w > 512 or h <= 0 or h > 512 or bpp not in (8, 24, 32) or comp != 0:
            continue
        score = (w * h, bpp)
        if score <= best_score:
            continue

        pos = hdr_sz
        palette = []
        if bpp == 8:
            for _ in range(256):
                b, g, r, _ = raw[pos:pos + 4]
                pos += 4
                palette.append((r, g, b))
        xor_stride = ((w * bpp + 31) // 32) * 4
        and_stride = ((w + 31) // 32) * 4
        xor_buf = raw[pos:pos + xor_stride * h]
        and_buf = raw[pos + xor_stride * h:pos + xor_stride * h + and_stride * h]
        if len(xor_buf) < xor_stride * h:
            continue

        rgba = bytearray(w * h * 4)
        for y in range(h):
            src_y = h - 1 - y
            xrow = src_y * xor_stride
            arow = src_y * and_stride
            for x in range(w):
                if bpp == 32:
                    b, g, r, a = xor_buf[xrow + x * 4:xrow + x * 4 + 4]
                elif bpp == 24:
                    b, g, r = xor_buf[xrow + x * 3:xrow + x * 3 + 3]
                    a = 255
                else:
                    r, g, b = palette[xor_buf[xrow + x]]
                    a = 255
                if len(and_buf) >= and_stride * h and bpp < 32:
                    if and_buf[arow + (x // 8)] & (0x80 >> (x % 8)):
                        a = 0
                dst = (y * w + x) * 4
                rgba[dst:dst + 4] = bytes((r, g, b, a))
        best_score = score
        best_rgba = (w, h, bytes(rgba))
        best_png_bytes = None

    if best_png_bytes is not None:
        with open(out_png, "wb") as f:
            f.write(best_png_bytes)
        return True

    if best_rgba is not None:
        w, h, raw_pixels = best_rgba
        write_rgba_png(out_png, w, h, raw_pixels)
        return True

    return False


def build_icns(png_path: str, icns_path: str) -> None:
    tmp = tempfile.mkdtemp(prefix="exe_icon_")
    try:
        iconset = os.path.join(tmp, "AppIcon.iconset")
        os.makedirs(iconset, exist_ok=True)
        sizes = [
            ("icon_16x16.png", 16),
            ("icon_16x16@2x.png", 32),
            ("icon_32x32.png", 32),
            ("icon_32x32@2x.png", 64),
            ("icon_128x128.png", 128),
            ("icon_128x128@2x.png", 256),
            ("icon_256x256.png", 256),
            ("icon_256x256@2x.png", 512),
            ("icon_512x512.png", 512),
            ("icon_512x512@2x.png", 1024),
        ]
        for fname, px in sizes:
            dst = os.path.join(iconset, fname)
            subprocess.run(
                ["/usr/bin/sips", "-z", str(px), str(px), png_path, "--out", dst],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        subprocess.run(["/usr/bin/iconutil", "-c", "icns", iconset, "-o", icns_path], check=True)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    if len(sys.argv) < 3:
        print(f"Usage: {sys.argv[0]} <game.exe|''> <AppIcon.icns> [fallback.png]", file=sys.stderr)
        sys.exit(2)
    exe_path, icns_path = sys.argv[1], sys.argv[2]
    fallback_png = sys.argv[3] if len(sys.argv) > 3 else None

    os.makedirs(os.path.dirname(os.path.abspath(icns_path)), exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tf:
        tmp_png = tf.name
    try:
        ok = bool(exe_path) and os.path.isfile(exe_path) and extract_best_png(exe_path, tmp_png)
        if not ok:
            if fallback_png and os.path.isfile(fallback_png):
                shutil.copyfile(fallback_png, tmp_png)
            else:
                generate_fallback_png(tmp_png)
        build_icns(tmp_png, icns_path)
        print(f"Generated macOS icon: {icns_path}")
    finally:
        if os.path.exists(tmp_png):
            os.remove(tmp_png)


if __name__ == "__main__":
    main()
