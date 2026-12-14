"""Zero-driver local HTTP MJPEG server for OBS Studio Browser Source / Media Source.

Serves:
  http://127.0.0.1:45890/      -> Full-bleed black HTML viewer (ideal for OBS Browser Source)
  http://127.0.0.1:45890/video -> Multipart MJPEG stream
"""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import threading
import time
from typing import Optional

MJPEG_PORT = 45890

_HTML_PAGE = b"""<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>BottomMicCam</title>
<style>
  html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #000; overflow: hidden; }
  img { width: 100%; height: 100%; object-fit: contain; display: block; }
</style>
</head>
<body><img src="/video" alt="BottomMicCam"></body>
</html>"""


class LocalMJPEGServer:
    def __init__(self, port: int = MJPEG_PORT) -> None:
        self.port = port
        self._cond = threading.Condition()
        self._latest_jpeg: Optional[bytes] = None
        self._frame_seq: int = 0
        self._client_count: int = 0
        self._server: Optional[ThreadingHTTPServer] = None
        self._thread: Optional[threading.Thread] = None
        self._stopped = False

    @property
    def has_clients(self) -> bool:
        return self._client_count > 0

    def start(self) -> bool:
        parent = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args) -> None:
                return  # silence console spam

            def do_GET(self) -> None:
                if self.path in ("/", "/index.html"):
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(_HTML_PAGE)))
                    self.end_headers()
                    self.wfile.write(_HTML_PAGE)
                    return

                if self.path.startswith("/video"):
                    self.send_response(200)
                    self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
                    self.send_header("Pragma", "no-cache")
                    self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
                    self.end_headers()

                    with parent._cond:
                        parent._client_count += 1
                    last_seq = -1
                    try:
                        while not parent._stopped:
                            with parent._cond:
                                if parent._frame_seq == last_seq:
                                    parent._cond.wait(timeout=0.5)
                                jpeg = parent._latest_jpeg
                                seq = parent._frame_seq
                            if jpeg is None or seq == last_seq:
                                continue
                            last_seq = seq
                            header = (
                                b"--frame\r\n"
                                b"Content-Type: image/jpeg\r\n"
                                + f"Content-Length: {len(jpeg)}\r\n\r\n".encode("ascii")
                            )
                            self.wfile.write(header)
                            self.wfile.write(jpeg)
                            self.wfile.write(b"\r\n")
                            self.wfile.flush()
                    except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
                        pass
                    finally:
                        with parent._cond:
                            parent._client_count = max(0, parent._client_count - 1)
                    return

                self.send_error(404)

        try:
            self._stopped = False
            self._server = ThreadingHTTPServer(("127.0.0.1", self.port), Handler)
            self._server.daemon_threads = True
            self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
            self._thread.start()
            return True
        except OSError:
            self._server = None
            return False

    def push_jpeg(self, jpeg_bytes: bytes) -> None:
        with self._cond:
            self._latest_jpeg = jpeg_bytes
            self._frame_seq += 1
            self._cond.notify_all()

    def stop(self) -> None:
        self._stopped = True
        with self._cond:
            self._cond.notify_all()
        if self._server is not None:
            try:
                self._server.shutdown()
                self._server.server_close()
            except Exception:
                pass
            self._server = None
