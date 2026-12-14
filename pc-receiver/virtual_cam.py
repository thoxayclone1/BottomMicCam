"""Pure-Python Win32 Shared Memory Virtual Camera writers for Windows.

Supports two standard Windows DirectShow virtual webcam drivers with ZERO
compiled C extensions (works natively on Python 3.12 - 3.15+):
  1. UnityCapture (schellingb/UnityCapture) -> works simultaneously in OBS Studio,
     Discord, Zoom, Chrome, and all Windows apps!
  2. OBS Virtual Camera (OBSVirtualCamVideo) -> built into OBS Studio, works in
     Discord, Zoom, Chrome, etc. (when OBS itself isn't broadcasting Virtual Cam).
"""

from __future__ import annotations

import ctypes
from ctypes import wintypes
import time
from typing import Optional

import numpy as np

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

# Win32 constants
INVALID_HANDLE_VALUE = wintypes.HANDLE(-1).value
PAGE_READWRITE = 0x04
FILE_MAP_ALL_ACCESS = 0x000F001F
FILE_MAP_WRITE = 0x0002
FILE_MAP_READ = 0x0004
SYNCHRONIZE = 0x00100000
EVENT_MODIFY_STATE = 0x0002
WAIT_OBJECT_0 = 0x00000000
INFINITE = 0xFFFFFFFF

kernel32.CreateMutexA.argtypes = [wintypes.LPVOID, wintypes.BOOL, wintypes.LPCSTR]
kernel32.CreateMutexA.restype = wintypes.HANDLE
kernel32.OpenMutexA.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.LPCSTR]
kernel32.OpenMutexA.restype = wintypes.HANDLE
kernel32.ReleaseMutex.argtypes = [wintypes.HANDLE]
kernel32.ReleaseMutex.restype = wintypes.BOOL

kernel32.CreateEventA.argtypes = [wintypes.LPVOID, wintypes.BOOL, wintypes.BOOL, wintypes.LPCSTR]
kernel32.CreateEventA.restype = wintypes.HANDLE
kernel32.OpenEventA.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.LPCSTR]
kernel32.OpenEventA.restype = wintypes.HANDLE
kernel32.SetEvent.argtypes = [wintypes.HANDLE]
kernel32.SetEvent.restype = wintypes.BOOL

kernel32.CreateFileMappingW.argtypes = [
    wintypes.HANDLE,
    wintypes.LPVOID,
    wintypes.DWORD,
    wintypes.DWORD,
    wintypes.DWORD,
    wintypes.LPCWSTR,
]
kernel32.CreateFileMappingW.restype = wintypes.HANDLE
kernel32.OpenFileMappingA.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.LPCSTR]
kernel32.OpenFileMappingA.restype = wintypes.HANDLE
kernel32.OpenFileMappingW.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.LPCWSTR]
kernel32.OpenFileMappingW.restype = wintypes.HANDLE

kernel32.MapViewOfFile.argtypes = [
    wintypes.HANDLE,
    wintypes.DWORD,
    wintypes.DWORD,
    wintypes.DWORD,
    ctypes.c_size_t,
]
kernel32.MapViewOfFile.restype = ctypes.c_void_p
kernel32.UnmapViewOfFile.argtypes = [ctypes.c_void_p]
kernel32.UnmapViewOfFile.restype = wintypes.BOOL
kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
kernel32.WaitForSingleObject.restype = wintypes.DWORD
kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
kernel32.CloseHandle.restype = wintypes.BOOL


# ---------------------------------------------------------------------------
# 1. UnityCapture DirectShow Virtual Camera (Source/shared.inl exact layout)
# ---------------------------------------------------------------------------

class _UnitySharedMemHeader(ctypes.Structure):
    _fields_ = [
        ("maxSize", ctypes.c_uint32),
        ("width", ctypes.c_int32),
        ("height", ctypes.c_int32),
        ("stride", ctypes.c_int32),
        ("format", ctypes.c_int32),      # 0 = FORMAT_UINT8 (RGBA)
        ("resizemode", ctypes.c_int32),  # 1 = RESIZEMODE_LINEAR
        ("mirrormode", ctypes.c_int32),  # 0 = MIRRORMODE_DISABLED
        ("timeout", ctypes.c_int32),     # ms before fallback screen
    ]


_UNITY_HEADER_SIZE = ctypes.sizeof(_UnitySharedMemHeader)  # 32 bytes


