import hmac
import logging
import os
import threading
from contextlib import asynccontextmanager
from uuid import UUID

import httpx
import urllib3
from fastapi import Depends, FastAPI, Header, HTTPException
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

import discovery as d
from discovery import Work, interpret
from library import Library
from web import Rejected, Web, target

logger = logging.getLogger(__name__)


class Request(BaseModel):
    message: str = Field(min_length=1, max_length=1200)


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

    @app.post("/catalog")
    def catalog(work: Work):
        # No subscription, content requests or database writes for a chat preview.
        web = Web()
        try:
            candidates = list(d.search(work))
        except (httpx.HTTPError, ValueError, KeyError, TypeError, AttributeError):
            raise HTTPException(502, "搜尋服務無法使用") from None
        failed = False
        for candidate in candidates:
            try:
                url, raw = web.fetch(candidate)
                index = target(url)
                if index.scheme != "https" or len(index.path) < 2:
                    continue
                _, entries = d.index_page(work, d.document(raw), url)
                chapters = [
                    {"title": title, "url": link}
                    for link, title in reversed(entries)
                    if link != url
                    and target(link).scheme == "https"
                    and len(target(link).path) > 1
                ]
                if chapters:
                    return {"url": url, "chapters": chapters}
            except Rejected:
                continue
            except (
                httpx.HTTPError,
                urllib3.exceptions.HTTPError,
                OSError,
                ValueError,
                KeyError,
                TypeError,
                AttributeError,
                IndexError,
            ):
                failed = True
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
