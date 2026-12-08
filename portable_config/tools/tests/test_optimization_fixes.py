"""Automated verification suite for mpv-rukalazy optimization fixes."""

from __future__ import annotations

import ctypes
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

TOOLS_DIR = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(TOOLS_DIR))
sys.path.insert(0, str(TOOLS_DIR / "chrome_cookie_bridge"))

import _win_process_guard as wpg
import bilibili_danmaku_pipeline as bdp
import bilibili_live_danmaku as bld
import bilibili_live_send as bls
import whisper_memory_bridge as wmb


def _pid_alive(pid: int) -> bool:
    if sys.platform != "win32":
        try:
            os.kill(pid, 0)
            return True
        except OSError:
            return False
    SYNCHRONIZE = 0x00100000
    WAIT_TIMEOUT = 0x00000102
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    h = k32.OpenProcess(SYNCHRONIZE, False, int(pid))
    if not h:
        return False
    try:
        return k32.WaitForSingleObject(h, 0) == WAIT_TIMEOUT
    finally:
        k32.CloseHandle(h)


class TestWinProcessGuard(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "win32", "Windows-only Win32 Job Object test")
    def test_job_object_struct_and_hard_kill_cleanup(self):
        # 64-bit Windows JOBOBJECT_EXTENDED_LIMIT_INFORMATION must be 144 bytes
        if ctypes.sizeof(ctypes.c_void_p) == 8:
            self.assertEqual(ctypes.sizeof(wpg._JOBOBJECT_EXTENDED_LIMIT_INFORMATION), 144)

        with wpg.ProcessTreeJob() as job:
            self.assertTrue(job.active)

        # Spawn parent -> child (with watchdog + Job Object) -> grandchild (sleeping)
        # Hard-kill parent and verify BOTH child and grandchild die automatically.
        with tempfile.TemporaryDirectory() as tmp:
            pids_file = pathlib.Path(tmp) / "pids.json"
            child_code = (
                "import json, pathlib, subprocess, sys, time\n"
                f"sys.path.insert(0, {str(TOOLS_DIR)!r})\n"
                "import _win_process_guard as wpg\n"
                "ppid = int(sys.argv[1])\n"
                "job = wpg.ProcessTreeJob()\n"
                "grand = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], "
                "creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))\n"
                "job.assign_popen(grand)\n"
                "wpg.start_parent_watchdog(ppid, on_parent_exit=job.close, force_exit=True)\n"
                f"pathlib.Path({str(pids_file)!r}).write_text(json.dumps({{'child': __import__('os').getpid(), 'grand': grand.pid}}))\n"
                "time.sleep(60)\n"
            )
            parent_code = (
                "import subprocess, sys, time\n"
                f"child = subprocess.Popen([sys.executable, '-c', {child_code!r}, str(__import__('os').getpid())], "
                "creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))\n"
                "time.sleep(60)\n"
            )
            parent = subprocess.Popen(
                [sys.executable, "-c", parent_code],
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            try:
                deadline = time.monotonic() + 8.0
                while not pids_file.is_file() and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.assertTrue(pids_file.is_file(), "Child failed to publish PIDs")
                pids = json.loads(pids_file.read_text(encoding="utf-8"))
                child_pid = int(pids["child"])
                grand_pid = int(pids["grand"])
                self.assertTrue(_pid_alive(child_pid))
                self.assertTrue(_pid_alive(grand_pid))

                # Hard-kill parent (simulating crash / Task Manager End Task)
                parent.kill()
                parent.wait(timeout=5)

                wait_end = time.monotonic() + 4.0
                while time.monotonic() < wait_end and (_pid_alive(child_pid) or _pid_alive(grand_pid)):
                    time.sleep(0.05)
                self.assertFalse(_pid_alive(child_pid), f"Child {child_pid} leaked after parent hard-kill")
                self.assertFalse(_pid_alive(grand_pid), f"Grandchild {grand_pid} leaked after parent hard-kill")
            finally:
                if parent.poll() is None:
                    parent.kill()
                    parent.wait(timeout=5)


class TestWhisperBridgeFixes(unittest.TestCase):
    def test_no_proxy_opener_installed(self):
        # build_opener(ProxyHandler({})) replaces the default ProxyHandler(getproxies())
        # so no handler on NO_PROXY_OPENER carries any system/env proxy mapping.
        for handler in wmb.NO_PROXY_OPENER.handlers:
            self.assertFalse(getattr(handler, "proxies", None))

    def test_hybrid_fast_seek_args(self):
        bridge = wmb.WhisperBridge()
        captured_cmds = []

        class _FakeProc:
            returncode = 0
            pid = 12345
            def communicate(self, timeout=None):
                return wmb.wav_bytes(b"\x00" * 4000), b""
            def poll(self):
                return 0

        def fake_popen(args, **kwargs):
            captured_cmds.append(list(args))
            return _FakeProc()

        resolved = wmb.ResolvedAudio("movie.mkv", {}, None, "direct", False, time.monotonic(), False, "0:a:0", False)
        try:
            with mock.patch.object(wmb, "ffmpeg_path", return_value="ffmpeg"), \
                 mock.patch.object(wmb.shutil, "which", return_value="ffmpeg"), \
                 mock.patch.object(wmb.subprocess, "Popen", side_effect=fake_popen):
                bridge.capture_audio(resolved, {"start": 3600.0, "duration": 6.0, "seekable": True}, "req-1")
                bridge.capture_audio(resolved, {"start": 2.0, "duration": 6.0, "seekable": True}, "req-2")
        finally:
            bridge.shutdown()

        # Long seek (3600s): -ss 3595.000 BEFORE -i, -ss 5.000 AFTER -i
        cmd_long = captured_cmds[0]
        i_idx = cmd_long.index("-i")
        ss_indices = [idx for idx, tok in enumerate(cmd_long) if tok == "-ss"]
        self.assertEqual(len(ss_indices), 2)
        self.assertLess(ss_indices[0], i_idx)
        self.assertEqual(cmd_long[ss_indices[0] + 1], "3595.000")
        self.assertGreater(ss_indices[1], i_idx)
        self.assertEqual(cmd_long[ss_indices[1] + 1], "5.000")

        # Short seek (2s): single -ss 2.000 AFTER -i
        cmd_short = captured_cmds[1]
        i_idx2 = cmd_short.index("-i")
        ss_indices2 = [idx for idx, tok in enumerate(cmd_short) if tok == "-ss"]
        self.assertEqual(len(ss_indices2), 1)
        self.assertGreater(ss_indices2[0], i_idx2)
        self.assertEqual(cmd_short[ss_indices2[0] + 1], "2.000")

    def test_live_session_ring_buffer_trim_recovery_and_edge_age(self):
        bridge = wmb.WhisperBridge()
        try:
            fake_session = mock.MagicMock(spec=wmb.LiveSession)
            fake_session.lock = threading.Lock()
            fake_session.key = "live-k"
            fake_session.resolved = wmb.ResolvedAudio("http://live", {}, None, "live", True, time.monotonic() + 60, True, "0:a:0", True)
            fake_session.healthy.return_value = True
            # Simulate >90s pause: ring buffer trimmed to [100s..190s], served_until stuck at 5s
            fake_session.base_seconds.return_value = 100.0
            fake_session.fill_seconds.return_value = 190.0
            fake_session.served_until = 5.0
            now_mono = time.monotonic()
            fake_session.slice_window.return_value = (b"\x01\x02" * 32000, now_mono - 1.5)

            with mock.patch.object(bridge, "whisper", return_value={"segments": [], "language": "zh"}):
                resp = bridge.transcribe_live(
                    fake_session,
                    "http://127.0.0.1:20001/inference",
                    {"live_chunk": 4.0, "live_overlap": 1.2},
                    {},
                    started=now_mono - 8.0,
                )
            self.assertTrue(resp["ok"])
            self.assertTrue(resp["live_persist"])
            # Must slice starting at base_seconds (100.0), NOT stale 3.8!
            called_start, called_end = fake_session.slice_window.call_args[0]
            self.assertAlmostEqual(called_start, 100.0, places=2)
            self.assertAlmostEqual(called_end, 104.0, places=2)
            self.assertGreaterEqual(fake_session.served_until, 102.0)
            # t_recv aligned with request start, and edge_age ~1.5s (independent of 8s yt-dlp delay)
            self.assertAlmostEqual(resp["t_recv"], now_mono - 8.0, places=2)
            self.assertGreaterEqual(resp["edge_age"], 1.4)
            self.assertLess(resp["edge_age"], 4.0)
        finally:
            bridge.shutdown()

    def test_cancel_aborts_vod_wait_without_calling_whisper(self):
        bridge = wmb.WhisperBridge()
        try:
            fake_vod = mock.MagicMock(spec=wmb.VodSession)
            fake_vod.lock = threading.Lock()
            fake_vod.base_frames = 0
            fake_vod.total_frames = 0
            fake_vod.eof = False
            fake_vod.error = ""

            ev = threading.Event()
            bridge._cancel_events["req-cancel"] = ev

            def trigger():
                time.sleep(0.1)
                bridge.cancel("req-cancel")

            t = threading.Thread(target=trigger)
            t.start()
            with mock.patch.object(bridge, "whisper") as mock_whisper:
                with self.assertRaises(wmb.BridgeError) as ctx:
                    bridge.transcribe_vod(fake_vod, "http://127.0.0.1:20001/inference", {"start": 10.0, "duration": 6.0}, time.monotonic(), cancel_event=ev)
                self.assertEqual(ctx.exception.stage, "cancelled")
                mock_whisper.assert_not_called()
            t.join(timeout=2)
        finally:
            bridge.shutdown()


class TestBilibiliToolFixes(unittest.TestCase):
    def test_live_danmaku_interruptible_sleep_and_risk_codes(self):
        self.assertTrue({-352, -412, -101, 412, 429}.issubset(bld.RISK_CONTROL_CODES))
        bld.STOP_EVENT.clear()
        t0 = time.monotonic()

        def wake():
            time.sleep(0.1)
            bld.STOP_EVENT.set()

        th = threading.Thread(target=wake)
        th.start()
        try:
            bld.interruptible_sleep(10.0, "")
            elapsed = time.monotonic() - t0
            self.assertLess(elapsed, 1.5, "interruptible_sleep failed to wake on STOP_EVENT")
        finally:
            bld.STOP_EVENT.clear()
            th.join(timeout=2)

    def test_live_danmaku_checked_request_json_raises_api_error_code(self):
        fake_opener = mock.MagicMock()
        fake_resp = mock.MagicMock()
        fake_resp.read.return_value = json.dumps({"code": -352, "message": "风控校验失败"}).encode("utf-8")
        fake_opener.open.return_value.__enter__.return_value = fake_resp
        with self.assertRaises(bld.BilibiliApiError) as ctx:
            bld.checked_request_json(fake_opener, "https://api.bilibili.com/test", "https://live.bilibili.com/")
        self.assertEqual(ctx.exception.code, -352)
        self.assertIn("-352", str(ctx.exception))

    def test_pipeline_in_process_conversion_and_error_propagation(self):
        sample_xml = (
            '<?xml version="1.0" encoding="UTF-8"?><i>'
            '<d p="1.5,1,25,16777215,1700000000,0,abcdef,1">测试弹幕</d>'
            '</i>'
        ).encode("utf-8")
        with tempfile.TemporaryDirectory() as tmp:
            api_out = str(pathlib.Path(tmp) / "api.json")
            xml_out = str(pathlib.Path(tmp) / "dm.xml")
            overlay_out = str(pathlib.Path(tmp) / "overlay.json")
            err_out = str(pathlib.Path(tmp) / "err.txt")

            fake_cookie_mod = mock.MagicMock()
            fake_cookie_mod.bridge_jar.return_value = None
            fake_cookie_mod.fetch_bytes.return_value = sample_xml
            real_danmaku2ass = bdp.load_module("_test_d2a", str(TOOLS_DIR / "danmaku2ass.py"))

            def fake_load(name, path):
                if "cookie_fetch" in name:
                    return fake_cookie_mod
                return real_danmaku2ass

            argv = [
                "bilibili_danmaku_pipeline.py",
                "--cid", "123456", "--page", "1", "--width", "1920", "--height", "1080",
                "--bridge", "dummy-bridge.exe",
                "--fetcher", str(TOOLS_DIR / "chrome_cookie_bridge" / "bilibili_cookie_fetch.py"),
                "--converter", str(TOOLS_DIR / "danmaku2ass.py"),
                "--api-output", api_out, "--xml-output", xml_out,
                "--overlay-output", overlay_out, "--error-output", err_out,
                "--user-agent", "Mozilla/5.0",
            ]
            with mock.patch.object(sys, "argv", argv), mock.patch.object(bdp, "load_module", side_effect=fake_load):
                rc = bdp.main()
            self.assertEqual(rc, 0)
            manifest = json.loads(pathlib.Path(overlay_out).read_text(encoding="utf-8"))
            self.assertEqual(manifest["version"], 1)
            self.assertEqual(len(manifest["events"]), 1)
            self.assertEqual(manifest["events"][0]["text"], "测试弹幕")
            # Cookie jar fetched ONCE in-process!
            self.assertEqual(fake_cookie_mod.bridge_jar.call_count, 1)

            # Error code propagation (-352)
            fake_cookie_mod.fetch_bytes.return_value = json.dumps({"code": -352, "message": "风控"}).encode("utf-8")
            argv_err = [
                "bilibili_danmaku_pipeline.py",
                "--bvid", "BV1xx411c7mD", "--page", "1", "--width", "1920", "--height", "1080",
                "--bridge", "dummy-bridge.exe",
                "--fetcher", str(TOOLS_DIR / "chrome_cookie_bridge" / "bilibili_cookie_fetch.py"),
                "--converter", str(TOOLS_DIR / "danmaku2ass.py"),
                "--api-output", api_out, "--xml-output", xml_out,
                "--overlay-output", overlay_out, "--error-output", err_out,
                "--user-agent", "Mozilla/5.0",
            ]
            with mock.patch.object(sys, "argv", argv_err), mock.patch.object(bdp, "load_module", side_effect=fake_load):
                rc_err = bdp.main()
            self.assertEqual(rc_err, 1)
            self.assertIn("-352", pathlib.Path(err_out).read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
