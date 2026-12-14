"""Quick latency/size check: python bench.py <image> [<image> ...]"""
import sys
import time

from vlm import VLM

t0 = time.perf_counter()
vlm = VLM()
print(f"load {time.perf_counter() - t0:.1f}s")
for img in sys.argv[1:]:
    vlm.point(img, "the browser address bar")  # warm-up per size
    for name, fn in [("describe", lambda: vlm.describe(img, "In two sentences, what is on this screen?", 120)),
                     ("point", lambda: vlm.point(img, "the browser address bar")),
                     ("boxes", lambda: vlm.boxes(img, "every browser tab"))]:
        r = fn()
        print(f"{img:28} {name:8} {r.seconds:5.2f}s prompt={r.prompt_tokens:5} gen={r.gen_tokens:4} "
              f"items={len(r.items)} :: {r.text[:110]!r}")
