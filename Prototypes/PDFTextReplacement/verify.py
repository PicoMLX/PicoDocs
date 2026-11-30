"""Replace one known PDF title and independently verify the result."""

import argparse
import hashlib
import io
import json
import math
from pathlib import Path

import pypdfium2 as pdfium
from PIL import Image, ImageChops
from pypdf import PdfReader, PdfWriter
from pypdf.annotations import Link
from pypdf.generic import ByteStringObject
from reportlab.lib.utils import ImageReader
from reportlab.pdfbase.pdfmetrics import stringWidth
from reportlab.pdfgen import canvas

SOURCE_SHA256 = "e8ce18676ce6c053532c6ace5a28fd9c0a79df22a8e19ae75026a249dcc2db6d"
ORIGINAL_TITLE = "Sample document — 10 pages"
REPLACEMENT_TITLE = "Edited document — 10 pages"
TARGET_FONT = "Helvetica-Bold"
RENDER_SCALE = 2


def digest(data):
    return hashlib.sha256(data).hexdigest()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def serialize(writer):
    output = io.BytesIO()
    writer.write(output)
    return output.getvalue()


def replace_first_page_title(source, expected, replacement):
    # The caller operates only on the pinned fixture and its preservation variant.
    if not replacement or not replacement.isprintable():
        raise ValueError("replacement must be printable single-line text")
    try:
        expected_bytes = expected.encode("cp1252")
        replacement_bytes = replacement.encode("cp1252")
    except UnicodeEncodeError as error:
        raise ValueError("text is outside WinAnsi") from error

    reader = PdfReader(io.BytesIO(source), strict=True)
    if reader.is_encrypted:
        raise ValueError("encrypted PDF")
    writer = PdfWriter(clone_from=reader, strict=True)
    page = writer.pages[0]
    contents = page.get_contents()

    # PDF string bytes are font codes. PDFDocEncoding is not the font's encoding.
    matches = [
        index
        for index, (operands, operator) in enumerate(contents.operations)
        if operator == b"Tj" and operands[0].original_bytes == expected_bytes
    ]
    if len(matches) != 1:
        raise ValueError("expected one complete title operator on page 1")

    index = matches[0]
    run = contents.operations[max(0, index - 6):index + 4]
    if [operator for _, operator in run] != [b"q", b"BT", b"rg", b"Tf", b"TL", b"Tm", b"Tj", b"T*", b"ET", b"Q"]:
        raise ValueError("unsupported title positioning")
    (font_name, font_size), _ = run[3]
    matrix, _ = run[5]
    font = page["/Resources"]["/Font"][font_name]
    if (
        list(matrix[:4]) != [1, 0, 0, 1]
        or font["/Subtype"] != "/Type1"
        or font["/BaseFont"] != "/" + TARGET_FONT
        or font["/Encoding"] != "/WinAnsiEncoding"
        or "/ToUnicode" in font
        or "/FontDescriptor" in font
    ):
        raise ValueError("unsupported title font or text matrix")

    advance = stringWidth(expected, TARGET_FONT, font_size)
    if stringWidth(replacement, TARGET_FONT, font_size) > advance:
        raise ValueError("replacement exceeds the original title width")
    contents.operations[index] = ([ByteStringObject(replacement_bytes)], b"Tj")
    page.replace_contents(contents)

    # Convert the original text bounds in PDF points to an image crop at 144 dpi.
    # A small margin surrounds the full font em box and raster antialiasing.
    width, height = float(page.mediabox.width), float(page.mediabox.height)
    x, y = float(matrix[4]), float(matrix[5])
    if x < 0 or y < 0 or x + advance > width or y + font_size > height:
        raise ValueError("title is outside the page")
    crop = (
        math.floor((x - 2) * RENDER_SCALE),
        math.floor((height - y - font_size - 2) * RENDER_SCALE),
        math.ceil((x + advance + 2) * RENDER_SCALE),
        math.ceil((height - y + font_size / 4 + 2) * RENDER_SCALE),
    )
    return serialize(writer), crop


def preservation_variant(source):
    writer = PdfWriter(clone_from=PdfReader(io.BytesIO(source), strict=True), strict=True)
    page = writer.pages[0]
    image_pdf = io.BytesIO()
    overlay = canvas.Canvas(image_pdf, pagesize=(float(page.mediabox.width), float(page.mediabox.height)), invariant=1)
    mark = Image.new("RGB", (12, 8), (27, 121, 79))
    overlay.drawImage(ImageReader(mark), 56, 105, width=24, height=16)
    overlay.save()
    image_pdf.seek(0)
    page.merge_page(PdfReader(image_pdf, strict=True).pages[0])
    writer.add_annotation(0, Link(rect=(88, 105, 128, 121), url="https://example.test/picodocs-preservation"))
    return serialize(writer)


