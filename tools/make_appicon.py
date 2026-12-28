#!/usr/bin/env python3
"""生成 NovelReader 的 1024x1024 App 图标（纯标准库，无第三方依赖，输出不带 alpha 的 RGB PNG）。

用法：python tools/make_appicon.py [输出路径]
默认输出到 NovelReader/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png
"""
from __future__ import annotations

import struct
import sys
import zlib
from pathlib import Path

W = H = 1024
DEFAULT_OUT = Path(__file__).resolve().parent.parent / "NovelReader/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"


def lerp(a, b, t):
    return int(round(a + (b - a) * t))


def rounded_rect_hit(x, y, x0, y0, x1, y1, r):
    if x < x0 or x > x1 or y < y0 or y > y1:
        return False
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    return (x - cx) ** 2 + (y - cy) ** 2 <= r * r


def build_rows():
    rows = []
    # 背景：暖棕竖向渐变
    top = (54, 39, 30)
    bottom = (96, 68, 48)
    # 书页（左右两页，中间留书脊缝）
    page_fill = (245, 237, 222)
    page_edge = (214, 196, 168)
    line_color = (150, 120, 92)
    for y in range(H):
        t = y / (H - 1)
        bg = (lerp(top[0], bottom[0], t), lerp(top[1], bottom[1], t), lerp(top[2], bottom[2], t))
        row = bytearray(bg * W)
        for x in range(W):
            r, g, b = bg
            # 柔和的暗角
            dx = (x - W / 2) / (W / 2)
            dy = (y - H / 2) / (H / 2)
            v = 1.0 - 0.16 * min(1.0, dx * dx + dy * dy)
            r, g, b = int(r * v), int(g * v), int(b * v)
            # 两页
            if rounded_rect_hit(x, y, 196, 300, 500, 730, 26) or rounded_rect_hit(x, y, 524, 300, 828, 730, 26):
                r, g, b = page_fill
                # 页边轻微阴影
                if y > 700 or y < 318 or x < 208 or x > 816:
                    r, g, b = page_edge
                # 书脊一侧的装订阴影
                if (480 < x <= 500) or (524 <= x < 544):
                    r, g, b = page_edge
            # 页内“文字行”
            in_left = 250 <= x <= 446 and rounded_rect_hit(x, y, 196, 300, 500, 730, 26)
            in_right = 578 <= x <= 774 and rounded_rect_hit(x, y, 524, 300, 828, 730, 26)
            if (in_left or in_right) and any(abs(y - ly) <= 9 for ly in (400, 470, 540, 610)):
                r, g, b = line_color
            # 最后一页只画三行
            if in_right and abs(y - 610) <= 9:
                r, g, b = page_fill
            # 书签（右下角）
            if 700 <= x <= 744 and 640 <= y <= 790:
                r, g, b = (196, 120, 74)
            # 书签底部的燕尾缺口
            if 700 <= x <= 744 and 760 <= y <= 790 and abs(x - 722) <= (y - 760) * 0.9:
                r, g, b = page_fill
            i = x * 3
            row[i] = r
            row[i + 1] = g
            row[i + 2] = b
        rows.append(b"\x00" + bytes(row))
    return rows


def chunk(tag: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(tag + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)


def write_png(path: Path, rows) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = b"".join(rows)
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(raw, 9))
    png += chunk(b"IEND", b"")
    path.write_bytes(png)


if __name__ == "__main__":
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_OUT
    write_png(out, build_rows())
    print("wrote", out, out.stat().st_size, "bytes")
