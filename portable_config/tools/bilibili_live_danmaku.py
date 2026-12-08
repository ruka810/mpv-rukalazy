#!/usr/bin/env python3
"""Small dependency-free Bilibili live danmaku receiver for mpv.

The helper deliberately writes newline-delimited JSON to a temporary file.  mpv
can poll that file without keeping a platform-specific pipe or a visible
console process alive.  The websocket implementation only uses the Python
standard library and requests Bilibili's zlib packet protocol (protover=2).
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import http.cookiejar
import json
import os
import random
import re
import select
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _win_process_guard import start_parent_watchdog


class BilibiliApiError(RuntimeError):
    def __init__(self, code: int | None, message: str):
        super().__init__(message)
        self.code = code


STOP_EVENT = threading.Event()
RISK_CONTROL_CODES = {-352, -412, -101, 412, 429}
MAX_CONSECUTIVE_RISK_ERRORS = 4


USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36"
)
MIXIN_KEY_ENC_TAB = [
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
    37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
    22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52,
]
_OUTPUT_STREAMS: dict[str, object] = {}


def emit(output: str, payload: dict) -> None:
    stream = _OUTPUT_STREAMS.get(output)
    if stream is None or getattr(stream, "closed", True):
        os.makedirs(os.path.dirname(output) or ".", exist_ok=True)
        stream = open(output, "a", encoding="utf-8", newline="\n")
        _OUTPUT_STREAMS[output] = stream
    stream.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")
    stream.flush()


def close_output_streams() -> None:
    for stream in list(_OUTPUT_STREAMS.values()):
        try:
            stream.close()
        except Exception:
            pass
    _OUTPUT_STREAMS.clear()


def stopped(path: str) -> bool:
    return STOP_EVENT.is_set() or (bool(path) and os.path.exists(path))


def interruptible_sleep(seconds: float, stop_path: str) -> None:
    deadline = time.monotonic() + max(0.0, seconds)
    while not stopped(stop_path):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return
        STOP_EVENT.wait(min(0.25, remaining))


def bridge_cookie_jar(bridge: str, force_refresh: bool = False) -> http.cookiejar.CookieJar:
    if not bridge:
        return http.cookiejar.CookieJar()
    creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    try:
        cmd = [bridge, "--get", "bilibili", "--no-wait"]
        if force_refresh:
            cmd.append("--refresh")
        result = subprocess.run(
            cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, check=False, creationflags=creationflags, timeout=40,
        )
        payload = json.loads(result.stdout.decode("utf-8", "replace") or "{}")
    except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError):
        return http.cookiejar.CookieJar()
    if not payload.get("ok"):
        return http.cookiejar.CookieJar()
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
        jar.set_cookie(http.cookiejar.Cookie(
            0, item["name"], item["value"], None, False, domain, True,
            domain.startswith("."), item.get("path") or "/", True, bool(item.get("secure")),
            expiry, bool(item.get("session")) or expiry is None, None, None,
            {"HttpOnly": bool(item.get("httpOnly"))}, False,
        ))
    return jar


def build_opener(proxy: str, jar: http.cookiejar.CookieJar) -> urllib.request.OpenerDirector:
    handlers = []
    if proxy:
        handlers.append(urllib.request.ProxyHandler({"http": proxy, "https": proxy}))
    else:
        handlers.append(urllib.request.ProxyHandler({}))
    handlers.append(urllib.request.HTTPCookieProcessor(jar))
    return urllib.request.build_opener(*handlers)


def request_json(opener: urllib.request.OpenerDirector, url: str, referer: str) -> dict:
    request = urllib.request.Request(
        url,
        headers={
            "User-Agent": USER_AGENT,
            "Referer": referer,
            "Origin": "https://live.bilibili.com",
            "Accept": "application/json, text/plain, */*",
        },
    )
    with opener.open(request, timeout=20) as response:
        return json.loads(response.read().decode("utf-8", "replace"))


def checked_request_json(opener: urllib.request.OpenerDirector, url: str, referer: str) -> dict:
    try:
        payload = request_json(opener, url, referer)
    except urllib.error.HTTPError as exc:
        raise BilibiliApiError(exc.code, f"Bilibili API HTTP {exc.code}: {exc.reason}") from exc
    code = payload.get("code")
    if code not in (0, None):
        message = payload.get("message") or payload.get("msg") or f"Bilibili API 返回错误（code={code}）"
        raise BilibiliApiError(int(code) if isinstance(code, int) else None, f"{message} (code={code})")
    return payload


def wbi_signed_url(opener: urllib.request.OpenerDirector, room_id: int) -> str:
    nav = checked_request_json(opener, "https://api.bilibili.com/x/web-interface/nav", "https://www.bilibili.com/")
    images = ((nav.get("data") or {}).get("wbi_img") or {})
    img = os.path.basename(urllib.parse.urlparse(images.get("img_url", "")).path).split(".", 1)[0]
    sub = os.path.basename(urllib.parse.urlparse(images.get("sub_url", "")).path).split(".", 1)[0]
    raw_key = img + sub
    if len(raw_key) < max(MIXIN_KEY_ENC_TAB) + 1:
        raise RuntimeError("Bilibili WBI 签名密钥无效或缺失")
    mixin = "".join(raw_key[index] for index in MIXIN_KEY_ENC_TAB)[:32]
    params = {"id": str(room_id), "type": "0", "wts": str(int(time.time()))}
    query = urllib.parse.urlencode(sorted(params.items()))
    query = re.sub(r"[!'()*]", "", query)
    params["w_rid"] = hashlib.md5((query + mixin).encode("utf-8")).hexdigest()
    return "https://api.live.bilibili.com/xlive/web-room/v1/index/getDanmuInfo?" + urllib.parse.urlencode(params)


def room_and_token(opener: urllib.request.OpenerDirector, room_id: int) -> tuple[int, str, list[tuple[str, int]]]:
    init_url = "https://api.live.bilibili.com/room/v1/Room/room_init?id=" + str(room_id)
    init = checked_request_json(opener, init_url, "https://live.bilibili.com/")
    init_data = init.get("data") or {}
    real_room_id = int(init_data.get("room_id") or room_id)
    info = checked_request_json(opener, wbi_signed_url(opener, real_room_id), "https://live.bilibili.com/")
    data = info.get("data") or {}
    token = data.get("token") or ""
    hosts = data.get("host_list") or []
    endpoints: list[tuple[str, int]] = []
    for item in hosts:
        host = str(item.get("host") or "").strip()
        if not host:
            continue
        try:
            wss_port = int(item.get("wss_port") or 443)
        except (TypeError, ValueError):
            wss_port = 443
        endpoint = (host, wss_port)
        if endpoint not in endpoints:
            endpoints.append(endpoint)
    if not endpoints:
        endpoints.append(("broadcastlv.chat.bilibili.com", 443))
    if not token:
        raise RuntimeError("Bilibili 未返回直播弹幕连接参数")
    return real_room_id, token, endpoints


def cookie_identity(jar: http.cookiejar.CookieJar) -> tuple[int, str]:
    uid = 0
    buvid = ""
    for cookie in jar:
        if cookie.name == "DedeUserID":
            try:
                uid = int(cookie.value)
            except (TypeError, ValueError):
                pass
        elif cookie.name in ("buvid3", "buvid4") and not buvid:
            buvid = str(cookie.value or "")
    return uid, buvid


class BufferedWebSocket:
    """Thin wrapper over SSLSocket preserving post-handshake bytes and TLS pending reads."""

    def __init__(self, sock: ssl.SSLSocket, initial: bytes = b"") -> None:
        self._sock = sock
        self._buf = bytearray(initial)

    def fileno(self) -> int:
        return self._sock.fileno()

    def has_buffered(self) -> bool:
        return bool(self._buf) or self._sock.pending() > 0

    def sendall(self, data: bytes) -> None:
        self._sock.sendall(data)

    def close(self) -> None:
        self._sock.close()

    def recv_exact(self, count: int) -> bytes:
        if count <= 0:
            return b""
        chunks = []
        if self._buf:
            take = min(count, len(self._buf))
            chunks.append(bytes(self._buf[:take]))
            del self._buf[:take]
            count -= take
        while count > 0:
            part = self._sock.recv(count)
            if not part:
                raise ConnectionError("websocket closed")
            chunks.append(part)
            count -= len(part)
        return b"".join(chunks)


def recv_exact(sock, count: int) -> bytes:
    if isinstance(sock, BufferedWebSocket):
        return sock.recv_exact(count)
    chunks = []
    remaining = count
    while remaining:
        part = sock.recv(remaining)
        if not part:
            raise ConnectionError("websocket closed")
        chunks.append(part)
        remaining -= len(part)
    return b"".join(chunks)


def websocket_frame(opcode: int, payload: bytes) -> bytes:
    mask = os.urandom(4)
    size = len(payload)
    if size < 126:
        head = struct.pack("!BB", 0x80 | opcode, 0x80 | size)
    elif size <= 0xFFFF:
        head = struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, size)
    else:
        head = struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, size)
    body = bytes(payload[index] ^ mask[index % 4] for index in range(size))
    return head + mask + body


def _websocket_read_frame(sock) -> tuple[bool, int, bytes]:
    first, second = struct.unpack("!BB", recv_exact(sock, 2))
    fin = bool(first & 0x80)
    opcode = first & 0x0F
    length = second & 0x7F
    if length == 126:
        length = struct.unpack("!H", recv_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", recv_exact(sock, 8))[0]
    if second & 0x80:
        mask = recv_exact(sock, 4)
        payload = recv_exact(sock, length)
        payload = bytes(payload[index] ^ mask[index % 4] for index in range(length))
    else:
        payload = recv_exact(sock, length)
    return fin, opcode, payload


def websocket_read(sock) -> tuple[int, bytes]:
    fin, opcode, payload = _websocket_read_frame(sock)
    if fin or opcode >= 8:
        return opcode, payload
    fragments = [payload]
    while not fin:
        fin, next_opcode, part = _websocket_read_frame(sock)
        if next_opcode == 8:
            return 8, part
        if next_opcode == 9:
            sock.sendall(websocket_frame(10, part))
            fin = False
            continue
        if next_opcode == 10:
            fin = False
            continue
        if next_opcode != 0:
            raise ConnectionError(f"unexpected fragmented websocket opcode: {next_opcode}")
        fragments.append(part)
    return opcode, b"".join(fragments)


def connect_websocket(host: str, port: int, proxy: str) -> BufferedWebSocket:
    target_host, target_port = host, int(port)
    proxy_url = urllib.parse.urlparse(proxy) if proxy else None
    if proxy_url and proxy_url.hostname:
        proxy_port = proxy_url.port or 80
        sock = socket.create_connection((proxy_url.hostname, proxy_port), timeout=20)
        # Keep the proxy endpoint and the Bilibili WebSocket endpoint separate.
        # The old code overwrote `port` with 10809 and sent CONNECT to
        # host:10809 even when Bilibili had returned wss_port=2245.
        connect = f"CONNECT {target_host}:{target_port} HTTP/1.1\r\nHost: {target_host}:{target_port}\r\n\r\n".encode()
        sock.sendall(connect)
        response = b""
        while b"\r\n\r\n" not in response:
            chunk = sock.recv(4096)
            if not chunk:
                raise ConnectionError("代理在 CONNECT 握手期间断开连接")
            response += chunk
            if len(response) > 65536:
                raise ConnectionError("代理 CONNECT 响应过长")
        if not response.startswith(b"HTTP/1.1 200") and not response.startswith(b"HTTP/1.0 200"):
            raise ConnectionError("代理无法连接 Bilibili 直播弹幕服务器")
    else:
        sock = socket.create_connection((target_host, target_port), timeout=20)

    context = ssl.create_default_context()
    secure = context.wrap_socket(sock, server_hostname=host)
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    handshake = (
        f"GET /sub HTTP/1.1\r\nHost: {target_host}:{target_port}\r\nUpgrade: websocket\r\n"
        f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
        f"Sec-WebSocket-Version: 13\r\nOrigin: https://live.bilibili.com\r\n"
        f"User-Agent: {USER_AGENT}\r\n\r\n"
    ).encode("ascii")
    secure.sendall(handshake)
    response = b""
    while b"\r\n\r\n" not in response:
        chunk = secure.recv(4096)
        if not chunk:
            raise ConnectionError("WebSocket 握手期间连接被关闭")
        response += chunk
        if len(response) > 65536:
            raise ConnectionError("WebSocket 握手响应过长")
    head, leftover = response.split(b"\r\n\r\n", 1)
    if b" 101 " not in head.split(b"\r\n", 1)[0]:
        raise ConnectionError("Bilibili 直播弹幕 WebSocket 握手失败")
    secure.settimeout(1.0)
    return BufferedWebSocket(secure, leftover)


def bilibili_packet(operation: int, body: bytes, version: int = 1) -> bytes:
    header = struct.pack("!IHHII", len(body) + 16, 16, version, operation, 1)
    return header + body


def websocket_send(sock: ssl.SSLSocket, operation: int, body: bytes, version: int = 1) -> None:
    sock.sendall(websocket_frame(2, bilibili_packet(operation, body, version)))


def parse_bilibili_packets(blob: bytes):
    offset = 0
    while offset + 16 <= len(blob):
        packet_len, header_len, version, operation, _sequence = struct.unpack(
            "!IHHII", blob[offset:offset + 16]
        )
        if packet_len < header_len or offset + packet_len > len(blob):
            return
        body = blob[offset + header_len:offset + packet_len]
        offset += packet_len
        if version in (2, 3):
            try:
                yield from parse_bilibili_packets(zlib.decompress(body))
            except zlib.error:
                # The receiver explicitly requests protover=2.  Ignore an
                # unexpected brotli frame rather than terminating the stream.
                continue
        else:
            yield operation, body


def parse_message(operation: int, body: bytes):
    if operation != 5:
        return None
    try:
        data = json.loads(body.decode("utf-8", "replace"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    command = str(data.get("cmd") or "")
    if command.startswith("DANMU_MSG"):
        info = data.get("info") or []
        text = str(info[1] if len(info) > 1 else "").strip()
        if not text:
            return None
        user = ""
        user_id = 0
        color = 0xFFFFFF
        if len(info) > 2 and isinstance(info[2], list):
            try:
                user_id = int(info[2][0])
            except (IndexError, TypeError, ValueError):
                pass
            user = str(info[2][1] if len(info[2]) > 1 else "")
        if len(info) > 0 and isinstance(info[0], list) and len(info[0]) > 3:
            try:
                color = int(info[0][3])
            except (TypeError, ValueError):
                pass
        return {"type": "normal", "text": text, "user": user, "user_id": user_id, "color": color}
    if command.startswith("SUPER_CHAT_MESSAGE"):
        message = data.get("data") or {}
        text = str(message.get("message") or "").strip()
        if not text:
            return None
        user_info = message.get("user_info") or {}
        duration = message.get("time") or 30
        price = message.get("price")
        try:
            duration = max(1, min(float(duration), 3600))
        except (TypeError, ValueError):
            duration = 30
        try:
            price = max(0, float(price))
        except (TypeError, ValueError):
            price = None
        return {
            "type": "superchat",
            "id": str(message.get("id") or f"{time.time_ns()}-{random.randrange(1000)}"),
            "text": text,
            "user": str(user_info.get("uname") or message.get("uname") or "醒目留言"),
            "color": str(message.get("background_color") or "#2A60B2"),
            "duration": duration,
            "price": price,
        }
    return None


def parse_auth_code(operation: int, body: bytes) -> int | None:
    """Return Bilibili's WebSocket authentication code, if this is op=8."""
    if operation != 8:
        return None
    try:
        payload = json.loads(body.decode("utf-8", "replace"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None
    if not isinstance(payload, dict) or "code" not in payload:
        return None
    try:
        return int(payload["code"])
    except (TypeError, ValueError):
        return None


def authenticate(sock: ssl.SSLSocket, room_id: int, token: str, jar: http.cookiejar.CookieJar) -> None:
    uid, buvid = cookie_identity(jar)
    auth_data = {
        "uid": uid, "roomid": room_id, "protover": 2, "platform": "web",
        "type": 2, "key": token,
    }
    if buvid:
        auth_data["buvid"] = buvid
    websocket_send(sock, 7, json.dumps(auth_data, separators=(",", ":")).encode("utf-8"))

    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if not (isinstance(sock, BufferedWebSocket) and sock.has_buffered()):
            readable, _, _ = select.select([sock], [], [], 1.0)
            if not readable:
                continue
        opcode, payload = websocket_read(sock)
        if opcode == 8:
            raise ConnectionError("Bilibili 直播弹幕认证连接已关闭")
        if opcode == 9:
            sock.sendall(websocket_frame(10, payload))
            continue
        if opcode != 2:
            continue
        for operation, body in parse_bilibili_packets(payload):
            code = parse_auth_code(operation, body)
            if code is None:
                continue
            if code != 0:
                raise ConnectionError(f"Bilibili 直播弹幕认证失败（code={code}）")
            return
    raise TimeoutError("等待 Bilibili 直播弹幕认证响应超时")


def receive(room_id: int, output: str, stop_file: str, proxy: str, jar: http.cookiejar.CookieJar) -> None:
    opener = build_opener(proxy, jar)
    real_room_id, token, endpoints = room_and_token(opener, room_id)
    user_id, _ = cookie_identity(jar)

    last_error = None
    sock = None
    for host, wss_port in endpoints:
        try:
            candidate = connect_websocket(host, wss_port, proxy)
            authenticate(candidate, real_room_id, token, jar)
            sock = candidate
            break
        except Exception as error:
            last_error = error
            try:
                candidate.close()
            except Exception:
                pass
    if sock is None:
        raise ConnectionError("无法连接任何 Bilibili 直播弹幕节点: " + str(last_error or "unknown error"))

    # Only report ready after the server has accepted the auth packet. This
    # prevents mpv from showing a false connected state while the socket is
    # already being rejected by Bilibili.
    emit(output, {"type": "ready", "room_id": real_room_id, "user_id": user_id})
    last_heartbeat = time.monotonic()
    try:
        while not stopped(stop_file):
            if time.monotonic() - last_heartbeat >= 25:
                websocket_send(sock, 2, b"[object Object]")
                last_heartbeat = time.monotonic()
            try:
                if not (isinstance(sock, BufferedWebSocket) and sock.has_buffered()):
                    readable, _, _ = select.select([sock], [], [], 1.0)
                    if not readable:
                        continue
                opcode, payload = websocket_read(sock)
            except socket.timeout:
                continue
            if opcode == 8:
                raise ConnectionError("直播弹幕连接已关闭")
            if opcode == 9:
                sock.sendall(websocket_frame(10, payload))
                continue
            if opcode != 2:
                continue
            for operation, body in parse_bilibili_packets(payload):
                event = parse_message(operation, body)
                if event:
                    emit(output, event)
    finally:
        try:
            sock.close()
        except Exception:
            pass


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--room", type=int, required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--stop", required=True)
    parser.add_argument("--proxy", default="")
    parser.add_argument("--bridge", default="")
    parser.add_argument("--ppid", type=int, default=0)
    args = parser.parse_args()

    def _cleanup_on_parent_exit() -> None:
        STOP_EVENT.set()
        close_output_streams()
        try:
            os.remove(args.stop)
        except OSError:
            pass

    if args.ppid > 0:
        start_parent_watchdog(args.ppid, on_parent_exit=_cleanup_on_parent_exit, force_exit=True)

    cookie_jar = None
    consecutive_errors = 0
    consecutive_risk_errors = 0
    cookie_refreshed_for_risk = False
    try:
        while not stopped(args.stop):
            try:
                # Fetch once at startup and keep the in-memory jar for the
                # lifetime of this live receiver.  A websocket reconnect must
                # not require Chrome to remain open after playback begins.
                if cookie_jar is None:
                    cookie_jar = bridge_cookie_jar(args.bridge)
                started_at = time.monotonic()
                receive(args.room, args.output, args.stop, args.proxy, cookie_jar)
                # 连接正常维持一段时间后重置错误计数
                if time.monotonic() - started_at >= 15.0:
                    consecutive_errors = 0
                    consecutive_risk_errors = 0
                    cookie_refreshed_for_risk = False
            except Exception as error:
                if stopped(args.stop):
                    break
                consecutive_errors += 1
                err_code = error.code if isinstance(error, BilibiliApiError) else None
                is_risk = err_code in RISK_CONTROL_CODES
                if is_risk:
                    consecutive_risk_errors += 1
                    if not cookie_refreshed_for_risk and args.bridge:
                        cookie_refreshed_for_risk = True
                        refreshed = bridge_cookie_jar(args.bridge, force_refresh=True)
                        if len(refreshed) > 0:
                            cookie_jar = refreshed
                else:
                    consecutive_risk_errors = 0
                emit(args.output, {"type": "error", "code": err_code, "message": str(error)})
                if is_risk and consecutive_risk_errors >= MAX_CONSECUTIVE_RISK_ERRORS:
                    emit(args.output, {
                        "type": "error",
                        "code": err_code,
                        "fatal": True,
                        "message": f"触发 Bilibili 风控/鉴权限制（code={err_code}），已暂停直播弹幕重连",
                    })
                    break
                backoff = min(60.0, 5.0 * (2 ** min(consecutive_errors - 1, 4)))
                if is_risk:
                    backoff = max(backoff, 15.0)
                interruptible_sleep(backoff, args.stop)
    finally:
        close_output_streams()
        try:
            os.remove(args.stop)
        except OSError:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