def surrounding_objects(data):
    page = PdfReader(io.BytesIO(data), strict=True).pages[0]
    annotations = [reference.get_object() for reference in page.get("/Annots", ())]
    links = [
        (tuple(map(float, link["/Rect"])), str(link["/A"]["/URI"]))
        for link in annotations
        if link["/Subtype"] == "/Link"
    ]
    images = [(entry.name, digest(entry.data)) for entry in page.images]
    return links, images


def read_page(document, index):
    page = document[index]
    try:
        text = page.get_textpage()
        try:
            lines = text.get_text_bounded().splitlines()
        finally:
            text.close()
        bitmap = page.render(scale=RENDER_SCALE)
        try:
            image = bitmap.to_pil().convert("RGB")
        finally:
            bitmap.close()
        return lines, image
    finally:
        page.close()


def verify_change(original, edited, crop):
    with pdfium.PdfDocument(original) as before, pdfium.PdfDocument(edited) as after:
        require(len(before) == len(after) == 10, "page count changed")
        for index in range(len(before)):
            before_text, before_image = read_page(before, index)
            after_text, after_image = read_page(after, index)
            require(before_image.size == after_image.size, f"page {index + 1} raster size changed")
            difference = ImageChops.difference(before_image, after_image).getbbox()
            if index == 0:
                require(before_text[0] == ORIGINAL_TITLE, "original title was not extracted")
                require(after_text == [REPLACEMENT_TITLE] + before_text[1:], "edited page text was incorrect")
                require(ORIGINAL_TITLE not in after_text, "superseded title remained on page 1")
                require(difference is not None, "title pixel contents did not change")
                x0, y0, x1, y1 = difference
                require(crop[0] <= x0 and crop[1] <= y0 and x1 <= crop[2] and y1 <= crop[3],
                        "pixels changed outside the title area")
                proof = before_image.crop(crop), after_image.crop(crop), difference
            else:
                require(before_text == after_text and difference is None, f"page {index + 1} changed")
    return proof


def rejected_edit(source, expected, replacement, reason):
    try:
        replace_first_page_title(source, expected, replacement)
    except ValueError as error:
        require(str(error) == reason, f"unexpected rejection: {error}")
        return str(error)
    raise RuntimeError("unsupported edit succeeded")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture", type=Path, help="the pinned CC0 sample-10-pages.pdf")
    parser.add_argument("output_directory", type=Path, help="a new directory for verification outputs")
    options = parser.parse_args()

    source = options.fixture.read_bytes()
    require(digest(source) == SOURCE_SHA256, "the fixture SHA-256 does not match")
    edited, crop = replace_first_page_title(source, ORIGINAL_TITLE, REPLACEMENT_TITLE)
    before_crop, after_crop, changed_pixels = verify_change(source, edited, crop)

    variant = preservation_variant(source)
    variant_edit, variant_crop = replace_first_page_title(variant, ORIGINAL_TITLE, REPLACEMENT_TITLE)
    verify_change(variant, variant_edit, variant_crop)
    links, images = surrounding_objects(variant)
    require(len(links) == len(images) == 1, "the preservation variant lacks an image or link")
    require(surrounding_objects(variant_edit) == (links, images), "a link or image changed")

    rejections = [
        rejected_edit(source, "Missing title", REPLACEMENT_TITLE, "expected one complete title operator on page 1"),
        rejected_edit(source, ORIGINAL_TITLE, "Edited 🧪", "text is outside WinAnsi"),
        rejected_edit(source, ORIGINAL_TITLE, "W" * 100, "replacement exceeds the original title width"),
    ]
    require(options.fixture.read_bytes() == source, "source PDF changed")

    directory = options.output_directory
    directory.mkdir(parents=True, exist_ok=False)
    (directory / "edited.pdf").write_bytes(edited)
    (directory / "preservation-input.pdf").write_bytes(variant)
    (directory / "preservation-edited.pdf").write_bytes(variant_edit)
    before_crop.save(directory / "title-before.png")
    after_crop.save(directory / "title-after.png")
    print(json.dumps({
        "source_sha256": digest(source),
        "first_page_before": ORIGINAL_TITLE,
        "first_page_after": REPLACEMENT_TITLE,
        "page_one_changed_pixel_bounds_at_144dpi": changed_pixels,
        "other_pages_with_identical_extraction_and_pixels": 9,
        "preserved_links": len(links),
        "preserved_images": len(images),
        "rejected": rejections,
        "source_bytes_unchanged": True,
    }, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
