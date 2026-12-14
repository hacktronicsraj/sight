"""LFM3-VL sidecar: keeps the model warm behind a localhost-only HTTP API.

    uv run python server.py            # 127.0.0.1:7879

POST /describe {image, question, max_tokens?, thinking?}
POST /point    {image, target}
POST /boxes    {image, target}
GET  /health

`image` is an absolute path to a local file (sightd writes captures/crops to disk).
All coordinates returned are pixels of that image.
"""
from __future__ import annotations

import os
import threading
from dataclasses import asdict

import uvicorn
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel

from vlm import MODEL_ID, VLM

app = FastAPI(title="sight-vlm")
_vlm: VLM | None = None
_lock = threading.Lock()  # MLX generation is not re-entrant; serialize requests.


def vlm() -> VLM:
    global _vlm
    if _vlm is None:
        _vlm = VLM()
    return _vlm


class Describe(BaseModel):
    image: str
    question: str
    max_tokens: int = 400
    thinking: bool = False


class Target(BaseModel):
    image: str
    target: str


def _check(path: str) -> str:
    if not os.path.isabs(path) or not os.path.isfile(path):
        raise HTTPException(400, f"image must be an existing absolute path: {path}")
    return path


@app.get("/health")
def health():
    return {"ok": True, "model": MODEL_ID, "loaded": _vlm is not None}


@app.post("/describe")
def describe(req: Describe):
    with _lock:
        return asdict(vlm().describe(_check(req.image), req.question, req.max_tokens, req.thinking))


@app.post("/point")
def point(req: Target):
    with _lock:
        return asdict(vlm().point(_check(req.image), req.target))


@app.post("/boxes")
def boxes(req: Target):
    with _lock:
        return asdict(vlm().boxes(_check(req.image), req.target))


if __name__ == "__main__":
    vlm()  # load before accepting requests
    uvicorn.run(app, host="127.0.0.1", port=int(os.environ.get("SIGHT_VLM_PORT", 7879)),
                log_level="warning")
