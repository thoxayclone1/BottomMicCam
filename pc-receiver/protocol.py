"""Shared binary framing protocol matching ios/Sources/StreamProtocol.swift."""

from __future__ import annotations

import json
import socket
import struct
from typing import Any, Optional, Tuple

MAGIC = b"BMC1"
HEADER_STRUCT = struct.Struct("<4sBBHII")
HEADER_SIZE = HEADER_STRUCT.size  # 16 bytes

TCP_PORT = 45888
DISCOVERY_PORT = 45889
AUDIO_SAMPLE_RATE = 48000

PKT_VIDEO = 0x01
PKT_AUDIO = 0x02
PKT_STATUS = 0x03
PKT_CONTROL = 0x04
PKT_PING = 0x05

FLAG_KEYFRAME = 0x01
MAX_PAYLOAD_SIZE = 4 * 1024 * 1024


def build_packet(pkt_type: int, payload: bytes, flags: int = 0, ts_ms: int = 0) -> bytes:
    header = HEADER_STRUCT.pack(MAGIC, pkt_type, flags, 0, len(payload), ts_ms & 0xFFFFFFFF)
    return header + payload


def build_control(
    action: str,
    *,
    string_value: Optional[str] = None,
    float_value: Optional[float] = None,
    int_value: Optional[int] = None,
    bool_value: Optional[bool] = None,
) -> bytes:
    cmd: dict[str, Any] = {"action": action}
    if string_value is not None:
        cmd["stringValue"] = string_value
    if float_value is not None:
        cmd["floatValue"] = float(float_value)
    if int_value is not None:
        cmd["intValue"] = int(int_value)
    if bool_value is not None:
        cmd["boolValue"] = bool(bool_value)
    data = json.dumps(cmd, separators=(",", ":")).encode("utf-8")
    return build_packet(PKT_CONTROL, data)


def read_exact(sock: socket.socket, n: int) -> bytes:
    """Read exactly n bytes from a blocking TCP socket, or raise EOFError."""
    if n == 0:
        return b""
    buf = bytearray(n)
    view = memoryview(buf)
    received = 0
    while received < n:
        chunk = sock.recv(n - received)
        if not chunk:
            raise EOFError("Kết nối TCP đã đóng")
        chunk_len = len(chunk)
        view[received : received + chunk_len] = chunk
        received += chunk_len
    return bytes(buf)


def read_packet(sock: socket.socket) -> Tuple[int, int, int, bytes]:
    """Read one framed packet -> (pkt_type, flags, ts_ms, payload)."""
    header = read_exact(sock, HEADER_SIZE)
    magic, pkt_type, flags, _reserved, payload_len, ts_ms = HEADER_STRUCT.unpack(header)
    if magic != MAGIC:
        raise ValueError(f"Sai magic header: {magic!r}")
    if payload_len > MAX_PAYLOAD_SIZE:
        raise ValueError(f"Gói tin quá lớn: {payload_len} bytes")
    payload = read_exact(sock, payload_len)
    return pkt_type, flags, ts_ms, payload


def read_packet_buffered(reader) -> Tuple[int, int, int, bytes]:
    """Read one framed packet from a buffered socket file object (fewer syscalls, smoother 60fps)."""
    header = reader.read(HEADER_SIZE)
    if not header or len(header) < HEADER_SIZE:
        raise EOFError("Kết nối TCP đã đóng")
    magic, pkt_type, flags, _reserved, payload_len, ts_ms = HEADER_STRUCT.unpack(header)
    if magic != MAGIC:
        raise ValueError(f"Sai magic header: {magic!r}")
    if payload_len > MAX_PAYLOAD_SIZE:
        raise ValueError(f"Gói tin quá lớn: {payload_len} bytes")
    if payload_len == 0:
        return pkt_type, flags, ts_ms, b""
    payload = reader.read(payload_len)
    if not payload or len(payload) < payload_len:
        raise EOFError("Kết nối TCP đã đóng giữa chừng")
    return pkt_type, flags, ts_ms, payload
