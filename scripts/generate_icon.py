#!/usr/bin/env python3
"""Generate the 1024x1024 app icon PNG using only the Python standard library.

The repository is pushed through a connector that only accepts UTF-8 text
files, so the binary icon cannot be committed. Instead this script runs as
an Xcode shell-script build phase (before Resources/actool) and writes
BooheeScale/Assets.xcassets/AppIcon.appiconset/icon-1024.png.

Design: teal-to-blue gradient background, a white rounded-square scale
platform with a soft shadow, a dark display pill at the top, and four
round metal electrodes. Full-bleed square; iOS applies the corner mask.
"""
import math
import os
import struct
import sys
import zlib

SIZE = 1024


def clamp01(value):
    return max(0.0, min(1.0, value))


def smoothstep(edge0, edge1, value):
    t = clamp01((value - edge0) / (edge1 - edge0))
    return t * t * (3.0 - 2.0 * t)


def rounded_rect_sdf(x, y, cx, cy, half_w, half_h, radius):
    """Signed distance to a rounded rectangle (negative inside)."""
    dx = abs(x - cx) - (half_w - radius)
    dy = abs(y - cy) - (half_h - radius)
    outside = math.hypot(max(dx, 0.0), max(dy, 0.0))
    inside = min(max(dx, dy), 0.0)
    return outside + inside - radius


def blend(base, color, alpha):
    return tuple(base[i] + (color[i] - base[i]) * alpha for i in range(3))


def render():
    pixels = bytearray(SIZE * SIZE * 3)
    # Gradient endpoints (teal -> blue), diagonal.
    top = (0.13, 0.78, 0.72)
    bottom = (0.16, 0.42, 0.95)
    platform = (0.98, 0.99, 1.0)
    platform_edge = (0.82, 0.88, 0.94)
    display = (0.10, 0.16, 0.24)
    display_glow = (0.35, 0.95, 0.85)
    electrode = (0.78, 0.83, 0.88)
    electrode_dark = (0.62, 0.68, 0.74)

    electrode_centers = [
        (SIZE * 0.335, SIZE * 0.545),
        (SIZE * 0.665, SIZE * 0.545),
        (SIZE * 0.335, SIZE * 0.755),
        (SIZE * 0.665, SIZE * 0.755),
    ]
    electrode_radius = SIZE * 0.082

    for y in range(SIZE):
        v = y / (SIZE - 1)
        for x in range(SIZE):
            u = x / (SIZE - 1)
            t = clamp01(0.35 * u + 0.65 * v)
            color = tuple(top[i] + (bottom[i] - top[i]) * t for i in range(3))

            # Soft shadow under the platform.
            shadow_d = rounded_rect_sdf(
                x, y - SIZE * 0.022, SIZE / 2, SIZE * 0.53,
                SIZE * 0.335, SIZE * 0.335, SIZE * 0.105,
            )
            color = blend(color, (0.05, 0.18, 0.30), 0.28 * (1.0 - smoothstep(0, SIZE * 0.045, shadow_d)))

            # Scale platform (white rounded square).
            platform_d = rounded_rect_sdf(
                x, y, SIZE / 2, SIZE * 0.515,
                SIZE * 0.335, SIZE * 0.335, SIZE * 0.105,
            )
            platform_alpha = 1.0 - smoothstep(-1.5, 1.5, platform_d)
            if platform_alpha > 0:
                # Subtle vertical shading + edge line.
                shade = 1.0 - 0.05 * v
                face = tuple(min(1.0, c * shade) for c in platform)
                edge_alpha = 1.0 - smoothstep(0, SIZE * 0.006, abs(platform_d + SIZE * 0.004))
                face = blend(face, platform_edge, 0.7 * edge_alpha)
                color = blend(color, face, platform_alpha)

            # Display pill near the top of the platform.
            display_d = rounded_rect_sdf(
                x, y, SIZE / 2, SIZE * 0.315,
                SIZE * 0.155, SIZE * 0.052, SIZE * 0.052,
            )
            display_alpha = 1.0 - smoothstep(-1.5, 1.5, display_d)
            if display_alpha > 0:
                color = blend(color, display, display_alpha)
                # Three glowing digits as simple rounded bars.
                for i in range(3):
                    digit_d = rounded_rect_sdf(
                        x, y, SIZE * (0.435 + 0.065 * i), SIZE * 0.315,
                        SIZE * 0.016, SIZE * 0.026, SIZE * 0.008,
                    )
                    digit_alpha = 1.0 - smoothstep(-1.5, 1.5, digit_d)
                    if digit_alpha > 0:
                        color = blend(color, display_glow, digit_alpha)

            # Four round electrodes with a metallic radial gradient.
            for cx, cy in electrode_centers:
                dist = math.hypot(x - cx, y - cy)
                alpha = 1.0 - smoothstep(electrode_radius - 1.5, electrode_radius + 1.5, dist)
                if alpha > 0:
                    ratio = clamp01(dist / electrode_radius)
                    metal = tuple(
                        electrode[i] + (electrode_dark[i] - electrode[i]) * ratio
                        for i in range(3)
                    )
                    # Highlight offset toward top-left.
                    highlight = clamp01(1.0 - math.hypot(x - (cx - electrode_radius * 0.35),
                                                         y - (cy - electrode_radius * 0.35))
                                        / (electrode_radius * 0.9))
                    metal = blend(metal, (1.0, 1.0, 1.0), 0.35 * highlight)
                    color = blend(color, metal, alpha)

            index = (y * SIZE + x) * 3
            pixels[index] = int(clamp01(color[0]) * 255)
            pixels[index + 1] = int(clamp01(color[1]) * 255)
            pixels[index + 2] = int(clamp01(color[2]) * 255)
    return pixels


def write_png(path, pixels):
    def chunk(tag, data):
        body = tag + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    raw = bytearray()
    stride = SIZE * 3
    for y in range(SIZE):
        raw.append(0)  # filter: none
        raw.extend(pixels[y * stride:(y + 1) * stride])

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")

    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.write(png)


def main():
    if len(sys.argv) > 1:
        output = sys.argv[1]
    else:
        repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        output = os.path.join(
            repo_root,
            "BooheeScale", "Assets.xcassets", "AppIcon.appiconset", "icon-1024.png",
        )
    write_png(output, render())
    print("Wrote %s (%dx%d)" % (output, SIZE, SIZE))


if __name__ == "__main__":
    main()
