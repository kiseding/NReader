"""Public, credential-free reads. Keep provider credentials off discovered hosts."""

import ipaddress
import socket
import time
from urllib.parse import urljoin, urlsplit
from urllib.robotparser import RobotFileParser

import urllib3

AGENT = "NightReader/1.0"


class Rejected(ValueError):
    pass


def target(url):
    u = urlsplit(url)
    if (
        u.scheme not in ("http", "https")
        or not u.hostname
        or u.username is not None
        or "\\" in url
        or "%" in u.hostname
        or len(url) > 4096
        or u.port not in (None, 443 if u.scheme == "https" else 80)
    ):
        raise Rejected("不支援的網址")
    return u


def resolve(host):
    addresses = [
        ipaddress.ip_address(item[4][0])
        for item in socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)
    ]
    for ip in addresses:
        if (
            not ip.is_global
            or ip.is_multicast
            or (
                ip.version == 6
                and (
                    ip.ipv4_mapped
                    or ip.sixtofour
                    or ip.teredo
                    or ip in ipaddress.ip_network("64:ff9b::/96")
                )
            )
        ):
            raise Rejected("僅支援公網")
    return str(min(addresses, key=lambda ip: ip.version))


class Web:
    def __init__(self):
        self.robots = {}
        self.next_read = {}

    def _get(self, u, limit, delay=1):
        # Pin the checked address and keep TLS SNI and certificate verification on the host.
        host = u.hostname.encode("idna").decode()
        address = resolve(host)
        if u.scheme == "https":
            pool = urllib3.HTTPSConnectionPool(
                address, server_hostname=host, assert_hostname=host
            )
        else:
            pool = urllib3.HTTPConnectionPool(address)
        time.sleep(max(0, self.next_read.get(host, 0) - time.monotonic()))
        self.next_read[host] = time.monotonic() + max(1, delay)
        path = u.path or "/"
        if u.query:
            path += "?" + u.query
        with (
            pool,
            pool.urlopen(
                "GET",
                path,
                headers={
                    "Host": u.netloc,
                    "User-Agent": AGENT,
                    "Accept-Encoding": "identity",
                },
                timeout=urllib3.Timeout(connect=5, read=12),
                retries=False,
                redirect=False,
                preload_content=False,
            ) as response,
        ):
            if response.headers.get("Content-Encoding", "identity") != "identity":
                raise Rejected("不支援的壓縮格式")
            data = response.read(limit + 1)
            if len(data) > limit:
                raise Rejected("檔案過大")
            return response.status, response.headers, data

    def fetch(self, url, image=False):
        for _ in range(5):
            u = target(url)
            origin = f"{u.scheme}://{u.netloc}"
            if origin not in self.robots:
                status, _, body = self._get(target(origin + "/robots.txt"), 512_000)
                if status not in (200, 404, 410):
                    raise Rejected("無法確認網站的抓取規則")
                policy = RobotFileParser()
                policy.parse(
                    body.decode("utf-8", "replace").splitlines()
                    if status == 200
                    else []
                )
                self.robots[origin] = policy
            policy = self.robots[origin]
            delay = policy.crawl_delay(AGENT) or 1
            rate = policy.request_rate(AGENT)
            if rate:
                delay = max(delay, rate.seconds / max(rate.requests, 1))
            if not policy.can_fetch(AGENT, url) or delay > 30:
                raise Rejected("網站限制抓取")
            status, headers, data = self._get(
                u, 10_000_000 if image else 2_000_000, delay
            )
            if status in (301, 302, 303, 307, 308):
                url = urljoin(url, headers["Location"])
                continue
            if status != 200:
                raise Rejected(f"網站回應 HTTP {status}")
            return url, data
        raise Rejected("轉址次數過多")
