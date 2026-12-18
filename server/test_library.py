"""Deterministic discovery, packaging and API tests. No external requests."""

import asyncio
import json
import os
import re
import time
import unittest
from io import BytesIO
from tempfile import TemporaryDirectory
from unittest.mock import patch
from zipfile import ZipFile

import httpx
from PIL import Image

import albums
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
        if schema is d.Post:
            chapter_id, part, parts = map(
                int, re.search(r"第(\d+)话 (\d+)/(\d+)", data[1]).groups()
            )
            return d.Post(
                content="article img",
                matches="讨论" not in data[1],
                chapter=chapter_id,
                part=part,
                parts=parts,
                publisher="小雨",
            )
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
        records = albums.manifest(self.lib, WORK.model_copy(update={"kind": "comic"}))
        self.assertEqual([entry["chapter"] for entry in records], [1, 2])
        self.assertEqual(records[-1]["pages"][0]["url"], "https://old.example/2.png")

    def social(self):
        first = "https://weibo.com/user/first"
        second = "https://weibo.com/user/second"
        other = "https://tieba.baidu.com/p/123"
        discussion = "https://zhihu.com/question/456"
        self.pages = {
            first: '星河 小雨 第10话 1/2<img src="/avatar"><article><img data-page="2" data-original="https://cdn.example/b" src="/thumb"><img data-page="1" src="https://cdn.example/a"></article>'.encode(),
            second: '星河 小雨 第10话 2/2<article><img src="https://cdn.example/duplicate"><img data-src="https://cdn.example/c?version=1"></article>'.encode(),
            other: '星河 小雨<title>星河 小雨 第9话 1/1</title><div class="l_post" data-floor="1" data-author-id="7"><article class="d_post_content"><img src="/9.png"></article></div>'.encode(),
            discussion: '星河 小雨 第11话 1/1 讨论<article><img src="/spoiler"></article>'.encode(),
        }
        for i, link in enumerate(
            [
                "https://cdn.example/a",
                "https://cdn.example/b",
                "https://cdn.example/c?version=1",
                "https://tieba.baidu.com/9.png",
            ]
        ):
            buf = BytesIO()
            Image.new("RGB", (160, 160), (i * 60, 0, 0)).save(buf, format="PNG")
            self.pages[link] = buf.getvalue()
        self.pages["https://cdn.example/duplicate"] = self.pages[
            "https://cdn.example/b"
        ]
        results = {
            "site:weibo.com": [second, first, first],
            "site:tieba.baidu.com": [other],
            "site:zhihu.com": [discussion],
        }
        self.search.side_effect = lambda work: results.get(work.query.split()[-1], [])
        return WORK.model_copy(update={"kind": "comic"}), first, second, other

    def test_post_order_refresh_and_backfill(self):
        work, first, second, other = self.social()
        file = self.run_job(work=work)
        self.lib = Library(self.lib.root)
        rows = albums.manifest(self.lib, work)
        self.assertEqual([row["chapter"] for row in rows], [9, 10])
        self.assertEqual(rows[-1]["posts"], [first, second])
        pages = rows[-1]["pages"]
        self.assertEqual([p["part"] for p in pages], [1, 1, 2])
        self.assertEqual([p["page"] for p in pages], [1, 2, 3])
        self.assertEqual(
            [p["url"] for p in pages],
            [
                "https://cdn.example/a",
                "https://cdn.example/b",
                "https://cdn.example/c?version=1",
            ],
        )
        with ZipFile(file) as cbz:
            self.assertEqual(json.loads(cbz.read("chapters.json")), ["第9話", "第10話"])
            for page in pages:
                self.assertEqual(
                    cbz.read(f"00002/{page['page']:03d}.jpg"),
                    (file.parent / page["sha256"]).read_bytes(),
                )
        self.pages[second] = self.pages[second].replace(b"version=1", b"version=2")
        self.pages["https://cdn.example/c?version=2"] = self.pages.pop(
            "https://cdn.example/c?version=1"
        )
        self.search.side_effect = None
        self.search.return_value = []
        self.assertEqual(self.run_job(work=work), file)
        self.assertTrue(
            albums.manifest(self.lib, work, 10)[0]["pages"][-1]["url"].endswith(
                "version=2"
            )
        )
        self.pages["https://blog.example/id"] = self.pages[other].replace(b"9", b"8")
        self.pages["https://blog.example/8.png"] = self.pages["https://cdn.example/a"]
        self.search.return_value = ["https://blog.example/id"]
        with ZipFile(self.run_job(work=work)) as cbz:
            self.assertEqual(
                json.loads(cbz.read("chapters.json")), ["第8話", "第9話", "第10話"]
            )

    def test_thread_only_fetches_owner_images_in_floor_order(self):
        work, _, _, url = self.social()

        def floor(seq, author, body):
            field = json.dumps(
                {"author": {"user_id": author}, "content": {"post_no": seq}}
            )
            return f"""<div class="l_post j_l_post" data-field='{field}'>
            <img src="/avatar"><div class="d_post_content">{body}</div></div>"""

        self.pages[url] = (
            """<title>星河 小雨 第9话 1/1</title>"""
            + floor(10, 55, '<img src="/9.png">')
            + floor(2, 77, 'other reader<img src="/foreign">')
            + floor(
                3,
                55,
                '<blockquote><img src="/quote"></blockquote><img src="https://cdn.example/c?version=1">',
            )
            + floor(
                1,
                55,
                '<img data-page="2" src="https://cdn.example/b"><div class="j_lzl_container"><img src="/nested"></div>'
                '<span data-user-id="77"><img src="/other"></span><img data-page="1" src="https://cdn.example/a">',
            )
        ).encode()
        self.search.side_effect = None
        self.search.return_value = [url]
        posts = albums.scan(
            self.lib, Web(), work, d.CatalogRequest(**work.model_dump(), chapter=9)
        )
        expected = [
            "https://cdn.example/b",
            "https://cdn.example/a",
            "https://cdn.example/c?version=1",
            "https://tieba.baidu.com/9.png",
        ]
        self.assertEqual([p["url"] for p in posts[9]["pages"]], expected)
        self.assertEqual(
            [call.args[0] for call in self.fetch.call_args_list], [url, *expected]
        )
        self.assertNotIn("other reader", str(self.ask.call_args))
        self.assertNotIn("cdn.example", str(self.ask.call_args))
        self.fetch.reset_mock()
        with ZipFile(self.run_job(work=work)) as cbz:
            self.assertEqual(
                cbz.namelist(),
                ["chapters.json", *[f"00001/{i:03d}.jpg" for i in range(1, 5)]],
            )
        self.assertEqual(
            [
                call.args[0]
                for call in self.fetch.call_args_list
                if call.kwargs.get("image")
            ],
            expected,
        )
        # A generic or cached CSS selector cannot bypass the same checks.
        _, links = d.chapter_page(
            work, d.document(self.pages[url]), url, d.Chapter(content="img")
        )
        self.assertEqual(links, expected)
        for bad in [
            floor(2, 55, '<img src="/foreign">'),
            floor(1, 0, '<img src="/foreign">'),
            '<div data-thread-author-id="77"></div>'
            + floor(1, 55, '<img src="/foreign">'),
            floor(1, 55, '<img src="/foreign">').replace(
                "data-field=", 'data-author-id="77" data-field='
            ),
            '<article><img src="/foreign"></article>',
        ]:
            with self.assertRaises(Rejected):
                d.chapter_page(
                    work, d.document(bad.encode()), url, d.Chapter(content="img")
                )

    def test_forum_parts_must_share_owner_id(self):
        work, _, _, url = self.social()
        other = url + "4"
        self.pages[url] = self.pages[url].replace(b"1/1", b"1/2")
        self.pages[other] = (
            self.pages[url].replace(b"1/2", b"2/2").replace(b'id="7"', b'id="8"')
        )
        self.search.side_effect = None
        self.search.return_value = [other, url]
        request = d.CatalogRequest(**work.model_dump(), chapter=9)
        self.assertEqual(albums.scan(self.lib, Web(), work, request), {})
        self.assertEqual(albums.manifest(self.lib, work), [])
        self.assertFalse(
            any(call.kwargs.get("image") for call in self.fetch.call_args_list)
        )

    def test_incomplete_posts_skip_whole_chapter(self):
        work, first, second, _ = self.social()
        request = d.CatalogRequest(**work.model_dump(), chapter=10)
        for link in (
            first,
            second,
            "https://cdn.example/b",
            "https://cdn.example/c?version=1",
        ):
            data = self.pages.pop(link)
            self.assertEqual(albums.scan(self.lib, Web(), work, request), {})
            self.pages[link] = data
        self.pages[first] = self.pages[first].replace(
            b'data-page="2"', b'data-page="3"'
        )
        self.assertEqual(albums.scan(self.lib, Web(), work, request), {})
        self.assertEqual(albums.manifest(self.lib, work), [])

    def test_post_catalog(self):
        asyncio.run(self.post_requests())

    async def post_requests(self):
        work, *_ = self.social()
        with patch.dict(
            os.environ, LIBRARY_TOKEN="z" * 32, DATA_DIR=str(self.lib.root)
        ):
            transport = httpx.ASGITransport(app=create_app())
        async with httpx.AsyncClient(
            transport=transport, base_url="https://library.example"
        ) as client:
            data = work.model_dump()
            self.assertEqual((await client.post("/images", json=data)).status_code, 401)
            client.headers.update({"Authorization": "Bearer " + "z" * 32})
            result = (await client.post("/catalog", json=data)).json()
            self.assertTrue(result["collection"])
            self.assertEqual(
                [r["title"] for r in result["chapters"]], ["第10話", "第9話"]
            )
            rows = (await client.post("/images", json={**data, "chapter": 10})).json()
            self.assertEqual(rows[0]["pages"], result["chapters"][0]["pages"])
            self.assertEqual(rows[0]["host"], "weibo.com")
            self.assertIsNone(
                (
                    await client.post("/catalog", json={**data, "minimum_latest": 11})
                ).json()
            )
            self.assertEqual(self.lib.list(), [])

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

            async def lookup(**options):
                return await client.post(
                    "/catalog", json={**WORK.model_dump(), **options}
                )

            self.assertEqual((await lookup()).status_code, 401)
            self.search.assert_not_called()
            client.headers.update({"Authorization": "Bearer " + token})
            self.search.return_value = [OTHER, URL]
            result = (await lookup()).json()
            self.assertTrue(result["free_checked"])
            self.assertIn("免费阅读", self.search.call_args.args[0].query)
            self.assertEqual(result["url"], URL)
            self.assertEqual(
                result["chapters"],
                [
                    {"title": f"第{i}章", "url": f"https://old.example/{i}"}
                    for i in [2, 1]
                ],
            )
            self.assertEqual(
                [call.args[0] for call in self.fetch.call_args_list],
                [OTHER, URL, "https://old.example/2", "https://old.example/1"],
            )
            self.pages[OTHER] = index([1, 2])
            for wall in [
                "请先登录",
                "限时试读",
                "開通會員專享",
                '<div class="paywall">更多</div>',
            ]:
                self.pages["https://new.example/2"] = chapter(2) + wall.encode()
                self.fetch.reset_mock()
                result = (await lookup(chapter=2)).json()
                self.assertEqual(result["url"], URL)
                self.assertEqual(len(result["chapters"]), 1)
                self.assertIn("第2章", self.search.call_args.args[0].query)
                self.assertEqual(
                    [c.args[0] for c in self.fetch.call_args_list],
                    [OTHER, "https://new.example/2", URL, "https://old.example/2"],
                )
            self.assertIsNone((await lookup(minimum_latest=3)).json())
            self.assertIsNone((await lookup(chapter=3)).json())
            self.assertEqual((await lookup(count=21)).status_code, 422)
            self.pages[OTHER] = index([1, 2, 3])
            self.pages["https://new.example/3"] = "只有試讀".encode()
            self.assertIsNone((await lookup(count=1)).json())
            self.pages[OTHER] = index([1])
            self.pages["https://new.example/1"] = b'<img src="/one.jpg">'
            self.pages["https://new.example/one.jpg"] = b"not a picture"
            self.assertEqual((await lookup(kind="comic", count=1)).status_code, 502)
            im = BytesIO()
            Image.new("RGB", (150, 150)).save(im, format="PNG")
            self.pages["https://new.example/one.jpg"] = im.getvalue()
            self.assertTrue(
                (await lookup(kind="comic", count=1)).json()["free_checked"]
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
    def test_text_only_model_request(self):
        html = b'<article><img src="data:image/png;base64,SECRET" data-original="https://cdn.example/image"><img src="/photo.jpg">https://cdn.example/body</article>'
        response = httpx.Response(
            200,
            request=httpx.Request("POST", "https://model.example"),
            json={"choices": [{"message": {"content": '{"content":"article img"}'}}]},
        )
        with (
            patch.dict(os.environ, MODEL="local", MODEL_URL="https://model.example"),
            patch.object(httpx, "post", return_value=response) as send,
        ):
            d.ask(
                d.Chapter,
                "Select tags",
                [d.sample(d.document(html)), "data:image/png;base64,SECRET"],
            )
        payload = send.call_args.kwargs["json"]
        self.assertEqual(set(payload), {"model", "temperature", "messages"})
        for message in payload["messages"]:
            self.assertIsInstance(message["content"], str)
            for forbidden in [
                "cdn.example",
                "photo.jpg",
                "base64",
                "SECRET",
                "image_url",
            ]:
                self.assertNotIn(forbidden, message["content"])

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
