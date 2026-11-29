"""Builds the 1600x1000 BURGESS studio thumbnail. Usage: make_studio_thumbnail.py <out.png> <logo.png> <menubar.png>"""

import sys
from PIL import Image, ImageDraw, ImageFont, ImageFilter

out = sys.argv[1]
logo_path = sys.argv[2]
menu_path = sys.argv[3]
W, H = 1600, 1000
INK = (21, 21, 21)
CREAM = (242, 239, 232)
MUTED = (150, 146, 138)

SF = "/System/Library/Fonts/SFNS.ttf"

def font(path, size, weight=None):
    f = ImageFont.truetype(path, size)
    if weight is not None:
        try:
            f.set_variation_by_axes([100, min(max(size, 17), 96), 400, weight])
        except Exception:
            pass
    return f

canvas = Image.new("RGB", (W, H), INK)
draw = ImageDraw.Draw(canvas)

# Right half: a light panel holding the real menu render.
panel = (760, 0, W, H)
draw.rectangle(panel, fill=CREAM)
menu = Image.open(menu_path).convert("RGBA")
crop = menu.crop((330, 0, menu.width, menu.height))
target = 680
crop = crop.resize((target, round(crop.height * target / crop.width)), Image.LANCZOS)
# The raw render is transparent around the dropdown; give it the calm screenshot backdrop.
crop = Image.alpha_composite(Image.new("RGBA", crop.size, (226, 230, 237, 255)), crop).convert("RGB")
x = 760 + (840 - crop.width) // 2
y = (H - crop.height) // 2
mask = Image.new("L", crop.size, 0)
ImageDraw.Draw(mask).rounded_rectangle((0, 0, crop.width - 1, crop.height - 1), radius=22, fill=255)
shadow = Image.new("L", (W, H), 0)
shadow.paste(mask.point(lambda v: v * 0.35), (x, y + 24))
shadow = shadow.filter(ImageFilter.GaussianBlur(34))
canvas = Image.composite(Image.new("RGB", (W, H), (60, 55, 48)), canvas, shadow)
canvas.paste(crop, (x, y), mask)
draw = ImageDraw.Draw(canvas)

# Left: logo, wordmark, tagline and credit.
logo = Image.open(logo_path).convert("RGBA").resize((168, 168), Image.LANCZOS)
ring = Image.new("RGBA", (176, 176), (0, 0, 0, 0))
ImageDraw.Draw(ring).rounded_rectangle((0, 0, 175, 175), radius=42, outline=(70, 70, 70, 255), width=2)
canvas.paste(ring, (96, 216), ring)
canvas.paste(logo, (100, 220), logo)

draw.text((96, 430), "LOFT", font=font(SF, 168, 700), fill=CREAM)
draw.text((100, 628), "Local & Offsite File Tether", font=font(SF, 34, 500), fill=MUTED)
draw.text((100, 690), "A macOS menubar NAS mounter", font=font(SF, 34, 500), fill=CREAM)
draw.text((100, 738), "for SMB & WebDAV", font=font(SF, 34, 500), fill=CREAM)
draw.text((100, 900), "Built by BURGESS1977™", font=font(SF, 24, 500), fill=MUTED)

canvas.save(out, optimize=True)
print(out, canvas.size)
