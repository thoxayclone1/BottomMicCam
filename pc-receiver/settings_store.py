"""Atomic JSON settings persistence for BottomMicCam PC Receiver."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any, Dict

SETTINGS_PATH = Path(__file__).resolve().parent / "settings.json"

DEFAULT_SETTINGS: Dict[str, Any] = {
    "conn_mode": "usb",
    "wifi_ip": "",
    "vcam_mode": "unity",
    "audio_device_key": None,  # None = auto-pick VB-Cable on first run; "" = explicitly muted/off
    "pc_gain_db": 0,
    "noise_gate_db": -60,
    "auto_apply_iphone": True,
    "iphone_camera": "back_wide",
    "iphone_resolution": "1080p",
    "iphone_fps": 30,
    "iphone_orientation": "landscape_right_port",
    "iphone_bitrate_mbps": 6.0,
    "iphone_gain_db": 6,
    "iphone_mic": "bottom",
    "iphone_mic_only": False,
    "iphone_mirrored": False,
    "iphone_af_ae_locked": False,
    "window_geometry": "",
}


def load_settings(path: Path = SETTINGS_PATH) -> Dict[str, Any]:
    """Load saved settings merged with defaults; safely recovers if file is missing or corrupt."""
    merged = dict(DEFAULT_SETTINGS)
    if not path.exists():
        return merged
    try:
        with path.open("r", encoding="utf-8") as fh:
            raw = json.load(fh)
        if isinstance(raw, dict):
            for key, default_val in DEFAULT_SETTINGS.items():
                if key in raw:
                    val = raw[key]
                    if default_val is None or isinstance(val, type(default_val)):
                        merged[key] = val
                    elif isinstance(default_val, float) and isinstance(val, (int, float)):
                        merged[key] = float(val)
                    elif isinstance(default_val, int) and not isinstance(default_val, bool) and isinstance(val, (int, float)):
                        merged[key] = int(round(val))
    except Exception:
        pass
    return merged


def save_settings(settings: Dict[str, Any], path: Path = SETTINGS_PATH) -> bool:
    """Write settings atomically to JSON so crashes never leave a corrupted file."""
    tmp_path = path.with_suffix(".json.tmp")
    try:
        payload = {k: settings.get(k, v) for k, v in DEFAULT_SETTINGS.items()}
        with tmp_path.open("w", encoding="utf-8") as fh:
            json.dump(payload, fh, ensure_ascii=False, indent=2)
        os.replace(tmp_path, path)
        return True
    except Exception:
        try:
            if tmp_path.exists():
                tmp_path.unlink()
        except OSError:
            pass
        return False
