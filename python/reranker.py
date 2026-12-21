#!/usr/bin/env python3
"""HTTP microservice for BGE Reranker v2 M3.

Endpoints:
  GET  /health  -> {"status": "ok"}
  POST /rerank  -> {"query": "...", "passages": ["...", ...]}
                   returns {"scores": [0.98, 0.01, ...]} (sigmoid probabilities)
"""

import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import torch
from transformers import AutoModelForSequenceClassification, AutoTokenizer

MODEL = os.environ.get("RERANKER_MODEL", "BAAI/bge-reranker-v2-m3")
HOST = os.environ.get("RERANKER_HOST", "127.0.0.1")
PORT = int(os.environ.get("RERANKER_PORT", "8001"))
MAX_LENGTH = int(os.environ.get("RERANK_MAX_LENGTH", "1024"))
BATCH_SIZE = int(os.environ.get("RERANK_BATCH_SIZE", "8"))
MAX_BODY_BYTES = 8 * 1024 * 1024


def log(message: str) -> None:
    print(f"[reranker] {message}", file=sys.stderr, flush=True)


log(f"loading model {MODEL}")
torch.set_num_threads(max(1, int(os.environ.get("OMP_NUM_THREADS", "4"))))
TOKENIZER = AutoTokenizer.from_pretrained(MODEL)
MODEL_INSTANCE = AutoModelForSequenceClassification.from_pretrained(MODEL)
MODEL_INSTANCE.eval()
log("model loaded")
SCORE_LOCK = threading.Lock()


def score_passages(query: str, passages: list[str]) -> list[float]:
    if not passages:
        return []
    scores: list[float] = []
    # ThreadingHTTPServer keeps /health responsive while a long rerank runs;
    # the lock serializes model inference between concurrent requests.
    with SCORE_LOCK, torch.inference_mode():
        for start in range(0, len(passages), BATCH_SIZE):
            batch = passages[start : start + BATCH_SIZE]
            pairs = [[query, passage] for passage in batch]
            encoded = TOKENIZER(
                pairs,
                padding=True,
                truncation=True,
                max_length=MAX_LENGTH,
                return_tensors="pt",
            )
            logits = MODEL_INSTANCE(**encoded).logits.view(-1)
            scores.extend(torch.sigmoid(logits.float()).tolist())
    return scores


class Handler(BaseHTTPRequestHandler):
    def _send_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802
        if self.path.split("?", 1)[0] == "/health":
            self._send_json(200, {"status": "ok"})
        else:
            self._send_json(404, {"error": "not found"})

    def do_POST(self) -> None:  # noqa: N802
        if self.path.split("?", 1)[0] != "/rerank":
            self._send_json(404, {"error": "not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length < 0 or length > MAX_BODY_BYTES:
                self._send_json(413, {"error": "request body is too large"})
                return
            data = json.loads(self.rfile.read(length) or b"{}")
            query = str(data.get("query", "")).strip()
            passages = [str(passage) for passage in data.get("passages", [])]
            if not query:
                self._send_json(400, {"error": "query is required"})
                return
            self._send_json(200, {"scores": score_passages(query, passages)})
        except Exception as exc:  # keep the service alive on bad requests
            log(f"request failed: {exc!r}")
            self._send_json(500, {"error": str(exc)})

    def log_message(self, fmt: str, *args) -> None:
        log(fmt % args)


def main() -> int:
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    log(f"listening on http://{HOST}:{PORT}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
