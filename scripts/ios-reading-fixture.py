#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = [
#   "pillow==13.0.0",
#   "numpy==2.4.6",
# ]
# ///
"""A synthetic library that reads like manga, for judging the iOS reader by eye.

    uv run scripts/ios-reading-fixture.py <empty dir>

`ios-perf-fixture.py` (panels and screentone, no words) is for timing. This one
is for *reading*: vertical dialogue with ruby, faces, bleeds, drawings that run
across two pages, landscape double-page scans, chapter title pages, wide scan
margins on yellowed paper — and every folder shape the server can hand out
(work/volume, author/work/volume, work/chapter, a flat folder, zip volumes).
Nothing comes from a real library.

`truth.json` in the root records, for every page, which side of the open book
it was drawn for (`R`, `L`, `W` = both, `S` = alone). The spread rules are
checked against it. macOS only: the lettering uses the system Hiragino fonts.
"""
from __future__ import annotations

import hashlib
import io
import json
import math
import random
import sys
import zipfile
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

W, H = 1125, 1600
SS = 2  # supersampling: line art drawn at 2x and reduced, as a scan would be

GOTHIC = "/System/Library/Fonts/ヒラギノ角ゴシック W6.ttc"
GOTHIC_HEAVY = "/System/Library/Fonts/ヒラギノ角ゴシック W9.ttc"
MINCHO = "/System/Library/Fonts/ヒラギノ明朝 ProN.ttc"


def font(path: str, size: int) -> ImageFont.FreeTypeFont:
    return ImageFont.truetype(path, size=size)


def seeded(*key) -> random.Random:
    digest = hashlib.sha256("/".join(map(str, key)).encode()).digest()
    return random.Random(int.from_bytes(digest[:8], "big"))


# --- lettering ---------------------------------------------------------------

PUNCT = {"、": (0.55, -0.55), "。": (0.55, -0.55)}
ROTATE = set("ー…〜（）「」『』―")


def vertical(draw_on: Image.Image, text: str, x: float, y: float, size: int,
             fill=0, face=GOTHIC, line_gap: float = 1.35, stroke: int = 0,
             stroke_fill=255) -> tuple[float, float]:
    """Vertical right-to-left lettering; `x` is the right edge. Returns (w, h)."""
    f = font(face, size)
    lines = text.split("\n")
    d = ImageDraw.Draw(draw_on)
    tallest = 0.0
    for i, line in enumerate(lines):
        cx = x - size / 2 - i * size * line_gap
        cy = y
        for ch in line:
            if ch in ROTATE:
                cell = Image.new("L", (size * 2, size * 2), 0)
                ImageDraw.Draw(cell).text((size, size), ch, font=f, fill=255, anchor="mm")
                cell = cell.rotate(-90)
                ink = Image.new(draw_on.mode, cell.size, fill)
                draw_on.paste(ink, (int(cx - size), int(cy + size / 2 - size)), cell)
            else:
                ox, oy = PUNCT.get(ch, (0, 0))
                d.text((cx + ox * size, cy + size / 2 + oy * size), ch, font=f, fill=fill,
                       anchor="mm", stroke_width=stroke, stroke_fill=stroke_fill)
            cy += size * 1.04
        tallest = max(tallest, cy - y)
    return (len(lines) * size * line_gap, tallest)


def measure(text: str, size: int, line_gap: float = 1.35) -> tuple[float, float]:
    lines = text.split("\n")
    return (len(lines) * size * line_gap - size * (line_gap - 1),
            max(len(line) for line in lines) * size * 1.04)


# --- drawing -----------------------------------------------------------------

def tone_mask(size: tuple[int, int], pitch: float, density: float) -> Image.Image:
    """45-degree dot screen as an L mask (255 = ink)."""
    w, h = size
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    u, v = (xx + yy) / math.sqrt(2), (xx - yy) / math.sqrt(2)
    wave = np.cos(u * 2 * np.pi / pitch) + np.cos(v * 2 * np.pi / pitch)
    cut = 2.0 - 4.0 * density
    return Image.fromarray(((wave > cut) * 255).astype(np.uint8), "L")


def gradient_tone(size: tuple[int, int], pitch: float, top: float, bottom: float) -> Image.Image:
    w, h = size
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    u, v = (xx + yy) / math.sqrt(2), (xx - yy) / math.sqrt(2)
    wave = np.cos(u * 2 * np.pi / pitch) + np.cos(v * 2 * np.pi / pitch)
    dens = top + (bottom - top) * (yy / max(1, h - 1))
    return Image.fromarray(((wave > 2.0 - 4.0 * dens) * 255).astype(np.uint8), "L")


