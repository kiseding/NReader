"""Deterministic discovery, packaging and API tests. No external requests."""

import asyncio
import json
import os
import time
import unittest
from io import BytesIO
from tempfile import TemporaryDirectory
from unittest.mock import patch
from zipfile import ZipFile

import httpx
from PIL import Image

import discovery as d
from app import create_app
from books import build
from library import Library
from web import Rejected, Web, resolve

URL = "https://old.example/book"
OTHER = "https://new.example/book"
WORK = d.Work(title="星河", author="小雨", kind="novel", query="星河 小雨")


def index(ids, tag="nav"):
    links = "".join(f'<a href="/{i}">第{i}章</a>' for i in ids)
    return f"<h1>星河</h1>小雨<{tag}>{links}</{tag}>".encode()


def chapter(i, tag="article"):
    return f"<{tag}>{str(i) * 80}</{tag}>".encode()


class LibraryTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.lib = Library(temp.name)
        self.pages = {URL: index([1, 2])}
        self.pages.update({f"https://old.example/{i}": chapter(i) for i in range(1, 5)})
        self.fetch = self.enterContext(
            patch.object(Web, "fetch", side_effect=self.read_page)
        )
        self.search = self.enterContext(patch.object(d, "search", return_value=[URL]))
        self.ask = self.enterContext(patch.object(d, "ask", side_effect=self.model))

    def read_page(self, url, **_):
        if url not in self.pages:
            raise Rejected("HTTP 404")
        return url, self.pages[url]

    def model(self, schema, _, data):
        if schema is d.Index:
            return d.Index(
                links="nav a" if "<nav>" in data[1] else "main a",
                newest_first=False,
                matches=True,
            )
        if data[0] == "comic":
            return d.Chapter(content="img")
        return d.Chapter(content="article" if "<article>" in data[1] else "p")

    def run_job(self, expected="ready", work=WORK):
        uid = self.lib.add(work)
        self.assertTrue(self.lib.control(uid, False))
        self.assertTrue(self.lib.tick())
        row = self.lib.list()[0]
        self.assertEqual(row["status"], expected, row)
        return self.lib.root / uid / row["file"]

    def test_incremental_reuse_backfill_and_prune(self):
        self.pages[URL] = index([1, 3])
        first = self.run_job()
        with ZipFile(first) as book:
            self.assertEqual(book.namelist()[0], "mimetype")
            self.assertIn("第3章", book.read("2.xhtml").decode())
        self.fetch.reset_mock()
        self.assertEqual(first, self.run_job())
        self.fetch.assert_called_once_with(URL)
        self.pages[URL] = index([1, 2, 3])
        second = self.run_job()
        with ZipFile(second) as book:
            self.assertIn("第2章", book.read("2.xhtml").decode())
        self.pages[URL] = index([1, 2, 3, 4])
        third = self.run_job()
        self.assertFalse(first.exists())
        self.assertTrue(second.exists() and third.exists())
        self.assertEqual(self.ask.call_count, 2)
        self.assertEqual(self.search.call_count, 1)
        self.assertEqual(len(self.lib.list()), 1)

    def test_failed_updates_preserve_download(self):
        old = self.run_job()
        data = old.read_bytes()
        for ids in [[], [1], [2, 1], [1, 2, 9]]:
            self.pages[URL] = index(ids)
            self.assertEqual(old, self.run_job("failed"))
        self.pages[URL] = index([1, 2, 3])
        for invalid in [
            chapter(2),
            "請登入".encode(),
            b"<form><input type=password></form>",
        ]:
            self.pages["https://old.example/3"] = invalid
            self.assertEqual(old, self.run_job("failed"))
        self.pages["https://old.example/3"] = chapter(3)
        with patch("library.build", side_effect=OSError()):
            self.assertEqual(old, self.run_job("failed"))
        with patch("library.MAX_EPUB_BYTES", 1):
            self.assertEqual(old, self.run_job("failed"))
        self.assertEqual(old.read_bytes(), data)
        self.assertEqual(self.lib.list()[0]["count"], 2)

    def test_relearn_selectors(self):
        self.run_job()
        self.pages[URL] = index([1, 2, 3], "main")
        self.pages.update(
            {f"https://old.example/{i}": chapter(i, "p") for i in range(1, 5)}
        )
        self.run_job()
        self.ask.reset_mock()
        self.pages[URL] = index([1, 2, 3, 4], "main")
        self.run_job()
        self.ask.assert_not_called()

    def test_repair_body_only(self):
        self.run_job()
        self.pages[URL] = index([1, 2, 3])
        self.pages["https://old.example/3"] = chapter(3, "p")
        self.ask.reset_mock()
        self.run_job()
        self.assertEqual(self.ask.call_count, 1)

    def test_migration_verifies_overlap(self):
        old = self.run_job()
        self.pages = {
            OTHER: index([0, 1, 2, 3]),
            "https://new.example/0": chapter(0),
            "https://new.example/1": chapter(9),
            "https://new.example/3": chapter(3),
        }
        self.search.return_value = [OTHER]
        self.assertEqual(old, self.run_job("failed"))
        self.pages["https://new.example/1"] = chapter(1)
        self.run_job()
        row = self.lib.list()[0]
        self.assertEqual((row["host"], row["count"]), ("new.example", 4))

    def test_unchanged_index_periodically_looks_for_fresher_source(self):
        old = self.run_job()
        self.search.return_value = [URL, OTHER]
        self.pages[OTHER] = index([1, 2])
        now = time.time()
        with patch("library.time.time", return_value=now + 8 * 86400):
            self.assertEqual(old, self.run_job())
        self.pages[OTHER] = index([1, 2, 3])
        self.pages["https://new.example/1"] = chapter(1)
        self.pages["https://new.example/3"] = chapter(3)
        with patch("library.time.time", return_value=now + 16 * 86400):
            self.assertNotEqual(old, self.run_job())
        self.assertEqual(self.lib.list()[0]["host"], "new.example")

    def test_restart_and_pause(self):
        uid = self.lib.add(WORK)
        self.lib.control(uid, True)
        self.assertFalse(self.lib.tick())
        with self.lib.db() as db:
            db.execute("UPDATE books SET status='checking'")
        self.lib = Library(self.lib.root)
        self.assertEqual(self.lib.list()[0]["status"], "queued")

        def pause_after_packaging(*args):
            build(*args)
            self.lib.control(uid, True)

        with patch("library.build", side_effect=pause_after_packaging):
            self.lib.tick()
        self.assertEqual(self.lib.list()[0]["status"], "paused")
        self.assertEqual(self.lib.list()[0]["file"], "")
        self.run_job()

    def test_comic(self):
        for i in [1, 2]:
            self.pages[f"https://old.example/{i}"] = (
                f'<img data-src="/{i}.png">'.encode()
            )
            buf = BytesIO()
            Image.new("RGB", (160, 160), (i * 90, 0, 0)).save(buf, format="PNG")
            self.pages[f"https://old.example/{i}.png"] = buf.getvalue()
        cbz = self.run_job(work=WORK.model_copy(update={"kind": "comic"}))
        with ZipFile(cbz) as book:
            self.assertEqual(
                book.namelist(), ["chapters.json", "00001/001.jpg", "00002/001.jpg"]
            )
            self.assertEqual(json.loads(book.read("chapters.json")), ["第1章", "第2章"])
            self.assertTrue(book.read("00001/001.jpg").startswith(b"\xff\xd8"))

    def test_api(self):
        asyncio.run(self.api_requests())

    async def api_requests(self):
        token = "x" * 32
        with patch.dict(os.environ, LIBRARY_TOKEN=token, DATA_DIR=str(self.lib.root)):
            transport = httpx.ASGITransport(app=create_app())
        async with httpx.AsyncClient(
            transport=transport, base_url="https://library.example"
        ) as client:
            self.assertEqual((await client.get("/books")).status_code, 401)

            async def lookup():
                return await client.post("/catalog", json=WORK.model_dump())

            self.assertEqual((await lookup()).status_code, 401)
            self.search.assert_not_called()
            client.headers.update({"Authorization": "Bearer " + token})
            self.search.return_value = [OTHER, URL]
            result = (await lookup()).json()
            self.assertEqual(result["url"], URL)
            self.assertEqual(
                result["chapters"],
                [
                    {"title": f"第{i}章", "url": f"https://old.example/{i}"}
                    for i in [2, 1]
                ],
            )
            self.assertEqual(
                [call.args[0] for call in self.fetch.call_args_list], [OTHER, URL]
            )
            self.assertEqual(self.lib.list(), [])
            self.search.return_value = [OTHER]
            self.assertIsNone((await lookup()).json())
            self.search.return_value = [URL]
            uid = (await client.post("/books", json=WORK.model_dump())).json()["id"]
            url = "/books/" + uid
            self.assertEqual((await client.get(url + "/file")).status_code, 404)
            self.assertEqual((await client.post(url + "?pause=true")).status_code, 200)
            self.assertFalse(self.lib.tick())
            await client.post(url + "?pause=false")
            self.assertTrue(self.lib.tick())
            self.assertEqual((await client.get("/books")).json()[0]["status"], "ready")
            self.assertTrue((await client.get(url + "/file")).content.startswith(b"PK"))


