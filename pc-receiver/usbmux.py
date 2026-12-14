"""Pure-Python Windows usbmuxd client (port 127.0.0.1:27015).

Connects directly to an iPhone TCP server over a Lightning USB cable with ZERO
external binaries (no iproxy.exe or pymobiledevice3 required).
Requires Apple Mobile Device Service (included in iTunes Desktop installer).
"""

from __future__ import annotations

import plistlib
import socket
import struct
from dataclasses import dataclass
from typing import List

from protocol import read_exact

USBMUXD_HOST = "127.0.0.1"
USBMUXD_PORT = 27015
USBMUXD_VERSION_PLIST = 1
USBMUXD_MSG_PLIST = 8


@dataclass
class UsbDevice:
    device_id: int
    serial: str
    product_id: int

    @property
    def label(self) -> str:
        short_serial = self.serial[-8:] if len(self.serial) > 8 else self.serial
        return f"iPhone USB #{self.device_id} ({short_serial})"


class UsbMuxError(RuntimeError):
    """User-friendly USB connection error."""


def _send_plist(sock: socket.socket, payload: dict, tag: int = 1) -> None:
    body = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
    total_len = 16 + len(body)
    header = struct.pack("<IIII", total_len, USBMUXD_VERSION_PLIST, USBMUXD_MSG_PLIST, tag)
    sock.sendall(header + body)


def _recv_plist(sock: socket.socket) -> dict:
    hdr = read_exact(sock, 16)
    total_len, _version, _msg_type, _tag = struct.unpack("<IIII", hdr)
    if total_len < 16 or total_len > 2 * 1024 * 1024:
        raise UsbMuxError(f"Phản hồi usbmuxd không hợp lệ (len={total_len})")
    body = read_exact(sock, total_len - 16)
    return plistlib.loads(body)


def _open_usbmux_socket(timeout: float = 2.0) -> socket.socket:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect((USBMUXD_HOST, USBMUXD_PORT))
    except OSError as exc:
        sock.close()
        raise UsbMuxError(
            "Không kết nối được Apple Mobile Device Service (127.0.0.1:27015).\n"
            "Hãy cài iTunes bản Desktop (file .exe từ Apple, không phải Microsoft Store) "
            "để dùng cáp USB Lightning, hoặc chuyển sang chế độ Wi-Fi."
        ) from exc
    return sock


def list_usb_devices(timeout: float = 2.0) -> List[UsbDevice]:
    """Return all iOS devices currently attached over USB."""
    sock = _open_usbmux_socket(timeout=timeout)
    try:
        _send_plist(
            sock,
            {
                "MessageType": "ListDevices",
                "ClientVersionString": "BottomMicCam-1.0",
                "ProgName": "BottomMicCam",
                "kLibUSBMuxVersion": 3,
            },
            tag=1,
        )
        resp = _recv_plist(sock)
    finally:
        sock.close()

    devices: List[UsbDevice] = []
    for item in resp.get("DeviceList", []):
        props = item.get("Properties", {})
        if props.get("ConnectionType") != "USB":
            continue
        devices.append(
            UsbDevice(
                device_id=int(item.get("DeviceID", props.get("DeviceID", 0))),
                serial=str(props.get("SerialNumber", "unknown")),
                product_id=int(props.get("ProductID", 0)),
            )
        )
    return devices


def connect_usb(device_id: int, device_port: int, timeout: float = 4.0) -> socket.socket:
    """Open a direct tunneled TCP socket to `device_port` on the iPhone over USB."""
    sock = _open_usbmux_socket(timeout=timeout)
    try:
        _send_plist(
            sock,
            {
                "MessageType": "Connect",
                "ClientVersionString": "BottomMicCam-1.0",
                "ProgName": "BottomMicCam",
                "BundleID": "com.bottommiccam.receiver",
                "DeviceID": int(device_id),
                # usbmuxd requires network byte order (big-endian) even inside XML plist
                "PortNumber": socket.htons(int(device_port)),
            },
            tag=2,
        )
        resp = _recv_plist(sock)
        result_code = resp.get("Number")
        if result_code != 0:
            sock.close()
            if result_code == 3:
                raise UsbMuxError(
                    "Đã thấy iPhone qua cáp USB nhưng không kết nối được cổng stream (45888).\n"
                    "Hãy mở app BottomMicCam trên iPhone trước rồi bấm Kết nối lại!"
                )
            raise UsbMuxError(f"Lỗi kết nối usbmuxd (mã {result_code}): {resp}")

        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        sock.settimeout(5.0)
        return sock
    except Exception:
        try:
            sock.close()
        except OSError:
            pass
        raise
