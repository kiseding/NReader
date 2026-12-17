"""Verified comic page manifests. Only the crawler, never the model, chooses URLs."""

import hashlib
import json
import re
import time
from collections import defaultdict

import httpx
import urllib3
from PIL import Image

import discovery as d
from books import picture
from web import Rejected, target

ERRORS = (
    ValueError,
    OSError,
    KeyError,
    IndexError,
    TypeError,
    AttributeError,
    httpx.HTTPError,
    urllib3.exceptions.HTTPError,
    Image.DecompressionBombError,
)


def number(title):
    match = re.match(r"^\s*(?:第\s*)?(\d{1,6})(?!\d|\.\d)", title)
    return int(match[1]) if match else None


def identity(work):
    return json.dumps([work.kind, d.normalized(work.title), d.normalized(work.author)])


def initialize(db):
    db.execute("""CREATE TABLE IF NOT EXISTS albums(
        identity TEXT, chapter INTEGER, title TEXT, host TEXT, source TEXT,
        posts TEXT, pages TEXT, checked REAL, directory TEXT,
        PRIMARY KEY(identity, title, source))""")


def remember(library, work, title, posts, pages, directory=None):
    # Atomically replace the entire strip, including expiring CDN query strings.
    with library.db() as db:
        db.execute(
            """INSERT OR REPLACE INTO albums VALUES(?,?,?,?,?,?,?,?,?)""",
            (
                identity(work),
                number(title),
                title,
                target(posts[0]).hostname,
                posts[0],
                json.dumps(posts),
                json.dumps(pages),
                time.time(),
                directory,
            ),
        )


def manifest(library, work, chapter=None):
    with library.db() as db:
        rows = db.execute(
            """SELECT chapter,title,host,posts,pages,checked,directory
            FROM albums WHERE identity=? AND (? IS NULL OR chapter=?)
            ORDER BY chapter,title,checked DESC,source""",
            (identity(work), chapter, chapter),
        )
        return [
            dict(
                dict(row),
                posts=json.loads(row["posts"]),
                pages=json.loads(row["pages"]),
            )
            for row in rows
        ]


def known(library, work, directories):
    with library.db() as db:
        rows = db.execute(
            """SELECT directory,posts FROM albums WHERE identity=?
            AND (directory IS NOT NULL)=? ORDER BY chapter DESC,checked DESC LIMIT 8""",
            (identity(work), directories),
        )
        return list(
            dict.fromkeys(
                link
                for row in rows
                for link in (
                    [row["directory"]] if directories else json.loads(row["posts"])
                )
            )
        )


def verify(web, parts, store=None):
    pages = []
    seen = set()
    if not 1 <= sum(map(len, parts)) <= 180:
        raise Rejected("漫畫頁數超出範圍")
    for part, links in enumerate(parts, 1):
        for link in links:
            if target(link).scheme != "https":
                raise Rejected("圖片需要 HTTPS")
            final, data = web.fetch(link, image=True)
            if target(final).scheme != "https":
                raise Rejected("圖片轉址不符")
            blob = picture(data)
            key = hashlib.sha256(blob).hexdigest()
            if key in seen:
                continue
            seen.add(key)
            if store:
                store(key, blob)
            pages.append(
                {"page": len(pages) + 1, "part": part, "url": link, "sha256": key}
            )
    return pages


