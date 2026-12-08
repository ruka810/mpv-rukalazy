"""Windows process tree lifecycle guards (Parent PID Watchdog + Job Object).

Provides zero-dependency ctypes helpers so background Python helpers and their
native child process trees (whisper-server.exe, ffmpeg.exe, VSPipe.exe, etc.)
exit cleanly whenever mpv.exe exits, crashes, or is force-killed.
"""

from __future__ import annotations

import ctypes
import os
import sys
import threading
from typing import Callable

IS_WINDOWS = sys.platform == "win32"

if IS_WINDOWS:
    from ctypes import wintypes

    SYNCHRONIZE = 0x00100000
    PROCESS_SET_QUOTA = 0x0100
    PROCESS_TERMINATE = 0x0001
    WAIT_OBJECT_0 = 0x00000000
    INFINITE = 0xFFFFFFFF
    ERROR_INVALID_PARAMETER = 87

    JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS = 9
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000

    class _JOBOBJECT_BASIC_LIMIT_INFORMATION(ctypes.Structure):
        _fields_ = [
            ("PerProcessUserTimeLimit", wintypes.LARGE_INTEGER),
            ("PerJobUserTimeLimit", wintypes.LARGE_INTEGER),
            ("LimitFlags", wintypes.DWORD),
            ("MinimumWorkingSetSize", ctypes.c_size_t),
            ("MaximumWorkingSetSize", ctypes.c_size_t),
            ("ActiveProcessLimit", wintypes.DWORD),
            ("Affinity", ctypes.c_size_t),
            ("PriorityClass", wintypes.DWORD),
            ("SchedulingClass", wintypes.DWORD),
        ]

    class _IO_COUNTERS(ctypes.Structure):
        _fields_ = [
            ("ReadOperationCount", ctypes.c_ulonglong),
            ("WriteOperationCount", ctypes.c_ulonglong),
            ("OtherOperationCount", ctypes.c_ulonglong),
            ("ReadTransferCount", ctypes.c_ulonglong),
            ("WriteTransferCount", ctypes.c_ulonglong),
            ("OtherTransferCount", ctypes.c_ulonglong),
        ]

    class _JOBOBJECT_EXTENDED_LIMIT_INFORMATION(ctypes.Structure):
        _fields_ = [
            ("BasicLimitInformation", _JOBOBJECT_BASIC_LIMIT_INFORMATION),
            ("IoInfo", _IO_COUNTERS),
            ("ProcessMemoryLimit", ctypes.c_size_t),
            ("JobMemoryLimit", ctypes.c_size_t),
            ("PeakProcessMemoryUsed", ctypes.c_size_t),
            ("PeakJobMemoryUsed", ctypes.c_size_t),
        ]

    _kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

    _kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    _kernel32.OpenProcess.restype = wintypes.HANDLE

    _kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    _kernel32.WaitForSingleObject.restype = wintypes.DWORD

    _kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    _kernel32.CloseHandle.restype = wintypes.BOOL

    _kernel32.CreateJobObjectW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
    _kernel32.CreateJobObjectW.restype = wintypes.HANDLE

    _kernel32.SetInformationJobObject.argtypes = [
        wintypes.HANDLE,
        ctypes.c_int,
        ctypes.c_void_p,
        wintypes.DWORD,
    ]
    _kernel32.SetInformationJobObject.restype = wintypes.BOOL

    _kernel32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
    _kernel32.AssignProcessToJobObject.restype = wintypes.BOOL

    _kernel32.TerminateJobObject.argtypes = [wintypes.HANDLE, wintypes.UINT]
    _kernel32.TerminateJobObject.restype = wintypes.BOOL


class ProcessTreeJob:
    """Win32 Job Object configured with KILL_ON_JOB_CLOSE.

    Assigning spawned subprocesses to this job guarantees the OS kernel
    terminates every assigned child (and its grandchildren) if this process
    exits, crashes, or is terminated via TerminateProcess.
    """

    def __init__(self) -> None:
        self._handle: int | None = None
        self._lock = threading.Lock()
        if not IS_WINDOWS:
            return
        handle = _kernel32.CreateJobObjectW(None, None)
        if not handle:
            return
        info = _JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        ok = _kernel32.SetInformationJobObject(
            handle,
            JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS,
            ctypes.byref(info),
            ctypes.sizeof(info),
        )
        if not ok:
            _kernel32.CloseHandle(handle)
            return
        self._handle = int(handle)

    @property
    def active(self) -> bool:
        return self._handle is not None

    def assign_popen(self, proc) -> bool:
        """Assign a subprocess.Popen instance to this job."""
        if not IS_WINDOWS or self._handle is None or proc is None:
            return False
        raw_handle = getattr(proc, "_handle", None)
        if raw_handle is not None:
            try:
                with self._lock:
                    if self._handle is None:
                        return False
                    return bool(_kernel32.AssignProcessToJobObject(self._handle, int(raw_handle)))
            except Exception:
                return False
        pid = getattr(proc, "pid", None)
        return self.assign_pid(pid) if pid else False

    def assign_pid(self, pid: int) -> bool:
        """Assign an arbitrary process by PID to this job."""
        if not IS_WINDOWS or self._handle is None or not pid or pid <= 0:
            return False
        proc_handle = _kernel32.OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, False, int(pid))
        if not proc_handle:
            return False
        try:
            with self._lock:
                if self._handle is None:
                    return False
                return bool(_kernel32.AssignProcessToJobObject(self._handle, proc_handle))
        finally:
            _kernel32.CloseHandle(proc_handle)

    def terminate(self, exit_code: int = 1) -> None:
        if not IS_WINDOWS:
            return
        with self._lock:
            if self._handle is not None:
                _kernel32.TerminateJobObject(self._handle, int(exit_code))

    def close(self) -> None:
        if not IS_WINDOWS:
            return
        with self._lock:
            handle = self._handle
            self._handle = None
        if handle is not None:
            _kernel32.CloseHandle(handle)

    def __enter__(self) -> "ProcessTreeJob":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()


def start_parent_watchdog(
    ppid: int | None,
    on_parent_exit: Callable[[], None] | None = None,
    force_exit: bool = True,
) -> threading.Thread | None:
    """Watch a Windows parent PID; invoke callback and exit immediately when it dies."""
    if not IS_WINDOWS or not ppid or int(ppid) <= 0:
        return None
    target_pid = int(ppid)

    def _trigger() -> None:
        if on_parent_exit is not None:
            try:
                on_parent_exit()
            except Exception:
                pass
        if force_exit:
            os._exit(0)

    def _watch() -> None:
        handle = _kernel32.OpenProcess(SYNCHRONIZE, False, target_pid)
        if not handle:
            err = ctypes.get_last_error()
            if err == ERROR_INVALID_PARAMETER:
                _trigger()
            return
        try:
            wait_res = _kernel32.WaitForSingleObject(handle, INFINITE)
            if wait_res == WAIT_OBJECT_0:
                _trigger()
        finally:
            _kernel32.CloseHandle(handle)

    thread = threading.Thread(target=_watch, name=f"ppid-watchdog-{target_pid}", daemon=True)
    thread.start()
    return thread
