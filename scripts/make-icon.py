#!/usr/bin/env python3
"""Draws Afterword's icons from one geometry and renders every file the app and the web app ship.

    python3 scripts/make-icon.py            write assets/icon/*.svg, assets/AppIcon.icns and the web icons
    python3 scripts/make-icon.py --svg      write the SVGs only (no renderer needed)

The picture is a subway sign: a black plate with a white rule under its top edge, a red route bullet
carrying a white speech bubble, and the conversation trailing behind the bullet as it pulls in, stone
for their messages and ember for yours. Three drawings come out of it:

  assets/icon/app.svg         the macOS icon: Apple's 824 px body on a 1024 canvas, continuous corners, shadow
  assets/icon/app-small.svg   the same plate for the 16 and 32 px sizes: no trail, a bigger bullet
  assets/icon/full-bleed.svg  the plate edge to edge, for iOS and browsers, which round the corners themselves
  web/icon.svg                the bullet alone: the favicon, where a plate would only add a dark square

Rendering needs rsvg-convert (Homebrew: librsvg) and macOS's iconutil. The outputs are committed, so a
build (scripts/bundle.sh) needs neither. Every number is fixed, so a rerun writes the same files."""
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ASSETS = ROOT / "assets"
WEB = ROOT / "web"

PLATE_TOP, PLATE_BOTTOM = "#1c1c1c", "#0b0b0b"
RED = "#b8292d"      # the bullet's red as it sits on black
EMBER = "#d9622b"    # your messages
STONE = "#bdbcb6"    # theirs

BODY = 824           # Apple's macOS icon body on its 1024 canvas
INSET = (1024 - BODY) // 2

# The speech bubble, on a 24 x 24 bullet grid (a circle of radius 11.5 at 12, 12).
BUBBLE = ("M8.6 6.6h6.8A2.6 2.6 0 0 1 18 9.2v3.6a2.6 2.6 0 0 1-2.6 2.6h-4.1L8.2 18.2v-2.8"
          "A2.6 2.6 0 0 1 6 12.8V9.2a2.6 2.6 0 0 1 2.6-2.6z")
BUBBLE_SCALE = 1.15  # the glyph a little larger than its grid, so it carries a letter's weight

# Everything below is in body units (0..824).
RULE_Y, RULE_H = 72, 22
BULLET = (540, 500, 246)                  # cx, cy, r
SMALL_BULLET = (412, 476, 296)
# The trail: offset from the bullet's center, height, length behind it, yours?
TRAIL = [(-196, 42, 380, 0), (-122, 48, 560, 0), (-74, 10, 700, 0), (-38, 50, 470, 1),
         (24, 52, 690, 0), (72, 10, 760, 1), (108, 46, 520, 0), (186, 42, 600, 1)]


def continuous_rect(x0, y0, w, h, r):
    """A rounded rectangle with continuous (curvature-matched) corners, as Apple draws its icon shape."""
    a, b, c, d, e, f, g, k = (1.52866471, 1.08849323, 0.86840689, 0.63149399,
                              0.07491100, 0.37282392, 0.12650564, 0.02777313)
    L, T, R, B = x0, y0, x0 + w, y0 + h

    def p(x, y):
        return f"{x:.2f} {y:.2f}"

    return "".join([
        f"M{p(L + a*r, T)}", f"L{p(R - a*r, T)}",
        f"C{p(R - b*r, T)} {p(R - c*r, T + k*r)} {p(R - d*r, T + e*r)}",
        f"C{p(R - f*r, T + g*r)} {p(R - g*r, T + f*r)} {p(R - e*r, T + d*r)}",
        f"C{p(R - k*r, T + c*r)} {p(R, T + b*r)} {p(R, T + a*r)}",
        f"L{p(R, B - a*r)}",
        f"C{p(R, B - b*r)} {p(R - k*r, B - c*r)} {p(R - e*r, B - d*r)}",
        f"C{p(R - g*r, B - f*r)} {p(R - f*r, B - g*r)} {p(R - d*r, B - e*r)}",
        f"C{p(R - c*r, B - k*r)} {p(R - b*r, B)} {p(R - a*r, B)}",
        f"L{p(L + a*r, B)}",
        f"C{p(L + b*r, B)} {p(L + c*r, B - k*r)} {p(L + d*r, B - e*r)}",
        f"C{p(L + f*r, B - g*r)} {p(L + g*r, B - f*r)} {p(L + e*r, B - d*r)}",
        f"C{p(L + k*r, B - c*r)} {p(L, B - b*r)} {p(L, B - a*r)}",
        f"L{p(L, T + a*r)}",
        f"C{p(L, T + b*r)} {p(L + k*r, T + c*r)} {p(L + e*r, T + d*r)}",
        f"C{p(L + g*r, T + f*r)} {p(L + f*r, T + g*r)} {p(L + d*r, T + e*r)}",
        f"C{p(L + c*r, T + k*r)} {p(L + b*r, T)} {p(L + a*r, T)}", "Z"])


