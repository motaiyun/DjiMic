#!/usr/bin/env python3
"""Generate Apple HIG macOS squircle AppIcon-1024.png and AppIcon.icns for DjiMic.

Usage:
    python3 -X utf8 -B scripts/generate-icon.py <source-image-path> [--out-dir Resources]
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter


CANVAS_SIZE = 1024
SQUIRCLE_SIZE = 824  # Apple macOS HIG standard (~80.5% of 1024px canvas)
SUPERSAMPLE = 4
SUPERELLIPSE_N = 5.0  # Continuous macOS squircle curvature


def make_squircle_mask(canvas: int, box_size: int, n: float = SUPERELLIPSE_N, ss: int = SUPERSAMPLE) -> Image.Image:
    """Create a smooth supersampled superellipse (Apple HIG squircle) alpha mask."""
    hi = canvas * ss
    half_box = (box_size * ss) / 2.0
    center = (hi - 1) / 2.0

    coords = (np.arange(hi, dtype=np.float32) - center) / half_box
    ax = np.abs(coords)[None, :]
    ay = np.abs(coords)[:, None]
    # Implicit distance proxy: (|x|^n + |y|^n)^(1/n) <= 1.0
    r = np.power(np.power(ax, n) + np.power(ay, n), 1.0 / n)

    # Anti-alias transition over ~1.5 supersampled pixels
    edge_px = 1.5 / half_box
    alpha = np.clip((1.0 - r) / edge_px + 0.5, 0.0, 1.0)
    mask_hi = Image.fromarray((alpha * 255.0 + 0.5).astype(np.uint8), mode="L")
    return mask_hi.resize((canvas, canvas), Image.Resampling.LANCZOS)


def make_rim_highlight(mask: Image.Image, canvas: int, box_size: int) -> Image.Image:
    """Create a subtle top-lit translucent glass inner rim along the squircle edge."""
    inner_mask = make_squircle_mask(canvas, box_size - 4, n=SUPERELLIPSE_N, ss=SUPERSAMPLE)
    outer_arr = np.asarray(mask, dtype=np.float32) / 255.0
    inner_arr = np.asarray(inner_mask, dtype=np.float32) / 255.0
    rim = np.clip(outer_arr - inner_arr, 0.0, 1.0)

    # Subtle vertical gradient: brighter top edge (0.24), softer bottom rim (0.07)
    y = np.linspace(0.0, 1.0, canvas, dtype=np.float32)[:, None]
    margin = (canvas - box_size) / (2.0 * canvas)
    t = np.clip((y - margin) / (1.0 - 2.0 * margin), 0.0, 1.0)
    intensity = 0.24 * (1.0 - t) + 0.07 * t

    rim_alpha = np.clip(rim * intensity * 255.0, 0.0, 255.0).astype(np.uint8)
    rgba = np.zeros((canvas, canvas, 4), dtype=np.uint8)
    rgba[..., 0] = 255
    rgba[..., 1] = 255
    rgba[..., 2] = 255
    rgba[..., 3] = rim_alpha
    return Image.fromarray(rgba, mode="RGBA")


def crop_hero_artwork(src: Image.Image, crop_fraction: float, cx_ratio: float, cy_ratio: float) -> Image.Image:
    """Crop hero artwork with slight optical recentering so the Mic 2 + waves fill the icon boldly."""
    w, h = src.size
    side = int(round(min(w, h) * (1.0 - 2.0 * crop_fraction)))
    cx = w * cx_ratio
    cy = h * cy_ratio
    left = int(round(max(0.0, min(w - side, cx - side / 2.0))))
    top = int(round(max(0.0, min(h - side, cy - side / 2.0))))
    return src.crop((left, top, left + side, top + side))


def render_macos_icon(
    src_path: Path,
    out_png: Path,
    out_icns: Path,
    crop_fraction: float = 0.145,
    cx_ratio: float = 0.54,
    cy_ratio: float = 0.475,
) -> None:
    src = Image.open(src_path).convert("RGBA")
    cropped = crop_hero_artwork(src, crop_fraction=crop_fraction, cx_ratio=cx_ratio, cy_ratio=cy_ratio)

    # Fit cropped artwork cleanly into the 824x824 squircle area centered on the 1024x1024 canvas
    art_sq = cropped.resize((SQUIRCLE_SIZE, SQUIRCLE_SIZE), Image.Resampling.LANCZOS)
    art_canvas = Image.new("RGBA", (CANVAS_SIZE, CANVAS_SIZE), (0, 0, 0, 0))
    offset = (CANVAS_SIZE - SQUIRCLE_SIZE) // 2
    art_canvas.paste(art_sq, (offset, offset))

    squircle_mask = make_squircle_mask(CANVAS_SIZE, SQUIRCLE_SIZE)

    # 1) Soft native macOS drop shadow inside the transparent margin
    shadow_alpha = Image.new("L", (CANVAS_SIZE, CANVAS_SIZE), 0)
    shadow_alpha.paste(squircle_mask, (0, 14))
    shadow_alpha = shadow_alpha.filter(ImageFilter.GaussianBlur(radius=22))
    shadow_arr = (np.asarray(shadow_alpha, dtype=np.float32) * 0.42).astype(np.uint8)
    shadow_rgba = np.zeros((CANVAS_SIZE, CANVAS_SIZE, 4), dtype=np.uint8)
    shadow_rgba[..., 3] = shadow_arr
    canvas = Image.fromarray(shadow_rgba, mode="RGBA")

    # 2) Masked squircle artwork
    masked_art = art_canvas.copy()
    masked_art.putalpha(squircle_mask)
    canvas = Image.alpha_composite(canvas, masked_art)

    # 3) Subtle translucent inner rim highlight
    rim = make_rim_highlight(squircle_mask, CANVAS_SIZE, SQUIRCLE_SIZE)
    canvas = Image.alpha_composite(canvas, rim)

    out_png.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(out_png, format="PNG", optimize=True)

    # 4) Export all 10 Apple iconset sizes and compile AppIcon.icns via iconutil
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
    tmp_dir = Path(tempfile.mkdtemp(prefix="djimic_icon_"))
    try:
        iconset_dir = tmp_dir / "AppIcon.iconset"
        iconset_dir.mkdir(parents=True, exist_ok=True)
        for filename, px in sizes:
            resized = canvas if px == CANVAS_SIZE else canvas.resize((px, px), Image.Resampling.LANCZOS)
            resized.save(iconset_dir / filename, format="PNG")

        out_icns.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["iconutil", "-c", "icns", str(iconset_dir), "-o", str(out_icns)],
            check=True,
        )
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)

    print(f"Generated {out_png} ({out_png.stat().st_size} bytes)")
    print(f"Generated {out_icns} ({out_icns.stat().st_size} bytes)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate macOS HIG AppIcon.icns and AppIcon-1024.png for DjiMic")
    parser.add_argument("source", type=Path, help="Path to 1024x1024 master source artwork")
    parser.add_argument("--out-dir", type=Path, default=Path("Resources"), help="Output directory (default: Resources)")
    parser.add_argument("--crop", type=float, default=0.145, help="Edge crop fraction per side (default: 0.145)")
    parser.add_argument("--cx", type=float, default=0.54, help="Horizontal optical center ratio (default: 0.54)")
    parser.add_argument("--cy", type=float, default=0.475, help="Vertical optical center ratio (default: 0.475)")
    args = parser.parse_args()

    if not args.source.is_file():
        print(f"ERROR: source artwork not found: {args.source}", file=sys.stderr)
        return 1

    render_macos_icon(
        src_path=args.source,
        out_png=args.out_dir / "AppIcon-1024.png",
        out_icns=args.out_dir / "AppIcon.icns",
        crop_fraction=args.crop,
        cx_ratio=args.cx,
        cy_ratio=args.cy,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
