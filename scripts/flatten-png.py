#!/usr/bin/env python3
"""Rewrite an 8-bit RGBA PNG as RGB (no alpha channel), standard library only.

App Store Connect rejects app icons that carry an alpha channel, and
rsvg-convert may write RGBA. The icon artwork is fully opaque, so the
alpha channel is simply dropped (composited over white to be safe).
"""
import struct
import sys
import zlib


def chunks(data):
    pos = 8
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        kind = data[pos + 4:pos + 8]
        yield kind, data[pos + 8:pos + 8 + length]
        pos += 12 + length


def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def main(src, dst):
    data = open(src, "rb").read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", "not a PNG"
    idat = b""
    for kind, body in chunks(data):
        if kind == b"IHDR":
            width, height, depth, color, _, _, interlace = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat += body
    if color == 2:
        # Already RGB (rsvg-convert drops alpha when the image is opaque).
        open(dst, "wb").write(data)
        return
    assert depth == 8 and color == 6 and interlace == 0, "expected 8-bit RGBA, non-interlaced"
    raw = zlib.decompress(idat)
    bpp, stride = 4, width * 4
    prev = bytearray(stride)
    out = bytearray()
    pos = 0
    for _ in range(height):
        ftype = raw[pos]
        line = bytearray(raw[pos + 1:pos + 1 + stride])
        pos += 1 + stride
        for i in range(stride):
            a = line[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            if ftype == 1:
                line[i] = (line[i] + a) & 0xFF
            elif ftype == 2:
                line[i] = (line[i] + b) & 0xFF
            elif ftype == 3:
                line[i] = (line[i] + (a + b) // 2) & 0xFF
            elif ftype == 4:
                line[i] = (line[i] + paeth(a, b, c)) & 0xFF
        prev = line
        out.append(0)
        for i in range(0, stride, 4):
            r, g, bl, al = line[i:i + 4]
            out += bytes((
                (r * al + 255 * (255 - al)) // 255,
                (g * al + 255 * (255 - al)) // 255,
                (bl * al + 255 * (255 - al)) // 255,
            ))

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(out), 9))
    png += chunk(b"IEND", b"")
    open(dst, "wb").write(png)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