class UnityCaptureWriter:
    """Writes RGBA frames into UnityCapture DirectShow filter shared memory.

    Note: The UnityCapture filter (loaded by OBS/Discord when opening 'Unity Video Capture')
    creates the shared memory objects. This writer lazily attaches as soon as any app
    opens the webcam, and cleanly detaches on close.
    """

    def __init__(self, cap_num: int = 0) -> None:
        self.cap_num = cap_num
        suffix = b"" if cap_num == 0 else str(cap_num).encode("ascii")
        self._name_mutx = b"UnityCapture_Mutx" + suffix
        self._name_want = b"UnityCapture_Want" + suffix
        self._name_sent = b"UnityCapture_Sent" + suffix
        self._name_data = b"UnityCapture_Data" + suffix

        self._h_mutex = None
        self._h_want = None
        self._h_sent = None
        self._h_map = None
        self._buf_ptr: Optional[int] = None
        self._last_try_open = 0.0

    @property
    def is_attached(self) -> bool:
        return self._buf_ptr is not None

    def _try_open(self) -> bool:
        if self._buf_ptr is not None:
            return True
        now = time.monotonic()
        if now - self._last_try_open < 0.25:
            return False
        self._last_try_open = now

        if not self._h_mutex:
            self._h_mutex = kernel32.OpenMutexA(SYNCHRONIZE, False, self._name_mutx)
            if not self._h_mutex:
                return False

        kernel32.WaitForSingleObject(self._h_mutex, 500)
        try:
            if not self._h_want:
                self._h_want = kernel32.CreateEventA(None, False, False, self._name_want)
                if not self._h_want:
                    return False

            if not self._h_sent:
                self._h_sent = kernel32.OpenEventA(EVENT_MODIFY_STATE, False, self._name_sent)
                if not self._h_sent:
                    return False

            if not self._h_map:
                self._h_map = kernel32.OpenFileMappingA(FILE_MAP_WRITE, False, self._name_data)
                if not self._h_map:
                    return False

            ptr = kernel32.MapViewOfFile(self._h_map, FILE_MAP_WRITE, 0, 0, 0)
            if not ptr:
                return False
            self._buf_ptr = ptr
            return True
        finally:
            kernel32.ReleaseMutex(self._h_mutex)

    def send_rgba(self, rgba_top_down: np.ndarray) -> str:
        """Send an (H, W, 4) uint8 top-down RGBA frame to UnityCapture."""
        if not self._try_open():
            return "waiting_consumer"

        h, w, c = rgba_top_down.shape
        if c != 4:
            return "bad_format"

        # UnityCapture DirectShow filter uses bottom-up Windows DIB orientation
        bottom_up = np.ascontiguousarray(rgba_top_down[::-1, :, :], dtype=np.uint8)
        data_size = bottom_up.nbytes

        assert self._buf_ptr is not None
        header = _UnitySharedMemHeader.from_address(self._buf_ptr)
        if header.maxSize < data_size:
            return "too_large"

        wait_res = kernel32.WaitForSingleObject(self._h_mutex, 100)
        if wait_res != WAIT_OBJECT_0:
            return "busy"
        try:
            header.width = w
            header.height = h
            header.stride = w
            header.format = 0      # FORMAT_UINT8 (RGBA)
            header.resizemode = 1  # RESIZEMODE_LINEAR
            header.mirrormode = 0  # MIRRORMODE_DISABLED
            header.timeout = 5000
            ctypes.memmove(self._buf_ptr + _UNITY_HEADER_SIZE, bottom_up.ctypes.data, data_size)
        finally:
            kernel32.ReleaseMutex(self._h_mutex)

        kernel32.SetEvent(self._h_sent)
        return "ok"

    def close(self) -> None:
        if self._buf_ptr is not None:
            kernel32.UnmapViewOfFile(self._buf_ptr)
            self._buf_ptr = None
        for attr in ("_h_map", "_h_sent", "_h_want", "_h_mutex"):
            handle = getattr(self, attr)
            if handle:
                kernel32.CloseHandle(handle)
                setattr(self, attr, None)


# ---------------------------------------------------------------------------
# 2. OBS Virtual Camera (obs-studio/plugins/win-dshow/shared-memory-queue.c)
# ---------------------------------------------------------------------------

_OBS_VIDEO_NAME = "OBSVirtualCamVideo"
_OBS_FRAME_HEADER_SIZE = 32
_OBS_STATE_STARTING = 1
_OBS_STATE_READY = 2
_OBS_STATE_STOPPING = 3


class _ObsQueueHeader(ctypes.Structure):
    _fields_ = [
        ("write_idx", ctypes.c_uint32),
        ("read_idx", ctypes.c_uint32),
        ("state", ctypes.c_uint32),
        ("offsets", ctypes.c_uint32 * 3),
        ("type", ctypes.c_uint32),
        ("cx", ctypes.c_uint32),
        ("cy", ctypes.c_uint32),
        ("interval", ctypes.c_uint64),
        ("reserved", ctypes.c_uint32 * 8),
    ]


