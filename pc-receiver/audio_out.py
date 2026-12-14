"""Real-time low-latency Windows audio bridge (routes iPhone Bottom Mic PCM to VB-Cable).

Takes 48 kHz Mono Int16 PCM from BottomMicCam iOS, applies optional PC-side gain
and smooth noise gate, duplicates mono cleanly to stereo (L+R) so VB-Cable / Discord /
OBS always receive centered dual-channel audio, and keeps latency locked under ~50 ms.
"""

from __future__ import annotations

import math
import threading
from dataclasses import dataclass
from typing import List, Optional, Tuple

import numpy as np
import sounddevice as sd

from protocol import AUDIO_SAMPLE_RATE


@dataclass
class AudioOutputDevice:
    index: int
    name: str
    hostapi_name: str
    max_output_channels: int
    is_vbcable: bool

    @property
    def display_label(self) -> str:
        prefix = "★ " if self.is_vbcable else ""
        return f"{prefix}[{self.index}] {self.name} ({self.hostapi_name})"


def list_output_devices() -> List[AudioOutputDevice]:
    """List Windows playback devices, sorting VB-Cable Input to the very top."""
    hostapis = sd.query_hostapis()
    devices = sd.query_devices()
    results: List[AudioOutputDevice] = []

    for idx, dev in enumerate(devices):
        max_out = int(dev.get("max_output_channels", 0))
        if max_out <= 0:
            continue
        api_idx = int(dev.get("hostapi", 0))
        api_name = str(hostapis[api_idx].get("name", "")) if api_idx < len(hostapis) else ""
        # Prefer WASAPI and DirectSound/MME cleanly, skip WDM-KS (often exclusive-locked)
        if "WDM-KS" in api_name:
            continue
        name = str(dev.get("name", f"Device {idx}"))
        is_vb = ("cable input" in name.lower()) or ("vb-audio" in name.lower())
        results.append(
            AudioOutputDevice(
                index=idx,
                name=name,
                hostapi_name=api_name,
                max_output_channels=max_out,
                is_vbcable=is_vb,
            )
        )

    # Sort: VB-Cable WASAPI first, then other VB-Cable, then WASAPI, then rest
    def sort_key(d: AudioOutputDevice) -> Tuple[int, int, int]:
        wasapi = 0 if "WASAPI" in d.hostapi_name else 1
        return (0 if d.is_vbcable else 1, wasapi, d.index)

    results.sort(key=sort_key)
    return results


