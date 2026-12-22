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
    read_packet_buffered,
)
from settings_store import load_settings, save_settings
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
        self._video_queue: queue.Queue[Tuple[bytes, bool]] = queue.Queue(maxsize=20)
        self._drop_until_keyframe: bool = False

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
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2 * 1024 * 1024)
        except OSError:
            pass
        self._sock = sock
        self._stop_event.clear()
        self._is_connected = True
        self._drop_until_keyframe = False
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
        reader = sock.makefile("rb", buffering=65536)
        try:
            while not self._stop_event.is_set():
                try:
                    pkt_type, flags, _ts_ms, payload = read_packet_buffered(reader)
                except socket.timeout:
                    now = time.monotonic()
                    if now - last_ping >= 2.0:
                        last_ping = now
                        with self._send_lock:
                            sock.sendall(build_packet(PKT_PING, b""))
                    continue

                if pkt_type == PKT_VIDEO:
                    is_kf = bool(flags & FLAG_KEYFRAME)
                    if self._drop_until_keyframe:
                        if not is_kf:
                            continue
                        self._drop_until_keyframe = False

                    if self._video_queue.full():
                        if is_kf:
                            # Fresh keyframe arrived: safely clear stale GOP frames without corrupting H.264 refs
                            while not self._video_queue.empty():
                                try:
                                    self._video_queue.get_nowait()
                                except queue.Empty:
                                    break
                        else:
                            # Never drop a single mid-GOP P-frame; wait cleanly for next keyframe instead
                            self._drop_until_keyframe = True
                            continue

                    try:
                        self._video_queue.put_nowait((payload, is_kf))
                    except queue.Full:
                        self._drop_until_keyframe = True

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
            try:
                reader.close()
            except Exception:
                pass
            self._stop_event.set()
            self._is_connected = False

    def _decoder_loop(self) -> None:
        codec = av.CodecContext.create("h264", "r")
        low_delay_flag = getattr(av.codec.context.Flags, "low_delay", getattr(av.codec.context.Flags, "LOW_DELAY", 0))
        fast_flag = getattr(av.codec.context.Flags2, "fast", getattr(av.codec.context.Flags2, "FAST", 0))
        codec.flags |= low_delay_flag
        codec.flags2 |= fast_flag
        codec.thread_type = "AUTO"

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

                reusable_rgba = None

                # 1. Push full-resolution 30/60fps frame to active Windows Virtual Camera backend
                with self._vcam_lock:
                    mode = self._vcam_mode
                    if mode == "unity":
                        rgba = frame.to_ndarray(format="rgba")
                        reusable_rgba = rgba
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

                # 2. Lightweight GUI preview (~20fps, half-res downsampled to avoid GIL spikes) & optional MJPEG
                need_preview = (now - self._last_preview_ts) >= 0.05
                need_mjpeg = self.mjpeg_server.has_clients and (now - last_mjpeg_ts) >= (1.0 / max(1, self.target_fps))
                if need_preview or need_mjpeg:
                    if need_mjpeg:
                        rgb_full = reusable_rgba[:, :, :3] if reusable_rgba is not None else frame.to_ndarray(format="rgb24")
                        last_mjpeg_ts = now
                        buf = io.BytesIO()
                        Image.fromarray(rgb_full).save(buf, format="JPEG", quality=82)
                        self.mjpeg_server.push_jpeg(buf.getvalue())
                        if need_preview:
                            self._last_preview_ts = now
                            step = 2 if w >= 1280 else 1
                            with self._preview_lock:
                                self._latest_preview_rgb = np.ascontiguousarray(rgb_full[::step, ::step, :])
                    elif need_preview:
                        self._last_preview_ts = now
                        step = 2 if w >= 1280 else 1
                        if reusable_rgba is not None:
                            preview_rgb = np.ascontiguousarray(reusable_rgba[::step, ::step, :3])
                        else:
                            rgb_full = frame.to_ndarray(format="rgb24")
                            preview_rgb = np.ascontiguousarray(rgb_full[::step, ::step, :])
                        with self._preview_lock:
                            self._latest_preview_rgb = preview_rgb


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

        self._settings = load_settings()
        self._save_after_id: Optional[str] = None
        self._restoring = True

        # Fit comfortably inside 1360x768 or restore last saved geometry clamped to current screen
        screen_w = self.root.winfo_screenwidth()
        screen_h = self.root.winfo_screenheight()
        default_w = min(1240, max(900, screen_w - 60))
        default_h = min(660, max(540, screen_h - 96))
        default_x = max(0, (screen_w - default_w) // 2)
        default_y = max(0, (screen_h - default_h - 40) // 2)
        geom = self._parse_clamped_geometry(
            str(self._settings.get("window_geometry", "")),
            screen_w,
            screen_h,
            default_w,
            default_h,
            default_x,
            default_y,
        )
        self.root.geometry(geom)
        self.root.minsize(880, 520)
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

        saved_conn = self._settings["conn_mode"] if self._settings["conn_mode"] in ("usb", "wifi") else "usb"
        saved_vcam = self._settings["vcam_mode"] if self._settings["vcam_mode"] in ("unity", "obs", "http_only") else "unity"
        self._conn_mode = tk.StringVar(value=saved_conn)
        self._wifi_ip_var = tk.StringVar(value=str(self._settings["wifi_ip"]))
        self._vcam_mode_var = tk.StringVar(value=saved_vcam)
        self._pc_gain_var = tk.DoubleVar(value=float(self._settings["pc_gain_db"]))
        self._gate_db_var = tk.DoubleVar(value=float(self._settings["noise_gate_db"]))
        self._iphone_gain_var = tk.DoubleVar(value=float(self._settings["iphone_gain_db"]))
        self._bitrate_var = tk.DoubleVar(value=float(self._settings["iphone_bitrate_mbps"]))
        self._auto_apply_var = tk.BooleanVar(value=bool(self._settings["auto_apply_iphone"]))

        self._iphone_camera = str(self._settings["iphone_camera"])
        self._iphone_resolution = str(self._settings["iphone_resolution"])
        self._iphone_fps = int(self._settings["iphone_fps"])
        self._iphone_orientation = str(self._settings["iphone_orientation"])
        self._iphone_mic = str(self._settings["iphone_mic"])
        self._mic_only = bool(self._settings["iphone_mic_only"])
        self._mirrored = bool(self._settings["iphone_mirrored"])
        self._af_ae_locked = bool(self._settings["iphone_af_ae_locked"])
        self._mic_muted = False
        self._blackout = False
        self._applying_saved_until: float = 0.0
        self._showing_mic_only_canvas: bool = False

        self._build_styles()
        self._build_ui()
        self._apply_restored_controls()
        self._refresh_audio_devices(restore_saved=True)
        self._scan_usb_devices(silent=True)
        self._restoring = False

        self.root.protocol("WM_DELETE_WINDOW", self._on_close)
        self._ui_tick()

    @staticmethod
    def _parse_clamped_geometry(
        saved: str,
        sw: int,
        sh: int,
        dw: int,
        dh: int,
        dx: int,
        dy: int,
    ) -> str:
        try:
            if saved and "x" in saved and "+" in saved:
                size_part, pos_part = saved.split("+", 1)
                w_s, h_s = size_part.split("x", 1)
                x_s, y_s = pos_part.split("+", 1)
                w = max(880, min(sw - 20, int(w_s)))
                h = max(520, min(sh - 60, int(h_s)))
                x = max(0, min(sw - w, int(x_s)))
                y = max(0, min(sh - h - 40, int(y_s)))
                return f"{w}x{h}+{x}+{y}"
        except Exception:
            pass
        return f"{dw}x{dh}+{dx}+{dy}"

    def _apply_restored_controls(self) -> None:
        pc_gain = round(self._pc_gain_var.get())
        self.pc_gain_lbl.config(text=f"PC Gain: {pc_gain:+d} dB")
        self.audio_bridge.set_gain_db(pc_gain)

        gate_db = round(self._gate_db_var.get())
        self.gate_lbl.config(text="Noise Gate: Tắt" if gate_db <= -59 else f"Noise Gate: {gate_db} dB")
        self.audio_bridge.set_noise_gate_db(gate_db)

        mbps = round(self._bitrate_var.get() * 2) / 2.0
        self.bitrate_lbl.config(text=f"Bitrate: {mbps:.1f} Mbps")

        igain = round(self._iphone_gain_var.get())
        self.igain_lbl.config(text=f"Mic iPhone: {igain:+d} dB")

        self.session.set_vcam_mode(self._vcam_mode_var.get())

    def _collect_current_settings(self) -> dict:
        sel = self.audio_combo.current()
        if sel <= 0 or sel - 1 >= len(self._audio_devices):
            audio_key = ""
        else:
            dev = self._audio_devices[sel - 1]
            audio_key = f"{dev.name}|{dev.hostapi_name}"

        return {
            "conn_mode": self._conn_mode.get(),
            "wifi_ip": self._wifi_ip_var.get().strip(),
            "vcam_mode": self._vcam_mode_var.get(),
            "audio_device_key": audio_key,
            "pc_gain_db": int(round(self._pc_gain_var.get())),
            "noise_gate_db": int(round(self._gate_db_var.get())),
            "auto_apply_iphone": bool(self._auto_apply_var.get()),
            "iphone_camera": self._iphone_camera,
            "iphone_resolution": self._iphone_resolution,
            "iphone_fps": int(self._iphone_fps),
            "iphone_orientation": self._iphone_orientation,
            "iphone_bitrate_mbps": round(self._bitrate_var.get() * 2) / 2.0,
            "iphone_gain_db": int(round(self._iphone_gain_var.get())),
            "iphone_mic": self._iphone_mic,
            "iphone_mic_only": bool(self._mic_only),
            "iphone_mirrored": bool(self._mirrored),
            "iphone_af_ae_locked": bool(self._af_ae_locked),
            "window_geometry": self.root.geometry(),
        }

    def _schedule_save_settings(self) -> None:
        if self._restoring:
            return
        if self._save_after_id is not None:
            try:
                self.root.after_cancel(self._save_after_id)
            except Exception:
                pass
        self._save_after_id = self.root.after(250, self._flush_save_settings)

    def _flush_save_settings(self) -> None:
        self._save_after_id = None
        if self._restoring:
            return
        self._settings = self._collect_current_settings()
        save_settings(self._settings)

    def _build_styles(self) -> None:
        style = ttk.Style()
        try:
            style.theme_use("clam")
        except tk.TclError:
            pass
        style.configure("TFrame", background="#111827")
        style.configure("Card.TFrame", background="#1f2937")
        style.configure("TLabel", background="#111827", foreground="#f3f4f6", font=("Segoe UI", 8))
        style.configure("Card.TLabel", background="#1f2937", foreground="#f3f4f6", font=("Segoe UI", 8))
        style.configure("Title.TLabel", background="#1f2937", foreground="#38bdf8", font=("Segoe UI", 9, "bold"))
        style.configure("TButton", font=("Segoe UI", 8, "bold"), padding=(5, 2))
        style.configure("TRadiobutton", background="#1f2937", foreground="#f3f4f6", font=("Segoe UI", 8))
        style.configure("TCheckbutton", background="#1f2937", foreground="#d1d5db", font=("Segoe UI", 8))

    def _build_ui(self) -> None:
        # ---- Top Connection Bar (compact for 1360x768) ----
        top = ttk.Frame(self.root, style="Card.TFrame", padding=(8, 6))
        top.pack(fill="x", padx=8, pady=(8, 5))

        ttk.Radiobutton(top, text="USB", variable=self._conn_mode, value="usb", command=self._on_mode_change).pack(side="left", padx=(0, 4))
        self.usb_combo = ttk.Combobox(top, state="readonly", width=22, font=("Segoe UI", 8))
        self.usb_combo.pack(side="left", padx=(0, 4))
        self.usb_combo.bind("<<ComboboxSelected>>", lambda _e: self._set_conn_mode("usb"))
        ttk.Button(top, text="Quét USB", command=self._on_scan_usb_clicked).pack(side="left", padx=(0, 10))

        ttk.Radiobutton(top, text="Wi-Fi", variable=self._conn_mode, value="wifi", command=self._on_mode_change).pack(side="left", padx=(0, 4))
        self.wifi_combo = ttk.Combobox(top, textvariable=self._wifi_ip_var, width=20, font=("Segoe UI", 8))
        self.wifi_combo.pack(side="left", padx=(0, 8))
        self.wifi_combo.bind("<FocusIn>", lambda _e: self._set_conn_mode("wifi"))
        self.wifi_combo.bind("<KeyRelease>", lambda _e: (self._set_conn_mode("wifi"), self._schedule_save_settings()))
        self.wifi_combo.bind("<<ComboboxSelected>>", lambda _e: (self._set_conn_mode("wifi"), self._schedule_save_settings()))
        self.wifi_combo.bind("<Return>", lambda _e: self._toggle_connect())

        self.connect_btn = tk.Button(
            top,
            text="Kết nối",
            bg="#16a34a",
            fg="white",
            activebackground="#15803d",
            activeforeground="white",
            font=("Segoe UI", 9, "bold"),
            relief="flat",
            padx=14,
            pady=2,
            command=self._toggle_connect,
        )
        self.connect_btn.pack(side="right")

        self.conn_status_lbl = ttk.Label(top, text="● Chưa kết nối", style="Card.TLabel")
        self.conn_status_lbl.pack(side="right", padx=10)

        # ---- Main Split Body ----
        body = ttk.Frame(self.root)
        body.pack(fill="both", expand=True, padx=8, pady=(0, 8))

        # Left: Preview + 2-line Telemetry
        left = ttk.Frame(body)
        left.pack(side="left", fill="both", expand=True, padx=(0, 8))

        self.preview_canvas = tk.Canvas(left, bg="#030712", highlightthickness=1, highlightbackground="#374151")
        self.preview_canvas.pack(fill="both", expand=True)
        self.preview_text_id = self.preview_canvas.create_text(
            320,
            220,
            text="Mở BottomMicCam trên iPhone XS Max\nrồi bấm 'Kết nối' (USB Lightning hoặc Wi-Fi)",
            fill="#9ca3af",
            font=("Segoe UI", 11),
            justify="center",
        )
        self.preview_canvas.bind("<Configure>", self._center_preview_placeholder)

        # Telemetry bar under preview (2 clean rows so text never collides on 1360x768)
        tele = ttk.Frame(left, style="Card.TFrame", padding=(8, 5))
        tele.pack(fill="x", pady=(5, 0))
        self.tele_lbl = ttk.Label(tele, text="Video: - | Pin: - | Nhiệt: -", style="Card.TLabel")
        self.tele_lbl.pack(anchor="w")
        self.vcam_status_lbl = ttk.Label(tele, text="Virtual Cam: Chờ tín hiệu", style="Card.TLabel", foreground="#93c5fd")
        self.vcam_status_lbl.pack(anchor="w", pady=(1, 0))

        # Right: Compact Controls Panel inside Scrollable Container (fits 1360x768 without scrolling,
        # and safely scrolls on 125%+ DPI scaling or smaller resized windows)
        right_shell = ttk.Frame(body, width=368)
        right_shell.pack(side="right", fill="y")
        right_shell.pack_propagate(False)

        self._ctrl_canvas = tk.Canvas(right_shell, bg="#111827", highlightthickness=0, width=352)
        ctrl_scroll = ttk.Scrollbar(right_shell, orient="vertical", command=self._ctrl_canvas.yview)
        self._ctrl_canvas.configure(yscrollcommand=ctrl_scroll.set)
        ctrl_scroll.pack(side="right", fill="y")
        self._ctrl_canvas.pack(side="left", fill="both", expand=True)

        right = ttk.Frame(self._ctrl_canvas)
        self._right_frame = right
        self._ctrl_window_id = self._ctrl_canvas.create_window((0, 0), window=right, anchor="nw")

        def _on_right_configure(_event=None) -> None:
            self._ctrl_canvas.configure(scrollregion=self._ctrl_canvas.bbox("all"))

        def _on_canvas_configure(event) -> None:
            self._ctrl_canvas.itemconfigure(self._ctrl_window_id, width=event.width)

        def _on_mousewheel(event) -> None:
            bbox = self._ctrl_canvas.bbox("all")
            if bbox and (bbox[3] - bbox[1]) > self._ctrl_canvas.winfo_height():
                self._ctrl_canvas.yview_scroll(int(-1 * (event.delta / 120)), "units")

        right.bind("<Configure>", _on_right_configure)
        self._ctrl_canvas.bind("<Configure>", _on_canvas_configure)
        self._ctrl_canvas.bind("<Enter>", lambda _e: self._ctrl_canvas.bind_all("<MouseWheel>", _on_mousewheel))
        self._ctrl_canvas.bind("<Leave>", lambda _e: self._ctrl_canvas.unbind_all("<MouseWheel>"))

        # Card 1: Virtual Webcam Output
        cam_card = ttk.Frame(right, style="Card.TFrame", padding=(8, 6))
        cam_card.pack(fill="x", pady=(0, 5))
        ttk.Label(cam_card, text="1. Đầu ra Webcam ảo (OBS + Discord + Game)", style="Title.TLabel").pack(anchor="w")
        ttk.Radiobutton(cam_card, text="UnityCapture (Khuyên dùng: OBS + Discord)", variable=self._vcam_mode_var, value="unity", command=self._apply_vcam_mode).pack(anchor="w", pady=(2, 0))
        ttk.Radiobutton(cam_card, text="OBS Virtual Camera (Discord / Zoom)", variable=self._vcam_mode_var, value="obs", command=self._apply_vcam_mode).pack(anchor="w")
        ttk.Radiobutton(cam_card, text="Chỉ HTTP OBS (Không cần driver VCam)", variable=self._vcam_mode_var, value="http_only", command=self._apply_vcam_mode).pack(anchor="w")

        url_row = ttk.Frame(cam_card, style="Card.TFrame")
        url_row.pack(fill="x", pady=(3, 0))
        ttk.Label(url_row, text=f"OBS Browser: http://127.0.0.1:{MJPEG_PORT}/", style="Card.TLabel").pack(side="left")
        ttk.Button(url_row, text="Copy", width=5, command=self._copy_obs_url).pack(side="right")

        # Card 2: Virtual Microphone Output (VB-Cable)
        mic_card = ttk.Frame(right, style="Card.TFrame", padding=(8, 6))
        mic_card.pack(fill="x", pady=(0, 5))
        ttk.Label(mic_card, text="2. Đầu ra Micro ảo (Chọn CABLE Input cho VB-Cable)", style="Title.TLabel").pack(anchor="w")

        dev_row = ttk.Frame(mic_card, style="Card.TFrame")
        dev_row.pack(fill="x", pady=(4, 3))
        self.audio_combo = ttk.Combobox(dev_row, state="readonly", font=("Segoe UI", 8))
        self.audio_combo.pack(side="left", fill="x", expand=True, padx=(0, 4))
        self.audio_combo.bind("<<ComboboxSelected>>", lambda _e: self._on_audio_device_selected())
        ttk.Button(dev_row, text="↻", width=3, command=self._refresh_audio_devices).pack(side="right")

        # Live PC VU Meter
        vu_row = ttk.Frame(mic_card, style="Card.TFrame")
        vu_row.pack(fill="x", pady=(1, 3))
        ttk.Label(vu_row, text="Mức tiếng:", style="Card.TLabel").pack(side="left")
        self.vu_canvas = tk.Canvas(vu_row, width=120, height=10, bg="#111827", highlightthickness=0)
        self.vu_canvas.pack(side="left", fill="x", expand=True, padx=5)
        self.vu_db_lbl = ttk.Label(vu_row, text="-90 dB", width=6, style="Card.TLabel")
        self.vu_db_lbl.pack(side="right")

        # PC Gain & Noise Gate
        g_row = ttk.Frame(mic_card, style="Card.TFrame")
        g_row.pack(fill="x")
        self.pc_gain_lbl = ttk.Label(g_row, text="PC Gain: +0 dB", width=15, style="Card.TLabel")
        self.pc_gain_lbl.pack(side="left")
        ttk.Scale(g_row, from_=-12, to=18, variable=self._pc_gain_var, command=self._on_pc_gain).pack(side="right", fill="x", expand=True)

        gate_row = ttk.Frame(mic_card, style="Card.TFrame")
        gate_row.pack(fill="x", pady=(2, 0))
        self.gate_lbl = ttk.Label(gate_row, text="Noise Gate: Tắt", width=15, style="Card.TLabel")
        self.gate_lbl.pack(side="left")
        ttk.Scale(gate_row, from_=-60, to=-20, variable=self._gate_db_var, command=self._on_gate_change).pack(side="right", fill="x", expand=True)

        # Card 3: Remote Control iPhone XS Max
        ctrl_card = ttk.Frame(right, style="Card.TFrame", padding=(8, 6))
        ctrl_card.pack(fill="x")
        ttk.Label(ctrl_card, text="3. Điều khiển iPhone XS Max từ xa", style="Title.TLabel").pack(anchor="w")

        # Camera lens row
        r1 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r1.pack(fill="x", pady=(4, 2))
        ttk.Button(r1, text="Cam Trước", command=lambda: self._cmd_camera("front")).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r1, text="Sau 1x", command=lambda: self._cmd_camera("back_wide")).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r1, text="Sau 2x", command=lambda: self._cmd_camera("back_tele")).pack(side="left", expand=True, fill="x", padx=1)

        # Resolution/FPS row
        r2 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r2.pack(fill="x", pady=2)
        ttk.Button(r2, text="720p 30", width=8, command=lambda: self._cmd_resolution("720p", 30)).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r2, text="720p 60", width=8, command=lambda: self._cmd_resolution("720p", 60)).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r2, text="1080p 30", width=8, command=lambda: self._cmd_resolution("1080p", 30)).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r2, text="1080p 60", width=8, command=lambda: self._cmd_resolution("1080p", 60)).pack(side="left", expand=True, fill="x", padx=1)

        # Orientation row
        r3 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r3.pack(fill="x", pady=2)
        ttk.Button(r3, text="Sạc Phải", command=lambda: self._cmd_orientation("landscape_right_port")).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r3, text="Sạc Trái", command=lambda: self._cmd_orientation("landscape_left_port")).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r3, text="Quay Dọc", command=lambda: self._cmd_orientation("portrait")).pack(side="left", expand=True, fill="x", padx=1)

        # Bitrate slider
        br_row = ttk.Frame(ctrl_card, style="Card.TFrame")
        br_row.pack(fill="x", pady=(4, 1))
        self.bitrate_lbl = ttk.Label(br_row, text="Bitrate: 6.0 Mbps", width=15, style="Card.TLabel")
        self.bitrate_lbl.pack(side="left")
        ttk.Scale(br_row, from_=2.0, to=12.0, variable=self._bitrate_var, command=self._on_bitrate_change).pack(side="right", fill="x", expand=True)

        # iPhone Mic Gain slider
        ig_row = ttk.Frame(ctrl_card, style="Card.TFrame")
        ig_row.pack(fill="x", pady=1)
        self.igain_lbl = ttk.Label(ig_row, text="Mic iPhone: +6 dB", width=15, style="Card.TLabel")
        self.igain_lbl.pack(side="left")
        ttk.Scale(ig_row, from_=-12.0, to=24.0, variable=self._iphone_gain_var, command=self._on_iphone_gain_change).pack(side="right", fill="x", expand=True)

        # Quick utility toggles
        r4 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r4.pack(fill="x", pady=(4, 2))
        ttk.Button(r4, text="Mic Dưới", width=8, command=lambda: self._cmd_mic("bottom")).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r4, text="Mic Sau", width=8, command=lambda: self._cmd_mic("back")).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r4, text="Lật gương", width=9, command=self._toggle_mirror).pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r4, text="Khóa AF/AE", width=9, command=self._toggle_af_ae).pack(side="left", expand=True, fill="x", padx=1)

        r5 = ttk.Frame(ctrl_card, style="Card.TFrame")
        r5.pack(fill="x", pady=2)
        ttk.Button(r5, text="Tắt/Bật Mic", command=self._toggle_mute).pack(side="left", expand=True, fill="x", padx=1)
        self.mic_only_btn = ttk.Button(
            r5,
            text="Đang: Chỉ Mic" if self._mic_only else "Chỉ Mic (Tắt Cam)",
            command=self._toggle_mic_only,
        )
        self.mic_only_btn.pack(side="left", expand=True, fill="x", padx=1)
        ttk.Button(r5, text="Tắt OLED", command=self._toggle_blackout).pack(side="left", expand=True, fill="x", padx=1)

        ttk.Checkbutton(
            ctrl_card,
            text="Tự áp dụng cài đặt đã lưu lên iPhone khi kết nối",
            variable=self._auto_apply_var,
            command=self._schedule_save_settings,
        ).pack(anchor="w", pady=(3, 0))

        self.iphone_mic_lbl = ttk.Label(ctrl_card, text="Mic iPhone: (chờ kết nối)", style="Card.TLabel", wraplength=316)
        self.iphone_mic_lbl.pack(anchor="w", pady=(3, 0))

    def _center_preview_placeholder(self, event) -> None:
        if self._photo_image is None and self.preview_canvas.find_withtag(self.preview_text_id):
            self.preview_canvas.coords(self.preview_text_id, event.width // 2, event.height // 2)

    # ---- Handlers ----

    def _set_conn_mode(self, mode: str) -> None:
        self._conn_mode.set(mode)
        self._schedule_save_settings()

    def _on_mode_change(self) -> None:
        self._schedule_save_settings()

    def _on_scan_usb_clicked(self) -> None:
        self._set_conn_mode("usb")
        self._scan_usb_devices(silent=False)

    def _cmd_camera(self, lens: str) -> None:
        self._iphone_camera = lens
        self._mirrored = (lens == "front")
        self.session.send_control("switch_camera", string_value=lens)
        self._schedule_save_settings()

    def _cmd_resolution(self, res: str, fps: int) -> None:
        self._iphone_resolution = res
        self._iphone_fps = fps
        self.session.send_control("set_resolution", string_value=res, int_value=fps)
        self._schedule_save_settings()

    def _cmd_orientation(self, ori: str) -> None:
        self._iphone_orientation = ori
        self.session.send_control("set_orientation", string_value=ori)
        self._schedule_save_settings()

    def _cmd_mic(self, which: str) -> None:
        self._iphone_mic = which
        action = "lock_back_mic" if which == "back" else "lock_bottom_mic"
        self.session.send_control(action)
        self._schedule_save_settings()

    def _apply_saved_iphone_settings(self) -> None:
        if not self.session.is_connected or not self._auto_apply_var.get():
            return
        self.session.send_control("set_mic_only", bool_value=self._mic_only)
        self.session.send_control("set_gain", float_value=float(round(self._iphone_gain_var.get())))
        self.session.send_control("lock_back_mic" if self._iphone_mic == "back" else "lock_bottom_mic")
        if not self._mic_only:
            self.session.send_control("switch_camera", string_value=self._iphone_camera)
            self.session.send_control("set_resolution", string_value=self._iphone_resolution, int_value=self._iphone_fps)
            self.session.send_control("set_orientation", string_value=self._iphone_orientation)
            mbps = round(self._bitrate_var.get() * 2) / 2.0
            self.session.send_control("set_bitrate", float_value=mbps)
            self.session.send_control("set_mirror", bool_value=self._mirrored)
            self.session.send_control("set_af_ae_lock", bool_value=self._af_ae_locked)
            self.session.send_control("request_keyframe")

    @staticmethod
    def _get_pc_lan_ip() -> str:
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect(("8.8.8.8", 80))
            ip = s.getsockname()[0]
            s.close()
            return ip
        except OSError:
            return "không rõ"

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

    def _refresh_audio_devices(self, restore_saved: bool = False) -> None:
        prev_key = None
        if restore_saved:
            prev_key = self._settings.get("audio_device_key")
        else:
            sel = self.audio_combo.current()
            if sel > 0 and sel - 1 < len(self._audio_devices):
                d = self._audio_devices[sel - 1]
                prev_key = f"{d.name}|{d.hostapi_name}"

        self._audio_devices = list_output_devices()
        labels = ["(Tắt xuất âm thanh PC)"] + [d.display_label for d in self._audio_devices]
        self.audio_combo["values"] = labels

        target_idx: Optional[int] = None
        if prev_key == "":
            target_idx = 0
        elif isinstance(prev_key, str) and prev_key:
            for i, d in enumerate(self._audio_devices):
                if f"{d.name}|{d.hostapi_name}" == prev_key:
                    target_idx = i + 1
                    break
            if target_idx is None:
                # Fallback match by device name ignoring hostapi suffix
                want_name = prev_key.split("|", 1)[0]
                for i, d in enumerate(self._audio_devices):
                    if d.name == want_name:
                        target_idx = i + 1
                        break

        if target_idx is None:
            # First run or saved device disconnected -> auto-select VB-Cable Input if installed
            vb_idx = next((i + 1 for i, d in enumerate(self._audio_devices) if d.is_vbcable), None)
            target_idx = vb_idx if vb_idx is not None else 0

        self.audio_combo.current(target_idx)
        self._on_audio_device_selected(save=not restore_saved)

    def _on_audio_device_selected(self, save: bool = True) -> None:
        sel = self.audio_combo.current()
        if sel <= 0 or sel - 1 >= len(self._audio_devices):
            self.audio_bridge.stop()
            if save:
                self._schedule_save_settings()
            return
        dev = self._audio_devices[sel - 1]
        ok = self.audio_bridge.start(dev.index)
        if not ok and self.audio_bridge.last_error:
            messagebox.showerror("Lỗi thiết bị âm thanh", self.audio_bridge.last_error)
        if save:
            self._schedule_save_settings()

    def _apply_vcam_mode(self) -> None:
        self.session.set_vcam_mode(self._vcam_mode_var.get())
        self._schedule_save_settings()

    def _copy_obs_url(self) -> None:
        url = f"http://127.0.0.1:{MJPEG_PORT}/"
        self.root.clipboard_clear()
        self.root.clipboard_append(url)
        self.vcam_status_lbl.config(text=f"Đã copy {url}")

    def _on_pc_gain(self, _val) -> None:
        db = round(self._pc_gain_var.get())
        self.pc_gain_lbl.config(text=f"PC Gain: {db:+d} dB")
        self.audio_bridge.set_gain_db(db)
        self._schedule_save_settings()

    def _on_gate_change(self, _val) -> None:
        db = round(self._gate_db_var.get())
        self.gate_lbl.config(text="Noise Gate: Tắt" if db <= -59 else f"Noise Gate: {db} dB")
        self.audio_bridge.set_noise_gate_db(db)
        self._schedule_save_settings()

    def _on_bitrate_change(self, _val) -> None:
        mbps = round(self._bitrate_var.get() * 2) / 2.0
        self.bitrate_lbl.config(text=f"Bitrate: {mbps:.1f} Mbps")
        self.session.send_control("set_bitrate", float_value=mbps)
        self._schedule_save_settings()

    def _on_iphone_gain_change(self, _val) -> None:
        db = round(self._iphone_gain_var.get())
        self.igain_lbl.config(text=f"Mic iPhone: {db:+d} dB")
        self.session.send_control("set_gain", float_value=float(db))
        self._schedule_save_settings()

    def _toggle_mirror(self) -> None:
        self._mirrored = not self._mirrored
        self.session.send_control("set_mirror", bool_value=self._mirrored)
        self._schedule_save_settings()

    def _toggle_af_ae(self) -> None:
        self._af_ae_locked = not self._af_ae_locked
        self.session.send_control("set_af_ae_lock", bool_value=self._af_ae_locked)
        self._schedule_save_settings()

    def _toggle_mute(self) -> None:
        self._mic_muted = not self._mic_muted
        self.session.send_control("set_mute", bool_value=self._mic_muted)

    def _toggle_mic_only(self) -> None:
        self._mic_only = not self._mic_only
        self.mic_only_btn.config(text="Đang: Chỉ Mic" if self._mic_only else "Chỉ Mic (Tắt Cam)")
        self._applying_saved_until = time.monotonic() + 1.2
        self.session.send_control("set_mic_only", bool_value=self._mic_only)
        self._schedule_save_settings()

    def _toggle_blackout(self) -> None:
        self._blackout = not self._blackout
        self.session.send_control("set_blackout", bool_value=self._blackout)

    def _toggle_connect(self) -> None:
        if getattr(self, "_connecting", False):
            return
        if self.session.is_connected:
            self.session.disconnect()
            return

        self._apply_vcam_mode()
        mode = self._conn_mode.get()
        # Smart fallback: if USB mode is selected with no USB device, but user typed a Wi-Fi IP, use Wi-Fi!
        typed_wifi = self._wifi_ip_var.get().strip()
        if mode == "usb" and not self._usb_devices and typed_wifi:
            mode = "wifi"
            self._conn_mode.set("wifi")

        if mode == "usb":
            if not self._usb_devices:
                self._scan_usb_devices(silent=False)
            if not self._usb_devices:
                return
            idx = max(0, self.usb_combo.current())
            if idx >= len(self._usb_devices):
                idx = 0
            dev = self._usb_devices[idx]
            self._start_async_connect("usb", dev.device_id, f"USB #{dev.device_id}")
        else:
            raw = typed_wifi
            if not raw:
                messagebox.showwarning(
                    "Thiếu IP Wi-Fi",
                    "Hãy nhập IP Wi-Fi hiển thị ở góc trên trái màn hình iPhone (ví dụ: 192.168.1.15).",
                )
                return
            try:
                if "—" in raw:
                    raw = raw.split("—")[-1].strip()
                raw = raw.replace("http://", "").replace("https://", "").strip().strip("/")
                host = raw
                port = TCP_PORT
                if ":" in raw:
                    host_part, port_part = raw.rsplit(":", 1)
                    host = host_part.strip()
                    port_part = port_part.strip()
                    port = int(port_part) if port_part else TCP_PORT
                if not host:
                    raise ValueError("Địa chỉ IP trống")
            except ValueError:
                messagebox.showerror(
                    "Sai định dạng IP",
                    f"Địa chỉ '{typed_wifi}' không hợp lệ.\nChỉ cần nhập IP (ví dụ: 192.168.1.15 hoặc 192.168.1.15:45888).",
                )
                return

            self._start_async_connect("wifi", (host, port), f"{host}:{port}")

    def _start_async_connect(self, mode: str, target, target_label: str) -> None:
        self._connecting = True
        self.connect_btn.config(text="Đang nối...", bg="#d97706", state="disabled")
        self.conn_status_lbl.config(text=f"● Đang kết nối {target_label}...", foreground="#fbbf24")
        self.root.update_idletasks()

        def worker() -> None:
            err_msg: Optional[str] = None
            try:
                if mode == "usb":
                    self.session.connect_over_usb(int(target))
                else:
                    host, port = target
                    self.session.connect_over_wifi(host, port)
            except Exception as exc:
                err_msg = str(exc)

            def finish() -> None:
                self._connecting = False
                self.connect_btn.config(state="normal")
                if err_msg is not None:
                    self._apply_conn_ui(False, "Kết nối thất bại")
                    pc_ip = self._get_pc_lan_ip()
                    hint = ""
                    if mode == "wifi":
                        hint = (
                            f"\n\nKiểm tra nhanh:\n"
                            f"1. IP máy tính hiện tại: {pc_ip} (iPhone phải cùng dải mạng Wi-Fi, ví dụ cùng 192.168.1.x).\n"
                            f"2. Trên iPhone: mở Cài đặt → Quyền riêng tư & Bảo mật → Mạng cục bộ → bật ON cho BottomMicCam.\n"
                            f"3. Đảm bảo app BottomMicCam đang mở sáng màn hình trên iPhone và báo 'TCP OK'."
                        )
                    messagebox.showerror("Không kết nối được", err_msg + hint)

            self.root.after(0, finish)

        threading.Thread(target=worker, daemon=True).start()

    def _on_conn_change_bg(self, connected: bool, label: str) -> None:
        self.root.after(0, lambda: self._apply_conn_ui(connected, label))

    def _apply_conn_ui(self, connected: bool, label: str) -> None:
        if connected:
            self.connect_btn.config(text="Ngắt kết nối", bg="#dc2626", activebackground="#b91c1c")
            self.conn_status_lbl.config(text=f"● Đã kết nối: {label}", foreground="#4ade80")
            self._schedule_save_settings()
            # Push saved iPhone presets shortly after connection stabilizes
            if self._auto_apply_var.get():
                self._applying_saved_until = time.monotonic() + 1.5
                self.root.after(250, self._apply_saved_iphone_settings)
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

        # 2. Draw latest preview frame (or clean Audio-Only screen when Camera is OFF)
        rgb = self.session.pop_preview_rgb()
        if self.session.is_connected and self._mic_only:
            if not self._showing_mic_only_canvas:
                self._showing_mic_only_canvas = True
                self._photo_image = None
                cw = max(320, self.preview_canvas.winfo_width())
                ch = max(180, self.preview_canvas.winfo_height())
                self.preview_canvas.delete("all")
                self.preview_canvas.create_text(
                    cw // 2,
                    ch // 2,
                    text=(
                        "🎙️ CHẾ ĐỘ CHỈ MICRO CHƠI GAME\n\n"
                        "Camera iPhone đã tắt hoàn toàn (tiêu tốn <1% CPU)\n"
                        "Bạn có thể bấm nút nguồn KHÓA TẮT MÀN HÌNH iPhone\n"
                        "Micro vẫn chạy ngầm liên tục cho Discord & Game!"
                    ),
                    fill="#4ade80",
                    font=("Segoe UI", 12, "bold"),
                    justify="center",
                )
        elif rgb is not None:
            self._showing_mic_only_canvas = False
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
            if time.monotonic() >= self._applying_saved_until:
                self._mirrored = bool(st.get("mirrored", self._mirrored))
                self._af_ae_locked = bool(st.get("afAeLocked", self._af_ae_locked))
                if "micOnly" in st:
                    new_mic_only = bool(st["micOnly"])
                    if new_mic_only != self._mic_only:
                        self._mic_only = new_mic_only
                        self.mic_only_btn.config(text="Đang: Chỉ Mic" if self._mic_only else "Chỉ Mic (Tắt Cam)")
            self._mic_muted = bool(st.get("micMuted", self._mic_muted))
            self._blackout = bool(st.get("blackout", self._blackout))
            if self._mic_only:
                self.tele_lbl.config(
                    text=(
                        f"Chỉ Mic (Cam Tắt) • Audio 48kHz ({st.get('actualBitrateMbps', 0):.2f} Mbps) | "
                        f"Pin: {st.get('batteryPercent', 0)}% | Nhiệt: {st.get('thermalState', '-')}"
                    )
                )
            else:
                self.tele_lbl.config(
                    text=(
                        f"Video: {self.session.video_width}x{self.session.video_height} "
                        f"{self.session.decoded_fps:.0f}fps ({st.get('actualBitrateMbps', 0):.1f} Mbps) | "
                        f"Pin: {st.get('batteryPercent', 0)}% | Nhiệt: {st.get('thermalState', '-')}"
                    )
                )
            mic_ori = str(st.get("micActiveOrientation", "-"))
            mic_name = st.get("micActiveName", "-")
            mic_loc = st.get("micActiveLocation", "-")
            if "Bottom" in mic_ori:
                ok_tag, fg_col = "✓ MIC DƯỚI", "#4ade80"
            elif "Back" in mic_ori:
                ok_tag, fg_col = "✓ MIC SAU", "#4ade80"
            else:
                ok_tag, fg_col = "⚠ KIỂM TRA MIC", "#fbbf24"
            self.iphone_mic_lbl.config(
                text=f"Mic iPhone: {mic_name} ({mic_ori} / {mic_loc}) — {ok_tag}",
                foreground=fg_col,
            )
        self.vcam_status_lbl.config(text=self.session.vcam_status)

        self.root.after(33, self._ui_tick)

    def _on_close(self) -> None:
        self._flush_save_settings()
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