@dataclass
class Look:
    hair: int
    style: int
    long: bool
    glasses: bool
    outfit: int


CAST = [Look(0, 0, False, False, 0), Look(255, 1, True, False, 1),
        Look(110, 2, False, True, 2), Look(0, 3, True, True, 1)]


def character(img: Image.Image, cx: float, cy: float, r: float, look: Look,
              rnd: random.Random, facing: int = 1, mood: str = "calm",
              color: dict | None = None) -> None:
    """Head of radius r at (cx, cy) with neck and shoulders falling below it."""
    d = ImageDraw.Draw(img)
    black = 0 if img.mode == "L" else (24, 20, 28)
    white = 255 if img.mode == "L" else (255, 255, 255)
    skin = white if color is None else color["skin"]
    hair = look.hair if color is None else color["hair"]
    cloth = [255, 60, 190][look.outfit] if color is None else color["cloth"]
    lw = max(3, int(r * 0.045))
    # body
    body = [(cx - r * 0.35, cy + r * 0.9), (cx - r * 1.55, cy + r * 1.75),
            (cx - r * 1.9, cy + r * 5), (cx + r * 1.9, cy + r * 5),
            (cx + r * 1.55, cy + r * 1.75), (cx + r * 0.35, cy + r * 0.9)]
    d.polygon(body, fill=cloth, outline=black, width=lw)
    d.polygon([(cx - r * 0.32, cy + r * 0.7), (cx - r * 0.36, cy + r * 1.25), (cx, cy + r * 1.75),
               (cx + r * 0.36, cy + r * 1.25), (cx + r * 0.32, cy + r * 0.7)],
              fill=skin, outline=black, width=lw)
    d.line([(cx, cy + r * 1.75), (cx, cy + r * 5)], fill=black, width=lw)
    for s in (-1, 1):
        d.line([(cx + s * r * 0.36, cy + r * 1.25), (cx + s * r * 0.62, cy + r * 1.95),
                (cx, cy + r * 1.8)], fill=black, width=lw)
        d.line([(cx + s * r * 1.12, cy + r * 2.7), (cx + s * r * 1.02, cy + r * 5)],
               fill=black, width=lw)
    # back hair
    if look.long:
        d.polygon([(cx - r * 1.05, cy - r * 0.2), (cx - r * 1.25, cy + r * 1.9),
                   (cx - r * 0.45, cy + r * 1.55), (cx + r * 0.45, cy + r * 1.55),
                   (cx + r * 1.25, cy + r * 1.9), (cx + r * 1.05, cy - r * 0.2)],
                  fill=hair, outline=black, width=lw)
    # face
    jaw = [(cx + r * 0.92 * math.cos(t), cy + (r * 0.92 if math.sin(t) < 0 else r * 1.12) * math.sin(t))
           for t in np.linspace(0, 2 * math.pi, 60)]
    d.polygon(jaw, fill=skin, outline=black, width=lw)
    # eyes
    ex = r * 0.38
    shift = facing * r * 0.12
    for s in (-1, 1):
        px, py = cx + s * ex + shift, cy + r * 0.16
        ew, eh = r * 0.17, r * (0.06 if mood == "closed" else 0.27 if mood == "shock" else 0.23)
        if mood == "closed":
            d.arc((px - ew, py - ew * 0.5, px + ew, py + ew * 0.9), 200, 340, fill=black, width=lw + 2)
        else:
            d.ellipse((px - ew, py - eh, px + ew, py + eh), fill=white, outline=black, width=lw)
            iris = r * (0.07 if mood == "shock" else 0.14)
            d.ellipse((px - iris, py - iris * 1.4, px + iris, py + iris * 1.4), fill=black)
            d.ellipse((px - iris * 0.2, py - iris * 1.2, px + iris * 0.8, py - iris * 0.2), fill=white)
            d.arc((px - ew * 1.15, py - eh * 1.25, px + ew * 1.15, py + eh), 200, 340, fill=black, width=lw + 3)
        tilt = -s * r * 0.08 if mood == "angry" else s * r * 0.03
        d.line([(px - ew, py - r * 0.4 + tilt), (px + ew, py - r * 0.4 - tilt)], fill=black, width=lw + 1)
        if look.glasses:
            d.rounded_rectangle((px - ew * 1.55, py - eh * 1.4, px + ew * 1.55, py + eh * 1.5),
                                radius=r * 0.1, outline=black, width=lw + 1)
    if look.glasses:
        d.line([(cx + shift - r * 0.13, cy + r * 0.12), (cx + shift + r * 0.13, cy + r * 0.12)], fill=black, width=lw + 1)
    d.line([(cx + shift * 1.6, cy + r * 0.42), (cx + shift * 1.6 + facing * r * 0.05, cy + r * 0.5)], fill=black, width=lw)
    mx, my = cx + shift, cy + r * 0.72
    if mood in ("shock", "shout"):
        d.ellipse((mx - r * 0.14, my - r * 0.12, mx + r * 0.14, my + r * 0.18), fill=black)
    elif mood == "angry":
        d.arc((mx - r * 0.2, my, mx + r * 0.2, my + r * 0.25), 200, 340, fill=black, width=lw + 1)
    else:
        d.arc((mx - r * 0.2, my - r * 0.2, mx + r * 0.2, my + r * 0.08), 25, 155, fill=black, width=lw + 1)
    # front hair
    top = [(cx - r * 1.04, cy + r * 0.25), (cx - r * 1.1, cy - r * 0.35), (cx - r * 0.75, cy - r * 0.95),
           (cx, cy - r * 1.18), (cx + r * 0.75, cy - r * 0.95), (cx + r * 1.1, cy - r * 0.35),
           (cx + r * 1.04, cy + r * 0.25)]
    fringe = []
    spikes = [5, 3, 7, 4][look.style]
    for i in range(spikes * 2 + 1):
        t = i / (spikes * 2)
        fx = cx + r * 0.95 - t * r * 1.9
        fringe.append((fx, cy + (r * 0.05 if i % 2 else -r * 0.42) + rnd.uniform(-0.05, 0.05) * r))
    d.polygon(top + fringe, fill=hair, outline=black, width=lw)
    if look.hair == 0 and color is None:
        d.arc((cx - r * 0.7, cy - r * 0.95, cx + r * 0.7, cy + r * 0.1), 215, 300, fill=255, width=lw + 3)


