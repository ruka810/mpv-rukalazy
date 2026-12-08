#!/usr/bin/env python3
"""Fetch a Bilibili resource with Chrome Bridge cookies held only in memory."""

from __future__ import annotations

import argparse
import gzip
import http.cookiejar
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request
import zlib


def bridge_jar(bridge: str, force_refresh: bool = False) -> http.cookiejar.CookieJar | None:
    if not bridge:
        return None
    creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    try:
        # 优先直接请求 --get bilibili --no-wait（依赖桥接侧 TTL 缓存与 singleflight）；
        # 若服务未连接且无 B 站缓存，--no-wait 会立即返回 ok=false，省去多余的 --status 子进程。
        cmd = [bridge, "--get", "bilibili", "--no-wait"]
        if force_refresh:
            cmd.append("--refresh")
        result = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, check=False, creationflags=creationflags, timeout=40)
        payload = json.loads(result.stdout.decode("utf-8", "replace") or "{}")
    except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError):
        return None
    if not payload.get("ok"):
        return None
    jar = http.cookiejar.CookieJar()
    for item in payload.get("cookies") or []:
        if not all(isinstance(item.get(key), str) for key in ("name", "value")):
            continue
        # Chrome host-only cookies report an empty domain.  Fall back to the
        # Bilibili eTLD so SESSDATA / bili_jct are still sent to api/live
        # subdomains instead of being dropped by the cookie processor.
        domain = item.get("domain") or ""
        if domain == "":
            domain = "bilibili.com"
        expiry = item.get("expirationDate")
        try:
            expiry = int(expiry) if expiry is not None else None
        except (TypeError, ValueError):
            expiry = None
        jar.set_cookie(http.cookiejar.Cookie(0, item["name"], item["value"], None, False, domain, True,
            domain.startswith("."), item.get("path") or "/", True, bool(item.get("secure")), expiry,
            bool(item.get("session")) or expiry is None, None, None, {"HttpOnly": bool(item.get("httpOnly"))}, False))
    return jar


def build_opener(jar: http.cookiejar.CookieJar | None = None, proxy: str = "") -> urllib.request.OpenerDirector:
    handlers: list[urllib.request.BaseHandler] = [
        urllib.request.ProxyHandler({"http": proxy, "https": proxy} if proxy else {})
    ]
    if jar is not None:
        handlers.append(urllib.request.HTTPCookieProcessor(jar))
    return urllib.request.build_opener(*handlers)


def fetch_bytes(
    url: str,
    user_agent: str,
    referer: str = "https://www.bilibili.com/",
    jar: http.cookiejar.CookieJar | None = None,
    proxy: str = "",
    timeout: int = 30,
) -> bytes:
    opener = build_opener(jar=jar, proxy=proxy)
    request = urllib.request.Request(url, headers={"User-Agent": user_agent, "Referer": referer})
    with opener.open(request, timeout=timeout) as response:
        return decode_response_body(response.read(), response.headers.get("Content-Encoding"))


def decode_response_body(body: bytes, content_encoding: str | None) -> bytes:
    encoding = (content_encoding or "").lower()
    if encoding == "gzip":
        return gzip.decompress(body)
    if encoding == "deflate":
        try:
            return zlib.decompress(body)
        except zlib.error:
            return zlib.decompress(body, -zlib.MAX_WBITS)
    return body


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bridge", required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--output")
    parser.add_argument("--proxy", default="")
    parser.add_argument("--referer", default="https://www.bilibili.com/")
    parser.add_argument("--user-agent", required=True)
    args = parser.parse_args()
    jar = bridge_jar(args.bridge)
    try:
        body = fetch_bytes(args.url, args.user_agent, referer=args.referer, jar=jar, proxy=args.proxy, timeout=30)
    except urllib.error.HTTPError as exc:
        sys.stderr.write(f"HTTP {exc.code}: {exc.reason}\n")
        return 1
    if args.output:
        with open(args.output, "wb") as stream:
            stream.write(body)
    else:
        sys.stdout.buffer.write(body)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
