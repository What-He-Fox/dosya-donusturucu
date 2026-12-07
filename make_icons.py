"""Nox uygulama simgesini üretir (Android mipmap + bildirim simgesi).
Kullanım: python3 make_icons.py android/app/src/main/res
"""
import os
import sys

from PIL import Image, ImageDraw

OUT = sys.argv[1] if len(sys.argv) > 1 else "res_preview"
S = 1024
K = 3  # süper örnekleme (kenarlar pürüzsüz olsun)
BG1 = (11, 16, 32)
BG2 = (79, 70, 229)
CY = (34, 211, 238)
VI = (167, 139, 250)
ZOOM = 1.3  # N harfi simgede biraz büyük dursun

DENS = {"mdpi": 1, "hdpi": 1.5, "xhdpi": 2, "xxhdpi": 3, "xxxhdpi": 4}


def grad(size, c1, c2):
    n = 128
    im = Image.new("RGB", (n, n))
    px = im.load()
    for y in range(n):
        for x in range(n):
            t = (x + y) / (2 * (n - 1))
            px[x, y] = tuple(int(a + (b - a) * t) for a, b in zip(c1, c2))
    return im.resize((size, size), Image.BILINEAR)


def glyph(all_white=False):
    """1024x1024 şeffaf zeminde N harfi."""
    W = S * K
    layer = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    white = Image.new("RGBA", (W, W), (255, 255, 255, 255))
    m = Image.new("L", (W, W), 0)
    d = ImageDraw.Draw(m)
    for x0, y0, x1, y1 in [(300, 270, 392, 754), (632, 270, 724, 754)]:
        d.rectangle([x0 * K, y0 * K, x1 * K, y1 * K], fill=255)
    layer.paste(white, (0, 0), m)

    dm = Image.new("L", (W, W), 0)
    ImageDraw.Draw(dm).polygon(
        [(300 * K, 270 * K), (404 * K, 270 * K), (724 * K, 754 * K), (620 * K, 754 * K)],
        fill=255,
    )
    if all_white:
        layer.paste(white, (0, 0), dm)
    else:
        g = grad(W, CY, VI).convert("RGBA")
        layer.paste(g, (0, 0), dm)
    return layer.resize((S, S), Image.LANCZOS)


def zoomed(img, f=ZOOM):
    w = int(S * f)
    big = img.resize((w, w), Image.LANCZOS)
    a = (w - S) // 2
    return big.crop((a, a, a + S, a + S))


def legacy():
    bg = grad(S, BG1, BG2).convert("RGBA")
    bg.alpha_composite(zoomed(glyph()))
    mask = Image.new("L", (S * 2, S * 2), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [0, 0, S * 2 - 1, S * 2 - 1], radius=int(S * 2 * 0.22), fill=255
    )
    mask = mask.resize((S, S), Image.LANCZOS)
    out = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    out.paste(bg, (0, 0), mask)
    return out


def notif(size):
    g = glyph(all_white=True).crop((250, 220, 774, 804))
    g.thumbnail((int(size * 0.85), int(size * 0.85)), Image.LANCZOS)
    out = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    out.paste(g, ((size - g.width) // 2, (size - g.height) // 2), g)
    return out


def save(img, folder, name, size):
    path = os.path.join(OUT, folder)
    os.makedirs(path, exist_ok=True)
    img.resize((size, size), Image.LANCZOS).save(os.path.join(path, name))


def main():
    leg = legacy()
    fg = zoomed(glyph())
    bg = grad(S, BG1, BG2).convert("RGBA")
    nt = notif(384)
    for d, k in DENS.items():
        save(leg, "mipmap-" + d, "ic_launcher.png", round(48 * k))
        save(fg, "mipmap-" + d, "ic_launcher_foreground.png", round(108 * k))
        save(bg, "mipmap-" + d, "ic_launcher_background.png", round(108 * k))
        save(nt, "drawable-" + d, "ic_notif.png", round(24 * k))

    any26 = os.path.join(OUT, "mipmap-anydpi-v26")
    os.makedirs(any26, exist_ok=True)
    with open(os.path.join(any26, "ic_launcher.xml"), "w", encoding="utf-8") as f:
        f.write(
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
            '    <background android:drawable="@mipmap/ic_launcher_background"/>\n'
            '    <foreground android:drawable="@mipmap/ic_launcher_foreground"/>\n'
            "</adaptive-icon>\n"
        )
    leg.save(os.path.join(OUT, "preview_1024.png"))
    print("Simgeler hazır:", OUT)


main()