DEFS = """<defs>
  <linearGradient id="plate" x1="0" y1="0" x2="0" y2="1">
    <stop offset="0" stop-color="{top}"/><stop offset="1" stop-color="{bottom}"/>
  </linearGradient>
  <linearGradient id="rim" x1="0" y1="0" x2="0" y2="1">
    <stop offset="0" stop-color="#fff" stop-opacity=".45"/><stop offset=".35" stop-color="#fff" stop-opacity="0"/>
    <stop offset=".8" stop-color="#000" stop-opacity="0"/><stop offset="1" stop-color="#000" stop-opacity=".25"/>
  </linearGradient>
  <linearGradient id="shade" x1="0" y1="0" x2="0" y2="1">
    <stop offset="0" stop-color="#fff" stop-opacity=".10"/><stop offset=".55" stop-color="#fff" stop-opacity="0"/>
    <stop offset="1" stop-color="#000" stop-opacity=".16"/>
  </linearGradient>
  <linearGradient id="edge" x1="0" y1="0" x2="0" y2="1">
    <stop offset="0" stop-color="#fff" stop-opacity=".22"/><stop offset=".25" stop-color="#fff" stop-opacity=".04"/>
    <stop offset="1" stop-color="#fff" stop-opacity=".07"/>
  </linearGradient>
  <linearGradient id="fadein" x1="0" y1="0" x2="1" y2="0">
    <stop offset=".05" stop-color="#fff" stop-opacity=".08"/><stop offset=".62" stop-color="#fff" stop-opacity="1"/>
  </linearGradient>
  <mask id="trail" maskUnits="userSpaceOnUse" x="0" y="0" width="{body}" height="{body}">
    <rect width="{body}" height="{body}" fill="url(#fadein)"/>
  </mask>
  <filter id="drop" x="-20%" y="-20%" width="140%" height="140%">
    <feDropShadow dx="0" dy="10" stdDeviation="12" flood-color="#000" flood-opacity=".35"/>
  </filter>
  <filter id="lift" x="-30%" y="-30%" width="160%" height="160%">
    <feDropShadow dx="0" dy="14" stdDeviation="18" flood-color="#000" flood-opacity=".55"/>
  </filter>
  {extra}
</defs>"""


