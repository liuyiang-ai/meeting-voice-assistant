"""Run the bundled Qwen adapter on loopback for the lifetime of its owning App."""
import base64
import binascii
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import sys
import threading

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

import numpy as np
from mlx_qwen3_asr import Session

MAX_SAMPLES = 10 * 16_000
MAX_BODY = 880_000


def main():
    model, ready, token = sys.argv[1:]
    # The App keeps stdin open. A force quit closes the writer even during inference.
    def wait_for_owner():
        sys.stdin.buffer.read(1)
        os._exit(0)

    threading.Thread(target=wait_for_owner, daemon=True).start()
    session = Session(model=model)
    streaming = [None]

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            return

        def reply(self, status, value):
            encoded = json.dumps(value, ensure_ascii=False).encode("utf-8")
            try:
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)
            except (BrokenPipeError, ConnectionResetError, TimeoutError):
                pass

        def do_POST(self):
            is_draft = self.path == "/" + token + "/draft"
            if self.path != "/" + token and not is_draft:
                self.reply(404, {"error": "not_found"})
                return
            self.connection.settimeout(5)
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= MAX_BODY:
                    raise ValueError("length")
                body = json.loads(self.rfile.read(length))
                if not isinstance(body, dict):
                    raise ValueError("request")
                pcm = base64.b64decode(body["pcm"], validate=True)
                if not 0 < len(pcm) <= MAX_SAMPLES * 4 or len(pcm) % 4:
                    raise ValueError("pcm")
                terms = body.get("terms", [])
                if not isinstance(terms, list) or len(terms) > 12 or any(
                    not isinstance(term, str) or len(term) > 80
                    for term in terms
                ):
                    raise ValueError("terms")
                samples = np.frombuffer(pcm, dtype="<f4")
                if not np.isfinite(samples).all():
                    raise ValueError("samples")
            except (ValueError, KeyError, TypeError, binascii.Error, TimeoutError):
                self.reply(400, {"error": "invalid_audio_or_context"})
                return

            if is_draft:
                try:
                    window_start = body["window_start"]
                    sample_offset = body["sample_offset"]
                    if any(isinstance(value, bool) or not isinstance(value, int)
                           or value < 0 or value > 2**63 - 1
                           for value in (window_start, sample_offset)):
                        raise ValueError("window")
                    active = streaming[0]
                    if active is None or active["window_start"] != window_start:
                        if sample_offset != window_start:
                            streaming[0] = None
                            raise ValueError("offset")
                        active = {
                            "window_start": window_start,
                            "samples": 0,
                            "state": session.init_streaming(
                                context=" ".join(term for term in terms if term.isprintable()),
                                chunk_size_sec=2.0,
                            ),
                        }
                        streaming[0] = active
                    if sample_offset != window_start + active["samples"]:
                        streaming[0] = None
                        self.reply(409, {"error": "noncontiguous_audio"})
                        return
                    if active["samples"] + len(samples) > MAX_SAMPLES:
                        streaming[0] = None
                        self.reply(400, {"error": "invalid_audio_or_context"})
                        return
                except (ValueError, KeyError, TypeError):
                    self.reply(400, {"error": "invalid_audio_or_context"})
                    return
                except Exception:
                    streaming[0] = None
                    self.reply(500, {"error": "inference_failed"})
                    return
                try:
                    active["state"] = session.feed_audio(
                        samples.astype(np.float32, copy=False), active["state"]
                    )
                    active["samples"] += len(samples)
                    self.reply(200, {
                        "text": active["state"].text,
                        "stable_text": active["state"].stable_text,
                    })
                except Exception:
                    if streaming[0] is active:
                        streaming[0] = None
                    self.reply(500, {"error": "inference_failed"})
                return

            streaming[0] = None
            try:
                result = session.transcribe(samples, context=" ".join(term for term in terms if term.isprintable()))
                self.reply(200, {"text": result.text, "language": result.language or ""})
            except Exception:
                self.reply(500, {"error": "inference_failed"})

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        temporary = Path(ready).with_suffix(".tmp")
        temporary.write_text(str(server.server_port), encoding="ascii")
        temporary.replace(ready)
        server.serve_forever()


if __name__ == "__main__":
    main()
