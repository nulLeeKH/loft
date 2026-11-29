#!/usr/bin/env python3
"""Generate LOFT menubar template icons, the app logo mark and a preview sheet.

Every glyph is described once as vector operations on an 18 x 18 pt grid and
rendered to both SVG and supersampled PNG, so the two formats stay identical.

Usage: python3 tools/icons/generate_icons.py
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parents[2]
OUTPUT_DIR = ROOT / "assets" / "icons"

GRID = 18.0
STROKE = 1.5
SUPERSAMPLE = 16
MENUBAR_SCALES = {"": 1, "@2x": 2, "@3x": 3}

FILL = "fill"
CLEAR = "clear"


@dataclass(frozen=True)
class Polyline:
    points: tuple[tuple[float, float], ...]
    width: float = STROKE
    closed: bool = False


@dataclass(frozen=True)
class Polygon:
    points: tuple[tuple[float, float], ...]


@dataclass(frozen=True)
class RoundedRect:
    x: float
    y: float
    w: float
    h: float
    radius: float
    stroke: float | None = None


@dataclass(frozen=True)
class Ellipse:
    cx: float
    cy: float
    rx: float
    ry: float
    stroke: float | None = None


Shape = Polyline | Polygon | RoundedRect | Ellipse


@dataclass
class Glyph:
    size: float = GRID
    operations: list[tuple[str, Shape]] = field(default_factory=list)

    def fill(self, *shapes: Shape) -> Glyph:
        self.operations.extend((FILL, shape) for shape in shapes)
        return self

    def clear(self, *shapes: Shape) -> Glyph:
        self.operations.extend((CLEAR, shape) for shape in shapes)
        return self


def circle(cx: float, cy: float, r: float, stroke: float | None = None) -> Ellipse:
    return Ellipse(cx, cy, r, r, stroke)


def line(*points: tuple[float, float], width: float = STROKE) -> Polyline:
    return Polyline(tuple(points), width)


# Shared anatomy: a gable "loft" roof sitting over a drive bay.

ROOF = line((2.25, 7.0), (9.0, 2.0), (15.75, 7.0))
DRIVE = RoundedRect(2.75, 9.0, 12.5, 6.5, 1.75, stroke=STROKE)
DRIVE_SLOT = line((5.5, 12.25), (8.25, 12.25))
DRIVE_LED = circle(12.25, 12.25, 1.1)

BADGE_CENTER = (13.5, 13.25)
BADGE_KNOCKOUT = circle(*BADGE_CENTER, 4.6)


def loft_drive(slot: bool = True, led: bool = True) -> Glyph:
    glyph = Glyph().fill(ROOF, DRIVE)
    if slot:
        glyph.fill(DRIVE_SLOT)
    if led:
        glyph.fill(DRIVE_LED)
    return glyph


def badged(badge: list[Shape], knockouts: list[Shape] | None = None) -> Glyph:
    glyph = loft_drive(led=False).clear(BADGE_KNOCKOUT).fill(*badge)
    if knockouts:
        glyph.clear(*knockouts)
    return glyph


def menubar_disconnected() -> Glyph:
    slash = ((2.0, 1.5), (16.0, 16.5))
    return (
        loft_drive(slot=False, led=False)
        .clear(line(*slash, width=STROKE + 2.4))
        .fill(line(*slash))
    )


def menubar_connecting() -> Glyph:
    dots = [circle(x, 12.25, 1.05) for x in (6.0, 9.0, 12.0)]
    return loft_drive(slot=False, led=False).fill(*dots)


def menubar_local_smb() -> Glyph:
    cx, cy = BADGE_CENTER
    house = Polygon(
        (
            (cx, cy - 3.6),
            (cx + 3.4, cy - 0.7),
            (cx + 3.4, cy + 3.1),
            (cx - 3.4, cy + 3.1),
            (cx - 3.4, cy - 0.7),
        )
    )
    door = RoundedRect(cx - 0.9, cy + 0.6, 1.8, 2.6, 0.5)
    return badged([house], [door])


def menubar_offsite_webdav() -> Glyph:
    cx, cy = BADGE_CENTER
    r = 3.35
    width = 1.2
    return badged(
        [
            circle(cx, cy, r, stroke=width),
            Ellipse(cx, cy, r * 0.42, r, stroke=width),
            line((cx - r, cy), (cx + r, cy), width=width),
        ]
    )


def menubar_uploading() -> Glyph:
    cx, cy = BADGE_CENTER
    return badged(
        [
            line((cx, cy + 3.0), (cx, cy - 3.0)),
            line((cx - 2.9, cy - 0.3), (cx, cy - 3.3), (cx + 2.9, cy - 0.3)),
        ]
    )


def menubar_needs_attention() -> Glyph:
    cx, cy = BADGE_CENTER
    return badged(
        [circle(cx, cy, 3.9)],
        [
            line((cx, cy - 2.0), (cx, cy + 0.4), width=1.35),
            circle(cx, cy + 2.15, 0.72),
        ],
    )


MENUBAR_ICONS = {
    "menubar-disconnected": menubar_disconnected,
    "menubar-connecting": menubar_connecting,
    "menubar-local-smb": menubar_local_smb,
    "menubar-offsite-webdav": menubar_offsite_webdav,
    "menubar-uploading": menubar_uploading,
    "menubar-needs-attention": menubar_needs_attention,
}


# App logo: the same roof-over-drive mark, reversed out of a dark tile.

LOGO_GRID = 1024.0
LOGO_INK = "#141414"
LOGO_PAPER = "#F4F1EA"
LOGO_TILE_RADIUS = 228.0
LOGO_STROKE = 64.0


def loft_logo_mark() -> Glyph:
    return Glyph(size=LOGO_GRID).fill(
        line((232, 452), (512, 236), (792, 452), width=LOGO_STROKE),
        RoundedRect(262, 528, 500, 260, 72, stroke=LOGO_STROKE),
        line((372, 658), (500, 658), width=LOGO_STROKE),
        circle(652, 658, 44),
    )


# SVG rendering


def _fmt(value: float) -> str:
    text = f"{value:.3f}".rstrip("0").rstrip(".")
    return "0" if text == "-0" else text


def _points(points: tuple[tuple[float, float], ...]) -> str:
    return " ".join(f"{_fmt(x)},{_fmt(y)}" for x, y in points)


def _svg_shape(shape: Shape, color: str) -> str:
    if isinstance(shape, Polyline):
        tag = "polygon" if shape.closed else "polyline"
        return (
            f'<{tag} points="{_points(shape.points)}" fill="none" stroke="{color}" '
            f'stroke-width="{_fmt(shape.width)}" stroke-linecap="round" stroke-linejoin="round"/>'
        )
    if isinstance(shape, Polygon):
        return f'<polygon points="{_points(shape.points)}" fill="{color}"/>'
    paint = (
        f'fill="none" stroke="{color}" stroke-width="{_fmt(shape.stroke)}"'
        if shape.stroke
        else f'fill="{color}"'
    )
    if isinstance(shape, RoundedRect):
        return (
            f'<rect x="{_fmt(shape.x)}" y="{_fmt(shape.y)}" width="{_fmt(shape.w)}" '
            f'height="{_fmt(shape.h)}" rx="{_fmt(shape.radius)}" {paint}/>'
        )
    return (
        f'<ellipse cx="{_fmt(shape.cx)}" cy="{_fmt(shape.cy)}" rx="{_fmt(shape.rx)}" '
        f'ry="{_fmt(shape.ry)}" {paint}/>'
    )


def glyph_to_svg(glyph: Glyph, color: str = "#000000", background: str | None = None,
                 background_radius: float = 0.0, title: str = "") -> str:
    size = _fmt(glyph.size)
    defs: list[str] = []
    body: list[str] = []
    for mode, shape in glyph.operations:
        if mode == FILL:
            body.append(_svg_shape(shape, color))
            continue
        mask_id = f"knockout-{len(defs) + 1}"
        defs.append(
            f'<mask id="{mask_id}" maskUnits="userSpaceOnUse" x="0" y="0" width="{size}" height="{size}">'
            f'<rect width="{size}" height="{size}" fill="#FFFFFF"/>{_svg_shape(shape, "#000000")}</mask>'
        )
        body = [f'<g mask="url(#{mask_id})">{"".join(body)}</g>']

    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" viewBox="0 0 {size} {size}">'
    ]
    if title:
        parts.append(f"<title>{title}</title>")
    if defs:
        parts.append(f"<defs>{''.join(defs)}</defs>")
    if background:
        parts.append(
            f'<rect width="{size}" height="{size}" rx="{_fmt(background_radius)}" fill="{background}"/>'
        )
    parts.extend(body)
    parts.append("</svg>")
    return "\n".join(parts) + "\n"


# Raster rendering


def _draw_shape(draw: ImageDraw.ImageDraw, shape: Shape, scale: float, value: int) -> None:
    def px(point: tuple[float, float]) -> tuple[float, float]:
        return point[0] * scale, point[1] * scale

    if isinstance(shape, Polyline):
        points = [px(p) for p in shape.points]
        if shape.closed:
            points.append(points[0])
        width = shape.width * scale
        draw.line(points, fill=value, width=round(width))
        radius = width / 2
        for x, y in points:
            draw.ellipse((x - radius, y - radius, x + radius, y + radius), fill=value)
        return
    if isinstance(shape, Polygon):
        draw.polygon([px(p) for p in shape.points], fill=value)
        return

    half = (shape.stroke or 0) * scale / 2
    width = round(shape.stroke * scale) if shape.stroke else 0
    outline = value if shape.stroke else None
    fill = None if shape.stroke else value
    if isinstance(shape, RoundedRect):
        box = (
            shape.x * scale - half,
            shape.y * scale - half,
            (shape.x + shape.w) * scale + half,
            (shape.y + shape.h) * scale + half,
        )
        draw.rounded_rectangle(box, radius=shape.radius * scale + half,
                               fill=fill, outline=outline, width=width)
        return
    box = (
        (shape.cx - shape.rx) * scale - half,
        (shape.cy - shape.ry) * scale - half,
        (shape.cx + shape.rx) * scale + half,
        (shape.cy + shape.ry) * scale + half,
    )
    draw.ellipse(box, fill=fill, outline=outline, width=width)


def glyph_coverage(glyph: Glyph, pixels: int) -> Image.Image:
    canvas = pixels * SUPERSAMPLE
    mask = Image.new("L", (canvas, canvas), 0)
    draw = ImageDraw.Draw(mask)
    scale = canvas / glyph.size
    for mode, shape in glyph.operations:
        _draw_shape(draw, shape, scale, 255 if mode == FILL else 0)
    return mask.resize((pixels, pixels), Image.Resampling.BOX)


def tinted(coverage: Image.Image, rgb: tuple[int, int, int]) -> Image.Image:
    image = Image.new("RGBA", coverage.size, (*rgb, 0))
    image.putalpha(coverage)
    return image


def hex_rgb(value: str) -> tuple[int, int, int]:
    value = value.lstrip("#")
    return tuple(int(value[i:i + 2], 16) for i in (0, 2, 4))


def render_logo_png(pixels: int) -> Image.Image:
    canvas = pixels * 4
    tile = Image.new("L", (canvas, canvas), 0)
    radius = LOGO_TILE_RADIUS * canvas / LOGO_GRID
    ImageDraw.Draw(tile).rounded_rectangle((0, 0, canvas - 1, canvas - 1), radius=radius, fill=255)
    tile = tile.resize((pixels, pixels), Image.Resampling.BOX)

    image = tinted(tile, hex_rgb(LOGO_INK))
    mark = tinted(glyph_coverage(loft_logo_mark(), pixels), hex_rgb(LOGO_PAPER))
    image.alpha_composite(mark)
    return image


def save_png(image: Image.Image, path: Path) -> None:
    image.save(path, format="PNG", optimize=True)


# Preview sheet

PREVIEW_SCALE = 2
LIGHT_BAR = ((236, 236, 236), (0, 0, 0), (60, 60, 60))
DARK_BAR = ((40, 40, 42), (255, 255, 255), (200, 200, 200))
PAPER = (250, 249, 246)
INK = (20, 20, 20)
MUTED = (128, 128, 128)


def _font(size: int, mono: bool = False) -> ImageFont.ImageFont:
    candidates = (
        ["/System/Library/Fonts/SFNSMono.ttf", "/System/Library/Fonts/Menlo.ttc"]
        if mono
        else ["/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Helvetica.ttc"]
    )
    for candidate in candidates:
        if Path(candidate).exists():
            return ImageFont.truetype(candidate, size)
    return ImageFont.load_default(size)


def render_preview(glyphs: dict[str, Glyph]) -> Image.Image:
    s = PREVIEW_SCALE
    column = 168 * s
    margin = 40 * s
    bar_height = 24 * s
    zoom = 4
    actual_px = int(GRID * s)
    zoom_px = actual_px * zoom
    row_height = bar_height + 24 * s + zoom_px + 30 * s
    width = margin * 2 + column * len(glyphs)
    header = 116 * s
    logo_block = 200 * s
    height = header + row_height * 2 + logo_block + 48 * s

    sheet = Image.new("RGBA", (width, height), (*PAPER, 255))
    draw = ImageDraw.Draw(sheet)
    title_font = _font(26 * s)
    body_font = _font(11 * s)
    mono_font = _font(10 * s, mono=True)

    draw.text((margin, 30 * s), "LOFT menubar icons", font=title_font, fill=INK)
    draw.text(
        (margin, 64 * s),
        "Template images · black on transparent, inverted by macOS · 18 pt (36 px @2x) and 4× zoom",
        font=body_font,
        fill=MUTED,
    )

    coverages = {name: glyph_coverage(glyph, actual_px) for name, glyph in glyphs.items()}
    y = header
    for label, (bar_rgb, glyph_rgb, text_rgb) in (("Light menu bar", LIGHT_BAR), ("Dark menu bar", DARK_BAR)):
        draw.text((margin, y - 18 * s), label, font=body_font, fill=INK)
        draw.rectangle((margin, y, width - margin, y + bar_height), fill=bar_rgb)
        panel_top = y + bar_height + 12 * s
        draw.rectangle(
            (margin, panel_top, width - margin, panel_top + zoom_px + 40 * s),
            fill=tuple(int(c * 0.94 + p * 0.06) for c, p in zip(bar_rgb, PAPER)),
        )
        for index, name in enumerate(glyphs):
            left = margin + column * index
            icon = tinted(coverages[name], glyph_rgb)
            sheet.alpha_composite(icon, (left + (column - actual_px) // 2, y + (bar_height - actual_px) // 2))
            enlarged = icon.resize((zoom_px, zoom_px), Image.Resampling.NEAREST)
            sheet.alpha_composite(enlarged, (left + (column - zoom_px) // 2, panel_top + 10 * s))
            caption = name.removeprefix("menubar-")
            text_width = draw.textlength(caption, font=mono_font)
            draw.text(
                (left + (column - text_width) / 2, panel_top + zoom_px + 20 * s),
                caption,
                font=mono_font,
                fill=text_rgb,
            )
        y += row_height + 24 * s

    logo_size = 128 * s
    logo_top = y
    draw.text((margin, logo_top - 18 * s), "App logo mark", font=body_font, fill=INK)
    sheet.alpha_composite(render_logo_png(logo_size), (margin, logo_top))
    small_left = margin + logo_size + 32 * s
    for offset, size in enumerate((64 * s, 32 * s, 16 * s)):
        sheet.alpha_composite(render_logo_png(size), (small_left, logo_top + logo_size - size))
        small_left += size + 24 * s

    draw.text(
        (width - margin - draw.textlength("Built by BURGESS1977™", font=body_font), height - 32 * s),
        "Built by BURGESS1977™",
        font=body_font,
        fill=MUTED,
    )
    return sheet


def main() -> None:
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    glyphs = {name: build() for name, build in MENUBAR_ICONS.items()}

    for name, glyph in glyphs.items():
        (OUTPUT_DIR / f"{name}.svg").write_text(glyph_to_svg(glyph, title=name), encoding="utf-8")
        for suffix, factor in MENUBAR_SCALES.items():
            pixels = int(GRID * factor)
            save_png(tinted(glyph_coverage(glyph, pixels), (0, 0, 0)), OUTPUT_DIR / f"{name}{suffix}.png")

    logo_svg = glyph_to_svg(
        loft_logo_mark(),
        color=LOGO_PAPER,
        background=LOGO_INK,
        background_radius=LOGO_TILE_RADIUS,
        title="LOFT",
    )
    (OUTPUT_DIR / "loft-logo.svg").write_text(logo_svg, encoding="utf-8")
    save_png(render_logo_png(1024), OUTPUT_DIR / "loft-logo-1024.png")
    save_png(render_preview(glyphs), OUTPUT_DIR / "preview.png")

    for path in sorted(OUTPUT_DIR.iterdir()):
        print(path.relative_to(ROOT))


if __name__ == "__main__":
    main()