class VirtualMicAudioBridge:
    """Thread-safe adaptive jitter buffer -> sounddevice OutputStream."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._buffer = bytearray()
        # Smooth jitter cushion: prebuffer 40 ms before playback, trim back to 60 ms if > 180 ms
        self._prefill_bytes = int(AUDIO_SAMPLE_RATE * 0.040) * 2
        self._target_trim_bytes = int(AUDIO_SAMPLE_RATE * 0.060) * 2
        self._max_buffer_bytes = int(AUDIO_SAMPLE_RATE * 0.180) * 2
        self._primed: bool = False

        self._stream: Optional[sd.OutputStream] = None
        self._device_index: Optional[int] = None
        self._channels: int = 2

        self._gain_linear: float = 1.0
        self._muted: bool = False
        self._gate_threshold_db: float = -60.0  # -60 dB = effectively off
        self._gate_gain: float = 1.0

        self.rms_db: float = -90.0
        self.peak_db: float = -90.0
        self.last_error: Optional[str] = None
        self.underrun_count: int = 0

    def set_gain_db(self, db: float) -> None:
        clamped = max(-18.0, min(24.0, float(db)))
        self._gain_linear = 10.0 ** (clamped / 20.0)

    def set_muted(self, muted: bool) -> None:
        self._muted = bool(muted)

    def set_noise_gate_db(self, threshold_db: float) -> None:
        self._gate_threshold_db = float(threshold_db)

    def start(self, device_index: Optional[int]) -> bool:
        self.stop()
        self.last_error = None
        if device_index is None:
            return False

        try:
            dev_info = sd.query_devices(device_index)
            max_ch = int(dev_info.get("max_output_channels", 2))
            self._channels = 2 if max_ch >= 2 else 1
            self._device_index = device_index

            self._stream = sd.OutputStream(
                device=device_index,
                samplerate=AUDIO_SAMPLE_RATE,
                channels=self._channels,
                dtype="float32",
                blocksize=960,  # 20 ms callbacks matching iPhone 20 ms PCM chunks (smooth under GIL)
                latency=0.04,
                callback=self._audio_callback,
            )
            self._stream.start()
            return True
        except Exception as exc:
            self.last_error = f"Không mở được thiết bị âm thanh #{device_index}: {exc}"
            self._stream = None
            return False

    def stop(self) -> None:
        if self._stream is not None:
            try:
                self._stream.stop()
                self._stream.close()
            except Exception:
                pass
            self._stream = None
        with self._lock:
            self._buffer.clear()
            self._primed = False

    def push_pcm_int16(self, pcm_bytes: bytes) -> None:
        if not pcm_bytes:
            return
        with self._lock:
            self._buffer.extend(pcm_bytes)
            if len(self._buffer) > self._max_buffer_bytes:
                # Trim oldest audio so latency stays tight during network spikes
                excess = len(self._buffer) - self._target_trim_bytes
                excess -= excess % 2  # keep Int16 alignment
                del self._buffer[:excess]

    def _audio_callback(self, outdata: np.ndarray, frames: int, _time_info, _status) -> None:
        needed_bytes = frames * 2
        with self._lock:
            available = len(self._buffer)
            if not self._primed:
                if available < max(needed_bytes, self._prefill_bytes):
                    outdata.fill(0.0)
                    self.rms_db = -90.0
                    self.peak_db = -90.0
                    return
                self._primed = True

            if available >= needed_bytes:
                raw = bytes(self._buffer[:needed_bytes])
                del self._buffer[:needed_bytes]
            elif available > 0:
                raw = bytes(self._buffer)
                self._buffer.clear()
                self._primed = False
                self.underrun_count += 1
            else:
                raw = b""
                self._primed = False
                self.underrun_count += 1

        if not raw:
            outdata.fill(0.0)
            self.rms_db = -90.0
            self.peak_db = -90.0
            return

        samples = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
        if len(samples) < frames:
            # Smooth short fade-out at end of partial buffer to avoid audible click
            fade = min(32, len(samples))
            if fade > 1:
                samples[-fade:] *= np.linspace(1.0, 0.0, fade, dtype=np.float32)
            padded = np.zeros(frames, dtype=np.float32)
            padded[: len(samples)] = samples
            samples = padded

        if self._muted:
            outdata.fill(0.0)
            self.rms_db = -90.0
            self.peak_db = -90.0
            return

        samples *= self._gain_linear

        # Compute RMS / peak for VU meter & noise gate
        rms = float(np.sqrt(np.mean(samples * samples)))
        peak = float(np.max(np.abs(samples)))
        rms_db = 20.0 * math.log10(rms) if rms > 1e-5 else -90.0
        peak_db = 20.0 * math.log10(peak) if peak > 1e-5 else -90.0

        # Simple smooth noise gate (only active when threshold > -59 dB)
        if self._gate_threshold_db > -59.0:
            target_gate = 1.0 if rms_db >= self._gate_threshold_db else 0.0
            alpha = 0.35 if target_gate > self._gate_gain else 0.08
            self._gate_gain += (target_gate - self._gate_gain) * alpha
            samples *= self._gate_gain

        np.clip(samples, -1.0, 1.0, out=samples)
        self.rms_db = max(-90.0, rms_db)
        self.peak_db = max(-90.0, peak_db)

        if self._channels == 2:
            outdata[:, 0] = samples
            outdata[:, 1] = samples
        else:
            outdata[:, 0] = samples