def post(work, url, page):
    owner = None
    if d.forum(page, url):
        page, owner = d.original_posts(page)
    else:
        for noise in page.select(d.NOISE):
            noise.decompose()
    text = page.get_text(" ", strip=True)
    if not d.normalized(work.title) or d.normalized(work.title) not in d.normalized(
        text
    ):
        raise Rejected("貼文書名不符")
    # A standalone post must identify the chapter. Never use an ID from the URL.
    numbers = {int(n) for n in re.findall(r"(?<![\d.])(\d{1,6})\s*[話话回章]", text)}
    if not numbers or not page.find("img"):
        raise Rejected("貼文沒有話號或圖片")
    rule = d.ask(
        d.Post,
        "Identify an actual public comic installment in a post. Match exact work, author if given, "
        "edition and explicit chapter. Reject commentary, spoilers, previews, covers, ads, "
        "fan art, reposts with missing pages, access restrictions and ambiguous ordering. "
        "Use only the supplied text and markup. Select story img tags only, excluding thumbnails, avatars, replies and controls. "
        "For a complete post use part=parts=1. For split posts require explicit position, "
        "total and exact visible publisher name. Otherwise matches=false. " + d.CSS,
        [
            work.model_dump(),
            ("Original poster only. Use article img. " + text[:1800])
            if owner
            else d.sample(page),
        ],
    )
    if not rule.matches or rule.chapter not in numbers or rule.part > rule.parts:
        raise Rejected("無法核對貼文")
    publisher = owner or d.normalized(rule.publisher)
    if (
        not owner
        and rule.parts > 1
        and (not publisher or publisher not in d.normalized(text))
    ):
        raise Rejected("無法核對分段作者")
    if owner:
        images = d.forum_images(page, url)
    else:
        _, images = d.chapter_page(work, page, url, rule)
    return (
        (rule.chapter, target(url).hostname, publisher, rule.parts),
        rule.part,
        images,
    )


def searches(library, work, chapter):
    stem = f"{work.title} {work.author} 漫画 " + (
        f"第{chapter}话" if chapter else "最新一话"
    )
    yield from known(library, work, False)[:20]
    for suffix in ("连载", "site:weibo.com", "site:tieba.baidu.com", "site:zhihu.com"):
        query = stem[:210] + " " + suffix
        try:
            yield from d.search(work.model_copy(update={"query": query}))
        except ERRORS:
            continue


def scan(library, web, work, request, store=None, active=lambda: None, seeds=()):
    """Group parts by site and publisher. Never splice two ambiguous versions."""
    groups = defaultdict(dict)
    seen = set()
    minimum = request.minimum_latest or 0
    for candidates in (
        seeds,
        searches(library, work, request.chapter),
        []
        if request.chapter or not request.minimum_latest
        else targeted(work, request.minimum_latest),
    ):
        for candidate in candidates:
            if candidate in seen:
                continue
            seen.add(candidate)
            active()
            try:
                if target(candidate).scheme != "https":
                    continue
                url, raw = web.fetch(candidate)
                if target(url).scheme != "https" or len(target(url).path) < 2:
                    continue
                key, part, images = post(work, url, d.document(raw))
                chapter, _, _, total = key
                if request.chapter and chapter != request.chapter:
                    continue
                if not request.chapter and chapter < max(
                    1, minimum - request.count + 1
                ):
                    continue
                if total == 1:
                    key = (*key, url)
                parts = groups[key]
                if part in parts and parts[part] != (url, images):
                    parts[part] = None
                else:
                    parts[part] = (url, images)
            except ERRORS:
                continue
    results = {}
    for key, parts in sorted(groups.items(), key=lambda item: -item[0][0]):
        chapter, total = key[0], key[3]
        if len(parts) != total or not all(parts.values()):
            continue
        if not request.chapter and chapter < max(1, minimum - request.count + 1):
            continue
        active()
        posts, images = zip(*(parts[i] for i in range(1, total + 1)), strict=True)
        try:
            pages = verify(web, images, store)
        except ERRORS:
            continue
        title = f"第{chapter}話"
        active()
        remember(library, work, title, posts, pages)
        results.setdefault(chapter, {"title": title, "url": posts[0], "pages": pages})
        minimum = max(minimum, chapter)
    return results


def targeted(work, chapter):
    try:
        yield from d.search(
            work.model_copy(update={"query": f"{work.title} 漫画 第{chapter}话 连载"})
        )
    except ERRORS:
        return
