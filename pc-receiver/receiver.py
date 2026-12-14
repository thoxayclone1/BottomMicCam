"""BottomMicCam PC Receiver for Windows.

Receives ultra-low-latency H.264 video + 48 kHz Mono Bottom-Mic PCM audio from
the BottomMicCam iOS app over BOTH USB Lightning (usbmuxd) and Wi-Fi LAN, and outputs:
  • Virtual Webcam (UnityCapture for OBS+Discord, OBS Virtual Camera, + local OBS HTTP MJPEG)
  • Virtual Microphone (via VB-Cable / any Windows audio device)
  • Full bi-directional remote control of the iPhone XS Max from PC!
"""

from __future__ import annotations

import io
import json
import queue
import socket
import threading
import time
import tkinter as tk
from tkinter import messagebox, ttk
from typing import Dict, List, Optional, Tuple

import av
import numpy as np
from PIL import Image, ImageTk

from audio_out import AudioOutputDevice, VirtualMicAudioBridge, list_output_devices
from mjpeg_server import LocalMJPEGServer, MJPEG_PORT
from protocol import (
    DISCOVERY_PORT,
    FLAG_KEYFRAME,
    PKT_AUDIO,
    PKT_PING,
    PKT_STATUS,
    PKT_VIDEO,
    TCP_PORT,
    build_control,
    build_packet,
    read_packet,
)
from usbmux import UsbDevice, UsbMuxError, connect_usb, list_usb_devices
from virtual_cam import OBSVirtualCamWriter, UnityCaptureWriter