def cityscape(img: Image.Image, box, rnd: random.Random, night: bool) -> None:
    x0, y0, x1, y1 = map(int, box)
    d = ImageDraw.Draw(img)
    black = 0 if img.mode == "L" else (24, 20, 28)
    if night:
        d.rectangle(box, fill=black)
        for _ in range(int((x1 - x0) * (y1 - y0) / 26000)):
            sx, sy = rnd.uniform(x0, x1), rnd.uniform(y0, y0 + (y1 - y0) * 0.6)
            sr = rnd.choice([1.5, 2, 3, 5])
            d.ellipse((sx - sr, sy - sr, sx + sr, sy + sr), fill=255 if img.mode == "L" else (255, 250, 220))
    x = x0
    while x < x1:
        bw = rnd.randint(90, 240)
        bh = rnd.uniform(0.25, 0.6) * (y1 - y0)
        top = y1 - bh
        body = (rnd.choice([255, 225, 200]) if not night else rnd.choice([25, 45, 70]))
        if img.mode != "L":
            body = (body // 2, body // 2 + 10, min(255, body // 2 + 60))
        d.rectangle((x, top, min(x + bw, x1), y1), fill=body, outline=black if not night else 255 if img.mode == "L" else (80, 90, 140), width=4)
        for wy in range(int(top) + 24, y1 - 20, 46):
            for wx in range(int(x) + 18, int(min(x + bw, x1)) - 26, 40):
                lit = rnd.random() < 0.45
                fill = 255 if (night and lit) else 0 if (night or lit) else 255
                if img.mode != "L":
                    fill = (255, 226, 140) if lit else (40, 46, 90)
                d.rectangle((wx, wy, wx + 20, wy + 24), fill=fill, outline=black, width=2)
        x += bw + rnd.randint(-10, 14)


def balloon(img: Image.Image, text: str, right: float, top: float, size: int,
            shout: bool = False, tail: tuple[float, float] | None = None) -> None:
    w, h = measure(text, size)
    pw, ph = w + size * 1.9, h + size * 1.7
    x1, y0 = right, top
    x0, y1 = x1 - pw, y0 + ph
    d = ImageDraw.Draw(img)
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    if shout:
        rnd = seeded(text, "shout")
        pts = []
        for i in range(44):
            a = i / 44 * 2 * math.pi
            k = 1.18 if i % 2 else 0.93 + rnd.uniform(-0.03, 0.03)
            pts.append((cx + pw / 2 * k * math.cos(a), cy + ph / 2 * k * math.sin(a)))
        d.polygon(pts, fill=255, outline=0, width=6)
    else:
        if tail:
            tx, ty = tail
            a = math.atan2(ty - cy, tx - cx)
            bx, by = cx + pw * 0.42 * math.cos(a), cy + ph * 0.42 * math.sin(a)
            n = (-math.sin(a) * size * 0.55, math.cos(a) * size * 0.55)
            tip = (cx + (pw * 0.5 + size * 1.5) * math.cos(a), cy + (ph * 0.5 + size * 1.5) * math.sin(a))
            d.polygon([(bx + n[0], by + n[1]), tip, (bx - n[0], by - n[1])], fill=255, outline=0, width=5)
        d.ellipse((x0, y0, x1, y1), fill=255, outline=0, width=5)
        if tail:
            d.polygon([(bx + n[0] * 0.8, by + n[1] * 0.8), (cx, cy), (bx - n[0] * 0.8, by - n[1] * 0.8)], fill=255)
    vertical(img, text, cx + w / 2, cy - h / 2, size)


def focus_lines(img: Image.Image, box, rnd: random.Random, center=None) -> None:
    x0, y0, x1, y1 = box
    cx, cy = center or ((x0 + x1) / 2, (y0 + y1) / 2)
    d = ImageDraw.Draw(img)
    far = math.hypot(x1 - x0, y1 - y0)
    for _ in range(130):
        a = rnd.uniform(0, 2 * math.pi)
        near = min(x1 - x0, y1 - y0) * rnd.uniform(0.36, 0.55)
        w = rnd.uniform(0.004, 0.016)
        d.polygon([(cx + near * math.cos(a), cy + near * math.sin(a)),
                   (cx + far * math.cos(a - w), cy + far * math.sin(a - w)),
                   (cx + far * math.cos(a + w), cy + far * math.sin(a + w))], fill=0)


LINES = [
    "おかえり\n今日は\n早かったね", "雨、やんだ\nみたいだよ", "……え？", "まだ\n起きてたの？", "ねえ\n聞いてる？",
    "この坂を\nのぼると\n海が見える", "うそだろ……", "だから\n言ったじゃない", "あの店\nもうすぐ\n閉まるって", "ほんとに\nいいの？",
    "先に\n行ってて", "大丈夫\nなんとかなる", "コーヒー\n淹れようか", "なんで\n黙ってたの", "約束\nしたでしょう",
    "待って！", "見て\n灯りがついた", "十年ぶり\nだな", "名前\nまだ聞いて\nなかったね", "帰ろう",
    "その話は\nまた明日", "手\n冷たいよ", "知らない\nふり\nしてたのに", "窓\n開けてもいい？", "ありがとう",
]
SFX = ["ガタン", "ザアア", "ドン", "コツ", "シン…", "バサッ", "ゴトン"]
MOODS = ["calm", "calm", "closed", "shock", "angry", "shout"]


def panel(img: Image.Image, poly, rnd: random.Random, cast: list[Look], big: bool, line_no: int) -> None:
    """Draw one panel's content clipped to its polygon, then its border."""
    xs, ys = [p[0] for p in poly], [p[1] for p in poly]
    x0, y0, x1, y1 = int(min(xs)), int(min(ys)), int(max(xs)), int(max(ys))
    w, h = x1 - x0, y1 - y0
    if w < 40 or h < 40:
        return
    art = Image.new("L", (w, h), 255)
    box = (0, 0, w, h)
    kind = rnd.random()
    if kind < 0.22:
        cityscape(art, box, rnd, night=rnd.random() < 0.55)
    elif kind < 0.45:
        art.paste(70, (0, 0), gradient_tone((w, h), 13, rnd.choice([0.0, 0.34]), rnd.choice([0.0, 0.3])))
    elif kind < 0.6:
        art.paste(95, (0, 0), tone_mask((w, h), 12, rnd.choice([0.12, 0.2, 0.3])))
    elif kind < 0.72:
        focus_lines(art, box, rnd)
    speaker = None
    if kind >= 0.1:
        r = min(w * 0.24, h * rnd.uniform(0.17, 0.27))
        look = rnd.choice(cast)
        cx, cy = w * rnd.uniform(0.3, 0.55), h * rnd.uniform(0.42, 0.56)
        character(art, cx, cy, r, look, rnd, rnd.choice([-1, 1]), rnd.choice(MOODS))
        speaker = (cx, cy)
        if big and w > h * 0.9:
            r2 = r * 0.86
            character(art, w * 0.2, cy + r * 0.3, r2, rnd.choice(cast), rnd, 1, rnd.choice(MOODS))
    if rnd.random() < 0.18:
        vertical(art, rnd.choice(SFX), w * 0.22, h * 0.12, int(min(w, h) * 0.2), face=GOTHIC_HEAVY,
                 stroke=9, stroke_fill=255)
    size = 31 * SS
    if rnd.random() < 0.86:
        text = LINES[line_no % len(LINES)]
        tw, th = measure(text, size)
        if tw + size * 2 < w * 0.98 and th + size * 1.9 < h * 0.98:
            balloon(art, text, w - size * 0.35, size * 0.35, size, shout=text.endswith("！"),
                    tail=speaker)
    mask = Image.new("L", (w, h), 0)
    ImageDraw.Draw(mask).polygon([(px - x0, py - y0) for px, py in poly], fill=255)
    img.paste(art, (x0, y0), mask)
    ImageDraw.Draw(img).polygon(poly, outline=0, width=4 * SS)


def story_page(key: str, side: str, folio: int, line_no: int, title: str) -> Image.Image:
    """An ordinary page. `side` decides where it bleeds and where the folio sits."""
    rnd = seeded(key)
    w, h = W * SS, H * SS
    img = Image.new("L", (w, h), 255)
    gutter, outer, tb, gap_y, gap_x = 78 * SS, 52 * SS, 64 * SS, 22 * SS, 14 * SS
    left = outer if side == "L" else gutter
    right = w - (gutter if side == "L" else outer)
    rows = rnd.choice([3, 3, 3, 4, 2])
    weights = [rnd.uniform(0.8, 1.35) for _ in range(rows)]
    total = h - 2 * tb - gap_y * (rows - 1)
    y = tb
    slant_prev = 0.0
    for i, weight in enumerate(weights):
        rh = total * weight / sum(weights)
        cols = rnd.choice([1, 2, 2, 2, 3]) if rh > h * 0.16 else rnd.choice([2, 3])
        slant = rnd.choice([0, 0, 0, 40, -40]) * SS if i < rows - 1 else 0
        bleed = rnd.random() < 0.34
        x_edges = [left]
        cw = [rnd.uniform(0.8, 1.4) for _ in range(cols)]
        for c in cw:
            x_edges.append(x_edges[-1] + (right - left) * c / sum(cw))
        y0, y1 = y, y + rh
        for c in range(cols):
            a, b = x_edges[c] + (gap_x / 2 if c else 0), x_edges[c + 1] - (gap_x / 2 if c < cols - 1 else 0)
            tilt = rnd.choice([0, 0, 24, -24]) * SS if cols > 1 else 0
            if bleed and side == "R" and c == cols - 1:
                b = w + 20
            if bleed and side == "L" and c == 0:
                a = -20
            f = lambda x, s: s * ((x - left) / max(1, right - left) - 0.5)
            poly = [(a, y0 + f(a, slant_prev)), (b, y0 + f(b, slant_prev)),
                    (b - (tilt if c < cols - 1 else 0), y1 + f(b, slant)), (a - (tilt if c else 0), y1 + f(a, slant))]
            panel(img, poly, rnd, CAST, big=cols == 1, line_no=line_no + i * 3 + c)
        slant_prev = slant
        y = y1 + gap_y
    if rnd.random() < 0.72:
        fx = right - 6 * SS if side == "R" else left + 6 * SS
        ImageDraw.Draw(img).text((fx, h - 36 * SS), str(folio), font=font(MINCHO, 24 * SS), fill=0,
                                 anchor="rm" if side == "R" else "lm")
    return img


def wide_art(key: str, text: str) -> Image.Image:
    """One drawing across both pages (2W x H), no gutter margin."""
    rnd = seeded(key, "wide")
    w, h = 2 * W * SS, H * SS
    img = Image.new("L", (w, h), 255)
    cityscape(img, (0, 0, w, h), rnd, night=rnd.random() < 0.6)
    img.paste(60, (0, int(h * 0.72)), gradient_tone((w, h - int(h * 0.72)), 15, 0.05, 0.45))
    d = ImageDraw.Draw(img)
    moon = (w * 0.5, h * 0.23, h * 0.13)
    d.ellipse((moon[0] - moon[2], moon[1] - moon[2], moon[0] + moon[2], moon[1] + moon[2]), fill=255, outline=0, width=8)
    character(img, w * 0.52, h * 0.5, h * 0.14, CAST[0], rnd, 1, "shock")
    character(img, w * 0.27, h * 0.56, h * 0.115, CAST[1], rnd, 1, "calm")
    character(img, w * 0.79, h * 0.57, h * 0.12, CAST[2], rnd, -1, "closed")
    balloon(img, text, w * 0.96, h * 0.06, 40 * SS, tail=(w * 0.79, h * 0.5))
    vertical(img, rnd.choice(SFX), w * 0.12, h * 0.08, int(h * 0.12), face=GOTHIC_HEAVY, stroke=16, stroke_fill=255)
    return img


PALETTES = [((250, 214, 120), (226, 92, 72)), ((70, 120, 170), (250, 232, 190)), ((36, 40, 78), (240, 190, 92)),
            ((236, 238, 232), (52, 110, 104)), ((198, 62, 60), (250, 240, 226)), ((160, 196, 172), (54, 60, 74)),
            ((244, 180, 170), (74, 52, 88)), ((28, 30, 34), (214, 216, 220))]


def cover(title: str, sub: str, author: str, key: str) -> Image.Image:
    rnd = seeded(key, "cover")
    bg, fg = PALETTES[rnd.randrange(len(PALETTES))]
    w, h = W * SS, H * SS
    img = Image.new("RGB", (w, h), bg)
    d = ImageDraw.Draw(img)
    form = rnd.randrange(4)
    if form == 0:
        cityscape(img, (0, int(h * 0.35), w, h), rnd, True)
    elif form == 1:
        d.ellipse((w * 0.08, h * 0.24, w * 0.92, h * 0.24 + w * 0.84), fill=fg)
    elif form == 2:
        for i in range(-20, 40, 2):
            d.polygon([(i * w / 20, 0), ((i + 1) * w / 20, 0), ((i - 9) * w / 20, h), ((i - 10) * w / 20, h)],
                      fill=tuple(int(a * 0.9 + b * 0.1) for a, b in zip(bg, fg)))
    skin = (252, 226, 204)
    tint = [(44, 36, 40), (232, 200, 120), (120, 72, 52), (58, 72, 112)]
    character(img, w * rnd.uniform(0.42, 0.58), h * 0.5, w * rnd.uniform(0.19, 0.25), CAST[rnd.randrange(4)], rnd,
              rnd.choice([-1, 1]), rnd.choice(["calm", "closed", "calm"]),
              color={"skin": skin, "hair": rnd.choice(tint), "cloth": rnd.choice(PALETTES)[1]})
    size = min(150 * SS, int(h * 0.72 / max(4, len(title))))
    vertical(img, title, w - 70 * SS, 80 * SS, size, fill=fg if form != 1 else (30, 28, 30), face=GOTHIC_HEAVY,
             stroke=10, stroke_fill=bg)
    if sub:
        d.rounded_rectangle((60 * SS, 70 * SS, 60 * SS + 170 * SS, 70 * SS + 170 * SS), radius=0, fill=fg)
        d.text((145 * SS, 155 * SS), sub, font=font(GOTHIC_HEAVY, 100 * SS if len(sub) < 3 else 66 * SS), fill=bg, anchor="mm")
    d.text((70 * SS, h - 90 * SS), author, font=font(MINCHO, 50 * SS), fill=fg, anchor="lm", stroke_width=5, stroke_fill=bg)
    return img


def chapter_title(key: str, no: int, name: str, side: str) -> Image.Image:
    rnd = seeded(key, "chapter")
    w, h = W * SS, H * SS
    img = Image.new("L", (w, h), 255)
    img.paste(120, (0, 0), gradient_tone((w, h), 14, 0.0, 0.34))
    character(img, w * 0.44, h * 0.46, w * 0.24, rnd.choice(CAST), rnd, 1, "calm")
    vertical(img, f"第{no}話", w - 110 * SS, 130 * SS, 62 * SS, face=MINCHO, stroke=8)
    vertical(img, name, w - 210 * SS, 210 * SS, 92 * SS, face=GOTHIC_HEAVY, stroke=12)
    return img


def text_page(lines: list[str], title: str) -> Image.Image:
    w, h = W * SS, H * SS
    img = Image.new("L", (w, h), 255)
    vertical(img, title, w - 150 * SS, 200 * SS, 58 * SS, face=GOTHIC)
    for i, line in enumerate(lines):
        vertical(img, line, w - (290 + i * 92) * SS, 260 * SS, 38 * SS, face=MINCHO)
    return img


def blank() -> Image.Image:
    return Image.new("L", (W * SS, H * SS), 255)


# --- scanning ----------------------------------------------------------------

def old_scan(img: Image.Image, side: str, key: str) -> Image.Image:
    """Yellowed paper on a grey bed: a wide margin, a shadow at the gutter."""
    rnd = seeded(key, "scan")
    page = np.asarray(img.convert("L"), dtype=np.float32) / 255
    paper = np.array([238, 226, 200], dtype=np.float32)
    ink = np.array([52, 44, 40], dtype=np.float32)
    rgb = ink + (paper - ink) * page[:, :, None]
    h, w = page.shape
    ramp = np.linspace(0, 1, w)
    d = ramp if side == "R" else 1 - ramp
    rgb *= (1 - 0.35 * np.exp(-d * 26))[None, :, None]
    out = Image.fromarray(np.clip(rgb, 0, 255).astype(np.uint8), "RGB")
    mx, my = int(w * 0.075), int(h * 0.055)
    bed = Image.new("RGB", (w + 2 * mx, h + 2 * my), (246, 246, 244))
    bed.paste(out, (mx + rnd.randint(-10, 10), my + rnd.randint(-10, 10)))
    return bed.rotate(rnd.uniform(-0.35, 0.35), resample=Image.Resampling.BICUBIC, fillcolor=(246, 246, 244))


def encode(img: Image.Image, ext: str) -> bytes:
    out = io.BytesIO()
    if ext == "jpg":
        img.save(out, "JPEG", quality=84)
    elif ext == "webp":
        img.convert("RGB").save(out, "WEBP", quality=82, method=4)
    elif ext == "avif":
        img.convert("RGB").save(out, "AVIF", quality=72, speed=7)
    else:
        img.save(out, "PNG")
    return out.getvalue()


# --- books -------------------------------------------------------------------

@dataclass
class Leaf:
    name: str
    side: str          # R / L / W / S
    kind: str          # cover, story, art-r, art-l, wide, chapter, text, blank
    arg: dict = field(default_factory=dict)


@dataclass
class Book:
    path: str          # folder, or an archive path ending in .zip
    leaves: list[Leaf]
    ext: str = "jpg"
    scale: float = 1.0
    old: bool = False


CHAPTERS = ["灯りの坂", "雨宿り", "閉店のあと", "遠い改札", "夜の回覧板", "屋根裏", "約束の缶", "潮の匂い"]


def volume(work: str, vol: int, author: str, pages: int, *, art: list[int], wide: list[int],
           chapters: list[int], missing: int | None = None, front: bool = True) -> list[Leaf]:
    """A tankobon: cover alone, page 1 on the left, then right/left pairs.

    `art`: a drawing over two files; must start on a right page. `wide`: the
    same as one landscape scan, which swallows two page numbers. `missing`
    drops one page, as real scans do, so the parity shifts mid-book.
    """
    leaves = [Leaf("cover", "S", "cover", {"title": work, "sub": str(vol), "author": author})]
    folio = 1
    ch = 0
    while folio <= pages:
        side = "L" if folio % 2 else "R"
        arg = {"folio": folio, "line": vol * 7 + folio * 4, "title": work}
        if folio in art and side == "R":
            leaves.append(Leaf("p", "R", "art-r", arg))
            leaves.append(Leaf("p", "L", "art-l", arg))
            folio += 2
            continue
        if folio in wide and side == "R":
            leaves.append(Leaf("p", "W", "wide", arg))
            folio += 2
            continue
        if folio == 1 and front:
            leaves.append(Leaf("p", side, "text", {"lines": [f"第{i + 1}話　{CHAPTERS[(i + vol) % len(CHAPTERS)]}" for i in range(len(chapters))], "title": "目次"}))
        elif folio in chapters:
            ch += 1
            leaves.append(Leaf("p", side, "chapter", {"no": (vol - 1) * len(chapters) + ch, "name": CHAPTERS[(ch - 1 + vol) % len(CHAPTERS)]}))
        else:
            leaves.append(Leaf("p", side, "story", arg))
        folio += 1
    if missing is not None:
        del leaves[missing]
    for i, leaf in enumerate(leaves):
        leaf.name = f"{i + 1:03d}"
    return leaves


def render(leaf: Leaf, key: str) -> Image.Image:
    a = leaf.arg
    if leaf.kind == "cover":
        return cover(a["title"], a["sub"], a["author"], a.get("key", key))
    if leaf.kind == "story":
        return story_page(key, leaf.side, a["folio"], a["line"], a["title"])
    if leaf.kind in ("art-r", "art-l", "wide"):
        art = wide_art(f"{a['title']}{a['folio']}", LINES[a["line"] % len(LINES)])
        if leaf.kind == "wide":
            return art
        half = W * SS
        return art.crop((half, 0, 2 * half, H * SS)) if leaf.kind == "art-r" else art.crop((0, 0, half, H * SS))
    if leaf.kind == "chapter":
        return chapter_title(key, a["no"], a["name"], leaf.side)
    if leaf.kind == "text":
        return text_page(a["lines"], a["title"])
    return blank()


def job(args) -> tuple[str, str, bytes]:
    path, leaf, ext, scale, old = args
    key = f"{path}/{leaf.name}"
    img = render(leaf, key)
    if old and leaf.kind != "cover":
        img = old_scan(img, leaf.side, key)
    size = (round(img.width / SS * scale), round(img.height / SS * scale))
    if leaf.side == "W":  # wide scans are usually saved at the height of a page or less
        size = (round(size[0] * 0.8), round(size[1] * 0.8))
    img = img.resize(size, Image.Resampling.LANCZOS)
    return path, f"{leaf.name}.{ext}", encode(img, ext)


def library() -> list[Book]:
    books: list[Book] = []
    # 作品/第N巻 — the plain layout.
    for v in range(1, 5):
        books.append(Book(f"潮風通り食堂/第{v}巻", volume(
            "潮風通り食堂", v, "堀田みなと", 44, art=[10, 30] if v % 2 else [18], wide=[22] if v != 3 else [8, 34],
            chapters=[3, 17, 33], missing=14 if v == 2 else None)))
    # 作者/作品/第N巻, webp.
    for v in range(1, 4):
        books.append(Book(f"春野いずみ/月のコンビニ/第{v}巻", volume(
            "月のコンビニ", v, "春野いずみ", 30, art=[12], wide=[20], chapters=[3, 16]), ext="webp", scale=0.92))
    books.append(Book("春野いずみ/短編集 夜更かし", volume(
        "夜更かし", 1, "春野いずみ", 24, art=[14], wide=[], chapters=[3, 13]), ext="webp"))
    # 作品/第N話 — a long web serial, many short folders, no covers.
    for c in range(1, 25):
        leaves = [Leaf("p", "L", "chapter", {"no": c, "name": CHAPTERS[c % len(CHAPTERS)]})]
        for i in range(2, 11):
            leaves.append(Leaf("p", "L" if i % 2 else "R", "story", {"folio": i, "line": c * 9 + i * 5, "title": "猫又探偵"}))
        for i, leaf in enumerate(leaves):
            leaf.name = f"{i + 1:02d}"
        books.append(Book(f"猫又探偵/第{c}話", leaves, ext="avif" if c % 3 == 0 else "jpg", scale=0.72))
    # zip volumes in a work folder.
    for v in range(1, 4):
        books.append(Book(f"灯台もりの手紙/灯台もりの手紙 第{v:02d}巻.zip", volume(
            "灯台もりの手紙", v, "小野寺 渚", 32, art=[16], wide=[24] if v == 1 else [], chapters=[3, 19])))
    # a yellowed scan with wide margins, flat folder.
    books.append(Book("古本市の夜", volume("古本市の夜", 1, "三枝 灯", 34, art=[20], wide=[12], chapters=[3, 23]), old=True))
    # fillers: covers and a few pages, so the shelf has something to choose from.
    names = ["バス停の魔女", "星を編む", "三丁目の時計屋", "水曜日のくじら", "からくり横丁", "雪どけ郵便局", "放課後アンテナ",
             "骨董屋は眠らない", "空き地の王さま", "ひだまり工務店", "鉄塔とカナリア", "まよなかラジオ", "夏のあしあと", "ねじまき姫",
             "銀河鉄道保線区", "となりの怪獣", "白線の内側", "きつね坂", "八月の図書係", "おるすばん惑星", "風呂屋の三代目", "深海アパート",
             "金曜の幽霊", "迷子の灯台", "さかさまの街", "青いトタン屋根"]
    authors = ["三枝 灯", "堀田みなと", "小野寺 渚", "春野いずみ", "久我 航", "東雲すず"]
    for i, name in enumerate(names):
        vols = [1, 1, 3, 1, 2][i % 5]
        for v in range(1, vols + 1):
            path = f"{name}/第{v}巻" if vols > 1 else name
            books.append(Book(path, volume(name, v, authors[i % len(authors)], 10, art=[4] if i % 3 == 0 else [],
                                           wide=[8] if i % 4 == 0 else [], chapters=[3]),
                              ext=["jpg", "webp", "jpg", "avif"][i % 4], scale=[1.0, 0.7, 0.85][i % 3]))
    return books


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    root = Path(sys.argv[1])
    if root.exists() and any(root.iterdir()):
        sys.exit(f"refusing to build into a non-empty directory: {root}")
    books = library()
    truth: dict[str, list[dict]] = {}
    jobs = []
    for b in books:
        truth[b.path] = [{"name": f"{leaf.name}.{b.ext}", "side": leaf.side, "kind": leaf.kind} for leaf in b.leaves]
        jobs += [(b.path, leaf, b.ext, b.scale, b.old) for leaf in b.leaves]
    archives: dict[str, list[tuple[str, bytes]]] = {}
    with ProcessPoolExecutor() as pool:
        for path, name, data in pool.map(job, jobs, chunksize=6):
            if path.endswith(".zip"):
                archives.setdefault(path, []).append((name, data))
            else:
                target = root / path / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
    for path, entries in archives.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(target, "w", zipfile.ZIP_STORED) as z:
            for name, data in entries:
                z.writestr(zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0)), data)
    truth_path = root.parent / f"{root.name}-truth.json"
    truth_path.write_text(json.dumps(truth, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"{len(jobs)} pages in {len(books)} books at {root}; sides in {truth_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
