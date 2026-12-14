"""LFM3-VL-2B wrapper: one loaded model, typed calls for describe / point / boxes.

Coordinates from the model are normalized to 0-1000; we convert to pixels of the
image actually sent, so callers never see the normalized space.
"""
from __future__ import annotations

import json
import re
import time
from dataclasses import dataclass, field

from mlx_vlm import generate, load
from mlx_vlm.vision_cache import VisionFeatureCache
from mlx_vlm.prompt_utils import apply_chat_template
from PIL import Image

MODEL_ID = "LiquidAI/LFM3-VL-2B-MLX-4bit"
SAMPLING = dict(temperature=0.1, top_k=50, repetition_penalty=1.1)

BOX_SYSTEM = """When asked for bounding boxes for objects, return a valid JSON array.
Each array item must be an object with:
- bbox_2d: [xmin, ymin, xmax, ymax] normalized integer coordinates in [0, 1000]
- label: a concise label you choose for the predicted object or region
Return one item per visible matching object or region. Return [] if none are visible."""


@dataclass
class Result:
    text: str
    items: list = field(default_factory=list)
    prompt_tokens: int = 0
    gen_tokens: int = 0
    seconds: float = 0.0


class VLM:
    def __init__(self, model_id: str = MODEL_ID):
        self.model, self.processor = load(model_id)
        self.config = self.model.config
        self.cache = VisionFeatureCache(max_size=8)

    def _run(self, image: str, prompt: str, system: str | None, max_tokens: int,
             thinking: bool) -> Result:
        messages = ([{"role": "system", "content": system}] if system else []) + [
            {"role": "user", "content": prompt}]
        formatted = apply_chat_template(self.processor, self.config, messages,
                                        num_images=1, enable_thinking=thinking)
        t0 = time.perf_counter()
        out = generate(self.model, self.processor, formatted, image=[image],
                       max_tokens=max_tokens, vision_cache=self.cache, **SAMPLING)
        text = out.text
        if "</think>" in text:
            text = text.split("</think>", 1)[1]
        return Result(text=text.strip(), prompt_tokens=out.prompt_tokens,
                      gen_tokens=out.generation_tokens,
                      seconds=time.perf_counter() - t0)

    def describe(self, image: str, question: str, max_tokens: int = 400,
                 thinking: bool = False) -> Result:
        return self._run(image, question, None, max_tokens, thinking)

    def point(self, image: str, target: str, max_tokens: int = 200) -> Result:
        prompt = (f"Point to {target}. Answer in JSON as a list of points: "
                  '[{"point_2d": [x, y], "label": "<short label>"}, ...], '
                  "with x and y as integers normalized to 0-1000.")
        r = self._run(image, prompt, None, max_tokens, False)
        w, h = Image.open(image).size
        r.items = [{"label": p.get("label", ""),
                    "x": p["point_2d"][0] / 1000 * w,
                    "y": p["point_2d"][1] / 1000 * h}
                   for p in _json_list(r.text) if "point_2d" in p]
        return r

    def boxes(self, image: str, target: str, max_tokens: int = 600) -> Result:
        r = self._run(image, f"Provide bounding boxes for {target}.", BOX_SYSTEM,
                      max_tokens, False)
        w, h = Image.open(image).size
        r.items = [{"label": b.get("label", ""),
                    "x0": b["bbox_2d"][0] / 1000 * w, "y0": b["bbox_2d"][1] / 1000 * h,
                    "x1": b["bbox_2d"][2] / 1000 * w, "y1": b["bbox_2d"][3] / 1000 * h}
                   for b in _json_list(r.text) if "bbox_2d" in b]
        return r


def _json_list(text: str) -> list:
    m = re.search(r"\[.*\]", text, flags=re.DOTALL)
    if not m:
        return []
    try:
        v = json.loads(m.group(0))
        return v if isinstance(v, list) else []
    except json.JSONDecodeError:
        return []
