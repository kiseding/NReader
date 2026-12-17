"""Build complete, immutable downloads from cached chapters."""

import json
import re
from datetime import UTC, datetime
from html import escape
from io import BytesIO
from zipfile import ZIP_DEFLATED, ZipFile

from PIL import Image

from web import Rejected


def xml(text):
    return escape(re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]", "", text))


def xhtml(name, body):
    return (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
        f"<head><title>{xml(name)}</title></head><body>{body}</body></html>"
    )


def epub(out, uid, work, chapters):
    out.writestr("mimetype", "application/epub+zip", compress_type=0)
    out.writestr(
        "META-INF/container.xml",
        """<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
      <rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>""",
    )
    manifest, spine, toc = [], [], []
    for i, (name, paths) in enumerate(chapters, 1):
        paragraphs = "".join(
            f"<p>{xml(line)}</p>"
            for line in paths[0].read_text(encoding="utf8").splitlines()
            if line.strip()
        )
        out.writestr(f"{i}.xhtml", xhtml(name, f"<h1>{xml(name)}</h1>{paragraphs}"))
        manifest.append(
            f'<item id="c{i}" href="{i}.xhtml" media-type="application/xhtml+xml"/>'
        )
        spine.append(f'<itemref idref="c{i}"/>')
        toc.append(f'<li><a href="{i}.xhtml">{xml(name)}</a></li>')
    out.writestr(
        "nav.xhtml",
        xhtml(work.title, '<nav epub:type="toc"><ol>' + "".join(toc) + "</ol></nav>"),
    )
    modified = datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    out.writestr(
        "book.opf",
        f"""<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
    <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="uid">urn:uuid:{uid}</dc:identifier><dc:language>und</dc:language>
    <dc:title>{xml(work.title)}</dc:title><dc:creator>{xml(work.author)}</dc:creator>
    <meta property="dcterms:modified">{modified}</meta></metadata>
    <manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>{"".join(manifest)}</manifest>
    <spine>{"".join(spine)}</spine></package>""",
    )


def picture(data):
    with Image.open(BytesIO(data), formats=["JPEG", "PNG", "WEBP"]) as im:
        if im.width * im.height > 24_000_000 or min(im.size) < 100:
            raise Rejected("圖片尺寸異常")
        buf = BytesIO()
        im.convert("RGB").save(buf, "JPEG", quality=92)
        return buf.getvalue()


def build(dest, uid, work, chapters):
    with ZipFile(
        dest, "w", compression=ZIP_DEFLATED if work.kind == "novel" else 0
    ) as out:
        if work.kind == "novel":
            epub(out, uid, work, chapters)
        else:
            out.writestr(
                "chapters.json",
                json.dumps([name for name, _ in chapters], ensure_ascii=False),
            )
            for i, (_, paths) in enumerate(chapters, 1):
                for j, path in enumerate(paths, 1):
                    out.write(path, f"{i:05}/{j:03}.jpg")
