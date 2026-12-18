"""Single-worker library. A job publishes only after the whole book validates."""

import hashlib
import json
import logging
import re
import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path
from uuid import uuid4

import httpx

import albums
import discovery as d
from books import build
from web import Rejected, Web, target

logger = logging.getLogger(__name__)
RESCAN_SECONDS = 7 * 86400
MAX_EPUB_BYTES = 128 * 1024 * 1024  # LocalBookService.defaultMaxWholeFileBytes


class Paused(Exception):
    pass


class Library:
    def __init__(self, root, interval=21600):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)
        self.interval = max(900, interval)
        with self.db() as db:
            db.execute("""CREATE TABLE IF NOT EXISTS books(
                id TEXT PRIMARY KEY, identity TEXT UNIQUE, work TEXT, status TEXT,
                due REAL, checked REAL, error TEXT DEFAULT '', snapshot TEXT DEFAULT '{}',
                previous TEXT DEFAULT '{}')""")
            db.execute("UPDATE books SET status='queued' WHERE status='checking'")
            albums.initialize(db)

    @contextmanager
    def db(self):
        db = sqlite3.connect(self.root / "library.sqlite")
        db.row_factory = sqlite3.Row
        try:
            with db:
                yield db
        finally:
            db.close()

    def add(self, work):
        identity = albums.identity(work)
        if not d.normalized(work.title):
            raise Rejected("書名無效")
        with self.db() as db:
            db.execute(
                "INSERT OR IGNORE INTO books(id,identity,work,status,due) VALUES(?,?,?,'queued',?)",
                (str(uuid4()), identity, work.model_dump_json(), time.time()),
            )
            return db.execute(
                "SELECT id FROM books WHERE identity=?", (identity,)
            ).fetchone()[0]

    def list(self):
        with self.db() as db:
            rows = db.execute("SELECT * FROM books ORDER BY rowid DESC").fetchall()
        result = []
        for row in rows:
            snap = json.loads(row["snapshot"])
            result.append(
                dict(
                    id=row["id"],
                    **json.loads(row["work"]),
                    status=row["status"],
                    error=row["error"],
                    checked=row["checked"],
                    count=len(snap.get("chapters", {})),
                    host=target(snap["url"]).hostname if snap else "",
                    file=snap.get("file", ""),
                )
            )
        return result

    def control(self, uid, pause):
        with self.db() as db:
            return db.execute(
                "UPDATE books SET status=?,due=? WHERE id=? AND (status!='checking' OR ?)",
                ("paused" if pause else "queued", time.time(), uid, pause),
            ).rowcount

    def active(self, uid):
        with self.db() as db:
            if (
                db.execute("SELECT status FROM books WHERE id=?", (uid,)).fetchone()[0]
                != "checking"
            ):
                raise Paused()

    def tick(self):
        with self.db() as db:
            row = db.execute(
                "SELECT * FROM books WHERE status IN ('queued','ready','failed') AND due<=? ORDER BY due LIMIT 1",
                (time.time(),),
            ).fetchone()
            if not row:
                return False
            uid = row["id"]
            if not db.execute(
                "UPDATE books SET status='checking',error='' WHERE id=? AND status!='paused'",
                (uid,),
            ).rowcount:
                return True
        try:
            work = d.Work.model_validate_json(row["work"])
            old = json.loads(row["snapshot"])
            folder = self.root / uid
            folder.mkdir(exist_ok=True)
            snap = self.update(uid, work, old, folder)
            with self.db() as db:
                db.execute(
                    """UPDATE books SET status='ready',checked=?,due=?,
                    previous=CASE WHEN ? THEN snapshot ELSE previous END,snapshot=?
                    WHERE id=? AND status='checking'""",
                    (
                        time.time(),
                        time.time() + self.interval,
                        old.get("file") != snap["file"],
                        json.dumps(snap),
                        uid,
                    ),
                )
        except Paused:
            pass
        except Exception as exc:  # noqa: BLE001 - persist failure and keep processing other books
            reason = (
                str(exc)
                if isinstance(exc, Rejected)
                else "服務或儲存異常：" + type(exc).__name__
            )
            with self.db() as db:
                db.execute(
                    "UPDATE books SET status='failed',error=?,checked=?,due=? WHERE id=? AND status='checking'",
                    (reason, time.time(), time.time() + self.interval, uid),
                )
        try:
            self.prune(uid)
        except OSError as exc:
            logger.warning("Cleanup deferred: %s (%s)", uid, type(exc).__name__)
        return True

    def prune(self, uid):
        # Only remove generated files which neither committed snapshot references.
        with self.db() as db:
            row = db.execute(
                "SELECT snapshot,previous FROM books WHERE id=?", (uid,)
            ).fetchone()
        keep = set()
        for raw in row:
            snap = json.loads(raw)
            if snap:
                keep.add(snap["file"])
                for paths in snap["chapters"].values():
                    keep.update(paths)
        for path in (self.root / uid).iterdir():
            if path.name not in keep and re.fullmatch(
                r"[a-f0-9]{64}|[a-f0-9]{32}\.(epub|cbz)|(book|chapter)\.part", path.name
            ):
                path.unlink(missing_ok=True)

    def update(self, uid, work, old, folder):
        web = Web()

        if old.get("posts"):
            try:
                return self.from_posts(uid, web, work, old, folder, ())
            except Rejected:
                # If the posts disappear, allow a complete directory to replace them.
                pass

        def sources():
            if old and not old.get("posts"):
                yield old["url"]
            self.active(uid)
            if work.kind == "comic":
                yield from albums.known(self, work, True)
            try:
                candidates = list(d.search(work))
            except (httpx.HTTPError, ValueError, KeyError, TypeError):
                if not fallback and work.kind != "comic":
                    raise
                logger.warning("Optional source refresh failed for %s", uid)
                return
            # Prefer domains with verified downloads. Keep search order for ties.
            with self.db() as db:
                trusted = {
                    target(json.loads(row[0])["url"]).hostname
                    for row in db.execute(
                        "SELECT snapshot FROM books WHERE status='ready' AND snapshot!='{}'"
                    )
                }
            yield from sorted(
                candidates, key=lambda link: target(link).hostname not in trusted
            )

        visited = set()
        fallback = None
        now = time.time()
        reason = "沒有找到可驗證的公開目錄"
        for source in sources():
            if source in visited:
                continue
            visited.add(source)
            self.active(uid)
            try:
                url, raw = web.fetch(source)
                page = d.document(raw)
                cached = old if not old.get("posts") and old.get("url") == url else {}
                if cached:
                    try:
                        index, items = d.index_page(
                            work, page, url, d.Index(**cached["index"])
                        )
                        check_order(items, old)
                    except ValueError:
                        cached = {}
                if not cached:
                    index, items = d.index_page(work, page, url)
                    check_order(items, old)
                if fallback and len(items) <= len(old["chapters"]):
                    continue
                snap = self.collect(uid, web, work, folder, items, old, cached, url)
                snap.update(url=url, index=index.model_dump())
                if old.get("file") == snap["file"] and url == old.get("url"):
                    snap["rescan"] = old.get("rescan", now + RESCAN_SECONDS)
                    if now >= snap["rescan"]:
                        snap["rescan"] = now + RESCAN_SECONDS
                        fallback = snap
                        continue
                else:
                    snap["rescan"] = now + RESCAN_SECONDS
                return snap
            except Paused:
                raise
            except Exception as exc:  # noqa: BLE001 - isolate failures on individual sites
                if isinstance(exc, Rejected):
                    reason = str(exc)
                logger.warning("Candidate failed: %s (%s)", uid, type(exc).__name__)
        if fallback:
            if work.kind == "comic":
                try:
                    return self.from_posts(uid, web, work, old, folder, visited)
                except Rejected:
                    pass
            return fallback
        if work.kind == "comic" and not old.get("posts"):
            return self.from_posts(uid, web, work, old, folder, visited)
        raise Rejected(reason)

    def from_posts(self, uid, web, work, old, folder, seeds):
        chapters = old.get("chapters", {}).copy()
        numbers = {albums.number(title): title for title in chapters}
        if None in numbers or len(numbers) != len(chapters):
            raise Rejected("原有話號不明，保留原版本")
        used = 0

        def store(key, blob):
            nonlocal used
            self.active(uid)
            used += len(blob)
            if used > 1_000_000_000:
                raise Rejected("作品超過 1 GB")
            cache(folder, key, blob)

        request = d.CatalogRequest(**work.model_dump(), count=20)
        posts = albums.scan(
            self, web, work, request, store, lambda: self.active(uid), seeds
        )
        if not posts:
            raise Rejected("找不到可驗證的公開漫畫圖片")
        overlap = False
        for n, row in posts.items():
            paths = [page["sha256"] for page in row["pages"]]
            if n in numbers:
                if chapters[numbers[n]] != paths:
                    raise Rejected("新來源的樣本與原書不符")
                overlap = True
            else:
                chapters[row["title"]] = paths
        if old and not overlap:
            raise Rejected("找不到可比對的舊章，保留原版本")
        chapters = dict(
            sorted(chapters.items(), key=lambda pair: albums.number(pair[0]))
        )
        if len(chapters) > 5000 or len(set(map(tuple, chapters.values()))) != len(
            chapters
        ):
            raise Rejected("話數過多或內容重複")
        paths = [key for keys in chapters.values() for key in keys]
        if (
            len(paths) > 49999
            or sum((folder / key).stat().st_size for key in paths) > 1_000_000_000
        ):
            raise Rejected("作品超過匯入上限")
        self.active(uid)
        return {
            "posts": True,
            "url": posts[max(posts)]["url"],
            "chapters": chapters,
            "file": self.publish(uid, work, folder, chapters, old),
        }

    def collect(self, uid, web, work, folder, items, old, cached, directory):
        prior = old.get("chapters", {})
        rule = d.Chapter(**cached["rule"]) if cached else None
        chapters = {}
        hashes = set()
        size = 0
        pages = 0
        repairs = 0
        probe = not cached and bool(prior)
        for i, (link, name) in enumerate(items):
            paths = prior.get(name, [])
            valid = paths and all((folder / p).is_file() for p in paths)
            # Even when the index added an earlier chapter, compare an overlapping one.
            if not valid or not rule or probe or i % 100 == 0:
                self.active(uid)
            if (
                not valid
                or not rule
                or probe
                or (work.kind == "comic" and i == len(items) - 1)
            ):
                final, raw = web.fetch(link)
                page = d.document(raw)
                try:
                    rule, body = d.chapter_page(work, page, final, rule)
                except ValueError:
                    if not rule or repairs >= 1:
                        raise
                    repairs += 1
                    rule, body = d.chapter_page(work, page, final)

                def store(key, blob):
                    nonlocal size
                    self.active(uid)
                    size += len(blob)
                    if size > 1_000_000_000:
                        raise Rejected("作品超過 1 GB")
                    cache(folder, key, blob)

                if work.kind == "comic":
                    if (
                        target(final).hostname != target(directory).hostname
                        or final == directory
                    ):
                        raise Rejected("章節轉址不符")
                    strip = albums.verify(web, [body], store)
                    paths = [row["sha256"] for row in strip]
                else:
                    blob = body.encode()
                    key = hashlib.sha256(blob).hexdigest()
                    store(key, blob)
                    paths = [key]
                if name in prior and paths != prior[name]:
                    raise Rejected("新來源的樣本與原書不符")
                if work.kind == "comic":
                    albums.remember(self, work, name, [final], strip, directory)
                if name in prior:
                    probe = False
            else:
                size += sum((folder / p).stat().st_size for p in paths)
                if size > 1_000_000_000:
                    raise Rejected("作品超過 1 GB")
            if tuple(paths) in hashes:
                raise Rejected("章節內容重複")
            pages += len(paths)
            if pages > 49999:  # Reserve one ZIP entry for the comic chapter list.
                raise Rejected("超過手機匯入上限")
            hashes.add(tuple(paths))
            chapters[name] = paths
        return {
            "rule": rule.model_dump(),
            "chapters": chapters,
            "file": self.publish(uid, work, folder, chapters, old),
        }

    def publish(self, uid, work, folder, chapters, old):
        prior = old.get("chapters", {})
        if chapters != prior or not (folder / old["file"]).exists():
            filename = uuid4().hex + (".epub" if work.kind == "novel" else ".cbz")
            tmp = folder / "book.part"
            build(
                tmp,
                uid,
                work,
                [(n, [folder / key for key in paths]) for n, paths in chapters.items()],
            )
            if work.kind == "novel" and tmp.stat().st_size > MAX_EPUB_BYTES:
                raise Rejected("EPUB 超過手機匯入上限 128 MiB")
            tmp.replace(folder / filename)
        else:
            filename = old["file"]
        return filename


def cache(folder, key, blob):
    dest = folder / key
    if not dest.exists():
        tmp = folder / "chapter.part"
        tmp.write_bytes(blob)
        tmp.replace(dest)


def check_order(items, old):
    names = old.get("chapters", {})
    if [name for _, name in items if name in names] != list(names):
        raise Rejected("新目錄缺章或章序改變")
