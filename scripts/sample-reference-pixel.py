#!/usr/bin/env python3
"""sample-reference-pixel.py — read pixels back out of a committed snapshot PNG.

Why this exists
---------------
docs/VISUAL-QA.md §3b states what colour the committed reference images are
actually made of, so that nobody reads the shipped iOS palette into a picture
recorded with the AppKit substitutions. Numbers in a document rot; an earlier
revision of that section carried three values that no longer matched the files.
This script is the stated method behind them, so the next reader can re-derive
every number instead of trusting the prose.

Stdlib only, on purpose: no Pillow, no ImageMagick, no Swift toolchain, so it
runs in any checkout on any machine and produces the same answer.

Usage
-----
    # colour at one or more points (x,y in PIXELS, not points; the references
    # are recorded at 2x, so a 360x460 view is a 720x920 file)
    scripts/sample-reference-pixel.py <file.png> 2,2 360,300

    # no coordinates: the most common colours, largest area first
    scripts/sample-reference-pixel.py <file.png>

Output is the raw stored RGBA of the file. The committed references carry an
sRGB IEC61966-2.1 profile (`sips -g profile <file>`), so these bytes are sRGB
component values; this script does no colour management of its own and will not
silently convert anything.

It fails loudly on any PNG shape it cannot read exactly (interlaced, 16-bit,
palette, greyscale) rather than guessing — a wrong pixel value read confidently
is the failure mode this whole area exists to prevent.
"""

from __future__ import annotations

import struct
import sys
import zlib
from collections import Counter

_SIGNATURE = b"\x89PNG\r\n\x1a\n"
_CHANNELS = {2: 3, 6: 4}  # colour type -> channels. Truecolour, +/- alpha.


class UnsupportedPNG(Exception):
    """The file is a PNG this reader will not guess at."""


def load(path):
    """Decode a PNG into (width, height, channels, raw RGB(A) bytes)."""
    data = open(path, "rb").read()
    if data[:8] != _SIGNATURE:
        raise UnsupportedPNG(f"{path}: not a PNG")

    pos, idat = 8, bytearray()
    width = height = channels = None
    while pos + 8 <= len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            width, height, depth, colour, _comp, _filt, interlace = struct.unpack(">IIBBBBB", body)
            if depth != 8:
                raise UnsupportedPNG(f"{path}: bit depth {depth}, only 8 is supported")
            if colour not in _CHANNELS:
                raise UnsupportedPNG(f"{path}: colour type {colour}, only 2 and 6 are supported")
            if interlace:
                raise UnsupportedPNG(f"{path}: interlaced, not supported")
            channels = _CHANNELS[colour]
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
        pos += 12 + length

    if width is None:
        raise UnsupportedPNG(f"{path}: no IHDR")

    raw = zlib.decompress(bytes(idat))
    stride = width * channels
    expected = height * (stride + 1)
    if len(raw) != expected:
        raise UnsupportedPNG(f"{path}: {len(raw)} decompressed bytes, expected {expected}")

    out = bytearray(height * stride)
    prev = bytearray(stride)
    read = 0
    for y in range(height):
        filter_type = raw[read]
        read += 1
        line = bytearray(raw[read:read + stride])
        read += stride
        if filter_type == 1:  # Sub
            for i in range(channels, stride):
                line[i] = (line[i] + line[i - channels]) & 0xFF
        elif filter_type == 2:  # Up
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif filter_type == 3:  # Average
            for i in range(stride):
                left = line[i - channels] if i >= channels else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif filter_type == 4:  # Paeth
            for i in range(stride):
                left = line[i - channels] if i >= channels else 0
                upleft = prev[i - channels] if i >= channels else 0
                up = prev[i]
                estimate = left + up - upleft
                da, db, dc = abs(estimate - left), abs(estimate - up), abs(estimate - upleft)
                if da <= db and da <= dc:
                    nearest = left
                elif db <= dc:
                    nearest = up
                else:
                    nearest = upleft
                line[i] = (line[i] + nearest) & 0xFF
        elif filter_type != 0:  # None
            raise UnsupportedPNG(f"{path}: row {y} has unknown filter {filter_type}")
        out[y * stride:(y + 1) * stride] = line
        prev = line

    return width, height, channels, bytes(out)


def pixel(width, channels, buffer, x, y):
    offset = (y * width + x) * channels
    return tuple(buffer[offset:offset + channels])


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2

    path = argv[1]
    width, height, channels, buffer = load(path)
    print(f"{path}  {width}x{height}px  {channels} channels")

    points = argv[2:]
    if not points:
        counts = Counter(
            pixel(width, channels, buffer, x, y)
            for y in range(height)
            for x in range(width)
        )
        total = width * height
        for colour, count in counts.most_common(10):
            print(f"  {colour}  {100.0 * count / total:.2f}% of the image")
        return 0

    for point in points:
        try:
            x, y = (int(value) for value in point.split(","))
        except ValueError:
            print(f"  {point}: not an x,y pair", file=sys.stderr)
            return 2
        if not (0 <= x < width and 0 <= y < height):
            print(f"  {point}: outside {width}x{height}", file=sys.stderr)
            return 2
        print(f"  ({x},{y}) -> {pixel(width, channels, buffer, x, y)}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except UnsupportedPNG as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(2)