class PipelineTest(unittest.IsolatedAsyncioTestCase):
    async def test_find_to_download(self):
        folder = self.enterContext(TemporaryDirectory())
        token = "y" * 40
        self.enterContext(
            patch.dict(
                os.environ,
                LIBRARY_TOKEN=token,
                DATA_DIR=folder,
                MODEL_URL="https://model.example/v1",
                MODEL_KEY="test",
                MODEL="demo",
                SEARXNG_URL="https://search.example",
            )
        )
        replies = iter(
            [
                WORK.model_dump(),
                {"links": "nav a", "matches": True, "newest_first": False},
                {"content": "article"},
            ]
        )

        def completion(url, **kwargs):
            self.assertEqual(url, "https://model.example/v1/chat/completions")
            self.assertEqual(kwargs["headers"]["Authorization"], "Bearer test")
            text = json.dumps(next(replies))
            return httpx.Response(
                200,
                request=httpx.Request("POST", url),
                json={"choices": [{"message": {"content": text}}]},
            )

        def search(url, **kwargs):
            self.assertEqual(url, "https://search.example/search")
            self.assertEqual(kwargs["params"], {"q": WORK.query, "format": "json"})
            return httpx.Response(
                200,
                request=httpx.Request("GET", url),
                json={
                    "results": [{"url": s} for s in ["file:///bad", OTHER, OTHER, URL]]
                },
            )

        def page(u, *_):
            if u.path == "/robots.txt":
                return 404, {}, b""
            if u.hostname == "new.example":
                return 200, {}, b"<input type=password>"
            return 200, {}, index([1]) if u.path == "/book" else chapter(1)

        self.enterContext(patch.object(httpx, "post", side_effect=completion))
        self.enterContext(patch.object(httpx, "get", side_effect=search))
        self.enterContext(patch.object(Web, "_get", side_effect=page))
        app = create_app()
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app),
            base_url="https://test.example",
            headers={"Authorization": "Bearer " + token},
        ) as client:
            response = await client.post("/find", json={"message": "找小雨的星河"})
            self.assertEqual(response.status_code, 202)
            async with app.router.lifespan_context(app):
                async with asyncio.timeout(5):
                    while True:
                        row = (await client.get("/books")).json()[0]
                        if row["status"] not in ("queued", "checking"):
                            break
                        await asyncio.sleep(0.03)
                self.assertEqual(row["status"], "ready", row)
                self.assertEqual(row["host"], "old.example")
                download = await client.get("/books/" + response.json()["id"] + "/file")
                with ZipFile(BytesIO(download.content)) as book:
                    self.assertIn("第1章", book.read("1.xhtml").decode())


class PolicyTest(unittest.TestCase):
    def test_local_addresses(self):
        for address in ["127.0.0.1", "::1", "192.168.0.1", "169.254.169.254"]:
            with self.assertRaises(Rejected):
                resolve(address)

    def test_redirect_rechecks_robots(self):
        replies = [
            (404, {}, b""),
            (302, {"Location": OTHER}, b""),
            (200, {}, b"User-agent: *\nDisallow: /book\n"),
        ]
        with (
            patch.object(Web, "_get", side_effect=replies) as get,
            self.assertRaises(Rejected),
        ):
            Web().fetch(URL)
        self.assertEqual(get.call_count, 3)
