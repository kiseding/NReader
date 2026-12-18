import hmac
import logging
import os
import threading
from contextlib import asynccontextmanager
from uuid import UUID

import httpx
from fastapi import Depends, FastAPI, Header, HTTPException
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

import albums
import discovery as d
from albums import number as chapter_number
from discovery import Work, interpret
from library import Library
from web import Rejected, Web, target

logger = logging.getLogger(__name__)


class Request(BaseModel):
    message: str = Field(min_length=1, max_length=1200)


def check_free_chapters(library, web, work, url, rows):
    # Read only the requested pages. Neither bodies nor image data enter the library.
    checked = []
    rule = None
    for link, title in rows:
        if link == url or target(link).scheme != "https" or len(target(link).path) < 2:
            raise Rejected("沒有章節連結")
        final, raw = web.fetch(link)
        dest = target(final)
        if (
            dest.scheme != "https"
            or dest.hostname != target(url).hostname
            or len(dest.path) < 2
            or final == url
        ):
            raise Rejected("章節轉址不符")
        rule, body = d.chapter_page(work, d.document(raw), final, rule)
        row = {"title": title, "url": final}
        if work.kind == "comic":
            row["pages"] = albums.verify(web, [body])
        checked.append(row)
    if len({row["url"] for row in checked}) != len(checked):
        raise Rejected("章節連結重複")
    if work.kind == "comic":
        for row in checked:
            albums.remember(
                library, work, row["title"], [row["url"]], row["pages"], url
            )
    return {"url": url, "chapters": checked, "free_checked": True}


def create_app():
    token = os.environ["LIBRARY_TOKEN"]
    if len(token) < 32 or not token.isascii():
        raise ValueError("Use a random ASCII token with at least 32 characters")
    library = Library(
        os.getenv("DATA_DIR", "data"), int(os.getenv("INTERVAL_SECONDS", "21600"))
    )
    stop = threading.Event()

    def worker():
        while not stop.is_set():
            try:
                if library.tick():
                    continue
            except Exception as exc:  # noqa: BLE001 - this is the outer worker loop
                logger.error("Worker unavailable: %s", type(exc).__name__)
            stop.wait(3)

    @asynccontextmanager
    async def lifespan(app):
        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        try:
            yield
        finally:
            stop.set()

    def auth(authorization: str = Header(default="")):
        if not hmac.compare_digest(
            authorization.encode(), ("Bearer " + token).encode()
        ):
            raise HTTPException(401)

    app = FastAPI(lifespan=lifespan, dependencies=[Depends(auth)], openapi_url=None)

    @app.get("/books")
    def books():
        return library.list()

    @app.post("/images")
    def images(request: d.CatalogRequest):
        return albums.manifest(library, request, request.chapter)

    @app.post("/catalog")
    def catalog(request: d.CatalogRequest):
        work = request.free_search()
        web = Web()
        failed = False
        candidates = albums.known(library, work, True)
        try:
            candidates.extend(d.search(work))
        except (httpx.HTTPError, ValueError, KeyError, TypeError, AttributeError):
            failed = True
        minimum = request.minimum_latest
        partial = None
        for candidate in dict.fromkeys(candidates):
            try:
                url, raw = web.fetch(candidate)
                index = target(url)
                if index.scheme != "https" or len(index.path) < 2:
                    continue
                _, entries = d.index_page(work, d.document(raw), url)
                if request.chapter:
                    rows = [
                        entry
                        for entry in entries
                        if chapter_number(entry[1]) == request.chapter
                    ]
                    if len(rows) != 1:
                        continue
                else:
                    latest = chapter_number(entries[-1][1])
                    if minimum and (latest is None or latest < minimum):
                        continue
                    if latest and (minimum is None or latest > minimum):
                        minimum = latest
                        partial = None
                    rows = entries[-request.count :][::-1]
                result = check_free_chapters(library, web, work, url, rows)
                if request.chapter or (
                    work.kind == "novel" and len(rows) == request.count
                ):
                    return result
                if not partial or len(rows) > len(partial["chapters"]):
                    partial = result
                if len(rows) == request.count:
                    break
            except Rejected:
                continue
            except albums.ERRORS:
                failed = True
        if work.kind == "comic":
            posts = albums.scan(
                library,
                web,
                work,
                request.model_copy(update={"minimum_latest": minimum}),
                seeds=candidates,
            )
            if posts and (partial or request.chapter or max(posts) >= (minimum or 0)):
                if partial:
                    for row in partial["chapters"]:
                        if n := chapter_number(row["title"]):
                            posts[n] = row
                        else:
                            return partial
                latest = max(posts)
                return {
                    "free_checked": True,
                    "collection": True,
                    "chapters": [
                        posts[n]
                        for n in sorted(posts, reverse=True)
                        if n > latest - request.count
                    ],
                }
        if partial:
            return partial
        if failed:
            raise HTTPException(502, "目錄暫時無法讀取")
        return None

    @app.post("/books", status_code=202)
    def subscribe(work: Work):
        try:
            return {"id": library.add(work)}
        except ValueError:
            raise HTTPException(422, "書名無效") from None

    @app.post("/find", status_code=202)
    def find(request: Request):
        try:
            work = interpret(request.message)
        except (
            httpx.HTTPError,
            ValueError,
            KeyError,
            IndexError,
            TypeError,
            AttributeError,
        ):
            raise HTTPException(502, "無法解析需求，請檢查模型設定") from None
        return subscribe(work)

    @app.post("/books/{uid}")
    def control(uid: UUID, pause: bool):
        if not library.control(str(uid), pause):
            raise HTTPException(409)
        return {"ok": True}

    @app.get("/books/{uid}/file")
    def download(uid: UUID):
        for book in library.list():
            if book["id"] == str(uid) and book["file"]:
                return FileResponse(
                    library.root / str(uid) / book["file"], filename=book["file"]
                )
        raise HTTPException(404)

    return app
