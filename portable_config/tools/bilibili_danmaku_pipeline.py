#!/usr/bin/env python3
"""Fetch and convert a Bilibili VOD danmaku stream in one in-process Python job."""

from __future__ import annotations

import argparse
import importlib.util
import json
import sys
import urllib.error
from pathlib import Path


def write_error(path: str, message: str) -> None:
    target = Path(path)
    tmp = target.with_name(target.name + ".tmp")
    tmp.write_text(message, encoding="utf-8")
    tmp.replace(target)


def load_module(name: str, file_path: str):
    path = Path(file_path).resolve()
    parent = str(path.parent)
    if parent not in sys.path:
        sys.path.insert(0, parent)
    spec = importlib.util.spec_from_file_location(name, str(path))
    if spec is None or spec.loader is None:
        raise RuntimeError(f"无法加载模块: {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bvid", default=None)
    parser.add_argument("--page", type=int, required=True)
    parser.add_argument("--width", type=int, required=True)
    parser.add_argument("--height", type=int, required=True)
    parser.add_argument("--bridge", required=True)
    parser.add_argument("--fetcher", required=True)
    parser.add_argument("--converter", required=True)
    parser.add_argument("--api-output", required=True)
    parser.add_argument("--xml-output", required=True)
    parser.add_argument("--overlay-output", required=True)
    parser.add_argument("--error-output", required=True)
    parser.add_argument("--user-agent", required=True)
    parser.add_argument("--cid", type=int, default=None)
    args = parser.parse_args()

    try:
        # 进程内导入辅助模块并单次获取 Cookie Jar，将原本 7 次子进程冷启动压缩为 2 次（Python + 1 次 bridge）
        cookie_fetch = load_module("_mpv_bilibili_cookie_fetch", args.fetcher)
        danmaku2ass = load_module("_mpv_danmaku2ass", args.converter)

        jar = cookie_fetch.bridge_jar(args.bridge)

        if args.cid:
            # 直连模式：cid 已由浏览器侧直接提供（如 __INITIAL_STATE__），跳过 view API。
            cid = args.cid
        else:
            if not args.bvid:
                raise RuntimeError("neither --bvid nor --cid given")
            try:
                api_bytes = cookie_fetch.fetch_bytes(
                    f"https://api.bilibili.com/x/web-interface/view?bvid={args.bvid}",
                    user_agent=args.user_agent,
                    referer="https://www.bilibili.com/",
                    jar=jar,
                    timeout=30,
                )
            except urllib.error.HTTPError as exc:
                raise RuntimeError(f"Bilibili view API HTTP {exc.code}: {exc.reason}") from exc
            Path(args.api_output).write_bytes(api_bytes)
            response = json.loads(api_bytes.decode("utf-8", "replace"))
            api_code = response.get("code")
            if api_code != 0:
                api_msg = response.get("message") or response.get("msg") or "unknown error"
                raise RuntimeError(f"Bilibili view API 返回错误（code={api_code}）: {api_msg}")
            video = response.get("data")
            pages = video.get("pages") if isinstance(video, dict) else None
            selected = pages[args.page - 1] if isinstance(pages, list) and 0 < args.page <= len(pages) else None
            cid = selected.get("cid") if isinstance(selected, dict) else (video.get("cid") if args.page == 1 and isinstance(video, dict) else None)
            if not cid:
                raise RuntimeError("Bilibili view API did not return a CID")

        try:
            xml_bytes = cookie_fetch.fetch_bytes(
                f"https://comment.bilibili.com/{cid}.xml",
                user_agent=args.user_agent,
                referer="https://www.bilibili.com/",
                jar=jar,
                timeout=30,
            )
        except urllib.error.HTTPError as exc:
            raise RuntimeError(f"Bilibili danmaku XML HTTP {exc.code}: {exc.reason}") from exc
        Path(args.xml_output).write_bytes(xml_bytes)

        # 默认显示区域：不保留底部留白，弹幕可铺满整个高度
        reserved = 0
        danmaku2ass.Danmaku2ASS(
            [args.xml_output],
            "Bilibili",
            None,
            args.width,
            args.height,
            reserve_blank=reserved,
            font_face="Microsoft YaHei",
            font_size=45.0,
            text_opacity=1.0,
            duration_marquee=8.0,
            duration_still=5.0,
            is_reduce_comments=True,
            overlay_output=args.overlay_output,
        )
    except (OSError, ValueError, json.JSONDecodeError, RuntimeError, urllib.error.URLError) as exc:
        write_error(args.error_output, str(exc))
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