def bullet(cx, cy, r, glass=True):
    """The route bullet: a red disc with the bubble in white, and a little glass on its rim."""
    k = r / 11.5
    out = [f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="{RED}"/>']
    if glass:
        out += [f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="url(#shade)"/>',
                f'<circle cx="{cx}" cy="{cy}" r="{r - 4}" fill="none" stroke="url(#rim)" stroke-width="8"/>']
    out.append(f'<g transform="translate({cx - 12 * k:.2f} {cy - 12 * k:.2f}) scale({k:.4f}) '
               f'translate(12 12) scale({BUBBLE_SCALE}) translate(-12 -12)"><path d="{BUBBLE}" fill="#fff"/></g>')
    return "".join(out)


def trail(cx, cy):
    rows = []
    for dy, h, length, mine in TRAIL:
        thick = h >= 30
        opacity = (0.95 if mine else 0.6) if thick else (0.75 if mine else 0.4)
        rows.append(f'<rect x="{cx + 20 - length}" y="{cy + dy - h / 2:g}" width="{length}" height="{h}" '
                    f'rx="{h / 2:g}" fill="{EMBER if mine else STONE}" opacity="{opacity}"/>')
    return f'<g mask="url(#trail)">{"".join(rows)}</g>'


def plate(small=False):
    """The sign's face in body units: shade, trail, bullet, rule."""
    parts = [f'<rect width="{BODY}" height="{BODY}" fill="url(#plate)"/>']
    if small:
        parts.append(f'<g filter="url(#lift)">{bullet(*SMALL_BULLET)}</g>')
    else:
        cx, cy, _ = BULLET
        parts.append(trail(cx, cy))
        parts.append(f'<g filter="url(#lift)">{bullet(*BULLET)}</g>')
    parts.append(f'<rect y="{RULE_Y}" width="{BODY}" height="{RULE_H}" fill="#fff"/>')
    return "".join(parts)


def svg(body, extra_defs=""):
    defs = DEFS.format(top=PLATE_TOP, bottom=PLATE_BOTTOM, body=BODY, extra=extra_defs)
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">\n'
            f"{defs}\n{body}\n</svg>\n")


def mac_icon(small=False):
    shape = continuous_rect(0, 0, BODY, BODY, 184)
    clip = f'<clipPath id="body"><path d="{shape}"/></clipPath>'
    body = (f'<g transform="translate({INSET} {INSET})">'
            f'<path d="{shape}" fill="{PLATE_BOTTOM}" filter="url(#drop)"/>'
            f'<g clip-path="url(#body)">{plate(small)}</g>'
            f'<path d="{shape}" fill="none" stroke="url(#edge)" stroke-width="5"/></g>')
    return svg(body, clip)


def full_bleed():
    return svg(f'<g transform="scale({1024 / BODY:.6f})">{plate()}</g>')


def favicon():
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">'
            f"{bullet(12, 12, 11.5, glass=False)}</svg>\n")


def write_svgs():
    (ASSETS / "icon").mkdir(parents=True, exist_ok=True)
    files = {ASSETS / "icon/app.svg": mac_icon(), ASSETS / "icon/app-small.svg": mac_icon(small=True),
             ASSETS / "icon/full-bleed.svg": full_bleed(), WEB / "icon.svg": favicon()}
    for path, text in files.items():
        path.write_text(text)
    return files


def render(src, out, size):
    subprocess.run(["rsvg-convert", "-w", str(size), "-h", str(size), str(src), "-o", str(out)], check=True)


def write_rasters():
    for tool in ("rsvg-convert", "iconutil"):
        if not shutil.which(tool):
            sys.exit(f"make-icon: {tool} not found (rsvg-convert: brew install librsvg; iconutil ships with macOS)")
    with tempfile.TemporaryDirectory() as tmp:
        iconset = Path(tmp) / "AppIcon.iconset"
        iconset.mkdir()
        for points in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                px = points * scale
                src = ASSETS / ("icon/app-small.svg" if px <= 32 else "icon/app.svg")
                name = f"icon_{points}x{points}{'@2x' if scale == 2 else ''}.png"
                render(src, iconset / name, px)
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(ASSETS / "AppIcon.icns")], check=True)
    for name, size in (("icon-192.png", 192), ("icon-512.png", 512), ("apple-touch-icon.png", 180)):
        render(ASSETS / "icon/full-bleed.svg", WEB / name, size)


if __name__ == "__main__":
    write_svgs()
    if "--svg" not in sys.argv[1:]:
        write_rasters()
    print("wrote assets/icon/*.svg, web/icon.svg" + ("" if "--svg" in sys.argv[1:] else
          ", assets/AppIcon.icns, web/icon-192.png, web/icon-512.png, web/apple-touch-icon.png"))
