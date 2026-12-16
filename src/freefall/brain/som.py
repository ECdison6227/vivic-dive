"""Off-screen Set-of-Mark (SoM) renderer for planner-bound screenshots.

Draws crisp cyan numbered `#N` boxes matching the current `ElementTable` onto an
in-memory copy of the frame JPEG sent ONLY to the planner model:
- Never modifies `frame.jpeg` stored in the ring buffer or validation caches.
- Never shown on screen or captured in user recordings.
- Skips huge container boxes (>60% frame area), tiny slivers (<8px), and
  disabled controls so small text remains legible.
"""

from __future__ import annotations

from io import BytesIO

from PIL import Image, ImageDraw, ImageFont

from ..elements import ACTIONABLE, ElementTable
from ..types import Frame

MAX_SOM_MARKS = 56
_CYAN = (0, 212, 255)
_CYAN_DARK = (6, 20, 32)


def _load_font(size: int) -> ImageFont.ImageFont | ImageFont.FreeTypeFont:
    for path in (
        "/System/Library/Fonts/SFNS.ttf",
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/Supplemental/Arial.ttf",
    ):
        try:
            return ImageFont.truetype(path, size)
        except OSError:
            continue
    return ImageFont.load_default()


def render_som(frame: Frame, table: ElementTable | None, *, max_marks: int = MAX_SOM_MARKS) -> Frame:
    """Return a copy of `frame` with numbered `#N` AX boxes drawn for the planner.

    Returns `frame` unchanged if `table` is missing, empty, mismatched in size,
    or if image decoding fails.
    """
    if table is None or not table.elements or not table.fits(frame.width, frame.height):
        return frame
    try:
        with Image.open(BytesIO(frame.jpeg)) as src:
            img = src.convert("RGB")
    except Exception:
        return frame

    w, h = img.size
    frame_area = max(1, w * h)
    # Prioritize actionable enabled controls, skip huge background wrappers and tiny slivers.
    selected: list[tuple[int, dict]] = []
    for n, el in table.elements.items():
        if el.get("enabled") is False:
            continue
        ew, eh = el.get("w", 0), el.get("h", 0)
        if ew < 8 or eh < 8:
            continue
        if ew * eh > frame_area * 0.60:
            continue
        if el.get("role") not in ACTIONABLE and not (el.get("title") or el.get("label")):
            continue
        selected.append((n, el))
        if len(selected) >= max_marks:
            break

    if not selected:
        return frame

    draw = ImageDraw.Draw(img)
    font_size = max(9, min(11, max(w, h) // 115))
    font = _load_font(font_size)
    placed_badges: list[tuple[int, int, int, int]] = []

    for n, el in selected:
        x0 = max(0, min(w - 2, int(el["x"])))
        y0 = max(0, min(h - 2, int(el["y"])))
        x1 = max(x0 + 2, min(w - 1, int(el["x"] + el["w"])))
        y1 = max(y0 + 2, min(h - 1, int(el["y"] + el["h"])))

        draw.rectangle((x0, y0, x1, y1), outline=_CYAN, width=1)

        tag = f"#{n}"
        bbox = draw.textbbox((0, 0), tag, font=font)
        tw = (bbox[2] - bbox[0]) + 4
        th = (bbox[3] - bbox[1]) + 2

        # Place compact badge inside the top-left corner of its own box so tight grids
        # (like Calculator or toolbars) never stamp a button's #N onto its neighbor above.
        bx = min(max(0, x0 + 1), max(0, w - tw))
        by = min(max(0, y0 + 1), max(0, h - th))
        for ox0, oy0, ox1, oy1 in placed_badges:
            if not (bx + tw <= ox0 or bx >= ox1 or by + th <= oy0 or by >= oy1):
                alt_x = x1 - tw - 1
                if alt_x >= x0 and alt_x + tw <= w:
                    bx = alt_x
                break
        placed_badges.append((bx, by, bx + tw, by + th))
        draw.rectangle((bx, by, bx + tw, by + th), fill=_CYAN)
        draw.text((bx + 2, by + 1), tag, fill=_CYAN_DARK, font=font)

    out = BytesIO()
    img.save(out, format="JPEG", quality=68)
    return Frame(
        jpeg=out.getvalue(),
        width=frame.width,
        height=frame.height,
        t=frame.t,
        seq=frame.seq,
        changed=frame.changed,
        display=frame.display,
        label=frame.label,
        meta=dict(frame.meta, som_marks=len(selected)),
    )