class StreamSession:
    """Manages one TCP connection (USB or Wi-Fi), H.264 decoding, VCam & Audio output."""

    def __init__(
        self,
        audio_bridge: VirtualMicAudioBridge,
        mjpeg_server: LocalMJPEGServer,
        on_status,
        on_connection_change,
    ) -> None:
        self.audio_bridge = audio_bridge
        self.mjpeg_server = mjpeg_server
        self.on_status = on_status
        self.on_connection_change = on_connection_change

        self._sock: Optional[socket.socket] = None
        self._send_lock = threading.Lock()
        self._stop_event = threading.Event()
        self._reader_thread: Optional[threading.Thread] = None
        self._decoder_thread: Optional[threading.Thread] = None
        self._video_queue: queue.Queue[Tuple[bytes, bool]] = queue.Queue(maxsize=3)

        self._vcam_mode: str = "unity"  # "unity" | "obs" | "http_only"
        self._vcam_lock = threading.Lock()
        self._unity_cam = UnityCaptureWriter(cap_num=0)
        self._obs_cam = OBSVirtualCamWriter()
        self.vcam_status: str = "Chờ tín hiệu"

        self._preview_lock = threading.Lock()
        self._latest_preview_rgb: Optional[np.ndarray] = None
        self._last_preview_ts: float = 0.0

        self.decoded_fps: float = 0.0
        self.video_width: int = 0
        self.video_height: int = 0
        self.target_fps: int = 30
        self._is_connected = False

    @property
    def is_connected(self) -> bool:
        return self._is_connected

    def set_vcam_mode(self, mode: str) -> None:
        with self._vcam_lock:
            if mode != self._vcam_mode:
                self._unity_cam.close()
                self._obs_cam.close()
                self._vcam_mode = mode
                if mode == "http_only":
                    self.vcam_status = f"HTTP OBS: http://127.0.0.1:{MJPEG_PORT}/"
                else:
                    self.vcam_status = "Đang chuyển đầu ra..."

    def connect_over_usb(self, device_id: int) -> None:
        self.disconnect()
        sock = connect_usb(device_id, TCP_PORT, timeout=4.0)
        self._start_with_socket(sock, f"USB Lightning (#{device_id})")

    def connect_over_wifi(self, ip: str, port: int = TCP_PORT) -> None:
        self.disconnect()
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.settimeout(4.0)
        try:
            sock.connect((ip, port))
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sock.settimeout(5.0)
        except OSError as exc:
            sock.close()
            raise RuntimeError(f"Không kết nối được Wi-Fi tới {ip}:{port}: {exc}") from exc
        self._start_with_socket(sock, f"Wi-Fi ({ip}:{port})")

    def _start_with_socket(self, sock: socket.socket, label: str) -> None:
        self._sock = sock
        self._stop_event.clear()
        self._is_connected = True
        while not self._video_queue.empty():
            try:
                self._video_queue.get_nowait()
            except queue.Empty:
                break

        self.on_connection_change(True, label)
        self.send_control("request_keyframe")

        self._decoder_thread = threading.Thread(target=self._decoder_loop, daemon=True)
        self._reader_thread = threading.Thread(target=self._reader_loop, daemon=True)
        self._decoder_thread.start()
        self._reader_thread.start()

    def disconnect(self) -> None:
        was_connected = self._is_connected
        self._stop_event.set()
        self._is_connected = False

        if self._sock is not None:
            try:
                self._sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None

        if self._reader_thread is not None and self._reader_thread.is_alive():
            self._reader_thread.join(timeout=1.0)
        if self._decoder_thread is not None and self._decoder_thread.is_alive():
            self._decoder_thread.join(timeout=1.0)

        with self._vcam_lock:
            self._unity_cam.close()
            self._obs_cam.close()

        if was_connected:
            self.on_connection_change(False, "Đã ngắt kết nối")

    def send_control(self, action: str, **kwargs) -> None:
        sock = self._sock
        if sock is None or not self._is_connected:
            return
        pkt = build_control(action, **kwargs)
        with self._send_lock:
            try:
                sock.sendall(pkt)
            except OSError:
                pass

    def pop_preview_rgb(self) -> Optional[np.ndarray]:
        with self._preview_lock:
            img = self._latest_preview_rgb
            self._latest_preview_rgb = None
            return img

    def _reader_loop(self) -> None:
        sock = self._sock
        if sock is None:
            return
        last_ping = time.monotonic()
        try:
            while not self._stop_event.is_set():
                try:
                    pkt_type, flags, _ts_ms, payload = read_packet(sock)
                except socket.timeout:
                    # Send heartbeat ping on idle timeout
                    now = time.monotonic()
                    if now - last_ping >= 2.0:
                        last_ping = now
                        with self._send_lock:
                            sock.sendall(build_packet(PKT_PING, b""))
                    continue

                if pkt_type == PKT_VIDEO:
                    is_kf = bool(flags & FLAG_KEYFRAME)
                    if self._video_queue.full():
                        # Drop oldest frame if decoder momentarily lags so latency stays minimal
                        try:
                            self._video_queue.get_nowait()
                        except queue.Empty:
                            pass
                    try:
                        self._video_queue.put_nowait((payload, is_kf))
                    except queue.Full:
                        pass

                elif pkt_type == PKT_AUDIO:
                    self.audio_bridge.push_pcm_int16(payload)

                elif pkt_type == PKT_STATUS:
                    try:
                        status_dict = json.loads(payload.decode("utf-8"))
                        if "fps" in status_dict:
                            self.target_fps = int(status_dict["fps"])
                        self.on_status(status_dict)
                    except Exception:
                        pass
        except Exception as exc:
            if not self._stop_event.is_set():
                self._is_connected = False
                self.on_connection_change(False, f"Mất kết nối ({exc})")
        finally:
            self._stop_event.set()
            self._is_connected = False

    def _decoder_loop(self) -> None:
        codec = av.CodecContext.create("h264", "r")
        low_delay_flag = getattr(av.codec.context.Flags, "low_delay", getattr(av.codec.context.Flags, "LOW_DELAY", 0))
        fast_flag = getattr(av.codec.context.Flags2, "fast", getattr(av.codec.context.Flags2, "FAST", 0))
        codec.flags |= low_delay_flag
        codec.flags2 |= fast_flag
        codec.thread_type = "SLICE"

        got_keyframe = False
        frame_count = 0
        fps_window_start = time.monotonic()
        last_mjpeg_ts = 0.0

        while not self._stop_event.is_set():
            try:
                annexb_bytes, is_kf = self._video_queue.get(timeout=0.1)
            except queue.Empty:
                continue

            if not got_keyframe:
                if not is_kf:
                    continue
                got_keyframe = True

            try:
                packet = av.Packet(annexb_bytes)
                frames = codec.decode(packet)
            except av.AVError:
                # Re-sync cleanly on next keyframe
                got_keyframe = False
                self.send_control("request_keyframe")
                continue

            for frame in frames:
                w, h = frame.width, frame.height
                self.video_width = w
                self.video_height = h
                frame_count += 1
                now = time.monotonic()
                if now - fps_window_start >= 1.0:
                    self.decoded_fps = frame_count / (now - fps_window_start)
                    frame_count = 0
                    fps_window_start = now

                # 1. Push to active Windows Virtual Camera backend
                with self._vcam_lock:
                    mode = self._vcam_mode
                    if mode == "unity":
                        rgba = frame.to_ndarray(format="rgba")
                        res = self._unity_cam.send_rgba(rgba)
                        if res == "ok":
                            self.vcam_status = f"UnityCapture đang phát ({w}x{h})"
                        elif res == "waiting_consumer":
                            self.vcam_status = "UnityCapture sẵn sàng (chờ OBS/Discord mở 'Unity Video Capture')"
                        else:
                            self.vcam_status = f"UnityCapture: {res}"
                    elif mode == "obs":
                        nv12_frame = frame.reformat(format="nv12")
                        y_bytes = bytes(nv12_frame.planes[0])
                        uv_bytes = bytes(nv12_frame.planes[1])
                        # Handle row stride padding if linesize > width
                        y_ls = nv12_frame.planes[0].line_size
                        if y_ls != w:
                            y_arr = np.frombuffer(y_bytes, dtype=np.uint8).reshape(h, y_ls)[:, :w]
                            y_bytes = y_arr.tobytes()
                        uv_ls = nv12_frame.planes[1].line_size
                        if uv_ls != w:
                            uv_arr = np.frombuffer(uv_bytes, dtype=np.uint8).reshape(h // 2, uv_ls)[:, :w]
                            uv_bytes = uv_arr.tobytes()
                        res = self._obs_cam.send_nv12(y_bytes, uv_bytes, w, h, self.target_fps)
                        if res == "ok":
                            self.vcam_status = f"OBS Virtual Cam đang phát ({w}x{h})"
                        else:
                            self.vcam_status = self._obs_cam.last_error or f"OBS VCam: {res}"
                    else:
                        self.vcam_status = f"HTTP OBS: http://127.0.0.1:{MJPEG_PORT}/"

                # 2. Update GUI preview (~25 fps cap so Tkinter never slows 60fps Virtual Cam)
                need_preview = (now - self._last_preview_ts) >= 0.04
                need_mjpeg = self.mjpeg_server.has_clients and (now - last_mjpeg_ts) >= (1.0 / max(1, self.target_fps))
                if need_preview or need_mjpeg:
                    rgb = frame.to_ndarray(format="rgb24")
                    if need_preview:
                        self._last_preview_ts = now
                        with self._preview_lock:
                            self._latest_preview_rgb = rgb
                    if need_mjpeg:
                        last_mjpeg_ts = now
                        buf = io.BytesIO()
                        Image.fromarray(rgb).save(buf, format="JPEG", quality=82)
                        self.mjpeg_server.push_jpeg(buf.getvalue())


class DiscoveryListener:
    """Listens on UDP 45889 for BottomMicCam Wi-Fi LAN beacons."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._devices: Dict[str, Tuple[str, int, float]] = {}  # ip -> (name, port, last_seen)
        self._stop = threading.Event()
        self._thread: Optional[threading.Thread] = None

    def start(self) -> None:
        self._stop.clear()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()

    def get_discovered(self) -> List[Tuple[str, str, int]]:
        now = time.monotonic()
        with self._lock:
            stale = [ip for ip, (_n, _p, ts) in self._devices.items() if now - ts > 6.0]
            for ip in stale:
                del self._devices[ip]
            return [(ip, name, port) for ip, (name, port, _ts) in self._devices.items()]

    def _run(self) -> None:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("", DISCOVERY_PORT))
            sock.settimeout(1.0)
        except OSError:
            sock.close()
            return

        try:
            while not self._stop.is_set():
                try:
                    data, addr = sock.recvfrom(2048)
                except socket.timeout:
                    continue
                except OSError:
                    break
                try:
                    info = json.loads(data.decode("utf-8"))
                    if info.get("app") == "BottomMicCam":
                        ip = info.get("ip") or addr[0]
                        name = str(info.get("name", "iPhone"))
                        port = int(info.get("port", TCP_PORT))
                        with self._lock:
                            self._devices[ip] = (name, port, time.monotonic())
                except Exception:
                    pass
        finally:
            sock.close()


class ReceiverGUI:
    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.root.title("BottomMicCam PC Receiver — Webcam & Mic Chân Sạc (USB + Wi-Fi)")
        self.root.geometry("1160x720")
        self.root.minsize(980, 640)
        self.root.configure(bg="#111827")

        self.audio_bridge = VirtualMicAudioBridge()
        self.mjpeg_server = LocalMJPEGServer(MJPEG_PORT)
        self.mjpeg_server.start()
        self.discovery = DiscoveryListener()
        self.discovery.start()

        self.session = StreamSession(
            audio_bridge=self.audio_bridge,
            mjpeg_server=self.mjpeg_server,
            on_status=self._on_iphone_status_bg,
            on_connection_change=self._on_conn_change_bg,
        )

        self._usb_devices: List[UsbDevice] = []
        self._audio_devices: List[AudioOutputDevice] = []
        self._photo_image: Optional[ImageTk.PhotoImage] = None
        self._latest_status: dict = {}
        self._conn_mode = tk.StringVar(value="usb")
        self._wifi_ip_var = tk.StringVar(value="")
        self._vcam_mode_var = tk.StringVar(value="unity")
        self._pc_gain_var = tk.DoubleVar(value=0.0)
        self._gate_db_var = tk.DoubleVar(value=-60.0)
        self._iphone_gain_var = tk.DoubleVar(value=6.0)
        self._bitrate_var = tk.DoubleVar(value=6.0)
        self._mirrored = False
        self._af_ae_locked = False
        self._mic_muted = False
        self._blackout = False

        self._build_styles()
        self._build_ui()
        self._refresh_audio_devices()
        self._scan_usb_devices(silent=True)

        self.root.protocol("WM_DELETE_WINDOW", self._on_close)
        self._ui_tick()

    def _build_styles(self) -> None:
        style = ttk.Style()
        try:
            style.theme_use("clam")
        except tk.TclError:
            pass
        style.configure("TFrame", background="#111827")
        style.configure("Card.TFrame", background="#1f2937")
        style.configure("TLabel", background="#111827", foreground="#f3f4f6", font=("Segoe UI", 9))
        style.configure("Card.TLabel", background="#1f2937", foreground="#f3f4f6", font=("Segoe UI", 9))
        style.configure("Title.TLabel", background="#1f2937", foreground="#38bdf8", font=("Segoe UI", 10, "bold"))
        style.configure("TButton", font=("Segoe UI", 9, "bold"), padding=5)
        style.configure("TRadiobutton", background="#1f2937", foreground="#f3f4f6", font=("Segoe UI", 9))

    def _build_ui(self) -> None:
        # ---- Top Connection Bar ----
        top = ttk.Frame(self.root, style="Card.TFrame", padding=10)
        top.pack(fill="x", padx=10, pady=(10, 6))

        ttk.Radiobutton(top, text="Cáp USB Lightning", variable=self._conn_mode, value="usb", command=self._on_mode_change).pack(side="left", padx=(0, 8))
        self.usb_combo = ttk.Combobox(top, state="readonly", width=26)
        self.usb_combo.pack(side="left", padx=(0, 4))
        ttk.Button(top, text="Quét USB", command=self._scan_usb_devices).pack(side="left", padx=(0, 14))

        ttk.Radiobutton(top, text="Wi-Fi LAN", variable=self._conn_mode, value="wifi", command=self._on_mode_change).pack(side="left", padx=(0, 6))
        self.wifi_combo = ttk.Combobox(top, textvariable=self._wifi_ip_var, width=22)
        self.wifi_combo.pack(side="left", padx=(0, 10))

        self.connect_btn = tk.Button(
            top,
            text="Kết nối",
            bg="#16a34a",
            fg="white",
            activebackground="#15803d",
            activeforeground="white",
            font=("Segoe UI", 10, "bold"),
            relief="flat",
            padx=18,
            pady=4,
            command=self._toggle_connect,
        )
        self.connect_btn.pack(side="right")

        self.conn_status_lbl = ttk.Label(top, text="● Chưa kết nối", style="Card.TLabel")
        self.conn_status_lbl.pack(side="right", padx=12)

        # ---- Main Split Body ----
        body = ttk.Frame(self.root)
        body.pack(fill="both", expand=True, padx=10, pady=(0, 10))

        # Left: Preview + Telemetry
        left = ttk.Frame(body)
        left.pack(side="left", fill="both", expand=True, padx=(0, 10))

        self.preview_canvas = tk.Canvas(left, bg="#030712", highlightthickness=1, highlightbackground="#374151")
        self.preview_canvas.pack(fill="both", expand=True)
        self.preview_text_id = self.preview_canvas.create_text(
            360,
            240,
            text="Mở BottomMicCam trên iPhone XS Max\nrồi bấm 'Kết nối' (USB Lightning hoặc Wi-Fi)",
            fill="#9ca3af",
            font=("Segoe UI", 12),
            justify="center",
        )

        # Telemetry bar under preview
        tele = ttk.Frame(left, style="Card.TFrame", padding=8)
        tele.pack(fill="x", pady=(6, 0))
        self.tele_lbl = ttk.Label(tele, text="Video: - | Mic iPhone: - | Pin: - | Nhiệt: -", style="Card.TLabel")
        self.tele_lbl.pack(side="left")
        self.vcam_status_lbl = ttk.Label(tele, text="Virtual Cam: Chờ tín hiệu", style="Card.TLabel")
        self.vcam_status_lbl.pack(side="right")

        # Right: Controls Panel (scrollable-friendly compact cards)
        right = ttk.Frame(body, width=370)
        right.pack(side="right", fill="y")
        right.pack_propagate(False)

        # Card 1: Virtual Webcam Output
        cam_card = ttk.Frame(right, style="Card.TFrame", padding=10)
        cam_card.pack(fill="x", pady=(0, 8))
        ttk.Label(cam_card, text="1. Đầu ra Webcam ảo (OBS + Discord + Game)", style="Title.TLabel").pack(anchor="w")
        ttk.Radiobutton(cam_card, text="UnityCapture (Khuyên dùng: OBS + Discord)", variable=self._vcam_mode_var, value="unity", command=self._apply_vcam_mode).pack(anchor="w", pady=(4, 0))
        ttk.Radiobutton(cam_card, text="OBS Virtual Camera (Discord / Zoom)", variable=self._vcam_mode_var, value="obs", command=self._apply_vcam_mode).pack(anchor="w")
        ttk.Radiobutton(cam_card, text="Chỉ HTTP OBS (Không cần cài driver VCam)", variable=self._vcam_mode_var, value="http_only", command=self._apply_vcam_mode).pack(anchor="w")

        url_row = ttk.Frame(cam_card, style="Card.TFrame")
        url_row.pack(fill="x", pady=(6, 0))
        ttk.Label(url_row, text=f"OBS Browser URL: http://127.0.0.1:{MJPEG_PORT}/", style="Card.TLabel").pack(side="left")
        ttk.Button(url_row, text="Copy", width=6, command=self._copy_obs_url).pack(side="right")

        # Card 2: Virtual Microphone Output (VB-Cable)
        mic_card = ttk.Frame(right, style="Card.TFrame", padding=10)
        mic_card.pack(fill="x", pady=(0, 8))
        ttk.Label(mic_card, text="2. Đầu ra Micro ảo (Chọn CABLE Input cho VB-Cable)", style="Title.TLabel").pack(anchor="w")

        dev_row = ttk.Frame(mic_card, style="Card.TFrame")
        dev_row.pack(fill="x", pady=(6, 4))
        self.audio_combo = ttk.Combobox(dev_row, state="readonly")
        self.audio_combo.pack(side="left", fill="x", expand=True, padx=(0, 4))
        self.audio_combo.bind("<<ComboboxSelected>>", lambda _e: self._on_audio_device_selected())
        ttk.Button(dev_row, text="↻", width=3, command=self._refresh_audio_devices).pack(side="right")

        # Live PC VU Meter
        vu_row = ttk.Frame(mic_card, style="Card.TFrame")
        vu_row.pack(fill="x", pady=(2, 4))
        ttk.Label(vu_row, text="Mức tiếng PC:", style="Card.TLabel").pack(side="left")
        self.vu_canvas = tk.Canvas(vu_row, height=12, bg="#111827", highlightthickness=0)
        self.vu_canvas.pack(side="left", fill="x", expand=True, padx=6)
        self.vu_db_lbl = ttk.Label(vu_row, text="-90 dB", width=7, style="Card.TLabel")
        self.vu_db_lbl.pack(side="right")

        # PC Gain & Noise Gate
        g_row = ttk.Frame(mic_card, style="Card.TFrame")
        g_row.pack(fill="x")
        self.pc_gain_lbl = ttk.Label(g_row, text="PC Gain: +0 dB", width=15, style="Card.TLabel")
        self.pc_gain_lbl.pack(side="left")
        ttk.Scale(g_row, from_=-12, to=18, variable=self._pc_gain_var, command=self._on_pc_gain).pack(side="right", fill="x", expand=True)

        gate_row = ttk.Frame(mic_card, style="Card.TFrame")
        gate_row.pack(fill="x", pady=(4, 0))
        self.gate_lbl = ttk.Label(gate_row, text="Noise Gate: Tắt", width=15, style="Card.TLabel")
        self.gate_lbl.pack(side="left")
        ttk.Scale(gate_row, from_=-60, to=-20, variable=self._gate_db_var, command=self._on_gate_change).pack(side="right", fill="x", expand=True)

        # Card 3: Remote Control iPhone XS Max
        ctrl_card = ttk.Frame(right, style="Card.TFrame", padding=10)
        ctrl_card.pack(fill="both", expand=True)
        ttk.Label(ctrl_card, text="3. Điều khiển iPhone XS Max từ xa", style="Title.TLabel").pack(anchor="w")

        # Camera lens row
        r1 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r1.pack(fill="x", pady=(6, 4))
        ttk.Button(r1, text="Cam Trước", command=lambda: self.session.send_control("switch_camera", string_value="front")).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r1, text="Sau 1x", command=lambda: self.session.send_control("switch_camera", string_value="back_wide")).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r1, text="Sau 2x", command=lambda: self.session.send_control("switch_camera", string_value="back_tele")).pack(side="left", expand=True, fill="x", padx=2)

        # Resolution/FPS row
        r2 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r2.pack(fill="x", pady=3)
        ttk.Button(r2, text="720p 30", command=lambda: self.session.send_control("set_resolution", string_value="720p", int_value=30)).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r2, text="720p 60", command=lambda: self.session.send_control("set_resolution", string_value="720p", int_value=60)).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r2, text="1080p 30", command=lambda: self.session.send_control("set_resolution", string_value="1080p", int_value=30)).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r2, text="1080p 60", command=lambda: self.session.send_control("set_resolution", string_value="1080p", int_value=60)).pack(side="left", expand=True, fill="x", padx=2)

        # Orientation row
        r3 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r3.pack(fill="x", pady=3)
        ttk.Button(r3, text="Sạc Phải", command=lambda: self.session.send_control("set_orientation", string_value="landscape_right_port")).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r3, text="Sạc Trái", command=lambda: self.session.send_control("set_orientation", string_value="landscape_left_port")).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r3, text="Quay Dọc", command=lambda: self.session.send_control("set_orientation", string_value="portrait")).pack(side="left", expand=True, fill="x", padx=2)

        # Bitrate slider
        br_row = ttk.Frame(ctrl_card, style="Card.TFrame")
        br_row.pack(fill="x", pady=(6, 2))
        self.bitrate_lbl = ttk.Label(br_row, text="Bitrate: 6.0 Mbps", width=16, style="Card.TLabel")
        self.bitrate_lbl.pack(side="left")
        ttk.Scale(br_row, from_=2.0, to=12.0, variable=self._bitrate_var, command=self._on_bitrate_change).pack(side="right", fill="x", expand=True)

        # iPhone Mic Gain slider
        ig_row = ttk.Frame(ctrl_card, style="Card.TFrame")
        ig_row.pack(fill="x", pady=2)
        self.igain_lbl = ttk.Label(ig_row, text="Mic iPhone: +6 dB", width=16, style="Card.TLabel")
        self.igain_lbl.pack(side="left")
        ttk.Scale(ig_row, from_=-12.0, to=24.0, variable=self._iphone_gain_var, command=self._on_iphone_gain_change).pack(side="right", fill="x", expand=True)

        # Quick utility toggles
        r4 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r4.pack(fill="x", pady=(6, 3))
        ttk.Button(r4, text="Ép Mic Chân Sạc", command=lambda: self.session.send_control("lock_bottom_mic")).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r4, text="Lật gương", command=self._toggle_mirror).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r4, text="Khóa AF/AE", command=self._toggle_af_ae).pack(side="left", expand=True, fill="x", padx=2)

        r5 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r5.pack(fill="x", pady=3)
        ttk.Button(r5, text="Tắt/Bật Mic", command=self._toggle_mute).pack(side="left", expand=True, fill="x", padx=2)
        ttk.Button(r5, text="Tắt màn hình OLED", command=self._toggle_blackout).pack(side="left", expand=True, fill="x", padx=2)

        self.iphone_mic_lbl = ttk.Label(ctrl_card, text="Mic đang thu trên iPhone: (chờ kết nối)", style="Card.TLabel", wraplength=340)
        self.iphone_mic_lbl.pack(anchor="w", pady=(8, 0))

    # ---- Handlers ----

    def _on_mode_change(self) -> None:
        pass

    def _scan_usb_devices(self, silent: bool = False) -> None:
        try:
            self._usb_devices = list_usb_devices(timeout=1.5)
            labels = [d.label for d in self._usb_devices]
            self.usb_combo["values"] = labels
            if labels:
                self.usb_combo.current(0)
            else:
                self.usb_combo.set("(Không thấy iPhone USB)")
        except UsbMuxError as exc:
            self._usb_devices = []
            self.usb_combo["values"] = []
            self.usb_combo.set("(Chưa có driver iTunes USB)")
            if not silent:
                messagebox.showwarning("Kết nối USB", str(exc))

    def _refresh_audio_devices(self) -> None:
        self._audio_devices = list_output_devices()
        labels = ["(Tắt xuất âm thanh PC)"] + [d.display_label for d in self._audio_devices]
        self.audio_combo["values"] = labels
        # Auto-select VB-Cable Input if installed
        vb_idx = next((i + 1 for i, d in enumerate(self._audio_devices) if d.is_vbcable), None)
        if vb_idx is not None:
            self.audio_combo.current(vb_idx)
            self._on_audio_device_selected()
        else:
            self.audio_combo.current(0)

    def _on_audio_device_selected(self) -> None:
        sel = self.audio_combo.current()
        if sel <= 0 or sel - 1 >= len(self._audio_devices):
            self.audio_bridge.stop()
            return
        dev = self._audio_devices[sel - 1]
        ok = self.audio_bridge.start(dev.index)
        if not ok and self.audio_bridge.last_error:
            messagebox.showerror("Lỗi thiết bị âm thanh", self.audio_bridge.last_error)

    def _apply_vcam_mode(self) -> None:
        self.session.set_vcam_mode(self._vcam_mode_var.get())

    def _copy_obs_url(self) -> None:
        url = f"http://127.0.0.1:{MJPEG_PORT}/"
        self.root.clipboard_clear()
        self.root.clipboard_append(url)
        self.vcam_status_lbl.config(text=f"Đã copy {url}")

    def _on_pc_gain(self, _val) -> None:
        db = round(self._pc_gain_var.get())
        self.pc_gain_lbl.config(text=f"PC Gain: {db:+d} dB")
        self.audio_bridge.set_gain_db(db)

    def _on_gate_change(self, _val) -> None:
        db = round(self._gate_db_var.get())
        self.gate_lbl.config(text="Noise Gate: Tắt" if db <= -59 else f"Noise Gate: {db} dB")
        self.audio_bridge.set_noise_gate_db(db)

    def _on_bitrate_change(self, _val) -> None:
        mbps = round(self._bitrate_var.get() * 2) / 2.0
        self.bitrate_lbl.config(text=f"Bitrate: {mbps:.1f} Mbps")
        self.session.send_control("set_bitrate", float_value=mbps)

    def _on_iphone_gain_change(self, _val) -> None:
        db = round(self._iphone_gain_var.get())
        self.igain_lbl.config(text=f"Mic iPhone: {db:+d} dB")
        self.session.send_control("set_gain", float_value=float(db))

    def _toggle_mirror(self) -> None:
        self._mirrored = not self._mirrored
        self.session.send_control("set_mirror", bool_value=self._mirrored)

    def _toggle_af_ae(self) -> None:
        self._af_ae_locked = not self._af_ae_locked
        self.session.send_control("set_af_ae_lock", bool_value=self._af_ae_locked)

    def _toggle_mute(self) -> None:
        self._mic_muted = not self._mic_muted
        self.session.send_control("set_mute", bool_value=self._mic_muted)

    def _toggle_blackout(self) -> None:
        self._blackout = not self._blackout
        self.session.send_control("set_blackout", bool_value=self._blackout)

    def _toggle_connect(self) -> None:
        if self.session.is_connected:
            self.session.disconnect()
            return

        self._apply_vcam_mode()
        mode = self._conn_mode.get()
        if mode == "usb":
            if not self._usb_devices:
                self._scan_usb_devices(silent=False)
            if not self._usb_devices:
                return
            idx = max(0, self.usb_combo.current())
            if idx >= len(self._usb_devices):
                idx = 0
            dev = self._usb_devices[idx]
            try:
                self.session.connect_over_usb(dev.device_id)
            except Exception as exc:
                messagebox.showerror("Lỗi kết nối USB", str(exc))
        else:
            raw = self._wifi_ip_var.get().strip()
            if not raw:
                messagebox.showwarning("Thiếu IP Wi-Fi", "Hãy nhập IP Wi-Fi hiển thị trên màn hình iPhone (hoặc đợi tự động quét).")
                return
            # Strip optional display label like "iPhone XS Max — 192.168.1.5"
            if "—" in raw:
                raw = raw.split("—")[-1].strip()
            host = raw
            port = TCP_PORT
            if ":" in raw:
                host, port_str = raw.rsplit(":", 1)
                port = int(port_str)
            try:
                self.session.connect_over_wifi(host, port)
            except Exception as exc:
                messagebox.showerror("Lỗi kết nối Wi-Fi", str(exc))

    def _on_conn_change_bg(self, connected: bool, label: str) -> None:
        self.root.after(0, lambda: self._apply_conn_ui(connected, label))

    def _apply_conn_ui(self, connected: bool, label: str) -> None:
        if connected:
            self.connect_btn.config(text="Ngắt kết nối", bg="#dc2626", activebackground="#b91c1c")
            self.conn_status_lbl.config(text=f"● Đã kết nối: {label}", foreground="#4ade80")
        else:
            self.connect_btn.config(text="Kết nối", bg="#16a34a", activebackground="#15803d")
            self.conn_status_lbl.config(text=f"● {label}", foreground="#fbbf24")

    def _on_iphone_status_bg(self, status: dict) -> None:
        self._latest_status = status

    def _ui_tick(self) -> None:
        # 1. Update discovered Wi-Fi iPhones list
        found = self.discovery.get_discovered()
        if found:
            items = [f"{name} — {ip}" for ip, name, _p in found]
            self.wifi_combo["values"] = items
            if not self._wifi_ip_var.get().strip():
                self._wifi_ip_var.set(items[0])

        # 2. Draw latest preview frame
        rgb = self.session.pop_preview_rgb()
        if rgb is not None:
            cw = max(320, self.preview_canvas.winfo_width())
            ch = max(180, self.preview_canvas.winfo_height())
            img = Image.fromarray(rgb)
            img.thumbnail((cw, ch), Image.Resampling.BILINEAR)
            self._photo_image = ImageTk.PhotoImage(img)
            self.preview_canvas.delete("all")
            self.preview_canvas.create_image(cw // 2, ch // 2, image=self._photo_image, anchor="center")

        # 3. Update VU meter
        db = self.audio_bridge.rms_db if self.session.is_connected else -90.0
        self.vu_db_lbl.config(text=f"{db:4.0f} dB")
        vw = max(50, self.vu_canvas.winfo_width())
        norm = max(0.0, min(1.0, (db + 60.0) / 60.0))
        color = "#ef4444" if db > -6 else ("#eab308" if db > -18 else "#22c55e")
        self.vu_canvas.delete("all")
        self.vu_canvas.create_rectangle(0, 0, int(vw * norm), 12, fill=color, outline="")

        # 4. Update telemetry text
        st = self._latest_status
        if self.session.is_connected and st:
            self._mirrored = bool(st.get("mirrored", self._mirrored))
            self._af_ae_locked = bool(st.get("afAeLocked", self._af_ae_locked))
            self._mic_muted = bool(st.get("micMuted", self._mic_muted))
            self._blackout = bool(st.get("blackout", self._blackout))
            self.tele_lbl.config(
                text=(
                    f"Video: {self.session.video_width}x{self.session.video_height} "
                    f"{self.session.decoded_fps:.0f}fps ({st.get('actualBitrateMbps', 0):.1f} Mbps) | "
                    f"Pin: {st.get('batteryPercent', 0)}% | Nhiệt: {st.get('thermalState', '-')}"
                )
            )
            mic_ori = st.get("micActiveOrientation", "-")
            mic_name = st.get("micActiveName", "-")
            mic_loc = st.get("micActiveLocation", "-")
            ok_tag = "✓ ĐÚNG MIC DƯỚI" if "Bottom" in str(mic_ori) else "⚠ KIỂM TRA MIC"
            self.iphone_mic_lbl.config(
                text=f"Mic iPhone: {mic_name} ({mic_ori} / {mic_loc}) — {ok_tag}",
                foreground="#4ade80" if "Bottom" in str(mic_ori) else "#fbbf24",
            )
        self.vcam_status_lbl.config(text=self.session.vcam_status)

        self.root.after(33, self._ui_tick)

    def _on_close(self) -> None:
        self.session.disconnect()
        self.audio_bridge.stop()
        self.mjpeg_server.stop()
        self.discovery.stop()
        self.root.destroy()


def main() -> None:
    root = tk.Tk()
    ReceiverGUI(root)
    root.mainloop()


if __name__ == "__main__":
    main()
