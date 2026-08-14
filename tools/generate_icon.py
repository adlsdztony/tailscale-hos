from pathlib import Path

from PIL import Image, ImageDraw, ImageFont


ROOT = Path(__file__).resolve().parents[1]
MEDIA_DIRS = (
    ROOT / "AppScope/resources/base/media",
    ROOT / "entry/src/main/resources/base/media",
)
SIZE = 1024
SCALE = 4
DARK = (29, 29, 29, 255)
GRAY = (132, 132, 132, 255)
WHITE = (255, 255, 255, 255)


def font(size: int, bold: bool = False) -> ImageFont.FreeTypeFont:
    for path in (
        Path("C:/Windows/Fonts/segoeuib.ttf" if bold else "C:/Windows/Fonts/segoeui.ttf"),
        Path("C:/Windows/Fonts/arialbd.ttf" if bold else "C:/Windows/Fonts/arial.ttf"),
    ):
        if path.exists():
            return ImageFont.truetype(str(path), size)
    raise FileNotFoundError("A bold system font is required to generate the icon")


def draw_centered_glyph(
    draw: ImageDraw.ImageDraw,
    glyph: str,
    center_x: int,
    center_y: int,
    badge_font: ImageFont.FreeTypeFont,
) -> None:
    bounds = draw.textbbox((0, 0), glyph, font=badge_font)
    width = bounds[2] - bounds[0]
    height = bounds[3] - bounds[1]
    draw.text(
        (center_x - width / 2 - bounds[0], center_y - height / 2 - bounds[1]),
        glyph,
        font=badge_font,
        fill=WHITE,
    )


def make_foreground() -> Image.Image:
    image = Image.new("RGBA", (SIZE * SCALE, SIZE * SCALE), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)
    centers = (296, 512, 728)
    radius = 70
    colors = (
        (GRAY, GRAY, GRAY),
        (WHITE, WHITE, WHITE),
        (GRAY, WHITE, GRAY),
    )
    for row, cy in enumerate(centers):
        for col, cx in enumerate(centers):
            draw.ellipse(
                ((cx - radius) * SCALE, (cy - radius) * SCALE,
                 (cx + radius) * SCALE, (cy + radius) * SCALE),
                fill=colors[row][col],
            )

    badge_font = font(50 * SCALE)
    column_centers = (838 * SCALE, 902 * SCALE)
    row_centers = (828 * SCALE, 892 * SCALE)
    glyphs = (("H", "M"), ("O", "S"))
    for row, center_y in enumerate(row_centers):
        for column, center_x in enumerate(column_centers):
            draw_centered_glyph(draw, glyphs[row][column], center_x, center_y, badge_font)
    return image.resize((SIZE, SIZE), Image.Resampling.LANCZOS)


def make_start_icon(background: Image.Image, foreground: Image.Image) -> Image.Image:
    flattened = Image.alpha_composite(background, foreground)
    mask = Image.new("L", (SIZE, SIZE), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, SIZE - 1, SIZE - 1), radius=205, fill=255)
    flattened.putalpha(mask)
    return flattened.resize((144, 144), Image.Resampling.LANCZOS)


def main() -> None:
    background = Image.new("RGBA", (SIZE, SIZE), DARK)
    foreground = make_foreground()
    start_icon = make_start_icon(background.copy(), foreground)
    for media_dir in MEDIA_DIRS:
        background.save(media_dir / "background.png", optimize=True)
        foreground.save(media_dir / "foreground.png", optimize=True)
    start_icon.save(MEDIA_DIRS[1] / "startIcon.png", optimize=True)


if __name__ == "__main__":
    main()
