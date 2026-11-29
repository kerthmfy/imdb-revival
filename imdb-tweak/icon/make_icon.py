#!/usr/bin/env python3
"""Draw the IMDb Revival icon: an iOS 6 style glossy tile in IMDb yellow with an
embossed black clapperboard whose slate carries a heartbeat line ("revival").
IMDb's colours, not IMDb's wordmark.

    python3 icon/make_icon.py        # writes icon/master-1024.png and the sizes
"""
import os
from PIL import Image, ImageDraw, ImageFilter, ImageChops

S = 1024                       # master size; every output is downsampled from it
HERE = os.path.dirname(os.path.abspath(__file__))
LAYOUT = os.path.join(HERE, "..", "layout")


def vgradient(w, h, top, bottom):
    g = Image.new("RGB", (1, h))
    for y in range(h):
        t = y / (h - 1)
        g.putpixel((0, y), tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    return g.resize((w, h))


def rounded_mask(w, h, r):
    m = Image.new("L", (w, h), 0)
    ImageDraw.Draw(m).rounded_rectangle((0, 0, w - 1, h - 1), r, fill=255)
    return m


def tile():
    r = int(S * 0.18)
    base = vgradient(S, S, (252, 220, 92), (222, 160, 8)).convert("RGBA")

    # Fine linen-like grain, the texture iOS 6 put under everything.
    noise = Image.effect_noise((S, S), 18).convert("L")
    grain = Image.merge("RGBA", (noise, noise, noise, Image.new("L", (S, S), 14)))
    base = Image.alpha_composite(base, grain)

    # Inner edge: light rim at the top, darker rim at the bottom.
    rim = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(rim)
    d.rounded_rectangle((6, 6, S - 7, S - 7), r - 6, outline=(255, 246, 200, 150), width=10)
    rim = rim.filter(ImageFilter.GaussianBlur(4))
    lower = Image.new("L", (S, S), 0)
    ImageDraw.Draw(lower).rectangle((0, S // 2, S, S), fill=255)
    lower = lower.filter(ImageFilter.GaussianBlur(120))
    shade = Image.new("RGBA", (S, S), (120, 70, 0, 0))
    shade.putalpha(ImageChops.multiply(lower, Image.new("L", (S, S), 70)))
    base = Image.alpha_composite(base, shade)
    base = Image.alpha_composite(base, rim)
    return base, r


def clapperboard():
    """Black slate with clapper arm, drawn on its own layer."""
    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    black = (24, 22, 20, 255)

    # Slate body
    bx0, by0, bx1, by1 = int(S * .17), int(S * .40), int(S * .83), int(S * .82)
    d.rounded_rectangle((bx0, by0, bx1, by1), int(S * .045), fill=black)

    # Hinged clapper arm, opened a little, with yellow diagonal stripes.
    arm = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ad = ImageDraw.Draw(arm)
    ax0, ay0, ax1, ay1 = bx0, int(S * .255), bx1, int(S * .355)
    ad.rounded_rectangle((ax0, ay0, ax1, ay1), int(S * .025), fill=black)
    stripes = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    sd = ImageDraw.Draw(stripes)
    step = int(S * .105)
    for x in range(ax0 - S // 4, ax1 + S // 4, step):
        sd.polygon([(x, ay1), (x + step // 2, ay1), (x + step // 2 + (ay1 - ay0), ay0), (x + (ay1 - ay0), ay0)],
                   fill=(245, 197, 24, 255))
    stripe_mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(stripe_mask).rounded_rectangle((ax0 + 14, ay0 + 12, ax1 - 14, ay1 - 12), int(S * .015), fill=255)
    arm.paste(stripes, (0, 0), ImageChops.multiply(stripes.split()[3], stripe_mask))
    arm = arm.rotate(-9, resample=Image.BICUBIC, center=(ax0 + 10, ay1))
    layer = Image.alpha_composite(layer, arm)

    # Stripe band on the body, just under the hinge (as on a real slate).
    band = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    bd = ImageDraw.Draw(band)
    hy0, hy1 = by0 + 18, by0 + int(S * .075)
    for x in range(bx0 - S // 4, bx1 + S // 4, step):
        bd.polygon([(x, hy1), (x + step // 2, hy1), (x + step // 2 + (hy1 - hy0), hy0), (x + (hy1 - hy0), hy0)],
                   fill=(245, 197, 24, 255))
    band_mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(band_mask).rectangle((bx0 + 18, hy0, bx1 - 18, hy1), fill=255)
    layer.paste(band, (0, 0), ImageChops.multiply(band.split()[3], band_mask))

    # Heartbeat across the slate: the "revival".
    cy = int(S * .66)
    pts = [(bx0 + 40, cy), (int(S * .38), cy), (int(S * .43), cy - int(S * .05)),
           (int(S * .48), cy + int(S * .09)), (int(S * .545), cy - int(S * .15)),
           (int(S * .60), cy + int(S * .03)), (int(S * .64), cy), (bx1 - 40, cy)]
    glow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(glow).line(pts, fill=(255, 214, 60, 200), width=int(S * .05), joint="curve")
    glow = glow.filter(ImageFilter.GaussianBlur(14))
    layer = Image.alpha_composite(layer, glow)
    ImageDraw.Draw(layer).line(pts, fill=(255, 226, 90, 255), width=int(S * .028), joint="curve")
    return layer


def emboss(shape):
    """iOS 6 letterpress: light edge below, soft dark shadow, faint top sheen."""
    alpha = shape.split()[3]
    out = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    light = Image.new("RGBA", (S, S), (255, 240, 170, 0))
    light.putalpha(ImageChops.offset(alpha, 0, 8).point(lambda a: int(a * .75)))
    out = Image.alpha_composite(out, light)
    dark = Image.new("RGBA", (S, S), (70, 40, 0, 0))
    dark.putalpha(ImageChops.offset(alpha, 0, 14).filter(ImageFilter.GaussianBlur(16)).point(lambda a: int(a * .55)))
    out = Image.alpha_composite(out, dark)
    out = Image.alpha_composite(out, shape)
    sheen = vgradient(S, S, (90, 90, 90), (24, 22, 20)).convert("RGBA")
    sheen_mask = ImageChops.multiply(alpha, vgradient(S, S, (90, 90, 90), (0, 0, 0)).convert("L"))
    blacks = shape.convert("L").point(lambda v: 255 if v < 60 else 0)
    sheen.putalpha(ImageChops.multiply(sheen_mask, blacks))
    return Image.alpha_composite(out, sheen)


def gloss(r):
    """The classic iOS 6 gloss: a bright arc over the top half."""
    g = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    m = Image.new("L", (S, S), 0)
    ImageDraw.Draw(m).ellipse((-int(S * .35), -int(S * .62), int(S * 1.35), int(S * .50)), fill=255)
    fade = vgradient(S, S, (95, 95, 95), (12, 12, 12)).convert("L")
    g.putalpha(ImageChops.multiply(m, fade))
    return g


def build():
    base, r = tile()
    img = Image.alpha_composite(base, emboss(clapperboard()))
    img = Image.alpha_composite(img, gloss(r))
    edge = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(edge).rounded_rectangle((1, 1, S - 2, S - 2), r, outline=(120, 80, 0, 200), width=4)
    img = Image.alpha_composite(img, edge)
    img.putalpha(ImageChops.multiply(img.split()[3], rounded_mask(S, S, r)))
    return img


def main():
    master = build()
    master.save(os.path.join(HERE, "master-1024.png"))
    master.resize((512, 512), Image.LANCZOS).save(os.path.join(HERE, "icon-512.png"))
    prefs = os.path.join(LAYOUT, "Library", "PreferenceLoader", "Preferences")
    master.resize((29, 29), Image.LANCZOS).save(os.path.join(prefs, "IMDbRevival.png"))
    master.resize((58, 58), Image.LANCZOS).save(os.path.join(prefs, "IMDbRevival@2x.png"))
    # Cydia shows the package's `Icon:` (64 px) in its lists.
    cyd = os.path.join(LAYOUT, "Library", "IMDbRevival")
    master.resize((64, 64), Image.LANCZOS).save(os.path.join(cyd, "icon.png"))
    master.resize((128, 128), Image.LANCZOS).save(os.path.join(cyd, "icon@2x.png"))


if __name__ == "__main__":
    main()
