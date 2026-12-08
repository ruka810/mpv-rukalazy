#!/usr/bin/env python3
"""Send one Bilibili live or video (VOD) danmaku using the in-memory Chrome bridge."""

from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

# The portable Python runtime uses an isolated module path, so sibling helpers
# are not added automatically when this script is launched by mpv.
sys.path.insert(0, str(Path(__file__).resolve().parent))

from bilibili_live_danmaku import USER_AGENT, bridge_cookie_jar, build_opener, request_json


def response(ok: bool, **payload: object) -> int:
    print(json.dumps({"ok": ok, **payload}, ensure_ascii=False, separators=(",", ":")))
    return 0


def csrf_from_jar(jar) -> str:
    for cookie in jar:
        if cookie.name == "bili_jct" and cookie.value:
            return str(cookie.value)
    raise RuntimeError("未获取到 Bilibili 登录凭据，请确认 Chrome 已登录并且 Cookie Bridge 正在运行")


def resolve_room_id(opener, room_id: int) -> int:
    payload = request_json(
        opener,
        "https://api.live.bilibili.com/room/v1/Room/room_init?id=" + str(room_id),
        "https://live.bilibili.com/",
    )
    if payload.get("code") not in (0, None):
        raise RuntimeError(str(payload.get("message") or "无法确认直播间状态"))
    data = payload.get("data") or {}
    try:
        return int(data.get("room_id") or room_id)
    except (TypeError, ValueError) as error:
        raise RuntimeError("直播间编号无效") from error


def resolve_video_cid(opener, bvid: str, page: int, cid: int) -> tuple[int, str]:
    clean_bvid = (bvid or "").strip()
    if cid > 0:
        return cid, clean_bvid
    if not clean_bvid.startswith("BV"):
        raise RuntimeError("无法获取当前视频的 cid，暂不支持发送弹幕")
    payload = request_json(
        opener,
        "https://api.bilibili.com/x/web-interface/view?bvid=" + urllib.parse.quote(clean_bvid),
        "https://www.bilibili.com/video/" + clean_bvid,
    )
    if payload.get("code") != 0:
        raise RuntimeError(str(payload.get("message") or "无法获取视频分P信息"))
    data = payload.get("data") or {}
    pages = data.get("pages") or []
    idx = max(0, min(max(1, page) - 1, len(pages) - 1)) if pages else 0
    resolved_cid = int((pages[idx].get("cid") if pages else 0) or data.get("cid") or 0)
    if resolved_cid <= 0:
        raise RuntimeError("未获取到有效视频 cid")
    return resolved_cid, str(data.get("bvid") or clean_bvid)


def send_live_danmaku(opener, room_id: int, message: str, csrf: str, color: int, mode: int) -> dict:
    body = urllib.parse.urlencode({
        "bubble": "0",
        "msg": message,
        "color": str(color if 0 <= color <= 0xFFFFFF else 16777215),
        "mode": str(mode if mode in (1, 4, 5) else 1),
        "fontsize": "25",
        "rnd": str(int(time.time())),
        "roomid": str(room_id),
        "csrf": csrf,
        "csrf_token": csrf,
    }).encode("utf-8")
    request = urllib.request.Request(
        "https://api.live.bilibili.com/msg/send",
        data=body,
        headers={
            "User-Agent": USER_AGENT,
            "Referer": "https://live.bilibili.com/" + str(room_id),
            "Origin": "https://live.bilibili.com",
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8",
            "X-Requested-With": "XMLHttpRequest",
        },
    )
    with opener.open(request, timeout=20) as raw:
        payload = json.loads(raw.read().decode("utf-8", "replace"))
    if payload.get("code") != 0:
        raise RuntimeError(str(payload.get("message") or "弹幕发送失败"))
    return payload


def send_video_danmaku(
    opener,
    cid: int,
    bvid: str,
    progress_ms: int,
    message: str,
    csrf: str,
    color: int,
    mode: int,
) -> dict:
    fields = {
        "type": "1",
        "oid": str(cid),
        "msg": message,
        "progress": str(max(0, int(progress_ms))),
        "color": str(color if 0 <= color <= 0xFFFFFF else 16777215),
        "fontsize": "25",
        "pool": "0",
        "mode": str(mode if mode in (1, 4, 5) else 1),
        "rnd": str(int(time.time() * 1_000_000)),
        "csrf": csrf,
    }
    if bvid and bvid.startswith("BV"):
        fields["bvid"] = bvid
    referer = f"https://www.bilibili.com/video/{bvid}" if bvid and bvid.startswith("BV") else "https://www.bilibili.com/"
    request = urllib.request.Request(
        "https://api.bilibili.com/x/v2/dm/post",
        data=urllib.parse.urlencode(fields).encode("utf-8"),
        headers={
            "User-Agent": USER_AGENT,
            "Referer": referer,
            "Origin": "https://www.bilibili.com",
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8",
            "X-Requested-With": "XMLHttpRequest",
        },
    )
    with opener.open(request, timeout=20) as raw:
        payload = json.loads(raw.read().decode("utf-8", "replace"))
    if payload.get("code") != 0:
        raise RuntimeError(str(payload.get("message") or f"视频弹幕发送失败（code={payload.get('code')}）"))
    return payload


def main() -> int:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass
    parser = argparse.ArgumentParser()
    parser.add_argument("--kind", choices=("live", "video"), default="live")
    parser.add_argument("--room", type=int, default=0)
    parser.add_argument("--real-room", type=int, default=0)
    parser.add_argument("--bvid", default="")
    parser.add_argument("--cid", type=int, default=0)
    parser.add_argument("--page", type=int, default=1)
    parser.add_argument("--progress", type=int, default=0)
    parser.add_argument("--color", type=int, default=16777215)
    parser.add_argument("--mode", type=int, default=1)
    parser.add_argument("--message", required=True)
    parser.add_argument("--bridge", required=True)
    args = parser.parse_args()

    message = args.message.replace("\r", " ").replace("\n", " ").strip()
    if not message:
        return response(False, error="请输入弹幕")

    try:
        jar = bridge_cookie_jar(args.bridge)
        csrf = csrf_from_jar(jar)
        opener = build_opener("", jar)
        if args.kind == "video":
            cid, bvid = resolve_video_cid(opener, args.bvid, args.page, args.cid)
            send_video_danmaku(opener, cid, bvid, args.progress, message, csrf, args.color, args.mode)
            return response(True, kind="video", cid=cid, progress=max(0, args.progress))
        if args.real_room > 0:
            room_id = args.real_room
        else:
            if args.room <= 0:
                raise RuntimeError("直播间编号无效")
            room_id = resolve_room_id(opener, args.room)
        send_live_danmaku(opener, room_id, message, csrf, args.color, args.mode)
        return response(True, kind="live", room_id=room_id)
    except Exception as error:
        return response(False, error=str(error) or "弹幕发送失败")


if __name__ == "__main__":
    raise SystemExit(main())
