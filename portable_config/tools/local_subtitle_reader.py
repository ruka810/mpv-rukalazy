#!/usr/bin/env python3
"""把本地字幕文件统一解码为 UTF-8 输出。

用法：python local_subtitle_reader.py <字幕路径>
stdout 输出 UTF-8 文本；失败时返回非 0 并在 stderr 输出原因。
仅用于 mpv 脚本无法直接按 UTF-8 读取的 GBK/BIG5/无 BOM UTF-16 等编码。
"""
import sys

FALLBACK_ENCODINGS = ("utf-8-sig", "utf-16", "gb18030", "big5")


def decode(data: bytes) -> str:
    if data.startswith(b"\xef\xbb\xbf"):
        return data.decode("utf-8-sig")
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return data.decode("utf-16")
    # 无 BOM 的 UTF-16 常见于 Windows 记事本另存：按 NUL 字节占比识别。
    if len(data) >= 4 and data.count(b"\x00") > len(data) // 4:
        for encoding in ("utf-16-le", "utf-16-be"):
            try:
                return data.decode(encoding)
            except UnicodeDecodeError:
                continue
    for encoding in FALLBACK_ENCODINGS:
        try:
            return data.decode(encoding)
        except UnicodeDecodeError:
            continue
    return data.decode("latin-1")


def main() -> int:
    if len(sys.argv) != 2:
        sys.stderr.write("usage: local_subtitle_reader.py <subtitle path>\n")
        return 2
    try:
        with open(sys.argv[1], "rb") as file:
            data = file.read()
    except OSError as error:
        sys.stderr.write(str(error) + "\n")
        return 1
    sys.stdout.buffer.write(decode(data).encode("utf-8"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
