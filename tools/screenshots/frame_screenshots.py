"""Frames the raw offscreen renders: rounded window corners, a soft shadow and a calm backdrop.

Usage: python3 frame_screenshots.py <raw-dir> <output-dir>
"""

import sys
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

PADDING = 112
WINDOW_RADIUS = 26
BACKDROP_TOP = (236, 238, 242)
BACKDROP_BOTTOM = (214, 219, 228)
WINDOWS = ["settings-disks.png", "settings-accounts.png", "settings-general.png"]
MENU = "menubar.png"


def backdrop(size):
    width, height = size
    gradient = Image.new("RGB", (1, height))
    for y in range(height):
        t = y / max(height - 1, 1)
        gradient.putpixel((0, y), tuple(round(a + (b - a) * t) for a, b in zip(BACKDROP_TOP, BACKDROP_BOTTOM)))
    return gradient.resize(size).convert("RGBA")


def rounded_mask(size, radius):
    mask = Image.new("L", size, 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, size[0] - 1, size[1] - 1), radius=radius, fill=255)
    return mask


def shadow(alpha, offset_y, blur, opacity, canvas_size, origin):
    layer = Image.new("L", canvas_size, 0)
    layer.paste(alpha.point(lambda value: round(value * opacity)), (origin[0], origin[1] + offset_y))
    return layer.filter(ImageFilter.GaussianBlur(blur))


def place_on_backdrop(image, alpha, padding_top=PADDING):
    canvas_size = (image.width + PADDING * 2, image.height + padding_top + PADDING)
    canvas = backdrop(canvas_size)
    origin = (PADDING, padding_top)
    ambient = shadow(alpha, 8, 14, 0.16, canvas_size, origin)
    drop = shadow(alpha, 36, 48, 0.28, canvas_size, origin)
    darkness = ImageChops.lighter(ambient, drop)
    canvas = Image.composite(Image.new("RGBA", canvas_size, (20, 24, 32, 255)), canvas, darkness)
    canvas.paste(image, origin, alpha)
    return canvas


def frame_window(raw):
    window = raw.convert("RGBA")
    background = Image.new("RGBA", window.size, (255, 255, 255, 255))
    window = Image.alpha_composite(background, window)
    mask = rounded_mask(window.size, WINDOW_RADIUS)
    border = Image.new("RGBA", window.size, (0, 0, 0, 0))
    ImageDraw.Draw(border).rounded_rectangle(
        (0, 0, window.width - 1, window.height - 1), radius=WINDOW_RADIUS, outline=(0, 0, 0, 46), width=2
    )
    window = Image.alpha_composite(window, border)
    return place_on_backdrop(window, mask)


def frame_menu(raw):
    menu = raw.convert("RGBA")
    canvas = backdrop(menu.size)
    canvas.alpha_composite(menu)
    return canvas


def main():
    raw_dir, output_dir = Path(sys.argv[1]), Path(sys.argv[2])
    output_dir.mkdir(parents=True, exist_ok=True)
    for name in WINDOWS:
        framed = frame_window(Image.open(raw_dir / name))
        framed.convert("RGB").save(output_dir / name, optimize=True)
        print(f"{output_dir / name} {framed.width}x{framed.height}")
    framed = frame_menu(Image.open(raw_dir / MENU))
    framed.convert("RGB").save(output_dir / MENU, optimize=True)
    print(f"{output_dir / MENU} {framed.width}x{framed.height}")


if __name__ == "__main__":
    main()