def _align32(val: int) -> int:
    return (val + 31) & ~31


class OBSVirtualCamWriter:
    """Writes NV12 frames directly to OBS Virtual Camera shared memory."""

    def __init__(self) -> None:
        self._h_map = None
        self._buf_ptr: Optional[int] = None
        self._width = 0
        self._height = 0
        self._fps = 30
        self._offsets = [0, 0, 0]
        self._last_error: Optional[str] = None

    @property
    def last_error(self) -> Optional[str]:
        return self._last_error

    @property
    def is_active(self) -> bool:
        return self._buf_ptr is not None

    def _ensure_open(self, width: int, height: int, fps: int) -> bool:
        if self._buf_ptr is not None and width == self._width and height == self._height:
            return True

        self.close()
        self._last_error = None

        # Refuse to clobber if OBS Studio itself is currently holding OBSVirtualCamVideo
        existing = kernel32.OpenFileMappingW(FILE_MAP_READ, False, _OBS_VIDEO_NAME)
        if existing:
            kernel32.CloseHandle(existing)
            self._last_error = "OBS Virtual Camera đang được dùng bởi OBS Studio (hãy tắt Start Virtual Camera trong OBS hoặc chuyển sang UnityCapture)."
            return False

        frame_size = width * height * 3 // 2
        size = _align32(ctypes.sizeof(_ObsQueueHeader))
        offsets = []
        for _ in range(3):
            offsets.append(size)
            size = _align32(size + frame_size + _OBS_FRAME_HEADER_SIZE)

        h_map = kernel32.CreateFileMappingW(
            INVALID_HANDLE_VALUE, None, PAGE_READWRITE, 0, size, _OBS_VIDEO_NAME
        )
        if not h_map:
            self._last_error = f"Không tạo được OBSVirtualCamVideo (err={ctypes.get_last_error()})"
            return False

        ptr = kernel32.MapViewOfFile(h_map, FILE_MAP_ALL_ACCESS, 0, 0, 0)
        if not ptr:
            kernel32.CloseHandle(h_map)
            self._last_error = f"MapViewOfFile thất bại (err={ctypes.get_last_error()})"
            return False

        ctypes.memset(ptr, 0, ctypes.sizeof(_ObsQueueHeader))
        hdr = _ObsQueueHeader.from_address(ptr)
        hdr.state = _OBS_STATE_STARTING
        hdr.type = 0
        hdr.cx = width
        hdr.cy = height
        hdr.interval = int(10_000_000 // max(1, fps))
        for i in range(3):
            hdr.offsets[i] = offsets[i]

        self._h_map = h_map
        self._buf_ptr = ptr
        self._width = width
        self._height = height
        self._fps = fps
        self._offsets = offsets
        return True

    def send_nv12(self, y_plane: bytes, uv_plane: bytes, width: int, height: int, fps: int = 30) -> str:
        if width % 2 != 0 or height % 2 != 0:
            return "odd_dimensions"
        if not self._ensure_open(width, height, fps):
            return "unavailable"

        assert self._buf_ptr is not None
        hdr = _ObsQueueHeader.from_address(self._buf_ptr)
        inc = (hdr.write_idx + 1) & 0xFFFFFFFF
        hdr.write_idx = inc
        idx = inc % 3
        slot_offset = self._offsets[idx]

        # Timestamp in 100ns units
        ts_100ns = int(time.monotonic() * 10_000_000)
        ctypes.c_uint64.from_address(self._buf_ptr + slot_offset).value = ts_100ns

        frame_dst = self._buf_ptr + slot_offset + _OBS_FRAME_HEADER_SIZE
        y_len = width * height
        uv_len = y_len // 2
        ctypes.memmove(frame_dst, y_plane, min(len(y_plane), y_len))
        ctypes.memmove(frame_dst + y_len, uv_plane, min(len(uv_plane), uv_len))

        hdr.read_idx = inc
        hdr.state = _OBS_STATE_READY
        return "ok"

    def close(self) -> None:
        if self._buf_ptr is not None:
            try:
                hdr = _ObsQueueHeader.from_address(self._buf_ptr)
                hdr.state = _OBS_STATE_STOPPING
            except Exception:
                pass
            kernel32.UnmapViewOfFile(self._buf_ptr)
            self._buf_ptr = None
        if self._h_map:
            kernel32.CloseHandle(self._h_map)
            self._h_map = None
        self._width = 0
        self._height = 0
